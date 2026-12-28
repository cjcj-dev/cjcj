package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.*
import cjcj::utils.CJC_ASSERT

// C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:137-143 ParamMemUsage.
private class ParamMemUsage {
    let id: String
    let sig: MemSig
    let decls: HashSet<Decl>
    let resultConstrained: Bool

    init(id: String, sig: MemSig, decls: HashSet<Decl>, resultConstrained!: Bool = false) {
        this.id = id
        this.sig = sig
        this.decls = decls
        this.resultConstrained = resultConstrained
    }
}

// C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:40-47 IsAnyParamTypeOmitted.
private func IsAnyParamTypeOmitted(le: LambdaExpr): Bool {
    CJC_ASSERT(le.funcBody.isSome() && !le.funcBody.getOrThrow().paramLists.isEmpty())
    for (param in le.funcBody.getOrThrow().paramLists[0].params) {
        if (param.typeNode.isNone()) {
            return true
        }
    }
    return false
}

private func IsLambdaIncompatible(le: LambdaExpr, paramsMismatched: Bool): Bool {
    return paramsMismatched && IsAnyParamTypeOmitted(le)
}

// C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:53-74 CollectPatternAliasNames.
// Option<Pattern> stands in for Ptr<const Node>: Cangjie has no nullable pointer.
private func CollectPatternAliasNames(patternRoot: Option<Pattern>): ArrayList<String> {
    let names = ArrayList<String>()
    if (patternRoot.isNone()) {
        return names
    }
    let root = patternRoot.getOrThrow()
    let walker = Walker(root, visitPre: { pat: Node =>
        if (let Some(vd) <- (pat as VarDecl)) {
            names.add(vd.identifier.Val())
        } else if (let Some(vep) <- (pat as VarOrEnumPattern)) {
            names.add(vep.identifier.Val())
        }
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
    return names
}

// C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:78-89 ClearAncestorCache.
private func ClearAncestorCache(ctx: ASTContext, parentStack: ArrayList<Node>, clearedNodes: HashSet<Node>): Unit {
    var idx = parentStack.size
    while (idx > 0) {
        idx--
        let parent = parentStack[idx]
        if (clearedNodes.contains(parent)) {
            break
        }
        ctx.RemoveTypeCheckCache(parent)
        clearedNodes.add(parent)
    }
}

// C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:98-112 GetAliasScope.
private func GetAliasScope(decl: Node, parentStack: ArrayList<Node>): Node {
    if ((decl as LetPatternDestructor).isNone()) {
        return parentStack[parentStack.size - 1]
    }
    var idx = parentStack.size
    while (idx > 0) {
        idx--
        let parent = parentStack[idx]
        if ((parent as IfExpr).isSome()) {
            return parent
        }
        if ((parent as WhileExpr).isSome()) {
            return parent
        }
    }
    return parentStack[parentStack.size - 1]
}

// C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:119-143 RegisterNewAliases.
private func RegisterNewAliases(decl: Node, scope: Node, aliases: HashSet<String>,
    aliasDecl: HashMap<Node, ArrayList<String>>): Unit {
    var newAliases = ArrayList<String>()
    if (let Some(vpd) <- (decl as VarWithPatternDecl)) {
        newAliases = CollectPatternAliasNames(vpd.irrefutablePattern)
    } else if (let Some(varDecl) <- (decl as VarDecl)) {
        newAliases.add(varDecl.identifier.Val())
    } else if (let Some(lpd) <- (decl as LetPatternDestructor)) {
        for (pattern in lpd.patterns) {
            for (name in CollectPatternAliasNames(Some(pattern))) {
                newAliases.add(name)
            }
        }
    }
    for (name in newAliases) {
        if (aliases.add(name)) {
            if (!aliasDecl.contains(scope)) {
                aliasDecl[scope] = ArrayList<String>()
            }
            aliasDecl.get(scope).getOrThrow().add(name)
        }
    }
}

// C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:151-165 RegisterForInAliases.
private func RegisterForInAliases(parentStack: ArrayList<Node>, aliases: HashSet<String>,
    aliasDecl: HashMap<Node, ArrayList<String>>): Unit {
    var idx = parentStack.size
    while (idx > 0) {
        idx--
        let parent = parentStack[idx]
        if (let Some(fie) <- (parent as ForInExpr)) {
            for (name in CollectPatternAliasNames(fie.pattern)) {
                if (aliases.add(name)) {
                    if (!aliasDecl.contains(fie)) {
                        aliasDecl[fie] = ArrayList<String>()
                    }
                    aliasDecl.get(fie).getOrThrow().add(name)
                }
            }
        }
    }
}

// C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:167-219 ClearCacheForNames.
private func ClearCacheForNames(ctx: ASTContext, le: LambdaExpr, paramNames: ArrayList<String>): Unit {
    let parentStack = ArrayList<Node>()
    let clearedNodes = HashSet<Node>()
    let aliases = HashSet<String>()
    for (name in paramNames) {
        aliases.add(name)
    }
    let aliasDecl = HashMap<Node, ArrayList<String>>()
    let aliasShadow = HashMap<Node, ArrayList<String>>()
    let shadowName = { lambda: LambdaExpr =>
        CJC_ASSERT(lambda.funcBody.isSome() && !lambda.funcBody.getOrThrow().paramLists.isEmpty())
        for (param in lambda.funcBody.getOrThrow().paramLists[0].params) {
            let id = param.identifier.Val()
            if (aliases.contains(id)) {
                if (!aliasShadow.contains(lambda)) {
                    aliasShadow[lambda] = ArrayList<String>()
                }
                aliasShadow.get(lambda).getOrThrow().add(id)
                let _ = aliases.remove(id)
            }
        }
    }
    let body = le.funcBody.getOrThrow().body.getOrThrow()
    let walker = Walker(body, visitPre: { node: Node =>
        parentStack.add(node)
        if ((let Some(refExpr) <- (node as RefExpr)) && aliases.contains(refExpr.ref.identifier.Val())) {
            ClearAncestorCache(ctx, parentStack, clearedNodes)
            RegisterForInAliases(parentStack, aliases, aliasDecl)
        } else if (let Some(lambda) <- (node as LambdaExpr)) {
            shadowName(lambda)
        }
        if (aliases.isEmpty()) { VisitAction.SKIP_CHILDREN } else { VisitAction.WALK_CHILDREN }
    }, visitPost: { _: Node =>
        let top = parentStack[parentStack.size - 1]
        parentStack.remove(at: parentStack.size - 1)
        if (!clearedNodes.isEmpty() && clearedNodes.contains(top) && !parentStack.isEmpty()) {
            RegisterNewAliases(top, GetAliasScope(top, parentStack), aliases, aliasDecl)
        }
        // Most lambda bodies never shadow or re-declare an alias; skip the per-node hash probes then.
        if (!aliasShadow.isEmpty()) {
            if (let Some(names) <- aliasShadow.get(top)) {
                for (name in names) {
                    aliases.add(name)
                }
            }
        }
        if (!aliasDecl.isEmpty()) {
            if (let Some(names2) <- aliasDecl.get(top)) {
                for (name2 in names2) {
                    let _ = aliases.remove(name2)
                }
            }
        }
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

// C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:102-116 ClearInvalidTypeCheckCache.
private func ClearInvalidTypeCheckCache(ctx: ASTContext, le: LambdaExpr, target: Ty): Unit {
    let targetChanged = if (let Some(lastTarget) <- ctx.lastTargetTypeMap.get(le)) {
        Ptr<Ty>(lastTarget) != Ptr<Ty>(target)
    } else {
        true
    }
    if (targetChanged && IsAnyParamTypeOmitted(le)) {
        let names = ArrayList<String>()
        let funcBody = le.funcBody.getOrThrow()
        CJC_ASSERT(!funcBody.paramLists.isEmpty())
        for (param in funcBody.paramLists[0].params) {
            if (param.typeNode.isNone()) {
                names.add(param.identifier.Val())
            }
        }
        ClearCacheForNames(ctx, le, names)
    }
}

extend TypeChecker {
    private func ClearLambdaBodyForReCheck(le: LambdaExpr): Unit {
        if (let Some(funcBody) <- le.funcBody) {
            if (let Some(body) <- funcBody.body) {
                let walker = Walker(body, visitPre: { node: Node =>
                    if ((let Some(_) <- (node as Type)) || (let Some(_) <- (node as Generic))) {
                        return VisitAction.SKIP_CHILDREN
                    }
                    if (let Some(funcParam) <- (node as FuncParam)) {
                        if (funcParam.TestAttr(Attribute.HAS_INITIAL)) {
                            return VisitAction.SKIP_CHILDREN
                        }
                    }
                    node.Clear()
                    VisitAction.WALK_CHILDREN
                })
                let _ = walker.Walk()
            }
        }
    }

    private func ResetLambdaForReinfer(ctx: ASTContext, le: LambdaExpr): Unit {
        if (let Some(funcBody) <- le.funcBody) {
            funcBody.retType = None
            AddRetTypeNode(funcBody)
            funcBody.Clear()
            if (let Some(body) <- funcBody.body) {
                let walker = Walker(body, visitPre: { node: Node =>
                    // PreCheck owns the generic parameter type and the default argument marker.
                    if (node is GenericParamDecl) { return VisitAction.SKIP_CHILDREN }
                    if (node is FuncParam && node.TestAttr(Attribute.HAS_INITIAL)) {
                        return VisitAction.WALK_CHILDREN
                    }
                    if (((node as Decl).isSome() || (node as Expr).isSome()) && !Ty.IsInitialTy(node.GetTy())) {
                        node.Clear()
                    }
                    VisitAction.WALK_CHILDREN
                })
                let _ = walker.Walk()
            }
            ctx.ClearTypeCheckCache(funcBody)
        }
    }

    private func DiagInferParamTyFail(le: LambdaExpr): Bool {
        if (let Some(funcBody) <- le.funcBody) {
            if (!funcBody.paramLists.isEmpty()) {
                for (param in funcBody.paramLists[0].params) {
                    if (let None <- param.typeNode) {
                        if (let Some(diagValue) <- impl.diag) {
                            let builder = diagValue.DiagnoseRefactor(
                                BasicDiagKindRefactor.sema_lambdaExpr_must_have_type_annotation, param.begin)
                            builder.Emit()
                        }
                        le.SetTy(TypeManager.GetInvalidTy())
                        return true
                    }
                }
            }
        }
        return false
    }

    // C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:147-158 FindCandidatesFromCall.
    private func FindCandidatesFromCall(ctx: ASTContext, callExpr: CallExpr,
        unsolvedParams: HashMap<String, FuncParam>, resultConstrained: Bool): ParamMemUsage {
        if (let Some(baseFunc) <- callExpr.baseFunc) {
            if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
                if (let Some(baseExpr) <- memberAccess.baseExpr) {
                    if (let Some(refExpr) <- (baseExpr as RefExpr)) {
                        let id = refExpr.ref.identifier.Val()
                        if (unsolvedParams.contains(id)) {
                            let sig = MemSig(memberAccess.field.Val(), false, UInt64(callExpr.args.size),
                                UInt64(memberAccess.GetTypeArgumentsOrNone().map({ args => args.size }) ?? 0))
                            let decls = HashSet<Decl>()
                            for (decl in ctx.Mem2Decls(sig)) {
                                decls.add(decl)
                            }
                            return ParamMemUsage(id, sig, decls, resultConstrained: resultConstrained)
                        }
                    }
                }
            }
        }
        return ParamMemUsage("", MemSig(), HashSet<Decl>())
    }

    // C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:162-173 FindCandidatesFromAccess.
    private func FindCandidatesFromAccess(ctx: ASTContext, memberAccess: MemberAccess,
        unsolvedParams: HashMap<String, FuncParam>, resultConstrained: Bool): ParamMemUsage {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            if (let Some(refExpr) <- (baseExpr as RefExpr)) {
                let id = refExpr.ref.identifier.Val()
                if (unsolvedParams.contains(id)) {
                    let sig = MemSig(memberAccess.field.Val(), true, 0u64, 0u64)
                    let decls = HashSet<Decl>()
                    for (decl in ctx.Mem2Decls(sig)) {
                        decls.add(decl)
                    }
                    return ParamMemUsage(id, sig, decls, resultConstrained: resultConstrained)
                }
            }
        }
        return ParamMemUsage("", MemSig(), HashSet<Decl>())
    }

    // C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:175-186 FindCandidatesFromSubscript.
    private func FindCandidatesFromSubscript(ctx: ASTContext, subscriptExpr: SubscriptExpr,
        unsolvedParams: HashMap<String, FuncParam>, resultConstrained: Bool): ParamMemUsage {
        if (let Some(baseExpr) <- subscriptExpr.baseExpr) {
            if (let Some(refExpr) <- (baseExpr as RefExpr)) {
                let id = refExpr.ref.identifier.Val()
                if (unsolvedParams.contains(id)) {
                    let sig = MemSig("[]", false, UInt64(subscriptExpr.indexExprs.size), 0u64)
                    let decls = HashSet<Decl>()
                    for (decl in ctx.Mem2Decls(sig)) {
                        decls.add(decl)
                    }
                    return ParamMemUsage(id, sig, decls, resultConstrained: resultConstrained)
                }
            }
        }
        return ParamMemUsage("", MemSig(), HashSet<Decl>())
    }

    // C++ src/Sema/TypeCheckExpr/LambdaExpr.cpp:225-310 TryInferFromSyntaxInfo.
    private func TryInferFromSyntaxInfo(ctx: ASTContext, le: LambdaExpr): Unit {
        if (impl.typeManager.GetInnermostUnsolvedTyVars().isEmpty()) {
            return
        }
        let unsolvedParams = HashMap<String, FuncParam>()
        if (let Some(funcBody) <- le.funcBody) {
            if (!funcBody.paramLists.isEmpty()) {
                for (param in funcBody.paramLists[0].params) {
                    if (param.GetTy().getOrThrow().IsPlaceholder()) {
                        unsolvedParams[param.identifier.Val()] = param
                    }
                }
            }
        }
        if (unsolvedParams.isEmpty()) {
            return
        }

        let candidates = HashMap<String, HashSet<Decl>>()
        let memSigs = HashMap<String, ArrayList<MemSig>>()
        let resultConstrainedMemSigs = HashMap<String, HashSet<MemSig>>()
        let candidateIds = ArrayList<String>()
        let candiHandler = { candidate: ParamMemUsage =>
            if (candidate.id.isEmpty()) {
                false
            } else {
                if (!memSigs.contains(candidate.id)) {
                    memSigs[candidate.id] = ArrayList<MemSig>()
                }
                memSigs.get(candidate.id).getOrThrow().add(candidate.sig)
                if (candidate.resultConstrained) {
                    if (!resultConstrainedMemSigs.contains(candidate.id)) {
                        resultConstrainedMemSigs[candidate.id] = HashSet<MemSig>()
                    }
                    resultConstrainedMemSigs.get(candidate.id).getOrThrow().add(candidate.sig)
                }
                if (!candidates.contains(candidate.id)) {
                    candidates[candidate.id] = candidate.decls
                    candidateIds.add(candidate.id)
                } else if (let Some(existing) <- candidates.get(candidate.id)) {
                    let removed = ArrayList<Decl>()
                    for (oldDecl in existing) {
                        if (!candidate.decls.contains(oldDecl)) {
                            removed.add(oldDecl)
                        }
                    }
                    for (removedDecl in removed) {
                        let _ = existing.remove(removedDecl)
                    }
                }
                true
            }
        }
        let resultConstrained = Box<Bool>(false)
        let memberScanner = Box<(Node) -> VisitAction>({ _: Node => VisitAction.WALK_CHILDREN })
        memberScanner.value = { node: Node =>
            if (let Some(binaryExpr) <- (node as BinaryExpr)) {
                let old = resultConstrained.value
                resultConstrained.value = true
                let _ = Walker(binaryExpr.leftExpr.getOrThrow(), visitPre: memberScanner.value).Walk()
                let _ = Walker(binaryExpr.rightExpr.getOrThrow(), visitPre: memberScanner.value).Walk()
                resultConstrained.value = old
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(isExpr) <- (node as IsExpr)) {
                let old = resultConstrained.value
                resultConstrained.value = true
                let _ = Walker(isExpr.leftExpr.getOrThrow(), visitPre: memberScanner.value).Walk()
                resultConstrained.value = old
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(asExpr) <- (node as AsExpr)) {
                let old = resultConstrained.value
                resultConstrained.value = true
                let _ = Walker(asExpr.leftExpr.getOrThrow(), visitPre: memberScanner.value).Walk()
                resultConstrained.value = old
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(callExpr) <- (node as CallExpr)) {
                if (candiHandler(FindCandidatesFromCall(ctx, callExpr, unsolvedParams,
                    resultConstrained.value))) {
                    for (arg in callExpr.args) {
                        let argWalker = Walker(arg, visitPre: memberScanner.value)
                        let _ = argWalker.Walk()
                    }
                    return VisitAction.SKIP_CHILDREN
                }
            } else if (let Some(subscriptExpr) <- (node as SubscriptExpr)) {
                if (candiHandler(FindCandidatesFromSubscript(ctx, subscriptExpr, unsolvedParams,
                    resultConstrained.value))) {
                    for (indexExpr in subscriptExpr.indexExprs) {
                        let _ = Walker(indexExpr, visitPre: memberScanner.value).Walk()
                    }
                    return VisitAction.SKIP_CHILDREN
                }
            } else if (let Some(memberAccess) <- (node as MemberAccess)) {
                let _ = candiHandler(FindCandidatesFromAccess(ctx, memberAccess, unsolvedParams,
                    resultConstrained.value))
            }
            VisitAction.WALK_CHILDREN
        }
        if (let Some(funcBody2) <- le.funcBody) {
            let walker = Walker(funcBody2, visitPre: memberScanner.value)
            let _ = walker.Walk()
        }

        for (id in candidateIds) {
            if (let Some(param) <- unsolvedParams.get(id)) {
                if (let Some(tyVar) <- (param.GetTy().getOrThrow() as GenericsTy)) {
                    TryEnforceCandidate(tyVar, candidates.get(id) ?? HashSet<Decl>(), impl.typeManager,
                        memSigs: memSigs.get(id) ?? ArrayList<MemSig>(),
                        resultConstrainedMemSigs: resultConstrainedMemSigs.get(id) ?? HashSet<MemSig>())
                }
            }
        }
    }

    private func SolveLamExprParamTys(ctx: ASTContext, le: LambdaExpr): Bool {
        let tyVars = impl.typeManager.GetInnermostUnsolvedTyVars()
        let sol = LocalTypeArgumentSynthesis.SolveConstraints(impl.typeManager, impl.typeManager.constraints)
        var successful = false
        if (let Some(subst) <- sol) {
            if (!HasUnsolvedTyVars(subst, tyVars)) {
                ResetLambdaForReinfer(ctx, le)
                if (let Some(funcBody) <- le.funcBody) {
                    if (!funcBody.paramLists.isEmpty()) {
                        for (param in funcBody.paramLists[0].params) {
                            if (let Some(paramTy) <- param.GetTy()) {
                                param.SetTy(impl.typeManager.GetInstantiatedTy(paramTy, subst))
                            }
                        }
                    }
                    if (Ty.IsTyCorrect(SynthesizeNode(ctx, SynPos.EXPR_ARG, funcBody)) &&
                        (let Some(body) <- funcBody.body) && Ty.IsTyCorrect(body.GetTy())) {
                        le.SetTy(funcBody.GetTy().getOrThrow())
                        successful = true
                    }
                }
            }
        }
        if (!successful && DiagInferParamTyFail(le)) {
            return false
        }
        return true
    }

    internal func SynLamExpr(ctx: ASTContext, le: LambdaExpr): Ty {
        let funcBody = le.funcBody ?? return TypeManager.GetInvalidTy()
        if (funcBody.paramLists.isEmpty()) {
            return TypeManager.GetInvalidTy()
        }
        funcBody.retType = None
        AddRetTypeNode(funcBody)
        let retType = funcBody.retType.getOrThrow()
        retType.begin = le.begin
        retType.end = le.end

        let tyVarScope = TyVarScope(impl.typeManager, introducingNode: le)
        for (param in funcBody.paramLists[0].params) {
            let paramTy = if (let Some(typeNode) <- param.typeNode) {
                SynthesizeNode(ctx, SynPos.NONE, typeNode)
            } else {
                TypeManager.GetInvalidTy()
            }
            if (Ty.IsTyCorrect(paramTy)) {
                param.SetTy(paramTy)
            } else if (!ctx.funcArgReachable.contains(le) && (let None <- param.typeNode)) {
                param.SetTy(impl.typeManager.AllocTyVar(srcId: "T-Lam", needSolving: true))
            } else {
                if (let Some(diagValue) <- impl.diag) {
                    let builder = diagValue.DiagnoseRefactor(
                        BasicDiagKindRefactor.sema_lambdaExpr_must_have_type_annotation, param.begin)
                    builder.Emit()
                }
                le.SetTy(TypeManager.GetInvalidTy())
                EndTyVarScope(tyVarScope)
                return le.GetTy().getOrThrow()
            }
        }
        TryInferFromSyntaxInfo(ctx, le)
        let skipSolving = impl.typeManager.GetInnermostUnsolvedTyVars().isEmpty()
        var leTy: Ty = TypeManager.GetInvalidTy()
        try (ds = DiagSuppressor(impl.diag)) {
            leTy = SynthesizeNode(ctx, SynPos.EXPR_ARG, funcBody)
            if (skipSolving) {
                ds.ReportDiag()
            }
        }
        if (!Ty.IsTyCorrect(leTy) || (let None <- funcBody.body) ||
            !Ty.IsTyCorrect(funcBody.body.getOrThrow().GetTy())) {
            le.SetTy(TypeManager.GetInvalidTy())
            if (DiagInferParamTyFail(le)) {
                EndTyVarScope(tyVarScope)
                return le.GetTy().getOrThrow()
            }
        } else {
            if (skipSolving) {
                le.SetTy(funcBody.GetTy().getOrThrow())
            } else if (!SolveLamExprParamTys(ctx, le)) {
                EndTyVarScope(tyVarScope)
                return le.GetTy().getOrThrow()
            }
        }
        if (let Some(funcTy) <- (le.GetTy().getOrThrow() as FuncTy)) {
            retType.SetTy(funcTy.retTy)
        } else {
            retType.SetTy(TypeManager.GetInvalidTy())
        }
        EndTyVarScope(tyVarScope)
        return le.GetTy().getOrThrow()
    }

    private func ChkLamParamTys(ctx: ASTContext, le: LambdaExpr, formal: FuncTy,
        outParamTys: ArrayList<Ty>): Bool {
        CJC_ASSERT(le.funcBody.isSome() && !le.funcBody.getOrThrow().paramLists.isEmpty())
        let paramList = le.funcBody.getOrThrow().paramLists[0]
        let targetParamTys = formal.paramTys
        if (paramList.params.size != targetParamTys.size) {
            if (let Some(diagValue) <- impl.diag) {
                let builder = DiagnoseRefactor(
                    diagValue, BasicDiagKindRefactor.sema_param_miss_match, paramList)
                builder.AddMainHintArguments(
                    [targetParamTys.size.toString(), paramList.params.size.toString()])
                builder.Emit()
            }
            return false
        }
        for (idx in 0..paramList.params.size) {
            let param = paramList.params[idx]
            let targetParamTy = targetParamTys[idx]
            if (!ChkFuncParam(ctx, targetParamTy, param)) {
                return false
            }
            if (!impl.typeManager.IsSubtype(targetParamTy, param.GetTy().getOrThrow(),
                implicitBoxed: false, allowOptionBox: false)) {
                le.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            if ((let Some(instance) <- impl.ci) && instance.globalOptions.IsLocalModeAnalysis() &&
                (let Some(typeNode) <- param.typeNode)) {
                param.resolvedMode = typeNode.resolvedMode
                if (!impl.typeManager.IsModalCopyType(targetParamTy) &&
                    !formal.ParamMode(idx).IsSubMode(param.resolvedMode)) {
                    if (let Some(diag) <- impl.diag) {
                        let ty = targetParamTy.String()
                        DiagMismatchedTypesWithFoundTy(diag, param, ty + formal.ParamMode(idx).Suffix(),
                            ty + param.resolvedMode.Suffix())
                    }
                    return false
                }
            } else {
                // A contextual lambda parameter is pending until this formal is selected.
                param.resolvedMode = formal.ParamMode(idx)
            }
            outParamTys.add(param.GetTy().getOrThrow())
        }
        return true
    }

    private func ChkLamBody(ctx: ASTContext, funcBody: FuncBody): Bool {
        let previousFuncBody = currentFuncBody
        currentFuncBody = Some(funcBody)
        let bodyMatched = CheckFuncBody(ctx, funcBody)
        currentFuncBody = previousFuncBody
        if (bodyMatched && Ty.IsTyCorrect(funcBody.GetTy()) &&
            Ty.IsTyCorrect(funcBody.body.getOrThrow().GetTy())) {
            return true
        }
        funcBody.SetTy(TypeManager.GetInvalidTy())
        return false
    }

    internal func ChkLamExpr(ctx: ASTContext, target: Ty, le: LambdaExpr): Bool {
        CJC_ASSERT(le.funcBody.isSome() && !le.funcBody.getOrThrow().paramLists.isEmpty())
        ClearInvalidTypeCheckCache(ctx, le, target)
        ctx.lastTargetTypeMap[le] = target
        if (target.IsAny() || (le.TestAttr(Attribute.C) && target.IsCType())) {
            // A speculative generic call may have cached a join that masks
            // pending literals in the branches. There is no return context here.
            if (ctx.funcArgReachable.contains(le)) {
                ResetLambdaForReinfer(ctx, le)
                le.SetTy(SynLamExpr(ctx, le))
                ctx.SkipSynForCorrectTy(le)
            } else {
                le.SetTy(Synthesize(ctx, SynPos.EXPR_ARG, le))
            }
            let _ = ReplaceIdealTy(impl.typeManager, le, diag: impl.diag)
            return Ty.IsTyCorrect(le.GetTy())
        }
        let targetTy = UnboxOptionType(target)
        if (!Ty.IsTyCorrect(targetTy) || (targetTy as FuncTy).isNone()) {
            try (ds = DiagSuppressor(impl.diag)) {
                let synTy = Synthesize(ctx, SynPos.EXPR_ARG, le)
                le.SetTy(TypeManager.GetInvalidTy())
                if (!ds.HasError() && Ty.IsTyCorrect(synTy)) {
                    if (let Some(diagValue) <- impl.diag) {
                        DiagMismatchedTypesWithFoundTy(diagValue, le, target, synTy)
                    }
                }
                ds.ReportDiag()
            }
            return false
        }
        if (let Some(targetFuncTy) <- (targetTy as FuncTy)) {
            try (ds = DiagSuppressor(impl.diag)) {
                let paramTys = ArrayList<Ty>()
                let paramsMatched = ChkLamParamTys(ctx, le, targetFuncTy, paramTys)
                let retType = RefType()
                retType.begin = le.begin
                retType.end = le.end
                retType.SetTy(targetFuncTy.retTy)
                retType.resolvedMode = targetFuncTy.retMode
                retType.EnableAttr(Attribute.COMPILER_ADD)
                le.funcBody.getOrThrow().retType = Some(retType)
                ClearLambdaBodyForReCheck(le)
                let funcBody = le.funcBody.getOrThrow()
                if (ChkLamBody(ctx, funcBody) && paramsMatched) {
                    ds.ReportDiag()
                    var bodyRetTy = targetFuncTy.retTy
                    if (let Some(funcBodyTy) <- funcBody.GetTy()) {
                        if (let Some(bodyFuncTy) <- (funcBodyTy as FuncTy)) {
                            bodyRetTy = bodyFuncTy.retTy
                        }
                    }
                    let cfg = targetFuncTy.CopyConfig()
                    let params = funcBody.paramLists[0].params
                    cfg.paramModes = Array<ASTMode>(params.size, { i => params[i].resolvedMode })
                    let funcTy = impl.typeManager.GetFunctionTy(paramTys.toArray(), bodyRetTy, cfg: cfg)
                    funcBody.SetTy(funcTy)
                    le.SetTy(funcTy)
                    return true
                } else if (IsLambdaIncompatible(le, !paramsMatched)) {
                    ds.ReportDiag()
                    return false
                }
            }
            let enableMacroInLSP = if (let Some(instance) <- impl.ci) {
                instance.globalOptions.enableMacroInLSP
            } else {
                false
            }
            if (!enableMacroInLSP) {
                ClearLambdaBodyForReCheck(le)
            }
            let funcBody = le.funcBody.getOrThrow()
            funcBody.retType = None
            let bodyTy = SynthesizeNode(ctx, SynPos.EXPR_ARG, funcBody)
            if (Ty.IsTyCorrect(bodyTy) && !impl.typeManager.IsSubtype(bodyTy, targetTy)) {
                if (let Some(diagValue) <- impl.diag) {
                    DiagMismatchedTypesWithFoundTy(diagValue, le, targetTy, bodyTy)
                }
            }
            funcBody.SetTy(TypeManager.GetInvalidTy())
            le.SetTy(funcBody.GetTy().getOrThrow())
            return false
        }
        let _ = TcInvalid(le)
        return false
    }
}
