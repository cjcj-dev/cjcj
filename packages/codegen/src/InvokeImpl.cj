package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.{OptimizationLevel, enumIndex}
import cjcj::utils.CJC_ASSERT

public func GenerateInvokeExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (chirExpr.IsInvoke()) { return GenerateInvoke(irBuilder, chirExpr) }
    return GenerateInvokeStatic(irBuilder, chirExpr)
}

private func GenerateInvoke(irBuilder: IRBuilder2, invoke: ArenaExpr): LLVMValueRef {

    let cgMod = irBuilder.GetCGModule()
    let argValues = ArrayList<CGValue>()
    let operands = invoke.GetArgs()
    for (operandIndex in 0..operands.size) {
        let arg = operands[operandIndex]
        argValues.add(cgMod.GetMappedCGValue(arg))
    }
    let objectRawValue = cgMod.GetMappedCGValue(invoke.Operand(1)).GetRawValue()
    let objectType = DeRef(invoke.Operand(1).GetType().getOrThrow())
    let instTypeArgs = invoke.GetInstantiatedTypeArgs()
    let concreteFuncType = cgMod.BuildCallSignature(invoke.GetMethodType(),
        instantiatedCount: instTypeArgs.size, isMethod: true)
    let rawFuncPtr = if (IsAutoEnvType(objectType)) {
        GenerateFuncPtrForAutoEnv(irBuilder, invoke)
    } else {
        let objectTypeInfo = irBuilder.GetTypeInfoFromObject(objectRawValue)
        GenerateFuncPtrForNonAutoEnv(irBuilder, objectTypeInfo, invoke,
            outerTypeInfoArgNeeded: concreteFuncType.IsMethodType())
    }
    let typedFuncPtr = irBuilder.CreateBitCast(rawFuncPtr,
        unsafe { LLVMPointerType(concreteFuncType.LLVMType(), 0u32) })
    let result = irBuilder.CreateCallOrInvokeWithMethodTypeInfo(concreteFuncType, typedFuncPtr, argValues,
        None, instTypeArgs)
    CJC_ASSERT(!irBuilder.HasFusedOuterTypeInfo())
    GenIRToUnboxResult(irBuilder, objectRawValue, objectType, invoke.Operand(0).TestAttr(Attribute.MUT))
    return result
}

private func GenerateFuncPtrForNonAutoEnv(irBuilder: IRBuilder2, thisTI: LLVMValueRef,
    invokeExpr: ArenaExpr, outerTypeInfoArgNeeded!: Bool = false): LLVMValueRef {
    let cgCtx = irBuilder.GetCGContext()
    if (VirtualCallCanBeHoisted(irBuilder, invokeExpr)) {
        let prepForVirtualCallBB = irBuilder.CreateAndInsertBasicBlocks(
            ArrayList<String>([GenNameForBB("prepForVirtualCall.bb")]))[0]
        invokeExpr.state.prepForVirtualCallBB = prepForVirtualCallBB
        irBuilder.CreateBr(prepForVirtualCallBB)
        irBuilder.SetInsertPoint(prepForVirtualCallBB)
    }
    let introType = invokeExpr.GetOuterType(cgCtx.declarations)
    let introTi = irBuilder.CreateTypeInfo(introType)
    let vtableOffset = invokeExpr.InvokeMethodOffset()
    let idxOfVFunc = irBuilder.GetInt64(Int64(vtableOffset))
    // The lookup call that carries the objType (VFE) metadata.
    var lookupCall = LLVMNullValue()
    let funcPtr = if (introType.GetClassDef().IsInterface()) {
        let mtableArgs = ArrayList<LLVMValueRef>()
        mtableArgs.add(thisTI)
        mtableArgs.add(introTi)
        mtableArgs.add(idxOfVFunc)
        if (outerTypeInfoArgNeeded && CanFuseOuterTypeInfoLookup(irBuilder, invokeExpr, introType)) {
            let fusedLookup = irBuilder.CallIntrinsicMTableAndOuterType(mtableArgs)
            lookupCall = fusedLookup
            irBuilder.SetFusedOuterTypeInfo(invokeExpr, irBuilder.CreateExtractValue(fusedLookup, 1u32))
            irBuilder.CreateExtractValue(fusedLookup, 0u32)
        } else {
            lookupCall = irBuilder.CallIntrinsicMTable(mtableArgs)
            lookupCall
        }
    } else {
        let vtableSizeOfIntroType = GetVTableSizeOf(introType)
        CJC_ASSERT(vtableSizeOfIntroType > 0)
        let rawPtr = irBuilder.CallIntrinsicGetVTableFunc(thisTI, irBuilder.GetInt64(vtableSizeOfIntroType - 1),
            idxOfVFunc, introTi)
        LLVMSetInstructionMetadata(irBuilder.GetLLVMContext(), rawPtr, "IntroType",
            LLVMCreateMDTupleFromString(irBuilder.GetLLVMContext(), ArenaQualifiedName(introType)))
        lookupCall = rawPtr
        rawPtr
    }
    let ctx = irBuilder.GetLLVMContext()
    LLVMSetInstructionMetadata(ctx, lookupCall, "objType", LLVMCreateMDTuple(ctx, UnwindGenericRelateType(ctx, introType)))
    // This lookup consumes the TypeInfo of a live object. Do not expand
    // hoistable lookups or duplicate the outer lookup on the split path.
    let level = cgCtx.GetCompileOptions().optimizationLevel
    if (introType.GetClassDef().IsInterface() && invokeExpr.state.prepForVirtualCallBB.isNull() &&
        (level == OptimizationLevel.O2 || level == OptimizationLevel.O3)) {
        LLVMSetInstructionMetadata(ctx, lookupCall, "cj.object.mtable", cgCtx.GetEmptyMDTuple())
    }
    let prepForVirtualCallBB = invokeExpr.state.prepForVirtualCallBB
    if (!prepForVirtualCallBB.isNull()) {
        cgCtx.AddVirtualCallInfo4LICM(irBuilder.GetInsertCGFunction().getOrThrow(),
            VirtualCallInfo4LICM(prepForVirtualCallBB, funcPtr, invokeExpr.GetThisType(fromObj: false).getOrThrow(), introType,
                vtableOffset))
        let prepForVirtualCallEndBB = irBuilder.CreateAndInsertBasicBlocks(
            ArrayList<String>([GenNameForBB("prepForVirtualCall.end")]))[0]
        irBuilder.CreateBr(prepForVirtualCallEndBB)
        irBuilder.SetInsertPoint(prepForVirtualCallEndBB)
    }
    return funcPtr
}

// One runtime lookup may serve both the interface method pointer and the
// outer TypeInfo argument only where CreateOuterTypeInfo would otherwise emit
// cj.get.method.outertype for this same Invoke/TryInvoke with identical
// operands: receiver TypeInfo from the same object (GetThisParam is
// GetObject), the same interface TypeInfo and method offset. InvokeStatic,
// AutoEnv receivers and LICM-prepared sites keep the original two lookups.
// Each execution still performs its own runtime lookup; nothing is cached.
private func CanFuseOuterTypeInfoLookup(irBuilder: IRBuilder2, invokeExpr: ArenaExpr,
    introType: ArenaTypeRef): Bool {
    if (!invokeExpr.state.prepForVirtualCallBB.isNull()) {
        return false
    }
    match (invokeExpr.AsInvoke()) {
        case Some(invoke) =>
            if (DeRef(invoke.Operand(1).GetType().getOrThrow()).IsAutoEnv()) {
                return false
            }
        case None => return false
    }
    return irBuilder.GetCGContext().GetCGPkgContext().NeedOuterTypeInfo(introType)
}

private func VirtualCallCanBeHoisted(irBuilder: IRBuilder2, callExprWrapper: ArenaExpr): Bool {
    let options = irBuilder.GetCGContext().GetCompileOptions()
    if (enumIndex(options.optimizationLevel) < enumIndex(OptimizationLevel.O2)) {
        return false
    }
    return callExprWrapper.GetThisType(fromObj: false).getOrThrow().IsGeneric()
}

private func GenerateFuncPtrForAutoEnv(irBuilder: IRBuilder2, invoke: ArenaExpr): LLVMValueRef {
    let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw), 0u32) }
    let methodIdx = GetMethodIdxInAutoEnvObject(invoke.GetMethodName())
    let objectRawValue = irBuilder.GetCGModule().GetMappedCGValue(invoke.Operand(1)).GetRawValue()
    let payload = irBuilder.GetPayloadFromObject(objectRawValue)
    let typedPayload = irBuilder.CreateBitCast(payload, unsafe { LLVMPointerType(i8PtrTy, 1u32) },
        name: "virtualFPtr")
    let indices = ArrayList<LLVMValueRef>()
    indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(irBuilder.GetLLVMContext().raw), methodIdx, 0) })
    let virtualPtr = irBuilder.CreateRawGEP(i8PtrTy, typedPayload, indices, name: "virtualFPtr")
    let loadInst = irBuilder.CreateLoad(i8PtrTy, virtualPtr)
    LLVMSetInstructionMetadata(irBuilder.GetLLVMContext(), loadInst, "invariant.load",
        LLVMCreateMDTuple(irBuilder.GetLLVMContext(), ArrayList<LLVMMetadataRef>()))
    return loadInst
}

internal func GenIRToUnboxResult(irBuilder: IRBuilder2, thisValue: LLVMValueRef, receiverType: ArenaTypeRef,
    isMut: Bool): Unit {
    let cgCtx = irBuilder.GetCGModule().GetCGContext()
    let originalNonRefVal = cgCtx.GetOriginalNonRefValOfBoxedValue(thisValue)
    if (originalNonRefVal.isNone() || !isMut) {
        return
    }

    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>(["handle_boxed", "handle_end"]))
    let handleBoxedBB = blocks[0]
    let handleEndBB = blocks[1]
    let thisValueTI = irBuilder.GetTypeInfoFromObject(thisValue)
    irBuilder.CreateCondBr(irBuilder.CreateTypeInfoIsReferenceCall(thisValueTI), handleEndBB, handleBoxedBB)

    irBuilder.SetInsertPoint(handleBoxedBB)
    let originalValue = originalNonRefVal.getOrThrow()
    let basePtr = cgCtx.GetBasePtrOf(originalValue).getOrThrow()
    let sizeOfTI = irBuilder.GetSizeFromTypeInfo(thisValueTI)
    irBuilder.CallGCWriteGeneric(basePtr, originalValue, thisValue, sizeOfTI,
        writeKind: RegionWriteKind(receiverType.StripAllRefs()))
    irBuilder.CreateBr(handleEndBB)

    irBuilder.SetInsertPoint(handleEndBB)
}

private func GetVTableSizeOf(ownerTy: ArenaTypeRef): Int64 {
    if (let Some(classTy) <- (ownerTy.StripAllRefs().AsClassType())) {
        let classDef = classTy.GetClassDef()
        if (classDef.IsInterface()) {
            return 0
        }
        var count: Int64 = 0
        var current: Option<ArenaDefinition> = classDef
        while (let Some(def) <- current) {
            count++
            current = def.GetSuperClassDef()
        }
        return count
    }
    return 1
}

private func GenerateInvokeStatic(irBuilder: IRBuilder2, invokeStatic: ArenaExpr): LLVMValueRef {

    let cgMod = irBuilder.GetCGModule()
    let argValues = ArrayList<CGValue>()
    let operands = invokeStatic.GetArgs()
    for (operandIndex in 0..operands.size) {
        let arg = operands[operandIndex]
        argValues.add(cgMod.GetMappedCGValue(arg))
    }
    let thisTI = cgMod.GetMappedCGValue(invokeStatic.Operand(1)).GetRawValue()
    let rawFuncPtr = GenerateFuncPtrForNonAutoEnv(irBuilder, thisTI, invokeStatic)
    let instTypeArgs = invokeStatic.GetInstantiatedTypeArgs()
    let concreteFuncType = cgMod.BuildCallSignature(invokeStatic.GetMethodType(),
        instantiatedCount: instTypeArgs.size, isMethod: true, isStatic: true)
    let typedFuncPtr = irBuilder.CreateBitCast(rawFuncPtr,
        unsafe { LLVMPointerType(concreteFuncType.LLVMType(), 0u32) })
    return irBuilder.CreateCallOrInvokeWithMethodTypeInfo(concreteFuncType, typedFuncPtr, argValues, None,
        instTypeArgs, thisTypeInfoArg: Some(thisTI))
}
