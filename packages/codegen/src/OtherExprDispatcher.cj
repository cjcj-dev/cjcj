package cjcj::codegen

import cjcj::chir.*
import std.collection.ArrayList

public func HandleStructedControlFlowExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (chirExpr.Kind() == ExprKind.LAMBDA) {
        if (let Some(resultTy) <- chirExpr.ResultType()) {
            return unsafe { LLVMConstNull(irBuilder.GetCGModule().GetArenaCGType(resultTy).GetLLVMType()) }
        }
    }
    return LLVMNullValue()
}

public func HandleOthersExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let kind = chirExpr.Kind()
    if (kind == ExprKind.START_REGION || kind == ExprKind.END_REGION) {
        let name = if (kind == ExprKind.START_REGION) { "CJ_MCC_StartLocalRegion" } else { "CJ_MCC_EndLocalRegion" }
        let call = irBuilder.CallIntrinsicFunction(unsafe { LLVMVoidTypeInContext(irBuilder.GetLLVMContext().raw) },
            name, ArrayList<CGValue>(), ArrayList<String>())
        if (kind == ExprKind.END_REGION) { unsafe { LLVMSelfhostMarkNoTail(call) } }
        return LLVMNullValue()
    }
    if (kind == ExprKind.LAMBDA) {
        return GenerateLambdaExpression(irBuilder, chirExpr)
    }
    if (kind == ExprKind.GET_INSTANTIATE_VALUE) {
        if (let Some(resultTy) <- chirExpr.ResultType()) {
            return unsafe { LLVMConstNull(irBuilder.GetCGModule().GetArenaCGType(resultTy).GetLLVMType()) }
        }
        return LLVMNullValue()
    }
    if (kind == ExprKind.APPLY || kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC ||
        kind == ExprKind.FIELD || (kind == ExprKind.CLASS_STATIC_CAST || kind == ExprKind.NUMERIC_CAST) || kind == ExprKind.TUPLE ||
        kind == ExprKind.VARRAY || kind == ExprKind.VARRAY_BUILDER || kind == ExprKind.INTRINSIC ||
        kind == ExprKind.RAW_ARRAY_LITERAL_INIT || kind == ExprKind.RAW_ARRAY_ALLOCATE ||
        kind == ExprKind.RAW_ARRAY_INIT_BY_VALUE || kind == ExprKind.INSTANCEOF || kind == ExprKind.SPAWN ||
        kind == ExprKind.GET_EXCEPTION || kind == ExprKind.BOX || kind == ExprKind.UNBOX_TO_VALUE ||
        kind == ExprKind.CAST_TO_GENERIC || kind == ExprKind.CAST_TO_CONCRETE ||
        kind == ExprKind.UNBOX_TO_REF || kind == ExprKind.GET_RTTI || kind == ExprKind.GET_RTTI_STATIC ||
        kind == ExprKind.INLINE_ASM) {
        irBuilder.EmitLocation(chirExpr)
    }
    if (kind == ExprKind.APPLY) {
        irBuilder.EmitLocation(chirExpr)
        return EmitCallLikeExpression(irBuilder, chirExpr)
    }
    if (kind == ExprKind.INVOKE) {
        irBuilder.EmitLocation(chirExpr)
        return GenerateInvokeExpression(irBuilder, chirExpr)
    }
    if (kind == ExprKind.INVOKESTATIC) {
        irBuilder.EmitLocation(chirExpr)
        return GenerateInvokeExpression(irBuilder, chirExpr)
    }
    if (kind == ExprKind.RAW_ARRAY_ALLOCATE) {
        return GenerateRawArrayAllocate(irBuilder, chirExpr)
    }
    if (kind == ExprKind.RAW_ARRAY_LITERAL_INIT) {
        return GenerateRawArrayLiteralInit(irBuilder, chirExpr)
    }
    if (kind == ExprKind.RAW_ARRAY_INIT_BY_VALUE) {
        return GenerateRawArrayInitByValue(irBuilder, chirExpr)
    }
    if (kind == ExprKind.TUPLE) {
        return GenerateTupleOrAggregateExpression(irBuilder, chirExpr)
    }
    if (kind == ExprKind.VARRAY) {
        return GenerateVArray(irBuilder, chirExpr)
    }
    if (kind == ExprKind.VARRAY_BUILDER) {
        return GenerateVArrayBuilder(irBuilder, chirExpr)
    }
    if (kind == ExprKind.FIELD || kind == ExprKind.FIELD_BY_NAME) {
        return GenerateFieldExpression(irBuilder, chirExpr)
    }
    if (kind == ExprKind.CLASS_STATIC_CAST || kind == ExprKind.NUMERIC_CAST) {
        return HandleTypecastExpr(irBuilder, chirExpr)
    }
    if (kind == ExprKind.BOX || kind == ExprKind.UNBOX_TO_VALUE ||
        kind == ExprKind.CAST_TO_GENERIC || kind == ExprKind.CAST_TO_CONCRETE ||
        kind == ExprKind.UNBOX_TO_REF) {
        return EmitTypeCastExpression(irBuilder, chirExpr)
    }
    if (kind == ExprKind.DEBUGEXPR) {
        return HandleDebugExpr(irBuilder, chirExpr)
    }
    if (kind == ExprKind.GET_EXCEPTION) {
        return irBuilder.CallExceptionIntrinsicGetExceptionValue()
    }
    if (kind == ExprKind.INTRINSIC) {
        irBuilder.EmitLocation(chirExpr)
        return GenerateIntrinsic(irBuilder, chirExpr)
    }
    if (kind == ExprKind.GET_RTTI || kind == ExprKind.GET_RTTI_STATIC) {
        return GenerateRTTIExpression(irBuilder, chirExpr)
    }
    if (kind == ExprKind.INSTANCEOF) {
        return GenerateInstanceOf(irBuilder, chirExpr)
    }
    if (kind == ExprKind.SPAWN) {
        return GenerateSpawn(irBuilder, chirExpr)
    }
    if (kind == ExprKind.INLINE_ASM) {
        return GenerateInlineAsm(irBuilder, chirExpr)
    }
    return LLVMNullValue()
}

public func HandleDebugExpr(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let debug = chirExpr
    let cgMod = irBuilder.GetCGModule()
    let cgVal = cgMod.GetMappedCGValue(debug.Operand(0))
    let rawVal = cgVal.GetRawValue()
    let rawType = unsafe { LLVMTypeOf(rawVal) }
    if (unsafe { LLVMGetTypeKind(rawType) } != 0 && unsafe { LLVMIsAGlobalObject(rawVal) }.isNull()) {
        let identifier = debug.DebugName()
        try (nameCString = unsafe { LibC.mallocCString(identifier) }.asResource()) {
            unsafe { LLVMSetValueName2(rawVal, nameCString.value, UIntNative(identifier.size)) }
        }
    }
    if (!irBuilder.GetCGContext().GetCompileOptions().enableCompileDebug) {
        return LLVMNullValue()
    }
    let ty = DeRef(debug.Operand(0).GetType().getOrThrow())
    let isBoxClass = ty.IsClass() && ty.decls.pkg.IsCapturedClass(ty.row.defId)
    let hasSize = cgMod.GetArenaCGType(ty).GetSize().isSome()
    if (!IsReferenceType(ty, cgMod) && hasSize && ty.IsGenericRelated()) {
        irBuilder.CreateBoxedValueForValueType(debug, cgVal)
    } else if (debug.Operand(0).IsParameter()) {
        irBuilder.CreateValuePointer(debug, cgVal)
    } else if (unsafe { LLVMIsAAllocaInst(cgVal.GetRawValue()) }.isNull()) {
        irBuilder.CreateLocalVarPointer(debug, cgVal)
    } else if (isBoxClass) {
        irBuilder.CreateUnBoxDeclare(debug, cgVal)
    } else {
        irBuilder.EmitDeclare(debug)
    }
    return rawVal
}

private func HandleTypecastExpr(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let typeCast = chirExpr
    return GenerateTypeCast(irBuilder, typeCast)
}

private func GenerateRTTIExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(irBuilder.GetLLVMContext())
    if (let Some(getRTTI) <- chirExpr.OfKind(ExprKind.GET_RTTI)) {
        let objectValue = irBuilder.GetCGModule().GetMappedCGValue(getRTTI.Operand(0)).GetRawValue()
        let typeInfo = irBuilder.GetTypeInfoFromObject(objectValue)
        return irBuilder.CreateBitCast(typeInfo, typeInfoPtrType)
    }
    if (let Some(getRTTIStatic) <- chirExpr.OfKind(ExprKind.GET_RTTI_STATIC)) {
        return irBuilder.CreateBitCast(irBuilder.CreateTypeInfo(getRTTIStatic.TypeArg(0)),
            typeInfoPtrType, name: "static.ti")
    }
    return LLVMNullValue()
}
