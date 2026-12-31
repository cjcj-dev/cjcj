package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::sema.{SynQuestSugarMatchCaseBody, TypeManager}
import cjcj::sema.LegalityOfUsage.SetFuncBodyCaptureKind
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ExpressionRecoveryTest {
    private let tm = TypeManager()
    private let ctx = ASTContext(Package())
    private let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)

    private func call(body: FuncBody): CallExpr {
        let fn = FuncDecl()
        fn.funcBody = body
        return CreateCallExpr(CreateRefExpr(fn), ArrayList<FuncArg>())
    }

    private func capturing(variable: VarDecl): CallExpr {
        let body = FuncBody()
        body.captureKind = CaptureKind.CAPTURE_VAR
        body.AddCapturedVar(CreateRefExpr(variable))
        return call(body)
    }

    @TestCase
    func transitiveCaptureSurvivesParentFilteringInBothOrders(): Unit {
        for (localFirst in [true, false]) {
            let localVar = VarDecl()
            localVar.isVar = true
            let escaping = VarDecl()
            escaping.isVar = true
            let nested = FuncBody()
            let block = Block()
            block.body.add(capturing(if (localFirst) { localVar } else { escaping }))
            block.body.add(capturing(if (localFirst) { escaping } else { localVar }))
            nested.body = block
            SetFuncBodyCaptureKind(nested)
            let parent = FuncBody()
            let outer = Block()
            outer.body.add(localVar)
            outer.body.add(call(nested))
            parent.body = outer
            SetFuncBodyCaptureKind(parent)
            @Expect(nested.capturedVars.size, 2)
            @Expect(parent.capturedVars.size, 1)
            @Expect(parent.capturedVars.any({ r => r.GetTarget() == Some(escaping) }))
        }
    }

    @TestCase
    func capturesOuterLocalWithoutScopeSymbol(): Unit {
        let variable = VarDecl()
        variable.outerDecl = FuncDecl()
        variable.scopeLevel = 1u32
        variable.isVar = true
        let inner = FuncBody()
        inner.scopeLevel = 2u32
        let reference = CreateRefExpr(variable)
        TypeChecker(None).SetCaptureKind(ctx, reference, inner)
        @Expect(variable.TestAttr(Attribute.IS_CAPTURE))
        @Expect(inner.capturedVars.any({ r => refEq(r, reference) }))
    }

    @TestCase
    func invalidThrowOperandInvalidatesNode(): Unit {
        let expr = ThrowExpr()
        let operand = RefExpr()
        operand.SetTy(TypeManager.GetInvalidTy())
        expr.expr = operand
        @Expect(SynThrowExpr(tm, expr).IsInvalid())
        @Expect(expr.GetTy().getOrThrow().IsInvalid())
    }

    @TestCase
    func rejectedSecondActionInvalidatesOptionalMatch(): Unit {
        let option = EnumDecl()
        option.identifier = SrcIdentifier("Option")
        option.fullPackageName = "std.core"
        let selector = RefExpr()
        selector.SetTy(tm.GetEnumTy(option, typeArgs: [intTy]))
        let expr = MatchExpr()
        expr.selector = selector
        for (_ in 0..2) {
            let arm = MatchCase()
            arm.patterns.add(WildcardPattern())
            arm.exprOrDecls = Block()
            expr.matchCases.add(arm)
        }
        let result = SynQuestSugarMatchCaseBody(tm, ctx, None, expr,
            exprSynthesizer: Some({ _: Expr => intTy }), exprChecker: Some({ _: Ty, _: Expr => false }))
        @Expect(expr.matchCases[0].GetTy() == Some(intTy))
        @Expect(expr.matchCases[1].GetTy().getOrThrow().IsInvalid())
        @Expect(result.IsInvalid() && expr.GetTy().getOrThrow().IsInvalid())
    }

    @TestCase
    func missingInterpolationBlockInvalidatesLiteral(): Unit {
        let literal = LitConstExpr()
        let parts = StrInterpolationExpr()
        parts.strPartExprs.add(InterpolationExpr())
        literal.siExpr = parts
        let result = SynLitConstStringExpr(literal, stringTy: intTy, toStringTy: intTy, typeManager: tm,
            synthesizer: Some({ _: Block => intTy }), checker: Some({ _: Ty, _: Expr => true }))
        @Expect(result.IsInvalid())
    }

    @TestCase
    func placeholderWithoutCoreIterableInvalidatesLoop(): Unit {
        let placeholder = GenericsTy("T", GenericParamDecl())
        placeholder.isPlaceholder = true
        let input = RefExpr()
        input.SetTy(placeholder)
        ctx.SkipSynForCorrectTy(input)
        let loop = ForInExpr()
        loop.inExpression = input
        loop.pattern = WildcardPattern()
        loop.body = Block()
        @Expect(TypeChecker(None).SynForInExpr(ctx, loop).IsInvalid())
    }
}
