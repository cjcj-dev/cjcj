package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.sort.*
import cjcj::ast.*
import cjcj::sema.NativeFFI.ArkTS.arktsSupportRefs
import cjcj::basic.DiagArgument as BasicDiagArgument
import cjcj::basic.DiagKind as BasicDiagKind
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.*
import cjcj::utils.CJC_ASSERT

func TcUnitTy(): Ty {
    return TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
}
func TcBoolTy(): Ty {
    return TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
}
func TcInvalid(node: Node): Ty {
    let invalidTy = TypeManager.GetInvalidTy()
    node.SetTy(invalidTy)
    return invalidTy
}

func TcTyOrInvalid(node: Node): Ty {
    if (let Some(ty) <- node.GetTy()) {
        return ty
    }
    return TypeManager.GetInvalidTy()
}

func TcReplaceIdeal(typeManager: TypeManager, expr: Expr): Ty {
    if (let Some(exprTy) <- expr.GetTy()) {
        if (exprTy.IsIdeal()) {
            let replacedTy = typeManager.ReplaceIdealTy(exprTy)
            expr.SetTy(replacedTy)
            return replacedTy
        }
        return exprTy
    }
    return TypeManager.GetInvalidTy()
}

func GetTargetsSameASTKind(targets: ArrayList<Decl>): ASTKind {
    var result = ASTKind.INVALID_DECL
    for (target in targets) {
        if (result == ASTKind.INVALID_DECL && target.astKind != ASTKind.INVALID_DECL) {
            result = target.astKind
        }
        if (result != target.astKind) {
            return ASTKind.INVALID_DECL
        }
    }
    return result
}

func GetTargetsSameASTKind(allTargets: ArrayList<(Ty, ArrayList<Decl>)>): ASTKind {
    var result = ASTKind.INVALID_DECL
    for ((_, targets) in allTargets) {
        let kind = GetTargetsSameASTKind(targets)
        if (kind == ASTKind.INVALID_DECL || (result != ASTKind.INVALID_DECL && result != kind)) {
            return ASTKind.INVALID_DECL
        }
        result = kind
    }
    return result
}

func GetUpperBoundTargetsWithGivenKind(allTargets: ArrayList<(Ty, ArrayList<Decl>)>,
    kinds: ArrayList<ASTKind>): ArrayList<(Decl, ArrayList<Ty>)> {
    let results = ArrayList<(Decl, ArrayList<Ty>)>()
    for ((ty, targets) in allTargets) {
        for (target in targets) {
            if (!kinds.contains(target.astKind)) {
                continue
            }
            var found = false
            for ((resultTarget, upperBounds) in results) {
                if (resultTarget == target) {
                    upperBounds.add(ty)
                    found = true
                    break
                }
            }
            if (!found) {
                let upperBounds = ArrayList<Ty>()
                upperBounds.add(ty)
                results.add((target, upperBounds))
            }
        }
    }
    return results
}

func IsCloserToImpl(source: Decl, target: Decl): Bool {
    let updateAbstract = source.TestAttr(Attribute.ABSTRACT) && !target.TestAttr(Attribute.ABSTRACT)
    let updateNonInterface = !source.TestAttr(Attribute.ABSTRACT) && !target.TestAttr(Attribute.ABSTRACT) &&
        target.outerDecl.isSome() && target.outerDecl.getOrThrow().astKind != ASTKind.INTERFACE_DECL
    return updateAbstract || updateNonInterface
}

func DiagForGenericParamMemberNotFound(diag: BasicDiagnosticEngine, ma: MemberAccess,
    genericParamDecl: GenericParamDecl): Unit {
    if (Ty.IsTyCorrect(genericParamDecl.GetTy()) && genericParamDecl.GetTy().getOrThrow().IsGeneric()) {
        if (let Some(genericTy) <- (genericParamDecl.GetTy().getOrThrow() as GenericsTy)) {
            if (genericTy.isUpperBoundLegal) {
                let baseExpr = ma.baseExpr.getOrThrow()
                let builder = Diagnose(diag, baseExpr, BasicDiagKind.sema_invalid_field_expose_access,
                    args: [BasicDiagArgument(ma.field.Val()), BasicDiagArgument("exposed generic parameter"),
                        BasicDiagArgument(genericParamDecl.identifier.Val())])
                builder.Emit()
            }
        }
    }
}

func DiagAmbiguousUpperBoundTargets(diag: BasicDiagnosticEngine, ma: MemberAccess,
    targets: ArrayList<Decl>): Unit {
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_ambiguous_use, ma,
        arguments: [ma.field.Val()])
    for (target in targets) {
        let outerDecl = target.outerDecl.getOrThrow()
        var message = "found "
        if (outerDecl.astKind == ASTKind.EXTEND_DECL) {
            message += "extended "
        }
        message += DeclKindToString(target) + " member of '" + outerDecl.GetTy().getOrThrow().String() + "'"
        AddNote(builder, target, MakeRangeForDeclIdentifier(target), message)
    }
    builder.Emit()
}

func FoundSameSignatureMember(typeManager: TypeManager, decl: Decl, funcTy: FuncTy,
    methodSigs: ArrayList<(String, ArrayList<Ty>, Decl)>): Option<Int64> {
    for (idx in 0..methodSigs.size) {
        var sameParams = methodSigs[idx][1].size == funcTy.paramTys.size
        if (sameParams) {
            for (paramIdx in 0..funcTy.paramTys.size) {
                if (!(methodSigs[idx][1][paramIdx] == funcTy.paramTys[paramIdx])) {
                    sameParams = false
                    break
                }
            }
        }
        if (methodSigs[idx][0] == decl.identifier.Val() && sameParams && SameModalInputs(decl, methodSigs[idx][2])) {
            return Some(idx)
        }
    }
    if (!decl.TestAttr(Attribute.GENERIC)) {
        return None
    }
    for ((_, _, method) in methodSigs) {
        if (!method.TestAttr(Attribute.GENERIC)) {
            continue
        }
        let typeMapping = typeManager.GenerateGenericMappingFromGeneric(decl, method)
        if (let Some(instTy) <- (typeManager.GetInstantiatedTy(funcTy, typeMapping) as FuncTy)) {
            for (idx in 0..methodSigs.size) {
                var sameParams = methodSigs[idx][1].size == instTy.paramTys.size
                if (sameParams) {
                    for (paramIdx in 0..instTy.paramTys.size) {
                        if (!(methodSigs[idx][1][paramIdx] == instTy.paramTys[paramIdx])) {
                            sameParams = false
                            break
                        }
                    }
                }
                if (methodSigs[idx][0] == decl.identifier.Val() && sameParams && SameModalInputs(decl, methodSigs[idx][2])) {
                    return Some(idx)
                }
            }
        }
    }
    return None
}

func FoundSameSignatureMember(typeManager: TypeManager, decl: Decl, funcTy: FuncTy,
    methodSigs: ArrayList<(FuncTy, Decl)>): Option<Int64> {
    for (idx in 0..methodSigs.size) {
        if (methodSigs[idx][0] == funcTy && SameModalInputs(decl, methodSigs[idx][1])) {
            return Some(idx)
        }
    }
    if (!decl.TestAttr(Attribute.GENERIC)) {
        return None
    }
    for ((_, method) in methodSigs) {
        if (!method.TestAttr(Attribute.GENERIC)) {
            continue
        }
        let typeMapping = typeManager.GenerateGenericMappingFromGeneric(decl, method)
        if (let Some(instTy) <- (typeManager.GetInstantiatedTy(funcTy, typeMapping) as FuncTy)) {
            for (idx in 0..methodSigs.size) {
                if (methodSigs[idx][0] == instTy && SameModalInputs(decl, methodSigs[idx][1])) {
                    return Some(idx)
                }
            }
        }
    }
    return None
}

func CompNodeByPos(left: Decl, right: Decl): Bool {
    return left.begin.fileID < right.begin.fileID ||
        (left.begin.fileID == right.begin.fileID && left.begin < right.begin) ||
        (left.begin.fileID == right.begin.fileID && left.begin == right.begin && left.objectId < right.objectId)
}

func MergeFuncTargetsInUpperBounds(typeManager: TypeManager, ma: MemberAccess): ArrayList<Decl> {
    let methodSigs = ArrayList<(String, ArrayList<Ty>, Decl)>()
    let upperDecls = ArrayList<Decl>()
    if (let Some(upperBoundEntries) <- ma.GetFoundUpperBoundMapOrNone()) {
        for ((decl, _) in upperBoundEntries) {
            var found = false
            for (existing in upperDecls) {
                if (existing == decl) {
                    found = true
                    break
                }
            }
            if (!found) {
                upperDecls.add(decl)
            }
        }
    }
    sort(upperDecls, by: { left: Decl, right: Decl =>
        if (CompNodeByPos(left, right)) { Ordering.LT } else if (CompNodeByPos(right, left)) {
            Ordering.GT
        } else {
            Ordering.EQ
        }
    })
    for (decl in upperDecls) {
        if (decl.astKind != ASTKind.FUNC_DECL || !Ty.IsTyCorrect(decl.GetTy())) {
            continue
        }
        let mappings = MultiTypeSubst()
        typeManager.GenerateTypeMappingForUpperBounds(mappings, ma, decl)
        for (ty in typeManager.GetInstantiatedTys(decl.GetTy().getOrThrow(), mappings).values) {
            if (let Some(funcTy) <- (ty as FuncTy)) {
                if (!Ty.IsTyCorrect(funcTy)) {
                    continue
                }
                if (let Some(found) <- FoundSameSignatureMember(typeManager, decl, funcTy, methodSigs)) {
                    if (IsCloserToImpl(methodSigs[found][2], decl)) {
                        methodSigs.remove(at: found)
                        methodSigs.add((decl.identifier.Val(), funcTy.paramTys, decl))
                    }
                } else {
                    methodSigs.add((decl.identifier.Val(), funcTy.paramTys, decl))
                }
            }
        }
    }
    let targets = ArrayList<Decl>()
    for ((_, _, target) in methodSigs) {
        var found = false
        for (existing in targets) {
            if (existing == target) {
                found = true
                break
            }
        }
        if (!found) {
            targets.add(target)
        }
    }
    return targets
}

func MergeFuncTargetsInSum(typeManager: TypeManager, ma: MemberAccess): ArrayList<Decl> {
    let methodSigs = ArrayList<(FuncTy, Decl)>()
    let upperDecls = ArrayList<Decl>()
    if (let Some(upperBoundEntries) <- ma.GetFoundUpperBoundMapOrNone()) {
        for ((decl, _) in upperBoundEntries) {
            var found = false
            for (existing in upperDecls) {
                if (existing == decl) {
                    found = true
                    break
                }
            }
            if (!found) {
                upperDecls.add(decl)
            }
        }
    }
    sort(upperDecls, by: { left: Decl, right: Decl =>
        if (CompNodeByPos(left, right)) { Ordering.LT } else if (CompNodeByPos(right, left)) {
            Ordering.GT
        } else {
            Ordering.EQ
        }
    })
    for (decl in upperDecls) {
        if (decl.astKind != ASTKind.FUNC_DECL || !Ty.IsTyCorrect(decl.GetTy())) {
            continue
        }
        let mappings = MultiTypeSubst()
        typeManager.GenerateTypeMappingForUpperBounds(mappings, ma, decl)
        for (ty in typeManager.GetInstantiatedTys(decl.GetTy().getOrThrow(), mappings).values) {
            if (let Some(funcTy) <- (ty as FuncTy)) {
                if (!Ty.IsTyCorrect(funcTy)) {
                    continue
                }
                if (let Some(found) <- FoundSameSignatureMember(typeManager, decl, funcTy, methodSigs)) {
                    if (IsCloserToImpl(methodSigs[found][1], decl)) {
                        methodSigs.remove(at: found)
                        methodSigs.add((funcTy, decl))
                    }
                } else {
                    methodSigs.add((funcTy, decl))
                }
            }
        }
    }
    let targets = ArrayList<Decl>()
    for ((_, target) in methodSigs) {
        var found = false
        for (existing in targets) {
            if (existing == target) {
                found = true
                break
            }
        }
        if (!found) {
            targets.add(target)
        }
    }
    return targets
}

public func SynNameReferenceExpr(_: TypeManager, nre: NameReferenceExpr,
    diag!: Option<BasicDiagnosticEngine> = None): Ty {
    let _ = diag
    if (let Some(typeArguments) <- nre.GetTypeArgumentsOrNone()) {
        for (typeArg in typeArguments) {
            if (let Some(typeArgTy) <- typeArg.GetTy()) {
                if (!(nre.GetInstantiationTypesOrNone().map({ types => containsTy(types, typeArgTy) }) ?? false)) {
                    nre.instTys.add(typeArgTy)
                }
            }
        }
    }
    if (Ty.IsTyCorrect(nre.GetTy())) {
        return TcTyOrInvalid(nre)
    }
    return TcInvalid(nre)
}

func IsEnumNeedSynthesis(expr: Expr, target: Decl): Bool {
    if (!target.TestAttr(Attribute.ENUM_CONSTRUCTOR) || target.GetGeneric().isNone()) {
        return false
    }
    var ref = expr
    if (let Some(memberAccess) <- (expr as MemberAccess)) {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            ref = baseExpr
        }
    }
    return NeedFurtherInstantiation(ref)
}

func CheckInferrableEnumReference(diag: Option<BasicDiagnosticEngine>, typeManager: TypeManager,
    expr: Expr, target: Ty): Bool {
    let refineResult = EnumSugarTargetsFinder.RefineTargetTy(typeManager, target, expr.GetTarget())
    if (let None <- refineResult) {
        if (let Some(diagValue) <- diag) {
            Diagnose(diagValue, expr, BasicDiagKind.sema_generic_type_without_type_argument).Emit()
        }
        return false
    }
    var targetTy = refineResult.getOrThrow()
    if (target.IsInterface()) {
        let candidateTys = Promotion(typeManager).Downgrade(targetTy, target)
        if (candidateTys.values.isEmpty()) {
            if (let Some(diagValue2) <- diag) {
                DiagUnableToInferExpr(diagValue2, expr)
            }
            return false
        }
        targetTy = candidateTys.values[0]
    }
    expr.SetTy(targetTy)
    var ref = expr
    if (let Some(memberAccess2) <- (expr as MemberAccess)) {
        if (let Some(baseExpr2) <- memberAccess2.baseExpr) {
            ref = baseExpr2
            ref.SetTy(targetTy)
        }
    }
    if (let Some(reference) <- (ref as NameReferenceExpr)) {
        reference.ClearInstantiationTypes()
        for (argTy in targetTy.typeArgs) {
            reference.instTys.add(argTy)
        }
    }
    return true
}

private func CheckNonFunctionReference(diag: Option<BasicDiagnosticEngine>, typeManager: TypeManager, target: Ty,
    refNode: Expr): Bool {
    let refTarget = refNode.GetTarget()
    let checkEnumCtor = if (let Some(targetDecl) <- refTarget) {
        targetDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)
    } else {
        false
    }
    if (checkEnumCtor && IsEnumNeedSynthesis(refNode, refTarget.getOrThrow())) {
        return CheckInferrableEnumReference(diag, typeManager, refNode, target)
    }
    let refTy = refNode.GetTy() ?? TypeManager.GetInvalidTy()
    let isWellTyped = typeManager.IsSubtype(refTy, target)
    if (!isWellTyped) {
        if (let Some(diagValue) <- diag) {
            DiagMismatchedTypes(diagValue, refNode, target)
        }
        refNode.SetTy(TypeManager.GetInvalidTy())
    }
    return isWellTyped
}

private func containsTy(values: ArrayList<Ty>, ty: Ty): Bool {
    for (value in values) {
        if (SameTy(value, ty)) {
            return true
        }
    }
    return false
}

extend TypeChecker {
    public func ChkRefExpr(ctx: ASTContext, target: Ty, nre: NameReferenceExpr): Bool {
        let _ = Synthesize(ctx, SynPos.EXPR_ARG, nre)
        let targets = GetFuncTargets(nre)
        if (targets.isEmpty()) {
            return CheckNonFunctionReference(impl.diag, impl.typeManager, target, nre)
        }
        var matched: UInt32 = 0u32
        CJC_ASSERT(nre.IsReferenceExpr())
        RemoveDuplicateElements(targets)
        let funcTargets = ArrayList<FuncDecl>()
        for (candidate in targets) {
            funcTargets.add(candidate.getOrThrow())
        }
        mpImpl.RemoveCommonCandidatesIfHasSpecific(funcTargets)
        let pair = CollectValidFuncTys(impl.typeManager, impl.diag, ctx, funcTargets, nre,
            targetTy: target as FuncTy)
        var resultMapping = TypeSubst()
        var matchedFd: Option<FuncDecl> = None
        var validCandidateTy: Option<Ty> = None
        let viable = ArrayList<FuncDecl>()
        let matches = ArrayList<(FuncDecl, Ty, TypeSubst)>()
        for (candidate in pair.candidates) {
            let (fd, fdTy, _) = candidate
            if (!impl.typeManager.IsSubtype(fdTy, target)) {
                if (validCandidateTy.isNone() && Ty.IsTyCorrect(fdTy) &&
                    !(fdTy as FuncTy).getOrThrow().retTy.IsQuest()) {
                    validCandidateTy = Some(fdTy)
                }
                continue
            }
            viable.add(fd)
            matches.add(candidate)
        }
        FilterBoundMethodReceivers(impl.typeManager, ctx, nre, viable)
        for ((fd, fdTy, mapping) in matches) {
            if (!viable.contains(fd)) { continue }
            if (matched != 0u32) {
                matched++
                break
            }
            matched++
            ReplaceTarget(nre, Some<Decl>(fd))
            matchedFd = Some(fd)
            nre.SetTy(fdTy)
            resultMapping = mapping
        }
        nre.SetTy(TypeManager.GetNonNullTy(nre.GetTy().getOrThrow()))
        if (nre.GetTy().getOrThrow().IsQuest()) {
            nre.SetTy(TypeManager.GetInvalidTy())
        }
        if (matched > 1u32) {
            if (let Some(diag) <- impl.diag) {
                Diagnose(diag, nre, BasicDiagKind.sema_ambiguous_func_ref,
                    args: [BasicDiagArgument(funcTargets[0].identifier.Val())]).Emit()
            }
        } else if (matched == 0u32) {
            if (Ty.IsTyCorrect(nre.GetTy()) && nre.GetTy().getOrThrow().HasQuestTy()) {
                DiagUnableToInferReturnType(impl.diag.getOrThrow(), funcTargets[0], nre)
            } else if (pair.genericIgnored) {
                if (let Some(diag2) <- impl.diag) {
                    Diagnose(diag2, nre, BasicDiagKind.sema_generic_type_without_type_argument).Emit()
                }
            } else if (let Some(candidateTy) <- validCandidateTy) {
                DiagMismatchedTypesWithFoundTy(impl.diag.getOrThrow(), nre, target, candidateTy)
            } else if (let Some(diag3) <- impl.diag) {
                Diagnose(diag3, nre, BasicDiagKind.sema_no_match_function_declaration_for_ref,
                    args: [BasicDiagArgument(funcTargets[0].identifier.Val())]).Emit()
            }
            if (funcTargets.size > 1) {
                ReplaceTarget(nre, None)
            }
        } else {
            let selected = matchedFd.getOrThrow()
            if (IsGenericUpperBoundCall(nre, selected)) {
                nre.matchedParentTy = Some(impl.typeManager.GetInstantiatedTy(
                    selected.outerDecl.getOrThrow().GetTy().getOrThrow(), resultMapping))
            }
            InstantiateReferenceType(ctx, nre, instantiateMap: resultMapping)
        }
        return matched != 0u32
    }

    private func NeedSynOnUsed(target: Decl): Bool {
        if (target.IsTypeDecl() || target.astKind == ASTKind.FUNC_PARAM) {
            return false
        }
        if (!Ty.IsTyCorrect(target.GetTy())) {
            return true
        }
        return target.GetTy().getOrThrow().HasQuestTy()
    }

    internal func ChkOperatorFuncIfTyCannotBeInferred(ctx: ASTContext, be: BinaryExpr): Bool {
        let callExpr = (be.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        var operatorFuncDecl = callExpr.resolvedFunction
        if (let None <- operatorFuncDecl) {
            let baseFunc = callExpr.baseFunc.getOrThrow()
            if (let Some(target) <- baseFunc.GetTarget()) {
                operatorFuncDecl = target as FuncDecl
            }
        }
        if (let Some(funcDecl) <- operatorFuncDecl) {
            if (NeedSynOnUsed(funcDecl)) {
                let targetTy = SynthesizeDecl(ctx, funcDecl)
                if (targetTy.HasQuestTy()) {
                    be.SetTy(TypeManager.GetInvalidTy())
                    be.EnableAttr(Attribute.IS_BROKEN)
                    if ((let Some(results) <- currentBodyResults) && !results.Owns(funcDecl)) {
                        throw DeferBodyToSerialException()
                    }
                    funcDecl.EnableAttr(Attribute.IS_BROKEN)
                    DiagUnableToInferReturnType(impl.diag.getOrThrow(), funcDecl, be)
                    return true
                }
            }
        }
        return false
    }

    internal func SynTargetOnUsed(ctx: ASTContext, nameReference: NameReferenceExpr, target: Decl): Bool {
        if (NeedSynOnUsed(target)) {
            var declToSynthesize = target
            if (let Some(varDecl) <- (target as VarDecl)) {
                let outerVarDecl = ctx.GetOuterVarDeclAbstract(varDecl)
                declToSynthesize = if (outerVarDecl.TestAttr(Attribute.GLOBAL)) { outerVarDecl } else { varDecl }
            }
            let targetTy = SynthesizeDecl(ctx, declToSynthesize)
            if (let Some(funcDecl) <- (declToSynthesize as FuncDecl)) {
                if (targetTy.HasQuestTy()) {
                    DiagUnableToInferReturnType(impl.diag.getOrThrow(), funcDecl, nameReference)
                    return false
                }
            }
        }
        return true
    }

    private func GetDeclOfThisType(ctx: ASTContext, expr: Expr): Option<Decl> {
        var decl: Option<Decl> = None
        if (let Some(memberAccess) <- (expr as MemberAccess)) {
            if ((let Some(baseExpr) <- memberAccess.baseExpr) && (let Some(baseTy) <- baseExpr.GetTy()) &&
                (let Some(classTy) <- (baseTy as ClassTy)) && (let Some(classDecl) <- classTy.declPtr)) {
                decl = Some(classDecl)
            }
        } else if (let Some(refExpr) <- (expr as RefExpr)) {
            if ((let Some(baseFunc) <- refExpr.GetTarget()) &&
                (let Some(varDecl) <- (baseFunc as VarDecl)) &&
                (let Some(initializer) <- varDecl.initializer) &&
                initializer.astKind == ASTKind.MEMBER_ACCESS) {
                let memberInitializer = (initializer as MemberAccess).getOrThrow()
                let baseTarget = memberInitializer.baseExpr.getOrThrow().GetTarget()
                if ((let Some(target) <- baseTarget) && (let Some(targetTy) <- target.GetTy()) &&
                    targetTy.IsClass()) {
                    let classTy = (targetTy as ClassTy).getOrThrow()
                    if (let Some(classDecl) <- classTy.declPtr) {
                        decl = Some(classDecl)
                    }
                }
            } else if (let Some(outMostFunc) <- ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC,
                expr.scopeName)) {
                let funcDecl = (outMostFunc.node.getOrThrow() as FuncDecl).getOrThrow()
                if (let Some(classLikeDecl) <- funcDecl.funcBody.getOrThrow().parentClassLike) {
                    decl = Some(classLikeDecl)
                }
            }
        }
        return decl
    }

    private func DynamicBindingThisType(ctx: ASTContext, baseExpr: Expr, funcDecl: FuncDecl,
        typeMapping: SubstPack): Option<Ty> {
        if (!IsFuncReturnThisType(funcDecl)) {
            return None
        }
        let rawFuncTy = if (Ty.IsTyCorrect(baseExpr.GetTy()) && baseExpr.GetTy().getOrThrow().IsFunc()) {
            baseExpr.GetTy().getOrThrow()
        } else {
            funcDecl.GetTy().getOrThrow()
        }
        if (let None <- (rawFuncTy as FuncTy)) {
            return None
        }
        let funcTy = (rawFuncTy as FuncTy).getOrThrow()
        if ((let Some(declOfThisType) <- GetDeclOfThisType(ctx, baseExpr)) &&
            (let Some(classDecl) <- (declOfThisType as ClassDecl)) && Ty.IsTyCorrect(classDecl.GetTy())) {
            let thisTy = impl.typeManager.ApplySubstPack(
                impl.typeManager.GetClassThisTy(classDecl, classDecl.GetTy().getOrThrow().typeArgs.toArray()),
                typeMapping)
            baseExpr.SetTy(impl.typeManager.GetFunctionTy(funcTy.paramTys.toArray(), thisTy, cfg: funcTy.CopyConfig()))
            return Some(thisTy)
        } else if (let Some(memberAccess) <- (baseExpr as MemberAccess)) {
            if (let Some(memberBase) <- memberAccess.baseExpr) {
                if (let Some(genericTy) <- (memberBase.GetTy().getOrThrow() as GenericsTy)) {
                    baseExpr.SetTy(impl.typeManager.GetFunctionTy(funcTy.paramTys.toArray(), genericTy, cfg: funcTy.CopyConfig()))
                    return Some(genericTy)
                }
            }
        }
        return None
    }

    internal func InstantiateReferenceType(ctx: ASTContext, expr: NameReferenceExpr,
        instantiateMap!: TypeSubst = TypeSubst()): Unit {
        if (expr.compilerAddedTyArgs) {
            expr.ClearTypeArguments()
        }
        let target = expr.GetTarget()
        if (HasSyntaxTypeArguments(expr)) {
            if (let Some(targetDecl) <- target) {
                if (targetDecl.astKind != ASTKind.TYPE_ALIAS_DECL) {
                    let _ = UpdateInstTysWithTypeArgs(expr)
                }
            }
            impl.CheckGenericExpr(expr)
        }
        let typeMapping = SubstPack()
        if (instantiateMap.IsEmpty()) {
            typeMapping.Merge(impl.GenerateGenericTypeMapping(ctx, expr))
            let tys = impl.typeManager.ApplySubstPackNonUniq(expr.GetTy().getOrThrow(), typeMapping,
                ignoreUnsolved: true)
            let cannotInfer = tys.values.size != 1 && target.isSome() &&
                target.getOrThrow().astKind == ASTKind.FUNC_DECL && !ctx.HasTargetTy(expr)
            if (cannotInfer) {
                let builder = Diagnose(impl.diag.getOrThrow(), expr, BasicDiagKind.sema_ambiguous_func_ref,
                    args: [BasicDiagArgument(target.getOrThrow().identifier.Val())])
                builder.Emit()
            }
            expr.SetTy(tys.values[0])
        } else {
            impl.typeManager.PackMapping(typeMapping, instantiateMap)
            expr.SetTy(impl.typeManager.GetInstantiatedTy(expr.GetTy().getOrThrow(), instantiateMap))
        }
        if (!Ty.IsTyCorrect(expr.GetTy())) {
            expr.SetTy(TypeManager.GetInvalidTy())
        } else if ((let Some(targetDecl) <- target) && (let Some(funcDecl) <- (targetDecl as FuncDecl))) {
            let _ = DynamicBindingThisType(ctx, expr, funcDecl, typeMapping)
        }
    }

    private func IsAllFuncDecl(results: ArrayList<Option<Decl>>): Bool {
        for (target in results) {
            if (let Some(value) <- target) {
                if (value.astKind != ASTKind.FUNC_DECL && value.astKind != ASTKind.MACRO_DECL) {
                    return false
                }
            }
        }
        return true
    }

    // C++ src/Sema/TypeCheckExpr/NameReferenceExpr.cpp:538-565
    // TypeCheckerImpl::LookupShadowedTopLevelTypeByName.
    internal func LookupShadowedTopLevelTypeByName(
        ctx: ASTContext, name: String, scopeName: String, node: Node): Option<Decl> {
        if (scopeName.isEmpty() || name.isEmpty()) {
            return None
        }
        let topLevel = impl.LookupTopLevel(ctx, name, scopeName, node)
        var found: Option<Decl> = None
        for (decl in topLevel) {
            if (!decl.IsTypeDecl()) {
                continue
            }
            if (!decl.IsStructOrClassDecl() && decl.astKind != ASTKind.ENUM_DECL) {
                continue
            }
            if ((let Some(previous) <- found) && previous != decl) {
                return None
            }
            found = Some(decl)
        }
        return found
    }

    internal func SynthesizeNameReference(ctx: ASTContext, nameRef: NameReferenceExpr): Ty {
        if (impl.typeManager.GetUnsolvedTyVars().isEmpty() && ctx.IsSynSkippedForCorrectTy(nameRef)) {
            return nameRef.GetTy() ?? TypeManager.GetInvalidTy()
        }
        if (let Some(typeArguments) <- nameRef.GetTypeArgumentsOrNone()) {
            for (typeArg in typeArguments) {
                impl.SetTypeTy(ctx, typeArg)
            }
        }
        if (let Some(memberAccess) <- (nameRef as MemberAccess)) {
            InferMemberAccess(ctx, memberAccess)
            return memberAccess.GetTy().getOrThrow()
        }
        let ty = SynNameReferenceExpr(impl.typeManager, nameRef, diag: impl.diag)
        if (Ty.IsTyCorrect(ty)) {
            if (ty.HasGeneric() && (let Some(instTypes) <- nameRef.GetInstantiationTypesOrNone()) &&
                !instTypes.isEmpty()) {
                if (let Some(targetForInstTys) <- nameRef.GetTarget()) {
                    if (targetForInstTys.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                        if (let Some(genericDeclForInstTys) <- targetForInstTys.outerDecl) {
                            let instTyMapping = GenerateTypeMapping(genericDeclForInstTys, instTypes)
                            let instTy = impl.typeManager.GetInstantiatedTy(ty, instTyMapping)
                            if (Ty.IsTyCorrect(instTy)) {
                                nameRef.SetTy(instTy)
                                return instTy
                            }
                        }
                    }
                }
            }
            let typeMapping = impl.GenerateGenericTypeMapping(ctx, nameRef)
            let tys = impl.typeManager.ApplySubstPackNonUniq(ty, typeMapping, ignoreUnsolved: true)
            if (let Some(targetForMapping) <- nameRef.GetTarget()) {
                let isFuncTarget = if (let Some(_) <- (targetForMapping as FuncDecl)) { true } else { false }
                if (tys.values.size != 1 && isFuncTarget && !ctx.HasTargetTy(nameRef)) {
                    if (let Some(diagValue) <- impl.diag) {
                        let builder = diagValue.Diagnose(nameRef.begin, nameRef.end,
                            BasicDiagKind.sema_ambiguous_func_ref,
                            args: [BasicDiagArgument(targetForMapping.identifier.Val())])
                        builder.Emit()
                    }
                }
            }
            nameRef.SetTy(tys.values[0])
            return tys.values[0]
        }
        return ty
    }

    private func InferCFuncExpr(ctx: ASTContext, re: RefExpr): Unit {
        let args = re.GetTypeArgumentsOrNone()
        if ((args.map({ items => items.size }) ?? 0) != 1) {
            if (let Some(diagValue) <- impl.diag) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_generic_argument_no_match,
                    re, MakeRange(re.GetBegin(), re.GetEnd())).Emit()
            }
            re.SetTy(TypeManager.GetInvalidTy())
            return
        }
        let typeArgument = args.getOrThrow()[0]
        let funcType = match (typeArgument as FuncType) {
            case Some(value) => value
            case None =>
                if (let Some(diagValue) <- impl.diag) {
                    diagValue.Diagnose(typeArgument.GetBegin(), typeArgument.GetEnd(),
                        BasicDiagKind.sema_cfunc_type).Emit()
                }
                re.SetTy(TypeManager.GetInvalidTy())
                return
        }
        let paramTys = ArrayList<Ty>()
        for (paramType in funcType.paramTypes) {
            paramType.SetTy(GetTyFromASTType(impl.typeManager, ctx, paramType))
            paramTys.add(paramType.GetTy() ?? TypeManager.GetInvalidTy())
        }
        let retType = funcType.retType.getOrThrow()
        retType.SetTy(GetTyFromASTType(impl.typeManager, ctx, retType))
        let cfg = FuncTyConfig()
        cfg.isC = true
        let resTy = impl.typeManager.GetFunctionTy(paramTys.toArray(), retType.GetTy() ?? TypeManager.GetInvalidTy(),
            cfg: cfg)
        re.SetTy(resTy)
    }

    internal func CheckNameReferenceExpr(ctx: ASTContext, realTarget: Ty, nameRef: NameReferenceExpr): Bool {
        typeCheckExprPutTargetType(ctx, nameRef, realTarget)
        if (let Some(refExpr) <- (nameRef as RefExpr)) {
            InferRefExpr(ctx, refExpr)
        } else {
            let _ = SynthesizeNameReference(ctx, nameRef)
        }
        let ok = this.ChkRefExpr(ctx, realTarget, nameRef)
        if (ok) {
            ctx.SkipSynForCorrectTy(nameRef)
        }
        return FinishCheck(ctx, nameRef, ok)
    }

    func ReplaceWithGenericTyInInheritableDecl(
        ty: Option<Ty>, outerDecl: Decl, id: InheritableDecl): Option<Ty> {
        if ((let None <- ty) || !ty.getOrThrow().HasGeneric()) {
            return ty
        }
        var typeMapping = MultiTypeSubst()
        if ((let Some(currentTy) <- outerDecl.GetTy()) && (let Some(idTy) <- id.GetTy())) {
            typeMapping = Promotion(impl.typeManager).GetPromoteTypeMapping(currentTy, idTy)
        }
        if (typeMapping.entries.isEmpty()) {
            return ty
        }
        return impl.typeManager.GetBestInstantiatedTy(ty.getOrThrow(), typeMapping)
    }

    func InferTypeOfThis(re: RefExpr, objDecl: InheritableDecl): Option<Ty> {
        let outerDecl = objDecl
        var typeDecl = outerDecl
        if (let Some(extendDecl) <- (typeDecl as ExtendDecl)) {
            if ((let Some(extendedType) <- extendDecl.extendedType) &&
                (let Some(extendedTy) <- extendedType.GetTy())) {
                if (extendedTy.IsBuiltin()) {
                    return extendedTy
                }
                if (let Some(realTypeDecl) <- Ty.GetDeclPtrOfTy(Some(extendedTy))) {
                    if (let Some(inheritableDecl) <- (realTypeDecl as InheritableDecl)) {
                        typeDecl = inheritableDecl
                    } else {
                        return TypeManager.GetInvalidTy()
                    }
                } else {
                    return TypeManager.GetInvalidTy()
                }
            }
        }
        ReplaceTarget(re, Some(typeDecl))
        var ret = ReplaceWithGenericTyInInheritableDecl(outerDecl.GetTy(), outerDecl, typeDecl)
        if ((let Some(rawRet) <- ret) && (let Some(classTy) <- (rawRet as ClassTy))) {
            ret = Some(impl.typeManager.GetClassThisTy(
                classTy.decl.getOrThrow(), classTy.typeArgs.toArray()))
        }
        return ret
    }

    func InferTypeOfSuper(re: RefExpr, objDecl: InheritableDecl): Option<Ty> {
        if (let None <- (objDecl as ClassDecl)) {
            return TypeManager.GetInvalidTy()
        }
        let classDecl = (objDecl as ClassDecl).getOrThrow()
        if (let Some(rawTy) <- classDecl.GetTy()) {
            if (let Some(classTy) <- (rawTy as ClassTy)) {
                if (let Some(superClassTy) <- classTy.GetSuperClassTy()) {
                    let superDecl = superClassTy.declPtr.getOrThrow()
                    ReplaceTarget(re, Some(superDecl))
                    return ReplaceWithGenericTyInInheritableDecl(superDecl.GetTy(), objDecl, superDecl)
                }
            }
        }
        return TypeManager.GetInvalidTy()
    }

    func CheckThisOrSuper(ctx: ASTContext, re: RefExpr): Unit {
        re.SetTy(TypeManager.GetInvalidTy())
        let symbol = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, re.scopeName)
        if ((let None <- symbol) || (let None <- symbol.getOrThrow().node) ||
            (let None <- (symbol.getOrThrow().node.getOrThrow() as InheritableDecl))) {
            Diagnose(impl.diag.getOrThrow(), re, BasicDiagKind.sema_this_super_use_error_outside_class,
                args: [BasicDiagArgument(re.ref.identifier.Val())]).Emit()
            return
        }
        let node = symbol.getOrThrow().node.getOrThrow()
        let decl = (node as InheritableDecl).getOrThrow()
        if (re.isThis) {
            re.SetTy(InferTypeOfThis(re, decl).getOrThrow())
        } else {
            re.SetTy(InferTypeOfSuper(re, decl).getOrThrow())
        }
    }

    func InferRefExpr(ctx: ASTContext, re: RefExpr): Unit {
        if (RestoreArkTSSupportExpr(impl.typeManager, re)) { return }
        if ((let Some(target) <- re.ref.target) && Ty.IsTyCorrect(re.GetTy()) &&
            !target.GetTy().getOrThrow().IsPlaceholder()) {
            return
        }
        var isWellTyped = true
        if (let Some(typeArguments) <- re.GetTypeArgumentsOrNone()) {
            for (typeArgument in typeArguments) {
                isWellTyped = Ty.IsTyCorrect(SynthesizeNode(ctx, SynPos.EXPR_ARG, typeArgument)) && isWellTyped
            }
        }
        if (re.isThis || re.isSuper) {
            CheckThisOrSuper(ctx, re)
            return
        }
        var isCustomAnnotation = false
        if ((let Some(callOrPattern) <- re.callOrPattern) &&
            (let Some(callExpr) <- (callOrPattern as CallExpr)) && callExpr.callKind == CallKind.CALL_ANNOTATION) {
            isCustomAnnotation = true
        }
        let lookupScope = if (isCustomAnnotation) { TOPLEVEL_SCOPE_NAME } else { re.scopeName }
        let targets = ArrayList<Option<Decl>>()
        for (target in impl.Lookup(ctx, re.ref.identifier.Val(), lookupScope, re,
            isSetter: re.TestAttr(Attribute.LEFT_VALUE))) {
            targets.add(Some(target))
        }
        var allMacroFuncs = true
        for (target in targets) {
            if (!target.getOrThrow().TestAttr(Attribute.MACRO_FUNC)) {
                allMacroFuncs = false
                break
            }
        }
        if (!isCustomAnnotation && !re.TestAttr(Attribute.MACRO_INVOKE_BODY) && allMacroFuncs) {
            let (resolved, resolvedTargets) = EnumSugarChecker(impl, ctx, re).Resolve()
            if (resolved) {
                if (resolvedTargets.isEmpty()) {
                    re.SetTy(TypeManager.GetInvalidTy())
                }
                return
            }
            targets.clear()
            for (target in resolvedTargets) {
                targets.add(Some(target))
            }
        }
        if (!FilterAndCheckTargetsOfRef(
            impl.diag.getOrThrow(), impl.typeManager, ctx, re, targets,
            impl.importManager.getOrThrow()) || !isWellTyped) {
            re.SetTy(TypeManager.GetInvalidTy())
            return
        }
        let nonNullTargets = ArrayList<Decl>()
        for (candidate in targets) {
            if (let Some(value) <- candidate) { nonNullTargets.add(value) }
        }
        var decl = GetAccessibleDecl(impl.typeManager, ctx, re, nonNullTargets,
            importManager: impl.importManager)
        if (let None <- decl) {
            decl = targets[0]
        }
        ModifyTargetOfRef(re, decl.getOrThrow(), targets)
        let target = re.ref.target.getOrThrow()
        if (target.IsBuiltIn()) {
            if ((let Some(builtInDecl) <- (target as BuiltInDecl)) && builtInDecl.IsType(BuiltInType.CFUNC)) {
                InferCFuncExpr(ctx, re)
                return
            }
        }
        var hasCallOrPattern = false
        if (let Some(_) <- re.callOrPattern) {
            hasCallOrPattern = true
        }
        if (IsAllFuncDecl(targets) && targets.size > 1 && (hasCallOrPattern || ctx.HasTargetTy(re))) {
            re.SetTy(TypeManager.GetQuestTy())
            return
        }
        if (!SynTargetOnUsed(ctx, re, target)) {
            re.SetTy(TypeManager.GetInvalidTy())
            return
        }
        re.SetTy(impl.typeManager.SubstituteTypeAliasInTy(target.GetTy().getOrThrow()))
        if (!decl.getOrThrow().IsFunc() || re.isAlone) {
            InstantiateReferenceType(ctx, re)
        }
        if (Ty.IsInitialTy(re.GetTy())) {
            re.SetTy(TypeManager.GetInvalidTy())
        }
    }
}

// A speculative clear drops the AST target but must preserve the lowering pass's SDK binding.
func RestoreArkTSSupportExpr(tm: TypeManager, ref: RefExpr): Bool {
    if (ref.ref.target.isSome()) { return false }
    let decl = arktsSupportRefs.get(ref) ?? return false
    ref.ref.target = decl
    ref.ref.targets.clear()
    ref.ref.targets.add(decl)
    ref.SetTy(if (decl is PackageDecl) { TypeManager.GetInvalidTy() } else {
        tm.SubstituteTypeAliasInTy(decl.GetTy().getOrThrow())
    })
    return true
}
