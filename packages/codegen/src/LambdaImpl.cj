package cjcj::codegen

public func GenerateLambdaExpression(irBuilder: IRBuilder2, lambdaExpr: ArenaExpr): LLVMValueRef {
    let _ = irBuilder
    let id = ArenaCodeGenString(lambdaExpr.state.reader, UInt32(lambdaExpr.PayloadWord(1)))
    throw IllegalStateException("ClosureConversion did not lower lambda before codegen: " + id)
}
