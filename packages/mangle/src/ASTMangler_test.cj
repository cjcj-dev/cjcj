package cjcj::mangle

import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ASTManglerTest {
    @TestCase
    func nestedFunctionParametersHaveDistinctBoundaries(): Unit {
        let callback = FuncType()
        callback.retType = PrimitiveType("Unit")
        callback.paramTypes.add(PrimitiveType("Int32"))
        let flag = PrimitiveType("Bool")
        let separate = MangleAstType(callback) + MangleAstType(flag)
        callback.paramTypes.add(flag)
        @Expect(MangleAstType(callback) != separate)
    }

    @TestCase
    func forwardNameRejectsTruncatedFrames(): Unit {
        @Expect(ForwardName("9a", ParseState()), 0)
        @Expect(ForwardName("x2a", ParseState(), idx: 1), 1)
        @Expect(ForwardName("x2ab", ParseState(), idx: 1), 4)
    }
}
