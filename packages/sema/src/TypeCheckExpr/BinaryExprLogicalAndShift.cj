package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::sema.Desugar.*

internal func SynLogicalExpr(_: TypeManager, be: BinaryExpr,
    checker!: Option<BinaryOperandChecker> = None): Ty {
    let check = checker ?? return BinaryInvalid(be)
    var ok = true
    if (let Some(leftExpr) <- be.leftExpr) {
        let leftOk = check(TcBoolTy(), leftExpr)
        ok = leftOk && ok
    } else {
        ok = false
    }
    if (let Some(rightExpr) <- be.rightExpr) {
        let rightOk = check(TcBoolTy(), rightExpr)
        ok = rightOk && ok
    } else {
        ok = false
    }
    if (ok) {
        let boolTy = TcBoolTy()
        be.SetTy(boolTy)
        return boolTy
    }
    return BinaryInvalid(be)
}

internal func SynShiftExpr(typeManager: TypeManager, be: BinaryExpr,
    synthesizer!: Option<BinaryOperandSynthesizer> = None): Ty {
    if (let Some(tys) <- SynthesizeOperands(typeManager, be, synthesizer: synthesizer)) {
        let leftTy = tys[0]
        let rightTy = tys[1]
        if ((leftTy.IsIntegerSubType() || leftTy.IsNothing()) && (rightTy.IsIntegerSubType() || rightTy.IsNothing())) {
            be.SetTy(leftTy)
            return leftTy
        }
    }
    return BinaryInvalid(be)
}

private func ClearCheckedChainOperand(operand: Expr, logical: Bool): Unit {
    if (let Some(binary) <- (operand as BinaryExpr)) {
        let sameFamily = if (logical) { IsLogicalOperator(binary.op) } else { IsShiftOperator(binary.op) }
        if (sameFamily && binary.desugarExpr.isNone()) {
            binary.ClearForOperandCheck()
            return
        }
    }
    operand.Clear()
}

internal func ChkLogicalExpr(typeManager: TypeManager, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, checker!: Option<BinaryOperandChecker> = None): Bool {
    if (!TargetAcceptsBool(typeManager, target)) {
        let _ = BinaryInvalid(be)
        return false
    }
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        let _ = BinaryInvalid(be)
        return false
    }
    let boolTy = TcBoolTy()
    let leftExpr = be.leftExpr.getOrThrow()
    let rightExpr = be.rightExpr.getOrThrow()
    ClearCheckedChainOperand(leftExpr, true)
    ClearCheckedChainOperand(rightExpr, true)
    let leftOk = ChkBinaryOperand(typeManager, boolTy, leftExpr, ctx, checker)
    let rightOk = ChkBinaryOperand(typeManager, boolTy, rightExpr, ctx, checker)
    if (leftOk && rightOk) {
        be.SetTy(boolTy)
        return true
    }
    let _ = BinaryInvalid(be)
    return false
}

internal func ChkShiftExpr(typeManager: TypeManager, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None): Bool {
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        let _ = BinaryInvalid(be)
        return false
    }
    let leftExpr = be.leftExpr.getOrThrow()
    let rightExpr = be.rightExpr.getOrThrow()
    ClearCheckedChainOperand(leftExpr, false)
    rightExpr.Clear()
    let leftOk = ChkBinaryOperand(typeManager, target, leftExpr, ctx, checker)
    let leftTy = leftExpr.GetTy() ?? TypeManager.GetInvalidTy()
    let rightTy = SynBinaryOperand(typeManager, rightExpr, synthesizer)
    if (!leftOk || !Ty.IsTyCorrect(rightTy)) {
        let _ = BinaryInvalid(be)
        return false
    }
    let concreteLeftTy = Ty.GetPrimitiveUpperBound(TcReplaceIdeal(typeManager, leftExpr))
    let concreteRightTy = Ty.GetPrimitiveUpperBound(TcReplaceIdeal(typeManager, rightExpr))
    if (IsBinaryCandidateTy(be.op, concreteLeftTy) && IsBinaryCandidateTy(be.op, concreteRightTy)) {
        be.SetTy(leftTy)
        return true
    }
    let _ = BinaryInvalid(be)
    return false
}
