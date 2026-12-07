package cjcj::frontend

import cjcj::basic.{CompilerDiagnosticHandler, DiagCategory, DiagKindRefactor}
import cjcj::chir.{ARENA_FUNCTION, ArenaExprKind, ArenaValueTag, ChirArenaDeserializer, ClassType, ExprKind, FuncKind,
    RefType as ChirRefType, ToCHIRPhase, ToCHIRPhaseIndex}
import cjcj::chir.Attribute as ChirAttribute
import cjcj::codegen.{ClearPackageModules, VerifyModule}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{CandidateEmitCHIRPhase, MaybeString, MaybeUInt64, OptimizationFlag, OptimizationLevel, OutputMode,
    ParseTargetTriple}
import cjcj::utils.CHIR_READABLE_FILE_EXTENSION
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

    private func RunChild(name: String, checkOutput!: (String) -> Unit = { _ => () }): Bool {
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
        checkOutput(output)
        return false
    }

    private func CheckPipeline(instance: CompilerInstance): Unit {
        @Assert(instance.PerformCHIRCompilation())
        let data = instance.chirData.getOrThrow()
        let cold = data.GetCurrentRealCHIRPackage().getOrThrow()
        @Assert(data.GetArenaPackage().isSome())
        @Expect(cold.GetGlobalFuncsWithBody().isEmpty())
        if (let Some(arena) <- data.GetArenaPackage()) {
            @Expect(data.GetRealCHIRContext().GetAllocatedExpressions().isEmpty())
            var mapped = 0
            for (fn in cold.GetGlobalFunctionsRef()) {
                if (let Some(id) <- arena.FindFunctionId(fn) && let Some(body) <- arena.GetBody(id)) {
                    @ExpectThrows[IllegalStateException](body.SetRootGroup(body.RootGroup()))
                    mapped++
                }
            }
            @Expect(mapped > 0)
        }
    }

    @TestCase
    func defaultPipelinePublishesBodylessShells(): Unit {
        if (!RunChild("defaultPipelinePublishesBodylessShells")) { return }
        CheckSourcePipeline()
    }

    @TestCase
    func postInlineVArrayOutOfBounds(): Unit {
        let name = "postInlineVArrayOutOfBounds"
        if (!RunChild(name)) { return }
        let source = """
package arena_cutover
func read(values: VArray<Int64, $2>, index: Int64): Int64 {
    values[index]
}
public func outOfBounds(values: VArray<Int64, $2>): Int64 {
    read(values, 2)
}
"""
        for (enableInlining in [false, true]) {
            let root = Directory.createTemp(".").toString()
            let instance = NewInstance(root, source, level: OptimizationLevel.O2)
            try {
                let options = instance.invocation.globalOptions
                if (!enableInlining) { options.DeselectCHIROpt(OptimizationFlag.FUNC_INLINING) }
                @Assert(instance.Compile(stage: CompileStage.MANGLING))
                let engine = instance.diag.AsBasicDiagnosticEngine()
                engine.SetIsEmitter(false)
                @Expect(instance.GenerateCHIRForPkg(instance.GetSourcePackages()[0]), !enableInlining)
                let reports = engine.GetCategoryDiagnostic(DiagCategory.CHIR)
                let bounds = reports.filter({ report => report.rKind == DiagKindRefactor.chir_idx_out_of_bounds })
                @Assert(bounds.size, if (enableInlining) { 1 } else { 0 })
                if (enableInlining) {
                    @Expect(bounds[0].mainHint.range.begin.line, 3)
                }
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    @TestCase
    func badCommonPartCHIRReturnsFailure(): Unit {
        if (!RunChild("badCommonPartCHIRReturnsFailure")) { return }
        let root = Directory.createTemp(".").toString()
        Directory.create(root + "/common")
        Directory.create(root + "/specific")
        let common = NewInstance(root + "/common", "package arena_cutover\npublic common func value(): Int64\n")
        let specific = NewInstance(root + "/specific", "package arena_cutover\npublic specific func value(): Int64 { 1 }\n")
        try {
            common.invocation.globalOptions.outputMode = OutputMode.CHIR
            @Assert(common.Compile(stage: CompileStage.MANGLING))
            let cjo = root + "/common/arena_cutover.cjo"
            let chir = root + "/common/arena_cutover.chir"
            FSFile.writeTo(cjo, common.ExportAST(false, common.GetSourcePackages()[0]))
            FSFile.writeTo(chir, "BAD1 corrupt CHIR".toArray())
            let options = specific.invocation.globalOptions
            options.commonPartCjos.add(cjo)
            options.commonPartChirs.add(chir)
            @Assert(specific.Compile(stage: CompileStage.MANGLING))
            @Assert(specific.diag.GetErrorCount(), 0)
            @Expect(specific.PerformCHIRCompilation(), false)
            @Expect(specific.diag.GetErrorCount() > 0)
        } finally {
            common.FreeCHIRData()
            specific.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    private func CheckSourcePipeline(): Unit {
        let root = Directory.createTemp(".").toString()
        let instance = NewInstance(root, "package arena_cutover\npublic func value(x: Int64): Int64 { x + 1 }\n")
        try {
            @Assert(instance.Compile(stage: CompileStage.MANGLING))
            CheckPipeline(instance)
            let data = instance.chirData.getOrThrow()
            instance.FreeCHIRData()
            @Expect(data.GetArenaPackage().isNone())
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func auxiliaryModesUseArena(): Unit {
        if (!RunChild("auxiliaryModesUseArena", checkOutput: { output =>
            @Expect(output.split("\n").any({ line =>
                let message = line.trimAscii()
                message.startsWith("[RLE] replaced Load ") && message.contains("input.cj") &&
                    message.contains(" with %") && message.endsWith(".")
            }))
        })) { return }
        for (phase in [CandidateEmitCHIRPhase.RAW, CandidateEmitCHIRPhase.OPT, CandidateEmitCHIRPhase.NA]) {
            let root = Directory.createTemp(".").toString()
            let instance = NewInstance(root, """
                package arena_cutover
                public func dumpProbe(x: Int64): Int64 {
                    var held = x
                    held = x + 1
                    return held
                }
                """, level: OptimizationLevel.O2)
            try {
                @Assert(instance.Compile(stage: CompileStage.MANGLING))
                let opts = instance.invocation.globalOptions
                opts.emitCHIRPhase = phase
                opts.dumpCHIR = true
                opts.chirDebugOptimizer = true
                opts.jobs = MaybeUInt64(4u64)
                opts.cjcjOptimization = true
                opts.sancovOption.inline8bitCounters = true
                if (phase == CandidateEmitCHIRPhase.RAW) {
                    opts.pluginPaths.add("dump-probe")
                    instance.metaTransformPluginBuilder.SetIsCppPlugin(true)
                    instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ _, _ => () })
                }
                if (phase == CandidateEmitCHIRPhase.NA) {
                    opts.enIncrementalCompilation = true
                    CheckPipeline(instance)
                } else {
                    @Assert(instance.PerformCHIRCompilation())
                    let wire = ChirArenaDeserializer.Deserialize(opts.output)
                    @Expect(instance.chirData.getOrThrow().GetArenaPackage().isSome())
                    @Expect(wire.name, "arena_cutover")
                    let expected = if (phase == CandidateEmitCHIRPhase.RAW) { ToCHIRPhase.RAW } else { ToCHIRPhase.OPT }
                    @Expect(wire.phase, ToCHIRPhaseIndex(expected))
                    @Expect(instance.chirData.getOrThrow().GetCurrentRealCHIRPackage().getOrThrow()
                        .GetGlobalFuncsWithBody().isEmpty())
                }
                let stages = ArrayList<String>(["AST_CHIR"])
                if (phase == CandidateEmitCHIRPhase.RAW) { stages.add("PLUGIN") }
                stages.add(all: ["CreateVTable", "SetMemoryRegion", "Canonicalization"])
                if (phase != CandidateEmitCHIRPhase.RAW) {
                    let optimized = phase == CandidateEmitCHIRPhase.OPT
                    stages.add(all: ["RulesChecking", "RunArrayListConstStartOpt"])
                    stages.add(all: ["FunctionInline", "MergingBlockAfterInline"])
                    if (optimized) { stages.add("UselessFuncElimination") }
                    stages.add(all: ["RedundantLoadElimination", "RangePropagation", "MergingBlockAfterRangeAnalysis"])
                    if (optimized) { stages.add("Devirtualization") }
                    stages.add(all: ["ArrayLambdaOpt", "RedundantFutureOpt", "Optimization", "ClosureConversion",
                        "Sanitizer_Coverage", "EraseUselessDebugExpr", "CFFIFuncWrapper"])
                }
                let directory = opts.output + "_CHIR"
                let files = ArrayList<String>()
                for (file in Directory.readFrom(directory)) { files.add(file.name) }
                @Expect(files.size, stages.size)
                for (i in 0..stages.size) {
                    let file = i.toString() + "_" + stages[i] + CHIR_READABLE_FILE_EXTENSION
                    @Assert(files.contains(file))
                    let snapshot = String.fromUtf8(FSFile.readFrom(directory + "/" + file))
                    @Expect(snapshot.contains("dumpProbe"))
                    @Expect(snapshot.contains("block "))
                }
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    @TestCase
    func devirtualizationDumpRequiresCandidates(): Unit {
        if (!RunChild("devirtualizationDumpRequiresCandidates")) { return }
        for (withVirtualCall in [false, true]) {
            let root = Directory.createTemp(".").toString()
            let source = if (withVirtualCall) {
                """
                public interface DumpTarget { func value(): Int64 }
                public func dumpProbe(target: DumpTarget): Int64 { target.value() }
                """
            } else {
                "public func dumpProbe(value: Int64): Int64 { value }"
            }
            let instance = NewInstance(root, "package arena_cutover\n" + source, level: OptimizationLevel.O2)
            try {
                @Assert(instance.Compile(stage: CompileStage.MANGLING))
                let opts = instance.invocation.globalOptions
                opts.dumpCHIR = true
                opts.emitCHIRPhase = CandidateEmitCHIRPhase.OPT
                opts.cjcjOptimization = true
                opts.pluginPaths.add("dump-probe")
                instance.metaTransformPluginBuilder.SetIsCppPlugin(true)
                instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ _, builder =>
                    // Imported standard-library bodies can contribute virtual calls of their own.
                    for (fn in builder.context.GetCurPackage().getOrThrow().GetGlobalFuncsWithBody()) {
                        if (fn.IsSrcCodeImported()) { fn.RemoveBody() }
                    }
                })
                @Assert(instance.PerformCHIRCompilation())
                let directory = opts.output + "_CHIR"
                let dumps = ArrayList<String>()
                for (file in Directory.readFrom(directory)) {
                    if (file.name.endsWith("_Devirtualization" + CHIR_READABLE_FILE_EXTENSION)) {
                        dumps.add(file.name)
                    }
                }
                @Expect(dumps.size, if (withVirtualCall) { 1 } else { 0 })
                if (withVirtualCall && dumps.size == 1) {
                    let snapshot = String.fromUtf8(FSFile.readFrom(directory + "/" + dumps[0]))
                    @Expect(snapshot.split("\n").filter({ line => line.contains(" = Invoke ") }).size, 1)
                }
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    @TestCase
    func incrementalEffectsExpandDesugaredConstructorToMembers(): Unit {
        if (!RunChild("incrementalEffectsExpandDesugaredConstructorToMembers")) { return }
        let root = Directory.createTemp(".").toString()
        let instance = NewInstance(root, """
            package arena_cutover
            func initializeField(): Int64 { 7 }
            public struct EffectFields {
                public let field: Int64 = initializeField()
            }
            public func readField(): Int64 { EffectFields().field }
            """, level: OptimizationLevel.O2)
        try {
            @Assert(instance.Compile(stage: CompileStage.MANGLING))
            instance.invocation.globalOptions.enIncrementalCompilation = true
            @Assert(instance.PerformCHIRCompilation())
            let data = instance.chirData.getOrThrow()
            let cold = data.GetCurrentRealCHIRPackage().getOrThrow()
            let arena = data.GetArenaPackage().getOrThrow()
            let records = cold.GetAllStructDef().filter({ def =>
                def.GetPackageName() == "arena_cutover" && def.GetSrcCodeIdentifier() == "EffectFields"
            })
            @Assert(records.size, 1)
            let member = records[0].GetDirectInstanceVars()[0].rawMangledName
            let functions = cold.GetGlobalFunctionsRef()
            let constructors = functions.filter({ fn =>
                fn.GetFuncKind() == FuncKind.STRUCT_CONSTRUCTOR && fn.TestAttr(ChirAttribute.COMPILER_ADD) &&
                    (fn.GetParentCustomTypeDef().map({ parent => refEq(parent, records[0]) }) ?? false)
            })
            @Assert(constructors.size, 1)
            @Expect(constructors[0].GetBody().isNone())
            @Assert(arena.HasBody(arena.FindFunctionId(constructors[0]).getOrThrow()))
            let initializer = functions.filter({ fn => fn.GetSrcCodeIdentifier() == "initializeField" })[0].GetRawMangledName()
            let caller = functions.filter({ fn => fn.GetSrcCodeIdentifier() == "readField" })[0].GetRawMangledName()
            @Assert(!member.isEmpty() && !initializer.isEmpty() && !caller.isEmpty())
            let effects = instance.chirInfo.optEffectMap
            @Expect(effects.get(initializer)?.contains(member) ?? false)
            @Expect(effects.get(member)?.contains(caller) ?? false)
            @Expect(!effects.contains(constructors[0].GetRawMangledName()))
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func incrementalCompilationPreservesVirtualCalls(): Unit {
        if (!RunChild("incrementalCompilationPreservesVirtualCalls")) { return }
        let source = """
            package arena_cutover
            private interface Score { func value(): Int64 }
            private class Counter <: Score {
                private let n: Int64
                init(n: Int64) { this.n = n }
                public func value(): Int64 { n }
            }
            public func dispatch(n: Int64): Int64 {
                let receiver: Score = Counter(n)
                receiver.value()
            }
            """
        for (extraEarlyPass in [false, true]) {
            for (incremental in [false, true]) {
                let root = Directory.createTemp(".").toString()
                let instance = NewInstance(root, source, level: OptimizationLevel.O2)
                try {
                    @Assert(instance.Compile(stage: CompileStage.MANGLING))
                    let opts = instance.invocation.globalOptions
                    opts.enIncrementalCompilation = incremental
                    opts.cjcjOptimization = extraEarlyPass
                    opts.DeselectCHIROpt(OptimizationFlag.FUNC_INLINING)
                    @Assert(instance.PerformCHIRCompilation())
                    let data = instance.chirData.getOrThrow()
                    let arena = data.GetArenaPackage().getOrThrow()
                    let cold = data.GetCurrentRealCHIRPackage().getOrThrow()
                    let caller = cold.GetGlobalFunctionsRef().filter({ fn => fn.GetSrcCodeIdentifier() == "dispatch" })[0]
                    let body = arena.GetBody(arena.FindFunctionId(caller).getOrThrow()).getOrThrow()
                    var virtualCalls = 0
                    var directCalls = 0
                    for (e in 0..body.ExprCount() where !body.IsDeleted(e)) {
                        match (ArenaExprKind(body.ReadExpr(e).kind)) {
                            case ExprKind.INVOKE | ExprKind.TRY_INVOKE => virtualCalls++
                            case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                                let callee = body.Operand(e, 0)
                                if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                                    let fn = arena.typeArena.ReadFunction(body.ReadValue(callee).meta)
                                    if (arena.typeArena.ReadString(fn.sourceName) == "value") { directCalls++ }
                                }
                            case _ => ()
                        }
                    }
                    @Expect(virtualCalls, if (incremental) { 1 } else { 0 })
                    @Expect(directCalls, if (incremental) { 0 } else { 1 })
                } finally {
                    instance.FreeCHIRData()
                    let _ = removeIfExists(root, recursive: true)
                }
            }
        }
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
            let stdModules = opts.cangjieHome + "/modules/" + opts.GetCangjieLibTargetPathName()
            @Assert(ParseTargetTriple(opts, "wasm32-js"))
            let wasmModules = "/modules/" + opts.GetCangjieLibTargetPathName()
            if (!FileExist(opts.cangjieHome + wasmModules)) {
                // The scalar fixture only needs the std.core declarations from the host SDK.
                let fakeSdk = root + "/wasm_sdk"
                let wasmStd = fakeSdk + wasmModules + "/std"
                Directory.create(wasmStd, recursive: true)
                FSFile.writeTo(wasmStd + "/std.core.cjo", FSFile.readFrom(stdModules + "/std/std.core.cjo"))
                opts.cangjieHome = fakeSdk
                opts.environment.cangjieHome = MaybeString()
            } else {
                opts.importPaths.add(stdModules)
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
