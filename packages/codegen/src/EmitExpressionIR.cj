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
    var resultType = if (let Some(valueType) <- resultValue.GetType()) {
        cgMod.GetCGTypeForExpressionResult(valueType, chirExpr)
    } else {
        CGType(cgMod, cgMod.GetCGContext(), Type(TypeKind.TYPE_INVALID))
    }
    if (let Some(valueType) <- resultValue.GetType()) {
        if (ShouldUsePointerResultCGType(valueType, resultType, rawRet)) {
            let rawRetTy = unsafe { LLVMTypeOf(rawRet) }
            let addrspace = unsafe { LLVMGetPointerAddressSpace(rawRetTy) }
            let refTy = cgMod.GetCGContext().GetCHIRBuilder().context.GetRefTy(valueType)
            resultType = CGType.GetOrCreate(cgMod, refTy, extraInfo: TypeExtraInfo(addrspace))
        }
    }
    let sretResult = IsSRetResult(irBuilder, chirExpr, resultValue.id)
    return cgMod.ValueFromProducer(rawRet, resultType, sretResult)
}

private func ShouldUsePointerResultCGType(valueType: Type, resultType: CGType, rawRet: LLVMValueRef): Bool {
    if (valueType.IsRef() || valueType.IsGeneric()) {
        return false
    }
    let rawRetTy = unsafe { LLVMTypeOf(rawRet) }
    if (rawRetTy.isNull() || unsafe { LLVMGetTypeKind(rawRetTy) } != 12) {
        return false
    }
    return !resultType.IsReference() && !IsOptionLikeRefCGType(resultType)
}

private func IsOptionLikeRefCGType(cgType: CGType): Bool {
    if (let Some(enumCGType) <- (cgType as CGEnumType)) {
        return enumCGType.IsOptionLikeRef()
    }
    return false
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
