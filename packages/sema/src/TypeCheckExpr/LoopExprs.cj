package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::basic.DiagArgument as BasicDiagArgument
import cjcj::basic.DiagKind as BasicDiagKind
import cjcj::sema.*

extend TypeChecker {
    private func DiagnoseForInIterator(expr: Expr): Unit {
        if (CanSkipDiag(expr)) {
            return
        }
        if (let Some(diagValue) <- impl.diag) {
            let tyStr = expr.GetTy().getOrThrow().String()
            let builder = Diagnose(diagValue, expr,
                BasicDiagKind.sema_expr_in_forin_must_has_iterator, args: [BasicDiagArgument(tyStr)])
            builder.Emit()
        }
    }

    private func DiagnoseForInGuard(expr: Expr): Unit {
        if (CanSkipDiag(expr)) {
            return
        }
        if (let Some(diagValue) <- impl.diag) {
            let builder = Diagnose(diagValue, expr, BasicDiagKind.sema_wrong_forin_guard)
            builder.Emit()
        }
    }

    private func DiagnoseForInPattern(forInExpr: ForInExpr): Unit {
        if (let Some(diagValue) <- impl.diag) {
            let builder = Diagnose(diagValue, forInExpr,
                BasicDiagKind.sema_forin_pattern_must_be_irrefutable)
            builder.Emit()
        }
    }

    private func GetForInIterableTy(_: ASTContext, inTy: Ty): Ty {
        if (inTy.IsNothing()) {
            return TypeManager.GetInvalidTy()
        }
        let iterableDecl: Option<Decl> = if (let Some(manager) <- impl.importManager) {
            manager.GetCoreDecl<Decl>("Iterable")
        } else {
            None
        }
        if (let Some(genericTy) <- (inTy as GenericsTy)) {
            if (genericTy.isPlaceholder) {
                let iterableTy = iterableDecl.getOrThrow().GetTy().getOrThrow()
                if (let Some(placeholderIterableTy) <- impl.typeManager.ConstrainByCtor(genericTy, iterableTy)) {
                    return placeholderIterableTy
                } else {
                    return TypeManager.GetInvalidTy()
                }
            }
        }
        if (let Some(interfaceDecl) <- iterableDecl) {
            let interfaceTy = interfaceDecl.GetTy().getOrThrow()
            let promotedTys = Promotion(impl.typeManager).Promote(inTy, interfaceTy)
            if (!promotedTys.values.isEmpty()) {
                return promotedTys.values[0]
            }
        }
        return TypeManager.GetInvalidTy()
    }

    private func SynthesizeForInExpr(ctx: ASTContext, forInExpr: ForInExpr): Ty {
        var isWellTyped = true
        var inPatternTy: Ty = TypeManager.GetInvalidTy()
        if (let Some(inExpression) <- forInExpr.inExpression) {
            let inTy = Synthesize(ctx, SynPos.EXPR_ARG, inExpression)
            isWellTyped = Ty.IsTyCorrect(inTy) &&
                ReplaceIdealTy(impl.typeManager, inExpression, diag: impl.diag) && isWellTyped
            if (let Some(realInTy) <- inExpression.GetTy()) {
                let iterableTy = GetForInIterableTy(ctx, realInTy)
                if (Ty.IsTyCorrect(iterableTy) && !iterableTy.typeArgs.isEmpty()) {
                    inPatternTy = iterableTy.typeArgs[0]
                } else {
                    isWellTyped = false
                    DiagnoseForInIterator(inExpression)
                }
            } else {
                isWellTyped = false
                DiagnoseForInIterator(inExpression)
            }
        } else {
            isWellTyped = false
        }
        if (let Some(pattern) <- forInExpr.pattern) {
            let patternOk = ChkPattern(impl.typeManager, ctx, inPatternTy, pattern, isPatternInMatch: false,
                exprChecker: Some({ patternExpectedTy: Ty, patternExpr: Expr =>
                    Check(ctx, patternExpectedTy, patternExpr)
                }), refInferer: Some({ refExpr: RefExpr => InferRefExpr(ctx, refExpr) }), diag: impl.diag)
            isWellTyped = patternOk && isWellTyped
            // Bind the loop variables before the body is checked, so calls in the body see the mode of
            // the iterated value (an element of a `@local!` collection is `@local!`).
            if (localModeEnabled && patternOk && (let Some(inExpression) <- forInExpr.inExpression)) {
                let receiver = GetCurFuncBody(ctx, inExpression.scopeName).flatMap({ b => b.funcDecl })
                    .map({ fd => GetReceiverMode(fd) }) ?? ASTMode.NOT
                BindPatternMode(pattern, BindingResultMode(impl.typeManager, inExpression, receiver) ?? ASTMode.NOT)
            }
        } else {
            isWellTyped = false
        }
        if (let Some(patternGuard) <- forInExpr.patternGuard) {
            if (!Check(ctx, TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN), patternGuard)) {
                isWellTyped = false
                DiagnoseForInGuard(patternGuard)
            }
        }
        if (let Some(body) <- forInExpr.body) {
            isWellTyped = Ty.IsTyCorrect(SynthesizeBlock(ctx, SynPos.UNUSED, body)) && isWellTyped
        } else {
            isWellTyped = false
        }
        if (let Some(pattern2) <- forInExpr.pattern) {
            if (!IsIrrefutablePattern(pattern2)) {
                isWellTyped = false
                DiagnoseForInPattern(forInExpr)
            }
        }
        let ty = if (isWellTyped) {
            TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        } else {
            TypeManager.GetInvalidTy()
        }
        forInExpr.SetTy(ty)
        return ty
    }

    public func ChkWhileExpr(ctx: ASTContext, target: Ty, we: WhileExpr): Bool {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        var isWellTyped = impl.typeManager.IsSubtype(unitTy, target)
        if (!isWellTyped) {
            if (let Some(diag) <- impl.diag) { DiagMismatchedTypesWithFoundTy(diag, we, target, unitTy) }
        }
        isWellTyped = Ty.IsTyCorrect(SynWhileExpr(ctx, we)) && isWellTyped
        return isWellTyped
    }

    public func SynWhileExpr(ctx: ASTContext, we: WhileExpr): Ty {
        if ((let None <- we.condExpr) || (let None <- we.body)) {
            return TcInvalid(we)
        }
        var isWellTyped = CheckConditionWithBindings(ctx, we.condExpr.getOrThrow(), false)
        isWellTyped = Ty.IsTyCorrect(Synthesize(ctx, SynPos.UNUSED, we.body.getOrThrow())) && isWellTyped
        let ty = if (isWellTyped) { TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT) }
            else { TypeManager.GetInvalidTy() }
        we.SetTy(ty)
        return ty
    }

    public func ChkDoWhileExpr(ctx: ASTContext, target: Ty, dwe: DoWhileExpr): Bool {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        var isWellTyped = impl.typeManager.IsSubtype(unitTy, target)
        if (!isWellTyped) {
            if (let Some(diag) <- impl.diag) { DiagMismatchedTypesWithFoundTy(diag, dwe, target, unitTy) }
        }
        isWellTyped = Ty.IsTyCorrect(SynDoWhileExpr(ctx, dwe)) && isWellTyped
        return isWellTyped
    }

    public func SynDoWhileExpr(ctx: ASTContext, dwe: DoWhileExpr): Ty {
        if ((let None <- dwe.body) || (let None <- dwe.condExpr)) {
            return TcInvalid(dwe)
        }
        var isWellTyped = Ty.IsTyCorrect(Synthesize(ctx, SynPos.UNUSED, dwe.body.getOrThrow()))
        isWellTyped = CheckConditionWithBindings(ctx, dwe.condExpr.getOrThrow(), false) && isWellTyped
        let ty = if (isWellTyped) { TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT) }
            else { TypeManager.GetInvalidTy() }
        dwe.SetTy(ty)
        return ty
    }

    public func SynForInExpr(ctx: ASTContext, fie: ForInExpr): Ty {
        return SynthesizeForInExpr(ctx, fie)
    }

    public func ChkForInExpr(ctx: ASTContext, target: Ty, fie: ForInExpr): Bool {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        var isWellTyped = impl.typeManager.IsSubtype(unitTy, target)
        if (!isWellTyped) {
            if (let Some(diag) <- impl.diag) { DiagMismatchedTypesWithFoundTy(diag, fie, target, unitTy) }
        }
        isWellTyped = Ty.IsTyCorrect(SynForInExpr(ctx, fie)) && isWellTyped
        if (!isWellTyped) { fie.SetTy(TypeManager.GetInvalidTy()) }
        return isWellTyped
    }
}
