package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::sema.Interop.ApplyArkTSHasThisType
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::option.IsUnsafeBackend as OptionIsUnsafeBackend
import cjcj::sema.*
import cjcj::sema.FFI.*
import cjcj::utils.CJC_ASSERT

extend TypeChecker {
    private func CheckThisTypeOfFuncBody(fb: FuncBody): Bool {
        let retType = fb.retType.getOrThrow()
        var returnThis = retType.astKind == ASTKind.THIS_TYPE
        if (!returnThis) {
            if (let Some(refType) <- (retType as RefType)) {
                returnThis = refType.ref.identifier.Val() == "This"
            }
        }
        if (returnThis) {
            if (let Some(funcDecl) <- fb.funcDecl) {
                if (funcDecl.TestAttr(Attribute.STATIC)) {
                    return false
                }
            }
        }
        return true
    }

    // Pass the contextual mode only along value-producing edges. A condition, earlier statement
    // or nested function body never inherits the result slot of its enclosing expression.
    internal func SetExpectedResultMode(expr: Expr, mode: ASTMode): Unit {
        if (!localModeEnabled) { return }
        expr.expectedLocalMode = Some(mode)
        if (let Some(b) <- (expr as Block)) {
            if ((let Some(last) <- b.GetLastExprOrDecl()) && (let Some(value) <- (last as Expr))) {
                SetExpectedResultMode(value, mode)
            }
        } else if (let Some(p) <- (expr as ParenExpr)) {
            if (let Some(value) <- p.expr) { SetExpectedResultMode(value, mode) }
        } else if (let Some(region) <- (expr as ExclaveExpr)) {
            if (let Some(value) <- region.body) { SetExpectedResultMode(value, mode) }
        } else if (let Some(branch) <- (expr as IfExpr)) {
            if (let Some(value) <- branch.thenBody) { SetExpectedResultMode(value, mode) }
            if (let Some(value) <- branch.elseBody) { SetExpectedResultMode(value, mode) }
        } else if (let Some(m) <- (expr as MatchExpr)) {
            for (arm in m.matchCases) { if (let Some(value) <- arm.exprOrDecls) { SetExpectedResultMode(value, mode) } }
            for (arm in m.matchCaseOthers) { if (let Some(value) <- arm.exprOrDecls) { SetExpectedResultMode(value, mode) } }
        } else if (let Some(t) <- (expr as TryExpr)) {
            if (let Some(value) <- t.tryBlock) { SetExpectedResultMode(value, mode) }
            for (value in t.catchBlocks) { SetExpectedResultMode(value, mode) }
        }
    }

    internal func ExpectedReturnMode(body: FuncBody, retType: Type): ASTMode {
        if ((let Some(fd) <- body.funcDecl) && fd.isGetter && (let Some(pd) <- fd.propDecl)) {
            return PropertyMode(pd)
        }
        return retType.modal.map({ m => m.local }) ?? retType.resolvedMode
    }

    internal func CheckBodyRetType(ctx: ASTContext, fb: FuncBody): Bool {
        let retType = fb.retType.getOrThrow()
        let retTy = retType.GetTy().getOrThrow()
        if (let None <- fb.body) {
            if (retTy.HasQuestTy()) {
                retType.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            return true
        }
        let body = fb.body.getOrThrow()
        if (retTy.IsQuest()) {
            let ret = Synthesize(ctx, SynPos.NONE, body)
            if ((let None <- fb.funcDecl) && !Ty.IsTyCorrect(ret)) {
                retType.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            retType.SetTy(CalcFuncRetTyFromBody(fb))
            var isWellTyped = Ty.IsTyCorrect(retType.GetTy())
            if (retType.GetTy().getOrThrow().HasQuestTy()) {
                isWellTyped = false
                retType.SetTy(TypeManager.GetInvalidTy())
                if (!CanSkipDiag(fb)) {
                    if (let Some(diagValue) <- impl.diag) {
                        DiagUnableToInferReturnType(diagValue, fb)
                    }
                }
            }
            if (isWellTyped) {
                if (CheckReturnThisInFuncBody(fb)) {
                    ReplaceFuncRetTyWithThis(fb, retType.GetTy().getOrThrow())
                } else if (let Some(classThisTy) <- (retType.GetTy().getOrThrow() as ClassThisTy)) {
                    retType.SetTy(classThisTy.declPtr.getOrThrow().GetTy().getOrThrow())
                }
            }
            return isWellTyped
        } else {
            var isWellTyped = true
            if (retTy.IsUnit()) {
                isWellTyped = Ty.IsTyCorrect(Synthesize(ctx, SynPos.UNUSED, body))
            } else {
                SetExpectedResultMode(body, ExpectedReturnMode(fb, retType))
                isWellTyped = Check(ctx, retTy, body)
                if (!isWellTyped && body.body.isEmpty()) {
                    if (let Some(diagValue2) <- impl.diag) {
                        DiagMismatchedTypes(diagValue2, body, retType, because: "return type")
                    }
                }
                if (isWellTyped && (retType.GetTy().getOrThrow() as ClassThisTy).isSome()) {
                    var node = body.body[body.body.size - 1]
                    while (true) {
                        if (let Some(expr) <- (node as Expr)) {
                            if (let Some(desugarExpr) <- expr.desugarExpr) {
                                node = desugarExpr
                                continue
                            }
                        }
                        break
                    }
                    let kind = node.astKind
                    if (kind != ASTKind.CALL_EXPR && kind != ASTKind.MEMBER_ACCESS && kind != ASTKind.REF_EXPR &&
                        kind != ASTKind.RETURN_EXPR && kind != ASTKind.PAREN_EXPR) {
                        body.SetTy(impl.typeManager.GetThisRealTy(body.GetTy().getOrThrow()))
                    }
                    if (!CheckReturnThisInFuncBody(fb) && !retType.GetTy().getOrThrow().IsNothing()) {
                        if (let Some(diagValue3) <- impl.diag) {
                            DiagMismatchedTypes(diagValue3, body, retType, because: "return type")
                        }
                        isWellTyped = false
                    }
                }
            }
            return isWellTyped
        }
    }

    private func ReplaceFuncRetTyWithThis(fb: FuncBody, ty: Ty): Unit {
        if (let Some(classTy) <- (ty as ClassTy)) {
            let refType = RefType()
            refType.curFile = fb.curFile
            if (let Some(classDecl) <- classTy.decl) {
                refType.ref.target = Some(classDecl)
            }
            refType.ref.identifier = SrcIdentifier("This")
            refType.SetTy(impl.typeManager.GetClassThisTy(classTy.declPtr.getOrThrow(), classTy.typeArgs.toArray()))
            refType.EnableAttr(Attribute.COMPILER_ADD)
            if (let Some(oldRetType) <- fb.retType) {
                AddToFileTrash(fb.curFile.getOrThrow(), oldRetType)
            }
            fb.retType = Some(refType)
        }
    }

    internal func IsCurrentWorkDecl(decl: Decl): Bool {
        return currentWorkDecl.map({ root => root == decl }) ?? false
    }

    private func CheckedBodyParamTys(body: FuncBody): ArrayList<Ty> {
        if (let Some(decl) <- body.funcDecl) {
            if (IsCurrentWorkDecl(decl)) { return GetFuncBodyParamTys(body, typeManager: Some(impl.typeManager)) }
        }
        return GetFuncBodyParamTys(body)
    }

    private func SetCheckedFunctionTy(decl: FuncDecl, ty: Ty): Unit {
        if (IsCurrentWorkDecl(decl)) {
            // Callers in other workers read the signature seeded by PreCheck.
            if (decl.GetTy().map({ expected => expected == ty }) ?? false) { return }
            throw DeferBodyToSerialException()
        }
        decl.SetTy(ty)
    }

    internal func CheckFuncBody(ctx: ASTContext, fb: FuncBody): Bool {
        if (let Some(retType) <- fb.retType) {
            let _ = SynthesizeNode(ctx, SynPos.NONE, retType)
        } else {
            AddRetTypeNode(fb)
        }

        if (let Some(funcDecl) <- fb.funcDecl) {
            if (funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
                CheckCtorFuncBody(ctx, fb)
                return true
            }
        }

        if (!CheckThisTypeOfFuncBody(fb)) {
            if (let Some(diagValue) <- impl.diag) {
                let retType2 = fb.retType.getOrThrow()
                diagValue.DiagnoseRefactor(BasicDiagKindRefactor.sema_invalid_position_of_this_type, retType2.begin, retType2.end).Emit()
            }
        }
        let paramTys = ArrayList<Ty>()
        if (!CheckNormalFuncBody(ctx, fb, paramTys)) {
            return false
        }
        return true
    }

    // Mirrors C++ TypeCheckDecl.cpp:65-96 TypeCheckerImpl::CheckFuncDecl.
    internal func CheckFuncDecl(ctx: ASTContext, fd: FuncDecl): Unit {
        let body = fd.funcBody.getOrThrow()
        if (fd.TestAttr(Attribute.IS_CHECK_VISITED)) {
            return
        }
        if (IsCurrentWorkDecl(fd)) {
            bodyRootStarted = true
        } else {
            fd.EnableAttr(Attribute.IS_CHECK_VISITED)
        }
        let redefModifier = FindModifier(fd, TokenKind.REDEF)
        let staticModifier = FindModifier(fd, TokenKind.STATIC)
        if ((let Some(redef) <- redefModifier) && (let None <- staticModifier) &&
            (let None <- fd.propDecl)) {
            if (let Some(diagValue) <- impl.diag) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_redef_modify_static_func, redef, arguments: ["function"]).Emit()
            }
        }

        SetFunctionBodyOwner(fd, body)
        if (!Ty.IsTyCorrect(fd.GetTy())) {
            let _ = PrepareFuncBodySignature(ctx, body)
        }
        let _ = SynthesizeFuncBody(ctx, body)
        if (Ty.IsTyCorrect(fd.GetTy()) && fd.GetTy().getOrThrow().HasQuestTy()) {
            let funcTy = (fd.GetTy().getOrThrow() as FuncTy).getOrThrow()
            fd.SetTy(impl.typeManager.GetFunctionTy(
                funcTy.paramTys.toArray(), TypeManager.GetInvalidTy()))
        }
        if (fd.TestAttr(Attribute.MAIN_ENTRY)) {
            CheckEntryFunc(fd)
        } else if (fd.TestAttr(Attribute.OPERATOR)) {
            if (let Some(diagValue2) <- impl.diag) {
                let _ = TypeCheckDeclCheckOperatorOverloadFunc(diagValue2, fd)
            }
        }
    }

    internal func PrepareParallelConstructor(fd: FuncDecl): Unit {
        let body = fd.funcBody.getOrThrow()
        if (body.retType.isNone()) {
            // PreCheck sets the constructor's FuncTy without creating its AST return node.
            let ty = (fd.GetTy().getOrThrow() as FuncTy).getOrThrow()
            AddRetTypeNode(body)
            let retNode = body.retType.getOrThrow()
            retNode.SetTy(ty.retTy)
            if (ty.retMode != ASTMode.NOT) { retNode.resolvedMode = ty.retMode }
        }
    }

    internal func AddRetTypeNode(fb: FuncBody): Unit {
        if (let None <- fb.retType) {
            fb.retType = Some(RefType())
        }
        let retType = fb.retType.getOrThrow()
        retType.EnableAttr(Attribute.COMPILER_ADD)
        retType.SetTy(TypeManager.GetQuestTy())
        retType.EnableAttr(Attribute.IS_CHECK_VISITED)
    }

    private func CheckNormalFuncBody(ctx: ASTContext, fb: FuncBody, paramTys: ArrayList<Ty>): Bool {
        if (fb.paramLists.isEmpty()) {
            return false
        }
        CheckFuncParamList(ctx, fb.paramLists[0])
        paramTys.clear()
        let funcBodyParamTys = CheckedBodyParamTys(fb)
        for (paramTy in funcBodyParamTys) {
            paramTys.add(paramTy)
        }

        let isCFFIBackend = OptionIsUnsafeBackend(GlobalOptions().backend)
        var isCFunc = fb.TestAttr(Attribute.C)
        if (!isCFunc) {
            if (let Some(funcDecl) <- fb.funcDecl) {
                isCFunc = IsExternalForeign(funcDecl) && isCFFIBackend
            }
        }
        var hasVariableLenArg = fb.paramLists[0].hasVariableLenArg
        if (let Some(funcDecl2) <- fb.funcDecl) {
            hasVariableLenArg = funcDecl2.hasVariableLenArg || hasVariableLenArg
        }
        let cfg = FuncTyConfig()
        cfg.ReadModes(fb)
        cfg.isC = isCFunc
        cfg.hasVariableLenArg = hasVariableLenArg
        let retType = fb.retType.getOrThrow()
        if (!Ty.IsTyCorrect(retType.GetTy())) {
            if (!fb.TestAttr(Attribute.IS_CHECK_VISITED)) {
                fb.EnableAttr(Attribute.IS_CHECK_VISITED)
                if (let Some(body) <- fb.body) {
                    let _ = SynthesizeNode(ctx, SynPos.NONE, body)
                }
            }
            fb.SetTy(impl.typeManager.GetFunctionTy(paramTys.toArray(), retType.GetTy().getOrThrow(), cfg: cfg))
            return false
        }

        var funcTy = impl.typeManager.GetFunctionTy(paramTys.toArray(), retType.GetTy().getOrThrow(), cfg: cfg)
        if (let Some(funcDecl3) <- fb.funcDecl) {
            SetCheckedFunctionTy(funcDecl3, funcTy)
        }
        fb.SetTy(funcTy)

        // An explicit, fully resolved signature is unchanged by checking
        // the block. Foreign functions and inferred returns stay serial.
        if (bodyPlan.isSome() && SchedulePreparedBlock(ctx, fb)) { return true }
        if (!CheckBodyRetType(ctx, fb)) {
            fb.SetTy(impl.typeManager.GetFunctionTy(
                paramTys.toArray(), fb.retType.getOrThrow().GetTy().getOrThrow(), cfg: cfg))
            return false
        }

        if (isCFFIBackend) {
            UnsafeCheck(fb)
        }

        funcTy = impl.typeManager.GetFunctionTy(
            paramTys.toArray(), fb.retType.getOrThrow().GetTy().getOrThrow(), cfg: cfg)
        if (let Some(funcDecl4) <- fb.funcDecl) {
            SetCheckedFunctionTy(funcDecl4, funcTy)
        }
        fb.SetTy(funcTy)
        return true
    }

    private func CheckReturnThisInFuncBody(fb: FuncBody): Bool {
        let checkExprType = Box<(Expr) -> Bool>({ _: Expr => false })
        checkExprType.value = { expr: Expr =>
            var curExpr = expr
            while (let Some(desugarExpr) <- curExpr.desugarExpr) {
                curExpr = desugarExpr
            }
            if (let Some(refExpr) <- (curExpr as RefExpr)) {
                return refExpr.isThis
            } else if (let Some(callExpr) <- (curExpr as CallExpr)) {
                if (let Some(resolvedFunction) <- callExpr.resolvedFunction) {
                    var isMemberCall = false
                    if (let Some(baseFunc) <- callExpr.baseFunc) {
                        isMemberCall = (baseFunc as RefExpr).isSome()
                        if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
                            if (let Some(baseExpr) <- memberAccess.baseExpr) {
                                isMemberCall = IsThisOrSuper(baseExpr)
                            }
                        }
                    }
                    return isMemberCall && IsFuncReturnThisType(resolvedFunction)
                }
            } else if (let Some(parenExpr) <- (curExpr as ParenExpr)) {
                return checkExprType.value(parenExpr.expr.getOrThrow())
            }

            let returnThis = Box<Bool>(false)
            let walker = Walker(curExpr, visitPre: { node: Node =>
                if (node.astKind != ASTKind.RETURN_EXPR) {
                    return VisitAction.WALK_CHILDREN
                }
                let returnExpr = (node as ReturnExpr).getOrThrow()
                returnThis.value = checkExprType.value(returnExpr.expr.getOrThrow())
                VisitAction.SKIP_CHILDREN
            })
            let _ = walker.Walk()
            return returnThis.value
        }
        if (let Some(body) <- fb.body) {
            if (!body.body.isEmpty()) {
                let lastNode = body.body[body.body.size - 1]
                if (let Some(lastExpr) <- (lastNode as Expr)) {
                    var expr = lastExpr
                    while (let Some(desugarExpr) <- expr.desugarExpr) {
                        expr = desugarExpr
                    }
                    if (let Some(parentClassLike) <- fb.parentClassLike) {
                        return checkExprType.value(expr) && (parentClassLike as ClassDecl).isSome()
                    }
                }
            }
        }
        return false
    }

    private func CheckCtorFuncBody(ctx: ASTContext, fb: FuncBody): Unit {
        let funcDecl = fb.funcDecl.getOrThrow()
        var ctorTy: Ty = TypeManager.GetInvalidTy()
        if (funcDecl.TestAttr(Attribute.STATIC)) {
            ctorTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        } else {
            if (let Some(parentStruct) <- fb.parentStruct) {
                ctorTy = parentStruct.GetTy() ?? TypeManager.GetInvalidTy()
            }
            if (let Some(parentClassLike2) <- fb.parentClassLike) {
                ctorTy = parentClassLike2.GetTy() ?? TypeManager.GetInvalidTy()
            }
        }
        if (!Ty.IsTyCorrect(ctorTy) || fb.paramLists.isEmpty()) {
            return
        }
        CheckFuncParamList(ctx, fb.paramLists[0])
        let paramTys = CheckedBodyParamTys(fb)
        let funcTy = impl.typeManager.GetFunctionTy(paramTys.toArray(), ctorTy, cfg: FunctionTyConfigForFuncBody(fb))
        fb.SetTy(funcTy)
        SetCheckedFunctionTy(funcDecl, funcTy)
        fb.retType.getOrThrow().SetTy(ctorTy)
        let _ = match (fb.body) {
            case Some(body) => SynthesizeBlock(ctx, SynPos.UNUSED, body)
            case None => TypeManager.GetInvalidTy()
        }
    }

    private func UnsafeCheck(fb: FuncBody): Unit {
        if (let Some(funcDecl) <- fb.funcDecl) {
            if (RequiresCSignatureCheck(funcDecl)) {
                CJC_ASSERT(!fb.paramLists.isEmpty())
                if (let Some(diagValue) <- impl.diag) {
                    for (param in fb.paramLists[0].params) {
                        CheckCFuncParam(param, diagValue)
                    }
                    let retType = fb.retType.getOrThrow()
                    if (!Ty.IsTyCorrect(retType.GetTy())) {
                        return
                    }
                    let retTy = retType.GetTy().getOrThrow()
                    if (!Ty.IsMetCType(retTy)) {
                        let builder = diagValue.DiagnoseRefactor(
                            BasicDiagKindRefactor.sema_invalid_cfunc_return_type,
                            GetFuncBodyRange(fb, retType))
                        builder.AddNote("return type is " + retTy.String())
                        builder.Emit()
                    } else if ((retTy as VArrayTy).isSome()) {
                        let builder = diagValue.DiagnoseRefactor(
                            BasicDiagKindRefactor.sema_varray_in_cfunc,
                            GetFuncBodyRange(fb, retType))
                        builder.Emit()
                    }
                }
            }
        }
    }

    private func CheckFuncParamList(ctx: ASTContext, fpl: FuncParamList): Unit {
        let paramTys = ArrayList<Ty>()
        if (fpl.params.isEmpty()) {
            fpl.SetTy(impl.typeManager.GetTupleTy(paramTys.toArray()))
            return
        }
        for (param in fpl.params) {
            if (!Ty.IsTyCorrect(SynthesizeNode(ctx, SynPos.NONE, param))) {
                paramTys.add(TypeManager.GetInvalidTy())
                continue
            }
            let paramTy = param.GetTy() ?? TypeManager.GetInvalidTy()
            paramTys.add(paramTy)
            if (let Some(assignment) <- param.assignment) {
                var curExpr = assignment
                while (let Some(desugarExpr) <- curExpr.desugarExpr) {
                    curExpr = desugarExpr
                }
                let _ = Check(ctx, paramTy, curExpr)
                if (Ty.IsTyCorrect(curExpr.GetTy())) {
                    assignment.SetTy(curExpr.GetTy().getOrThrow())
                }
            }
        }
        fpl.SetTy(impl.typeManager.GetTupleTy(paramTys.toArray()))
    }

    private func IsCurrentWorkDeclForParam(param: FuncParam): Bool {
        if (let Some(root) <- currentWorkDecl) {
            let lists = root.funcBody.getOrThrow().paramLists
            if (!lists.isEmpty()) {
                for (rootParam in lists[0].params) {
                    if (rootParam == param) { return true }
                }
            }
        }
        return false
    }

    internal func SynthesizeFuncParam(ctx: ASTContext, fp: FuncParam): Ty {
        if (let Some(typeNode) <- fp.typeNode) {
            SynthesizeTypeNode(ctx, Some(typeNode))
            if (!Ty.IsTyCorrect(typeNode.GetTy())) {
                if (let Some(assignment) <- fp.assignment) {
                    let _ = Synthesize(ctx, assignment)
                }
                if (IsCurrentWorkDeclForParam(fp)) { throw DeferBodyToSerialException() }
                fp.SetTy(TypeManager.GetInvalidTy())
                return TypeManager.GetInvalidTy()
            }
            let paramTy = typeNode.GetTy().getOrThrow()
            if (!(fp.GetTy().map({ current => current.objectId == paramTy.objectId }) ?? false)) {
                if (IsCurrentWorkDeclForParam(fp)) { throw DeferBodyToSerialException() }
                fp.SetTy(paramTy)
            }
        } else if (!Ty.IsTyCorrect(fp.GetTy())) {
            fp.SetTy(TypeManager.GetInvalidTy())
            return TypeManager.GetInvalidTy()
        }

        if (let Some(assignment) <- fp.assignment) {
            let targetTy = fp.GetTy() ?? TypeManager.GetInvalidTy()
            if (let Some(typeNode) <- fp.typeNode) {
                SetExpectedResultMode(assignment, typeNode.modal.map({ m => m.local }) ?? typeNode.resolvedMode)
            }
            if (!Check(ctx, targetTy, assignment)) {
                fp.SetTy(TypeManager.GetInvalidTy())
                return TypeManager.GetInvalidTy()
            }
        }
        if (let Some(desugarDecl) <- fp.desugarDecl) {
            let _ = SynthesizeDecl(ctx, desugarDecl)
        }
        return fp.GetTy() ?? TypeManager.GetInvalidTy()
    }

    internal func ChkFuncParam(ctx: ASTContext, target: Ty, fp: FuncParam): Bool {
        if (let Some(fpTy) <- fp.GetTy()) {
            if (Ptr<Ty>(fpTy) == Ptr<Ty>(target)) {
                return true
            }
        }
        if (let Some(typeNode) <- fp.typeNode) {
            let _ = SynthesizeNode(ctx, SynPos.NONE, typeNode)
            if (!Ty.IsTyCorrect(typeNode.GetTy())) {
                return false
            }
            fp.SetTy(typeNode.GetTy().getOrThrow())
            if (!impl.typeManager.IsSubtype(target, typeNode.GetTy().getOrThrow())) {
                if (let Some(diagValue) <- impl.diag) {
                    DiagMismatchedTypes(diagValue, fp, target)
                }
                return false
            }
            if (let Some(assignment) <- fp.assignment) {
                SetExpectedResultMode(assignment, typeNode.modal.map({ m => m.local }) ?? typeNode.resolvedMode)
                if (!Check(ctx, fp.GetTy().getOrThrow(), assignment)) {
                    return false
                }
                if (let Some(desugarDecl) <- fp.desugarDecl) {
                    let _ = SynthesizeNode(ctx, SynPos.NONE, desugarDecl)
                }
            }
        } else {
            fp.SetTy(target)
        }
        return true
    }

    internal func SynthesizeFuncBody(ctx: ASTContext, fb: FuncBody): Ty {
        if ((fb.funcDecl).isSome()) {
            let previousFuncBody = currentFuncBody
            currentFuncBody = Some(fb)
            let _ = CheckFuncBody(ctx, fb)
            ApplyArkTSHasThisType(fb.funcDecl.getOrThrow(), impl.diag.getOrThrow())
            currentFuncBody = previousFuncBody
            return fb.GetTy() ?? TypeManager.GetInvalidTy()
        }
        let retType = EnsureRetType(ctx, fb)
        SynthesizeFuncParams(ctx, fb)
        let paramTys = GetFuncBodyParamTys(fb)
        var retTy = SignatureReturnTy(fb, retType)
        if (let Some(body) <- fb.body) {
            let previousFuncBody = currentFuncBody
            currentFuncBody = Some(fb)
            if (retTy.IsQuest()) {
                let bodyTy = SynthesizeBlock(ctx, body)
                if ((let None <- fb.funcDecl) && !Ty.IsTyCorrect(bodyTy)) {
                    retType.SetTy(TypeManager.GetInvalidTy())
                    retTy = TypeManager.GetInvalidTy()
                } else {
                    let inferredRetTy = CalcFuncRetTyFromBody(fb)
                    retType.SetTy(inferredRetTy)
                    retTy = inferredRetTy
                }
            } else if (retTy.IsUnit()) {
                let _ = SynthesizeBlock(ctx, body)
            } else if (IsConstructorBody(fb)) {
                let _ = SynthesizeBlock(ctx, body)
            } else {
                let _ = CheckBlock(ctx, retTy, body)
            }
            currentFuncBody = previousFuncBody
        }
        let funcTy = impl.typeManager.GetFunctionTy(paramTys.toArray(), retTy, cfg: FunctionTyConfigForFuncBody(fb))
        fb.SetTy(funcTy)
        if (let Some(funcDecl) <- fb.funcDecl) {
            funcDecl.SetTy(funcTy)
        }
        return funcTy
    }

    private func CalcFuncRetTyFromBody(fb: FuncBody): Ty {
        let body = fb.body ?? return TypeManager.GetInvalidTy()
        if (body.body.isEmpty()) {
            return TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        }

        let lastNode = body.body[body.body.size - 1]
        let bodyTy = if (lastNode.IsDecl()) {
            TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        } else {
            lastNode.GetTy() ?? TypeManager.GetInvalidTy()
        }
        var retTy = bodyTy
        let retTys = TySet()
        let walker = Walker(body, visitPre: { node: Node =>
            if (node.astKind == ASTKind.FUNC_DECL || node.astKind == ASTKind.LAMBDA_EXPR) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(returnExpr) <- (node as ReturnExpr)) {
                if (let Some(expr) <- returnExpr.expr) {
                    if (Ty.IsTyCorrect(expr.GetTy())) {
                        retTys.Add(expr.GetTy().getOrThrow())
                    }
                }
            }
            VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()

        let returnUnit = Ty.IsTyCorrect(fb.retType.getOrThrow().GetTy()) &&
            fb.retType.getOrThrow().GetTy().getOrThrow().IsUnit()
        if (returnUnit) {
            if (retTys.values.isEmpty()) {
                return fb.retType.getOrThrow().GetTy().getOrThrow()
            }
        } else {
            retTys.Add(bodyTy)
        }
        if (!Ty.IsTyCorrect(bodyTy)) {
            return TypeManager.GetInvalidTy()
        }
        let joinRes = JoinAsVisibleTy(impl.typeManager, retTys, curFile: fb.curFile)
        let (optErrs, joinedRet) = SetJoinedType(retTy, joinRes)
        retTy = joinedRet
        if (let Some(errMsg) <- optErrs) {
            if (let Some(diagValue) <- impl.diag) {
                let builder = DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_incompatible_func_body_and_return_type, lastNode)
                builder.AddNote(errMsg)
                builder.Emit()
            }
        }
        return retTy
    }

    internal func FunctionTyConfigForFuncBody(fb: FuncBody): FuncTyConfig {
        let cfg = FuncTyConfig()
        cfg.ReadModes(fb)
        let isCFFIBackend = OptionIsUnsafeBackend(GlobalOptions().backend)
        if (fb.TestAttr(Attribute.C)) {
            cfg.isC = true
        } else if (let Some(funcDecl) <- fb.funcDecl) {
            cfg.isC = IsExternalForeign(funcDecl) && isCFFIBackend
        }
        if (let Some(funcDecl) <- fb.funcDecl) {
            cfg.hasVariableLenArg = funcDecl.hasVariableLenArg
        }
        if (!cfg.hasVariableLenArg && !fb.paramLists.isEmpty()) {
            cfg.hasVariableLenArg = fb.paramLists[0].hasVariableLenArg
        }
        return cfg
    }

    private func SynthesizeFuncParams(ctx: ASTContext, fb: FuncBody): Unit {
        for (paramList in fb.paramLists) {
            for (param in paramList.params) {
                let _ = SynthesizeDecl(ctx, param)
            }
        }
    }
}
