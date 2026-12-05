package cjcj::codegen

import cjcj::chir.*

public func DispatchExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (chirExpr.Kind() == ExprKind.CONSTANT) { return HandleConstantExpression(irBuilder, chirExpr) }
    return match (chirExpr.MajorKind()) {
        case ExprMajorKind.TERMINATOR => HandleTerminatorExpression(irBuilder, chirExpr)
        case ExprMajorKind.UNARY_EXPR => HandleUnaryExpression(irBuilder, chirExpr)
        case ExprMajorKind.BINARY_EXPR => HandleBinaryExpression(irBuilder, chirExpr)
        case ExprMajorKind.MEMORY_EXPR => HandleMemoryExpression(irBuilder, chirExpr)
        case _ => HandleOthersExpression(irBuilder, chirExpr)
    }
}
