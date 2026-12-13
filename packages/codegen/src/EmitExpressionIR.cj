package cjcj::codegen

import cjcj::chir.*

func EmitOneExpression(cgMod: CGModule, irBuilder: IRBuilder2, expr: ArenaExpr,
    block: LLVMBasicBlockRef, fn: Function): LLVMValueRef {
    if (cgMod.GetCGContext().IsLineInfoEnabled() && let Some(di) <- cgMod.GetDIBuilder()) {
        let loc = di.CreateDILoc(block, expr.GetDebugLocation(), expr.Kind(), Some(fn))
        unsafe { LLVMSetCurrentDebugLocation2(irBuilder.GetBuilder().raw, loc) }
    }
    irBuilder.SetArenaExpression(expr)
    if (cgMod.GetCGContext().GetCompileOptions().enableCompileDebug) {
        irBuilder.CreateLoadInstForParameter(expr)
    }
    return DispatchExpression(irBuilder, expr)
}

func GetExpressionResult(cgMod: CGModule, irBuilder: IRBuilder2, chirExpr: ArenaExpr,
    resultValue: ArenaVal, rawRet: LLVMValueRef): CGValue {
    let sretResult = IsSRetResult(irBuilder, chirExpr, resultValue.id)
    let id = resultValue.TypeId()
    if (id == ARENA_INVALID_ID) { return CGValue(rawRet, None, isSRetArg: sretResult) }
    var resultType = cgMod.GetCGTypeForExpressionResult(id, chirExpr)
    let rawTy = unsafe { LLVMTypeOf(rawRet) }
    let kind = cgMod.GetArenaTypeLayouts().declarations.TypeRow(id).typeKind
    if (kind != TypeKind.TYPE_REFTYPE && kind != TypeKind.TYPE_GENERIC &&
        !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 12 &&
        !resultType.IsReference() && !resultType.IsOptionLikeRef()) {
        let refTy = cgMod.GetCGContext().GetCHIRBuilder().context.GetRefTy(cgMod.BodyType(id))
        resultType = cgMod.GetArenaCGType(refTy, addrSpace: unsafe { LLVMGetPointerAddressSpace(rawTy) })
    }
    return cgMod.ValueFromProducer(rawRet, resultType, sretResult)
}

private func IsSRetResult(irBuilder: IRBuilder2, chirExpr: ArenaExpr, resultId: ValId): Bool {
    if (let Some(cgFunc) <- irBuilder.GetInsertCGFunction()) {
        if (!cgFunc.IsSRet()) {
            return false
        }
        if (let Some(value) <- chirExpr.state.ReturnValue()) { return value.id == resultId }
    }
    return false
}
