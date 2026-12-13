package cjcj::codegen

public func HandleConstantExpression(irBuilder: IRBuilder2, chirConst: ArenaExpr): LLVMValueRef {
    if (let Some(resultTy) <- chirConst.ResultType()) {
        return irBuilder.CreateLiteralValue(chirConst.Operand(0), resultTy)
    }
    return LLVMNullValue()
}
