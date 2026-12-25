package cjcj::compiler_unittest

import cjcj::frontend.CompileStage
import std.unittest.*
import std.unittest.testmacro.*

@Test
class OptionTrailingLambdaTest {
    private func CheckCall(param: String): Bool {
        return CompileSource("package trailing_option\nfunc consume(f: " + param + "): Unit {}\n" +
            "public func probe(): Unit { consume { x: Int64 => x + 1 } }",
            stage: CompileStage.SEMA).ok
    }

    @TestCase
    func optionalFunctionAcceptsTrailingLambda(): Unit {
        @Expect(CheckCall("Option<(Int64) -> Int64>"), true)
        @Expect(CheckCall("Option<Option<(Int64) -> Int64>>"), true)
    }

    @TestCase
    func plainFunctionAcceptsTrailingLambda(): Unit {
        @Expect(CheckCall("(Int64) -> Int64"), true)
    }

    @TestCase
    func optionalIntegerRejectsTrailingLambda(): Unit {
        @Expect(CheckCall("Option<Int64>"), false)
    }

    private func CheckGenericCall(signature: String): Bool {
        return CompileSource("package trailing_generic\nfunc consume" + signature + ": Unit {}\n" +
            "public func probe(): Unit { consume { => 1 } }", stage: CompileStage.SEMA).ok
    }

    @TestCase
    func unboundedGenericRejectsTrailingLambda(): Unit {
        @Expect(CheckGenericCall("<T>(value: T)"), false)
        @Expect(CompileSource("package trailing_enum\npublic func probe(): Unit { let value = Some { => 1 } }",
            stage: CompileStage.SEMA).ok, false)
    }

    @TestCase
    func genericFunctionTypeAcceptsTrailingLambda(): Unit {
        @Expect(CheckGenericCall("<T>(value: () -> T)"), true)
        @Expect(CheckGenericCall("<T>(value: Option<() -> T>)"), true)
    }
}
