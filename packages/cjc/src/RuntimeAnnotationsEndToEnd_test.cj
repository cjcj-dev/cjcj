package cjc

import cjcj::basic.CompilerDiagnosticHandler
import cjcj::codegen.{ClearPackageModules, VerifyModule}
import cjcj::frontend.{CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{MaybeUInt64, OptimizationLevel, OutputMode}
import std.collection.{ArrayList, HashMap}
import std.env.{getCommand, getVariable, getVariables}
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class RuntimeAnnotationsEndToEndTest {
    private func NewInstance(root: String, fileName: String, pkgName: String, source: String,
        level!: OptimizationLevel = OptimizationLevel.O0,
        importPaths!: Array<String> = []): CompilerInstance {
        let input = root + "/" + fileName
        FSFile.writeTo(input, source.toArray())
        let invocation = CompilerInvocation()
        let options = invocation.globalOptions
        options.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
        options.executablePath = options.cangjieHome + "/bin/cjc"
        options.srcFiles.add(input)
        for (p in importPaths) { options.importPaths.add(p) }
        options.output = root + "/lib" + pkgName + ".a"
        options.outputMode = OutputMode.STATIC_LIB
        options.SetOptimizationLevel(level)
        options.jobs = MaybeUInt64(1u64)
        options.SetCompilationCachedPath()
        options.UpdateCachedDirName(pkgName)
        let instance = CompilerInstance(invocation, DiagnosticEngine())
        instance.buildTrie = false
        return instance
    }

    private func RunChild(name: String): Bool {
        let childKey = "CJCJ_TEST_RT_ANNOTATIONS_E2E_CHILD"
        if (getVariable(childKey) == Some(name)) { return true }
        let env = HashMap<String, String>(getVariables())
        env[childKey] = name
        let (rc, out, err) = executeWithOutput(getCommand(),
            ["--filter=RuntimeAnnotationsEndToEndTest." + name, "--no-color", "--no-progress", "--show-all-output"],
            environment: env)
        if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
        @Assert(rc, 0)
        return false
    }

    private func CompileAndCollect(instance: CompilerInstance): (UInt64, String, String) {
        let diag = instance.diag.AsBasicDiagnosticEngine()
        let handler = CompilerDiagnosticHandler(diag, noColor: true)
        handler.SetOutToStringStream()
        diag.RegisterHandler(handler)
        @Assert(instance.Compile(stage: CompileStage.CHIR))
        let modules = GenPackageModules(instance, false, CachedMangleMap())
        let ir = StringBuilder()
        try {
            for (m in modules) {
                @Assert(VerifyModule(m).ok)
                ir.append(m.PrintToString())
            }
        } finally {
            ClearPackageModules(modules)
        }
        return (instance.diag.GetErrorCount(), handler.GetOutString(), ir.toString())
    }

    @TestCase
    func crossPackageCjoPreservesRuntimeAnnotationsAndRejectsUnannotatedManagedCallees(): Unit {
        if (!RunChild("crossPackageCjoPreservesRuntimeAnnotationsAndRejectsUnannotatedManagedCallees")) { return }
        let root = Directory.createTemp(".").toString()
        try {
            let providerSrc = """
package provider

public const SHIFT_CONST: UInt64 = 42u64

@C
public struct KernelPair {
    public var a: UInt64 = 0u64
    public var b: UInt32 = UInt32(SHIFT_CONST)
}

public struct PureColorState {
    public var mask: UInt64 = (1u64 << SHIFT_CONST) - 1u64
}

public struct RefCarryingStruct {
    public var label: String = "heap_ref"
}

@FastNative
foreign func c_ext_ticks(): UInt64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func frozenForeignLeaf(): UInt64 {
    return unsafe { c_ext_ticks() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func bareLeaf(x: UInt64): UInt64 {
    return x + 42u64
}

@OverflowWrapping
public func unannotatedManaged(x: UInt64): UInt64 {
    return x + 1u64
}
"""
            // Build provider at O0 so non-@Frozen functions are NOT auto-inlined across .cjo.
            let producer = NewInstance(root, "provider.cj", "provider", providerSrc, level: OptimizationLevel.O0)
            try {
                let diag = producer.diag.AsBasicDiagnosticEngine()
                let handler = CompilerDiagnosticHandler(diag, noColor: true)
                handler.SetOutToStringStream()
                diag.RegisterHandler(handler)
                @Assert(producer.Compile(stage: CompileStage.MANGLING))
                let cjoBytes = producer.ExportAST(false, producer.GetSourcePackages()[0])
                FSFile.writeTo(root + "/provider.cjo", cjoBytes)
                @Assert(producer.PerformCHIRCompilation())
                let modules = GenPackageModules(producer, false, CachedMangleMap())
                ClearPackageModules(modules)
                if (producer.diag.GetErrorCount() != 0u64) { println(handler.GetOutString()) }
                @Assert(producer.diag.GetErrorCount(), 0u64)
            } finally {
                producer.FreeCHIRData()
            }

            // 1. Consumer calling @NoHeapAlloc @NoWriteBarrierRec bareLeaf + @C struct KernelPair() passes cleanly.
            let okConsumerSrc = """
package consumer_ok
import provider.*

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func goodEntry(v: UInt64): UInt64 {
    let pair = KernelPair()
    let cs = PureColorState()
    return bareLeaf(v) + UInt64(pair.b) + cs.mask + frozenForeignLeaf()
}
"""
            let okConsumer = NewInstance(root, "consumer_ok.cj", "consumer_ok", okConsumerSrc,
                level: OptimizationLevel.O2, importPaths: [root])
            try {
                let (errCount, diagText, _) = CompileAndCollect(okConsumer)
                if (errCount != 0) { println(diagText) }
                @Expect(errCount, 0u64)
            } finally {
                okConsumer.FreeCHIRData()
            }

            // 2. Consumer calling unannotatedManaged under @NoHeapAlloc and @NoWriteBarrierRec is rejected.
            let badConsumerSrc = """
package consumer_bad
import provider.*

@OverflowWrapping
@NoHeapAlloc
public func badHeapCaller(v: UInt64): UInt64 {
    return unannotatedManaged(v)
}

@OverflowWrapping
@NoWriteBarrierRec
public func badBarrierCaller(v: UInt64): UInt64 {
    let _ = RefCarryingStruct()
    return unannotatedManaged(v)
}
"""
            let badConsumer = NewInstance(root, "consumer_bad.cj", "consumer_bad", badConsumerSrc,
                level: OptimizationLevel.O0, importPaths: [root])
            try {
                let (errCount, diagText, _) = CompileAndCollect(badConsumer)
                @Expect(errCount >= 2u64, true)
                @Expect(diagText.contains("@NoHeapAlloc"), true)
                @Expect(diagText.contains("@NoWriteBarrierRec"), true)
                @Expect(diagText.contains("unannotatedManaged"), true)
            } finally {
                badConsumer.FreeCHIRData()
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func probesRejectInvokeReadBarrierAndThrowingOverflowWhileConstantDivisorsStayClean(): Unit {
        if (!RunChild("probesRejectInvokeReadBarrierAndThrowingOverflowWhileConstantDivisorsStayClean")) { return }
        let root = Directory.createTemp(".").toString()
        try {
            // Probe 3: @NoHeapAlloc calling interface method `d.run()` MUST fail.
            let probe3 = NewInstance(root, "probe3.cj", "probe3", """
package probe3
public interface Doer {
    func run(): Int64
}
@OverflowWrapping
@NoHeapAlloc
public func viaIface(d: Doer): Int64 {
    return d.run()
}
""")
            try {
                let (errs, out, _) = CompileAndCollect(probe3)
                @Expect(errs > 0u64, true)
                @Expect(out.contains("@NoHeapAlloc"), true)
                @Expect(out.contains("Invoke"), true)
            } finally { probe3.FreeCHIRData() }

            // Probe 6b: @NoWriteBarrierRec loading GC-ref field `let c = b.child` MUST fail.
            let probe6b = NewInstance(root, "probe6b.cj", "probe6b", """
package probe6b
public class Child {
    public var tag: Int64 = 7
    public init() {}
}
public class Parent {
    public var child: Child
    public init(c: Child) { this.child = c }
}
@OverflowWrapping
@NoWriteBarrierRec
public func readRefField(b: Parent): Int64 {
    let c = b.child
    return c.tag
}
""")
            try {
                let (errs, out, _) = CompileAndCollect(probe6b)
                @Expect(errs > 0u64, true)
                @Expect(out.contains("@NoWriteBarrierRec"), true)
                @Expect(out.contains("read barrier"), true)
            } finally { probe6b.FreeCHIRData() }

            // Probe 1: `v + 1u64` without @OverflowWrapping under @NoHeapAlloc MUST fail.
            let probe1 = NewInstance(root, "probe1.cj", "probe1", """
package probe1
@NoHeapAlloc
public func uncheckedAdd(v: UInt64): UInt64 {
    return v + 1u64
}
""")
            try {
                let (errs, out, _) = CompileAndCollect(probe1)
                @Expect(errs > 0u64, true)
                @Expect(out.contains("@NoHeapAlloc"), true)
                @Expect(out.contains("CreateOverflowException"), true)
            } finally { probe1.FreeCHIRData() }

            // Constant non-zero divisors & masked shifts at BOTH -O0 and -O2: 0 errors, 0 CreateArithmeticException!
            let divSrc = """
package div_clean

@C
public struct CjwBlock {
    public var a: UInt64 = 0u64
    public var b: UInt64 = 0u64
    public var c: UInt64 = 0u64
}

public const STRIDE_CONST: UInt64 = 12u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func divLit(cap: UInt64): UInt64 {
    return cap / 12u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func divConst(cap: UInt64): UInt64 {
    return cap / STRIDE_CONST
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func divSizeOf(cap: UInt64): UInt64 {
    let stride = UInt64(sizeOf<CjwBlock>())
    return (cap / UInt64(sizeOf<CjwBlock>())) + (cap % stride) + (cap >> (stride & 63u64))
}
"""
            for (lvl in [OptimizationLevel.O0, OptimizationLevel.O2]) {
                let tag = if (lvl == OptimizationLevel.O0) { "O0" } else { "O2" }
                let divInst = NewInstance(root, "div_" + tag + ".cj", "div_clean", divSrc, level: lvl)
                try {
                    let (errs, out, ir) = CompileAndCollect(divInst)
                    if (errs != 0u64) { println(out) }
                    @Expect(errs, 0u64)
                    @Expect(ir.contains("CreateArithmeticException_msg"), false)
                } finally { divInst.FreeCHIRData() }
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
