package cjcj::sema.Desugar

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*

@Test
class VariadicCallTest {
    @TestCase
    func packsOnlyPositionalTailBeforeNamedArguments(): Unit {
        let call = CallExpr()
        call.baseFunc = RefExpr()
        let fixed = CreateFuncArg(RefExpr())
        let variadic = RefExpr()
        let named = CreateFuncArg(RefExpr())
        named.name = SrcIdentifier("flag")
        call.args.add(fixed)
        call.args.add(CreateFuncArg(variadic))
        call.args.add(named)
        DesugarVariadicCallExpr(call, 1)
        let packed = (call.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        @Assert(packed.args.size, 3)
        @Expect(refEq(packed.args[0], fixed))
        let arrayLit = (packed.args[1].expr.getOrThrow() as ArrayLit).getOrThrow()
        @Assert(arrayLit.children.size, 1)
        @Expect(refEq(arrayLit.children[0], variadic))
        @Expect(refEq(packed.args[2], named))
    }

    @TestCase
    func negativeFixedArityStartsPackingAtZero(): Unit {
        let call = CallExpr()
        call.baseFunc = RefExpr()
        call.args.add(CreateFuncArg(RefExpr()))
        DesugarVariadicCallExpr(call, -1)
        let packed = (call.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        @Assert(packed.args.size, 1)
        let arrayLit = (packed.args[0].expr.getOrThrow() as ArrayLit).getOrThrow()
        @Expect(arrayLit.children.size, 1)
    }
}
