package cjcj::frontend

import cjcj::basic.{CompilerDiagnosticHandler, DiagCategory, DiagKindRefactor}
import cjcj::codegen.ClearPackageModules
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{CandidateEmitCHIRPhase, MaybeUInt64, OptimizationFlag, OptimizationLevel, OutputMode}
import std.collection.HashMap
import std.env.{getCommand, getVariable, getVariables}
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

private let arenaPipelineKey = "CJCJ_CHIR_ARENA_PIPELINE"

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

    private func RunChild(name: String, setting: Option<String>): Bool {
        let childKey = "CJCJ_TEST_ARENA_PIPELINE_CHILD"
        if (getVariable(childKey) == Some(name)) { return true }
        let env = HashMap<String, String>(getVariables())
        env[childKey] = name
        env.remove(arenaPipelineKey)
        if (let Some(value) <- setting) { env[arenaPipelineKey] = value }
        let (rc, out, err) = executeWithOutput(getCommand(),
            ["--filter=ArenaPipelineCutoverTest." + name, "--no-color", "--no-progress"], environment: env)
        if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
        @Assert(rc, 0)
        return false
    }

    private func CheckPipeline(instance: CompilerInstance, arenaExpected: Bool): Unit {
        @Assert(instance.PerformCHIRCompilation())
        let data = instance.chirData.getOrThrow()
        let cold = data.GetCurrentRealCHIRPackage().getOrThrow()
        @Assert(data.GetArenaPackage().isSome(), arenaExpected)
        @Expect(cold.GetGlobalFuncsWithBody().isEmpty(), arenaExpected)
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
        if (!RunChild("defaultPipelinePublishesBodylessShells", None)) { return }
        CheckSourcePipeline(true)
    }

    @TestCase
    func killSwitchUsesLegacyBodies(): Unit {
        if (!RunChild("killSwitchUsesLegacyBodies", Some("0"))) { return }
        CheckSourcePipeline(false)
    }

    @TestCase
    func postInlineVArrayOutOfBounds(): Unit {
        let name = "postInlineVArrayOutOfBounds"
        if (!RunChild(name, None)) {
            RunChild(name, Some("0"))
            return
        }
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
                    let sourceLine = if (UseArenaCHIRPipeline(options)) { 3 } else { 6 }
                    @Expect(bounds[0].mainHint.range.begin.line, sourceLine)
                }
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    @TestCase
    func badCommonPartCHIRReturnsFailure(): Unit {
        if (!RunChild("badCommonPartCHIRReturnsFailure", None)) { return }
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
            @Assert(UseArenaCHIRPipeline(options))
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

    private func CheckSourcePipeline(arenaExpected: Bool): Unit {
        let root = Directory.createTemp(".").toString()
        let instance = NewInstance(root, "package arena_cutover\npublic func value(x: Int64): Int64 { x + 1 }\n")
        try {
            @Assert(instance.Compile(stage: CompileStage.MANGLING))
            CheckPipeline(instance, arenaExpected)
            let data = instance.chirData.getOrThrow()
            instance.FreeCHIRData()
            @Expect(data.GetArenaPackage().isNone())
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func auxiliaryModesUseLegacy(): Unit {
        if (!RunChild("auxiliaryModesUseLegacy", None)) { return }
        let options = GlobalOptions()
        options.pluginPaths.add("fixture-plugin")
        @Expect(UseArenaCHIRPipeline(options), false)
        options.pluginPaths.clear()
        options.chirDebugOptimizer = true
        @Expect(UseArenaCHIRPipeline(options), false)
        options.chirDebugOptimizer = false
        options.saveTemps = true
        @Expect(UseArenaCHIRPipeline(options), false)
        options.saveTemps = false
        options.emitCHIRPhase = CandidateEmitCHIRPhase.OPT
        @Expect(UseArenaCHIRPipeline(options), false)
        options.emitCHIRPhase = CandidateEmitCHIRPhase.NA
        options.dumpCHIR = true
        @Expect(UseArenaCHIRPipeline(options), false)
        options.dumpToScreen = true
        @Expect(UseArenaCHIRPipeline(options), false)
        for (emit in [false, true]) {
            let root = Directory.createTemp(".").toString()
            let instance = NewInstance(root, "package arena_cutover\npublic func value(x: Int64): Int64 { x + 1 }\n")
            try {
                @Assert(instance.Compile(stage: CompileStage.MANGLING))
                let opts = instance.invocation.globalOptions
                if (emit) { opts.outputMode = OutputMode.CHIR } else { opts.enIncrementalCompilation = true }
                CheckPipeline(instance, false)
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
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
        if (!RunChild("arenaCodeGenRejectsHeapAllocation", None)) { return }
        CheckConstraint("""
public class Box { public init() {} }
@NoHeapAlloc
public func allocate(): Box { Box() }
""", "NoHeapAlloc")
    }

    @TestCase
    func arenaCodeGenRejectsRecursiveWriteBarrier(): Unit {
        if (!RunChild("arenaCodeGenRejectsRecursiveWriteBarrier", None)) { return }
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
        if (!RunChild("nontrivialProgramReachesCodeGen", None)) { return }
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
            env.remove("CJCJ_CHIR_ARENA_CODEGEN")
            for (level in ["-O0", "-O2"]) {
                for (arena in [true, false]) {
                    if (arena) { env.remove(arenaPipelineKey) } else { env[arenaPipelineKey] = "0" }
                    let (rc, out, err) = executeWithOutput(compiler, [level, "-j", "1", source, "-o", program],
                        environment: env)
                    if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
                    @Assert(rc, 0)
                    @Expect(String.fromUtf8(err).contains("CJCJ_CHIR_ARENA_CODEGEN"), arena)
                    let (runRc, output, _) = executeWithOutput(program, [])
                    @Assert(runRc, 0)
                    @Expect(String.fromUtf8(output).trimAscii(), "25")
                }
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
