package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::modules.GetPackageRelation as ModulesGetPackageRelation
import cjcj::modules.PackageRelation as ModulesPackageRelation

private func TypeCheckReferencePackageNameOfAccessSite(ma: MemberAccess): String {
    if (let Some(file) <- ma.curFile) {
        if (let Some(pkg) <- file.curPackage) {
            return pkg.fullPackageName
        }
    }
    return ma.GetFullPackageName()
}

private func TypeCheckReferenceIsVisibleFromPackage(target: Decl, packageName: String): Bool {
    let relation = ModulesGetPackageRelation(packageName, target.fullPackageName)
    return target.TestAttr(Attribute.PUBLIC) || relation == ModulesPackageRelation.SAME_PACKAGE ||
        (target.TestAttr(Attribute.PROTECTED) && relation != ModulesPackageRelation.NONE) ||
        (target.TestAttr(Attribute.INTERNAL) &&
            (relation == ModulesPackageRelation.CHILD || relation == ModulesPackageRelation.SAME_PACKAGE))
}

private func TypeCheckReferenceIsNamespaceMemberAccessLegal(
    diag: BasicDiagnosticEngine,
    ma: MemberAccess,
    targetOfBaseDecl: Decl,
    target: Decl
): Bool {
    var valid = true
    let realTarget = GetRealTarget(targetOfBaseDecl)
    if (targetOfBaseDecl.astKind == ASTKind.PACKAGE_DECL && target.TestAttr(Attribute.GLOBAL)) {
        let packageName = TypeCheckReferencePackageNameOfAccessSite(ma)
        let targetPackage = target.fullPackageName
        if (!TypeCheckReferenceIsVisibleFromPackage(target, packageName)) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_package_internal_decl_obtain_illegal, ma, arguments: [
                    GetAccessLevelStr(target),
                    ma.field.Val(),
                    targetPackage
                ])
            builder.Emit()
            valid = false
        }
    } else if (realTarget.IsNominalDecl() && !IsExternalForeign(realTarget) &&
        target.TestAttr(Attribute.ABSTRACT)) {
        let strType = if (target.astKind == ASTKind.FUNC_DECL) { "function" } else { "property" }
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_interface_call_with_unimplemented_call,
            ma, TypeCheckReferenceFieldRange(ma), arguments: [strType, ma.field.Val()])
        builder.Emit()
        valid = false
    }
    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR) && ma.HasNonEmptyTypeArguments()) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_type_param_of_enum_member_access, ma, arguments: [ma.field.Val(), targetOfBaseDecl.identifier.Val()])
        builder.Emit()
        valid = false
    }
    return valid
}

extend TypeCheckerImpl {
    // C++ src/Sema/TypeCheckExpr.cpp:193-208 TypeCheckerImpl::CheckImmutableFuncAccessMutableFunc.
    func CheckImmutableFuncAccessMutableFunc(
        pos: Position,
        srcNode: Node,
        destNode: Decl,
        isLeftStructValue: Bool
    ): Unit {
        let accessMutableTarget =
            (destNode.astKind == ASTKind.FUNC_DECL && destNode.TestAttr(Attribute.MUT)) ||
            (destNode.astKind == ASTKind.PROP_DECL && isLeftStructValue &&
                (destNode as PropDecl).getOrThrow().isVar)
        let bothInstance = !srcNode.TestAttr(Attribute.STATIC) && !destNode.TestAttr(Attribute.STATIC)
        if ((let Some(fdSrc) <- (srcNode as FuncDecl)) && !fdSrc.TestAttr(Attribute.MUT) &&
            fdSrc.outerDecl.isSome() && bothInstance && !fdSrc.TestAttr(Attribute.CONSTRUCTOR) &&
            !fdSrc.TestAttr(Attribute.PRIMARY_CONSTRUCTOR) && accessMutableTarget) {
            let srcName = if (fdSrc.isGetter) { "get" } else { fdSrc.identifier.Val() }
            let dstName = if (destNode.astKind == ASTKind.PROP_DECL) {
                "set"
            } else {
                destNode.identifier.Val()
            }
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_immutable_function_cannot_access_mutable_function, srcNode, pos, arguments: [srcName, dstName]).Emit()
        }
    }

    // C++ src/Sema/TypeCheckExpr.cpp:210-231 TypeCheckerImpl::CheckForbiddenFuncReferenceAccess.
    func CheckForbiddenFuncReferenceAccess(
        pos: Position,
        fd: FuncDecl,
        decl: Decl
    ): Unit {
        if (fd.outerDecl.isNone() || decl.outerDecl.isNone() || !IsDeclaredFuncOrProp(decl) ||
            decl.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.STATIC)) {
            return
        }
        let fdOuterDecl = fd.outerDecl.getOrThrow()
        let declOuterDecl = decl.outerDecl.getOrThrow()
        let inOpenClassCtor = fdOuterDecl.astKind == ASTKind.CLASS_DECL &&
            fd.TestAttr(Attribute.CONSTRUCTOR) &&
            fdOuterDecl.TestAnyAttr(Attribute.OPEN, Attribute.ABSTRACT)
        let useMemberInCtor = inOpenClassCtor &&
            decl.TestAnyAttr(Attribute.IN_CLASSLIKE, Attribute.IN_EXTEND)
        if (useMemberInCtor) {
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_illegal_member_used_in_open_constructor, fd, pos, arguments: [DeclKindToString(decl), decl.identifier.Val(),
                    fdOuterDecl.identifier.Val()]).Emit()
        }
        if (fd.IsFinalizer() && typeManager.IsSubtype(
            fdOuterDecl.GetTy().getOrThrow(), declOuterDecl.GetTy().getOrThrow())) {
            let memberType = if (decl.TestAttr(Attribute.OBJ_C_FOREIGN) &&
                decl.TestAttr(Attribute.DESUGARED_FOREIGN_FIELD)) { "field of an Objective-C mirror"
            } else if (decl.astKind == ASTKind.PROP_DECL) { "property" } else { "function" }
            diag.getOrThrow().DiagnoseRefactor(
                BasicDiagKindRefactor.sema_instance_func_cannot_be_used_in_finalizer, pos, memberType).Emit()
        }
    }

    // C++ src/Sema/TypeCheckExpr/NameReferenceExpr.cpp:1158-1173 TypeCheckerImpl::CheckForbiddenMemberAccess.
    func CheckForbiddenMemberAccess(
        ctx: ASTContext,
        ma: MemberAccess,
        target: Decl
    ): Unit {
        if ((let Some(baseExpr) <- ma.baseExpr) && (let Some(re) <- (UnwrapParenExpr(baseExpr) as RefExpr)) &&
            (re.isThis || re.isSuper) &&
            (let Some(funcSymbol) <- ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, ma.scopeName))) {
            let isThisOrSuper = re.GetTy().isSome() && (re.isThis || re.isSuper)
            if (re.isThis) {
                let accessStructLeftValue = ma.TestAttr(Attribute.LEFT_VALUE) && re.GetTy().isSome() &&
                    re.GetTy().getOrThrow().IsStruct()
                CheckImmutableFuncAccessMutableFunc(ma.begin, funcSymbol.node.getOrThrow(), target,
                    accessStructLeftValue)
            }
            let funcDecl = (funcSymbol.node.getOrThrow() as FuncDecl).getOrThrow()
            if (isThisOrSuper) {
                let pos = if (ma.field.ZeroPos()) { ma.begin } else { ma.field.Begin() }
                CheckForbiddenFuncReferenceAccess(pos, funcDecl, target)
            }
        }
        if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_invalid_enum_member_access, ma).Emit()
        }
        if (target.astKind == ASTKind.VAR_DECL && ma.HasNonEmptyTypeArguments() && ma.isAlone) {
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_generic_argument_no_match, ma).Emit()
        }
    }
}

public func TypeCheckReferenceCheckStaticMemberAccessLegality(
    diag: BasicDiagnosticEngine,
    ma: MemberAccess,
    target: Decl
): Bool {
    var valid = true
    if (let Some(baseExpr) <- ma.baseExpr) {
        if (let Some(targetOfBase) <- baseExpr.GetTarget()) {
            if (!TypeCheckReferenceIsNamespaceMemberAccessLegal(diag, ma, targetOfBase, target)) {
                valid = false
            }
        }
    }
    if (ma.isAlone && target.IsTypeDecl()) {
        TypeCheckReferenceEmitRefNotType(diag, ma, ma.field.Val(), target)
        valid = false
    }
    return valid
}

public func CheckInstanceMemberAccessLegality(
    diag: BasicDiagnosticEngine,
    _: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    ma: MemberAccess,
    target: Decl
): Bool {
    var valid = true
    // C++ src/Sema/TypeCheckReference.cpp:718-723 CheckInstanceMemberAccessLegality.
    impl.CheckForbiddenMemberAccess(ctx, ma, target)
    impl.CheckLetInstanceAccessMutableFunc(diag, ctx, ma, target)
    if (let Some(receiver) <- GetThisOrSuper(ma.baseExpr)) {
        if (receiver.isSuper && target.TestAttr(Attribute.ABSTRACT)) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_abstract_method_cannot_be_accessed_directly, ma, arguments: [target.identifier.Val()])
            builder.Emit()
            valid = false
        }
    }
    return valid
}

public func TypeCheckReferenceCheckAccessLegalityOfMemberAccess(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    ma: MemberAccess
): Bool {
    let declOpt: Option<Decl> = if (let Some(value) <- ma.target) {
        Some(value)
    } else if ((let Some(targets) <- ma.GetTargetsOrNone()) && !targets.isEmpty()) {
        match (targets[0]) {
            case Some(funcDecl) => Some(funcDecl)
            case None => None
        }
    } else {
        None
    }
    if (let None <- declOpt) {
        return true
    }
    if (let None <- ma.baseExpr) {
        return true
    }
    var decl = declOpt.getOrThrow()
    if (decl.astKind == ASTKind.PACKAGE_DECL) {
        return true
    }
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (let Some(propDecl) <- funcDecl.propDecl) {
            decl = propDecl
        }
    }
    var valid = true
    if (decl.IsFunc()) {
        if (ma.isAlone) {
            let candidates = ArrayList<Decl>()
            candidates.add(decl)
            if (let None <- CheckFuncAccessControl(diag, tm, ctx, ma, candidates,
                importManager: impl.importManager)) {
                valid = false
            }
            // Operands of a composition expression (`f ~> g`) are name references as well.
            if (decl.TestAnyAttr(Attribute.UNSAFE, Attribute.INTRINSIC)) {
                let builder = DiagnoseRefactor(diag,
                    BasicDiagKindRefactor.sema_func_can_only_be_called, ma,
                    if (decl.TestAttr(Attribute.UNSAFE)) { "unsafe" } else { "intrinsic" })
                builder.Emit()
                valid = false
            }
        }
    } else if (!CheckNonFuncAccessControl(diag, tm, ctx, ma, decl,
        importManager: impl.importManager)) {
        valid = false
    }

    let baseExpr = ma.baseExpr.getOrThrow()
    let targetOfBase = baseExpr.GetTarget()
    let isStaticAccessByName = if (let Some(baseTarget) <- targetOfBase) {
        baseTarget.IsTypeDecl() && GetThisOrSuper(baseExpr).isNone()
    } else {
        false
    }
    if (decl.IsTypeDecl() || decl.TestAttr(Attribute.GLOBAL) || decl.TestAttr(Attribute.STATIC) ||
        isStaticAccessByName) {
        if (!TypeCheckReferenceCheckStaticMemberAccessLegality(diag, ma, decl)) {
            valid = false
        }
    } else if (!CheckInstanceMemberAccessLegality(diag, tm, impl, ctx, ma, decl)) {
        valid = false
    }
    return valid
}

private func TypeCheckReferencePrimaryTargetOfRefExpr(re: RefExpr): Option<Decl> {
    if (let Some(target) <- re.ref.target) {
        return Some(target)
    }
    if ((let Some(targets) <- re.ref.GetTargetsOrNone()) && !targets.isEmpty()) {
        return targets[0]
    }
    return None
}

private func TypeCheckReferenceCopyTargetsOrSingle(candidates: Option<ArrayList<Option<Decl>>>, fallback: Decl): ArrayList<Decl> {
    let out = ArrayList<Decl>()
    if ((let Some(targets) <- candidates) && !targets.isEmpty()) {
        for (target in targets) {
            out.add(target.getOrThrow())
        }
    } else {
        out.add(fallback)
    }
    return out
}

public func TypeCheckReferenceCheckAccessLegalityOfRefExpr(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    re: RefExpr
): Bool {
    if (re.isThis || re.isSuper) {
        return true
    }
    var decl = TypeCheckReferencePrimaryTargetOfRefExpr(re) ?? return true
    if (decl.astKind == ASTKind.PACKAGE_DECL) {
        return true
    }
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (let Some(propDecl) <- funcDecl.propDecl) {
            decl = propDecl
        }
    }
    // C++ src/Sema/TypeCheckReference.cpp:600-608 CheckAccessLegalityOfRefExpr.
    if (decl.IsFuncOrProp() && (let Some(funcSrc) <- ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, re.scopeName))) {
        if (let Some(outerFd) <- (funcSrc.node.getOrThrow() as FuncDecl)) {
            let accessStructLeftValue = re.TestAttr(Attribute.LEFT_VALUE) && outerFd.funcBody.isSome() &&
                outerFd.funcBody.getOrThrow().parentStruct.isSome()
            impl.CheckImmutableFuncAccessMutableFunc(re.begin, outerFd, decl, accessStructLeftValue)
            impl.CheckForbiddenFuncReferenceAccess(re.begin, outerFd, decl)
        }
    }
    var valid = true
    if (decl.IsFunc()) {
        impl.CheckImplicitRefAccessMutableFunc(diag, ctx, re, decl)
        if (re.isAlone) {
            let candidates = TypeCheckReferenceCopyTargetsOrSingle(re.ref.GetTargetsOrNone(), decl)
            if (let None <- CheckFuncAccessControl(diag, tm, ctx, re, candidates,
                importManager: impl.importManager)) {
                valid = false
            }
            // Operands of a composition expression (`f ~> g`) are name references as well.
            if (decl.TestAnyAttr(Attribute.UNSAFE, Attribute.INTRINSIC)) {
                let builder = DiagnoseRefactor(diag,
                    BasicDiagKindRefactor.sema_func_can_only_be_called, re,
                    if (decl.TestAttr(Attribute.UNSAFE)) { "unsafe" } else { "intrinsic" })
                builder.Emit()
                valid = false
            }
        }
    } else if (!CheckNonFuncAccessControl(diag, tm, ctx, re, decl,
        importManager: impl.importManager)) {
        valid = false
    }
    // C++ src/Sema/TypeCheckReference.cpp:621-628 CheckAccessLegalityOfRefExpr.
    if ((re.ref.GetTargetsOrNone().map({ targets => targets.size }) ?? 0) <= 1) {
        let _ = IsLegalAccessFromStaticFunc(tm, Some(diag), ctx, re, decl)
    }
    if (re.isAlone && decl.IsTypeDecl()) {
        TypeCheckReferenceEmitRefNotType(diag, re, re.ref.identifier.Val(), decl)
        valid = false
    }
    CheckInvalidRefInCFunc(ctx, re, decl, diag)
    return valid
}
