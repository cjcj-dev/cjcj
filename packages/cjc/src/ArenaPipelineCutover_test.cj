package cjc

import cjcj::basic.CompilerDiagnosticHandler
import cjcj::chir.{ClassType, FuncKind, RefType as ChirRefType}
import cjcj::codegen.{ClearPackageModules, VerifyModule}
import cjcj::frontend.{CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine, FileExist}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{MaybeUInt64, OptimizationLevel, OutputMode, ParseTargetTriple}
import std.collection.{ArrayList, HashMap}
import std.env.{getCommand, getVariable, getVariables}
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

private let cutoverProgram = """
interface Score {
    func value(): Int64
}

class Counter <: Score {
    private let n: Int64
    init(n: Int64) { this.n = n }
    public func value(): Int64 { n }
}

enum Result { | Success(Int64) | Failure }

func identity<T>(value: T): T { value }
public func capture<T>(value: T): () -> T { { => value } }
func score(item: Score): Int64 { item.value() }
const func constant(n: Int64): Int64 { n }
public const seed = constant(5)

foreign func abs(n: Int32): Int32

func result(fail: Bool): Result {
    if (fail) { throw Exception("fixture") }
    let base = score(Counter(seed))
    let add = { n: Int64 => base + n }
    Success(add(capture<Int64>(identity<Int64>(7))()))
}

func value(fail: Bool): Int64 {
    try {
        match (result(fail)) {
            case Success(n) => n
            case Failure => 0
        }
    } catch (_: Exception) {
        10
    }
}

main(): Int64 {
    let ffi = unsafe { abs(-3i32) }
    println(min(value(false) + value(true) + Int64(ffi), 26))
    0
}
"""

@Test
class ArenaPipelineCutoverTest {
    private func NewInstance(root: String, source: String, level!: OptimizationLevel = OptimizationLevel.O0,
        executable!: Bool = false): CompilerInstance {
        let input = root + "/input.cj"
        FSFile.writeTo(input, source.toArray())
        let invocation = CompilerInvocation()
        let options = invocation.globalOptions
        options.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
        options.executablePath = options.cangjieHome + "/bin/cjc"
        options.srcFiles.add(input)
        options.output = root + "/result"
        options.outputMode = if (executable) { OutputMode.EXECUTABLE } else { OutputMode.STATIC_LIB }
        options.SetOptimizationLevel(level)
        options.jobs = MaybeUInt64(1u64)
        options.SetCompilationCachedPath()
        options.UpdateCachedDirName("arena_cutover")
        let instance = CompilerInstance(invocation, DiagnosticEngine())
        instance.buildTrie = false
        return instance
    }

    private func RunChild(name: String): Bool {
        let childKey = "CJCJ_TEST_ARENA_PIPELINE_CHILD"
        if (getVariable(childKey) == Some(name)) { return true }
        let env = HashMap<String, String>(getVariables())
        env[childKey] = name
        let (rc, out, err) = executeWithOutput(getCommand(),
            ["--filter=ArenaPipelineCutoverTest." + name, "--no-color", "--no-progress", "--show-all-output"],
            environment: env)
        let output = String.fromUtf8(out)
        if (rc != 0) { println(output + String.fromUtf8(err)) }
        @Assert(rc, 0)
        return false
    }

    @TestCase
    func wasmJsCommandEntry(): Unit {
        if (!RunChild("wasmJsCommandEntry")) { return }
        let root = Directory.createTemp(".").toString()
        let instance = NewInstance(root, "package arena_cutover\nmain(): Int64 { 17 }", executable: true)
        try {
            // Resolve the fixture against the host SDK, then lower its CHIR for the JS guest.
            @Assert(instance.Compile(stage: CompileStage.CHIR))
            @Assert(ParseTargetTriple(instance.invocation.globalOptions, "wasm32-js"))
            let modules = GenPackageModules(instance, false, CachedMangleMap())
            try {
                @Assert(modules.size, 1)
                let ir = modules[0].PrintToString()
                @Expect(ir.contains("define i32 @_start()"))
                @Expect(ir.contains("call void @__wasm_call_ctors()"))
                @Expect(ir.contains("call i32 @__main_void()"))
                @Expect(ir.contains("call void @CJ_MRT_CjRuntimeStart("))
                @Expect(VerifyModule(modules[0]).ok)
            } finally { ClearPackageModules(modules) }
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func wasmJsScalarSurfaceReachesLLVM(): Unit {
        if (!RunChild("wasmJsScalarSurfaceReachesLLVM")) { return }
        let root = Directory.createTemp(".").toString()
        let instance = NewInstance(root, #"
package arena_cutover
@JS[module: "./host.mjs"] foreign func twice(n: Int32): Int32
@JS[module: "./host.mjs"] foreign var limit: Int32
@JSExport[name: "compute"] public func calculate(n: Int32): Int32 {
    limit = twice(n)
    return limit
}
"#)
        try {
            let opts = instance.invocation.globalOptions
            let hostModules = opts.cangjieHome + "/modules/" + opts.GetCangjieLibTargetPathName()
            @Assert(ParseTargetTriple(opts, "wasm32-js"))
            let targetModules = opts.cangjieHome + "/modules/" + opts.GetCangjieLibTargetPathName()
            instance.cangjieModules = if (FileExist(targetModules + "/std/std.core.cjo")) {
                targetModules
            } else {
                hostModules
            }
            @Assert(instance.Compile(stage: CompileStage.CHIR))
            let surface = opts.wasmJsInterop.getOrThrow()
            @Assert(surface.bindings.size, 4)
            @Expect(surface.manifest.contains("as=set"))
            @Expect(surface.manifest.contains("as=get"))
            let modules = GenPackageModules(instance, false, CachedMangleMap())
            try {
                let ir = StringBuilder()
                for (module in modules) {
                    @Assert(VerifyModule(module).ok)
                    ir.append(module.PrintToString())
                }
                let text = ir.toString()
                for (binding in surface.bindings) {
                    let attr = if (binding.kind == "import") { "wasm-import-name" } else { "wasm-export-name" }
                    @Expect(text.contains("\"" + attr + "\"=\"" + binding.symbol + "\""))
                }
            } finally { ClearPackageModules(modules) }
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    private func CheckConstraint(source: String, annotation: String): Unit {
        let root = Directory.createTemp(".").toString()
        let instance = NewInstance(root, "package arena_cutover\n" + source)
        try {
            @Assert(instance.Compile(stage: CompileStage.CHIR))
            @Assert(instance.chirData.getOrThrow().GetArenaPackage().isSome())
            let diag = instance.diag.AsBasicDiagnosticEngine()
            let handler = CompilerDiagnosticHandler(diag, noColor: true)
            handler.SetOutToStringStream()
            diag.RegisterHandler(handler)
            let modules = GenPackageModules(instance, false, CachedMangleMap())
            ClearPackageModules(modules)
            @Expect(instance.diag.GetErrorCount() > 0)
            @Expect(handler.GetOutString().contains("@" + annotation))
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func arenaCodeGenRejectsHeapAllocation(): Unit {
        if (!RunChild("arenaCodeGenRejectsHeapAllocation")) { return }
        CheckConstraint("""
public class Box { public init() {} }
@NoHeapAlloc
public func allocate(): Box { Box() }
""", "NoHeapAlloc")
    }

    @TestCase
    func arenaCodeGenRejectsRecursiveWriteBarrier(): Unit {
        if (!RunChild("arenaCodeGenRejectsRecursiveWriteBarrier")) { return }
        CheckConstraint("""
public class Box {
    public var next: ?Box = None
    public init() {}
}
func update(dst: Box, src: Box): Unit { dst.next = Some(src) }
@NoWriteBarrierRec
public func store(dst: Box, src: Box): Unit { update(dst, src) }
""", "NoWriteBarrierRec")
    }

    @TestCase
    func nontrivialProgramReachesCodeGen(): Unit {
        if (!RunChild("nontrivialProgramReachesCodeGen")) { return }
        let root = Directory.createTemp(".").toString()
        try {
            for (level in [OptimizationLevel.O0, OptimizationLevel.O2]) {
                let instance = NewInstance(root, cutoverProgram, level: level, executable: true)
                try {
                    @Assert(instance.Compile(stage: CompileStage.CHIR))
                    let data = instance.chirData.getOrThrow()
                    @Assert(data.GetArenaPackage().isSome())
                    let cold = data.GetCurrentRealCHIRPackage().getOrThrow()
                    @Expect(cold.GetGlobalVarsRef().any({ global =>
                        global.GetSrcCodeIdentifier() == "seed" && global.GetInitializerValue().isSome() &&
                            global.GetInitFunc().isNone()
                    }))
                    let modules = GenPackageModules(instance, false, CachedMangleMap())
                    try {
                        @Expect(!modules.isEmpty())
                        @Expect(instance.diag.GetErrorCount(), 0)
                    } finally {
                        ClearPackageModules(modules)
                    }
                } finally {
                    instance.FreeCHIRData()
                }
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func liftedMethodClosureCarriesOuterAndMethodGenerics(): Unit {
        if (!RunChild("liftedMethodClosureCarriesOuterAndMethodGenerics")) { return }
        let root = Directory.createTemp(".").toString()
        let instance = NewInstance(root, """
            package arena_cutover
            public struct Box<T> {
                let items: Array<T>
                public init(items: Array<T>) { this.items = items }
                public operator func [](index: Int64): T { items[index] }
                public func map<R>(transform: (T) -> R): (Int64) -> R {
                    { index => transform(this[index]) }
                }
            }
            """, level: OptimizationLevel.O2)
        try {
            instance.invocation.globalOptions.enableCompileDebug = true
            @Assert(instance.Compile(stage: CompileStage.CHIR))
            let data = instance.chirData.getOrThrow()
            let arena = data.GetArenaPackage().getOrThrow()
            let cold = data.GetCurrentRealCHIRPackage().getOrThrow()
            let lifted = cold.GetGlobalFunctionsRef().filter({ fn =>
                fn.GetPackageName() == "arena_cutover" && fn.GetFuncKind() == FuncKind.LAMBDA
            })
            @Assert(lifted.size, 1)
            let fn = lifted[0]
            @Assert(arena.HasBody(arena.FindFunctionId(fn).getOrThrow()))
            @Assert(fn.GetGenericTypeParams().toArray().map({ t => t.GetSrcCodeIdentifier() }), ["T", "R"])
            let envRef = (fn.GetFuncType().getOrThrow().GetParamTypes()[0] as ChirRefType).getOrThrow()
            let env = (envRef.GetBaseType() as ClassType).getOrThrow().GetClassDef()
            @Assert(env.GetGenericTypeParams().toArray().map({ t => t.GetSrcCodeIdentifier() }), ["T", "R"])

            let modules = GenPackageModules(instance, false, CachedMangleMap())
            try {
                @Assert(!modules.isEmpty())
                @Assert(instance.diag.GetErrorCount(), 0)
                let functions = ArrayList<String>()
                for (module in modules) {
                    let verified = VerifyModule(module)
                    @Assert(verified.ok, true)
                    for (functionIR in module.PrintToString().split("\n}") where
                        functionIR.split("\n").any({ line =>
                            line.startsWith("define ") && line.contains(fn.GetIdentifierWithoutPrefix())
                        })) {
                        functions.add(functionIR)
                    }
                }
                @Assert(functions.size, 1)
                let ir = functions[0]
                @Expect(ir.contains("ptr %ti.T") && ir.contains("ptr %ti.R"))
                // Debug declarations can describe an unavailable location with metadata ptr null.
                for (line in ir.split("\n") where !line.contains("@llvm.dbg.declare(")) {
                    @Expect(!line.contains("ptr null"))
                }
            } finally {
                ClearPackageModules(modules)
            }
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func installedCompilerProducesMatchingExecutables(): Unit {
        // The workspace's seed compiler can build the unit tests before an installed compiler exists.
        let compiler = getVariable("CJCJ_CUTOVER_TEST_CJC") ?? return
        let root = Directory.createTemp(".").toString()
        try {
            let source = root + "/input.cj"
            let program = root + "/result"
            FSFile.writeTo(source, cutoverProgram.toArray())
            let env = HashMap<String, String>(getVariables())
            env["CJCJ_CHIR_ARENA_CODEGEN_TRACE"] = "1"
            for (level in ["-O0", "-O2"]) {
                let (rc, out, err) = executeWithOutput(compiler, [level, "-j", "1", source, "-o", program],
                    environment: env)
                if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
                @Assert(rc, 0)
                @Expect(String.fromUtf8(err).contains("CJCJ_CHIR_ARENA_CODEGEN package="))
                let (runRc, output, _) = executeWithOutput(program, [])
                @Assert(runRc, 0)
                @Expect(String.fromUtf8(output).trimAscii(), "25")
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
