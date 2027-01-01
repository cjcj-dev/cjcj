package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::sema.Interop.CheckArkTSWriteOnlyUsage
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

public func TypeCheckReferenceDiagnoseKindOfFuncDecl(target: FuncDecl): String {
    if (target.TestAttr(Attribute.CONSTRUCTOR)) {
        return "constructor"
    }
    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        if (let Some(outer) <- target.outerDecl) {
            return "enum '" + outer.identifier.Val() + "' constructor"
        }
        return "enum constructor"
    }
    if (target.op != TokenKind.ILLEGAL) {
        return "operator"
    }
    return "function"
}

public func TypeCheckReferenceDiagnoseKindOfVarDecl(target: VarDecl): String {
    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        if (let Some(outer) <- target.outerDecl) {
            return "enum '" + outer.identifier.Val() + "' constructor"
        }
        return "enum constructor"
    }
    return "variable"
}

public func TypeCheckReferenceKindOfDeprecatedDeclaration(
    usage: Node,
    target: Decl
): Option<String> {
    if (target.astKind == ASTKind.CLASS_DECL) {
        return Some("class")
    }
    if (target.astKind == ASTKind.INTERFACE_DECL) {
        return Some("interface")
    }
    if (target.astKind == ASTKind.STRUCT_DECL) {
        return Some("struct")
    }
    if (target.astKind == ASTKind.ENUM_DECL) {
        return Some("enum")
    }
    if (target.astKind == ASTKind.PROP_DECL) {
        return Some("property")
    }
    if (target.astKind == ASTKind.MACRO_DECL) {
        return Some("macro")
    }
    if (target.astKind == ASTKind.TYPE_ALIAS_DECL) {
        return Some("type alias")
    }
    if (target.astKind == ASTKind.VAR_DECL) {
        if (let Some(varDecl) <- (target as VarDecl)) {
            return Some(TypeCheckReferenceDiagnoseKindOfVarDecl(varDecl))
        }
        return Some("variable")
    }
    if (target.astKind == ASTKind.FUNC_DECL) {
        if (target.TestAttr(Attribute.MACRO_FUNC)) {
            return None
        }
        if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            if (let Some(memberAccess) <- (usage as MemberAccess)) {
                if (memberAccess.isPattern) {
                    return None
                }
            }
        }
        if (let Some(funcDecl) <- (target as FuncDecl)) {
            if (funcDecl.isSetter) {
                return Some("property setter of")
            }
            return Some(TypeCheckReferenceDiagnoseKindOfFuncDecl(funcDecl))
        }
        return None
    }
    if (target.astKind == ASTKind.FUNC_PARAM) {
        if (target.TestAttr(Attribute.HAS_INITIAL)) {
            return Some("function parameter")
        }
    }
    return None
}

public func TypeCheckReferenceFindDeprecatedAnnotation(target: Decl): Option<Annotation> {
    if (let Some(annotations) <- target.GetAnnotationsOrNone()) {
        for (annotation in annotations) {
            if (annotation.kind == AstAnnotationKind.DEPRECATED) {
                return Some(annotation)
            }
        }
    }
    return None
}

private func TypeCheckReferenceExtractDeprecatedArguments(annotation: Annotation): (String, String, Bool) {
    var message = ""
    var since = "."
    var strict = false
    for (arg in annotation.args) {
        if (let Some(expr) <- arg.expr) {
            if (let Some(lit) <- (expr as LitConstExpr)) {
                if (arg.name.Empty() || arg.name.Val() == "message") {
                    message = " " + lit.stringValue
                } else if (arg.name.Val() == "since") {
                    since = " since " + lit.stringValue
                } else if (arg.name.Val() == "strict") {
                    strict = lit.ToString() == "true"
                }
            }
        }
    }
    if (TypeCheckReferenceNeedPoint(message)) {
        message += "."
    }
    if (TypeCheckReferenceNeedPoint(since)) {
        since += "."
    }
    return (message, since, strict)
}

private func TypeCheckReferenceIsSamePackageAsContext(target: Decl, context: Option<Node>): Bool {
    if (let Some(contextNode) <- context) {
        return target.IsSamePackage(contextNode)
    }
    return false
}

private func TypeCheckReferenceShouldSkipDeprecationDiagnostic(
    target: Decl,
    strict: Bool,
    deprecatedContext: Option<Node>,
    strictDeprecatedContext: Option<Node>
): Bool {
    if (TypeCheckReferenceIsSamePackageAsContext(target, strictDeprecatedContext)) {
        return true
    }
    if (!strict && TypeCheckReferenceIsSamePackageAsContext(target, deprecatedContext)) {
        return true
    }
    return false
}

public func DiagnoseDeprecatedUsage(
    diag: BasicDiagnosticEngine,
    usage: Node,
    target: Decl,
    nameOfDiagnose!: String = "",
    deprecatedContext!: Option<Node> = None,
    strictDeprecatedContext!: Option<Node> = None
): Bool {
    if (let None <- TypeCheckReferenceFindDeprecatedAnnotation(target)) {
        return false
    }
    let annotation = TypeCheckReferenceFindDeprecatedAnnotation(target).getOrThrow()
    if (let None <- TypeCheckReferenceKindOfDeprecatedDeclaration(usage, target)) {
        return false
    }
    let kind = TypeCheckReferenceKindOfDeprecatedDeclaration(usage, target).getOrThrow()
    let name = if (nameOfDiagnose.isEmpty()) { target.identifier.Val() } else { nameOfDiagnose }
    var range = TypeCheckReferenceRange(usage)
    if (let Some(ma) <- (usage as MemberAccess)) {
        range = TypeCheckReferenceFieldRange(ma)
    }
    if ((let Some(resource) <- (usage as VarDecl)) && resource.isResourceVar && name == "isClosed" &&
        !resource.identifier.ZeroPos()) {
        range = MakeRange(resource.identifier.Begin(), resource.identifier.End())
    }
    let (message, since, strict) = TypeCheckReferenceExtractDeprecatedArguments(annotation)
    let diagKind = if (strict) {
        BasicDiagKindRefactor.sema_deprecated_error
    } else {
        BasicDiagKindRefactor.sema_deprecated_warning
    }
    if (TypeCheckReferenceShouldSkipDeprecationDiagnostic(
        target, strict, deprecatedContext, strictDeprecatedContext)) {
        return false
    }
    let builder = diag.DiagnoseRefactor(diagKind, range, arguments: [kind, name, since, message])
    builder.Emit()
    return true
}

private func TypeCheckReferenceDeprecatedParentOfConstructor(usage: Node, target: Decl): Option<Decl> {
    if (let Some(funcDecl) <- (target as FuncDecl)) {
        if (let Some(body) <- funcDecl.funcBody) {
            if (let Some(parentClassLike) <- body.parentClassLike) {
                if (parentClassLike.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(parentClassLike)
                }
            } else if (let Some(parentStruct) <- body.parentStruct) {
                if (parentStruct.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(parentStruct)
                }
            } else if (let Some(parentEnum) <- body.parentEnum) {
                if (parentEnum.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(parentEnum)
                }
            }
        }
        if (let Some(refExpr) <- (usage as RefExpr)) {
            if (let Some(aliasTarget) <- refExpr.aliasTarget) {
                if (aliasTarget.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(aliasTarget)
                }
            }
        }
    }
    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        if (let Some(varDecl) <- (target as VarDecl)) {
            if (let Some(outer) <- varDecl.outerDecl) {
                if (outer.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(outer)
                }
            }
        }
    }
    return None
}

public func CheckUsageOfDeprecatedWithTarget(
    diag: BasicDiagnosticEngine,
    usage: Node,
    target: Decl,
    deprecatedContext!: Option<Node> = None,
    strictDeprecatedContext!: Option<Node> = None
): Bool {
    if (target.HasAnno(AstAnnotationKind.DEPRECATED)) {
        if (target.astKind == ASTKind.FUNC_PARAM) {
            return false
        }
        if (target.astKind == ASTKind.VAR_DECL && usage.TestAnyAttr(Attribute.COMPILER_ADD)) {
            return false
        }
        return DiagnoseDeprecatedUsage(
            diag,
            usage,
            target,
            deprecatedContext: deprecatedContext,
            strictDeprecatedContext: strictDeprecatedContext)
    }
    if (IsClassOrEnumConstructor(target)) {
        if (let Some(_) <- (usage as MemberAccess)) {
            return false
        }
        if (!usage.TestAnyAttr(Attribute.COMPILER_ADD)) {
            if (let Some(parentTarget) <- TypeCheckReferenceDeprecatedParentOfConstructor(usage, target)) {
                return DiagnoseDeprecatedUsage(
                    diag,
                    usage,
                    parentTarget,
                    deprecatedContext: deprecatedContext,
                    strictDeprecatedContext: strictDeprecatedContext)
            }
        }
    }
    if (let Some(aliasDecl) <- (target as TypeAliasDecl)) {
        if (let Some(typeNode) <- aliasDecl.typeNode) {
            if (let Some(aliasedDecl) <- Ty.GetDeclOfTy(typeNode.GetTy())) {
                if (aliasedDecl.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return DiagnoseDeprecatedUsage(
                        diag,
                        usage,
                        aliasedDecl,
                        deprecatedContext: deprecatedContext,
                        strictDeprecatedContext: strictDeprecatedContext)
                }
            }
        }
    }
    return false
}

private class TypeCheckReferenceDeprecationState {
    public var deprecatedContext: Option<Node> = None
    public var strictDeprecatedContext: Option<Node> = None

    public init() {}
}

private func TypeCheckReferenceSameContextNode(context: Option<Node>, node: Node): Bool {
    if (let Some(contextNode) <- context) {
        return refEq(contextNode, node)
    }
    return false
}

private func TypeCheckReferenceIsDeprecatedStrict(decl: Decl): Bool {
    if (let Some(annotation) <- TypeCheckReferenceFindDeprecatedAnnotation(decl)) {
        let (_, _, strict) = TypeCheckReferenceExtractDeprecatedArguments(annotation)
        return strict
    }
    return false
}

private func TypeCheckReferenceEnterDeprecatedContext(
    decl: Decl,
    node: Node,
    state: TypeCheckReferenceDeprecationState
): Unit {
    if (!decl.HasAnno(AstAnnotationKind.DEPRECATED)) {
        return
    }
    if (TypeCheckReferenceIsDeprecatedStrict(decl) && (let None <- state.strictDeprecatedContext)) {
        state.strictDeprecatedContext = Some(node)
    } else if (let None <- state.deprecatedContext) {
        state.deprecatedContext = Some(node)
    }
}

private func TypeCheckReferenceExitDeprecatedContext(node: Node, state: TypeCheckReferenceDeprecationState): Unit {
    if (TypeCheckReferenceSameContextNode(state.deprecatedContext, node)) {
        state.deprecatedContext = None
    }
    if (TypeCheckReferenceSameContextNode(state.strictDeprecatedContext, node)) {
        state.strictDeprecatedContext = None
    }
}

private func DiagnoseDeprecatedUsageImpl(
    diag: BasicDiagnosticEngine,
    usage: Node,
    target: Decl,
    state: TypeCheckReferenceDeprecationState,
    nameOfDiagnose!: String = ""
): Bool {
    return DiagnoseDeprecatedUsage(
        diag,
        usage,
        target,
        nameOfDiagnose: nameOfDiagnose,
        deprecatedContext: state.deprecatedContext,
        strictDeprecatedContext: state.strictDeprecatedContext)
}

private func CheckUsageOfDeprecatedWithTargetImpl(
    diag: BasicDiagnosticEngine,
    usage: Node,
    target: Decl,
    state: TypeCheckReferenceDeprecationState
): Bool {
    return CheckUsageOfDeprecatedWithTarget(
        diag,
        usage,
        target,
        deprecatedContext: state.deprecatedContext,
        strictDeprecatedContext: state.strictDeprecatedContext)
}

private func CheckUsageOfDeprecatedParameters(
    diag: BasicDiagnosticEngine,
    usage: Node,
    state: TypeCheckReferenceDeprecationState
): Unit {
    if (let None <- (usage as CallExpr)) {
        return
    }
    let callExpr = (usage as CallExpr).getOrThrow()
    if (let None <- callExpr.resolvedFunction) {
        return
    }
    let funcDecl = callExpr.resolvedFunction.getOrThrow()
    if (let None <- funcDecl.funcBody) {
        return
    }
    let funcBody = funcDecl.funcBody.getOrThrow()
    if (funcBody.paramLists.isEmpty()) {
        return
    }
    if (let None <- callExpr.desugarArgs) {
        return
    }
    let args = callExpr.desugarArgs.getOrThrow()
    for (paramList in funcBody.paramLists) {
        let params = paramList.params
        if (params.size != args.size) {
            continue
        }
        for (idx in 0..args.size) {
            let param = params[idx]
            if (!param.HasAnno(AstAnnotationKind.DEPRECATED)) { continue }
            let arg = args[idx].getOrThrow()
            if (!arg.TestAnyAttr(Attribute.COMPILER_ADD)) {
                let _ = DiagnoseDeprecatedUsageImpl(diag, arg, param, state)
            }
        }
    }
}

private func TypeCheckReferenceCheckUsageOfDeprecatedSetter(
    diag: BasicDiagnosticEngine,
    assignExpr: AssignExpr,
    state: TypeCheckReferenceDeprecationState
): Unit {
    if (let None <- assignExpr.leftValue) {
        return
    }
    let leftValue = assignExpr.leftValue.getOrThrow()
    if (let None <- leftValue.GetTarget()) {
        return
    }
    let target = leftValue.GetTarget().getOrThrow()
    if (let None <- (target as PropDecl)) {
        return
    }
    let propDecl = (target as PropDecl).getOrThrow()
    if (!propDecl.isVar) {
        return
    }
    if (let Some(setter) <- GetUsableSetterForProperty(propDecl)) {
        if (setter.HasAnno(AstAnnotationKind.DEPRECATED)) {
            let _ = DiagnoseDeprecatedUsageImpl(
                diag,
                leftValue,
                setter,
                state,
                nameOfDiagnose: propDecl.identifier.Val())
        }
    }
}

private func TypeCheckReferenceEmitDeprecationOverrideDiagnostic(
    diag: BasicDiagnosticEngine,
    kind: BasicDiagKindRefactor,
    decl: Decl,
    declType!: String = "",
    name!: String = ""
): Unit {
    if (declType.isEmpty()) {
        let builder = DiagnoseRefactor(diag, kind, decl)
        builder.Emit()
    } else {
        let builder = DiagnoseRefactor(diag, kind, decl, arguments: [declType, name])
        builder.Emit()
    }
}

private func TypeCheckReferenceCheckOverridingOrRedefiningOfDeprecated(
    diag: BasicDiagnosticEngine,
    overridden: Decl,
    overriding: Decl,
    declType: String
): Unit {
    if (!overridden.HasAnno(AstAnnotationKind.DEPRECATED)) {
        return
    }
    let overriddenStrict = TypeCheckReferenceIsDeprecatedStrict(overridden)
    if (overriding.HasAnno(AstAnnotationKind.DEPRECATED)) {
        if (overriddenStrict && !TypeCheckReferenceIsDeprecatedStrict(overriding)) {
            TypeCheckReferenceEmitDeprecationOverrideDiagnostic(
                diag, BasicDiagKindRefactor.sema_deprecation_weakening, overriding)
        }
        return
    }
    let diagKind = if (overridden.TestAttr(Attribute.STATIC)) {
        if (overriddenStrict) {
            BasicDiagKindRefactor.sema_deprecation_redef_error
        } else {
            BasicDiagKindRefactor.sema_deprecation_redef_warning
        }
    } else {
        if (overriddenStrict) {
            BasicDiagKindRefactor.sema_deprecation_override_error
        } else {
            BasicDiagKindRefactor.sema_deprecation_override_warning
        }
    }
    let name = if (declType == "setter") { "set" } else { overriding.identifier.Val() }
    TypeCheckReferenceEmitDeprecationOverrideDiagnostic(diag, diagKind, overriding, declType: declType, name: name)
}

private func TypeCheckReferenceDeclHasFuncTy(funcDecl: FuncDecl): Bool {
    if (let Some(ty) <- funcDecl.GetTy()) {
        if (let Some(_) <- (ty as FuncTy)) {
            return true
        }
    }
    return false
}

private func TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecatedFunction(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    classDecl: ClassDecl,
    member: Decl
): Unit {
    if (let None <- (member as FuncDecl)) {
        return
    }
    let funcOverride = (member as FuncDecl).getOrThrow()
    if (funcOverride.TestAttr(Attribute.GENERIC)) {
        return
    }
    for (inheritedType in classDecl.inheritedTypes) {
        if (let Some(inheritedDecl) <- Ty.GetDeclPtrOfTy(inheritedType.GetTy())) {
            for (memberDecl in inheritedDecl.GetMemberDecls()) {
                if (let Some(baseFuncDecl) <- (memberDecl as FuncDecl)) {
                    if (TypeCheckReferenceDeclHasFuncTy(baseFuncDecl) &&
                        TypeCheckReferenceDeclHasFuncTy(funcOverride) &&
                        tm.IsFuncDeclSubType(funcOverride, baseFuncDecl)) {
                        TypeCheckReferenceCheckOverridingOrRedefiningOfDeprecated(
                            diag, baseFuncDecl, funcOverride, "function")
                    }
                }
            }
        }
    }
}

private func TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecatedProperty(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    classDecl: ClassDecl,
    member: Decl
): Unit {
    if (let None <- (member as PropDecl)) {
        return
    }
    let propOverride = (member as PropDecl).getOrThrow()
    let getterOverride = GetUsableGetterForProperty(propOverride)
    var setterOverride: Option<FuncDecl> = None
    if (propOverride.isVar) {
        setterOverride = GetUsableSetterForProperty(propOverride)
    }
    for (inheritedType in classDecl.inheritedTypes) {
        if (let Some(inheritedDecl) <- Ty.GetDeclPtrOfTy(inheritedType.GetTy())) {
            for (memberDecl in inheritedDecl.GetMemberDecls()) {
                if (let Some(basePropDecl) <- (memberDecl as PropDecl)) {
                    if (basePropDecl.TestAttr(Attribute.GENERIC)) {
                        return
                    }
                    if (let Some(baseGetter) <- GetUsableGetterForProperty(basePropDecl)) {
                        if (let Some(currentGetter) <- getterOverride) {
                            if (TypeCheckReferenceDeclHasFuncTy(currentGetter) &&
                                TypeCheckReferenceDeclHasFuncTy(baseGetter) &&
                                tm.IsFuncDeclSubType(currentGetter, baseGetter)) {
                                TypeCheckReferenceCheckOverridingOrRedefiningOfDeprecated(
                                    diag, basePropDecl, propOverride, "property")
                            }
                        }
                    }
                    if (basePropDecl.isVar) {
                        if (let Some(baseSetter) <- GetUsableSetterForProperty(basePropDecl)) {
                            if (let Some(currentSetter) <- setterOverride) {
                                if (TypeCheckReferenceDeclHasFuncTy(currentSetter) &&
                                    TypeCheckReferenceDeclHasFuncTy(baseSetter) &&
                                    tm.IsFuncDeclSubType(currentSetter, baseSetter)) {
                                    TypeCheckReferenceCheckOverridingOrRedefiningOfDeprecated(
                                        diag, baseSetter, currentSetter, "setter")
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private func TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecated(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    classDecl: ClassDecl
): Unit {
    if (let None <- classDecl.body) {
        return
    }
    let body = classDecl.body.getOrThrow()
    for (member in body.decls) {
        TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecatedFunction(diag, tm, classDecl, member)
        TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecatedProperty(diag, tm, classDecl, member)
    }
}

private func TypeCheckReferenceCheckDeprecationLevelOnInheritors(
    diag: BasicDiagnosticEngine,
    classLikeDecl: ClassLikeDecl
): Unit {
    let parentStrict = TypeCheckReferenceIsDeprecatedStrict(classLikeDecl)
    for (subDecl in classLikeDecl.subDecls) {
        if (subDecl.HasAnno(AstAnnotationKind.DEPRECATED)) {
            if (parentStrict && !TypeCheckReferenceIsDeprecatedStrict(subDecl)) {
                TypeCheckReferenceEmitDeprecationOverrideDiagnostic(
                    diag, BasicDiagKindRefactor.sema_deprecation_weakening, subDecl)
            }
        } else {
            let diagKind = if (parentStrict) {
                BasicDiagKindRefactor.sema_deprecation_override_error
            } else {
                BasicDiagKindRefactor.sema_deprecation_override_warning
            }
            TypeCheckReferenceEmitDeprecationOverrideDiagnostic(
                diag,
                diagKind,
                subDecl,
                declType: DeclKindToString(subDecl),
                name: subDecl.identifier.Val())
        }
    }
}

private func TypeCheckReferenceCheckTargetForDeprecatedUsage(
    diag: BasicDiagnosticEngine,
    usage: Node,
    state: TypeCheckReferenceDeprecationState
): Unit {
    if (let Some(target) <- usage.GetTarget()) {
        if (let Some(usageDecl) <- (usage as Decl)) {
            if (SameDecl(usageDecl, target)) {
                return
            }
        }
        let _ = CheckUsageOfDeprecatedWithTargetImpl(diag, usage, target, state)
    }
}

public func TypeCheckReferenceCheckUsageOfDeprecated(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    root: Node,
    context!: Option<ASTContext> = None,
    checkSafety!: Bool = false
): Unit {
    let state = TypeCheckReferenceDeprecationState()
    let walker = Walker(root, visitPre: { usage: Node =>
        if (usage.astKind == ASTKind.ENUM_PATTERN) {
            return VisitAction.SKIP_CHILDREN
        }
        if (let Some(decl) <- (usage as Decl)) {
            if (decl.TestAttr(Attribute.FROM_COMMON_PART)) {
                return VisitAction.SKIP_CHILDREN
            }
            TypeCheckReferenceEnterDeprecatedContext(decl, usage, state)
            if (let Some(classDecl) <- (decl as ClassDecl)) {
                TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecated(diag, tm, classDecl)
            }
            if (decl.HasAnno(AstAnnotationKind.DEPRECATED)) {
                if (let Some(classLikeDecl) <- (decl as ClassLikeDecl)) {
                    TypeCheckReferenceCheckDeprecationLevelOnInheritors(diag, classLikeDecl)
                }
            }
            return VisitAction.WALK_CHILDREN
        }
        CheckArkTSWriteOnlyUsage(usage, diag)
        if (let Some(callExpr) <- (usage as CallExpr)) {
            CheckUsageOfDeprecatedParameters(diag, callExpr, state)
        } else if (let Some(te) <- (usage as TryExpr)) {
            for (resource in te.resourceSpec) {
                if (!Ty.IsTyCorrect(resource.GetTy()) || resource.curFile.isNone()) { continue }
                for (name in ["isClosed", "close"]) {
                    let methods = ResourceMethods(tm, context, resource, name)
                    if (methods.isEmpty()) {
                        let signature = if (name == "close") { "func close(): Unit" } else { "func isClosed(): Bool" }
                        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_inaccessible_resource_member,
                            resource, arguments: [signature, resource.identifier.Val()]).Emit()
                        break
                    }
                    if (checkSafety && !te.TestAttr(Attribute.UNSAFE) &&
                        methods.any({ fd => fd.TestAttr(Attribute.UNSAFE) || IsExternalForeign(fd) })) {
                        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_unsafe_function_invoke_failed, resource).Emit()
                    }
                    if (let Some(method) <- SelectResourceMethod(tm, methods)) {
                        let _ = DiagnoseDeprecatedUsageImpl(diag, resource, method, state)
                    }
                }
            }
        } else if (let Some(assignExpr) <- (usage as AssignExpr)) {
            TypeCheckReferenceCheckUsageOfDeprecatedSetter(diag, assignExpr, state)
        }
        TypeCheckReferenceCheckTargetForDeprecatedUsage(diag, usage, state)
        return VisitAction.WALK_CHILDREN
    }, visitPost: { usage: Node =>
        TypeCheckReferenceExitDeprecatedContext(usage, state)
        return VisitAction.KEEP_DECISION
    })
    let _ = walker.Walk()
}

// Upstream a51ced71, src/Sema/TypeCheckExpr.cpp:43-46.
public func IsDeclaredFuncOrProp(decl: Decl): Bool {
    return decl.IsFuncOrProp() && !decl.TestAttr(Attribute.OBJ_C_EXPORT_MOVED_MEMBER_PROXY)
}
