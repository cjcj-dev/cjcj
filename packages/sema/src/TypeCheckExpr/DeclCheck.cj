package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.*
import cjcj::sema.FFI.*
import cjcj::sema.NativeFFI.*
import cjcj::sema.NativeFFI.ObjC.InteropLibBridge as ObjCInteropLibBridge
import cjcj::utils.CJC_ASSERT

// C++ src/Sema/TypeChecker.cpp:1518-1549.
private func HasNonParamCtorForClass(classDecl: ClassDecl): Bool {
    let body = classDecl.body.getOrThrow()
    for (decl in body.decls) {
        let fd = match (decl as FuncDecl) {
            case Some(value) => value
            case None => continue
        }
        if (!IsInstanceConstructor(fd)) {
            continue
        }
        let funcBody = fd.funcBody.getOrThrow()
        if (funcBody.paramLists.isEmpty()) {
            return false
        }
        let params = funcBody.paramLists[0].params
        if (params.isEmpty()) {
            if (fd.TestAttr(Attribute.PRIVATE)) {
                return false
            }
            return true
        }
        var allHasDefaultValue = true
        for (param in params) {
            if (param.assignment.isNone()) {
                allHasDefaultValue = false
                break
            }
        }
        if (allHasDefaultValue) {
            if (fd.TestAttr(Attribute.PRIVATE)) {
                continue
            }
            return true
        }
    }
    return false
}

private func SingleInstanceCtorMode(owner: Option<Decl>): Option<ASTMode> {
    let decl = owner ?? return None
    if (!(decl is ClassDecl || decl is StructDecl)) { return None }
    var single: Option<ASTMode> = None
    for (member in decl.GetMemberDeclPtrs()) {
        let mode: ASTMode = if ((let Some(fd) <- (member as FuncDecl)) &&
            fd.TestAttr(Attribute.CONSTRUCTOR) && !fd.TestAttr(Attribute.STATIC)) {
            GetReceiverMode(fd)
        } else if (member is PrimaryCtorDecl) {
            ASTMode.NOT
        } else {
            continue
        }
        if (let Some(prev) <- single) {
            if (prev != mode) { return None }
        } else {
            single = Some(mode)
        }
    }
    return single
}

private func scopeNameOf(node: Node): String {
    return if (node.scopeName.isEmpty()) { TOPLEVEL_SCOPE_NAME } else { node.scopeName }
}

private func questTy(): Ty {
    return TypeManager.GetQuestTy()
}

extend TypeChecker {
    // C++ src/Sema/TypeChecker.cpp:1297-1329.
    private func CheckConstructor(ctx: ASTContext, decl: Decl, fd: FuncDecl): Unit {
        if (decl.astKind != ASTKind.CLASS_DECL && decl.astKind != ASTKind.STRUCT_DECL) {
            return
        }
        let funcBody = match (fd.funcBody) {
            case Some(value) => value
            case None => return
        }
        var hasBrokenBody = funcBody.generic.isSome() && !fd.TestAttr(Attribute.STATIC)
        if (hasBrokenBody) {
            DiagnoseRefactor(impl.diag.getOrThrow(), BasicDiagKindRefactor.sema_forbid_generic_constructor, fd, arguments: [fd.identifier.Val()]).Emit()
        }
        if (funcBody.paramLists.size > 1) {
            DiagnoseRefactor(impl.diag.getOrThrow(), BasicDiagKindRefactor.sema_cannot_currying, funcBody.paramLists[0], arguments: ["constructor"]).Emit()
            hasBrokenBody = true
        }
        if (hasBrokenBody) {
            funcBody.EnableAttr(Attribute.IS_BROKEN)
            fd.EnableAttr(Attribute.HAS_BROKEN)
        }
        let body = match (funcBody.body) {
            case Some(value) => value
            case None => return
        }
        if (hasBrokenBody || body.body.isEmpty()) {
            return
        }
        let firstExprOrDecl = body.body[0]
        var needEraseSuper = false
        if (let Some(callExpr) <- (firstExprOrDecl as CallExpr)) {
            needEraseSuper = CheckConstructorSuper(callExpr, decl, fd)
        }
        CheckCallsInConstructor(ctx, decl, fd, firstExprOrDecl, needEraseSuper)
    }

    // C++ src/Sema/TypeChecker.cpp:1331-1380.
    private func CheckCallsInConstructor(ctx: ASTContext, decl: Decl, fd: FuncDecl,
        firstExprOrDecl: Node, needEraseSuper: Bool): Unit {
        let funcBody = fd.funcBody.getOrThrow()
        let body = funcBody.body.getOrThrow()
        CJC_ASSERT(!body.body.isEmpty())
        var firstExprOrDeclPtr: Option<Node> = Some(firstExprOrDecl)
        let calls = ArrayList<CallExpr>()
        let _ = Walker(funcBody, visitPre: { node: Node =>
            if (let Some(callExpr) <- (node as CallExpr)) {
                calls.add(callExpr)
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        var eraseSuper = needEraseSuper
        for (callExpr in calls) {
            let baseFunc = match (callExpr.baseFunc) {
                case Some(value) => value
                case None => continue
            }
            let refExpr = match (baseFunc as RefExpr) {
                case Some(value) => value
                case None => continue
            }
            if (!refExpr.isThis && !refExpr.isSuper) {
                continue
            }
            if (refExpr.isThis && fd.TestAttr(Attribute.PRIMARY_CONSTRUCTOR)) {
                DiagnoseRefactor(impl.diag.getOrThrow(), BasicDiagKindRefactor.sema_illegal_place_of_calling_this_primary_constructor, callExpr).Emit()
            } else if (match (firstExprOrDeclPtr) {
                case Some(first) => callExpr != first
                case None => true
            }) {
                var trailingClosure: Option<TrailingClosureExpr> = None
                if ((let Some(first) <- firstExprOrDeclPtr) && (let Some(value) <- (first as TrailingClosureExpr))) {
                    trailingClosure = Some(value)
                }
                let notIllegalPlace = match (trailingClosure) {
                    case None => true
                    case Some(value) => callExpr.TestAttr(Attribute.COMPILER_ADD) && match (value.desugarExpr) {
                        case Some(desugar) => callExpr != desugar
                        case None => true
                    }
                }
                if (notIllegalPlace) {
                    DiagnoseRefactor(impl.diag.getOrThrow(), BasicDiagKindRefactor.sema_illegal_place_of_calling_this_or_super, callExpr, arguments: [refExpr.ref.identifier.Val(),
                            if (decl.astKind == ASTKind.CLASS_DECL) { "class" } else { "struct" },
                            decl.identifier.Val()]).Emit()
                }
            }
            let needReset = eraseSuper && refExpr.isSuper && callExpr.TestAttr(Attribute.COMPILER_ADD) &&
                callExpr.args.isEmpty() && decl.astKind == ASTKind.CLASS_DECL && callExpr == body.body[0]
            if (needReset) {
                eraseSuper = false
                ctx.DeleteInvertedIndexes(body.body[0])
                RequirePrivateBodySyntax(body)
                body.body.remove(at: 0)
                firstExprOrDeclPtr = None
            }
            if (decl.astKind == ASTKind.STRUCT_DECL) {
                fd.constructorCall = ConstructorCall.OTHER_INIT
            }
        }
    }

    // C++ src/Sema/TypeChecker.cpp:1551-1576.
    private func CheckConstructorSuper(ce: CallExpr, decl: Decl, fd: FuncDecl): Bool {
        let baseFunc = match (ce.baseFunc) {
            case Some(value) => value
            case None => return false
        }
        let refExpr = match (baseFunc as RefExpr) {
            case Some(value) => value
            case None => return false
        }
        if (!refExpr.isSuper || !ce.TestAttr(Attribute.COMPILER_ADD) || !ce.args.isEmpty()) {
            return false
        }
        let classDecl = match (decl as ClassDecl) {
            case Some(value) => value
            case None => return false
        }
        let needEraseSuper = match (classDecl.GetSuperClassDecl()) {
            case Some(superClassDecl) => !HasNonParamCtorForClass(superClassDecl)
            case None => false
        }
        if (!needEraseSuper) {
            return false
        }
        let fdName = if (fd.TestAttr(Attribute.PRIMARY_CONSTRUCTOR)) { fd.identifierForLsp } else {
            fd.identifier.Val()
        }
        let range = if (fd.TestAttr(Attribute.IMPLICIT_ADD)) {
            MakeRange(decl.identifier.Begin(), decl.identifier.End())
        } else {
            MakeRange(fd.identifier.Begin(), fdName)
        }
        DiagnoseRefactor(impl.diag.getOrThrow(),
            BasicDiagKindRefactor.sema_no_non_param_constructor_in_super_class, fd, range).Emit()
        fd.constructorCall = ConstructorCall.NONE
        return true
    }

    // C++ src/Sema/TypeChecker.cpp:1578-1596.
    private func CheckFinalizer(fd: FuncDecl): Unit {
        let funcBody = match (fd.funcBody) {
            case Some(value) => value
            case None => return
        }
        let invalidGeneric = funcBody.generic.isSome() && !fd.TestAttr(Attribute.STATIC) && fd.outerDecl.isSome()
        if (invalidGeneric) {
            DiagnoseRefactor(impl.diag.getOrThrow(), BasicDiagKindRefactor.sema_forbid_generic_finalizer, fd, arguments: [fd.identifier.Val()]).Emit()
        }
        if (!funcBody.paramLists.isEmpty()) {
            if (funcBody.paramLists.size > 1) {
                DiagnoseRefactor(impl.diag.getOrThrow(), BasicDiagKindRefactor.sema_cannot_currying, funcBody.paramLists[0], arguments: ["finalizer"]).Emit()
            }
            if (!funcBody.paramLists[0].params.isEmpty()) {
                DiagnoseRefactor(impl.diag.getOrThrow(), BasicDiagKindRefactor.sema_cannot_have_parameter, fd, arguments: ["finalizer"]).Emit()
            }
        }
    }

    // C++ src/Sema/TypeChecker.cpp:1632-1646.
    private func TypeCheckCompositeBody(ctx: ASTContext, structDecl: Decl, body: ArrayList<Decl>): Unit {
        for (decl in body) {
            if (let Some(fd) <- (decl as FuncDecl)) {
                if (fd.TestAttr(Attribute.CONSTRUCTOR)) {
                    CheckConstructor(ctx, structDecl, fd)
                }
                if (fd.IsFinalizer()) {
                    CheckFinalizer(fd)
                }
            }
            let _ = SynthesizeBodyMember(ctx, decl)
            AfterPackageBodies({ => CheckCTypeMember(decl, impl.diag.getOrThrow()) })
        }
    }

    private func CheckJavaInteropLibImport(decl: Decl): Unit {
        if (!InteropLibBridge.IsInteropLibAccessible(impl.importManager.getOrThrow())) {
            DiagnoseRefactor(impl.diag.getOrThrow(),
                BasicDiagKindRefactor.sema_java_mirror_interoplib_must_be_imported, decl).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
    }

    // C++ src/Sema/TypeChecker.cpp:1659-1664.
    private func CheckObjCInteropLibImport(decl: Decl): Unit {
        let importManager = impl.importManager.getOrThrow()
        // C++ calls the static overload here. Cangjie forbids mixing static and instance same-name overloads;
        // the bridge constructor only stores these two references, so an instance call preserves the semantics.
        let bridge = ObjCInteropLibBridge(importManager, impl.diag.getOrThrow())
        if (!bridge.IsInteropLibAccessible(importManager)) {
            DiagnoseRefactor(impl.diag.getOrThrow(),
                BasicDiagKindRefactor.sema_objc_mirror_interoplib_must_be_imported, decl).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
    }

    internal func SynthesizeTypeNode(ctx: ASTContext, typeNode: Option<Type>): Unit {
        if (let Some(value) <- typeNode) {
            let _ = SynthesizeNode(ctx, SynPos.NONE, value)
            if (let Some(target) <- value.GetTarget()) {
                if (let Some(enumDecl) <- (target as EnumDecl)) {
                    RegisterEnumConstructors(ctx, enumDecl)
                }
            }
        }
    }

    internal func SetFunctionBodyOwner(decl: Decl, body: FuncBody): Unit {
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            body.funcDecl = Some(funcDecl)
        }
        if (let Some(outer) <- decl.outerDecl) {
            if (let Some(classLike) <- (outer as ClassLikeDecl)) {
                body.parentClassLike = Some(classLike)
            } else if (let Some(structDecl) <- (outer as StructDecl)) {
                body.parentStruct = Some(structDecl)
            } else if (let Some(enumDecl) <- (outer as EnumDecl)) {
                body.parentEnum = Some(enumDecl)
            } else if (let Some(extendDecl) <- (outer as ExtendDecl)) {
                if (let Some(extendedType) <- extendDecl.extendedType) {
                    if (let Some(target) <- extendedType.GetTarget()) {
                        if (let Some(classLikeTarget) <- (target as ClassLikeDecl)) {
                            body.parentClassLike = Some(classLikeTarget)
                        } else if (let Some(structTarget) <- (target as StructDecl)) {
                            body.parentStruct = Some(structTarget)
                        } else if (let Some(enumTarget) <- (target as EnumDecl)) {
                            body.parentEnum = Some(enumTarget)
                        }
                    }
                }
            }
        }
    }

    private func SynthesizeDeclList(ctx: ASTContext, decls: ArrayList<Decl>): Unit {
        for (member in decls) {
            let _ = SynthesizeDecl(ctx, member)
        }
    }

    private func PrepareDeclListSignatures(ctx: ASTContext, decls: ArrayList<Decl>): Unit {
        for (member in decls) {
            PrepareDeclSignature(ctx, member)
        }
    }

    private func EnsureEnumDeclTy(enumDecl: EnumDecl): Ty {
        if (Ty.IsTyCorrect(enumDecl.GetTy())) {
            return enumDecl.GetTy().getOrThrow()
        }
        impl.SetDeclTy(enumDecl)
        return enumDecl.GetTy() ?? TypeManager.GetInvalidTy()
    }

    private func PrepareParamSignature(ctx: ASTContext, param: FuncParam): Unit {
        SynthesizeTypeNode(ctx, param.typeNode)
        InitializeFuncParamTy(param)
        if (let Some(desugarDecl) <- param.desugarDecl) {
            PrepareDeclSignature(ctx, desugarDecl)
        }
    }

    private func PrepareEnumConstructorSignature(ctx: ASTContext, enumDecl: EnumDecl, constructor: Decl): Ty {
        let _ = EnsureEnumDeclTy(enumDecl)
        if (let Some(funcDecl) <- (constructor as FuncDecl)) {
            if (let Some(body) <- funcDecl.funcBody) {
                SetFunctionBodyOwner(funcDecl, body)
                for (paramList in body.paramLists) {
                    for (param in paramList.params) {
                        PrepareParamSignature(ctx, param)
                    }
                }
            }
        }
        return TypeCheckDeclSetEnumElementTy(impl.typeManager, constructor, diag: impl.diag)
    }

    private func PrepareEnumDeclSignature(ctx: ASTContext, enumDecl: EnumDecl): Unit {
        let _ = EnsureEnumDeclTy(enumDecl)
        TypeCheckDeclInsertEnumConstructors(ctx, enumDecl)
        for (inheritedType in enumDecl.inheritedTypes) {
            impl.SetTypeTy(ctx, inheritedType)
        }
        for (constructor in enumDecl.constructors) {
            let _ = PrepareEnumConstructorSignature(ctx, enumDecl, constructor)
        }
        PrepareDeclListSignatures(ctx, enumDecl.members)
    }

    private func IsRegisteringEnumConstructors(enumDecl: EnumDecl): Bool {
        for (active in activeEnumConstructorRegistrations) {
            if (SameDecl(active, enumDecl)) {
                return true
            }
        }
        return false
    }

    private func FinishRegisteringEnumConstructors(enumDecl: EnumDecl): Unit {
        var idx: Int64 = activeEnumConstructorRegistrations.size - 1
        while (idx >= 0) {
            if (SameDecl(activeEnumConstructorRegistrations[idx], enumDecl)) {
                activeEnumConstructorRegistrations.remove(at: idx)
                return
            }
            idx--
        }
    }

    internal func PreparePackageEnumLookups(ctx: ASTContext, pkg: Package): Unit {
        // Index names before dispatch. Source signatures are checked in their
        // declaration slots so member diagnostics and trash follow source order.
        TypeCheckDeclBuildEnumConstructorMap(ctx)
        TypeCheckDeclBuildImportedEnumConstructorMap(ctx)
        let seen = HashSet<Node>()
        for (file in pkg.files) {
            if (let Some(imports) <- ctx.resolvedImportedDeclsMap.get(file.fileHash)) {
                for ((_, candidates) in imports) {
                    for (decl in candidates) {
                        if ((let Some(ed) <- (decl as EnumDecl)) && seen.add(ed)) {
                            for (constructor in ed.constructors) {
                                if (!Ty.IsTyCorrect(constructor.GetTy())) {
                                    let _ = PrepareEnumConstructorSignature(ctx, ed, constructor)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func RegisterEnumConstructors(ctx: ASTContext, enumDecl: EnumDecl): Unit {
        if (impl.typeManager.enumConstructorsFrozen) {
            for (constructor in enumDecl.constructors) {
                if (!Ty.IsTyCorrect(constructor.GetTy())) { throw DeferBodyToSerialException() }
            }
            return
        }
        TypeCheckDeclInsertEnumConstructors(ctx, enumDecl)
        if (IsRegisteringEnumConstructors(enumDecl)) {
            return
        }
        activeEnumConstructorRegistrations.add(enumDecl)
        for (constructor in enumDecl.constructors) {
            let _ = PrepareEnumConstructorSignature(ctx, enumDecl, constructor)
        }
        FinishRegisteringEnumConstructors(enumDecl)
    }

    private func SynthesizeInheritedTypes(ctx: ASTContext, decl: InheritableDecl): Unit {
        for (inheritedType in decl.inheritedTypes) {
            SynthesizeTypeNode(ctx, Some(inheritedType))
        }
    }

    private func ConstructorReturnTy(fb: FuncBody): Option<Ty> {
        if (let Some(funcDecl) <- fb.funcDecl) {
            if (funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
                if (let Some(outerDecl) <- funcDecl.outerDecl) {
                    return outerDecl.GetTy()
                }
            }
        }
        return None
    }

    internal func IsConstructorBody(fb: FuncBody): Bool {
        if (let Some(funcDecl) <- fb.funcDecl) {
            return funcDecl.TestAttr(Attribute.CONSTRUCTOR)
        }
        return false
    }

    internal func SignatureReturnTy(fb: FuncBody, retType: Type): Ty {
        if (let Some(ctorTy) <- ConstructorReturnTy(fb)) {
            retType.SetTy(ctorTy)
            return ctorTy
        }
        return retType.GetTy() ?? questTy()
    }

    internal func PrepareFuncBodySignature(ctx: ASTContext, fb: FuncBody): Ty {
        let retType = EnsureRetType(ctx, fb)
        SynthesizeTypeNode(ctx, Some(retType))
        for (paramList in fb.paramLists) {
            for (param in paramList.params) {
                PrepareParamSignature(ctx, param)
            }
        }
        let paramTys = GetFuncBodyParamTys(fb)
        let retTy = SignatureReturnTy(fb, retType)
        let funcTy = impl.typeManager.GetFunctionTy(paramTys.toArray(), retTy, cfg: FunctionTyConfigForFuncBody(fb))
        fb.SetTy(funcTy)
        if (let Some(funcDecl) <- fb.funcDecl) {
            funcDecl.SetTy(funcTy)
        }
        return funcTy
    }

    private func PreparePropDeclSignature(ctx: ASTContext, pd: PropDecl): Ty {
        SynthesizeTypeNode(ctx, pd.typeNode)
        if (let Some(typeNode) <- pd.typeNode) {
            if (let Some(propTy) <- typeNode.GetTy()) {
                pd.SetTy(propTy)
            }
        }
        AddReturnTypeForPropMemDecl(pd)
        for (getter in pd.getters) {
            PrepareDeclSignature(ctx, getter)
        }
        for (setter in pd.setters) {
            PrepareDeclSignature(ctx, setter)
        }
        return pd.GetTy() ?? TypeManager.GetInvalidTy()
    }

    private func PrepareDeclSignature(ctx: ASTContext, decl: Decl): Unit {
        if (decl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            if (let Some(outer) <- decl.outerDecl) {
                if (let Some(enumDecl) <- (outer as EnumDecl)) {
                    let _ = PrepareEnumConstructorSignature(ctx, enumDecl, decl)
                    return
                }
            }
        }
        if (let Some(propDecl) <- (decl as PropDecl)) {
            let _ = PreparePropDeclSignature(ctx, propDecl)
            return
        }
        if (let Some(vd) <- (decl as VarDeclAbstract)) {
            SynthesizeTypeNode(ctx, vd.typeNode)
            if (let Some(typeNode) <- vd.typeNode) {
                if (let Some(varTy) <- typeNode.GetTy()) {
                    vd.SetTy(varTy)
                }
            }
            return
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (let Some(body) <- funcDecl.funcBody) {
                SetFunctionBodyOwner(funcDecl, body)
                let _ = PrepareFuncBodySignature(ctx, body)
            }
            return
        }
        if (let Some(mainDecl) <- (decl as MainDecl)) {
            if (let Some(desugarDecl) <- mainDecl.desugarDecl) {
                PrepareDeclSignature(ctx, desugarDecl)
                mainDecl.SetTy(desugarDecl.GetTy() ?? TypeManager.GetInvalidTy())
                return
            }
            if (let Some(body2) <- mainDecl.funcBody) {
                SetFunctionBodyOwner(mainDecl, body2)
                let mainTy = PrepareFuncBodySignature(ctx, body2)
                mainDecl.SetTy(mainTy)
            }
            return
        }
        if (let Some(macroDecl) <- (decl as MacroDecl)) {
            if (let Some(desugarDecl) <- macroDecl.desugarDecl) {
                PrepareDeclSignature(ctx, desugarDecl)
            }
            if (let Some(body3) <- macroDecl.funcBody) {
                SetFunctionBodyOwner(macroDecl, body3)
                let macroTy = PrepareFuncBodySignature(ctx, body3)
                macroDecl.SetTy(macroTy)
            }
            return
        }
        if (let Some(classDecl) <- (decl as ClassDecl)) {
            SynthesizeInheritedTypes(ctx, classDecl)
            if (let Some(body5) <- classDecl.body) {
                PrepareDeclListSignatures(ctx, body5.decls)
            }
            return
        }
        if (let Some(structDecl) <- (decl as StructDecl)) {
            SynthesizeInheritedTypes(ctx, structDecl)
            if (let Some(body6) <- structDecl.body) {
                PrepareDeclListSignatures(ctx, body6.decls)
            }
            return
        }
        if (let Some(interfaceDecl) <- (decl as InterfaceDecl)) {
            SynthesizeInheritedTypes(ctx, interfaceDecl)
            if (let Some(body7) <- interfaceDecl.body) {
                PrepareDeclListSignatures(ctx, body7.decls)
            }
            return
        }
        if (let Some(enumDecl) <- (decl as EnumDecl)) {
            PrepareEnumDeclSignature(ctx, enumDecl)
            return
        }
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            SynthesizeTypeNode(ctx, extendDecl.extendedType)
            for (inheritedType in extendDecl.inheritedTypes) {
                impl.SetTypeTy(ctx, inheritedType)
            }
            PrepareDeclListSignatures(ctx, extendDecl.members)
            return
        }
        if (let Some(typeAlias) <- (decl as TypeAliasDecl)) {
            SynthesizeTypeNode(ctx, typeAlias.typeNode)
        }
    }

    private func SynthesizePropDecl(ctx: ASTContext, pd: PropDecl): Ty {
        let propTy = CheckPropDecl(pd,
            { typeNode: Type =>
                SynthesizeTypeNode(ctx, Some(typeNode))
                typeNode.GetTy() ?? TypeManager.GetInvalidTy()
            },
            { decl: Decl => SynthesizeBodyMember(ctx, decl) },
            diag: impl.diag)
        BindLocalDeclIfNeeded(ctx, pd)
        return propTy
    }

    // Mirrors C++ src/Sema/TypeCheckDecl.cpp:248-262 and :301-357.
    private func CheckVarDecl(ctx: ASTContext, vd: VarDeclAbstract): Ty {
        if (vd.TestAttr(Attribute.IS_CHECK_VISITED)) {
            if (IsGlobalOrMember(vd) && Ty.IsInitialTy(vd.GetTy())) {
                if (let Some(diagValue) <- impl.diag) {
                    TypeCheckDeclDiagUnableToInferDecl(diagValue, vd)
                }
                vd.SetTy(TypeManager.GetInvalidTy())
            }
            return vd.GetTy() ?? TypeManager.GetInvalidTy()
        }
        vd.EnableAttr(Attribute.IS_CHECK_VISITED)
        SynthesizeTypeNode(ctx, vd.typeNode)
        if (let Some(initial) <- vd.initializer) {
            if (vd.IsMemberDecl() && !vd.TestAttr(Attribute.STATIC) && !HasLocalModifier(vd, TokenKind.DEMODE)) {
                if (let Some(singleMode) <- SingleInstanceCtorMode(vd.outerDecl)) {
                    if (singleMode != ASTMode.NOT) {
                        SetExpectedResultMode(initial, singleMode)
                    }
                }
            } else if (let Some(ty) <- vd.typeNode) {
                SetExpectedResultMode(initial, ty.modal.map({ m => m.local }) ?? ty.resolvedMode)
            }
        }
        if (let Some(initializer) <- vd.initializer) {
            if (let Some(typeNode) <- vd.typeNode) {
                if (!Ty.IsTyCorrect(typeNode.GetTy())) {
                    let _ = Synthesize(ctx, SynPos.EXPR_ARG, initializer)
                }
            } else {
                let _ = SynthesizeAndReplaceIdealTy(ctx, SynPos.EXPR_ARG, initializer)
                if (!Ty.IsTyCorrect(initializer.GetTy()) && !IsGlobalOrMember(vd)) {
                    vd.DisableAttr(Attribute.IS_CHECK_VISITED)
                }
            }
        }
        let declTy = TypeCheckDeclSynchronizeTypeAndInitializer(impl.typeManager, vd, diag: impl.diag,
            checker: Some({ targetTy: Ty, initializer: Expr =>
                let isWellTyped = Check(ctx, targetTy, initializer)
                if (!isWellTyped && !IsGlobalOrMember(vd)) {
                    vd.DisableAttr(Attribute.IS_CHECK_VISITED)
                }
                isWellTyped
            }))
        if (let Some(varDecl) <- (vd as VarDecl)) {
            if (let Some(initializer) <- varDecl.initializer) {
                if (!Ty.IsInitialTy(initializer.GetTy())) {
                    if (let Some(diagValue) <- impl.diag) {
                        CheckStaticVarAccessNonStatic(diagValue, varDecl)
                    }
                }
            }
        }
        BindLocalDeclIfNeeded(ctx, vd)
        return declTy
    }

    internal func SynthesizeDecl(ctx: ASTContext, decl: Decl): Ty {
        if (bodyRootStarted && IsCurrentWorkDecl(decl)) { return decl.GetTy().getOrThrow() }
        if ((let Some(results) <- currentBodyResults) && !results.Owns(decl)) {
            if ((decl.TestAnyAttr(Attribute.IMPORTED, Attribute.IS_CHECK_VISITED)) &&
                Ty.IsTyCorrect(decl.GetTy()) && !decl.GetTy().getOrThrow().HasQuestTy()) {
                return decl.GetTy().getOrThrow()
            }
            throw DeferBodyToSerialException()
        }
        if (let Some(result) <- PerformBasicChecksForSynthesize(ctx, Some(decl))) {
            return result
        }
        var currentContext = ctx
        if ((let Some(instance) <- impl.ci) && instance.sourcePackages.size > 1 &&
            (let Some(file) <- decl.curFile) && (let Some(packageValue) <- file.curPackage) &&
            (let Some(packageContext) <- instance.GetASTContextByPackage(Some(packageValue)))) {
            currentContext = packageContext
        }
        try (stashDiagnoseStatus = impl.diag.getOrThrow().AutoStashDisableDiagnoseStatus()) {
            CheckAnnotations(currentContext, decl)
        }
        // Mirrors C++ TypeChecker.cpp:740-748: imported decls with a correct loaded type are already checked.
        if (decl.TestAttr(Attribute.IMPORTED) && Ty.IsTyCorrect(decl.GetTy()) && decl.TyKind() != TypeKind.TYPE_QUEST) {
            return decl.GetTy() ?? TypeManager.GetInvalidTy()
        }
        if (decl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            return TypeCheckDeclSetEnumElementTy(impl.typeManager, decl, diag: impl.diag)
        }
        if (let Some(funcParam) <- (decl as FuncParam)) {
            return SynthesizeFuncParam(ctx, funcParam)
        }
        if (let Some(vpd) <- (decl as VarWithPatternDecl)) {
            return CheckVarWithPatternDecl(ctx, vpd)
        }
        if (let Some(propDecl) <- (decl as PropDecl)) {
            return SynthesizePropDecl(ctx, propDecl)
        }
        if (let Some(vd) <- (decl as VarDeclAbstract)) {
            // C++ src/Sema/TypeChecker.cpp:1018-1026 restores the outer diagnostic state around global/member checks.
            if (IsGlobalOrMember(vd)) {
                try (stashDiagnoseStatus = impl.diag.getOrThrow().AutoStashDisableDiagnoseStatus()) {
                    return CheckVarDecl(ctx, vd)
                }
            }
            return CheckVarDecl(ctx, vd)
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (funcDecl.funcBody.isSome()) {
                // C++ src/Sema/TypeChecker.cpp:793-801 restores the outer diagnostic state while checking a function.
                try (stashDiagnoseStatus = impl.diag.getOrThrow().AutoStashDisableDiagnoseStatus()) {
                    if (funcDecl.ownerFunc.isSome()) {
                        try (ds = DiagSuppressor(impl.diag)) {
                            CheckFuncDecl(ctx, funcDecl)
                        }
                    } else {
                        CheckFuncDecl(ctx, funcDecl)
                    }
                }
                return funcDecl.GetTy() ?? TypeManager.GetInvalidTy()
            }
        }
        if (let Some(mainDecl) <- (decl as MainDecl)) {
            if (let Some(desugarDecl) <- mainDecl.desugarDecl) {
                let mainTy = SynthesizeDecl(ctx, desugarDecl)
                mainDecl.SetTy(mainTy)
                return mainTy
            }
            if (let Some(body) <- mainDecl.funcBody) {
                SetFunctionBodyOwner(mainDecl, body)
                let mainTy = SynthesizeFuncBody(ctx, body)
                mainDecl.SetTy(mainTy)
                return mainTy
            }
        }
        if (let Some(macroDecl) <- (decl as MacroDecl)) {
            if (let Some(desugarDecl) <- macroDecl.desugarDecl) {
                return SynthesizeDecl(ctx, desugarDecl)
            }
            if (let Some(body) <- macroDecl.funcBody) {
                SetFunctionBodyOwner(macroDecl, body)
                let macroTy = SynthesizeFuncBody(ctx, body)
                macroDecl.SetTy(macroTy)
                return macroTy
            }
        }
        if (let Some(classDecl) <- (decl as ClassDecl)) {
            if (let Some(diagValue) <- impl.diag) {
                let _ = TypeCheckClassLikeCheckNominalAnnotationRules(diagValue, classDecl)
            }
            SynthesizeInheritedTypes(ctx, classDecl)
            for (inheritedType in classDecl.inheritedTypes) {
                if ((inheritedType is RefType || inheritedType is QualifiedType) && inheritedType.GetTarget().isSome()) {
                    let diagValue = impl.diag.getOrThrow()
                    let _ = TypeCheckClassLikeCheckSealedInheritance(diagValue, classDecl, inheritedType)
                    let _ = TypeCheckClassLikeCheckThreadContextInheritance(diagValue, classDecl, inheritedType)
                }
            }
            if (let Some(body) <- classDecl.body) {
                TypeCheckCompositeBody(ctx, classDecl, body.decls)
                AfterPackageBodies({ => impl.CheckRecursiveConstructorCall(body.decls) })
            }
            if (classDecl.TestAnyAttr(
                Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) {
                CheckJavaInteropLibImport(classDecl)
            }
            // C++ src/Sema/TypeCheckClassLike.cpp:136-138.
            if (classDecl.TestAnyAttr(
                Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT)) {
                CheckObjCInteropLibImport(classDecl)
            }
            return tyOrInvalid(classDecl)
        }
        if (let Some(structDecl) <- (decl as StructDecl)) {
            SynthesizeInheritedTypes(ctx, structDecl)
            let _ = TypeCheckDeclCheckStructInheritedTypes(impl.diag.getOrThrow(), structDecl)
            if (let Some(body2) <- structDecl.body) {
                TypeCheckCompositeBody(ctx, structDecl, body2.decls)
                AfterPackageBodies({ => impl.CheckRecursiveConstructorCall(body2.decls) })
            }
            return tyOrInvalid(structDecl)
        }
        if (let Some(interfaceDecl) <- (decl as InterfaceDecl)) {
            SynthesizeInheritedTypes(ctx, interfaceDecl)
            let _ = TypeCheckClassLikeCheckInterfaceInheritedTypes(
                impl.diag.getOrThrow(), impl.typeManager, interfaceDecl)
            if (let Some(body3) <- interfaceDecl.body) {
                TypeCheckCompositeBody(ctx, interfaceDecl, body3.decls)
            }
            if (interfaceDecl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) {
                CheckJavaInteropLibImport(interfaceDecl)
            }
            // C++ src/Sema/TypeCheckClassLike.cpp:268-270.
            if (interfaceDecl.TestAnyAttr(Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT)) {
                CheckObjCInteropLibImport(interfaceDecl)
            }
            return tyOrInvalid(interfaceDecl)
        }
        if (let Some(enumDecl) <- (decl as EnumDecl)) {
            if (impl.typeManager.IsBodyWorker()) { throw DeferBodyToSerialException() }
            let _ = EnsureEnumDeclTy(enumDecl)
            TypeCheckDeclInsertEnumConstructors(ctx, enumDecl)
            for (constructor in enumDecl.constructors) {
                let _ = PrepareEnumConstructorSignature(ctx, enumDecl, constructor)
            }
            return CheckEnumDecl(impl.diag.getOrThrow(), enumDecl,
                { typeNode: Type =>
                    SynthesizeTypeNode(ctx, Some(typeNode))
                    typeNode.GetTy() ?? TypeManager.GetInvalidTy()
                },
                { member: Decl => SynthesizeBodyMember(ctx, member) },
                { constructor: Decl => CheckAnnotations(ctx, constructor) },
                afterBodies: { action => AfterPackageBodies(action) })
        }
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(diagValue) <- impl.diag) {
                CheckExtendDeclAfterBodies(
                    diagValue,
                    impl.typeManager,
                    ctx,
                    extendDecl,
                    { typeNode: Type =>
                        SynthesizeNode(ctx, SynPos.NONE, typeNode)
                    },
                    { member: Decl =>
                        SynthesizeBodyMember(ctx, member)
                    }, { action => AfterPackageBodies(action) })
            } else {
                SynthesizeTypeNode(ctx, extendDecl.extendedType)
                for (inheritedType in extendDecl.inheritedTypes) {
                    impl.SetTypeTy(ctx, inheritedType)
                }
                SynthesizeDeclList(ctx, extendDecl.members)
            }
            return tyOrInvalid(extendDecl)
        }
        if (let Some(typeAlias) <- (decl as TypeAliasDecl)) {
            SynthesizeTypeNode(ctx, typeAlias.typeNode)
            if (let Some(diagValue) <- impl.diag) {
                CheckTypeAlias(diagValue, impl.typeManager, typeAlias)
            }
            return tyOrInvalid(typeAlias)
        }
        if (let Some(gasm) <- (decl as GlobalAsmDecl)) {
            return SynthesizeGlobalAsmDecl(ctx, gasm)
        }
        return tyOrInvalid(decl)
    }

    private func CheckVarWithPatternDecl(ctx: ASTContext, vpd: VarWithPatternDecl): Ty {
        if (vpd.TestAttr(Attribute.IS_CHECK_VISITED)) {
            if (vpd.TestAttr(Attribute.GLOBAL) && Ty.IsInitialTy(vpd.GetTy())) {
                if (let Some(diagValue) <- impl.diag) {
                    TypeCheckDeclDiagUnableToInferDecl(diagValue, vpd)
                }
                vpd.SetTy(TypeManager.GetInvalidTy())
            }
            return vpd.GetTy() ?? TypeManager.GetInvalidTy()
        }
        vpd.EnableAttr(Attribute.IS_CHECK_VISITED)
        SynthesizeTypeNode(ctx, vpd.typeNode)
        if (let Some(initializer) <- vpd.initializer) {
            if (let Some(typeNode) <- vpd.typeNode) {
                if (let None <- typeNode.GetTy()) {
                    let _ = Synthesize(ctx, initializer)
                }
            } else {
                let _ = SynthesizeAndReplaceIdealTy(ctx, SynPos.EXPR_ARG, initializer)
            }
        }
        let declTy = TypeCheckDeclSynchronizeTypeAndInitializer(impl.typeManager, vpd, diag: impl.diag,
            checker: Some({ targetTy: Ty, initializer: Expr => Check(ctx, targetTy, initializer) }))
        BindLocalDeclIfNeeded(ctx, vpd)
        if (let Some(initializer2) <- vpd.initializer) {
            if (!Ty.IsTyCorrect(initializer2.GetTy())) {
                return declTy
            }
        }
        if (let Some(pattern) <- vpd.irrefutablePattern) {
            var patternMatches = false
            if (Ty.IsTyCorrect(declTy)) {
                patternMatches = ChkPattern(impl.typeManager, ctx, declTy, pattern, isPatternInMatch: false,
                    exprChecker: Some({ patternExpectedTy: Ty, patternExpr: Expr =>
                        Check(ctx, patternExpectedTy, patternExpr)
                    }), refInferer: Some({ refExpr: RefExpr => InferRefExpr(ctx, refExpr) }), diag: impl.diag)
                if (!patternMatches) {
                    if (let Some(diagValue) <- impl.diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_mismatched_type_for_pattern_in_vardecl, pattern).Emit()
                    }
                }
            }
            let isIrrefutable = IsIrrefutablePattern(pattern)
            if (!isIrrefutable) {
                if (let Some(diagValue) <- impl.diag) {
                    DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_pattern_can_not_be_assigned, pattern).Emit()
                }
            }
            if (patternMatches && isIrrefutable) {
                if (localModeEnabled && (let Some(initValue) <- vpd.initializer)) {
                    let receiver = GetCurFuncBody(ctx, vpd.scopeName).flatMap({ b => b.funcDecl })
                        .map({ fd => GetReceiverMode(fd) }) ?? ASTMode.NOT
                    let mode = if (let Some(t) <- vpd.typeNode) { t.modal.map({ m => m.local }) ?? t.resolvedMode }
                        else { BindingResultMode(impl.typeManager, initValue, receiver) ?? ASTMode.NOT }
                    vpd.resolvedMode = mode
                    BindPatternMode(pattern, mode)
                }
                BindPatternBindings(ctx, pattern)
            }
            if (vpd.isConst) {
                if (let Some(tuplePattern) <- (pattern as TuplePattern)) {
                    if (let Some(initializer3) <- vpd.initializer) {
                        if (let Some(tupleLit) <- (initializer3 as TupleLit)) {
                            if (tuplePattern.patterns.size != tupleLit.children.size) {
                                return declTy
                            }
                            var idx: Int64 = 0
                            while (idx < tuplePattern.patterns.size) {
                                if (let Some(varPattern) <- (tuplePattern.patterns[idx] as VarPattern)) {
                                    if (let Some(varDecl) <- varPattern.varDecl) {
                                        varDecl.initializer = ASTCloner.Clone(tupleLit.children[idx]) as Expr
                                    }
                                }
                                idx++
                            }
                        }
                    }
                }
            }
        }
        return declTy
    }

    private func BindLocalDeclIfNeeded(ctx: ASTContext, decl: Decl): Unit {
        if (decl.astKind == ASTKind.FUNC_PARAM || decl.scopeLevel != 0u32 || (let Some(_) <- currentFuncBody)) {
            BindLocalDecl(ctx, decl)
        }
    }

    private func BindLocalDecl(ctx: ASTContext, decl: Decl): Unit {
        let name = decl.identifier.Val()
        if (name.isEmpty() || name == INVALID_IDENTIFIER) {
            return
        }
        ctx.AddDeclName(Names(name, GetScopeNameWithoutTail(scopeNameOf(decl))), decl)
    }

    internal func BindLocalDeclIfAbsent(ctx: ASTContext, decl: Decl): Unit {
        let name = decl.identifier.Val()
        if (name.isEmpty() || name == INVALID_IDENTIFIER) {
            return
        }
        let names = Names(name, GetScopeNameWithoutTail(scopeNameOf(decl)))
        for (existing in ctx.GetDeclsByName(names)) {
            if (SameDecl(existing, decl)) {
                return
            }
        }
        ctx.AddDeclName(names, decl)
    }

    private func BindPatternBindings(ctx: ASTContext, pattern: Pattern): Unit {
        let boundDecls = ArrayList<Decl>()
        CollectPatternBinding(pattern, boundDecls)
        for (decl in boundDecls) {
            BindLocalDeclIfAbsent(ctx, decl)
        }
    }

    internal func EnsureRetType(ctx: ASTContext, fb: FuncBody): Type {
        if (let Some(retType) <- fb.retType) {
            if (Ty.IsInitialTy(retType.GetTy())) {
                SynthesizeTypeNode(ctx, Some(retType))
            } else if (let Some(target) <- retType.GetTarget()) {
                if (let Some(enumDecl) <- (target as EnumDecl)) {
                    RegisterEnumConstructors(ctx, enumDecl)
                }
            }
            return retType
        }
        let retType = RefType()
        retType.EnableAttr(Attribute.COMPILER_ADD)
        retType.SetTy(questTy())
        fb.retType = Some(retType)
        return retType
    }
}
