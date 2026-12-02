package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{CHIRBuilder, CHIRContext, ChirArenaPackage, NoHeapAllocChecker, NoWriteBarrierRecChecker}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.GlobalOptions
import std.collection.HashMap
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
            let context = CGPkgContext(CHIRData(chir, pkg), GlobalOptions(), false, NoHeapAllocChecker(diag),
                NoWriteBarrierRecChecker(diag), CachedMangleMap(), arenaPackage: Some(ChirArenaPackage.BuildFromLegacyPackage(pkg)))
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
