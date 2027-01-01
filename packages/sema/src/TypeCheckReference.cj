package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

public func IsInCFunc(ctx: ASTContext, refExpr: RefExpr): Bool {
    var symbolOpt = ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, refExpr.scopeName)
    while (let Some(symbol) <- symbolOpt) {
        if (symbol.scopeName.isEmpty()) {
            return false
        }
        if (let Some(node) <- symbol.node) {
            if (let Some(lambdaExpr) <- (node as LambdaExpr)) {
                if (let Some(lambdaTy) <- lambdaExpr.GetTy()) {
                    if (Ty.IsTyCorrect(lambdaTy) && lambdaTy.IsCFunc()) {
                        return true
                    }
                }
            }
        }
        symbolOpt = ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, symbol.scopeName)
    }
    return false
}

public func CheckInvalidRefInCFunc(
    ctx: ASTContext,
    refExpr: RefExpr,
    target: Decl,
    diag: BasicDiagnosticEngine
): Unit {
    if (target.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR)) {
        return
    }
    let isNonStaticMember = !target.TestAttr(Attribute.STATIC) &&
        (target.TestAnyAttr(Attribute.IN_CLASSLIKE, Attribute.IN_STRUCT, Attribute.IN_ENUM) ||
        target.TestAttr(Attribute.IN_EXTEND))
    if (isNonStaticMember && IsInCFunc(ctx, refExpr)) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cfunc_cannot_capture_this, refExpr, arguments: ["this"]).Emit()
    }
}

public func CheckInvalidRefInCFunc(
    ctx: ASTContext,
    refExpr: RefExpr,
    diag: BasicDiagnosticEngine
): Unit {
    if (!IsInCFunc(ctx, refExpr)) {
        return
    }
    if (refExpr.isThis) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cfunc_cannot_capture_this, refExpr, arguments: ["this"]).Emit()
    } else if (refExpr.isSuper) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cfunc_cannot_capture_this, refExpr, arguments: ["super"]).Emit()
    }
}

public func TypeCheckReferenceCheckLegalityIsSkip(node: Node): Bool {
    if (node.astKind == ASTKind.PRIMARY_CTOR_DECL || node.astKind == ASTKind.ANNOTATION) {
        return true
    }
    if (node.astKind == ASTKind.FUNC_DECL || node.astKind == ASTKind.PROP_DECL) {
        return node.TestAttr(Attribute.FROM_COMMON_PART)
    }
    if (node.astKind == ASTKind.FUNC_ARG) {
        return node.TestAttr(Attribute.HAS_INITIAL)
    }
    return false
}

private func CheckLegalityOfReferenceForNameReferenceExpr(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    nameRef: NameReferenceExpr
): Unit {
    if (!LocalModeEnabled(impl) && (let Some(decl) <- nameRef.GetTarget()) && IsDisabledLocalAPI(decl)) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_local_api_disabled, nameRef,
            arguments: [decl.identifier.Val()]).Emit()
    }
    if (nameRef.HasNonEmptyInstantiationTypes()) {
        let _ = impl.CheckInstTypeCompleteness(ctx, nameRef)
    }
    if (let Some(refExpr) <- (nameRef as RefExpr)) {
        if (refExpr.isThis) {
            let _ = CheckUsageOfThis(diag, ctx, refExpr)
        } else if (refExpr.isSuper) {
            let _ = CheckUsageOfSuper(diag, ctx, refExpr)
        } else {
            let _ = TypeCheckReferenceCheckAccessLegalityOfRefExpr(diag, tm, impl, ctx, refExpr)
        }
    }
}

// C++ src/Sema/TypeCheckAccess.cpp:199-231.
private func CheckIllegalMemberHelper(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    reportThis: Bool,
    errorStr: String,
    nre: NameReferenceExpr
): Unit {
    let target = nre.GetTarget() ?? return ()
    let targetOuter = target.outerDecl ?? return ()
    let isMemberDecl = target.astKind == ASTKind.VAR_DECL || target.astKind == ASTKind.PROP_DECL ||
        target.astKind == ASTKind.FUNC_DECL
    let isInstanceMember = isMemberDecl && targetOuter.IsNominalDecl() &&
        !target.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR, Attribute.STATIC)
    if (!isInstanceMember) {
        return
    }
    if (let None <- ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, nre.scopeName)) {
        return
    }
    if (let None <- ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, target.scopeName)) {
        return
    }
    let exprStruct = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, nre.scopeName).getOrThrow()
    let declStruct = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, target.scopeName).getOrThrow()
    let inSameDecl = SameSymbol(exprStruct, declStruct)
    var identifier = ""
    var pos = nre.GetBegin()
    if (nre.astKind == ASTKind.REF_EXPR) {
        identifier = (nre as RefExpr).getOrThrow().ref.identifier.Val()
    } else {
        let memberAccess = (nre as MemberAccess).getOrThrow()
        identifier = memberAccess.field.Val()
        pos = memberAccess.GetFieldPos()
    }
    if (inSameDecl && reportThis) {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super, pos, arguments: [identifier, errorStr]).Emit()
    } else if (!inSameDecl) {
        let exprStructTy = exprStruct.node.getOrThrow().GetTy().getOrThrow()
        if (tm.IsSubtype(exprStructTy, exprStructTy)) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super, pos, arguments: [identifier, errorStr]).Emit()
        }
    }
}

// C++ src/Sema/TypeCheckAccess.cpp:169-197.
private func CheckIllegalMemberWalker(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    node: Node,
    reportThis: Bool,
    errorStr: String
): Unit {
    let walker = Walker(node, visitPre: { current: Node =>
        if (let Some(refExpr) <- (current as RefExpr)) {
            if (reportThis && refExpr.isThis && refExpr.isAlone) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super, refExpr, arguments: [refExpr.ref.identifier.Val(), errorStr]).Emit()
            }
            CheckIllegalMemberHelper(diag, tm, ctx, reportThis, errorStr, refExpr)
            return VisitAction.WALK_CHILDREN
        }
        if (let Some(memberAccess) <- (current as MemberAccess)) {
            if (let Some(refExpr) <- GetThisOrSuper(memberAccess.baseExpr)) {
                if ((refExpr.isThis && reportThis) || refExpr.isSuper) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super, memberAccess, arguments: [refExpr.ref.identifier.Val(), errorStr]).Emit()
                } else {
                    CheckIllegalMemberHelper(diag, tm, ctx, reportThis, errorStr, memberAccess)
                }
                return VisitAction.SKIP_CHILDREN
            }
            // Descend into the receiver chain so nested accesses such as this.a.b are checked as well.
            return VisitAction.WALK_CHILDREN
        }
        return VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

// C++ src/Sema/TypeCheckAccess.cpp:144-167.
private func CheckMemberAccessInCtorParamOrCtorArg(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    fd: FuncDecl
): Unit {
    let funcBody = fd.funcBody ?? return ()
    for (paramList in funcBody.paramLists) {
        for (param in paramList.params) {
            if (let Some(assignment) <- param.assignment) {
                CheckIllegalMemberWalker(
                    diag, tm, ctx, assignment, true, "default parameter value of the constructor")
            }
        }
    }
    let hasConstructorCall = match (fd.constructorCall) {
        case ConstructorCall.NONE => false
        case ConstructorCall.OTHER_INIT => true
        case ConstructorCall.SUPER => true
    }
    if (hasConstructorCall && !funcBody.body.getOrThrow().body.isEmpty()) {
        let body = funcBody.body.getOrThrow()
        if (let Some(callExpr) <- (body.body[0] as CallExpr)) {
            if (let None <- callExpr.baseFunc) {
                return
            }
            if (let None <- (callExpr.baseFunc.getOrThrow() as RefExpr)) {
                return
            }
            let refExpr = (callExpr.baseFunc.getOrThrow() as RefExpr).getOrThrow()
            if (!refExpr.isThis && !refExpr.isSuper) {
                return
            }
            for (arg in callExpr.args) {
                CheckIllegalMemberWalker(diag, tm, ctx, arg, refExpr.isThis, "arguments of constructor call")
            }
        }
    }
}

private func TypeCheckReferenceCheckLegalityForExpr(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    walkerID: UInt32,
    expr: Expr
): VisitAction {
    if (let Some(desugarExpr) <- expr.desugarExpr) {
        TypeCheckReferenceCheckLegalityOfReferenceInternal(diag, tm, impl, ctx, desugarExpr, walkerID)
        return VisitAction.SKIP_CHILDREN
    }
    if (let Some(nameRef) <- (expr as NameReferenceExpr)) {
        CheckLegalityOfReferenceForNameReferenceExpr(diag, tm, impl, ctx, nameRef)
        return VisitAction.WALK_CHILDREN
    }
    if (let Some(assignExpr) <- (expr as AssignExpr)) {
        if (let Some(leftValue) <- assignExpr.leftValue) {
            CheckMutationInStruct(diag, ctx, leftValue)
        }
    } else if (let Some(incOrDecExpr) <- (expr as IncOrDecExpr)) {
        if (let Some(targetExpr) <- incOrDecExpr.expr) {
            CheckMutationInStruct(diag, ctx, targetExpr)
        }
    }
    return VisitAction.WALK_CHILDREN
}

private func TypeCheckReferenceCheckLegalityOfReferenceInternal(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    root: Node,
    walkerID: UInt32
): Unit {
    let walker = Walker(root, walkerID, visitPre: { current: Node =>
        if (TypeCheckReferenceCheckLegalityIsSkip(current)) {
            return VisitAction.SKIP_CHILDREN
        }
        if (current.astKind == ASTKind.VAR_DECL) {
            ctx.currentCheckingNodes.add(current)
        }
        // A callee is not a standalone name reference. Some calls are created after collecting, e.g. the right operand
        // of a pipeline expression `x |> f` becomes the callee of `f(x)`.
        if (let Some(callExpr) <- (current as CallExpr)) {
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                SetIsNotAlone(baseFunc)
            }
        }
        // C++ src/Sema/TypeCheckReference.cpp:819-823.
        if (let Some(lambdaExpr) <- (current as LambdaExpr)) {
            if (lambdaExpr.GetTy().getOrThrow().IsCFunc()) {
                if (let Some(outerDecl) <- GetCurInheritableDecl(ctx, lambdaExpr.scopeName)) {
                    DesugarStaticRefCall2MemberAccessInCFuncLam(tm, lambdaExpr, outerDecl.GetTy().getOrThrow())
                }
            }
        }
        if (let Some(expr) <- (current as Expr)) {
            return TypeCheckReferenceCheckLegalityForExpr(diag, tm, impl, ctx, walkerID, expr)
        }
        if (let Some(funcArg) <- (current as FuncArg)) {
            if (funcArg.withInout) {
                if (let Some(argExpr) <- funcArg.expr) {
                    CheckMutationInStruct(diag, ctx, argExpr)
                }
            }
        } else if (let Some(funcDecl) <- (current as FuncDecl)) {
            if (IsInstanceConstructor(funcDecl)) {
                CheckMemberAccessInCtorParamOrCtorArg(diag, tm, ctx, funcDecl)
            } else if ((funcDecl.TestAttr(Attribute.MUT) || funcDecl.isSetter) && impl.CheckIfUseInout(funcDecl)) {
                funcDecl.EnableAttr(Attribute.RECEIVER_INOUT)
            }
        } else if (let Some(inheritable) <- (current as InheritableDecl)) {
            impl.CheckInheritedTypeArgs(ctx, inheritable)
        }
        return VisitAction.WALK_CHILDREN
    }, visitPost: { current: Node =>
        if (current.astKind == ASTKind.VAR_DECL && !ctx.currentCheckingNodes.isEmpty()) {
            ctx.currentCheckingNodes.remove(at: ctx.currentCheckingNodes.size - 1)
        }
        if (let Some(memberAccess) <- (current as MemberAccess)) {
            let _ = TypeCheckReferenceCheckAccessLegalityOfMemberAccess(diag, tm, impl, ctx, memberAccess)
        }
        return VisitAction.KEEP_DECISION
    })
    let _ = walker.Walk()
}

// C++ src/Sema/Desugar/DesugarInTypeCheck.cpp:690-726.
private func DesugarRef2MemberAccess(
    typeManager: TypeManager,
    target: Decl,
    field: RefExpr,
    curTopDeclTy: Ty
): Option<MemberAccess> {
    let targetOuterDecl = target.outerDecl.getOrThrow()
    let baseExpr = RefExpr()
    baseExpr.ref.identifier = targetOuterDecl.identifier
    let targetOuterDeclTys = Promotion(typeManager).Promote(curTopDeclTy, targetOuterDecl.GetTy().getOrThrow())
    if (targetOuterDeclTys.values.isEmpty()) {
        return None
    }
    baseExpr.SetTy(targetOuterDeclTys.values.iterator().next().getOrThrow())
    baseExpr.SetTarget(Some(targetOuterDecl))
    baseExpr.isAlone = false
    baseExpr.EnableAttr(Attribute.COMPILER_ADD)
    CopyBasicInfo(field, baseExpr)

    let baseFunc = MemberAccess()
    baseFunc.baseExpr = Some(baseExpr)
    baseFunc.field = field.ref.identifier
    baseFunc.SetTy(field.GetTy().getOrThrow())
    baseFunc.SetTarget(Some(target))
    baseFunc.EnableAttr(Attribute.COMPILER_ADD)
    baseFunc.leftAnglePos = field.leftAnglePos
    if (let Some(typeArguments) <- field.GetTypeArgumentsOrNone()) {
        for (typeArgument in typeArguments) {
            baseFunc.typeArguments.add(typeArgument)
        }
    }
    baseFunc.rightAnglePos = field.rightAnglePos
    if (let Some(instantiationTypes) <- field.GetInstantiationTypesOrNone()) {
        for (instTy in instantiationTypes) {
            baseFunc.instTys.add(instTy)
        }
    }
    field.ClearInstantiationTypes()
    baseFunc.matchedParentTy = field.matchedParentTy
    baseFunc.aliasTarget = field.aliasTarget
    baseFunc.isAlone = field.isAlone
    baseFunc.compilerAddedTyArgs = field.compilerAddedTyArgs
    CopyBasicInfo(field, baseFunc)
    AddCurFile(baseFunc, file: field.curFile)
    return Some(baseFunc)
}

// C++ src/Sema/Desugar/DesugarInTypeCheck.cpp:728-761.
private func DesugarStaticRefCall2MemberAccessInCFuncLam(
    typeManager: TypeManager,
    lambdaExpr: LambdaExpr,
    curTopDeclTy: Ty
): Unit {
    if (!lambdaExpr.GetTy().getOrThrow().IsCFunc()) {
        return
    }
    let _ = Walker(lambdaExpr, visitPre: { node: Node =>
        if (let Some(callExpr) <- (node as CallExpr)) {
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                if (baseFunc.astKind == ASTKind.REF_EXPR && (let None <- callExpr.desugarExpr)) {
                    let target = baseFunc.GetTarget()
                    var targetIsStaticInOpenDecl = false
                    if (let Some(targetDecl) <- target) {
                        if (targetDecl.TestAttr(Attribute.STATIC) && (let Some(outerDecl) <- targetDecl.outerDecl)) {
                            targetIsStaticInOpenDecl = outerDecl.IsOpen()
                        }
                    }
                    if (!targetIsStaticInOpenDecl) {
                        return VisitAction.WALK_CHILDREN
                    }
                    let refExpr = (baseFunc as RefExpr).getOrThrow()
                    let clonedCallExpr = (ASTCloner.Clone(callExpr) as CallExpr).getOrThrow()
                    if (let Some(desugaredBaseFunc) <- DesugarRef2MemberAccess(
                        typeManager, target.getOrThrow(), refExpr, curTopDeclTy)) {
                        clonedCallExpr.baseFunc = Some(desugaredBaseFunc)
                        callExpr.desugarExpr = Some(clonedCallExpr)
                    }
                }
            }
        } else if (let Some(refExpr) <- (node as RefExpr)) {
            if (refExpr.isAlone && (let None <- refExpr.desugarExpr)) {
                let target = refExpr.GetTarget()
                var targetIsStaticPropInOpenDecl = false
                if (let Some(targetDecl) <- target) {
                    if (targetDecl.astKind == ASTKind.PROP_DECL && targetDecl.TestAttr(Attribute.STATIC) &&
                        (let Some(outerDecl) <- targetDecl.outerDecl)) {
                        targetIsStaticPropInOpenDecl = outerDecl.IsOpen()
                    }
                }
                if (!targetIsStaticPropInOpenDecl) {
                    return VisitAction.WALK_CHILDREN
                }
                if (let Some(desugaredRef) <- DesugarRef2MemberAccess(
                    typeManager, target.getOrThrow(), refExpr, curTopDeclTy)) {
                    refExpr.desugarExpr = Some(desugaredRef)
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    }).Walk()
}

public func TypeCheckReferenceCheckLegalityOfReference(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    root: Node
): Unit {
    TypeCheckReferenceCheckLegalityOfReferenceInternal(diag, tm, impl, ctx, root, GetNextWalkerID())
}
