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
    if (targets.size < 2) { return }
    let first = ((targets[0] ?? return ()) as FuncDecl) ?? return ()
    let level = TypeCheckReferenceFuncScopeLevel(first)
    var sameLevel = true
    for (target in targets) {
        let fn = ((target ?? return ()) as FuncDecl) ?? return ()
        if (TypeCheckReferenceFuncScopeLevel(fn) != level) { sameLevel = false }
    }
    if (sameLevel) { return }
    // Candidates are already deduplicated. Only a strictly closer scope can shadow a function.
    let funcs = ArrayList<FuncDecl>(targets.size)
    for (target in targets) {
        if (let Some(decl) <- target && let Some(fn) <- (decl as FuncDecl)) { funcs.add(fn) }
    }
    for (funcDecl in funcs) {
        let currentLevel = TypeCheckReferenceFuncScopeLevel(funcDecl)
        targets.removeIf({ target =>
            if (let Some(decl) <- target && let Some(fn) <- (decl as FuncDecl)) {
                TypeCheckReferenceFuncScopeLevel(fn) < currentLevel &&
                    TypeCheckReferenceSameFuncSignature(tm, funcDecl, fn)
            } else { false }
        })
    }
}

private func TypeCheckReferenceFilterMacroFuncTargets(curFuncBody: Option<FuncBody>,
    targets: ArrayList<Option<Decl>>): Unit {
    let allowMacros = curFuncBody?.TestAttr(Attribute.MACRO_INVOKE_BODY) ?? false
    targets.removeIf({ target =>
        if (let Some(decl) <- target) { !allowMacros && decl.TestAttr(Attribute.MACRO_FUNC) } else { true }
    })
}

private func TypeCheckReferenceFilterCandidatesForRef(
    tm: TypeManager,
    ctx: ASTContext,
    re: RefExpr,
    targets: ArrayList<Option<Decl>>
): Unit {
    let curFuncBody = GetCurFuncBody(ctx, re.scopeName)
    TypeCheckReferenceFilterMacroFuncTargets(curFuncBody, targets)
    if (let Some(outerDecl) <- GetCurInheritableDecl(ctx, re.scopeName)) {
        let nonNullTargets = ArrayList<Decl>(targets.size)
        for (target in targets) {
            if (let Some(decl) <- target) { nonNullTargets.add(decl) }
        }
        let _ = TypeCheckReferenceFilterTargetsInExtend(tm, re, outerDecl.GetTy(), nonNullTargets)
        if (nonNullTargets.size != targets.size) {
            targets.removeIf({ target =>
                target.map({ decl => !TypeCheckReferenceContainsDecl(nonNullTargets, decl) }) ?? false
            })
        }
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
    if (targets.size < 2) { return }
    // SameDecl compares object identity. Index wider overload sets, but keep small sets allocation-free.
    let index: Option<HashSet<Decl>> = if (targets.size > 16) { Some(HashSet<Decl>(targets.size)) } else { None }
    var missing = false
    var next = 0
    for (i in 0..targets.size) {
        let target = targets[i]
        if (let Some(decl) <- target) {
            var repeated = false
            if (let Some(seen) <- index) {
                repeated = !seen.add(decl)
            } else {
                for (j in 0..next) {
                    if (let Some(previous) <- targets[j] && SameDecl(previous, decl)) {
                        repeated = true
                        break
                    }
                }
            }
            if (repeated && TypeCheckReferenceCanMergeDuplicate(tm, decl)) { continue }
        } else {
            if (missing) { continue }
            missing = true
        }
        if (next != i) { targets[next] = target }
        next++
    }
    if (next < targets.size) { targets.remove(next..targets.size) }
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
    let isValid = if (typeArgs[0].TestAttr(Attribute.COMPILER_ADD) && !targets.isEmpty() &&
        let Some(first) <- targets[0] && first.astKind == ASTKind.TYPE_ALIAS_DECL) {
        TypeCheckReferenceCheckTargetTypeArgs(GetRealTarget(first), numTypeArgs)
    } else {
        targets.removeIf({ target => !TypeCheckReferenceCheckTargetTypeArgs(target, numTypeArgs) })
        !targets.isEmpty()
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
    if (targets.isEmpty() || nre.callOrPattern.isSome()) { return true }
    if (let Some(ma) <- (nre as MemberAccess) && ma.isPattern) { return true }
    let invalid = { target: Option<Decl> =>
        if (let Some(decl) <- target) { decl.IsFunc() && decl.TestAttr(Attribute.ENUM_CONSTRUCTOR) } else { false }
    }
    if (targets.all(invalid)) {
        let first = targets[0] ?? return false
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_enum_constructor_with_param_must_have_args, nre,
            arguments: [first.identifier.Val()])
        for (candidate in targets) {
            let decl = candidate ?? continue
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl), "found candidate")
        }
        targets.clear()
        builder.Emit()
        return false
    }
    targets.removeIf(invalid)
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
    if (targets.size == 1 && let Some(first) <- targets[0] && first.astKind == ASTKind.PACKAGE_DECL && re.isAlone) {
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
    let hasTargetTy = ctx.HasTargetTy(re) || re.isInFlowExpr
    if (!hasTargetTy && re.isAlone) {
        return TypeCheckReferenceFilterTargetsForFuncReference(diag, tm, ctx, re, targets, importManager)
    }
    if (targets.isEmpty()) { return false }
    let first = targets[0] ?? return false
    return TypeCheckReferenceCheckForQuestFuncRetType(diag, first, re, hasTargetTy || re.callOrPattern.isSome())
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
    let seen = HashSet<Decl>()
    for (target in targets) {
        if (let Some(fn) <- (target as FuncDecl) && seen.add(fn)) {
            memberAccess.targets.add(Some(fn))
        }
    }
}
