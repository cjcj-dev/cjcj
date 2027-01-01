package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.*
import cjcj::sema.Desugar.*

public type BinaryOperandSynthesizer = (Expr) -> Ty

public type BinaryOperandChecker = (Ty, Expr) -> Bool

private func IsArithmeticOperator(op: TokenKind): Bool {
    return op == TokenKind.ADD || op == TokenKind.SUB || op == TokenKind.MUL ||
        op == TokenKind.DIV || op == TokenKind.EXP || op == TokenKind.MOD ||
        op == TokenKind.BITAND || op == TokenKind.BITOR || op == TokenKind.BITXOR
}

internal func IsRelationalOperator(op: TokenKind): Bool {
    return op == TokenKind.EQUAL || op == TokenKind.NOTEQ || op == TokenKind.GT ||
        op == TokenKind.LT || op == TokenKind.GE || op == TokenKind.LE
}

internal func IsLogicalOperator(op: TokenKind): Bool {
    return op == TokenKind.AND || op == TokenKind.OR
}

internal func IsShiftOperator(op: TokenKind): Bool {
    return op == TokenKind.LSHIFT || op == TokenKind.RSHIFT
}

internal func BinaryInvalid(be: BinaryExpr): Ty {
    return TcInvalid(be)
}

internal func SynBinaryOperand(_: TypeManager, expr: Expr,
    synthesizer: Option<BinaryOperandSynthesizer>): Ty {
    if (let Some(syn) <- synthesizer) {
        return syn(expr)
    }
    return TypeManager.GetInvalidTy()
}

internal func ChkBinaryOperand(_: TypeManager, target: Ty, expr: Expr,
    _: Option<ASTContext>, checker: Option<BinaryOperandChecker>): Bool {
    if (let Some(chk) <- checker) {
        return chk(target, expr)
    }
    return false
}

internal func PropagateBinaryDesugarTarget(be: BinaryExpr, desugar: Expr): Unit {
    if (let Some(callExpr) <- (desugar as CallExpr)) {
        if (let Some(resolved) <- callExpr.resolvedFunction) {
            ReplaceTarget(be, Some(resolved))
        }
    }
}

private func ShouldTryBinaryOverload(be: BinaryExpr): Bool {
    return IsOverloadableOperator(be.op) && !HasTupleEqualityOperands(be)
}

private func TrySynBinaryOverload(typeManager: TypeManager, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None): Option<Ty> {
    let _ = checker
    if (!ShouldTryBinaryOverload(be)) {
        return None
    }
    DesugarOperatorOverloadExpr(be, ctx: ctx)
    if (let Some(desugar) <- be.desugarExpr) {
        let desugarTy = SynBinaryOperand(typeManager, desugar, synthesizer)
        if (Ty.IsTyCorrect(desugarTy)) {
            PropagateBinaryDesugarTarget(be, desugar)
            be.SetTy(desugarTy)
            return Some(desugarTy)
        }
        RecoverToBinaryExpr(be)
    }
    be.SetTy(TypeManager.GetInvalidTy())
    return None
}

private func TryChkBinaryOverload(typeManager: TypeManager, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None): Bool {
    let _ = synthesizer
    if (!ShouldTryBinaryOverload(be)) {
        return false
    }
    DesugarOperatorOverloadExpr(be, ctx: ctx)
    if (let Some(desugar) <- be.desugarExpr) {
        if (ChkBinaryOperand(typeManager, target, desugar, ctx, checker)) {
            PropagateBinaryDesugarTarget(be, desugar)
            be.SetTy(TcTyOrInvalid(desugar))
            return true
        }
        RecoverToBinaryExpr(be)
    }
    return false
}

internal func CheckBinaryExprCaseBuiltIn(typeManager: TypeManager, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Option<Bool> {
    var checkRet = false
    if (IsArithmeticOperator(be.op)) {
        checkRet = ChkArithmeticExpr(typeManager, target, be, ctx: ctx, synthesizer: synthesizer,
            checker: checker, diag: diag)
    } else if (IsRelationalOperator(be.op)) {
        checkRet = ChkRelationalExpr(typeManager, target, be, ctx: ctx,
            synthesizer: synthesizer, checker: checker, diag: diag)
        if (checkRet) {
            return Some(true)
        }
        if ((let Some(leftExpr) <- be.leftExpr) && (let Some(rightExpr) <- be.rightExpr)) {
            let leftTy = leftExpr.GetTy() ?? TypeManager.GetInvalidTy()
            let rightTy = rightExpr.GetTy() ?? TypeManager.GetInvalidTy()
            let cannotBeTuple = (!Ty.IsTyCorrect(leftTy) && !Ty.IsInitialTy(leftTy)) ||
                (!Ty.IsTyCorrect(rightTy) && !Ty.IsInitialTy(rightTy)) ||
                (be.op != TokenKind.EQUAL && be.op != TokenKind.NOTEQ)
            if (cannotBeTuple) {
                return None
            }
            let synthesizedLeftTy = SynBinaryOperand(typeManager, leftExpr, synthesizer)
            let synthesizedRightTy = SynBinaryOperand(typeManager, rightExpr, synthesizer)
            if (Ty.IsTyCorrect(synthesizedLeftTy) && synthesizedLeftTy.IsTuple() &&
                Ty.IsTyCorrect(synthesizedRightTy) && synthesizedRightTy.IsTuple()) {
                if (!CheckTupleCanEqual(typeManager, be, synthesizedLeftTy, synthesizedRightTy,
                    synthesizer.getOrThrow(), diag)) {
                    return Some(false)
                }
                if (!typeManager.IsSubtype(be.GetTy().getOrThrow(), target)) {
                    if (let Some(diagValue) <- diag) {
                        DiagMismatchedTypes(diagValue, be, target)
                    }
                    return Some(false)
                }
                return Some(true)
            }
        }
    } else if (IsLogicalOperator(be.op)) {
        checkRet = ChkLogicalExpr(typeManager, target, be, ctx: ctx, checker: checker)
    } else if (IsShiftOperator(be.op)) {
        checkRet = ChkShiftExpr(typeManager, target, be, ctx: ctx, synthesizer: synthesizer, checker: checker)
    } else if (IsFlowOperator(be.op)) {
        if ((let Some(context) <- ctx) && (let Some(syn) <- synthesizer) && (let Some(chk) <- checker)) {
            checkRet = ChkFlowExpr(typeManager, context, target, be, syn, chk, diag)
        } else {
            let _ = BinaryInvalid(be)
            return Some(false)
        }
    } else if (be.op == TokenKind.COALESCING) {
        return Some(ChkCoalescingExpr(TypeCheckerImpl(typeManager: typeManager, diag: diag), target, be,
            ctx: ctx, synthesizer: synthesizer, checker: checker))
    } else {
        checkRet = ChkArithmeticExpr(typeManager, target, be, ctx: ctx, synthesizer: synthesizer,
            checker: checker, diag: diag)
    }
    if (checkRet) {
        return Some(true)
    }
    return None
}

public func SynBinaryExpr(impl: TypeCheckerImpl, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Ty {
    let typeManager = impl.typeManager
    if (let Some(desugar) <- be.desugarExpr) {
        if (let Some(desugarTy) <- desugar.GetTy()) {
            PropagateBinaryDesugarTarget(be, desugar)
            be.SetTy(desugarTy)
            return desugarTy
        }
    }
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        return BinaryInvalid(be)
    }
    if (IsLogicalOperator(be.op)) {
        try (ds = DiagSuppressor(diag)) {
            let logicalTy = SynLogicalExpr(typeManager, be, checker: checker)
            if (Ty.IsTyCorrect(logicalTy)) {
                ds.ReportDiag()
                return logicalTy
            }
        }
        if (be.TestAttr(Attribute.IS_OUTERMOST)) {
            SynBinaryLeafs(typeManager, be, synthesizer)
        }
        if (HasInvalidChild(be)) {
            if (be.TestAttr(Attribute.IS_OUTERMOST)) {
                DiagnoseForBinaryExpr(typeManager, be, synthesizer, diag)
            }
            be.SetTy(TypeManager.GetInvalidTy())
            return be.GetTy() ?? TypeManager.GetInvalidTy()
        }
    } else if (IsArithmeticOperator(be.op)) {
        try (ds2 = DiagSuppressor(diag)) {
            let builtinTy = SynArithmeticExpr(impl, be, ctx: ctx, synthesizer: synthesizer, checker: checker,
                diag: diag)
            if (Ty.IsTyCorrect(builtinTy)) {
                ds2.ReportDiag()
                return builtinTy
            }
        }
        if (be.TestAttr(Attribute.IS_OUTERMOST)) {
            SynBinaryLeafs(typeManager, be, synthesizer)
        }
        if (HasInvalidChild(be)) {
            if (be.TestAttr(Attribute.IS_OUTERMOST)) {
                DiagnoseForBinaryExpr(typeManager, be, synthesizer, diag)
            }
            be.SetTy(TypeManager.GetInvalidTy())
            return be.GetTy() ?? TypeManager.GetInvalidTy()
        }
        if (let Some(overloadTy) <- TrySynBinaryOverload(typeManager, be, ctx: ctx,
            synthesizer: synthesizer, checker: checker)) {
            return overloadTy
        }
    } else if (IsRelationalOperator(be.op)) {
        try (ds3 = DiagSuppressor(diag)) {
            let builtinTy2 = SynRelationalExpr(impl, be, ctx: ctx, synthesizer: synthesizer, checker: checker,
                diag: diag)
            if (Ty.IsTyCorrect(builtinTy2)) {
                ds3.ReportDiag()
                return builtinTy2
            }
        }
        if (be.TestAttr(Attribute.IS_OUTERMOST)) {
            SynBinaryLeafs(typeManager, be, synthesizer)
        }
        if (HasInvalidChild(be)) {
            if (be.TestAttr(Attribute.IS_OUTERMOST)) {
                DiagnoseForBinaryExpr(typeManager, be, synthesizer, diag)
            }
            be.SetTy(TypeManager.GetInvalidTy())
            return be.GetTy() ?? TypeManager.GetInvalidTy()
        }
        if (let Some(overloadTy2) <- TrySynBinaryOverload(typeManager, be, ctx: ctx,
            synthesizer: synthesizer, checker: checker)) {
            return overloadTy2
        }
    } else if (IsShiftOperator(be.op)) {
        try (ds4 = DiagSuppressor(diag)) {
            let builtinTy3 = SynShiftExpr(typeManager, be, synthesizer: synthesizer)
            if (Ty.IsTyCorrect(builtinTy3)) {
                ds4.ReportDiag()
                return builtinTy3
            }
        }
        if (be.TestAttr(Attribute.IS_OUTERMOST)) {
            SynBinaryLeafs(typeManager, be, synthesizer)
        }
        if (HasInvalidChild(be)) {
            if (be.TestAttr(Attribute.IS_OUTERMOST)) {
                DiagnoseForBinaryExpr(typeManager, be, synthesizer, diag)
            }
            be.SetTy(TypeManager.GetInvalidTy())
            return be.GetTy() ?? TypeManager.GetInvalidTy()
        }
        if (let Some(overloadTy3) <- TrySynBinaryOverload(typeManager, be, ctx: ctx,
            synthesizer: synthesizer, checker: checker)) {
            return overloadTy3
        }
    } else if (be.op == TokenKind.COALESCING) {
        return SynCoalescingExpr(impl, be, ctx: ctx, synthesizer: synthesizer, checker: checker)
    } else if (IsFlowOperator(be.op)) {
        let context = ctx ?? return BinaryInvalid(be)
        return SynFlowExpr(typeManager, context, be, synthesizer: synthesizer, diag: diag)
    } else {
        be.SetTy(TypeManager.GetInvalidTy())
    }
    if (be.TestAttr(Attribute.IS_OUTERMOST)) {
        SynBinaryLeafs(typeManager, be, synthesizer)
    }
    DiagnoseForBinaryExpr(typeManager, be, synthesizer, diag)
    return be.GetTy() ?? TypeManager.GetInvalidTy()
}

public func SynBinaryExpr(typeManager: TypeManager, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Ty {
    return SynBinaryExpr(TypeCheckerImpl(typeManager: typeManager, diag: diag), be, ctx: ctx,
        synthesizer: synthesizer, checker: checker, diag: diag)
}

public func ChkBinaryExpr(impl: TypeCheckerImpl, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Bool {
    let typeManager = impl.typeManager
    try (ds = DiagSuppressor(diag)) {
        if (let Some(checkRet) <- CheckBinaryExprCaseBuiltIn(typeManager, target, be, ctx: ctx,
            synthesizer: synthesizer, checker: checker, diag: diag)) {
            ds.ReportDiag()
            return checkRet
        }
    }
    if (TryChkBinaryOverload(typeManager, target, be, ctx: ctx, synthesizer: synthesizer, checker: checker)) {
        return true
    }
    be.Clear()
    let actualTy = SynBinaryExpr(typeManager, be, ctx: ctx, synthesizer: synthesizer, checker: checker, diag: diag)
    if (Ty.IsTyCorrect(actualTy)) {
        if (let Some(diagValue) <- diag) {
            DiagMismatchedTypes(diagValue, be, target)
        }
        RecoverToBinaryExpr(be)
    }
    if (be.TestAttr(Attribute.IS_OUTERMOST)) {
        SynBinaryLeafs(typeManager, be, synthesizer)
    }
    let _ = BinaryInvalid(be)
    return false
}

public func ChkBinaryExpr(typeManager: TypeManager, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Bool {
    return ChkBinaryExpr(TypeCheckerImpl(typeManager: typeManager, diag: diag), target, be, ctx: ctx,
        synthesizer: synthesizer, checker: checker, diag: diag)
}

extend TypeChecker {
    internal func TryCheckOperatorOverload(ctx: ASTContext, target: Ty, be: BinaryExpr): Bool {
        DesugarOperatorOverloadExpr(be, ctx: Some(ctx))
        let desugar = be.desugarExpr.getOrThrow()
        try (ds = DiagSuppressor(impl.diag)) {
            if (Check(ctx, target, desugar)) {
                ds.ReportDiag()
                be.SetTy(desugar.GetTy().getOrThrow())
                let callExpr = (desugar as CallExpr).getOrThrow()
                if (let Some(resolvedFunction) <- callExpr.resolvedFunction) {
                    ReplaceTarget(be, Some<Decl>(resolvedFunction))
                } else {
                    ReplaceTarget(be, None)
                }
                return true
            }
        }
        let _ = ChkOperatorFuncIfTyCannotBeInferred(ctx, be)
        RecoverToBinaryExpr(be)
        impl.typeManager.constraints.Reset()
        return false
    }

    private func TrySynthesizeOperatorOverload(ctx: ASTContext, be: BinaryExpr): Bool {
        DesugarOperatorOverloadExpr(be, ctx: Some(ctx))
        let desugar = be.desugarExpr.getOrThrow()
        try (ds = DiagSuppressor(impl.diag)) {
            if (Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, desugar))) {
                ds.ReportDiag()
                be.SetTy(desugar.GetTy().getOrThrow())
                let callExpr = (desugar as CallExpr).getOrThrow()
                if (let Some(resolvedFunction) <- callExpr.resolvedFunction) {
                    ReplaceTarget(be, Some<Decl>(resolvedFunction))
                } else {
                    ReplaceTarget(be, None)
                }
                return true
            }
        }
        let _ = ChkOperatorFuncIfTyCannotBeInferred(ctx, be)
        RecoverToBinaryExpr(be)
        be.SetTy(TypeManager.GetInvalidTy())
        impl.typeManager.constraints.Reset()
        return false
    }

    func SynBinaryExpr(ctx: ASTContext, be: BinaryExpr): Ty {
        if (let Some(desugar) <- be.desugarExpr) {
            return desugar.GetTy().getOrThrow()
        }
        if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
            be.SetTy(TypeManager.GetInvalidTy())
            return TypeManager.GetInvalidTy()
        }
        var result: Ty = TypeManager.GetInvalidTy()
        try (cs = impl.typeManager.constraints.CommitScope()) {
            try (ds = DiagSuppressor(impl.diag)) {
                let initialInferRet = TypeManager.GetInvalidTy()
                let inferResult = InferBinaryExprCaseBuiltIn(ctx, be, initialInferRet)
                if (let Some(immediateTy) <- inferResult[0]) {
                    ds.ReportDiag()
                    result = immediateTy
                    return result
                }
                if (Ty.IsTyCorrect(inferResult[1])) {
                    ds.ReportDiag()
                    result = be.GetTy() ?? inferResult[1]
                    return result
                }
            }
            impl.typeManager.constraints.Reset()
            if (IsOverloadableOperator(be.op)) {
                let _ = TrySynthesizeOperatorOverload(ctx, be)
            } else {
                be.SetTy(TypeManager.GetInvalidTy())
            }
            if (be.TestAttr(Attribute.IS_OUTERMOST)) {
                // C++ src/Sema/TypeCheckExpr/BinaryExpr.cpp:948-950,958-984.
                let synthesizer: BinaryOperandSynthesizer = { operand: Expr =>
                    Synthesize(ctx, SynPos.EXPR_ARG, operand)
                }
                SynBinaryLeafs(impl.typeManager, be, Some(synthesizer))
            }
            let diagnoseSynthesizer: BinaryOperandSynthesizer = { operand2: Expr =>
                SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, operand2)
            }
            DiagnoseForBinaryExpr(impl.typeManager, be, Some(diagnoseSynthesizer), impl.diag)
            result = be.GetTy().getOrThrow()
        }
        return result
    }

    private func InferBinaryExprCaseBuiltIn(ctx: ASTContext, be: BinaryExpr,
        initialInferRet: Ty): (Option<Ty>, Ty) {
        var inferRet = initialInferRet
        var failNow = false
        let synthesizer: BinaryOperandSynthesizer = { operand: Expr =>
            SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, operand)
        }
        let checker: BinaryOperandChecker = { target: Ty, operand: Expr =>
            CheckWithNegCache(ctx, target, operand)
        }
        if (IsArithmeticOperator(be.op)) {
            let maybeRet = SynArithmeticOrRelationalExpr(impl, be, isArithmetic: true, ctx: Some(ctx),
                synthesizer: Some(synthesizer), checker: Some(checker), diag: impl.diag)
            if (let Some(ret) <- maybeRet) {
                inferRet = ret
            } else {
                failNow = true
            }
        } else if (IsRelationalOperator(be.op)) {
            let maybeRet2 = SynArithmeticOrRelationalExpr(impl, be, isArithmetic: false, ctx: Some(ctx),
                synthesizer: Some(synthesizer), checker: Some(checker), diag: impl.diag)
            if (let Some(ret2) <- maybeRet2) {
                inferRet = ret2
            } else {
                failNow = true
            }
            if (let Some(leftExpr) <- be.leftExpr) {
                if (Ty.IsInitialTy(leftExpr.GetTy())) {
                    let _ = SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, leftExpr)
                }
            }
            if (let Some(rightExpr) <- be.rightExpr) {
                if (Ty.IsInitialTy(rightExpr.GetTy())) {
                    let _ = SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, rightExpr)
                }
            }
            if ((be.op == TokenKind.EQUAL || be.op == TokenKind.NOTEQ) &&
                (let Some(leftExpr2) <- be.leftExpr) && (let Some(rightExpr2) <- be.rightExpr) &&
                (let Some(leftTy) <- leftExpr2.GetTy()) && (let Some(rightTy) <- rightExpr2.GetTy()) &&
                leftTy.IsTuple() && rightTy.IsTuple()) {
                if (!CheckTupleCanEqual(impl.typeManager, be, leftTy, rightTy, synthesizer, impl.diag)) {
                    inferRet = TypeManager.GetInvalidTy()
                } else {
                    inferRet = be.GetTy().getOrThrow()
                }
            }
        } else if (IsLogicalOperator(be.op)) {
            inferRet = SynLogicalExpr(impl.typeManager, be, checker: Some(checker))
        } else if (IsShiftOperator(be.op)) {
            inferRet = SynShiftExpr(impl.typeManager, be, synthesizer: Some(synthesizer))
        } else if (IsFlowOperator(be.op)) {
            inferRet = SynFlowExpr(ctx, be)
            return (Some(be.GetTy().getOrThrow()), inferRet)
        } else if (be.op == TokenKind.COALESCING) {
            let ty = SynCoalescingExpr(impl, be, ctx: Some(ctx), synthesizer: Some(synthesizer),
                checker: Some(checker))
            return (Some(ty), inferRet)
        } else {
            let maybeRet3 = SynArithmeticOrRelationalExpr(impl, be, ctx: Some(ctx),
                synthesizer: Some(synthesizer), checker: Some(checker), diag: impl.diag)
            if (let Some(ret3) <- maybeRet3) {
                inferRet = ret3
            } else {
                failNow = true
            }
        }
        if (be.TestAttr(Attribute.IS_OUTERMOST)) {
            SynBinaryLeafs(impl.typeManager, be, Some({ operand: Expr =>
                Synthesize(ctx, SynPos.EXPR_ARG, operand)
            }))
        }
        if (HasInvalidChild(be)) {
            if (be.TestAttr(Attribute.IS_OUTERMOST)) {
                DiagnoseForBinaryExpr(impl.typeManager, be, Some(synthesizer), impl.diag)
            }
            be.SetTy(TypeManager.GetInvalidTy())
            return (Some(be.GetTy().getOrThrow()), inferRet)
        } else if (failNow) {
            be.SetTy(TypeManager.GetInvalidTy())
            return (Some(be.GetTy().getOrThrow()), inferRet)
        }
        return (None, inferRet)
    }

    internal func CheckBinaryExpr(ctx: ASTContext, target: Ty, be: BinaryExpr): Bool {
        try (cs = impl.typeManager.constraints.CommitScope()) {
            if (let Some(desugar) <- be.desugarExpr) {
                return impl.typeManager.IsSubtype(desugar.GetTy().getOrThrow(), target)
            }
            if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
                be.SetTy(TypeManager.GetNonNullTy(be.GetTy().getOrThrow()))
                return false
            }
            try (ds = DiagSuppressor(impl.diag)) {
                let checkRet = CheckBinaryExprCaseBuiltIn(impl.typeManager, target, be, ctx: Some(ctx),
                    synthesizer: Some({ operand: Expr => SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, operand) }),
                    checker: Some({ targetTy: Ty, operand2: Expr => CheckWithNegCache(ctx, targetTy, operand2) }),
                    diag: impl.diag)
                if (let Some(result) <- checkRet) {
                    ds.ReportDiag()
                    return result
                }
                impl.typeManager.constraints.Reset()
            }
            if (IsOverloadableOperator(be.op) && TryCheckOperatorOverload(ctx, target, be)) {
                return true
            }
            be.Clear()
            if (Ty.IsTyCorrect(SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, be))) {
                if (let Some(diagValue) <- impl.diag) {
                    DiagMismatchedTypes(diagValue, be, target)
                }
                RecoverToBinaryExpr(be)
            }
            if (be.TestAttr(Attribute.IS_OUTERMOST)) {
                // C++ src/Sema/TypeCheckExpr/BinaryExpr.cpp:285-286,958-984.
                let synthesizer: BinaryOperandSynthesizer = { operand3: Expr =>
                    Synthesize(ctx, SynPos.EXPR_ARG, operand3)
                }
                SynBinaryLeafs(impl.typeManager, be, Some(synthesizer))
            }
            be.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        return false
    }
}
