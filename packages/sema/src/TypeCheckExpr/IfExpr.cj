package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.*

// C++ src/Sema/TypeCheckExpr/IfExpr.cpp:99-114.
private func CollectVariables(ctx: ASTContext, node: Node): ArrayList<Node> {
    let varPatterns = ArrayList<Node>()
    let _ = Walker(node, visitPre: { current: Node =>
        let isVarPattern = current.astKind == ASTKind.VAR_PATTERN ||
            (current.astKind == ASTKind.VAR_OR_ENUM_PATTERN &&
                !IsVisibleEnumConstructor(ctx, current, (current as VarOrEnumPattern).getOrThrow().identifier.Val()))
        if (isVarPattern) {
            varPatterns.add(current)
            return VisitAction.SKIP_CHILDREN
        }
        return VisitAction.WALK_CHILDREN
    }).Walk()
    return varPatterns
}

extend TypeChecker {
    private func PropagateCtxExpr(pattern: Pattern, initializer: Expr): Unit {
        let walker = Walker(pattern, visitPre: { node: Node =>
            if (let Some(varPattern) <- (node as VarPattern)) {
                varPattern.ctxExpr = initializer
            }
            if (let None <- (node as Pattern)) {
                return VisitAction.SKIP_CHILDREN
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }

    // Collector assigns condition/then and loop-body declarations their own lexical scope.
    // Keep them for ASTContext's lifetime: after-typecheck desugaring (std.ast.Token
    // -> refreshPos) typechecks generated calls in that same scope. Lookup walks
    // ancestors only, so else branches and following code cannot see these child scopes.
    private func BindCollectedConditionDecls(ctx: ASTContext, patterns: ArrayList<Pattern>): Unit {
        let collected = ArrayList<Decl>()
        CollectPatternBindings(patterns, collected)
        for (decl in collected) {
            BindLocalDeclIfAbsent(ctx, decl)
        }
    }

    private func CheckLetPatternCondition(ctx: ASTContext, letPattern: LetPatternDestructor,
        suppressIntroducingVariableError: Bool): Bool {
        if (let None <- letPattern.initializer) {
            let _ = TcInvalid(letPattern)
            return false
        }
        let initializer = letPattern.initializer.getOrThrow()
        for (pattern in letPattern.patterns) {
            pattern.ctxExpr = initializer
            PropagateCtxExpr(pattern, initializer)
        }
        let synthesized = Synthesize(ctx, SynPos.EXPR_ARG, initializer)
        let selectorTy = if (Ty.IsTyCorrect(initializer.GetTy())) {
            TcReplaceIdeal(impl.typeManager, initializer)
        } else {
            initializer.GetTy() ?? synthesized
        }
        if (!ChkPatternsSameASTKind(ctx, letPattern.patterns, diag: impl.diag)) {
            let _ = TcInvalid(letPattern)
            return false
        }
        var good = !suppressIntroducingVariableError &&
            ChkNoVarPatternInOrPattern(ctx, letPattern.patterns, diag: impl.diag)
        var subpatternsGood = true
        for (pattern in letPattern.patterns) {
            subpatternsGood = ChkPattern(impl.typeManager, ctx, selectorTy, pattern, diag: impl.diag,
                exprChecker: Some({ target: Ty, expr: Expr =>
                    Check(ctx, target, expr)
                }), refInferer: Some({ refExpr: RefExpr => InferRefExpr(ctx, refExpr) })) && subpatternsGood
            if (localModeEnabled) {
                let receiver = GetCurFuncBody(ctx, initializer.scopeName).flatMap({ b => b.funcDecl })
                    .map({ fd => GetReceiverMode(fd) }) ?? ASTMode.NOT
                BindPatternMode(pattern, BindingResultMode(impl.typeManager, initializer, receiver) ?? ASTMode.NOT)
            }
        }
        if (Ty.IsTyCorrect(selectorTy) && subpatternsGood) {
            letPattern.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
            BindCollectedConditionDecls(ctx, letPattern.patterns)
            return good
        }
        let _ = TcInvalid(letPattern)
        return false
    }

    internal func CheckConditionWithBindings(ctx: ASTContext, expr: Expr,
        suppressIntroducingVariableError: Bool): Bool {
        if (let Some(letPattern) <- (expr as LetPatternDestructor)) {
            return CheckLetPatternCondition(ctx, letPattern, suppressIntroducingVariableError)
        }
        if (let Some(parenExpr) <- (expr as ParenExpr)) {
            if (let Some(inner) <- parenExpr.expr) {
                let ok = CheckConditionWithBindings(ctx, inner, suppressIntroducingVariableError)
        parenExpr.SetTy(inner.GetTy().getOrThrow())
                return ok
            }
            let _ = TcInvalid(parenExpr)
            return false
        }
        if (let Some(binaryExpr) <- (expr as BinaryExpr)) {
            if (IsCondition(binaryExpr) &&
                (binaryExpr.op == TokenKind.AND || binaryExpr.op == TokenKind.OR)) {
                var suppressChildren = suppressIntroducingVariableError
                if (!suppressChildren && binaryExpr.op == TokenKind.OR) {
                    let vars = CollectVariables(ctx, binaryExpr)
                    if (!vars.isEmpty()) {
                        let builder = DiagnoseRefactor(impl.diag.getOrThrow(),
                            BasicDiagKindRefactor.sema_var_in_or_condition, vars[0])
                        var idx: Int64 = 1
                        while (idx < vars.size) {
                            AddHint(builder, vars[idx])
                            idx++
                        }
                        builder.Emit()
                        suppressChildren = true
                    }
                }
                var ok = true
                if (let Some(left) <- binaryExpr.leftExpr) {
                    ok = CheckConditionWithBindings(ctx, left, suppressChildren) && ok
                } else {
                    ok = false
                }
                if (let Some(right) <- binaryExpr.rightExpr) {
                    ok = CheckConditionWithBindings(ctx, right, suppressChildren) && ok
                } else {
                    ok = false
                }
                if (ok && !suppressChildren) {
                    binaryExpr.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
                    return true
                }
                let _ = TcInvalid(binaryExpr)
                return false
            }
        }
        return Check(ctx, TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN), expr)
    }

    internal func CollectPatternBinding(pattern: Pattern, out: ArrayList<Decl>): Unit {
        if (let Some(varPattern) <- (pattern as VarPattern)) {
            if (let Some(varDecl) <- varPattern.varDecl) {
                out.add(varDecl)
            }
            return
        }
        if (let Some(varOrEnum) <- (pattern as VarOrEnumPattern)) {
            if (let Some(inner) <- varOrEnum.pattern) {
                CollectPatternBinding(inner, out)
            }
            return
        }
        if (let Some(enumPattern) <- (pattern as EnumPattern)) {
            for (subPattern in enumPattern.patterns) {
                CollectPatternBinding(subPattern, out)
            }
            return
        }
        if (let Some(tuplePattern) <- (pattern as TuplePattern)) {
            for (subPattern2 in tuplePattern.patterns) {
                CollectPatternBinding(subPattern2, out)
            }
            return
        }
        if (let Some(typePattern) <- (pattern as TypePattern)) {
            if (let Some(inner2) <- typePattern.pattern) {
                CollectPatternBinding(inner2, out)
            }
            return
        }
        if (let Some(exceptPattern) <- (pattern as ExceptTypePattern)) {
            if (let Some(inner3) <- exceptPattern.pattern) {
                CollectPatternBinding(inner3, out)
            }
        }
    }

    private func CollectPatternBindings(patterns: ArrayList<Pattern>, out: ArrayList<Decl>): Unit {
        for (pattern in patterns) {
            CollectPatternBinding(pattern, out)
        }
    }

    private func SynthesizedIfHasMissingElse(ifExpr: IfExpr): Bool {
        if (let None <- ifExpr.elseBody) {
            return true
        }
        if (let Some(elseExpr) <- ifExpr.elseBody) {
            if (let Some(elseIf) <- (elseExpr as IfExpr)) {
                return SynthesizedIfHasMissingElse(elseIf)
            }
        }
        return false
    }

    private func JoinSynthesizedIfBranchTys(thenTy: Ty, elseTy: Ty, curFile: Option<File>): ErrOrTy {
        if (!Ty.IsTyCorrect(thenTy) || !Ty.IsTyCorrect(elseTy)) {
            return ErrOrTy.TY(TypeManager.GetInvalidTy())
        }
        if (thenTy.IsNothing()) {
            return ErrOrTy.TY(elseTy)
        }
        if (elseTy.IsNothing()) {
            return ErrOrTy.TY(thenTy)
        }
        let tys = TySet()
        tys.Add(thenTy)
        tys.Add(elseTy)
        return JoinAsVisibleTy(impl.typeManager, tys, curFile: curFile)
    }

    private func SynthesizeIfExpr(ctx: ASTContext, pos: SynPos, ifExpr: IfExpr): Ty {
        var isWellTyped = true
        if (let Some(condExpr) <- ifExpr.condExpr) {
            isWellTyped = CheckConditionWithBindings(ctx, condExpr, false) && isWellTyped
        } else {
            isWellTyped = false
        }
        if (let Some(thenBody) <- ifExpr.thenBody) {
            isWellTyped = Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, thenBody)) && isWellTyped
        } else {
            isWellTyped = false
        }
        if (SynthesizedIfHasMissingElse(ifExpr)) {
            if (let Some(elseBody) <- ifExpr.elseBody) {
                isWellTyped = Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, elseBody)) && isWellTyped
            }
            let ifTy = if (isWellTyped) {
                TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
            } else {
                TypeManager.GetInvalidTy()
            }
            ifExpr.SetTy(ifTy)
            return FinishSynthesize(ctx, ifExpr, ifTy)
        }
        if (let Some(elseBody2) <- ifExpr.elseBody) {
            isWellTyped = Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, elseBody2)) && isWellTyped
        } else {
            isWellTyped = false
        }
        if (!isWellTyped) {
            let invalidTy = TypeManager.GetInvalidTy()
            ifExpr.SetTy(invalidTy)
            return FinishSynthesize(ctx, ifExpr, invalidTy)
        }
        if (let Some(thenBody2) <- ifExpr.thenBody) {
            if (let Some(elseBody3) <- ifExpr.elseBody) {
                let _ = ReplaceIdealTy(impl.typeManager, thenBody2, diag: impl.diag)
                let _ = ReplaceIdealTy(impl.typeManager, elseBody3, diag: impl.diag)
        let thenTy = impl.typeManager.GetThisRealTy(thenBody2.GetTy().getOrThrow())
        let elseTy = impl.typeManager.GetThisRealTy(elseBody3.GetTy().getOrThrow())
                thenBody2.SetTy(thenTy)
                elseBody3.SetTy(elseTy)
                if (pos == SynPos.UNUSED) {
                    let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
                    ifExpr.SetTy(unitTy)
                    return FinishSynthesize(ctx, ifExpr, unitTy)
                }
                let joinRes = JoinSynthesizedIfBranchTys(thenTy, elseTy, ifExpr.curFile)
        let (optErrs, joinedTy) = SetJoinedType(ifExpr.GetTy().getOrThrow(), joinRes)
                ifExpr.SetTy(joinedTy)
                if (let Some(errMsg) <- optErrs) {
                    var diagMessage = "types " + Ty.ToString(Some(thenTy)) + " and " + Ty.ToString(Some(elseTy))
                    diagMessage += if (let Some(sourceExpr) <- ifExpr.sourceExpr) {
                        if (sourceExpr.astKind == ASTKind.IF_AVAILABLE_EXPR) {
                            " of the two lambda of this '@IfAvailable' expression mismatch"
                        } else {
                            " of the two branches of this 'if' expression mismatch"
                        }
                    } else {
                        " of the two branches of this 'if' expression mismatch"
                    }
                    if (let Some(diagValue) <- impl.diag) {
                        let builder = DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_diag_report_error_message, ifExpr, arguments: [diagMessage])
                        builder.AddNote(errMsg)
                        builder.Emit()
                    }
                }
                return FinishSynthesize(ctx, ifExpr, joinedTy)
            }
        }
        let invalidTy2 = TypeManager.GetInvalidTy()
        ifExpr.SetTy(invalidTy2)
        return FinishSynthesize(ctx, ifExpr, invalidTy2)
    }

    private func CheckIfExprNoElseWithTarget(ctx: ASTContext, target: Ty, ifExpr: IfExpr): Bool {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        ifExpr.SetTy(unitTy)
        var isWellTyped = true
        if (let Some(thenBody) <- ifExpr.thenBody) {
            isWellTyped = Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, thenBody)) && isWellTyped
        } else {
            isWellTyped = false
        }
        if (let Some(elseBody) <- ifExpr.elseBody) {
            isWellTyped = Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, elseBody)) && isWellTyped
        }
        let targetMatched = impl.typeManager.IsSubtype(unitTy, target)
        if (isWellTyped && !targetMatched) {
            if (let Some(diagValue) <- impl.diag) {
                DiagMismatchedTypesWithFoundTy(diagValue, ifExpr, target, unitTy,
                    note: "the type of an 'if' expression without an 'else' branch is always 'Unit'")
            }
        }
        return isWellTyped && targetMatched
    }

    private func CheckIfExprWithTarget(ctx: ASTContext, target: Ty, ifExpr: IfExpr): Bool {
        var isWellTyped = true
        if (let Some(condExpr) <- ifExpr.condExpr) {
            isWellTyped = CheckConditionWithBindings(ctx, condExpr, false)
        } else {
            isWellTyped = false
        }
        if (SynthesizedIfHasMissingElse(ifExpr)) {
            let branchOk = CheckIfExprNoElseWithTarget(ctx, target, ifExpr)
            isWellTyped = branchOk && isWellTyped
        } else {
            var thenTyCorrect = false
            if (let Some(thenBody) <- ifExpr.thenBody) {
                if (!Check(ctx, target, thenBody) && ifExpr.ShouldDiagnose() && !CanSkipDiag(thenBody)) {
                    if (let Some(thenTy) <- thenBody.GetTy()) {
                        if (!impl.typeManager.IsSubtype(thenTy, target)) {
                            if (let Some(diagValue) <- impl.diag) {
                                DiagMismatchedTypes(diagValue, thenBody, target)
                            }
                        }
                    }
                }
                thenTyCorrect = Ty.IsTyCorrect(thenBody.GetTy())
            }
            var elseTyCorrect = false
            if (let Some(elseBody) <- ifExpr.elseBody) {
                if (!Check(ctx, target, elseBody) && ifExpr.ShouldDiagnose() && !CanSkipDiag(elseBody)) {
                    if (let Some(elseTy) <- elseBody.GetTy()) {
                        if (!impl.typeManager.IsSubtype(elseTy, target)) {
                            if (let Some(diagValue2) <- impl.diag) {
                                DiagMismatchedTypes(diagValue2, elseBody, target)
                            }
                        }
                    }
                }
                elseTyCorrect = Ty.IsTyCorrect(elseBody.GetTy())
            }
            let branchesWellTyped = thenTyCorrect && elseTyCorrect
            isWellTyped = branchesWellTyped && isWellTyped
            if (branchesWellTyped) {
                // A bare 'CType' target (C variadic extra) has no representation; keep the branches' concrete type.
                let branchTy = if (let Some(thenBody) <- ifExpr.thenBody && let Some(elseBody) <- ifExpr.elseBody &&
                    let Some(thenTy) <- thenBody.GetTy() && let Some(elseTy) <- elseBody.GetTy() &&
                    SameTy(target, impl.typeManager.GetCTypeTy()) && SameTy(thenTy, elseTy)) {
                    thenTy
                } else {
                    target
                }
                ifExpr.SetTy(branchTy)
            }
        }
        if (!isWellTyped) {
            ifExpr.SetTy(TypeManager.GetInvalidTy())
        }
        return isWellTyped
    }

    public func SynIfExpr(ctx: CheckerContext, ie: IfExpr): Ty {
        return SynthesizeIfExpr(ctx.Ctx(), ctx.SynthPos(), ie)
    }

    public func ChkIfExpr(ctx: ASTContext, target: Ty, ie: IfExpr): Bool {
        return CheckIfExprWithTarget(ctx, target, ie)
    }

    public func ChkIfExprNoElse(ctx: ASTContext, target: Ty, ie: IfExpr): Bool {
        return CheckIfExprNoElseWithTarget(ctx, target, ie)
    }

    public func ChkIfExprTwoBranches(ctx: ASTContext, target: Ty, ie: IfExpr): Bool {
        var isWellTyped = true
        if (let Some(thenBody) <- ie.thenBody) {
            if (!Check(ctx, target, thenBody)) {
                isWellTyped = false
                if (ie.ShouldDiagnose() && !CanSkipDiag(thenBody) &&
                    !impl.typeManager.IsSubtype(thenBody.GetTy().getOrThrow(), target)) {
                    if (let Some(diag) <- impl.diag) { DiagMismatchedTypes(diag, thenBody, target) }
                }
            }
        } else { isWellTyped = false }
        if (let Some(elseBody) <- ie.elseBody) {
            if (!Check(ctx, target, elseBody)) {
                isWellTyped = false
                if (ie.ShouldDiagnose() && !CanSkipDiag(elseBody) &&
                    !impl.typeManager.IsSubtype(elseBody.GetTy().getOrThrow(), target)) {
                    if (let Some(diag2) <- impl.diag) { DiagMismatchedTypes(diag2, elseBody, target) }
                }
            }
        } else { isWellTyped = false }
        if (!isWellTyped || !Ty.IsTyCorrect(ie.thenBody.getOrThrow().GetTy()) ||
            !Ty.IsTyCorrect(ie.elseBody.getOrThrow().GetTy())) {
            return false
        }
        ie.SetTy(target)
        return true
    }
}
