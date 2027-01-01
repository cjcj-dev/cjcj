package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.*
import cjcj::sema.Desugar.*

internal func HasTupleEqualityOperands(be: BinaryExpr): Bool {
    if (be.op != TokenKind.EQUAL && be.op != TokenKind.NOTEQ) {
        return false
    }
    if (let Some(leftExpr) <- be.leftExpr) {
        if (let Some(rightExpr) <- be.rightExpr) {
            if (let Some(leftTy) <- leftExpr.GetTy()) {
                if (let Some(rightTy) <- rightExpr.GetTy()) {
                    return leftTy.IsTuple() && rightTy.IsTuple()
                }
            }
        }
    }
    return false
}

private func HasSideEffect(expr: Expr): Bool {
    return expr.astKind != ASTKind.TUPLE_LIT && expr.astKind != ASTKind.REF_EXPR
}

private func CloneExprOrInvalid(expr: Expr): Option<Expr> {
    return ASTCloner.Clone(expr) as Expr
}

private func GetTupleElements(expr: Expr): ArrayList<Expr> {
    let elements = ArrayList<Expr>()
    if (let Some(tupleLit) <- (expr as TupleLit)) {
        for (child in tupleLit.children) {
            if (let Some(clonedChild) <- CloneExprOrInvalid(child)) {
                elements.add(clonedChild)
            }
        }
        return elements
    }
    let exprTy = expr.GetTy() ?? TypeManager.GetInvalidTy()
    if (let Some(tupleTy) <- (exprTy as TupleTy)) {
        let int64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let hasSideEffect = HasSideEffect(expr)
        var mapExpr: Option<Expr> = None
        for (idx in 0..tupleTy.typeArgs.size) {
            if (let Some(clonedBase) <- CloneExprOrInvalid(expr)) {
                if (hasSideEffect) {
                    if (let None <- mapExpr) {
                        mapExpr = clonedBase
                    }
                    clonedBase.mapExpr = mapExpr
                }
                let tupleAccess = SubscriptExpr()
                tupleAccess.isTupleAccess = true
                tupleAccess.baseExpr = clonedBase
                let indexExpr = CreateLitConstExpr(LitConstKind.INTEGER, "${idx}", int64Ty)
                tupleAccess.indexExprs.add(indexExpr)
                tupleAccess.SetTy(tupleTy.typeArgs[idx])
                tupleAccess.curFile = expr.curFile
                elements.add(tupleAccess)
            }
        }
    }
    return elements
}

private func GetDesugaredBinaryExprArgTys(be: BinaryExpr): (String, String) {
    let callExpr = (be.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
    let memberAccess = (callExpr.baseFunc.getOrThrow() as MemberAccess).getOrThrow()
    let baseTy = memberAccess.baseExpr.getOrThrow().GetTy().getOrThrow()
    let argumentTy = callExpr.args[0].expr.getOrThrow().GetTy().getOrThrow()
    return (baseTy.String(), argumentTy.String())
}

internal func CheckTupleCanEqual(_: TypeManager, be: BinaryExpr, leftTy: Ty, rightTy: Ty,
    synthesizer: BinaryOperandSynthesizer, diag: Option<BasicDiagnosticEngine>): Bool {
    if (let Some(leftTuple) <- (leftTy as TupleTy)) {
        if (let Some(rightTuple) <- (rightTy as TupleTy)) {
            if (leftTuple.typeArgs.size != rightTuple.typeArgs.size) {
                if (let Some(diagValue) <- diag) {
                    DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_tuple_cmp_not_supported, be, arguments: [TokenKindLiteral(be.op), leftTuple.String(),
                            rightTuple.String()]).Emit()
                }
                be.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
                be.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            let leftExpr = be.leftExpr.getOrThrow()
            let rightExpr = be.rightExpr.getOrThrow()
            let leftElements = GetTupleElements(leftExpr)
            let rightElements = GetTupleElements(rightExpr)
            if (leftElements.size != leftTuple.typeArgs.size || rightElements.size != rightTuple.typeArgs.size) {
                be.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            let boolTy = TcBoolTy()
            var tupleCmpExpr: Expr = CreateLitConstExpr(LitConstKind.BOOL,
                if (be.op == TokenKind.EQUAL) { "true" } else { "false" }, boolTy)
            let connectionOp = if (be.op == TokenKind.EQUAL) { TokenKind.AND } else { TokenKind.OR }
            for (idx in 0..leftElements.size) {
                let elementCmpExpr = CreateBinaryExpr(leftElements[idx], rightElements[idx], be.op)
                elementCmpExpr.EnableAttr(Attribute.IMPLICIT_ADD)
                CopyBasicInfo(be, elementCmpExpr)
                var returnTy: Ty = TypeManager.GetInvalidTy()
                try (ds = DiagSuppressor(diag)) {
                    returnTy = synthesizer(elementCmpExpr)
                }
                if (!Ty.IsTyCorrect(returnTy)) {
                    if (let Some(diagValue) <- diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_tuple_cmp_not_supported, be, arguments: [TokenKindLiteral(be.op), leftTuple.String(),
                                rightTuple.String()]).Emit()
                    }
                    be.SetTy(TypeManager.GetInvalidTy())
                    return false
                }
                if (!returnTy.IsBoolean()) {
                    let argumentTys = GetDesugaredBinaryExprArgTys(elementCmpExpr)
                    if (let Some(diagValue) <- diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_tuple_element_cmp_not_bool, be, arguments: [TokenKindLiteral(be.op), argumentTys[0],
                                argumentTys[1]]).Emit()
                    }
                    be.SetTy(TypeManager.GetInvalidTy())
                    return false
                }
                let connectionExpr = CreateBinaryExpr(tupleCmpExpr, elementCmpExpr, connectionOp)
                connectionExpr.SetTy(boolTy)
                tupleCmpExpr = connectionExpr
            }
            if (HasSideEffect(leftExpr) || HasSideEffect(rightExpr)) {
                tupleCmpExpr.EnableAttr(Attribute.SIDE_EFFECT)
            }
            be.SetTy(boolTy)
            be.desugarExpr = tupleCmpExpr
            return true
        }
    }
    be.SetTy(TypeManager.GetInvalidTy())
    return false
}
