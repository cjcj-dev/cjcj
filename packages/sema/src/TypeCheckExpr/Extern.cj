package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as Diag
import cjcj::basic.DiagnosticEngine as Engine
import cjcj::sema.*

internal func CheckExternRuntime(diag: Engine, node: Node, ty: Ty): Bool {
    if (!ty.TypeArgAt(0).IsNothing()) { return true }
    DiagnoseRefactor(diag, Diag.sema_cannot_instantiated_by_incomplete_type, node,
        arguments: ["T", "'Nothing'"]).Emit()
    return false
}

internal func CheckExternIndex(diag: Engine, se: SubscriptExpr): Bool {
    if (se.indexExprs.size == 1) { return true }
    DiagnoseRefactor(diag, Diag.sema_extern_subscript_multiple_indices, se).Emit()
    return false
}

internal func CheckExternMember(diag: Engine, ma: MemberAccess): Bool {
    if ((ma.GetTypeArgumentsOrNone()?.size ?? 0) == 0) { return true }
    DiagnoseRefactor(diag, Diag.sema_extern_member_type_arguments, ma).Emit()
    return false
}

extend TypeChecker {
    // Keep the operand's own type until overload resolution has selected a concrete runtime.
    internal func CheckExternConversion(ctx: ASTContext, target: Ty, expr: Expr): Bool {
        typeCheckExprClearTargetType(ctx, expr)
        let ty = Synthesize(ctx, SynPos.EXPR_ARG, expr)
        if (!Ty.IsTyCorrect(ty) || !ReplaceIdealTy(impl.typeManager, expr, diag: impl.diag)) { return false }
        let value = impl.typeManager.TryGreedySubst(expr.GetTy().getOrThrow())
        expr.SetTy(value)
        if (!Ty.IsTyCorrect(value) || value.HasPlaceholder()) { return false }
        if (target.HasPlaceholder()) {
            return !IsCoreExternType(value) || impl.typeManager.IsSubtype(value, target)
        }
        return value.IsNothing() || impl.typeManager.IsSubtype(value, target) ||
            CheckExternRuntime(impl.diag.getOrThrow(), expr, target)
    }

    internal func CheckExternCall(ctx: ASTContext, target: Option<Ty>, ce: CallExpr): Bool {
        let ty = ce.baseFunc.getOrThrow().GetTy().getOrThrow()
        let diag = impl.diag.getOrThrow()
        var ok = CheckExternRuntime(diag, ce, ty)
        for (arg in ce.args) {
            if (!arg.name.Empty()) {
                DiagnoseRefactor(diag, Diag.sema_unsupport_named_argument, arg).Emit()
                ok = false
            }
            if (arg.withInout) {
                DiagnoseRefactor(diag, Diag.sema_inout_can_only_used_in_cfunc_calling, arg).Emit()
                ok = false
            }
            ok = Ty.IsTyCorrect(SynthesizeFuncArg(ctx, arg)) &&
                ReplaceIdealTy(impl.typeManager, arg.expr.getOrThrow(), diag: impl.diag) &&
                ReplaceIdealTy(impl.typeManager, arg, diag: impl.diag) && ok
        }
        if (ok && let Some(expected) <- target && !impl.typeManager.IsSubtype(ty, expected)) {
            DiagMismatchedTypesWithFoundTy(diag, ce, expected, ty)
            ok = false
        }
        ce.SetTy(if (ok) { ty } else { TypeManager.GetInvalidTy() })
        return ok
    }

    internal func SynExternUpdate(ctx: ASTContext, ae: AssignExpr): Option<Ty> {
        let left = ae.leftValue ?? return None
        let right = ae.rightExpr ?? return None
        let receiver = match (left) {
            case ma: MemberAccess where ma.target.isNone() => ma.baseExpr
            case se: SubscriptExpr where se.desugarExpr.isNone() => se.baseExpr
            case _ => None<Expr>
        } ?? return None
        // Probe the receiver before trying the overloaded subscript setter. A failed probe
        // belongs to the normal assignment checker, which supplies the contextual diagnostics.
        try (ds = DiagSuppressor(impl.diag)) {
            if (!Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, receiver))) { return None }
            ds.ReportDiag()
        }
        if (!IsExternValue(receiver)) { return None }
        let ty = receiver.GetTy().getOrThrow()
        let diag = impl.diag.getOrThrow()
        var ok = CheckExternRuntime(diag, ae, ty)
        if (ae.op == TokenKind.AND_ASSIGN || ae.op == TokenKind.OR_ASSIGN) {
            DiagnoseRefactor(diag, Diag.sema_type_incompatible, ae, arguments: ["compound assignment"]).Emit()
            ok = false
        }
        if (let Some(ma) <- (left as MemberAccess)) {
            ok = CheckExternMember(diag, ma) && ok
        } else if (let Some(se) <- (left as SubscriptExpr)) {
            ok = CheckExternIndex(diag, se) && ok
            for (index in se.indexExprs) {
                ok = Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, index)) &&
                    ReplaceIdealTy(impl.typeManager, index, diag: impl.diag) && ok
            }
        }
        ok = Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, right)) &&
            ReplaceIdealTy(impl.typeManager, right, diag: impl.diag) && ok
        left.SetTy(ty)
        ae.SetTy(if (ok) { TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT) } else { TypeManager.GetInvalidTy() })
        return ae.GetTy()
    }
}
