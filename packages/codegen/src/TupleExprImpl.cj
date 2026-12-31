package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.OptimizationLevel
import cjcj::utils.{OverflowStrategy}

public func GenerateTupleOrAggregateExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (let Some(resultTy) <- chirExpr.ResultType()) {
        let resultCGType = irBuilder.GetCGModule().GetArenaCGType(resultTy)
        if (resultTy.IsEnum()) {
            if (resultCGType.IsCommonEnum()) {
                return GenerateCommonEnum(irBuilder, chirExpr)
            }
            if (resultCGType.IsOptionLikeT()) {
                return GenerateOptionLikeTEnum(irBuilder, chirExpr, resultTy)
            }
            if (resultCGType.IsOptionLikeRef()) {
                return GenerateOptionLikeRefEnum(irBuilder, chirExpr, resultTy)
            }
            if (resultCGType.IsOptionLikeStructNiche()) {
                return GenerateStructNicheEnum(irBuilder, chirExpr, resultCGType)
            }
            if (resultCGType.IsOptionLikeNonRef()) {
                return GenerateOptionLikeNonRefEnum(irBuilder, chirExpr, resultTy, resultCGType)
            }
            if (resultCGType.IsZeroSizeEnum()) {
                return irBuilder.CreateEntryAlloca(resultCGType, name: "enum.val")
            }
            if (resultCGType.IsAllAssociatedValuesAreNonRef()) {
                return GenerateAssociatedNonRefEnum(irBuilder, chirExpr, resultCGType)
            }
            if (resultCGType.IsTrivial()) {
                return LLVMNullValue()
            }
        }
        if (resultTy.StripAllRefs().IsTuple()) {
            return GenerateNativeTuple(irBuilder, chirExpr)
        }
        if (resultTy.StripAllRefs().IsStruct()) {
            return GenerateNativeStruct(irBuilder, chirExpr, resultTy, resultCGType)
        }
        return GenerateAggregateValue(irBuilder, chirExpr, resultCGType)
    }
    return LLVMNullValue()
}

private func GenerateNativeTuple(irBuilder: IRBuilder2, tupleExpr: ArenaExpr): LLVMValueRef {
    let resultTy = tupleExpr.ResultType().getOrThrow()
    let resultCGType = irBuilder.GetCGModule().GetArenaCGType(resultTy)
    let constantTuple = IsConstantTuple(tupleExpr)
    if (constantTuple[0]) {
        let constants = ArrayList<LLVMValueRef>()
        var constantIdx: Int64 = 0
        while (constantIdx < tupleExpr.OperandCount()) {
            let raw = irBuilder.GetCGModule().GetMappedCGValue(tupleExpr.Operand(constantIdx)).GetRawValue()
            if (!unsafe { LLVMIsAGlobalVariable(raw) }.isNull()) {
                constants.add(unsafe { LLVMGetInitializer(raw) })
            } else {
                constants.add(raw)
            }
            constantIdx++
        }
        var constVal = LLVMNullValue()
        if (constants.isEmpty()) {
            constVal = unsafe { LLVMConstNamedStruct(resultCGType.GetLLVMType(), CPointer<LLVMValueRef>(), 0u32) }
        } else {
            try (valuePtr = LibC.malloc<LLVMValueRef>(count: constants.size).asResource()) {
                var idx: Int64 = 0
                while (idx < constants.size) {
                    unsafe { (valuePtr.value + idx).write(constants[idx]) }
                    idx++
                }
                constVal = unsafe { LLVMConstNamedStruct(resultCGType.GetLLVMType(), valuePtr.value,
                    UInt32(constants.size)) }
            }
        }
        return irBuilder.GetCGModule().GetOrCreateGlobalVariable(constVal, constantTuple[1], true)
    }
    let homes = tupleExpr.state.homes
    let resultValue = homes.flatMap({ plan => plan.TakeStorage(tupleExpr) }) ?? irBuilder.CreateEntryAlloca(resultCGType)
    let resultAddr = CGValue(resultValue, GetRefCGType(irBuilder, resultTy))
    var idx: Int64 = 0
    while (idx < tupleExpr.OperandCount()) {
        if (let Some(plan) <- homes && plan.IsPlacedOperand(tupleExpr, idx)) {
            idx++
            continue
        }
        let operand = tupleExpr.Operand(idx)
        let operandValue = irBuilder.GetCGModule().GetMappedCGValue(operand)
        let fieldAddr = irBuilder.CreateGEP(resultAddr, ArrayList<UInt64>([UInt64(idx)]))
        let resultValueType = unsafe { LLVMTypeOf(resultValue) }
        if (unsafe { LLVMGetPointerAddressSpace(resultValueType) } == 1u32) {
            irBuilder.GetCGContext().SetBasePtr(fieldAddr.GetRawValue(), resultValue)
        }
        irBuilder.CreateStore(operandValue, fieldAddr)
        idx++
    }
    return resultValue
}

private func GenerateNativeStruct(irBuilder: IRBuilder2, chirExpr: ArenaExpr, _: ArenaTypeRef,
    resultCGType: ArenaCGType): LLVMValueRef {
    let homes = chirExpr.state.homes
    let resultValue = homes.flatMap({ plan => plan.TakeStorage(chirExpr) }) ??
        irBuilder.CreateEntryAlloca(resultCGType, name: "struct")
    let containedTypes = resultCGType.GetContainedTypes()
    var idx: Int64 = 0
    while (idx < chirExpr.OperandCount()) {
        if (let Some(plan) <- homes && plan.IsPlacedOperand(chirExpr, idx)) {
            idx++
            continue
        }
        let operandValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(idx))
        if (idx < containedTypes.size) {
            let fieldTy = containedTypes[idx].GetOriginal()
            let physical = resultCGType.layout.PhysicalFieldIndex(UInt32(idx))
            let fieldPtr = irBuilder.CreateStructGEP(resultCGType.GetLLVMType(), resultValue, physical,
                name: "struct.field")
            let fieldAddr = CGValue(fieldPtr, GetRefCGType(irBuilder, fieldTy))
            CreateTypedStoreForAddress(irBuilder, operandValue, fieldAddr)
        }
        idx++
    }
    return resultValue
}

private func GenerateAssociatedNonRefEnum(irBuilder: IRBuilder2, chirExpr: ArenaExpr,
    enumCGType: ArenaCGType): LLVMValueRef {
    let i8Type = unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) }
    irBuilder.EmitLocation(chirExpr)
    let enumValue = irBuilder.CreateEntryAlloca(enumCGType, name: "enum.val")
    let casted = irBuilder.CreateBitCast(enumValue, unsafe { LLVMPointerType(i8Type, 0u32) })
    let fieldTypes = CollectAssociatedNonRefFieldTypes(chirExpr)
    let useStructGEP = ArenaCGType.NeedAndroidArm32AlignedEnumLayout(
        irBuilder.GetCGContext().GetCompileOptions().target)
    var layoutType = LLVMNullType()
    var castedStruct = LLVMNullValue()
    if (useStructGEP) {
        layoutType = ArenaCGType.GetAndroidArm32AssociatedNonRefLayoutType(irBuilder.GetCGModule(), fieldTypes)
        castedStruct = irBuilder.CreateBitCast(enumValue, unsafe { LLVMPointerType(layoutType, 0u32) })
    }
    let layout = ArenaCGType.ComputeAssociatedNonRefLayout(irBuilder.GetCGModule(), fieldTypes)
    var idx: Int64 = 0
    while (idx < chirExpr.OperandCount()) {
        let field = chirExpr.Operand(idx)
        let fieldCGType = irBuilder.GetCGModule().ResolveType(field.TypeId())
        let destPtr = if (useStructGEP) {
            irBuilder.CreateStructGEP(layoutType, castedStruct, UInt32(idx))
        } else {
            irBuilder.CreateConstGEP1_32(i8Type, casted, layout.offsets[idx])
        }
        let castedDestPtr = irBuilder.CreateBitCast(destPtr,
            unsafe { LLVMPointerType(fieldCGType.GetLLVMType(), 0u32) })
        let fieldValue = irBuilder.GetCGModule().GetMappedCGValue(field)
        irBuilder.CreateStore(fieldValue.GetRawValue(), castedDestPtr, field.GetType().getOrThrow())
        idx++
    }
    return enumValue
}

private func CollectAssociatedNonRefFieldTypes(chirExpr: ArenaExpr): ArrayList<ArenaTypeRef> {
    let fieldTypes = ArrayList<ArenaTypeRef>()
    var idx: Int64 = 0
    while (idx < chirExpr.OperandCount()) {
        fieldTypes.add(chirExpr.Operand(idx).GetType().getOrThrow())
        idx++
    }
    return fieldTypes
}

private func GenerateAggregateValue(irBuilder: IRBuilder2, chirExpr: ArenaExpr, resultCGType: ArenaCGType):
    LLVMValueRef {
    let containedTypes = resultCGType.GetContainedTypes()
    let elements = ArrayList<LLVMValueRef>()
    var idx: Int64 = 0
    while (idx < chirExpr.OperandCount()) {
        let operand = chirExpr.Operand(idx)
        let operandValue = irBuilder.GetCGModule().GetMappedCGValue(operand)
        var rawValue = operandValue.GetRawValue()
        if (idx < containedTypes.size) {
            let storageTy = containedTypes[idx].GetOriginal()
            if (let Some(sourceTy) <- operand.GetType()) {
                rawValue = LoadRefAggregateElementIfNeeded(irBuilder, rawValue, sourceTy, storageTy)
            }
        }
        elements.add(rawValue)
        idx++
    }
    return irBuilder.CreateAggregateValue(resultCGType.GetLLVMType(), elements, name: ExprKindName(chirExpr.Kind()))
}

private func GenerateCommonEnum(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let cgMod = irBuilder.GetCGModule()
    let cgCtx = cgMod.GetCGContext()
    irBuilder.EmitLocation(chirExpr)
    let enumType = chirExpr.ResultType().getOrThrow()
    let enumIdxExpr = chirExpr.Operand(0).DefExpr().getOrThrow()
    var enumCaseTi = cgMod.GetOrCreateEnumCtorTIOrTT(enumType, Int64(enumIdxExpr.GetUnsignedIntLitVal()))
    let genericArgs = GetGenericArgsFromCHIRType(enumType)
    if (!genericArgs.isEmpty()) {
        let typeArgs = ArrayList<ArenaTypeRef>()
        for (typeArg in GetGenericArgsFromCHIRType(enumType.GetEnumDef().GetType().getOrThrow())) {
            typeArgs.add(GetTypeInnerType(enumType, typeArg))
        }
        let typeArgsArr = irBuilder.CreateTypeInfoArray(typeArgs)
        let getTypeInfoArgs = ArrayList<LLVMValueRef>()
        getTypeInfoArgs.add(enumCaseTi)
        getTypeInfoArgs.add(irBuilder.GetInt32(typeArgs.size))
        getTypeInfoArgs.add(typeArgsArr)
        enumCaseTi = irBuilder.CallIntrinsicGetTypeInfo(getTypeInfoArgs)
    }
    let allocArgs = ArrayList<LLVMValueRef>()
    allocArgs.add(enumCaseTi)
    allocArgs.add(irBuilder.GetSizeFromTypeInfo(enumCaseTi))
    // Payload slots of the freshly allocated enum are never Reference._value
    // referents, so ordinary writes into them are strong.
    let enumVal = irBuilder.CallClassIntrinsicAlloc(allocArgs, isLocal: enumType.IsLocalRegion())
    let writeKind = RegionWriteKind(enumType)
    if (genericArgs.isEmpty()) {
        let elemTypes = ArrayList<LLVMTypeRef>()
        var idx: Int64 = 0
        while (idx < chirExpr.OperandCount()) {
            elemTypes.add(cgMod.ResolveType(chirExpr.Operand(idx).TypeId()).GetLLVMType())
            idx++
        }
        var layoutType = LLVMNullType()
        try (elemTypePtr = LibC.malloc<LLVMTypeRef>(count: elemTypes.size).asResource()) {
            idx = 0
            while (idx < elemTypes.size) {
                unsafe { (elemTypePtr.value + idx).write(elemTypes[idx]) }
                idx++
            }
            layoutType = unsafe {
                LLVMStructTypeInContext(irBuilder.GetLLVMContext().raw, elemTypePtr.value, UInt32(elemTypes.size), 0)
            }
        }
        let payload = irBuilder.GetPayloadFromObject(enumVal)
        let castedEnumValPtr = irBuilder.CreateBitCast(payload, unsafe { LLVMPointerType(layoutType, 1u32) })
        idx = 0
        while (idx < chirExpr.OperandCount()) {
            let field = chirExpr.Operand(idx)
            let fieldType = field.GetType().getOrThrow()
            let fieldAddrType = GetRefCGType(irBuilder, fieldType)
            let fieldPtr = irBuilder.CreateStructGEP(layoutType, castedEnumValPtr, UInt32(idx))
            cgCtx.SetBasePtr(fieldPtr, enumVal)
            let cgAddr = CGValue(fieldPtr, fieldAddrType)
            CreateTypedStoreForAddress(irBuilder, cgMod.GetMappedCGValue(field), cgAddr,
                strength: GCWriteStrength.STRONG, writeKind: writeKind)
            idx++
        }
    } else {
        var idx: Int64 = 0
        while (idx < chirExpr.OperandCount()) {
            let field = chirExpr.Operand(idx)
            let fieldType = field.GetType().getOrThrow()
            let fieldAddrType = GetRefCGType(irBuilder, fieldType)
            let offsetArgs = ArrayList<LLVMValueRef>()
            offsetArgs.add(enumCaseTi)
            offsetArgs.add(irBuilder.GetInt64(idx))
            var fieldOffset = irBuilder.CallIntrinsicGetFieldOffset(offsetArgs)
            fieldOffset = irBuilder.CreateBinary(ExprKind.ADD, fieldOffset,
                unsafe { LLVMConstInt(unsafe { LLVMTypeOf(fieldOffset) }, irBuilder.GetPayloadOffset(), 0) })
            let gepIndices = ArrayList<LLVMValueRef>()
            gepIndices.add(fieldOffset)
            var fieldAddr = irBuilder.CreateInBoundsGEP(
                unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) }, enumVal, gepIndices)
            if (!fieldType.IsGeneric()) {
                let fieldCGType = cgMod.GetArenaCGType(fieldType)
                let fieldAddrTypeRaw = unsafe { LLVMTypeOf(fieldAddr) }
                let fieldAddrspace = unsafe { LLVMGetPointerAddressSpace(fieldAddrTypeRaw) }
                fieldAddr = irBuilder.CreateBitCast(fieldAddr,
                    unsafe { LLVMPointerType(fieldCGType.GetLLVMType(), fieldAddrspace) })
            }
            cgCtx.SetBasePtr(fieldAddr, enumVal)
            let cgAddr = CGValue(fieldAddr, fieldAddrType)
            CreateTypedStoreForAddress(irBuilder, cgMod.GetMappedCGValue(field), cgAddr,
                strength: GCWriteStrength.STRONG, writeKind: writeKind)
            idx++
        }
    }
    return enumVal
}

private func LoadRefAggregateElementIfNeeded(irBuilder: IRBuilder2, rawValue: LLVMValueRef, sourceTy: ArenaTypeRef,
    storageTy: ArenaTypeRef): LLVMValueRef {
    if (!sourceTy.IsRef() || !sourceTy.StripAllRefs().IsEqual(storageTy)) {
        return CastAggregateElementIfNeeded(irBuilder, rawValue, sourceTy, storageTy)
    }
    return irBuilder.CreateLoad(irBuilder.GetCGModule().GetArenaCGType(storageTy).GetLLVMType(), rawValue,
        name: "enum.field.load")
}

private func GenerateOptionLikeTEnum(irBuilder: IRBuilder2, chirExpr: ArenaExpr, resultTy: ArenaTypeRef): LLVMValueRef {
    let enumTy = (resultTy.AsEnumType()) ?? return LLVMNullValue()
    if (chirExpr.OperandCount() == 0) {
        return LLVMNullValue()
    }
    let i1Ty = unsafe { LLVMInt1TypeInContext(irBuilder.GetLLVMContext().raw) }
    let i8Ty = unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) }
    let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 1u32) }
    let enumTypeInfo = irBuilder.CreateTypeInfo(enumTy)
    // A complete Some whose only use is the store to this function's own sret slot is built
    // directly in that slot. Every other construction keeps the Option box plus whole-value copy.
    let forwardedDest = FindForwardableSRetDestination(irBuilder, chirExpr, enumTy, i8PtrTy)
    let enumValue = forwardedDest ?? irBuilder.CallAllocaGeneric(enumTy)
    let writeKind = RegionWriteKind(enumTy)
    let payload = irBuilder.GetPayloadFromObject(enumValue)
    let castedPayload = irBuilder.CreateBitCast(payload, i8PtrTy)
    let typeArgs = enumTy.GetTypeArgs()
    if (typeArgs.isEmpty()) {
        return enumValue
    }
    let associatedType = typeArgs[0]
    let hasAssociatedValue = chirExpr.OperandCount() > 1
    let isRef = irBuilder.CreateTypeInfoIsReferenceCall(associatedType)
    let blockNames = ArrayList<String>()
    blockNames.add("ref")
    blockNames.add("nonRef")
    blockNames.add("endBB")
    let blocks = irBuilder.CreateAndInsertBasicBlocks(blockNames)
    if (blocks.size < 3) {
        return enumValue
    }
    irBuilder.CreateCondBr(isRef, blocks[0], blocks[1])

    irBuilder.SetInsertPoint(blocks[0])
    if (hasAssociatedValue) {
        let associatedValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(1))
        irBuilder.CallGCWrite(associatedValue.GetRawValue(), enumValue, castedPayload, GCWriteStrength.STRONG,
            writeKind: writeKind)
    } else {
        irBuilder.CallGCWrite(unsafe { LLVMConstNull(i8PtrTy) }, enumValue, castedPayload, GCWriteStrength.STRONG,
            writeKind: writeKind)
    }
    irBuilder.CreateBr(blocks[2])

    irBuilder.SetInsertPoint(blocks[1])
    if (forwardedDest.isSome()) {
        // The destination may hold an older value and is visible to GC: write the payload
        // through the existing generic barrier first, then the tag, both from the sret base.
        let associatedOffset = irBuilder.CallGetFieldOffset(enumTypeInfo, 1u64, 0u64)
        let indices = ArrayList<LLVMValueRef>()
        indices.add(associatedOffset)
        let associatedPtr = irBuilder.CreateInBoundsGEP(i8Ty, castedPayload, indices)
        let associatedValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(1))
        let associatedCGType = irBuilder.GetCGModule().GetArenaCGType(associatedType)
        let associatedTypeSize = irBuilder.GetLayoutSize32(associatedType, associatedCGType)
        irBuilder.CallGCWriteGeneric(enumValue, associatedPtr, associatedValue.GetRawValue(), associatedTypeSize,
            writeKind: writeKind)
        let selectorValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(0)).GetRawValue()
        let selectorPtr = irBuilder.CreateBitCast(irBuilder.GetPayloadFromObject(enumValue),
            unsafe { LLVMPointerType(i1Ty, 1u32) })
        irBuilder.CreateStore(selectorValue, selectorPtr)
        irBuilder.CreateBr(blocks[2])
        irBuilder.SetInsertPoint(blocks[2])
        return enumValue
    }
    let selectorValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(0)).GetRawValue()
    let selectorPtr = irBuilder.CreateBitCast(payload, unsafe { LLVMPointerType(i1Ty, 1u32) })
    irBuilder.CreateStore(selectorValue, selectorPtr)
    if (hasAssociatedValue) {
        let associatedOffset = irBuilder.CallGetFieldOffset(enumTypeInfo, 1u64, 0u64)
        let indices = ArrayList<LLVMValueRef>()
        indices.add(associatedOffset)
        let associatedPtr = irBuilder.CreateInBoundsGEP(i8Ty, castedPayload, indices)
        let associatedValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(1))
        let associatedCGType = irBuilder.GetCGModule().GetArenaCGType(associatedType)
        let associatedTypeSize = irBuilder.GetLayoutSize32(associatedType, associatedCGType)
        irBuilder.CallGCWriteGeneric(enumValue, associatedPtr, associatedValue.GetRawValue(), associatedTypeSize,
            writeKind: writeKind)
    }
    irBuilder.CreateBr(blocks[2])

    irBuilder.SetInsertPoint(blocks[2])
    return enumValue
}

// Some-only sret destination forwarding for an option-like generic enum.
//
// The caller's sret slot is a headered AS1 object (possibly a stack-lowered alloca.generic)
// whose header already carries this Option's TypeInfo. A Some writes the tag and the whole
// associated payload, so it needs no zeroed destination; a None writes only the tag and stays
// on the fresh box. The CHIR result must flow only into Store(result, ret) in the same block,
// and nothing between the construction and that store may throw or touch the return slot:
// otherwise the destination would change earlier than the original single final copy.
private func FindForwardableSRetDestination(irBuilder: IRBuilder2, chirExpr: ArenaExpr, enumTy: ArenaTypeRef,
    expectedPtrTy: LLVMTypeRef): Option<LLVMValueRef> {
    let cgMod = irBuilder.GetCGModule()
    if (cgMod.GetCGContext().GetCompileOptions().optimizationLevel == OptimizationLevel.O0) {
        return None
    }
    if (chirExpr.OperandCount() <= 1 || enumTy.GetTypeArgs().isEmpty()) {
        return None
    }
    let result = chirExpr.Result() ?? return None
    let parentFunc = chirExpr.TopLevelFunc()
    let retValue = cgMod.GetCodeGenReturnValue(parentFunc) ?? return None
    let retSlotTy = retValue.GetType() ?? return None
    if (!retSlotTy.StripAllRefs().IsEqual(enumTy)) {
        return None
    }
    let retStore = result.SoleUser() ?? return None
    if (retStore.Kind() != ExprKind.STORE || retStore.OperandCount() < 2 ||
        retStore.Operand(0) != result || retStore.Operand(1) != retValue) {
        return None
    }
    if (chirExpr.ParentBlock() != retStore.ParentBlock()) { return None }
    var id = chirExpr.Next()
    while (id != retStore.id) {
        if (id == ARENA_INVALID_ID) { return None }
        let expr = chirExpr.state.ExpressionAt(id)
        if (!IsNonThrowingWithoutRetAccess(cgMod, expr, retValue)) { return None }
        id = expr.Next()
    }
    // The real return slot: this function's own noalias sret parameter 0, mapped by Allocate(ret).
    let cgFunc = irBuilder.GetInsertCGFunction() ?? return None
    if (!cgFunc.signature.unsizedSRet) {
        return None
    }
    let llvmFunc = cgFunc.GetRawFunction()
    let sretType = GetTypeAttributeValueAtIndex(llvmFunc, 1u32, "sret") ?? return None
    if (sretType.toUIntNative() != cgFunc.signature.sret.toUIntNative()) {
        return None
    }
    let retSlot = cgMod.GetMappedValue(retValue) ?? return None
    let sretArg = unsafe { LLVMGetParam(llvmFunc, 0u32) }
    let rawSlot = retSlot.GetRawValue()
    if (rawSlot.toUIntNative() != sretArg.toUIntNative() ||
        unsafe { LLVMTypeOf(sretArg) }.toUIntNative() != expectedPtrTy.toUIntNative()) {
        return None
    }
    return Some(sretArg)
}

private func IsNonThrowingWithoutRetAccess(cgMod: CGModule, expr: ArenaExpr, retValue: ArenaVal): Bool {
    var operandIdx = 0
    while (operandIdx < expr.OperandCount()) {
        if (expr.Operand(operandIdx) == retValue) {
            return false
        }
        operandIdx++
    }
    let kind = expr.Kind()
    if (kind == ExprKind.CONSTANT || kind == ExprKind.DEBUGEXPR || kind == ExprKind.GET_ELEMENT_REF) {
        return true
    }
    if (kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF) {
        // Known-size stores use plain/barrier writes; a generic store may allocate a temporary box.
        if (expr.OperandCount() < 1) {
            return false
        }
        let storedTy = expr.Operand(0).GetType() ?? return false
        return IsKnownSizeNonGeneric(cgMod, storedTy)
    }
    if (kind == ExprKind.LT || kind == ExprKind.GT || kind == ExprKind.LE || kind == ExprKind.GE ||
        kind == ExprKind.EQUAL || kind == ExprKind.NOTEQUAL) {
        return true
    }
    if (kind == ExprKind.ADD || kind == ExprKind.SUB || kind == ExprKind.MUL) {
        // Mirrors BinaryExprDispatcher: NA/WRAPPING add/sub/mul lower without an overflow throw.
        let strategy = ArithmeticOverflowStrategy(expr, expr.GetOverflowStrategy())
        return strategy == OverflowStrategy.NA || strategy == OverflowStrategy.WRAPPING
    }
    if (kind == ExprKind.LOAD || kind == ExprKind.FIELD) {
        // Known-size loads are plain; generic/unknown-size loads allocate a box and can throw.
        let resultValue = expr.Result() ?? return false
        let resultTy = resultValue.GetType() ?? return false
        return IsKnownSizeNonGeneric(cgMod, resultTy)
    }
    return false
}

private func IsKnownSizeNonGeneric(cgMod: CGModule, ty: ArenaTypeRef): Bool {
    return !ty.IsGeneric() && cgMod.GetArenaCGType(ty).GetSize().isSome()
}

private func GenerateOptionLikeRefEnum(irBuilder: IRBuilder2, chirExpr: ArenaExpr, _: ArenaTypeRef): LLVMValueRef {
    if (chirExpr.OperandCount() <= 1) {
        return unsafe { LLVMConstNull(ArenaCGType.GetRefType(irBuilder.GetLLVMContext())) }
    }
    let associatedOperand = chirExpr.Operand(1)
    return irBuilder.GetCGModule().GetMappedCGValue(associatedOperand).GetRawValue()
}

private func GenerateStructNicheEnum(irBuilder: IRBuilder2, chirExpr: ArenaExpr, enumType: ArenaCGType): LLVMValueRef {
    if (chirExpr.OperandCount() <= 1) {
        // Entry allocas of reference-bearing aggregates are zero-initialized.
        return irBuilder.CreateEntryAlloca(enumType, name: "enum.none")
    }
    let payload = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(1)).GetRawValue()
    if (irBuilder.GetPointerAddressSpace(payload) == Some(0u32)) { return payload }
    if (irBuilder.GetPointerAddressSpace(payload).isSome()) {
        return irBuilder.CreateLoad(enumType.GetLLVMType(), payload, chirType: enumType.GetAssociatedValueTypeOfOptionLike())
    }
    let storage = irBuilder.CreateEntryAlloca(enumType, name: "enum.some")
    irBuilder.CreateStore(payload, storage)
    return storage
}

private func GenerateOptionLikeNonRefEnum(irBuilder: IRBuilder2, chirExpr: ArenaExpr, resultTy: ArenaTypeRef,
    enumCGType: ArenaCGType): LLVMValueRef {
    let hasAssociatedValue = chirExpr.OperandCount() > 1
    if (enumCGType.GetSize().isSome()) {
        let enumValue = irBuilder.CreateEntryAlloca(enumCGType, name: "enum.val")
        if (chirExpr.OperandCount() > 0) {
            let selectorValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(0))
            let selectorTy = chirExpr.Operand(0).GetType() ??
                irBuilder.GetCGContext().declarations.GetBoolTy()
            let selectorPtr = irBuilder.CreateStructGEP(enumCGType.GetLLVMType(), enumValue, 0u32)
            let selectorAddr = CGValue(selectorPtr, GetRefCGType(irBuilder, selectorTy))
            CreateTypedStoreForAddress(irBuilder, selectorValue, selectorAddr)
        }
        let associatedValueType = enumCGType.GetAssociatedValueTypeOfOptionLike() ?? return enumValue
        let recordValue = if (hasAssociatedValue) {
            irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(1))
        } else {
            CGValue(irBuilder.CreateNullValue(associatedValueType),
                irBuilder.GetCGModule().GetArenaCGType(associatedValueType))
        }
        let associatedPtr = irBuilder.CreateStructGEP(enumCGType.GetLLVMType(), enumValue, 1u32)
        irBuilder.CreateStore(recordValue.GetRawValue(), associatedPtr, associatedValueType)
        return enumValue
    }
    let enumType = (resultTy.AsEnumType()) ?? return LLVMNullValue()
    let enumTypeInfo = irBuilder.CreateTypeInfo(enumType)
    let enumValue = irBuilder.CallAllocaGeneric(enumType)
    let payload = irBuilder.GetPayloadFromObject(enumValue)
    if (chirExpr.OperandCount() > 0) {
        let selectorValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(0)).GetRawValue()
        let selectorPtr = irBuilder.CreateBitCast(payload,
            unsafe { LLVMPointerType(LLVMInt1TypeInContext(irBuilder.GetLLVMContext().raw), 1u32) })
        irBuilder.CreateStore(selectorValue, selectorPtr)
    }
    if (hasAssociatedValue) {
        let associatedOffset = irBuilder.CallGetFieldOffset(enumTypeInfo, 1u64, 0u64)
        let indices = ArrayList<LLVMValueRef>()
        indices.add(associatedOffset)
        let i8Type = unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 1u32) }
        let associatedPtr = irBuilder.CreateGEP(i8Type, irBuilder.CreateBitCast(payload, i8PtrType), indices)
        let associatedValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(1))
        let associatedType = chirExpr.Operand(1).GetType() ?? return enumValue
        let associatedCGType = irBuilder.GetCGModule().GetArenaCGType(associatedType)
        irBuilder.CallGCWriteGeneric(enumValue, associatedPtr, associatedValue.GetRawValue(),
            irBuilder.GetSize32(associatedType, associatedCGType), writeKind: RegionWriteKind(enumType))
    }
    return enumValue
}

private func CastAggregateElementIfNeeded(irBuilder: IRBuilder2, rawValue: LLVMValueRef, sourceTy: ArenaTypeRef,
    storageTy: ArenaTypeRef): LLVMValueRef {
    if (sourceTy.IsEqual(storageTy)) {
        return rawValue
    }
    let storageLLVMType = irBuilder.GetCGModule().GetArenaCGType(storageTy).GetLLVMType()
    return CastValueToType(irBuilder, rawValue, sourceTy, storageTy, storageLLVMType)
}

private func GetRefCGType(irBuilder: IRBuilder2, ty: ArenaTypeRef): ArenaCGType {
    return irBuilder.GetCGModule().GetArenaCGType(irBuilder.GetCGContext().declarations.GetRefTy(ty))
}
