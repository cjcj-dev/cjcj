package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.Diagnostic
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.*
import cjcj::sema.Desugar.*

private func IsArithmeticIntegerKind(kind: TypeKind): Bool {
    return kind == TypeKind.TYPE_INT8 || kind == TypeKind.TYPE_INT16 || kind == TypeKind.TYPE_INT32 ||
        kind == TypeKind.TYPE_INT64 || kind == TypeKind.TYPE_INT_NATIVE || kind == TypeKind.TYPE_UINT8 ||
        kind == TypeKind.TYPE_UINT16 || kind == TypeKind.TYPE_UINT32 || kind == TypeKind.TYPE_UINT64 ||
        kind == TypeKind.TYPE_UINT_NATIVE || kind == TypeKind.TYPE_IDEAL_INT
}

private func IsArithmeticNumericKind(kind: TypeKind): Bool {
    return IsArithmeticIntegerKind(kind) || kind == TypeKind.TYPE_FLOAT16 || kind == TypeKind.TYPE_FLOAT32 ||
        kind == TypeKind.TYPE_FLOAT64 || kind == TypeKind.TYPE_IDEAL_FLOAT
}

private func IsRelationNumericKind(kind: TypeKind): Bool {
    return IsArithmeticNumericKind(kind) || kind == TypeKind.TYPE_RUNE
}

private func IsBinaryCandidateKind(op: TokenKind, kind: TypeKind): Bool {
    if (op == TokenKind.ADD || op == TokenKind.SUB || op == TokenKind.MUL || op == TokenKind.DIV) {
        return IsArithmeticNumericKind(kind)
    }
    if (op == TokenKind.MOD || op == TokenKind.BITAND || op == TokenKind.BITOR || op == TokenKind.BITXOR ||
        op == TokenKind.LSHIFT || op == TokenKind.RSHIFT) {
        return IsArithmeticIntegerKind(kind)
    }
    if (op == TokenKind.EQUAL || op == TokenKind.NOTEQ) {
        return IsRelationNumericKind(kind) || kind == TypeKind.TYPE_BOOLEAN || kind == TypeKind.TYPE_UNIT
    }
    if (op == TokenKind.GT || op == TokenKind.LT || op == TokenKind.GE || op == TokenKind.LE) {
        return IsRelationNumericKind(kind)
    }
    return false
}

internal func IsBinaryCandidateTy(op: TokenKind, ty: Ty): Bool {
    if (ty.IsNothing() || ty.IsPlaceholder()) {
        return true
    }
    let upper = Ty.GetPrimitiveUpperBound(ty)
    if (upper.IsNothing() || upper.IsPlaceholder()) {
        return true
    }
    return IsBinaryCandidateKind(op, upper.kind)
}

private func BuiltinBinaryResultTy(op: TokenKind, operandTy: Ty, isArithmetic: Bool): Ty {
    if (!isArithmetic || IsRelationalOperator(op)) {
        return TcBoolTy()
    }
    return operandTy
}

private func SynBuiltinBinaryFromRight(typeManager: TypeManager, be: BinaryExpr,
    isArithmetic: Bool, ctx!: Option<ASTContext> = None,
    synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Option<Ty> {
    let _ = isArithmetic
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        be.SetTy(TypeManager.GetInvalidTy())
        return Some(TypeManager.GetInvalidTy())
    }
    let leftExpr = be.leftExpr.getOrThrow()
    let rightExpr = be.rightExpr.getOrThrow()
    var targetRight: Ty = TypeManager.GetInvalidTy()
    try (ds = DiagSuppressor(diag)) {
        let rightTy = SynBinaryOperand(typeManager, rightExpr, synthesizer)
        if (!Ty.IsTyCorrect(rightTy)) {
            be.SetTy(TypeManager.GetInvalidTy())
            return None
        }
        targetRight = Ty.GetPrimitiveUpperBound(TcReplaceIdeal(typeManager, rightExpr))
    }
    let isWellTyped = Ty.IsTyCorrect(targetRight) &&
        (targetRight.IsNothing() || targetRight.IsPrimitiveSubType() || targetRight.IsTuple() ||
            targetRight.IsPlaceholder())
    if (!isWellTyped) {
        let _ = SynBinaryOperand(typeManager, leftExpr, synthesizer)
        be.SetTy(TypeManager.GetInvalidTy())
        return Some(TypeManager.GetInvalidTy())
    }
    try (ds = DiagSuppressor(diag)) {
        // C++ src/Sema/TypeCheckExpr/BinaryExpr.cpp:696-699 clears resolved targets before the checked retry.
        leftExpr.Clear()
        if (ChkBinaryOperand(typeManager, targetRight, leftExpr, ctx, checker)) {
            ds.ReportDiag()
            let solvedRight = typeManager.TryGreedySubst(targetRight)
            rightExpr.SetTy(solvedRight)
            be.SetTy(solvedRight)
            return Some(solvedRight)
        }
    }
    be.SetTy(TypeManager.GetInvalidTy())
    return None
}

private func SynBuiltinBinaryFromLeft(typeManager: TypeManager, be: BinaryExpr,
    isArithmetic: Bool, ctx!: Option<ASTContext> = None,
    synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Ty {
    let _ = isArithmetic
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        return BinaryInvalid(be)
    }
    let leftExpr = be.leftExpr.getOrThrow()
    let rightExpr = be.rightExpr.getOrThrow()
    let leftTy = SynBinaryOperand(typeManager, leftExpr, synthesizer)
    let targetLeft = TcReplaceIdeal(typeManager, leftExpr)
    let isWellTyped = Ty.IsTyCorrect(leftTy) && Ty.IsTyCorrect(targetLeft) &&
        (targetLeft.IsNothing() || targetLeft.IsPrimitiveSubType() || targetLeft.IsTuple() ||
            targetLeft.IsPlaceholder())
    if (!isWellTyped) {
        let _ = SynBinaryOperand(typeManager, rightExpr, synthesizer)
        return BinaryInvalid(be)
    }
    try (ds = DiagSuppressor(diag)) {
        if (ChkBinaryOperand(typeManager, targetLeft, rightExpr, ctx, checker)) {
            ds.ReportDiag()
            be.SetTy(targetLeft)
            return targetLeft
        }
    }
    return BinaryInvalid(be)
}

internal func SynArithmeticOrRelationalExpr(impl: TypeCheckerImpl, be: BinaryExpr,
    isArithmetic!: Bool = true, ctx!: Option<ASTContext> = None,
    synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Ty {
    let typeManager = impl.typeManager
    if (isArithmetic && be.op == TokenKind.EXP) {
        return SynExpoExpr(impl, be, ctx, synthesizer, checker, diag)
    }
    var ty = if (let Some(resultTy) <- SynBuiltinBinaryFromRight(typeManager, be, isArithmetic, ctx: ctx,
        synthesizer: synthesizer, checker: checker, diag: diag)) {
        resultTy
    } else {
        // C++ src/Sema/TypeCheckExpr/BinaryExpr.cpp:646 clears both operands before retrying from the left.
        be.Clear()
        SynBuiltinBinaryFromLeft(typeManager, be, isArithmetic, ctx: ctx,
            synthesizer: synthesizer, checker: checker, diag: diag)
    }
    if (!Ty.IsTyCorrect(ty)) {
        return BinaryInvalid(be)
    }
    let typeCandidates = GetBinaryOpTypeCandidates(be.op)
    if (typeCandidates.isEmpty()) {
        return BinaryInvalid(be)
    }
    ty = Ty.GetPrimitiveUpperBound(ty)
    if (let Some(tv) <- (ty as GenericsTy)) {
        if (tv.isPlaceholder) {
            match (impl.PickConstaintFromTys(tv, TypeMapToTys(typeCandidates, true), true)) {
                case MatchResult.UNIQUE =>
                    let resultTy = typeManager.TryGreedySubst(tv)
                    be.SetTy(resultTy)
                    return resultTy
                case MatchResult.AMBIGUOUS => return BinaryInvalid(be)
                case MatchResult.NONE => ()
            }
        }
    }
    if (!ty.IsNothing() && !IsBinaryCandidateKind(be.op, ty.kind)) {
        return BinaryInvalid(be)
    }
    let resultTy = BuiltinBinaryResultTy(be.op, ty, isArithmetic)
    be.SetTy(resultTy)
    return resultTy
}

internal func SynthesizeOperands(typeManager: TypeManager, be: BinaryExpr,
    synthesizer!: Option<BinaryOperandSynthesizer> = None): Option<(Ty, Ty)> {
    if (let Some(leftExpr) <- be.leftExpr) {
        if (let Some(rightExpr) <- be.rightExpr) {
            let leftTy = SynBinaryOperand(typeManager, leftExpr, synthesizer)
            let rightTy = SynBinaryOperand(typeManager, rightExpr, synthesizer)
            if (Ty.IsTyCorrect(leftTy) && Ty.IsTyCorrect(rightTy)) {
                return Some((TcReplaceIdeal(typeManager, leftExpr), TcReplaceIdeal(typeManager, rightExpr)))
            }
        }
    }
    return None
}

internal func SynArithmeticExpr(impl: TypeCheckerImpl, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Ty {
    return SynArithmeticOrRelationalExpr(impl, be, isArithmetic: true, ctx: ctx,
        synthesizer: synthesizer, checker: checker, diag: diag)
}

internal func SynRelationalExpr(impl: TypeCheckerImpl, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Ty {
    let typeManager = impl.typeManager
    let relationTy = SynArithmeticOrRelationalExpr(impl, be, isArithmetic: false, ctx: ctx,
        synthesizer: synthesizer, checker: checker, diag: diag)
    if (Ty.IsTyCorrect(relationTy)) {
        return relationTy
    }
    if (let Some(tys) <- SynthesizeOperands(typeManager, be, synthesizer: synthesizer)) {
        let leftTy = tys[0]
        let rightTy = tys[1]
        if (leftTy.IsTuple() || rightTy.IsTuple()) {
            if ((be.op == TokenKind.EQUAL || be.op == TokenKind.NOTEQ) && leftTy.IsTuple() && rightTy.IsTuple()) {
                if (CheckTupleCanEqual(typeManager, be, leftTy, rightTy, synthesizer.getOrThrow(), diag)) {
                    let boolTy = TcBoolTy()
                    be.SetTy(boolTy)
                    return boolTy
                }
            }
            return BinaryInvalid(be)
        }
    }
    return BinaryInvalid(be)
}

internal func ChkArithmeticExpr(typeManager: TypeManager, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None,
    diag!: Option<BasicDiagnosticEngine> = None): Bool {
    if (!IsBinaryOperator(be.op)) {
        return false
    }
    let targetTy = UnboxOptionType(target)
    if (!Ty.IsTyCorrect(targetTy)) {
        return false
    }
    if (be.op == TokenKind.EXP) {
        return Ty.IsTyCorrect(target) && ChkExpoExpr(typeManager, target, be, ctx: ctx, synthesizer: synthesizer,
            checker: checker, diag: diag)
    }
    let typeCandidates = GetBinaryOpTypeCandidates(be.op)
    let thisDiags = ArrayList<Diagnostic>()
    for (typeCandidate in typeCandidates) {
        let candidateTy = TypeManager.GetPrimitiveTy(typeCandidate[1])
        if (candidateTy.IsIdeal() || !typeManager.IsSubtype(candidateTy, targetTy)) {
            continue
        }
        try (ds = DiagSuppressor(diag)) {
            let leftExpr = be.leftExpr.getOrThrow()
            let rightExpr = be.rightExpr.getOrThrow()
            var isWellTyped = ChkBinaryOperand(typeManager, candidateTy, leftExpr, ctx, checker)
            isWellTyped = ChkBinaryOperand(typeManager, candidateTy, rightExpr, ctx, checker) && isWellTyped
            if (isWellTyped) {
                ds.ReportDiag()
                be.SetTy(candidateTy)
                return true
            }
            for (diagnostic in ds.GetSuppressedDiag()) {
                thisDiags.add(diagnostic)
            }
        }
    }
    if (let Some(diagValue) <- diag) {
        for (diagnostic in thisDiags) {
            diagValue.Diagnose(diagnostic).Emit()
        }
    }
    let _ = BinaryInvalid(be)
    return false
}

internal func TargetAcceptsBool(typeManager: TypeManager, target: Ty): Bool {
    let boolTy = TcBoolTy()
    return target.IsBoolean() || typeManager.IsLitBoxableType(boolTy, target)
}

internal func ChkRelationalExpr(typeManager: TypeManager, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Bool {
    if (!TargetAcceptsBool(typeManager, target)) {
        return false
    }
    let relationTy = SynArithmeticOrRelationalExpr(TypeCheckerImpl(typeManager: typeManager, diag: diag), be,
        isArithmetic: false, ctx: ctx, synthesizer: synthesizer, checker: checker, diag: diag)
    if (Ty.IsTyCorrect(relationTy) && relationTy.IsBoolean()) {
        return true
    }
    let _ = BinaryInvalid(be)
    return false
}

extend TypeChecker {
    internal func SynArithmeticOrRelationalExpr(implValue: TypeCheckerImpl, be: BinaryExpr,
        isArithmetic!: Bool = true, ctx!: Option<ASTContext> = None,
        synthesizer!: Option<BinaryOperandSynthesizer> = None,
        checker!: Option<BinaryOperandChecker> = None,
        diag!: Option<BasicDiagnosticEngine> = None): Option<Ty> {
        if (isArithmetic && be.op == TokenKind.EXP) {
            return Some(SynExpoExpr(implValue, be, ctx, synthesizer, checker, diag))
        }
        var ty = if (let Some(resultTy) <- SynBuiltinBinaryFromRight(implValue.typeManager, be, isArithmetic,
            ctx: ctx, synthesizer: synthesizer, checker: checker, diag: diag)) {
            resultTy
        } else {
            // C++ src/Sema/TypeCheckExpr/BinaryExpr.cpp:646 clears both operands before retrying from the left.
            be.Clear()
            SynBuiltinBinaryFromLeft(implValue.typeManager, be, isArithmetic, ctx: ctx,
                synthesizer: synthesizer, checker: checker, diag: diag)
        }
        if (!Ty.IsTyCorrect(ty)) {
            return Some(ty)
        }
        if (!IsBinaryOperator(be.op)) {
            return Some(TypeManager.GetInvalidTy())
        }
        let typeCandidates = GetBinaryOpTypeCandidates(be.op)
        ty = Ty.GetPrimitiveUpperBound(ty)
        if (let Some(tv) <- (ty as GenericsTy)) {
            if (tv.isPlaceholder) {
                match (implValue.PickConstaintFromTys(tv, TypeMapToTys(typeCandidates, true), true)) {
                    case MatchResult.UNIQUE =>
                        be.SetTy(implValue.typeManager.TryGreedySubst(tv))
                        return Some(be.GetTy().getOrThrow())
                    case MatchResult.AMBIGUOUS => return None
                    case MatchResult.NONE => ()
                }
            }
        }
        if (!ty.IsNothing() && !IsBinaryCandidateKind(be.op, ty.kind)) {
            return Some(TypeManager.GetInvalidTy())
        }
        let resultTy = BuiltinBinaryResultTy(be.op, ty, isArithmetic)
        be.SetTy(resultTy)
        return Some(resultTy)
    }
}
