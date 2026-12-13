package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{FixturePackage, CHIRBuilder, CHIRContext, ChirArenaPackage, LocalLoweringTargetChecker, ArenaNoHeapAllocChecker, ArenaNoWriteBarrierRecChecker}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.GlobalOptions
import std.collection.{ArrayList, HashMap}
import std.env.{getCommand, getVariable, getVariables}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CGPkgContextTest {
    @TestCase
    func arenaEmissionsTrace(): Unit {
        let childKey = "CJCJ_TEST_CHECK_ARENA_EMISSIONS"
        if (getVariable(childKey) == Some("1")) {
            let chir = CHIRContext()
            let pkg = CHIRBuilder(chir).CreatePackage("trace_test")
            let diag = DiagnosticEngine()
            let context = TestCodeGenContext(CHIRData(chir, pkg), GlobalOptions(), false, diag, arenaPackage: Some(FixturePackage(pkg, freeze: true, metadata: false)))
            context.CheckArenaEmissions()
            return
        }

        let env = HashMap<String, String>(getVariables())
        env[childKey] = "1"
        let traceKey = "CJCJ_CHIR_ARENA_CODEGEN_TRACE"
        env.remove(traceKey)
        let args = ["--filter=CGPkgContextTest.arenaEmissionsTrace", "--no-color", "--no-progress"]
        let (quietRc, _, quiet) = executeWithOutput(getCommand(), args, environment: env)
        @Assert(quietRc, 0)
        @Expect(quiet.size, 0)

        env[traceKey] = "1"
        let (traceRc, _, trace) = executeWithOutput(getCommand(), args, environment: env)
        @Assert(traceRc, 0)
        @Expect(String.fromUtf8(trace).replace("\r\n", "\n"), "CJCJ_CHIR_ARENA_CODEGEN package=trace_test emitted=0 defined=0\n")
    }
}

func TestCodeGenContext(data: CHIRData, options: GlobalOptions, incremental: Bool, diag: DiagnosticEngine,
    arenaPackage!: Option<ChirArenaPackage> = None,
    localLoweringChecker!: Option<LocalLoweringTargetChecker> = None): CGPkgContext {
    let arena = arenaPackage ?? FixturePackage(data.GetCurrentCHIRPackage(), freeze: true, metadata: false)
    let heap = ArenaNoHeapAllocChecker(diag)
    let barrier = ArenaNoWriteBarrierRecChecker(diag)
    heap.RunOnPackage(arena)
    barrier.RunOnPackage(arena)
    return CGPkgContext(data, options, incremental, arena, heap, barrier, CachedMangleMap(),
        localLoweringChecker: localLoweringChecker)
}

func TestGenPackageModules(data: CHIRData, options: GlobalOptions, incremental: Bool, diag: DiagnosticEngine,
    arenaPackage!: Option<ChirArenaPackage> = None): ArrayList<LLVMModuleHandle> {
    let arena = arenaPackage ?? FixturePackage(data.GetCurrentCHIRPackage(), freeze: true, metadata: false)
    let heap = ArenaNoHeapAllocChecker(diag)
    let barrier = ArenaNoWriteBarrierRecChecker(diag)
    heap.RunOnPackage(arena)
    barrier.RunOnPackage(arena)
    return GenPackageModules(data, options, incremental, arena, heap, barrier)
}
