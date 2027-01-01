package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.*

extend TypeChecker {
    private func SynNumTypeConvExpr(tce: TypeConvExpr, expr: Expr, primitiveType: PrimitiveType): Ty {
        let targetTy = TypeManager.GetPrimitiveTy(primitiveType.kind)
        tce.SetTy(targetTy)
        let exprTy = expr.GetTy() ?? return TcInvalid(tce)
        if (!Ty.IsTyCorrect(exprTy) || !Ty.IsTyCorrect(targetTy)) {
            return TcInvalid(tce)
        }
        let isExprNothing = (targetTy.IsRune() || targetTy.IsNumeric()) && exprTy.IsNothing()
        let isRuneToUInt32 = targetTy.kind == TypeKind.TYPE_UINT32 && exprTy.kind == TypeKind.TYPE_RUNE
        let isIntegerToRune = targetTy.kind == TypeKind.TYPE_RUNE && exprTy.IsInteger()
        let isBetweenNumeric = targetTy.IsNumeric() && exprTy.IsNumeric()
        if (isExprNothing || isRuneToUInt32 || isIntegerToRune || isBetweenNumeric) {
            return targetTy
        }
        if (!CanSkipDiag(expr)) {
            if (let Some(diag) <- impl.diag) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_numeric_convert_must_be_numeric, expr).Emit()
            }
        }
        return TcInvalid(tce)
    }

    func SynTypeConvExpr(ctx: ASTContext, tce: TypeConvExpr): Ty {
        let expr = tce.expr ?? return TcInvalid(tce)
        let node = tce.typeNode ?? return TcInvalid(tce)
        let _ = Synthesize(ctx, SynPos.EXPR_ARG, expr)
        let _ = ReplaceIdealTy(impl.typeManager, expr, diag: impl.diag)
        if (node.astKind == ASTKind.PRIMITIVE_TYPE && let Some(primitive) <- (node as PrimitiveType)) {
            return SynNumTypeConvExpr(tce, expr, primitive)
        }
        return TcInvalid(tce)
    }

    func ChkTypeConvExpr(ctx: ASTContext, targetTy: Ty, tce: TypeConvExpr): Bool {
        let ty = SynTypeConvExpr(ctx, tce)
        if (Ty.IsTyCorrect(ty) && impl.typeManager.IsSubtype(ty, targetTy)) {
            return true
        }
        if (!CanSkipDiag(tce)) {
            if (let Some(diag) <- impl.diag) { DiagMismatchedTypes(diag, tce, targetTy) }
        }
        let _ = TcInvalid(tce)
        return false
    }
}
