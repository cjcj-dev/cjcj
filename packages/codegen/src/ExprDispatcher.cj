package cjcj::codegen

import cjcj::chir.Constant
import cjcj::chir.BinaryExpression
import cjcj::chir.Expression
import cjcj::chir.ExprMajorKind
import cjcj::chir.UnaryExpression

public func DispatchExpression(irBuilder: IRBuilder2, chirExpr: Expression): LLVMValueRef {
    if (let Some(chirConst) <- (chirExpr as Constant)) {
        return HandleConstantExpression(irBuilder, chirConst)
    }
    let major = chirExpr.GetExprMajorKind()
    if (major == ExprMajorKind.TERMINATOR) {
        return HandleTerminatorExpression(irBuilder, chirExpr)
    }
    if (major == ExprMajorKind.UNARY_EXPR) {
        if (let Some(unaryExpr) <- (chirExpr as UnaryExpression)) {
            return HandleUnaryExpression(irBuilder, CHIRUnaryExprWrapper(unaryExpr))
        }
        return HandleUnaryExpression(irBuilder, CHIRUnaryExprWrapper(UnaryExpression(chirExpr.GetExprKind(),
            chirExpr.GetOperand(0), chirExpr.GetParentBlock())))
    }
    if (major == ExprMajorKind.BINARY_EXPR) {
        if (let Some(binaryExpr) <- (chirExpr as BinaryExpression)) {
            return HandleBinaryExpression(irBuilder, CHIRBinaryExprWrapper(binaryExpr))
        }
        return HandleBinaryExpression(irBuilder, CHIRBinaryExprWrapper(BinaryExpression(chirExpr.GetExprKind(),
            chirExpr.GetOperand(0), chirExpr.GetOperand(1), chirExpr.GetParentBlock())))
    }
    if (major == ExprMajorKind.MEMORY_EXPR) {
        return HandleMemoryExpression(irBuilder, chirExpr)
    }
    return HandleOthersExpression(irBuilder, chirExpr)
}
