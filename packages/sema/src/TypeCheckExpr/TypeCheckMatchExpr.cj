package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.*
import cjcj::sema.Desugar.*

private func CheckMatchExprSetTy(me: MatchExpr, target: Ty, typeManager: TypeManager,
    matchCaseTys: TySet): Unit {
    if (matchCaseTys.Contains(target)) {
        me.SetTy(target)
        return
    }
    let joinRes = JoinAsVisibleTy(typeManager, matchCaseTys, curFile: me.curFile)
    match (joinRes) {
        case ErrOrTy.TY(joinedTy) => me.SetTy(joinedTy)
        case ErrOrTy.ERR(_) => me.SetTy(target)
    }
}

extend TypeChecker {
    func SynMatchExpr(ctx: ASTContext, me: MatchExpr): Ty {
        if (let Some(selector) <- me.selector) {
            let _ = Synthesize(ctx, SynPos.NONE, selector)
            let _ = ReplaceIdealTy(impl.typeManager, selector, diag: impl.diag)
            return SynMatchExprHasSelector(impl.typeManager, ctx, impl.diag, me,
                exprChecker: Some({ target: Ty, expr: Expr => Check(ctx, target, expr) }),
                exprSynthesizer: Some({ expr: Expr => Synthesize(ctx, SynPos.NONE, expr) }),
                desugarCallExpr: Some({ callExpr: CallExpr => DesugarCallExpr(callExpr) }),
                refInferer: Some({ refExpr: RefExpr => InferRefExpr(ctx, refExpr) }))
        }
        return SynMatchExprNoSelector(ctx, me)
    }

    func ChkMatchExpr(ctx: ASTContext, target: Ty, me: MatchExpr): Bool {
        if (let Some(selector) <- me.selector) {
            let _ = Synthesize(ctx, SynPos.EXPR_ARG, selector)
            return ChkMatchExprHasSelector(impl.typeManager, ctx, impl.diag, target, me,
                exprChecker: Some({ target2: Ty, expr: Expr => Check(ctx, target2, expr) }),
                desugarCallExpr: Some({ callExpr: CallExpr => DesugarCallExpr(callExpr) }),
                refInferer: Some({ refExpr: RefExpr => InferRefExpr(ctx, refExpr) }))
        }
        return ChkMatchExprNoSelector(ctx, target, me)
    }

    func SynMatchCaseNoSelector(ctx: ASTContext, mco: MatchCaseOther): Ty {
        let matchExpr = mco.matchExpr.getOrThrow()
        if (let Some(wildcard) <- (matchExpr as WildcardExpr)) {
            wildcard.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
        } else if (!Check(ctx, TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN), matchExpr)) {
            matchExpr.SetTy(TypeManager.GetInvalidTy())
        }

        let ty = Synthesize(ctx, SynPos.EXPR_ARG, mco.exprOrDecls.getOrThrow())
        mco.SetTy(ty)
        return ty
    }

    func ChkMatchCaseNoSelector(ctx: ASTContext, target: Ty, mco: MatchCaseOther): Bool {
        var ret = true
        let matchExpr = mco.matchExpr.getOrThrow()
        if (let Some(wildcard) <- (matchExpr as WildcardExpr)) {
            wildcard.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
        } else if (!Check(ctx, TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN), matchExpr)) {
            matchExpr.SetTy(TypeManager.GetInvalidTy())
            ret = false
        }

        let exprOrDecls = mco.exprOrDecls.getOrThrow()
        if (Check(ctx, target, exprOrDecls)) {
            mco.SetTy(exprOrDecls.GetTy().getOrThrow())
        } else {
            mco.SetTy(TypeManager.GetInvalidTy())
            ret = false
        }
        return ret
    }

    func SynMatchExprNoSelector(ctx: ASTContext, me: MatchExpr): Ty {
        let matchCaseTys = TySet()
        var hasInvalidCase = false
        for (mco in me.matchCaseOthers) {
            let ty = SynMatchCaseNoSelector(ctx, mco)
            if (!Ty.IsTyCorrect(ty)) {
                hasInvalidCase = true
            } else {
                matchCaseTys.Add(ty)
            }
        }
        if (hasInvalidCase) {
            return TcInvalid(me)
        }

        let joinRes = JoinAsVisibleTy(impl.typeManager, matchCaseTys, curFile: me.curFile)
        let (optErrs, joinedMeTy) = SetJoinedType(me.GetTy() ?? TypeManager.GetInvalidTy(), joinRes)
        me.SetTy(joinedMeTy)
        if (let Some(errMsg) <- optErrs) {
            if (let Some(diag) <- impl.diag) {
                let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_type_incompatible, me, arguments: ["MatchCase"])
                builder.AddNote(errMsg)
                builder.Emit()
            }
        }

        if (!CheckMatchExprNoSelectorExhaustiveness(me, diag: impl.diag)) {
            return TcInvalid(me)
        }
        return joinedMeTy
    }

    func ChkMatchExprNoSelector(ctx: ASTContext, target: Ty, me: MatchExpr): Bool {
        var isWellTyped = true
        let matchCaseTys = TySet()
        for (mco in me.matchCaseOthers) {
            if (!ChkMatchCaseNoSelector(ctx, target, mco)) {
                isWellTyped = false
            } else {
                matchCaseTys.Add(mco.GetTy().getOrThrow())
            }
        }

        if (isWellTyped) {
            CheckMatchExprSetTy(me, target, impl.typeManager, matchCaseTys)
            if (!CheckMatchExprNoSelectorExhaustiveness(me, diag: impl.diag)) {
                isWellTyped = false
            }
        }
        me.SetTy(if (isWellTyped) { me.GetTy().getOrThrow() } else { TypeManager.GetInvalidTy() })
        return isWellTyped
    }
}
