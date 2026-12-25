package cjcj::compiler_unittest

import cjcj::frontend.CompileStage
import std.unittest.*
import std.unittest.testmacro.*

// The frontend drains CHIR diagnostics after the stage, so only the total is observable.
private func CountWarnings(code: String): UInt64 {
    let result = CompileSource(code, stage: CompileStage.CHIR)
    @Assert(result.ok)
    return result.diag.GetWarningCount()
}

@Test
class DeadCodeWarningsTest {
    @TestCase
    func nothingVariableIsReportedUnused(): Unit {
        // Unused 'main' (library output), unreachable expression, unused variable 'a'.
        let code = """
            package nothing_variable
            main(): Int64 {
                var a = return 0
                return 1
            }
            """
        @Expect(CountWarnings(code), 3u64)
    }

    @TestCase
    func parametersNextToNothingAreReportedUnused(): Unit {
        // Unused 'main' and parameters 'b' and 'c'; the rest report unreachable code.
        let code = """
            package nothing_parameter
            func f(a: Nothing, b: Int64, c: Int64): Unit {}
            main(): Int64 {
                f(return 0, 1, 2)
                return 1
            }
            """
        @Expect(CountWarnings(code), 7u64)
    }
}
