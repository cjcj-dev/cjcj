package cjcj::codegen

import cjcj::chir.*

public func HandleConstantExpression(irBuilder: IRBuilder2, chirConst: ArenaExpr): LLVMValueRef {
    if (let Some(resultTy) <- chirConst.ResultType()) {
        return irBuilder.CreateLiteralValue(chirConst.Operand(0), resultTy)
    }
    return LLVMNullValue()
}

public func HandleLiteralValue(irBuilder: IRBuilder2, chirLiteral: LiteralValue): LLVMValueRef {
    return irBuilder.CreateLiteralValue(chirLiteral, chirLiteral.GetType().getOrThrow())
}
