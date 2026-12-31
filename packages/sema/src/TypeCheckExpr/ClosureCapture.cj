package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.sync.AtomicInt64
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.Diagnostic
import cjcj::sema.*
import cjcj::sema.LegalityOfUsage.*
import cjcj::utils.{TaskQueue, TaskResult}

// C++ src/Sema/TypeCheckExpr.cpp:22-30.
// A nested function or lambda in a finalizer must not extend the lifetime of a captured field.
private func IsFieldCapturedOutside(decl: Decl, curFuncBody: FuncBody, finalizer: FuncDecl): Bool {
    let directUse = curFuncBody.funcDecl.map({ current => current == finalizer }) ?? false
    return decl.astKind == ASTKind.VAR_DECL && !directUse
}

private func IsLocalDeclOutOfFuncBody(decl: Decl, curFuncBody: FuncBody): Bool {
    if (let Some(outerDecl) <- decl.outerDecl) {
        if (outerDecl.IsNominalDecl()) {
            return false
        }
    }
    return decl.scopeLevel > 0 && decl.scopeLevel < curFuncBody.scopeLevel
}

extend TypeChecker {
    internal func MarkDeclCaptured(decl: Decl): Unit {
        if (let Some((ownedFile, deferred)) <- deferredCaptureMarks) {
            if ((let Some(declFile) <- decl.curFile) && refEq(declFile, ownedFile)) {
                decl.EnableAttr(Attribute.IS_CAPTURE)
            } else {
                deferred.add(decl)
            }
            return
        }
        decl.EnableAttr(Attribute.IS_CAPTURE)
    }

    internal func IsDeclMarkedCaptured(decl: Decl): Bool {
        if (decl.TestAttr(Attribute.IS_CAPTURE)) { return true }
        if (let Some((_, deferred)) <- deferredCaptureMarks) {
            for (d in deferred) {
                if (refEq(d, decl)) { return true }
            }
        }
        return false
    }

    // C++ src/Sema/TypeCheckExpr.cpp:98-134.
    public func SetCaptureKind(ctx: ASTContext, nre: NameReferenceExpr, curFuncBody: FuncBody): Unit {
        let decl = nre.GetTarget().getOrThrow()
        let targetFuncBody = GetCurFuncBody(ctx, decl.scopeName)
        let isLocal = !decl.TestAttr(Attribute.GLOBAL) && decl.outerDecl.isNone()
        if (targetFuncBody.isSome() || isLocal) {
            if ((let Some(target) <- targetFuncBody) && target == curFuncBody) {
                return
            }
            if (let Some(varDecl) <- (decl as VarDecl)) {
                MarkDeclCaptured(varDecl)
                if (varDecl.isVar) {
                    curFuncBody.AddCapturedVar(nre)
                    curFuncBody.captureKind = CaptureKind.CAPTURE_VAR
                }
            } else if (let Some(funcDecl) <- (decl as FuncDecl)) {
                MarkDeclCaptured(funcDecl)
            }
            return
        }
        if (IsLocalDeclOutOfFuncBody(decl, curFuncBody)) {
            if (let Some(varDecl2) <- (decl as VarDecl)) {
                if (varDecl2.isVar) {
                    curFuncBody.captureKind = CaptureKind.CAPTURE_VAR
                }
                if (!varDecl2.TestAttr(Attribute.GLOBAL) && !IsDeclMarkedCaptured(varDecl2) &&
                    varDecl2.outerDecl.isNone()) {
                    MarkDeclCaptured(varDecl2)
                }
            } else if (let Some(funcDecl2) <- (decl as FuncDecl)) {
                if (!funcDecl2.TestAttr(Attribute.GLOBAL) && funcDecl2.outerDecl.isNone()) {
                    MarkDeclCaptured(funcDecl2)
                }
            }
        }
    }

    // C++ src/Sema/TypeCheckExpr.cpp:136-141.
    public func CanTargetOfRefBeCaptured(ctx: ASTContext, nre: NameReferenceExpr, decl: Decl,
        curFuncBody: FuncBody): Unit {
        CanTargetOfRefBeCapturedCaseNominalDecl(ctx, nre, decl, curFuncBody)
        CanTargetOfRefBeCapturedCaseMutFunc(ctx, nre, decl, curFuncBody)
    }

    // Whether a member of `memberOwner` is inherited by `owner`, so that using it implicitly uses `this`.
    private func IsInheritedMember(owner: Decl, memberOwner: Decl): Bool {
        if (memberOwner.astKind != ASTKind.CLASS_DECL &&
            !(owner.astKind == ASTKind.STRUCT_DECL && memberOwner.astKind == ASTKind.INTERFACE_DECL)) {
            return false
        }
        if (!Ty.IsTyCorrect(owner.GetTy()) || !Ty.IsTyCorrect(memberOwner.GetTy())) {
            return false
        }
        if (impl.typeManager.IsSubtype(owner.GetTy().getOrThrow(), memberOwner.GetTy().getOrThrow())) {
            return true
        }
        // A member of a generic declaration can be inherited through a concrete instantiation.
        if (let Some(inheritable) <- (owner as InheritableDecl)) {
            return inheritable.GetAllSuperDecls().any({ superDecl => superDecl == memberOwner })
        }
        return false
    }

    // C++ src/Sema/TypeCheckExpr.cpp:143-168.
    public func CanTargetOfRefBeCapturedCaseNominalDecl(ctx: ASTContext, nre: NameReferenceExpr, decl: Decl,
        curFuncBody: FuncBody): Unit {
        let funcSource = match (ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, nre.scopeName)) {
            case Some(value) => value
            case None => return
        }
        let funcDecl = (funcSource.node.getOrThrow() as FuncDecl).getOrThrow()
        if (GetCurFuncBody(ctx, decl.scopeName).isSome()) {
            return
        }
        if ((let Some(currentFuncDecl) <- curFuncBody.funcDecl) &&
            currentFuncDecl.TestAttr(Attribute.CONSTRUCTOR)) {
            return
        }
        if (decl.TestAttr(Attribute.CONSTRUCTOR) || decl.TestAttr(Attribute.STATIC) ||
            !funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
            return
        }
        let funcOuter = funcDecl.outerDecl.getOrThrow()
        let inStruct = funcOuter.astKind == ASTKind.STRUCT_DECL || decl.TestAttr(Attribute.IN_STRUCT)
        let needCheck = inStruct ||
            (funcOuter.astKind == ASTKind.CLASS_DECL &&
                (funcOuter.TestAttr(Attribute.ABSTRACT) || funcOuter.TestAttr(Attribute.OPEN)))
        if (needCheck && (let Some(declOuter) <- decl.outerDecl) &&
            (funcOuter == declOuter || IsInheritedMember(funcOuter, declOuter))) {
            if (let Some(diagValue) <- impl.diag) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_illegal_capture_this, nre, arguments: [if (inStruct) {
                        "struct"
                    } else {
                        "inheritable class"
                    }]).Emit()
            }
        }
    }

    // C++ src/Sema/TypeCheckExpr.cpp:170-191.
    public func CanTargetOfRefBeCapturedCaseMutFunc(ctx: ASTContext, nre: NameReferenceExpr, decl: Decl,
        curFuncBody: FuncBody): Unit {
        if (let Some(funcSource) <- ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, nre.scopeName)) {
            if ((let Some(node) <- funcSource.node) && (let Some(funcDecl) <- (node as FuncDecl))) {
                // An unqualified instance member uses `this` even when its implementation comes from an interface.
                let implicitReceiver = nre.astKind == ASTKind.REF_EXPR && decl.IsFuncOrProp() &&
                    IsInstanceMember(decl) && !IsClassOrEnumConstructor(decl)
                let structField = decl.astKind == ASTKind.VAR_DECL && decl.TestAttr(Attribute.IN_STRUCT)
                if ((structField || implicitReceiver) && IsNestedInMutFunc(curFuncBody, funcDecl)) {
                    if (let Some(diagValue) <- impl.diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_capture_this_or_instance_field_in_func, nre, arguments: [decl.identifier.Val(),
                                "mutable function '" + funcDecl.identifier.Val() + "'"]).Emit()
                    }
                }
                if (funcDecl.IsFinalizer() &&
                    (decl.TestAttr(Attribute.IN_CLASSLIKE) || decl.TestAttr(Attribute.IN_EXTEND)) &&
                    !decl.TestAttr(Attribute.CONSTRUCTOR) &&
                    (IsDeclaredFuncOrProp(decl) || IsFieldCapturedOutside(decl, curFuncBody, funcDecl)) &&
                    !decl.TestAttr(Attribute.STATIC)) {
                    if (let Some(diagValue2) <- impl.diag) {
                        DiagnoseRefactor(diagValue2, BasicDiagKindRefactor.sema_capture_this_or_instance_field_in_func, nre, arguments: [decl.identifier.Val(), "finalizer"]).Emit()
                    }
                }
            }
        }
    }

    // C++ src/Sema/TypeCheckExpr.cpp:233-253.
    public func MarkAndCheckRefExprVarCaptureStatus(ctx: ASTContext, nre: NameReferenceExpr): Unit {
        let target = match (nre.GetTarget()) {
            case Some(value) => value
            case None => return
        }
        if (target.IsTypeDecl()) {
            return
        }
        let curFuncBody = match (GetCurFuncBody(ctx, nre.scopeName)) {
            case Some(value) => value
            case None => return
        }
        if (!target.TestAttr(Attribute.STATIC) && !target.TestAttr(Attribute.GLOBAL)) {
            CanTargetOfRefBeCaptured(ctx, nre, target, curFuncBody)
            SetCaptureKind(ctx, nre, curFuncBody)
        }
        if (let Some(refExpr) <- (nre as RefExpr)) {
            CheckWarningOfCaptureVariable(ctx, refExpr)
        }
    }

    // C++ src/Sema/TypeCheckExpr.cpp:367-387.
    public func CheckWarningOfCaptureVariable(ctx: ASTContext, re: RefExpr): Unit {
        let target = match (re.GetTarget()) {
            case Some(value) => value
            case None => return
        }
        if (let None <- (target as VarDecl)) {
            return
        }
        if (let Some(_) <- (target as FuncParam)) {
            return
        }
        var funcSymbol = ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, re.scopeName)
        while ((let Some(currentFuncSymbol) <- funcSymbol) && currentFuncSymbol.scopeLevel > target.scopeLevel) {
            let separator = currentFuncSymbol.scopeName.indexOf(CHILD_SCOPE_SEPARATOR) ?? -1
            let funcScope = if (separator >= 0) {
                currentFuncSymbol.scopeName[0..separator]
            } else {
                currentFuncSymbol.scopeName
            }
            for (decl in ctx.GetDeclsByName(Names(target.identifier.Val(), funcScope))) {
                if ((let None <- (decl as VarDecl)) || decl.identifier != target.identifier) {
                    continue
                }
                if (let Some(diagValue) <- impl.diag) {
                    let sm = diagValue.GetSourceManager()
                    let targetPath = sm.GetSource(target.begin.fileID).path
                    let declPath = sm.GetSource(decl.begin.fileID).path
                    let targetLoc = "${targetPath}:${target.begin.line}:${target.begin.column}"
                    let declLoc = "${declPath}:${decl.begin.line}:${decl.begin.column}"
                    DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_capture_has_shadow_variable, re,
                        arguments: [target.identifier.Val(), targetLoc, declLoc]).Emit()
                }
                return
            }
            funcSymbol = ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, currentFuncSymbol.scopeName)
        }
    }

    // C++ src/Sema/TypeChecker.cpp:1666-1696.
    public func IsCapturedInCFuncLambda(ctx: ASTContext, re: RefExpr): Bool {
        let target = match (re.GetTarget()) {
            case Some(value) => value
            case None => return false
        }
        if (target.fullPackageName != ctx.fullPackageName) {
            return false
        }
        let funcBody = match (GetCurFuncBody(ctx, re.scopeName)) {
            case Some(value) => value
            case None => return false
        }
        let targetFuncBody = match (GetCurFuncBody(ctx, target.scopeName)) {
            case Some(value) => value
            case None => return false
        }
        if (funcBody == targetFuncBody || target.TestAttr(Attribute.GLOBAL)) {
            return false
        }
        if ((let Some(funcBodyTy) <- funcBody.GetTy()) &&
            (let Some(funcTy) <- (funcBodyTy as FuncTy)) && funcTy.isC) {
            return true
        }
        if (target.astKind != ASTKind.VAR_DECL && target.astKind != ASTKind.FUNC_PARAM &&
            target.astKind != ASTKind.FUNC_DECL) {
            return false
        }
        var outerFuncBody = GetCurFuncBody(ctx, GetParentScopeName(funcBody.scopeName))
        while (let Some(outer) <- outerFuncBody) {
            if (outer == targetFuncBody) {
                return false
            }
            if ((let Some(outerTy) <- outer.GetTy()) &&
                (let Some(outerFuncTy) <- (outerTy as FuncTy)) && outerFuncTy.isC) {
                return true
            }
            outerFuncBody = GetCurFuncBody(ctx, GetParentScopeName(outer.scopeName))
        }
        return false
    }

    // C++ src/Sema/TypeChecker.cpp:1698-1719.
    public func CheckLegalUseOfClosure(expr: Expr, kind: BasicDiagKindRefactor, lambdaSource: LambdaSource): Unit {
        if (expr.TestAttr(Attribute.IS_BROKEN)) {
            return
        }
        if (let Some(lambdaExpr) <- (expr as LambdaExpr)) {
            if (let Some(funcBody) <- lambdaExpr.funcBody) {
                if (let CaptureKind.CAPTURE_VAR <- funcBody.captureKind) {
                    if (let Some(diagValue) <- impl.diag) {
                        DiagUseClosureCaptureVarAlone(diagValue, expr, lambdaSource)
                    }
                } else if (let CaptureKind.TRANSITIVE_CAPTURE <- funcBody.captureKind) {
                    if (let Some(diagValue2) <- impl.diag) {
                        DiagnoseRefactor(diagValue2, kind, expr,
                            arguments: ["lambda", "transitively", "lambda"]).Emit()
                    }
                }
            }
        }
        if (let Some(refExpr) <- (expr as RefExpr)) {
            if ((let Some(target) <- refExpr.GetTarget()) && (let Some(funcDecl) <- (target as FuncDecl))) {
                let funcBody2 = funcDecl.funcBody.getOrThrow()
                if (let CaptureKind.CAPTURE_VAR <- funcBody2.captureKind) {
                    if (let Some(diagValue3) <- impl.diag) {
                        DiagUseClosureCaptureVarAlone(diagValue3, expr, lambdaSource)
                    }
                } else if (let CaptureKind.TRANSITIVE_CAPTURE <- funcBody2.captureKind) {
                    if (let Some(diagValue4) <- impl.diag) {
                        DiagnoseRefactor(diagValue4, kind, expr, arguments: [funcDecl.identifier.Val(), "transitively",
                                funcDecl.identifier.Val()]).Emit()
                    }
                }
            }
        }
    }

    // C++ src/Sema/TypeChecker.cpp:1721-1753.
    public func CheckLegalUseOfClosure(ctx: ASTContext, node: Node, lambdaSource: LambdaSource): Unit {
        if (let Some(varDecl) <- (node as VarDecl)) {
            if (let Some(initializer) <- varDecl.initializer) {
                CheckLegalUseOfClosure(initializer, BasicDiagKindRefactor.sema_func_capture_var_cannot_assign, lambdaSource)
            }
        } else if (let Some(returnExpr) <- (node as ReturnExpr)) {
            if (let Some(expr) <- returnExpr.expr) {
                CheckLegalUseOfClosure(expr, BasicDiagKindRefactor.sema_func_capture_var_cannot_return, lambdaSource)
            }
        } else if (let Some(callExpr) <- (node as CallExpr)) {
            if ((let Some(baseExpr) <- callExpr.baseFunc) && (let Some(baseRef) <- (baseExpr as RefExpr)) &&
                IsCapturedInCFuncLambda(ctx, baseRef)) {
                if (let Some(diagValue) <- impl.diag) {
                    DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_cfunc_cannot_capture_var, baseRef, arguments: [baseRef.ref.identifier.Val()]).Emit()
                }
            }
            for (arg in callExpr.args) {
                if (let Some(argExpr) <- arg.expr) {
                    CheckLegalUseOfClosure(argExpr, BasicDiagKindRefactor.sema_func_capture_var_cannot_param, lambdaSource)
                }
            }
        } else if (let Some(refExpr) <- (node as RefExpr)) {
            if (!refExpr.isBaseFunc) {
                CheckLegalUseOfClosure(refExpr, BasicDiagKindRefactor.sema_func_capture_var_cannot_expr, lambdaSource)
                if ((let Some(target) <- refExpr.GetTarget()) && (let Some(varDecl2) <- (target as VarDecl)) &&
                    IsCapturedCStructOfClosure(varDecl2)) {
                    if (let Some(diagValue2) <- impl.diag) {
                        DiagnoseRefactor(diagValue2, BasicDiagKindRefactor.sema_func_capture_var_not_ctype, refExpr).Emit()
                    }
                }
                if (IsCapturedInCFuncLambda(ctx, refExpr)) {
                    if (let Some(diagValue3) <- impl.diag) {
                        DiagnoseRefactor(diagValue3, BasicDiagKindRefactor.sema_cfunc_cannot_capture_var, refExpr, arguments: [refExpr.ref.identifier.Val()]).Emit()
                    }
                }
            }
        } else if (let Some(lambdaExpr) <- (node as LambdaExpr)) {
            if (!lambdaExpr.isBaseFunc) {
                CheckLegalUseOfClosure(lambdaExpr, BasicDiagKindRefactor.sema_func_capture_var_cannot_expr, lambdaSource)
            }
        }
    }

    // C++ src/Sema/TypeChecker.cpp:1755-1758.
    public func IsCapturedCStructOfClosure(decl: VarDecl): Bool {
        if (!IsDeclMarkedCaptured(decl)) {
            return false
        }
        if (let Some(declTy) <- decl.GetTy()) {
            return Ty.IsCTypeConstraint(declTy)
        }
        return false
    }

    internal func PostTypeCheckDiagJobs(): Int64 {
        let jobs = impl.ci.map({ ci =>
            if (ci.globalOptions.codegenDebugMode) { 1 } else { Int64(ci.globalOptions.GetJobs()) }
        }) ?? 1
        if (jobs <= 1) { return 1 }
        if (let Some(diag) <- impl.diag) {
            if (!diag.GetEnableDiagnose() || diag.IsCheckRangeErrorCodeRatherICE()) { return 1 }
            return jobs
        }
        return 1
    }

    private func CheckClosuresSingleRoot(ctx: ASTContext, node: Node): Unit {
        let postFuncBodies = ArrayList<FuncBody>()
        let hasAnyCapturedFunc = [false]
        let markCaptureWalker = Walker(node, visitPre: { current: Node =>
            if (let Some(memberAccess) <- (current as MemberAccess)) {
                if ((let Some(baseExpr) <- memberAccess.baseExpr) && IsThisOrSuper(baseExpr)) {
                    MarkAndCheckRefExprVarCaptureStatus(ctx, memberAccess)
                }
            } else if (let Some(refExpr) <- (current as RefExpr)) {
                MarkAndCheckRefExprVarCaptureStatus(ctx, refExpr)
            }
            VisitAction.WALK_CHILDREN
        }, visitPost: { current: Node =>
            if (let Some(funcBody) <- (current as FuncBody)) {
                postFuncBodies.add(funcBody)
                match (funcBody.captureKind) {
                    case CaptureKind.NO_CAPTURE => ()
                    case _ => hasAnyCapturedFunc[0] = true
                }
            }
            VisitAction.WALK_CHILDREN
        })
        markCaptureWalker.Walk()

        if (hasAnyCapturedFunc[0]) {
            for (funcBody in postFuncBodies) {
                SetFuncBodyCaptureKind(funcBody)
            }
        }

        let asLambdaSource = { current: Node =>
            if (current.astKind == ASTKind.SPAWN_EXPR) {
                LambdaSource.SPAWN
            } else if (current.astKind == ASTKind.TRY_EXPR) {
                LambdaSource.TRY_HANDLE
            } else {
                LambdaSource.USER
            }
        }
        let lambdaSourceStack = ArrayList<LambdaSource>()
        lambdaSourceStack.add(asLambdaSource(node))
        let diagnoseWalker = Walker(node, visitPre: { current: Node =>
            CheckLegalUseOfClosure(ctx, current, lambdaSourceStack[lambdaSourceStack.size - 1])
            lambdaSourceStack.add(asLambdaSource(current))
            VisitAction.WALK_CHILDREN
        }, visitPost: { _: Node =>
            lambdaSourceStack.remove(at: lambdaSourceStack.size - 1)
            VisitAction.WALK_CHILDREN
        })
        diagnoseWalker.Walk()
    }

    // C++ src/Sema/LegalityOfUsage/LegalityOfUsage.cpp:202-259.
    public func CheckClosures(ctx: ASTContext, node: Node): Unit {
        let jobs = PostTypeCheckDiagJobs()
        if (jobs > 1 && (let Some(pkg) <- (node as Package)) && pkg.files.size > 1 &&
            (let Some(diag) <- impl.diag) && impl.typeManager.CanForkForBody()) {
            let capped = if (jobs > 16) { 16 } else { jobs }
            let width = if (pkg.files.size < capped) { pkg.files.size } else { capped }
            let nextFile = AtomicInt64(0)
            let outputs = Array<Option<(Array<Diagnostic>, ArrayList<Decl>, (TypeManager) -> Unit, Option<Exception>)>>(
                pkg.files.size, repeat: None)
            let queue = TaskQueue(width)
            let results = ArrayList<TaskResult<Unit>>(width)
            for (ordinal in 0..width) {
                results.add(queue.AddTask<Unit>({ =>
                    let workerCtx = ctx.ForkForBodyOverlay()
                    let workerTm = impl.typeManager.ForkForBodyLight(UInt64(ordinal))
                    try {
                        while (true) {
                            let idx = nextFile.fetchAdd(1)
                            if (idx >= pkg.files.size) { break }
                            let file = pkg.files[idx]
                            let workerDiag = diag.ForkForBody()
                            let deferredMarks = ArrayList<Decl>(0)
                            let worker = TypeChecker(this, workerTm, workerDiag)
                            worker.deferredCaptureMarks = Some((file, deferredMarks))
                            var failure: Option<Exception> = None
                            try {
                                worker.CheckClosuresSingleRoot(workerCtx, file)
                            } catch (e: Exception) {
                                failure = Some(e)
                            }
                            outputs[idx] = Some((workerDiag.TakeBodyEmissions(), deferredMarks,
                                workerTm.TakeBodyUsage(), failure))
                            workerCtx.searcher.TrimCacheIfLarge(limit: 256)
                            workerTm.TrimWorkerCachesIfLarge()
                        }
                    } finally {
                        workerTm.ReleaseWorkerCaches()
                        workerCtx.searcher.InvalidateCache()
                    }
                }))
            }
            queue.RunAndWaitForAllTasksCompleted()
            for (result in results) { result.get() }
            for (entry in outputs) {
                if (let Some((batch, deferredMarks, typeUsage, failure)) <- entry) {
                    typeUsage(impl.typeManager)
                    for (decl in deferredMarks) { decl.EnableAttr(Attribute.IS_CAPTURE) }
                    for (d in batch) { diag.HandleDiagnostic(d) }
                    if (let Some(e) <- failure) { throw e }
                }
            }
            return
        }
        CheckClosuresSingleRoot(ctx, node)
    }
}
