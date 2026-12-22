package cjcj::sema.Desugar.AfterTypeCheck

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*

public func DesugarIsExpr(typeManager: TypeManager, expr: IsExpr): Unit {
    if (!Ty.IsTyCorrect(expr.GetTy())) {
        return
    }
    if (let Some(resultTy) <- expr.GetTy()) {
        if (!resultTy.IsBoolean()) {
            return
        }
    }
    if (let Some(_) <- expr.desugarExpr) {
        return
    }
    if (let Some(left) <- expr.leftExpr) {
        if (let Some(typeNode) <- expr.isType) {
            if (let Some(boolTy) <- expr.GetTy()) {
                if (let Some(selectorTy) <- left.GetTy()) {
                    let trueExpr = CreateLitConstExpr(LitConstKind.BOOL, "true", boolTy)
                    trueExpr.begin = expr.isPos
                    let falseExpr = CreateLitConstExpr(LitConstKind.BOOL, "false", boolTy)
                    falseExpr.begin = expr.isPos
                    let wildcard = WildcardPattern()
                    let typePattern = CreateRuntimePreparedTypePattern(typeManager, wildcard, typeNode, left)
                    wildcard.resolvedMode = typeNode.resolvedMode
                    typePattern.resolvedMode = typeNode.resolvedMode
                    let matchCases = ArrayList<MatchCase>()
                    matchCases.add(CreateTypeTestCase(typePattern, trueExpr, expr.resolvedMode))
                    let falseWildcard = WildcardPattern()
                    falseWildcard.SetTy(selectorTy)
                    falseWildcard.resolvedMode = left.resolvedMode
                    matchCases.add(CreateTypeTestCase(falseWildcard, falseExpr, expr.resolvedMode))
                    let matchExpr = CreateMatchExpr(left, matchCases, boolTy, SugarKind.IS)
                    matchExpr.resolvedMode = expr.resolvedMode
                    AddCurFile(matchExpr, file: expr.curFile)
                    expr.desugarExpr = matchExpr
                }
            }
        }
    }
}
