package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagSeverity
import cjcj::basic.Diagnostic
import cjcj::sema.*
import cjcj::sema.Desugar.*
import cjcj::utils.CJC_ASSERT

private func DiagCannotAssignToSubscript(diag: BasicDiagnosticEngine,
    se: SubscriptExpr, rightValue: Expr): Unit {
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cannot_assign_to_subscript, se)
    let receiverTy = se.baseExpr.flatMap({ expr => expr.GetTy() })
    CJC_ASSERT(Ty.IsTyCorrect(receiverTy))
    let baseTy = receiverTy.getOrThrow()
    if (baseTy.IsExtendable()) {
        let indexParams = StringBuilder()
        for (idx in 0..se.indexExprs.size) {
            let ty = se.indexExprs[idx].GetTy()
            CJC_ASSERT(Ty.IsTyCorrect(ty))
            indexParams.append("index${idx}: ${ty.getOrThrow().String()}, ")
        }
        builder.AddNote("you may want to implement 'operator func[](${indexParams.toString()}" +
            "value!: ${rightValue.GetTy().getOrThrow().String()})' for type '" +
            "${baseTy.String()}'")
    }
    builder.Emit()
}

private func MaySubscriptAssignOnlyBeOverload(baseExpr: Expr): Bool {
    let ty = baseExpr.GetTy() ?? return false
    return Ty.IsTyCorrect(ty) && !ty.IsBuiltin() && !ty.IsRange() && !ty.IsTuple()
}

private func IsAssignableSubScriptExpr(se: SubscriptExpr, isCompound: Bool,
    diags: Array<Diagnostic>, diag: BasicDiagnosticEngine): Bool {
    let isOperatorOverload = se.desugarExpr.isSome()
    if (isOperatorOverload) {
        RecoverToSubscriptExpr(se)
    }
    if (se.isTupleAccess) {
        for (diagnostic in diags) {
            diag.Diagnose(diagnostic).Emit()
        }
        DiagInvalidAssign(diag, se, "tuple element")
        return false
    }
    CJC_ASSERT(se.baseExpr.isSome() && !se.indexExprs.isEmpty())
    let diagKind = if (isCompound) {
        BasicDiagKindRefactor.sema_subscript_get_set_not_supported
    } else {
        BasicDiagKindRefactor.sema_subscript_set_not_supported
    }
    let indexTy = TypeManager.GetNonNullTy(se.indexExprs[0].GetTy() ?? TypeManager.GetInvalidTy())
    let baseTy = TypeManager.GetNonNullTy(se.baseExpr.getOrThrow().GetTy() ?? TypeManager.GetInvalidTy())
    if ((!baseTy.IsArray() && (let None <- (baseTy as VArrayTy))) ||
        (isOperatorOverload && !indexTy.IsInteger())) {
        for (diagnostic2 in diags) {
            diag.Diagnose(diagnostic2).Emit()
        }
        DiagnoseRefactor(diag, diagKind, se, arguments: [baseTy.String(), indexTy.String()]).Emit()
        return false
    }
    return true
}

func IsAssignable(e: Expr, isCompound: Bool,
    diags: Array<Diagnostic>, diag: BasicDiagnosticEngine): Bool {
    if (let Some(leftRef) <- (e as RefExpr)) {
        if (let Some(target) <- leftRef.ref.target) {
            if (target.astKind == ASTKind.FUNC_DECL) {
                for (diagnostic in diags) {
                    diag.Diagnose(diagnostic).Emit()
                }
                let targetName = if (target.TestAttr(Attribute.MACRO_FUNC)) {
                    "macro"
                } else if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                    "enum constructor"
                } else {
                    "func"
                }
                DiagInvalidAssign(diag, e, targetName)
                return false
            }
        }
        if (leftRef.isThis && leftRef.isAlone) {
            for (diagnostic2 in diags) {
                diag.Diagnose(diagnostic2).Emit()
            }
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_assignment_to_this_expr, e).Emit()
            return false
        }
    } else if (let Some(memberAccess) <- (e as MemberAccess)) {
        if (let Some(memberTarget) <- memberAccess.target) {
            if (memberTarget.astKind == ASTKind.FUNC_DECL) {
                for (diagnostic3 in diags) {
                    diag.Diagnose(diagnostic3).Emit()
                }
                let memberTargetName = if (memberTarget.TestAttr(Attribute.MACRO_FUNC)) {
                    "macro"
                } else if (memberTarget.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                    "enum constructor"
                } else {
                    "func"
                }
                DiagInvalidAssign(diag, e, memberTargetName)
                return false
            }
        }
        let isVArraySize = if ((let Some(arrayBase) <- memberAccess.baseExpr) &&
            (let Some(arrayTy) <- arrayBase.GetTy()) && (let Some(sizeExpr) <- memberAccess.desugarExpr)) {
            Ty.IsTyCorrect(arrayTy) && (arrayTy is VArrayTy) && sizeExpr.astKind == ASTKind.LIT_CONST_EXPR
        } else {
            false
        }
        if (isVArraySize) {
            for (diagnostic4 in diags) {
                diag.Diagnose(diagnostic4).Emit()
            }
            DiagCannotAssignToImmutable(diag, memberAccess, memberAccess)
            return false
        }
    } else if (let Some(subscriptExpr) <- (e as SubscriptExpr)) {
        if (!IsAssignableSubScriptExpr(subscriptExpr, isCompound, diags, diag)) {
            return false
        }
    }
    return true
}

private func DiagnoseForSubscriptAssignExpr(typeManager: TypeManager, _: ASTContext,
    ae: AssignExpr, se: SubscriptExpr, diags: Array<Diagnostic>, synthesizer: (SynPos, Expr) -> Ty,
    diag: BasicDiagnosticEngine): Unit {
    CJC_ASSERT(ae.leftValue.isSome())
    CJC_ASSERT(ae.rightExpr.isSome())
    let baseTarget = se.baseExpr.getOrThrow().GetTarget()
    var hasError = false
    for (diagnostic in diags) {
        if (diagnostic.diagSeverity == DiagSeverity.DS_ERROR) {
            hasError = true
        }
    }
    if (!hasError || (baseTarget.map({ target => target.astKind == ASTKind.VAR_DECL }) ?? true)) {
        var areChildrenValid = true
        for (indexExpr in se.indexExprs) {
            areChildrenValid = Ty.IsTyCorrect(synthesizer(SynPos.EXPR_ARG, indexExpr)) &&
                ReplaceIdealTy(typeManager, indexExpr, diag: Some(diag)) && areChildrenValid
        }
        let rightExpr = ae.rightExpr.getOrThrow()
        areChildrenValid = Ty.IsTyCorrect(synthesizer(SynPos.EXPR_ARG, rightExpr)) &&
            ReplaceIdealTy(typeManager, rightExpr, diag: Some(diag)) && areChildrenValid
        if (areChildrenValid) {
            DiagCannotAssignToSubscript(diag, se, rightExpr)
        }
    } else {
        for (diagnostic2 in diags) {
            diag.Diagnose(diagnostic2).Emit()
        }
    }
}

private func CheckMatchOfDimensionAndTypes(diag: BasicDiagnosticEngine, typeManager: TypeManager,
    tysOfExpr: ArrayList<Option<Ty>>, indexOfExprTys: Box<Int64>, tupleLit: TupleLit,
    tupleTy: TupleTy, rightExpr: Expr): Bool {
    if (tupleLit.children.size != tupleTy.typeArgs.size) {
        DiagInvalidMultipleAssignExpr(diag, tupleLit, rightExpr,
            "the tuple has ${tupleLit.children.size}-elements, found one with ${tupleTy.typeArgs.size}-elements")
        return false
    }
    for (idx in 0..tupleLit.children.size) {
        let leftValue = tupleLit.children[idx]
        let rightTy = tupleTy.typeArgs[idx]
        let leftTy = leftValue.GetTy()
        let leftDiagInfo = if (let Some(ty) <- leftTy && Ty.IsTyCorrect(ty) && !leftValue.IsInvalid()) {
            "'${ty.String()}'"
        } else {
            "it"
        }
        if (let Some(nestedTupleLit) <- (leftValue as TupleLit)) {
            let nestedTy = if (let Some(ty) <- (rightTy as TupleTy)) { ty } else {
                DiagInvalidMultipleAssignExpr(diag, leftValue, rightExpr,
                    "can not assign ${leftDiagInfo} with '${rightExpr.GetTy().getOrThrow().String()}'")
                return false
            }
            let success = CheckMatchOfDimensionAndTypes(diag, typeManager, tysOfExpr, indexOfExprTys,
                nestedTupleLit, nestedTy, rightExpr)
            if (!success) {
                return false
            }
            continue
        }
        CJC_ASSERT(indexOfExprTys.value < tysOfExpr.size)
        let typeMatch = (leftTy.map({ ty => Ty.IsTyCorrect(ty) && typeManager.IsSubtype(rightTy, ty) }) ?? false) ||
            Ty.IsTyCorrect(tysOfExpr[indexOfExprTys.value])
        indexOfExprTys.value++
        if (!typeMatch) {
            DiagInvalidMultipleAssignExpr(diag, leftValue, rightExpr,
                "can not assign ${leftDiagInfo} with '${rightTy.String()}'")
            return false
        }
    }
    return true
}

private func CheckMultipleAssignExpr(diag: BasicDiagnosticEngine, typeManager: TypeManager,
    assignExpr: AssignExpr, tupleLit: TupleLit): Unit {
    let rightExpr = assignExpr.rightExpr.getOrThrow()
    CJC_ASSERT(Ty.IsTyCorrect(rightExpr.GetTy()))
    let tysOfDesugarExpr = ArrayList<Option<Ty>>()
    let indexOfDesugaredTys = Box<Int64>(0)
    let block = assignExpr.desugarExpr.flatMap({ expr => expr as Block }) ??
        throw NoneValueException("Expected a desugared tuple assignment block")
    for (node in block.body) {
        if (node.astKind == ASTKind.VAR_DECL) {
            continue
        }
        tysOfDesugarExpr.add(node.GetTy())
    }
    let rightTy = rightExpr.GetTy().getOrThrow()
    let tupleTy = if (let Some(ty) <- (rightTy as TupleTy)) { ty } else {
        let leftDiagInfo = if (let Some(ty) <- tupleLit.GetTy() && Ty.IsTyCorrect(ty) && !tupleLit.IsInvalid()) {
            "'${ty.String()}'"
        } else {
            "it"
        }
        DiagInvalidMultipleAssignExpr(diag, tupleLit, rightExpr,
            "can not assign ${leftDiagInfo} with '${rightTy.String()}'")
        assignExpr.SetTy(TypeManager.GetInvalidTy())
        return
    }
    let success = CheckMatchOfDimensionAndTypes(diag, typeManager, tysOfDesugarExpr, indexOfDesugaredTys,
        tupleLit, tupleTy, rightExpr)
    if (!success) {
        assignExpr.SetTy(TypeManager.GetInvalidTy())
    }
}

func PreCheckCompoundAssign(ae: AssignExpr, leftTy: Ty, diags: Array<Diagnostic>,
    synthesizer: (SynPos, Expr) -> Ty, diag: BasicDiagnosticEngine): Bool {
    if (ae.isCompound) {
        CJC_ASSERT(GetCompoundAssignBaseOp(ae.op) != TokenKind.ILLEGAL)
        let isInteger = leftTy.kind == TypeKind.TYPE_INT8 || leftTy.kind == TypeKind.TYPE_INT16 ||
            leftTy.kind == TypeKind.TYPE_INT32 || leftTy.kind == TypeKind.TYPE_INT64 ||
            leftTy.kind == TypeKind.TYPE_INT_NATIVE || leftTy.kind == TypeKind.TYPE_UINT8 ||
            leftTy.kind == TypeKind.TYPE_UINT16 || leftTy.kind == TypeKind.TYPE_UINT32 ||
            leftTy.kind == TypeKind.TYPE_UINT64 || leftTy.kind == TypeKind.TYPE_UINT_NATIVE ||
            leftTy.kind == TypeKind.TYPE_IDEAL_INT
        let isNumeric = isInteger || leftTy.kind == TypeKind.TYPE_FLOAT16 ||
            leftTy.kind == TypeKind.TYPE_FLOAT32 || leftTy.kind == TypeKind.TYPE_FLOAT64 ||
            leftTy.kind == TypeKind.TYPE_IDEAL_FLOAT
        let isSupported = match (ae.op) {
            case TokenKind.ADD_ASSIGN | TokenKind.SUB_ASSIGN | TokenKind.MUL_ASSIGN |
                TokenKind.EXP_ASSIGN | TokenKind.DIV_ASSIGN => isNumeric
            case TokenKind.MOD_ASSIGN | TokenKind.BITAND_ASSIGN | TokenKind.BITOR_ASSIGN |
                TokenKind.BITXOR_ASSIGN | TokenKind.LSHIFT_ASSIGN | TokenKind.RSHIFT_ASSIGN => isInteger
            case TokenKind.AND_ASSIGN | TokenKind.OR_ASSIGN => leftTy.kind == TypeKind.TYPE_BOOLEAN
            case _ => false
        }
        if (Ty.IsInitialTy(Some(leftTy)) || !isSupported) {
            let rightExpr = ae.rightExpr.getOrThrow()
            let _ = synthesizer(SynPos.EXPR_ARG, rightExpr)
            if (ae.ShouldDiagnose()) {
                for (diagnostic in diags) {
                    diag.Diagnose(diagnostic).Emit()
                }
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_type_incompatible, ae, arguments: ["compound assignment expression"]).Emit()
            }
            return false
        }
    }
    return true
}

func IsShiftAssignValid(ae: AssignExpr, leftTy: Ty, diag: BasicDiagnosticEngine): Bool {
    if (ae.op != TokenKind.LSHIFT_ASSIGN && ae.op != TokenKind.RSHIFT_ASSIGN) {
        return true
    }
    if (let Some(rightExpr) <- ae.rightExpr) {
        if (let Some(lit) <- (rightExpr as LitConstExpr)) {
            InitializeLitConstValue(lit)
            if (lit.constNumValue.asInt.IsNegativeNum()) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_negative_shift_count, rightExpr).Emit()
                return false
            }
            if (leftTy.IsIntegerSubType() && lit.constNumValue.asInt.GreaterThanOrEqualBitLen(leftTy.kind)) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_shift_count_overflow, rightExpr).Emit()
                return false
            }
        }
    }
    return true
}

func InferAssignExprCheckCaseOverloading(typeManager: TypeManager, ctx: ASTContext,
    ae: AssignExpr, diags: ArrayList<Diagnostic>, synthesizer: (SynPos, Expr) -> Ty,
    diag: BasicDiagnosticEngine): Option<Ty> {
    try (ds = DiagSuppressor(diag)) {
        if (ae.desugarExpr.isNone() &&
            (let Some(se) <- ae.leftValue.flatMap({ leftValue => leftValue as SubscriptExpr }))) {
            DesugarSubscriptOverloadExpr(ctx, ae)
            if (Ty.IsTyCorrect(synthesizer(SynPos.UNUSED, ae.desugarExpr.getOrThrow()))) {
                ds.ReportDiag()
                let desugar = RequireDesugaredCall(ae)
                ae.SetTy(desugar.GetTy().getOrThrow())
                SetOperatorTarget(ae, desugar)
                return Some(ae.GetTy().getOrThrow())
            }
            RecoverToAssignExpr(ae)
            if ((let Some(baseExpr) <- se.baseExpr) && MaySubscriptAssignOnlyBeOverload(baseExpr)) {
                let stashedDiags = ds.GetSuppressedDiag()
                DiagnoseForSubscriptAssignExpr(typeManager, ctx, ae, se, stashedDiags, synthesizer, diag)
                ds.ReportDiag()
                return Some(TcTyOrInvalid(ae))
            }
            ctx.DeleteDesugarExpr(ae)
        } else if (ae.isCompound) {
            DesugarOperatorOverloadExpr(ctx, ae)
            if (Ty.IsTyCorrect(synthesizer(SynPos.UNUSED, ae.desugarExpr.getOrThrow()))) {
                ds.ReportDiag()
                let desugarAssign = ae.desugarExpr.flatMap({ expr => expr as AssignExpr }) ??
                    throw NoneValueException("Expected a lowered compound assignment")
                ae.SetTy(desugarAssign.GetTy().getOrThrow())
                let callExpr = desugarAssign.rightExpr.flatMap({ expr => expr as CallExpr }) ??
                    throw NoneValueException("Expected a compound assignment operator call")
                SetOperatorTarget(ae, callExpr)
                CJC_ASSERT(!callExpr.args.isEmpty())
                let (leftTy, rightTy) = BinaryOperatorTypes(callExpr)
                CJC_ASSERT(Ty.IsTyCorrect(leftTy) && Ty.IsTyCorrect(rightTy))
                let baseOp = GetCompoundAssignBaseOp(ae.op)
                CJC_ASSERT(baseOp != TokenKind.ILLEGAL)
                if (IsBuiltinBinaryExpr(baseOp, leftTy, rightTy)) {
                    RecoverToAssignExpr(ae)
                }
                return Some(ae.GetTy().getOrThrow())
            }
            RecoverToAssignExpr(ae)
            ctx.DeleteDesugarExpr(ae)
        }
        diags.clear()
        for (diagnostic in ds.GetSuppressedDiag()) {
            diags.add(diagnostic)
        }
    }
    return None
}

extend TypeChecker {
    private func SynMultipleAssignExpr(ctx: ASTContext, ae: AssignExpr, left: TupleLit, desugar: Expr): Ty {
        CJC_ASSERT(ae.rightExpr.isSome())
        let _ = Synthesize(ctx, SynPos.UNUSED, desugar)
        ae.SetTy(desugar.GetTy().getOrThrow())
        let rightExpr = ae.rightExpr.getOrThrow()
        let _ = Synthesize(ctx, SynPos.EXPR_ARG, rightExpr)
        if (!Ty.IsTyCorrect(rightExpr.GetTy())) {
            return ae.GetTy().getOrThrow()
        }
        rightExpr.SetTy(TcReplaceIdeal(impl.typeManager, rightExpr))
        try (ds = DiagSuppressor(requiredDiag)) {
            let _ = Synthesize(ctx, SynPos.LEFT_VALUE, left)
        }
        CheckMultipleAssignExpr(requiredDiag, impl.typeManager, ae, left)
        return ae.GetTy().getOrThrow()
    }

    internal func SynAssignExpr(ctx: ASTContext, ae: AssignExpr): Ty {
        if (let Some(desugar) <- ae.desugarExpr) {
            if (let Some(leftValue) <- ae.leftValue && leftValue.astKind == ASTKind.TUPLE_LIT &&
                let Some(tuple) <- (leftValue as TupleLit)) {
                return SynMultipleAssignExpr(ctx, ae, tuple, desugar)
            }
            return desugar.GetTy().getOrThrow()
        }
        if (let Some(ty) <- SynExternUpdate(ctx, ae)) { return ty }
        let diagsForOverload = ArrayList<Diagnostic>()
        if (let Some(overloadTy) <- InferAssignExprCheckCaseOverloading(impl.typeManager, ctx, ae,
            diagsForOverload, { pos: SynPos, expr: Expr => Synthesize(ctx, pos, expr) },
            requiredDiag)) {
            return overloadTy
        }
        CJC_ASSERT(ae.leftValue.isSome() && ae.rightExpr.isSome())
        ae.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let leftExpr = ae.leftValue.getOrThrow()
        let rightExpr = ae.rightExpr.getOrThrow()
        if (leftExpr.astKind == ASTKind.WILDCARD_EXPR) {
            if (Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, rightExpr))) {
                rightExpr.SetTy(TcReplaceIdeal(impl.typeManager, rightExpr))
            } else {
                ae.SetTy(TypeManager.GetInvalidTy())
            }
            leftExpr.SetTy(rightExpr.GetTy().getOrThrow())
            return ae.GetTy().getOrThrow()
        }
        let leftTy = Synthesize(ctx, SynPos.LEFT_VALUE, leftExpr)
        if (leftTy.IsInvalid()) {
            ae.SetTy(TypeManager.GetInvalidTy())
            return TypeManager.GetInvalidTy()
        }
        if (localModeEnabled && !ae.isCompound) {
            let receiver = GetCurFuncBody(ctx, ae.scopeName).flatMap({ b => b.funcDecl })
                .map({ fd => GetReceiverMode(fd) }) ?? ASTMode.NOT
            if (let Some(mode) <- CallSiteMode(impl.typeManager, leftExpr, receiver, HashSet<Decl>())) {
                SetExpectedResultMode(rightExpr, mode)
            }
        }
        let concreteLeftTy = Ty.GetPrimitiveUpperBound(TcReplaceIdeal(impl.typeManager, leftExpr))
        if (!IsAssignable(leftExpr, ae.isCompound, diagsForOverload.toArray(), requiredDiag)) {
            return TypeManager.GetInvalidTy()
        }
        if (!PreCheckCompoundAssign(ae, concreteLeftTy, diagsForOverload.toArray(),
            { pos2: SynPos, expr2: Expr => Synthesize(ctx, pos2, expr2) }, requiredDiag)) {
            return TypeManager.GetInvalidTy()
        }
        if (ae.op == TokenKind.EXP_ASSIGN) {
            if (!CheckExponentByBaseTy(impl, concreteLeftTy, leftExpr, rightExpr, ctx: Some(ctx),
                synthesizer: Some({ operand: Expr => Synthesize(ctx, SynPos.EXPR_ARG, operand) }),
                checker: Some({ targetTy: Ty, operand2: Expr => Check(ctx, targetTy, operand2) }),
                diag: impl.diag)) {
                if (ae.ShouldDiagnose()) {
                    DiagnoseRefactor(requiredDiag, BasicDiagKindRefactor.sema_type_incompatible, ae, arguments: ["assignment"]).Emit()
                }
                ae.SetTy(TypeManager.GetInvalidTy())
            }
            return ae.GetTy().getOrThrow()
        }
        let literalTarget: Option<Ty> = if (ae.isCompound) { None } else { leftExpr.GetTy() }
        if (let Some(ty) <- literalTarget && ty.IsRune() && IsSingleRuneStringLiteral(rightExpr)) {
            rightExpr.SetTy(ty)
        } else if (let Some(ty) <- literalTarget && ty.kind == TypeKind.TYPE_UINT8 &&
            IsSingleByteStringLiteral(rightExpr) && let Some(lit) <- (rightExpr as LitConstExpr)) {
            rightExpr.SetTy(ty)
            let _ = ChkLitConstExprRange(lit)
        } else if (!Check(ctx, concreteLeftTy, rightExpr)) {
            if (ae.ShouldDiagnose() && !CanSkipDiag(rightExpr)) {
                DiagnoseRefactor(requiredDiag, BasicDiagKindRefactor.sema_type_incompatible, ae, arguments: ["assignment"]).Emit()
            }
            return TypeManager.GetInvalidTy()
        }
        if (!IsShiftAssignValid(ae, concreteLeftTy, requiredDiag)) {
            return TypeManager.GetInvalidTy()
        }
        return ae.GetTy().getOrThrow()
    }

    internal func ChkAssignExpr(ctx: ASTContext, target: Ty, ae: AssignExpr): Bool {
        if (!Ty.IsTyCorrect(SynAssignExpr(ctx, ae))) {
            return false
        }
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        if (impl.typeManager.IsSubtype(ae.GetTy().getOrThrow(), target)) {
            return true
        }
        DiagMismatchedTypesWithFoundTy(requiredDiag, ae, target, unitTy,
            note: "the type of an assignment expression is always 'Unit'")
        ae.SetTy(TypeManager.GetInvalidTy())
        return false
    }
}
