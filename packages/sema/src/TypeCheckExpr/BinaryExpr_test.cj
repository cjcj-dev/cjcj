package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::sema.*
import std.unittest.*
import std.unittest.testmacro.*

private func binaryWithOperands(op: TokenKind): BinaryExpr {
    let expr = BinaryExpr()
    expr.op = op
    expr.leftExpr = RefExpr()
    expr.rightExpr = RefExpr()
    return expr
}

@Test
class BinaryExprCallbacksTest {
    @TestCase
    func missingSynthesizerFailsSynthesis(): Unit {
        @Expect(!Ty.IsTyCorrect(SynBinaryExpr(TypeManager(), binaryWithOperands(TokenKind.LSHIFT))))
    }

    @TestCase
    func logicalSynthesisNeedsChecker(): Unit {
        let tm = TypeManager()
        @Expect(!Ty.IsTyCorrect(SynBinaryExpr(tm, binaryWithOperands(TokenKind.AND))))
        @Expect(SynBinaryExpr(tm, binaryWithOperands(TokenKind.AND), checker: { _, _ => true }).IsBoolean())
    }

    @TestCase
    func logicalCheckNeedsChecker(): Unit {
        @Expect(!ChkBinaryExpr(TypeManager(), TypeManager.GetBoolTy(), binaryWithOperands(TokenKind.OR)))
    }

    @TestCase
    func flowSynthesisNeedsContext(): Unit {
        @Expect(!Ty.IsTyCorrect(SynBinaryExpr(TypeManager(), binaryWithOperands(TokenKind.PIPELINE))))
    }

    @TestCase
    func flowSynthesisNeedsSynthesizer(): Unit {
        let expr = binaryWithOperands(TokenKind.PIPELINE)
        @Expect(!Ty.IsTyCorrect(SynBinaryExpr(TypeManager(), expr, ctx: ASTContext(Package("probe")))))
    }

    @TestCase
    func flowCheckNeedsAllDependencies(): Unit {
        let tm = TypeManager()
        let target = TypeManager.GetBoolTy()
        let ctx = ASTContext(Package("probe"))
        let syn: BinaryOperandSynthesizer = { _ => target }
        let chk: BinaryOperandChecker = { _, _ => true }
        @Expect(!ChkBinaryExpr(tm, target, binaryWithOperands(TokenKind.PIPELINE), ctx: ctx, synthesizer: syn))
        @Expect(!ChkBinaryExpr(tm, target, binaryWithOperands(TokenKind.PIPELINE), ctx: ctx, checker: chk))
        @Expect(!ChkBinaryExpr(tm, target, binaryWithOperands(TokenKind.PIPELINE), synthesizer: syn, checker: chk))
    }
}
