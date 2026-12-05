package cjcj::codegen

import cjcj::chir.*

public func GenerateBooleanOperation(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (chirExpr.OperandCount() < 2) {
        return LLVMNullValue()
    }
    let leftOperand = chirExpr.Operand(0)
    let rightOperand = chirExpr.Operand(1)
    let kind = chirExpr.GetOpKind()
    if (let Some(leftTy) <- leftOperand.GetType()) {
        if ((leftTy.IsUnit() || leftTy.IsNothing()) && kind == ExprKind.EQUAL) {
            return irBuilder.GetTrue()
        }
        if ((leftTy.IsUnit() || leftTy.IsNothing()) && kind == ExprKind.NOTEQUAL) {
            return irBuilder.GetFalse()
        }
    }
    let leftValue = irBuilder.GetCGModule().GetMappedCGValue(leftOperand)
    let rightValue = irBuilder.GetCGModule().GetMappedCGValue(rightOperand)
    var rightRawValue = rightValue.GetRawValue()
    if (let Some(leftTy) <- leftOperand.GetType()) {
        if (let Some(rightTy) <- rightOperand.GetType()) {
            if ((leftTy.IsInteger() || leftTy.IsBoolean() || leftTy.IsRune()) &&
                (rightTy.IsInteger() || rightTy.IsBoolean() || rightTy.IsRune()) && !leftTy.IsEqual(rightTy)) {
                let targetType = CGType.GetOrCreate(irBuilder.GetCGModule(), leftTy).GetLLVMType()
                rightRawValue = CastValueToType(irBuilder, rightRawValue, rightTy, leftTy, targetType)
            }
        }
    }
    if (let Some(leftTy) <- leftOperand.GetType()) {
        if (leftTy.IsFloat() && kind == ExprKind.NOTEQUAL) {
            return irBuilder.CreateFCmpUNE(leftValue.GetRawValue(), rightRawValue, name: "fcmpune")
        }
    }
    return irBuilder.CreateBinaryTyped(kind, leftValue.GetRawValue(), rightRawValue, leftOperand.GetType(),
        chirExpr.ResultType(), name: ExprKindName(chirExpr.GetOpKind()))
}

public func IsBooleanBinaryExprKind(kind: ExprKind): Bool {
    return kind == ExprKind.LT || kind == ExprKind.GT || kind == ExprKind.LE || kind == ExprKind.GE ||
        kind == ExprKind.EQUAL || kind == ExprKind.NOTEQUAL
}
