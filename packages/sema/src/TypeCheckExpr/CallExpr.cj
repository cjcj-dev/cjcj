package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.Diagnostic
import cjcj::sema.*
import cjcj::sema.Desugar.*

// Call this only after lowering an operator or invocation to a call.
internal func RequireDesugaredCall(expr: Expr): CallExpr {
    return expr.desugarExpr.flatMap({ lowered => lowered as CallExpr }) ??
        throw NoneValueException("Expected a desugared call")
}

private func GetUnqualifiedCallBaseName(ce: CallExpr): Option<String> {
    if (ce.sourceExpr.isSome() || ce.desugarExpr.isSome()) { return None }
    let base = ce.baseFunc ?? return None
    if (base.TestAttr(Attribute.MACRO_INVOKE_BODY)) { return None }
    match (base) {
        case ref: RefExpr => return Some(ref.ref.identifier.Val())
        case access: MemberAccess =>
            if (let Some(expr) <- access.baseExpr && let Some(receiver) <- (expr as RefExpr) && receiver.isThis) {
                return Some(access.field.Val())
            }
        case _ => ()
    }
    return None
}

extend TypeChecker {
    internal func RemoveDuplicateElements(candidates: ArrayList<Option<FuncDecl>>): Unit {
        let uniqueCandidates = ArrayList<Option<FuncDecl>>(candidates.size)
        for (candidate in candidates) {
            var duplicate = false
            for (uniqueCandidate in uniqueCandidates) {
                duplicate = match ((uniqueCandidate, candidate)) {
                    case (None, None) => true
                    case (Some(left), Some(right)) => left == right
                    case _ => false
                }
                if (duplicate) { break }
            }
            if (!duplicate) { uniqueCandidates.add(candidate) }
        }
        candidates.clear()
        candidates.add(all: uniqueCandidates)
    }

    private func RemoveNonAnnotationCandidates(candidates: ArrayList<Option<FuncDecl>>): Unit {
        candidates.removeIf({ option =>
            if ((let Some(candidate) <- option) && (let Some(outerDecl) <- candidate.outerDecl)) {
                !(IsInstanceConstructor(candidate) && candidate.TestAttr(Attribute.IN_CLASSLIKE) &&
                    outerDecl.TestAttr(Attribute.IS_ANNOTATION))
            } else {
                true
            }
        })
    }

    private func FilterCandidatesWithReExport(ctx: ASTContext, inCandidates: ArrayList<Option<FuncDecl>>,
        ce: CallExpr): ArrayList<FuncDecl> {
        if (inCandidates.isEmpty()) {
            return ArrayList<FuncDecl>()
        }
        // Deduplication leaves at most one separator between re-exports and direct imports.
        let reExportFuncTargets = ArrayList<FuncDecl>()
        var imports: Option<ArrayList<FuncDecl>> = None
        for (candidate in inCandidates) {
            match (candidate) {
                case None => imports = Some(ArrayList<FuncDecl>())
                case Some(fd) => (imports ?? reExportFuncTargets).add(fd)
            }
        }
        let importedFuncTargets = imports ?? return FilterCandidates(impl.typeManager, impl.diag, Some(ctx), ce,
            reExportFuncTargets, importManager: impl.importManager)
        let filteredImported = FilterCandidates(impl.typeManager, impl.diag, Some(ctx), ce, importedFuncTargets,
            importManager: impl.importManager)
        let filteredReExport = FilterCandidates(impl.typeManager, impl.diag, Some(ctx), ce, reExportFuncTargets,
            importManager: impl.importManager)
        filteredReExport.add(all: filteredImported)
        return filteredReExport
    }

    private func GetCallBaseCandidates(ctx: ASTContext, ce: CallExpr, expr: Expr):
        (Bool, Option<Decl>, ArrayList<FuncDecl>) {
        var target = GetRealTarget(expr, expr.GetTarget()).getOrThrow()
        if (target.TestAttr(Attribute.COMMON) && (let Some(specific) <- target.specificImplementation)) {
            target = specific
        }
        if (NumericTypeAliasCallTy(impl.typeManager, ce).isSome() ||
            IsBuiltinTypeAlias(target, TypeKind.TYPE_ANY) || target.IsBuiltIn()) {
            return (false, Some(target), ArrayList<FuncDecl>())
        }
        var isFunctionCall = true
        if (IsInstanceConstructor(target) && (let Some(outerDecl) <- target.outerDecl)) {
            target = outerDecl
        }
        let nullableCandidates = if (target.IsStructOrClassDecl()) {
            let ctorCandidates = ArrayList<Option<FuncDecl>>()
            let filterReceiver = ce.modal.isSome() &&
                !(target.GetTy().map({ ty => impl.typeManager.IsModalCopyType(ty) }) ?? false)
            for (member in target.GetMemberDeclPtrs()) {
                let originalCtor = IsInstanceConstructor(member) && member.astKind == ASTKind.FUNC_DECL &&
                    member.identifier.Val() == "init"
                if (originalCtor && let Some(ctor) <- (member as FuncDecl)) {
                    if (filterReceiver && (let Some(modal) <- ce.modal) &&
                        GetReceiverMode(ctor) != modal.local) { continue }
                    ctorCandidates.add(Some(ctor))
                }
            }
            isFunctionCall = false
            ctorCandidates
        } else {
            GetFuncTargets(expr)
        }
        RemoveDuplicateElements(nullableCandidates)
        if (ce.callKind == CallKind.CALL_ANNOTATION) {
            RemoveNonAnnotationCandidates(nullableCandidates)
        }
        mpImpl.RemoveCommonNullableCandidatesIfHasSpecific(nullableCandidates)
        var candidates = ArrayList<FuncDecl>()
        var hasError = false
        try (ds = DiagSuppressor(impl.diag)) {
            candidates = FilterCandidatesWithReExport(ctx, nullableCandidates, ce)
            if (expr.astKind == ASTKind.REF_EXPR && candidates.isEmpty() && target.astKind == ASTKind.PACKAGE_DECL) {
                if (let Some(diag) <- impl.diag) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cannot_ref_to_pkg_name, expr).Emit()
                }
            }
            hasError = ds.HasError()
            ds.ReportDiag()
        }
        if (hasError) {
            return (false, Some(target), candidates)
        }
        if (!candidates.isEmpty() && isFunctionCall) {
            target = candidates[0]
        }
        return (true, Some(target), candidates)
    }

    private func CheckRefConstructor(ctx: ASTContext, ce: CallExpr, re: RefExpr): Bool {
        if (re.isSuper || re.isThis) {
            let curFuncBody = GetCurFuncBody(ctx, re.scopeName)
            let insideCtor = curFuncBody.flatMap({ body => body.funcDecl }).map({ funcDecl =>
                funcDecl.TestAttr(Attribute.CONSTRUCTOR)
            }) ?? false
            if (!insideCtor) {
                if (let Some(diag) <- impl.diag) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_this_call_outside_ctor, ce, arguments: [re.ref.identifier.Val()]).Emit()
                }
                return false
            }
        }
        return true
    }

    private func ChkCallBaseRefExpr(ctx: ASTContext, ce: CallExpr, re: RefExpr):
        (Bool, Option<Decl>, ArrayList<FuncDecl>) {
        re.isAlone = false
        re.callOrPattern = Some(ce)
        if (let Some(targetTy) <- ctx.targetTypeMap.get(ce)) {
            ctx.targetTypeMap[re] = targetTy
        } else {
            ctx.targetTypeMap.remove(re)
        }
        let _ = Synthesize(ctx, SynPos.EXPR_ARG, re)
        if (re.ref.target.isNone() && !re.ref.HasNonEmptyTargets()) {
            return (false, None, ArrayList<FuncDecl>())
        }
        if (!CheckRefConstructor(ctx, ce, re)) {
            return (false, re.GetTarget(), ArrayList<FuncDecl>())
        }
        return GetCallBaseCandidates(ctx, ce, re)
    }

    private func ChkCallBaseMemberAccess(ctx: ASTContext, ce: CallExpr, ma: MemberAccess):
        (Bool, Option<Decl>, ArrayList<FuncDecl>) {
        ma.callOrPattern = Some(ce)
        ma.isAlone = false
        let baseExpr = ma.baseExpr.getOrThrow()
        ctx.targetTypeMap[baseExpr] = TypeManager.GetQuestTy()
        let _ = Synthesize(ctx, SynPos.EXPR_ARG, ma)
        ctx.targetTypeMap.remove(baseExpr)
        if (let Some(ty) <- ma.GetTy() && Ty.IsTyCorrect(ty) && ty.IsNothing()) {
            return (true, ma.GetTarget(), ArrayList<FuncDecl>())
        }
        if (IsExternValue(ma)) { return (true, None, ArrayList<FuncDecl>()) }
        if (ma.target.isNone() && !ma.HasNonEmptyTargets()) {
            if ((let Some(baseExprTy) <- baseExpr.GetTy()) &&
                (baseExprTy is VArrayTy) && ma.field.Val() == "size") {
                if (let Some(diag) <- impl.diag) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_no_match_operator_function_call, ce).Emit()
                }
                ma.SetTy(TypeManager.GetInvalidTy())
            }
            return (false, None, ArrayList<FuncDecl>())
        }
        return GetCallBaseCandidates(ctx, ce, ma)
    }

    private func CanReachFuncCallByQuestable(root: Node): Bool {
        let canReachFuncCall = Box<Bool>(false)
        let walker = Walker(root, visitPre: { node: Node =>
            if ((node is TrailingClosureExpr) || (node is CallExpr)) {
                canReachFuncCall.value = true
                return VisitAction.STOP_NOW
            }
            if (!IsQuestableNode(node)) {
                return VisitAction.SKIP_CHILDREN
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        return canReachFuncCall.value
    }

    private func ChkCurryCallBase(ctx: ASTContext, ce: CallExpr, targetRet: Option<Ty>): Bool {
        let paramTys = ArrayList<Ty>()
        let retTy = targetRet ?? TypeManager.GetQuestTy()
        try (ds = DiagSuppressor(impl.diag)) {
            for (arg in ce.args) {
                if (Ty.IsInitialTy(arg.GetTy())) {
                    let _ = SynthesizeWithCache(ctx, SynPos.EXPR_ARG, arg)
                }
                if (let Some(ty) <- arg.GetTy() && Ty.IsTyCorrect(ty)) {
                    paramTys.add(ty)
                } else {
                    paramTys.add(TypeManager.GetQuestTy())
                }
            }
        }
        let cfg = FuncTyConfig()
        cfg.noCast = true
        let targetForBase = impl.typeManager.GetFunctionTy(paramTys.toArray(), retTy, cfg: cfg)
        return Check(ctx, targetForBase, ce.baseFunc.getOrThrow())
    }

    private func ChkCallBaseExpr(ctx: ASTContext, ce: CallExpr, targetRet: Option<Ty>):
        (Bool, Option<Decl>, ArrayList<FuncDecl>) {
        let setFuncArgsInvalidTy = { =>
            ce.SetTy(TypeManager.GetInvalidTy())
            for (arg in ce.args) {
                let expr = arg.expr.getOrThrow()
                if (!Ty.IsTyCorrect(expr.GetTy())) {
                    expr.SetTy(TypeManager.GetInvalidTy())
                }
                arg.SetTy(TypeManager.GetInvalidTy())
            }
        }
        let baseFunc = ce.baseFunc.getOrThrow()
        if (baseFunc.desugarExpr.isSome() && !(baseFunc is TrailingClosureExpr)) {
            if (!Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, baseFunc))) {
                setFuncArgsInvalidTy()
                return (false, None, ArrayList<FuncDecl>())
            }
            return (true, None, ArrayList<FuncDecl>())
        }
        var result: (Bool, Option<Decl>, ArrayList<FuncDecl>) =
            (true, None, ArrayList<FuncDecl>())
        try (cs = impl.typeManager.constraints.CommitScope()) {
            if (let Some(ref) <- (baseFunc as RefExpr)) {
                result = ChkCallBaseRefExpr(ctx, ce, ref)
            } else if (let Some(access) <- (baseFunc as MemberAccess)) {
                result = ChkCallBaseMemberAccess(ctx, ce, access)
            } else {
                var mayCurry = false
                if (CanReachFuncCallByQuestable(baseFunc)) {
                    try (ds = DiagSuppressor(impl.diag)) {
                        mayCurry = ChkCurryCallBase(ctx, ce, targetRet)
                    }
                }
                if (!mayCurry) {
                    impl.typeManager.constraints.Reset()
                    baseFunc.Clear()
                    let _ = Synthesize(ctx, SynPos.EXPR_ARG, baseFunc)
                }
            }
            if (!result[0] && !Ty.IsTyCorrect(baseFunc.GetTy())) {
                setFuncArgsInvalidTy()
            }
        }
        return result
    }

    private func ChkDesugarExprOfCallExpr(ctx: ASTContext, target: Option<Ty>, ce: CallExpr): Bool {
        let desugarExpr = ce.desugarExpr.getOrThrow()
        if ((let Some(desugarTy) <- desugarExpr.GetTy()) && Ty.IsTyCorrect(desugarTy)) {
            ce.SetTy(desugarTy)
            return target.map({ targetTy => impl.typeManager.IsSubtype(desugarTy, targetTy) }) ?? true
        }
        let isWellTyped = if (let Some(ty) <- target && Ty.IsTyCorrect(ty)) {
            Check(ctx, ty, desugarExpr)
        } else {
            Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, desugarExpr))
        }
        ce.SetTy(desugarExpr.GetTy().getOrThrow())
        return isWellTyped && Ty.IsTyCorrect(ce.GetTy())
    }

    private func SynArgsOfNothingBaseExpr(ctx: ASTContext, ce: CallExpr): Bool {
        var isWellTyped = true
        for (arg in ce.args) {
            isWellTyped = isWellTyped && Ty.IsTyCorrect(SynthesizeFuncArg(ctx, arg))
            let _ = ReplaceIdealTy(impl.typeManager, arg, diag: impl.diag)
            let _ = ReplaceIdealTy(impl.typeManager, arg.expr.getOrThrow(), diag: impl.diag)
        }
        ce.SetTy(if (isWellTyped) { TypeManager.GetNothingTy() } else { TypeManager.GetInvalidTy() })
        return isWellTyped
    }

    private func CheckToTokensImpCallExpr(ce: CallExpr): Unit {
        if (ce.astKind != ASTKind.CALL_EXPR) {
            return
        }
        let toTokensDecl = impl.importManager.flatMap({ importManager =>
            importManager.GetAstDecl<InterfaceDecl>("ToTokens")
        }) ?? return ()
        let memberAccess = ce.baseFunc.flatMap({ base => base as MemberAccess }) ??
            throw NoneValueException("Expected ToTokens member access")
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            let baseTy = baseExpr.GetTy().getOrThrow()
            let toTokensTy = toTokensDecl.GetTy().getOrThrow()
            let promotedTys = Promotion(impl.typeManager).Promote(baseTy, toTokensTy)
            let ty = if (promotedTys.values.isEmpty()) {
                TypeManager.GetInvalidTy()
            } else {
                promotedTys.values[0]
            }
            if (!impl.typeManager.IsTyEqual(ty, toTokensTy)) {
                if (let Some(diag) <- impl.diag) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_tokens_implementation, ce,
                        arguments: [baseTy.String()]).Emit()
                }
            }
        }
    }

    private func PostProcessForLSP(ce: CallExpr, result: ArrayList<FuncDecl>): Unit {
        if (result.size > 1) {
            UpdateCallTargetsForLSP(ce, result[0])
            ce.resolvedFunction = Some(result[0])
        } else {
            let base = ce.baseFunc.getOrThrow()
            ReplaceTarget(base, None)
            base.SetTy(TypeManager.GetInvalidTy())
        }
    }

    private func RecoverCallArgs(ctx: ASTContext, ce: CallExpr, argsTys: ArrayList<Option<Ty>>): Unit {
        if (argsTys.isEmpty() || argsTys.size != ce.args.size) {
            return
        }
        if (let Some(resolvedFunction) <- ce.resolvedFunction) {
            UpdateCallTargetsForLSP(ce, resolvedFunction)
        }
        for (idx in 0..argsTys.size) {
            let _ = CheckWithEffectiveCache(ctx, argsTys[idx].getOrThrow(), ce.args[idx], false)
        }
    }

    private func ChkFunctionCallExpr(ctx: ASTContext, target: Option<Ty>, ce: CallExpr): Bool {
        DesugarCallExpr(ce)
        let desugarCallExpr = RequireDesugaredCall(ce)
        if (!ChkCallExpr(ctx, target, desugarCallExpr)) {
            RecoverToCallExpr(ce)
            if (let Some(diag) <- impl.diag) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_no_match_operator_function_call, ce).Emit()
            }
            ce.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        ce.callKind = desugarCallExpr.callKind
        ce.SetTy(desugarCallExpr.GetTy().getOrThrow())
        return true
    }

    private func ShadowedCallBaseTypeCandidate(ctx: ASTContext, ce: CallExpr): Option<Decl> {
        let name = GetUnqualifiedCallBaseName(ce) ?? return None
        let base = ce.baseFunc.getOrThrow()
        if (base.scopeName.isEmpty()) {
            return None
        }
        let nearest = impl.Lookup(ctx, name, base.scopeName, base)
        if (nearest.isEmpty()) {
            return None
        }
        let nearestDecl = nearest[0]
        if (nearestDecl.IsTypeDecl() || nearestDecl.TestAttr(Attribute.GLOBAL)) {
            return None
        }
        if (nearestDecl.astKind != ASTKind.FUNC_DECL && nearestDecl.astKind != ASTKind.PROP_DECL &&
            nearestDecl.astKind != ASTKind.VAR_DECL) {
            return None
        }
        return LookupShadowedTopLevelTypeByName(ctx, name, base.scopeName, base)
    }

    private func RetryCallAsShadowedTypeConstructionWithType(
        ctx: ASTContext, target: Option<Ty>, ce: CallExpr, typeDecl: Decl): Bool {
        let base = ce.baseFunc ?? return false
        if (!Ty.IsTyCorrect(typeDecl.GetTy())) {
            return false
        }
        if (base.astKind != ASTKind.REF_EXPR && base.astKind != ASTKind.MEMBER_ACCESS) {
            return false
        }
        let savedTarget = base.GetTarget()
        let savedBaseTy = base.GetTy().getOrThrow()
        let savedRefTargets = ArrayList<Option<Decl>>()
        var savedAlias: Option<TypeAliasDecl> = None
        if (let Some(refExpr) <- (base as RefExpr)) {
            if (let Some(targets) <- refExpr.ref.GetTargetsOrNone()) {
                for (refTarget in targets) {
                    savedRefTargets.add(refTarget)
                }
            }
            savedAlias = refExpr.aliasTarget
        } else if (let Some(memberAccess) <- (base as MemberAccess)) {
            if (let Some(targets) <- memberAccess.GetTargetsOrNone()) {
                for (memberTarget in targets) {
                    if (let Some(funcDecl) <- memberTarget) {
                        savedRefTargets.add(Some(funcDecl))
                    } else {
                        savedRefTargets.add(None)
                    }
                }
            }
            savedAlias = memberAccess.aliasTarget
        }
        let savedCallKind = ce.callKind
        let savedResolvedFunc = ce.resolvedFunction
        let savedCeTy = ce.GetTy().getOrThrow()

        var ok = false
        try (ds = DiagSuppressor(impl.diag)) {
            if (let Some(refExpr) <- (base as RefExpr)) {
                ReplaceTarget(refExpr, Some(typeDecl))
                refExpr.aliasTarget = None
                refExpr.ref.ClearTargets()
                refExpr.callOrPattern = Some(ce)
                refExpr.isAlone = false
            } else if (let Some(memberAccess) <- (base as MemberAccess)) {
                ReplaceTarget(memberAccess, Some(typeDecl))
                memberAccess.aliasTarget = None
                memberAccess.ClearTargets()
                memberAccess.callOrPattern = Some(ce)
                memberAccess.isAlone = false
            }
            base.SetTy(typeDecl.GetTy().getOrThrow())
            ce.callKind = CallKind.CALL_INVALID
            ce.resolvedFunction = None
            ce.SetTy(Ty.GetInitialTy())
            impl.typeManager.constraints.Reset()
            ok = ChkCallExpr(ctx, target, ce) && Ty.IsTyCorrect(ce.GetTy())
        }
        if (ok) {
            return true
        }
        if (let Some(refExpr) <- (base as RefExpr)) {
            ReplaceTarget(refExpr, savedTarget)
            refExpr.aliasTarget = savedAlias
            refExpr.ref.ClearTargets()
            for (decl in savedRefTargets) {
                refExpr.ref.targets.add(decl)
            }
        } else if (let Some(memberAccess) <- (base as MemberAccess)) {
            ReplaceTarget(memberAccess, savedTarget)
            memberAccess.aliasTarget = savedAlias
            memberAccess.ClearTargets()
            for (decl in savedRefTargets) {
                if (let Some(value) <- decl) {
                    if (let Some(funcDecl) <- (value as FuncDecl)) {
                        memberAccess.targets.add(Some(funcDecl))
                    }
                } else {
                    memberAccess.targets.add(None)
                }
            }
        }
        base.SetTy(savedBaseTy)
        ce.callKind = savedCallKind
        ce.resolvedFunction = savedResolvedFunc
        ce.SetTy(savedCeTy)
        impl.typeManager.constraints.Reset()
        return false
    }

    private func MayRetryCallAsShadowedTypeConstruction(ctx: ASTContext, ce: CallExpr): Bool {
        let _ = ctx
        if (GetUnqualifiedCallBaseName(ce).isNone()) {
            return false
        }
        let targetDecl = ce.baseFunc.getOrThrow().GetTarget() ?? return false
        if (targetDecl.IsTypeDecl() || targetDecl.TestAttr(Attribute.GLOBAL)) {
            return false
        }
        return targetDecl.astKind == ASTKind.FUNC_DECL || targetDecl.astKind == ASTKind.PROP_DECL ||
            targetDecl.astKind == ASTKind.VAR_DECL
    }

    private func RetryCallAsShadowedTypeConstruction(
        ctx: ASTContext, target: Option<Ty>, ce: CallExpr): Bool {
        let name = GetUnqualifiedCallBaseName(ce) ?? return false
        let base = ce.baseFunc.getOrThrow()
        if (base.scopeName.isEmpty()) {
            return false
        }
        let typeDecl = LookupShadowedTopLevelTypeByName(ctx, name, base.scopeName, base) ?? return false
        return RetryCallAsShadowedTypeConstructionWithType(ctx, target, ce, typeDecl)
    }

    internal func ChkCallExpr(ctx: ASTContext, target: Option<Ty>, ce: CallExpr): Bool {
        if (ce.desugarExpr.isSome()) {
            return ChkDesugarExprOfCallExpr(ctx, target, ce)
        }
        let initialBase = ce.baseFunc ?? return false
        if ((let Some(base) <- (initialBase as RefExpr)) && base.ref.identifier.Val() == "asm" &&
            DesugarUnboundAsm(ctx, ce, base)) {
            return ChkDesugarExprOfCallExpr(ctx, target, ce)
        }
        let prevCheckTrue = ce.callKind != CallKind.CALL_INVALID && Ty.IsTyCorrect(ce.GetTy()) &&
            impl.typeManager.GetUnsolvedTyVars().isEmpty()
        let argsTys = ArrayList<Option<Ty>>()
        if (prevCheckTrue) {
            for (arg in ce.args) {
                argsTys.add(arg.GetTy())
            }
        }
        ce.SetTy(TypeManager.GetNonNullTy(ce.GetTy().getOrThrow()))

        let ctorTypeCandidate = ShadowedCallBaseTypeCandidate(ctx, ce)
        let baseDiags = ArrayList<Diagnostic>()
        var baseResult: (Bool, Option<Decl>, ArrayList<FuncDecl>) =
            (false, None, ArrayList<FuncDecl>())
        if (let Some(typeDecl) <- ctorTypeCandidate) {
            try (ds = DiagSuppressor(impl.diag)) {
                baseResult = ChkCallBaseExpr(ctx, ce, target)
                for (diagnostic in ds.GetSuppressedDiag()) {
                    baseDiags.add(diagnostic)
                }
            }
            if (!baseResult[0] && RetryCallAsShadowedTypeConstructionWithType(ctx, target, ce, typeDecl)) {
                return true
            }
            for (diagnostic in baseDiags) {
                requiredDiag.Diagnose(diagnostic).Emit()
            }
        } else {
            baseResult = ChkCallBaseExpr(ctx, ce, target)
        }
        if (!baseResult[0]) {
            let builtinTarget = target ?? TypeManager.GetInvalidTy()
            return ChkBuiltinCall(impl.typeManager, Some(ctx),
                TypeManager.GetNonNullTy(builtinTarget), ce, requiredImports,
                requiredDiag,
                { expectedTy2: Ty, arg4: FuncArg => CheckBuiltinCallArg(ctx, expectedTy2, arg4) },
                { arg5: FuncArg => SynthesizeFuncArg(ctx, arg5) },
                { fd2: FuncDecl => Ty.IsTyCorrect(SynthesizeDecl(ctx, fd2)) },
                typeChecker: Some({ targetTy3: Ty, typeNode3: Type => Check(ctx, targetTy3, typeNode3) }),
                typeSynthesizer: Some({ typeNode4: Type => SynthesizeNode(ctx, SynPos.NONE, typeNode4) }),
                conversionDesugar: Some({ call: CallExpr, ty: Ty => DesugarNumericTypeAliasCall(call, ty) }),
                conversionChecker: Some({ expected: Ty, conversion: TypeConvExpr =>
                    if (expected.IsInvalid()) { Ty.IsTyCorrect(SynTypeConvExpr(ctx, conversion)) }
                    else { ChkTypeConvExpr(ctx, expected, conversion) }
                }))
        }
        let baseFunc = ce.baseFunc.getOrThrow()
        let baseTy = baseFunc.GetTy() ?? return false
        if (!Ty.IsTyCorrect(baseTy)) {
            return false
        }
        if (baseTy.IsNothing()) {
            return SynArgsOfNothingBaseExpr(ctx, ce)
        }
        if (IsExternValue(baseFunc)) { return CheckExternCall(ctx, target, ce) }
        if (ce.needCheckToTokens) {
            CheckToTokensImpCallExpr(ce)
        }

        let candidates = baseResult[2]
        let mayRetryAsTypeCtor = MayRetryCallAsShadowedTypeConstruction(ctx, ce)
        let decl = if (let Some(value) <- baseResult[1]) { value } else {
            return CheckNonNormalCall(impl.typeManager, impl.diag, target, ce,
                { targetTy, callExpr => ChkFunctionCallExpr(ctx, targetTy, callExpr) },
                { callExpr, arity => DesugarVariadicCallExpr(callExpr, arity) },
                argChecker: Some({ expectedTy: Ty, arg: FuncArg =>
                    GetTypeCheckCache(ctx, arg).lastKey = GetCacheKeyForChk(ctx, arg, expectedTy)
                    ChkFuncArg(ctx, expectedTy, arg)
                }))
        }
        if (!CheckCallKind(impl.diag, ce, decl)) {
            if (mayRetryAsTypeCtor && RetryCallAsShadowedTypeConstruction(ctx, target, ce)) {
                return true
            }
            return CheckNonNormalCall(impl.typeManager, impl.diag, target, ce,
                { targetTy, callExpr => ChkFunctionCallExpr(ctx, targetTy, callExpr) },
                { callExpr, arity => DesugarVariadicCallExpr(callExpr, arity) },
                argChecker: Some({ expectedTy4: Ty, arg9: FuncArg =>
                    GetTypeCheckCache(ctx, arg9).lastKey = GetCacheKeyForChk(ctx, arg9, expectedTy4)
                    ChkFuncArg(ctx, expectedTy4, arg9)
                }))
        }
        if (ce.callKind == CallKind.CALL_INVALID) {
            return false
        }
        if (candidates.isEmpty()) {
            DiagnoseForCall(impl.diag, impl.typeManager, requiredImports,
                candidates, candidates, ce, decl)
            return false
        }
        let maybeEnumOverloadOP = IsPossibleEnumConstructor(candidates, baseFunc)
        let maybeVariadicFunction = IsPossibleVariadicFunction(candidates, ce)
        let maybeEnumOrVariadic = maybeEnumOverloadOP || maybeVariadicFunction
        let diagnostics = ArrayList<Diagnostic>()
        var result = ArrayList<FuncDecl>()
        var typeMapping = SubstPack()
        try (cs = impl.typeManager.constraints.CommitScope()) {
            if (maybeEnumOrVariadic || mayRetryAsTypeCtor) {
                try (ds = DiagSuppressor(impl.diag)) {
                    (result, typeMapping) = impl.MatchFunctionForCall(Some(ctx), candidates, ce, target,
                        argChecker: Some({ expectedTy5: Ty, arg10: FuncArg => CheckCallArgFromContext(ctx, expectedTy5, arg10) }),
                        declSynthesizer: Some({ fd3: FuncDecl => Ty.IsTyCorrect(SynthesizeDecl(ctx, fd3)) }),
                        argSynthesizer: Some({ arg11: FuncArg =>
                            SynthesizeWithCache(ctx, SynPos.EXPR_ARG, arg11)
                        }),
                        exprSynthesizer: Some({ child3: Expr => SynthesizeWithCache(ctx, SynPos.EXPR_ARG, child3) }),
                        effectiveArgChecker: Some({ expectedTy6: Ty, arg12: FuncArg =>
                            CheckWithEffectiveCache(ctx, expectedTy6, arg12, false)
                        }))
                    for (diagnostic2 in ds.GetSuppressedDiag()) {
                        diagnostics.add(diagnostic2)
                    }
                }
            } else {
                (result, typeMapping) = impl.MatchFunctionForCall(Some(ctx), candidates, ce, target,
                    argChecker: Some({ expectedTy7: Ty, arg13: FuncArg => CheckCallArgFromContext(ctx, expectedTy7, arg13) }),
                    declSynthesizer: Some({ fd4: FuncDecl => Ty.IsTyCorrect(SynthesizeDecl(ctx, fd4)) }),
                    argSynthesizer: Some({ arg14: FuncArg =>
                        SynthesizeWithCache(ctx, SynPos.EXPR_ARG, arg14)
                    }),
                    exprSynthesizer: Some({ child4: Expr => SynthesizeWithCache(ctx, SynPos.EXPR_ARG, child4) }),
                    effectiveArgChecker: Some({ expectedTy8: Ty, arg15: FuncArg =>
                        CheckWithEffectiveCache(ctx, expectedTy8, arg15, false)
                    }))
            }
            ce.SetTy(TypeManager.GetNonNullTy(ce.GetTy().getOrThrow()))
            if (result.size == 1) {
                return PostCheckCallExpr(impl.typeManager, impl.diag, Some(ctx), ce, result[0], typeMapping,
                    genericChecker: Some({ decl5: Decl, typeArgs2: ArrayList<Type>, node2: Expr =>
                        impl.CheckCallGenericDeclInstantiation(Some(decl5), typeArgs2, node2)
                    }))
            }
            impl.typeManager.constraints.Reset()
            baseFunc.SetTy(if (maybeEnumOrVariadic) {
                TypeManager.GetInvalidTy()
            } else {
                baseFunc.GetTy().getOrThrow()
            })
            let ret = (maybeEnumOverloadOP && ChkFunctionCallExpr(ctx, target, ce)) ||
                (maybeVariadicFunction && result.isEmpty() && impl.ChkVariadicCallExpr(
                    Some(ctx), target, ce, candidates, diagnostics,
                    { call7: CallExpr, arity4: Int64 => DesugarVariadicCallExpr(call7, arity4) },
                    argChecker: Some({ expectedTy11: Ty, arg19: FuncArg => CheckCallArgFromContext(ctx, expectedTy11, arg19) }),
                    declSynthesizer: Some({ fd6: FuncDecl => Ty.IsTyCorrect(SynthesizeDecl(ctx, fd6)) }),
                    argSynthesizer: Some({ arg20: FuncArg =>
                        SynthesizeWithCache(ctx, SynPos.EXPR_ARG, arg20)
                    }),
                    exprSynthesizer: Some({ child6: Expr => SynthesizeWithCache(ctx, SynPos.EXPR_ARG, child6) }),
                    effectiveArgChecker: Some({ expectedTy12: Ty, arg21: FuncArg =>
                        CheckWithEffectiveCache(ctx, expectedTy12, arg21, false)
                    }), genericChecker: Some({ decl6: Decl, typeArgs3: ArrayList<Type>, node3: Expr =>
                        impl.CheckCallGenericDeclInstantiation(Some(decl6), typeArgs3, node3)
                    })))
            if (ret) {
                return true
            }
            if (mayRetryAsTypeCtor && RetryCallAsShadowedTypeConstruction(ctx, target, ce)) {
                return true
            }
            if (mayRetryAsTypeCtor && !maybeEnumOrVariadic && !diagnostics.isEmpty()) {
                for (diagnostic in diagnostics) {
                    requiredDiag.Diagnose(diagnostic).Emit()
                }
            }
            if (diagnostics.isEmpty()) {
                DiagnoseForCall(impl.diag, impl.typeManager, requiredImports,
                    candidates, result, ce, decl)
            }
            RecoverCallArgs(ctx, ce, argsTys)
            if (requiredDiag.GetDiagnoseStatus()) {
                PostProcessForLSP(ce, result)
            } else if (!prevCheckTrue) {
                ce.callKind = CallKind.CALL_INVALID
            }
            return false
        }
        return false
    }

    internal func SynCallExpr(ctx: ASTContext, ce: CallExpr): Option<Ty> {
        if (!ChkCallExpr(ctx, None, ce)) {
            return Some(TypeManager.GetInvalidTy())
        }
        return ce.GetTy()
    }

    internal func SynTrailingClosure(ctx: ASTContext, tc: TrailingClosureExpr): Ty {
        if (let Some(desugarExpr) <- tc.desugarExpr) {
            tc.SetTy(Synthesize(ctx, SynPos.EXPR_ARG, desugarExpr))
        } else {
            tc.SetTy(TypeManager.GetInvalidTy())
        }
        return tc.GetTy().getOrThrow()
    }

    internal func ChkTrailingClosureExpr(ctx: ASTContext, target: Ty, tc: TrailingClosureExpr): Bool {
        if (let Some(desugarExpr) <- tc.desugarExpr) {
            if (Check(ctx, target, desugarExpr)) {
                tc.SetTy(desugarExpr.GetTy().getOrThrow())
                return true
            }
            desugarExpr.SetTy(TypeManager.GetInvalidTy())
        }
        tc.SetTy(TypeManager.GetInvalidTy())
        return false
    }

    private func Check(ctx: ASTContext, target: Ty, typeNode: Type): Bool {
        if (!Ty.IsTyCorrect(target)) {
            typeNode.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        typeCheckExprPutTargetType(ctx, typeNode, target)
        let checkRet = if (typeNode.TestAttr(Attribute.IS_BROKEN)) {
            typeNode.SetTy(TypeManager.GetInvalidTy())
            false
        } else if (target.HasQuestTy() && !IsQuestableNode(typeNode)) {
            false
        } else {
            let _ = SynthesizeNode(ctx, SynPos.NONE, typeNode)
            let _ = ReplaceIdealTy(impl.typeManager, typeNode, diag: impl.diag)
            impl.typeManager.IsSubtype(typeNode.GetTy().getOrThrow(), target)
        }
        typeCheckExprClearTargetType(ctx, typeNode)
        typeNode.SetTy(impl.typeManager.TryGreedySubst(typeNode.GetTy().getOrThrow()))
        return checkRet
    }
}
