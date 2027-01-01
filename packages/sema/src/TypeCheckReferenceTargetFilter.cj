package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::modules.SemaImportManager

private func TypeCheckReferenceContainsDecl<T>(decls: ArrayList<T>, decl: Decl): Bool where T <: Decl {
    for (candidate in decls) {
        if (SameDecl(decl, candidate)) { return true }
    }
    return false
}

private func TypeCheckReferenceFilterShadowedFuncs(tm: TypeManager, targets: ArrayList<Option<Decl>>): Unit {
    if (!TypeCheckReferenceAllFuncDecl(targets)) {
        return
    }
    let funcs = ArrayList<FuncDecl>()
    for (target in targets) {
        if (let Some(decl) <- target) {
            if (let Some(funcDecl) <- (decl as FuncDecl)) {
                TypeCheckReferenceAddUniqueFunc(tm, funcs, funcDecl)
            }
        }
    }
    let filtered = ArrayList<FuncDecl>(funcs)
    for (funcDecl in funcs) {
        let currentLevel = TypeCheckReferenceFuncScopeLevel(funcDecl)
        filtered.removeIf({ target =>
            !SameDecl(funcDecl, target) &&
                TypeCheckReferenceFuncScopeLevel(target) < currentLevel &&
                TypeCheckReferenceSameFuncSignature(tm, funcDecl, target)
        })
    }
    targets.removeIf({ target =>
        if (let Some(funcDecl) <- target.flatMap({ decl => decl as FuncDecl })) {
            !TypeCheckReferenceContainsDecl(filtered, funcDecl)
        } else {
            false
        }
    })
}

private func TypeCheckReferenceFilterMacroFuncTargets(curFuncBody: Option<FuncBody>,
    targets: ArrayList<Option<Decl>>): Unit {
    if (curFuncBody.map({ body => body.TestAttr(Attribute.MACRO_INVOKE_BODY) }) ?? false) {
        return
    }
    targets.removeIf({ target => target.map({ decl => decl.TestAttr(Attribute.MACRO_FUNC) }) ?? false })
}

private func TypeCheckReferenceFilterCandidatesForRef(
    tm: TypeManager,
    ctx: ASTContext,
    re: RefExpr,
    targets: ArrayList<Option<Decl>>
): Unit {
    let curFuncBody = TypeCheckReferenceGetCurFuncBody(ctx, re.scopeName)
    TypeCheckReferenceFilterMacroFuncTargets(curFuncBody, targets)
    if (let Some(outerDecl) <- TypeCheckReferenceGetCurInheritableDecl(ctx, re.scopeName)) {
        let nonNullTargets = ArrayList<Decl>()
        for (target in targets) {
            if (let Some(decl) <- target) { nonNullTargets.add(decl) }
        }
        let _ = TypeCheckReferenceFilterTargetsInExtend(tm, re, outerDecl.GetTy(), nonNullTargets)
        targets.removeIf({ target =>
            target.map({ decl => !TypeCheckReferenceContainsDecl(nonNullTargets, decl) }) ?? false
        })
    }
    TypeCheckReferenceFilterShadowedFuncs(tm, targets)
}

private func TypeCheckReferenceCheckForQuestFuncRetType(
    diag: BasicDiagnosticEngine,
    target: Decl,
    expr: Expr,
    hasTargetTy: Bool
): Bool {
    if (hasTargetTy) {
        return true
    }
    if (target.astKind != ASTKind.FUNC_DECL) {
        return true
    }
    if (let Some(targetTy) <- target.GetTy()) {
        if (Ty.IsTyCorrect(targetTy) && targetTy.HasQuestTy()) {
            let builder = diag.DiagnoseRefactor(
                BasicDiagKindRefactor.sema_unable_to_infer_return_type,
                TypeCheckReferenceRange(target))
            builder.AddNote(TypeCheckReferenceRange(expr), "with recursive usage from")
            builder.Emit()
            return false
        }
    }
    return true
}

public func TypeCheckReferenceCheckTargetTypeArgs(decl: Option<Decl>, numTypeArgs: Int64): Bool {
    if (let Some(value) <- decl) {
        if (let Some(generic) <- value.GetGeneric()) {
            return generic.typeParameters.size == numTypeArgs
        }
    }
    return false
}

public func TypeCheckReferenceRemoveDuplicateTargets(tm: TypeManager, targets: ArrayList<Option<Decl>>): Unit {
    let unique = ArrayList<Option<Decl>>(targets.size)
    for (target in targets) {
        var seen = false
        for (previous in unique) {
            seen = match ((previous, target)) {
                case (None, None) => true
                case (Some(left), Some(right)) => TypeCheckReferenceSameTarget(tm, left, right)
                case _ => false
            }
            if (seen) { break }
        }
        if (!seen) { unique.add(target) }
    }
    targets.clear()
    targets.add(all: unique)
}

public func TypeCheckReferenceIsRefTypeArgSizeValid(
    diag: BasicDiagnosticEngine,
    expr: Expr,
    targets: ArrayList<Option<Decl>>
): Bool {
    let typeArgs = GetSyntaxTypeArguments(expr) ?? return true
    if (typeArgs.isEmpty()) {
        return true
    }
    let numTypeArgs = typeArgs.size
    var isValid = false
    let typeAliasSubstituted = typeArgs[0].TestAttr(Attribute.COMPILER_ADD) && !targets.isEmpty() &&
        targets[0].getOrThrow().astKind == ASTKind.TYPE_ALIAS_DECL
    if (typeAliasSubstituted) {
        isValid = TypeCheckReferenceCheckTargetTypeArgs(GetRealTarget(targets[0]), numTypeArgs)
    } else {
        targets.removeIf({ target => !TypeCheckReferenceCheckTargetTypeArgs(target, numTypeArgs) })
        isValid = isValid || !targets.isEmpty()
    }
    if (!isValid) {
        let builder = diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_generic_argument_no_match,
            TypeCheckReferenceRange(expr))
        builder.Emit()
    }
    return isValid
}

public func TypeCheckReferenceFilterInvalidEnumTargets(
    diag: BasicDiagnosticEngine,
    nre: NameReferenceExpr,
    targets: ArrayList<Option<Decl>>
): Bool {
    if (targets.isEmpty()) {
        return true
    }
    let candidates = ArrayList<Option<Decl>>(targets)
    let isPattern = (nre as MemberAccess).map({ ma => ma.isPattern }) ?? false
    if (nre.callOrPattern.isNone() && !isPattern) {
        targets.removeIf({ target =>
            target.map({ decl => decl.TestAttr(Attribute.ENUM_CONSTRUCTOR) && decl.IsFunc() }) ?? false
        })
    }
    if (targets.isEmpty()) {
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_enum_constructor_with_param_must_have_args, nre,
            arguments: [candidates[0].getOrThrow().identifier.Val()])
        for (candidate in candidates) {
            let decl = candidate.getOrThrow()
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl), "found candidate")
        }
        builder.Emit()
        return false
    }
    return true
}

public func OwnsThis(fd: FuncDecl): Bool {
    let isMember = (fd.outerDecl.map({ d => d is InheritableDecl }) ?? false) || fd.propDecl.isSome()
    return isMember && !fd.TestAttr(Attribute.STATIC)
}

public func TypeCheckReferenceFilterTargetsForFuncReference(
    diag: BasicDiagnosticEngine, tm: TypeManager, ctx: ASTContext,
    expr: NameReferenceExpr,
    targets: ArrayList<Option<Decl>>,
    importManager: SemaImportManager
): Bool {
    targets.removeIf({ target => target.isNone() })
    if (!expr.HasNonEmptyTypeArguments() && !targets.isEmpty()) {
        targets.removeIf({ target =>
            target.map({ decl => decl.IsFunc() && decl.GetGeneric().isSome() }) ?? false
        })
        if (targets.isEmpty()) {
            DiagGenericFuncWithoutTypeArg(diag, expr)
            return false
        }
    }
    if (TypeCheckReferenceAllFuncDecl(targets)) {
        let methods = ArrayList<FuncDecl>()
        for (target in targets) {
            if (let Some(fd) <- target.flatMap({ d => d as FuncDecl })) { methods.add(fd) }
        }
        let name = methods[0].identifier.Val()
        FilterBoundMethodReceivers(tm, ctx, expr, methods)
        targets.clear()
        if (methods.isEmpty()) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_no_match_function_declaration_for_ref, expr, arguments: [name]).Emit()
            return false
        }
        if (methods.size > 1) {
            let candidates = ArrayList<Decl>()
            for (fd in methods) { candidates.add(fd) }
            DiagAmbiguousUse(diag, expr, name, candidates, importManager)
            return false
        }
        targets.add(Some<Decl>(methods[0]))
    }
    return true
}

// A target of an extend (or of an interface an extend implements) is reachable only when the
// base type satisfies the generic constraints of that extend.
private func TypeCheckReferenceViolatesExtendConstraint(tm: TypeManager, baseTy: Ty, target: Decl): Bool {
    let outer = target.outerDecl ?? return false
    if (!(outer is InheritableDecl) || !Ty.IsTyCorrect(outer.GetTy())) {
        return false
    }
    let outerTy = outer.GetTy() ?? return false
    if (Promotion(tm).Promote(baseTy, outerTy).values.isEmpty()) {
        return true
    }
    let extendDecl = tm.GetExtendDeclByInterface(baseTy, outerTy) ?? (outer as ExtendDecl) ?? return false
    let extendedTy = extendDecl.extendedType.flatMap({ extendedType => extendedType.GetTy() }) ?? return false
    let promotedExtendedTys = Promotion(tm).Promote(baseTy, extendedTy)
    if (promotedExtendedTys.values.isEmpty()) {
        return false
    }
    let promotedTy = promotedExtendedTys.values[0]
    return Ty.IsTyCorrect(promotedTy) && !tm.CheckGenericDeclInstantiation(extendDecl, promotedTy.typeArgs)
}

public func TypeCheckReferenceRemoveTargetNotMeetExtendConstraint(
    tm: TypeManager,
    baseTy: Option<Ty>,
    targets: ArrayList<Decl>
): Unit {
    if (!Ty.IsTyCorrect(baseTy)) {
        return
    }
    if (let Some(realBaseTy) <- baseTy) {
        targets.removeIf({ target => TypeCheckReferenceViolatesExtendConstraint(tm, realBaseTy, target) })
    }
}

public func TypeCheckReferenceFilterTargetsInExtend(
    tm: TypeManager,
    nre: NameReferenceExpr,
    baseTy: Option<Ty>,
    targets: ArrayList<Decl>
): Bool {
    if (let Some(memberAccess) <- (nre as MemberAccess)) {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            if (let Some(target) <- baseExpr.GetTarget()) {
                if (target.IsTypeDecl() && Ty.IsTyCorrect(baseTy) && !IsThisOrSuper(baseExpr)) {
                    var hasCallOrPattern = false
                    if (let Some(_) <- memberAccess.callOrPattern) {
                        hasCallOrPattern = true
                    }
                    let inferrable = !baseTy.getOrThrow().typeArgs.isEmpty() &&
                        !HasSyntaxTypeArguments(baseExpr) && hasCallOrPattern
                    if (inferrable) {
                        return true
                    }
                }
            }
        }
    }
    TypeCheckReferenceRemoveTargetNotMeetExtendConstraint(tm, baseTy, targets)
    return !targets.isEmpty()
}

public func FilterAndCheckTargetsOfRef(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    re: RefExpr,
    targets: ArrayList<Option<Decl>>,
    importManager: SemaImportManager
): Bool {
    TypeCheckReferenceRemoveDuplicateTargets(tm, targets)
    TypeCheckReferenceFilterCandidatesForRef(tm, ctx, re, targets)
    if (targets.isEmpty()) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_undeclared_identifier, re, arguments: [re.ref.identifier.Val()]).Emit()
        return false
    }
    if (!FilterPropertyReceivers(diag, tm, ctx, re, None, targets)) {
        targets.clear()
        return false
    }
    if (targets.size == 1 && targets[0].getOrThrow().astKind == ASTKind.PACKAGE_DECL && re.isAlone) {
        let builder = diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_cannot_ref_to_pkg_name,
            TypeCheckReferenceRange(re))
        builder.Emit()
        targets.clear()
        return false
    }
    if (!TypeCheckReferenceCheckAmbiguousImportedNonFuncs(
        diag, re, targets, re.ref.identifier.Val(), importManager)) {
        return false
    }
    if (!TypeCheckReferenceIsRefTypeArgSizeValid(diag, re, targets) ||
        !TypeCheckReferenceFilterInvalidEnumTargets(diag, re, targets)) {
        return false
    }
    var hasCallOrPattern = false
    if (let Some(_) <- re.callOrPattern) {
        hasCallOrPattern = true
    }
    let hasTargetTy = ctx.HasTargetTy(re) || re.isInFlowExpr
    if (!hasTargetTy && re.isAlone) {
        return TypeCheckReferenceFilterTargetsForFuncReference(diag, tm, ctx, re, targets, importManager)
    }
    let hasTarget = hasTargetTy || hasCallOrPattern
    if (targets.isEmpty()) {
        return false
    }
    return TypeCheckReferenceCheckForQuestFuncRetType(diag, targets[0].getOrThrow(), re, hasTarget)
}

public func FilterAndCheckTargetsOfNameAccess(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    ma: MemberAccess,
    targets: ArrayList<Decl>,
    importManager!: Option<SemaImportManager> = None
): Bool {
    if (targets.isEmpty()) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return false
    }
    targets.removeIf({ target =>
        !target.TestAttr(Attribute.ENUM_CONSTRUCTOR) && !target.TestAttr(Attribute.STATIC) &&
            !target.TestAttr(Attribute.GLOBAL)
    })
    if (targets.isEmpty()) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_access_non_static_member, ma, arguments: [ma.field.Val()])
        builder.Emit()
        return false
    }
    let nullableTargets = ArrayList<Option<Decl>>()
    for (candidate in targets) { nullableTargets.add(Some(candidate)) }
    TypeCheckReferenceRemoveDuplicateTargets(tm, nullableTargets)
    targets.clear()
    for (candidate in nullableTargets) { targets.add(candidate.getOrThrow()) }
    let baseTy = ma.baseExpr.flatMap({ baseExpr => baseExpr.GetTy() })
    if (!TypeCheckReferenceFilterTargetsInExtend(tm, ma, baseTy, targets)) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return false
    }
    nullableTargets.clear()
    for (candidate in targets) { nullableTargets.add(Some(candidate)) }
    if (!TypeCheckReferenceIsRefTypeArgSizeValid(diag, ma, nullableTargets) ||
        !TypeCheckReferenceFilterInvalidEnumTargets(diag, ma, nullableTargets)) {
        targets.clear()
        for (candidate in nullableTargets) { targets.add(candidate.getOrThrow()) }
        return false
    }
    targets.clear()
    for (candidate in nullableTargets) { targets.add(candidate.getOrThrow()) }
    if (targets.isEmpty()) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return false
    }
    var hasCallOrPattern = false
    if (let Some(_) <- ma.callOrPattern) {
        hasCallOrPattern = true
    }
    let hasTargetTy = ctx.HasTargetTy(ma)
    let referenceNeedTypeInfer = (
        ((!hasTargetTy && (ma.isAlone || !hasCallOrPattern)) ||
            (!targets.isEmpty() && targets[0].astKind != ASTKind.FUNC_DECL &&
                !targets[0].TestAttr(Attribute.ENUM_CONSTRUCTOR))) &&
        !ma.isInFlowExpr && !ma.isPattern)
    if (referenceNeedTypeInfer) {
        if (let Some(baseExpr) <- ma.baseExpr) {
            if (let Some(targetOfBase) <- baseExpr.GetTarget()) {
                if (targetOfBase.IsTypeDecl() && (let Some(_) <- targetOfBase.GetGeneric()) &&
                    NeedFurtherInstantiation(baseExpr)) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_generic_type_without_type_argument, baseExpr).Emit()
                    return false
                }
            }
        }
        nullableTargets.clear()
        for (candidate in targets) { nullableTargets.add(Some(candidate)) }
        let valid = TypeCheckReferenceFilterTargetsForFuncReference(
            diag, tm, ctx, ma, nullableTargets, importManager.getOrThrow())
        targets.clear()
        for (candidate in nullableTargets) { targets.add(candidate.getOrThrow()) }
        return valid
    }
    if (targets.isEmpty()) {
        return false
    }
    let hasTarget = hasTargetTy || ma.isInFlowExpr || hasCallOrPattern
    return TypeCheckReferenceCheckForQuestFuncRetType(diag, targets[0], ma, hasTarget)
}

public func TypeCheckReferenceFilterAndGetTargetsOfObjAccess(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    ma: MemberAccess,
    targets: ArrayList<Decl>,
    importManager!: Option<SemaImportManager> = None
): Option<Decl> {
    if (targets.isEmpty()) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return None
    }
    let baseExpr = ma.baseExpr.getOrThrow()
    if (!TypeCheckReferenceFilterTargetsInExtend(tm, ma, baseExpr.GetTy(), targets)) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return None
    }
    // Only members which exist on this instantiation compete by receiver mode.
    if (!TypeCheckReferenceFilterPropertyReceivers(diag, tm, ctx, ma, targets)) { return None }
    targets.removeIf({ decl => decl.TestAttr(Attribute.STATIC) })
    for (decl in targets where decl.astKind == ASTKind.FUNC_DECL) {
        ma.targets.add(Some((decl as FuncDecl).getOrThrow()))
    }
    if (targets.isEmpty()) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_object_cannot_access_static_member, ma, arguments: [ma.field.Val()])
        builder.Emit()
    }
    var hasTarget = ctx.HasTargetTy(ma) || ma.isInFlowExpr
    let referenceNeedTypeInfer = !hasTarget && (ma.isAlone || ma.callOrPattern.isNone())
    if (referenceNeedTypeInfer) {
        if (targets.isEmpty()) {
            return None
        }
        let accessibleDecls = GetAccessibleDecls(tm, ctx, ma, targets, importManager: importManager)
        if (!accessibleDecls.isEmpty()) {
            let nullableAccessibleDecls = ArrayList<Option<Decl>>()
            for (candidate in accessibleDecls) { nullableAccessibleDecls.add(Some(candidate)) }
            if (!TypeCheckReferenceFilterTargetsForFuncReference(
                diag, tm, ctx, ma, nullableAccessibleDecls, importManager.getOrThrow())) {
                return None
            }
            accessibleDecls.clear()
            for (candidate in nullableAccessibleDecls) { accessibleDecls.add(candidate.getOrThrow()) }
        }
        return if (accessibleDecls.isEmpty()) { Some(targets[0]) } else { Some(accessibleDecls[0]) }
    }
    var target = GetAccessibleDecl(tm, ctx, ma, targets, importManager: importManager)
    if (let None <- target) {
        if (targets.isEmpty()) {
            return None
        }
        target = Some(targets[0])
    }
    hasTarget = hasTarget || ma.callOrPattern.isSome()
    let selected = target.getOrThrow()
    return if (TypeCheckReferenceCheckForQuestFuncRetType(diag, selected, ma, hasTarget)) {
        Some(selected)
    } else {
        None
    }
}

public func TypeCheckReferenceAddFuncTargetsForMemberAccess(memberAccess: MemberAccess, targets: ArrayList<Decl>): Unit {
    memberAccess.ClearTargets()
    for (target in targets) {
        if (memberAccess.isPattern || target.astKind == ASTKind.FUNC_DECL) {
            let funcTarget = (target as FuncDecl).getOrThrow()
            var exists = false
            if (let Some(existingTargets) <- memberAccess.GetTargetsOrNone()) {
                for (candidate in existingTargets) {
                    if (SameDecl(candidate.getOrThrow(), funcTarget)) {
                        exists = true
                        break
                    }
                }
            }
            if (!exists) {
                memberAccess.targets.add(Some(funcTarget))
            }
        }
    }
}
