package cjcj::codegen

import std.collection.*
import cjcj::chir.BinaryExpressionBase
import cjcj::chir.Constant
import cjcj::chir.EnumType
import cjcj::chir.ExprKind
import cjcj::chir.Expression
import cjcj::chir.Function
import cjcj::chir.LocalVar
import cjcj::chir.Tuple
import cjcj::chir.Type
import cjcj::option.OptimizationLevel
import cjcj::utils.{OverflowStrategy, StaticCast}

public func GenerateTupleOrAggregateExpression(irBuilder: IRBuilder2, chirExpr: Expression): LLVMValueRef {
    if (let Some(resultTy) <- chirExpr.GetResultType()) {
        if (let Some(_) <- (resultTy as EnumType)) {
            if (let Some(enumCGType) <- (CGType.GetOrCreate(irBuilder.GetCGModule(), resultTy) as CGEnumType)) {
                if (enumCGType.IsCommonEnum()) {
                    return GenerateCommonEnum(irBuilder, chirExpr)
                }
                if (enumCGType.IsOptionLikeT()) {
                    return GenerateOptionLikeTEnum(irBuilder, chirExpr, resultTy)
                }
                if (enumCGType.IsOptionLikeRef()) {
                    return GenerateOptionLikeRefEnum(irBuilder, chirExpr, resultTy)
                }
                if (enumCGType.IsOptionLikeNonRef()) {
                    return GenerateOptionLikeNonRefEnum(irBuilder, chirExpr, resultTy, enumCGType)
                }
                if (enumCGType.IsZeroSizeEnum()) {
                    return irBuilder.CreateEntryAlloca(enumCGType, name: "enum.val")
                }
                if (enumCGType.IsAllAssociatedValuesAreNonRef()) {
                    return GenerateAssociatedNonRefEnum(irBuilder, chirExpr, enumCGType)
                }
                if (enumCGType.IsTrivial()) {
                    return LLVMNullValue()
                }
            }
        }
        let resultCGType = CGType.GetOrCreate(irBuilder.GetCGModule(), resultTy)
        if (resultTy.StripAllRefs().IsTuple()) {
            return GenerateNativeTuple(irBuilder, (chirExpr as Tuple).getOrThrow())
        }
        if (resultTy.StripAllRefs().IsStruct()) {
            return GenerateNativeStruct(irBuilder, chirExpr, resultTy, resultCGType)
        }
        return GenerateAggregateValue(irBuilder, chirExpr, resultCGType)
    }
    return LLVMNullValue()
}

private func GenerateNativeTuple(irBuilder: IRBuilder2, tupleExpr: Tuple): LLVMValueRef {
    let resultTy = tupleExpr.GetResultType().getOrThrow()
    let resultCGType = CGType.GetOrCreate(irBuilder.GetCGModule(), resultTy)
    let constantTuple = IsConstantTuple(tupleExpr)
    if (constantTuple[0]) {
        let constants = ArrayList<LLVMValueRef>()
        var constantIdx: Int64 = 0
        while (constantIdx < tupleExpr.GetNumOfOperands()) {
            let raw = irBuilder.GetCGModule().GetMappedCGValue(tupleExpr.GetOperand(constantIdx)).GetRawValue()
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
    let resultValue = irBuilder.CreateEntryAlloca(resultCGType)
    let resultAddr = CGValue(resultValue, GetRefCGType(irBuilder, resultTy))
    var idx: Int64 = 0
    while (idx < tupleExpr.GetNumOfOperands()) {
        let operand = tupleExpr.GetOperand(idx)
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

private func GenerateNativeStruct(irBuilder: IRBuilder2, chirExpr: Expression, _: Type,
    resultCGType: CGType): LLVMValueRef {
    let resultValue = irBuilder.CreateEntryAlloca(resultCGType, name: "struct")
    let containedTypes = resultCGType.GetContainedTypes()
    var idx: Int64 = 0
    while (idx < chirExpr.GetNumOfOperands()) {
        let operandValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(idx))
        if (idx < containedTypes.size) {
            let fieldTy = containedTypes[idx].GetOriginal()
            let fieldPtr = irBuilder.CreateStructGEP(resultCGType.GetLLVMType(), resultValue, UInt32(idx),
                name: "struct.field")
            let fieldAddr = CGValue(fieldPtr, GetRefCGType(irBuilder, fieldTy))
            CreateTypedStoreForAddress(irBuilder, operandValue, fieldAddr)
        }
        idx++
    }
    return resultValue
}

private func GenerateAssociatedNonRefEnum(irBuilder: IRBuilder2, chirExpr: Expression,
    enumCGType: CGEnumType): LLVMValueRef {
    let i8Type = unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) }
    irBuilder.EmitLocation(CHIRExprWrapper(chirExpr))
    let enumValue = irBuilder.CreateEntryAlloca(enumCGType, name: "enum.val")
    let casted = irBuilder.CreateBitCast(enumValue, unsafe { LLVMPointerType(i8Type, 0u32) })
    let fieldTypes = CollectAssociatedNonRefFieldTypes(chirExpr)
    let useStructGEP = CGEnumType.NeedAndroidArm32AlignedEnumLayout(
        irBuilder.GetCGContext().GetCompileOptions().target)
    var layoutType = LLVMNullType()
    var castedStruct = LLVMNullValue()
    if (useStructGEP) {
        layoutType = CGEnumType.GetAndroidArm32AssociatedNonRefLayoutType(irBuilder.GetCGModule(), fieldTypes)
        castedStruct = irBuilder.CreateBitCast(enumValue, unsafe { LLVMPointerType(layoutType, 0u32) })
    }
    let layout = CGEnumType.ComputeAssociatedNonRefLayout(irBuilder.GetCGModule(), fieldTypes)
    var idx: Int64 = 0
    while (idx < chirExpr.GetNumOfOperands()) {
        let field = chirExpr.GetOperand(idx)
        let fieldCGType = CGType.GetOrCreate(irBuilder.GetCGModule(), field.GetType().getOrThrow())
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

private func CollectAssociatedNonRefFieldTypes(chirExpr: Expression): ArrayList<Type> {
    let fieldTypes = ArrayList<Type>()
    var idx: Int64 = 0
    while (idx < chirExpr.GetNumOfOperands()) {
        fieldTypes.add(chirExpr.GetOperand(idx).GetType().getOrThrow())
        idx++
    }
    return fieldTypes
}

private func GenerateAggregateValue(irBuilder: IRBuilder2, chirExpr: Expression, resultCGType: CGType):
    LLVMValueRef {
    let containedTypes = resultCGType.GetContainedTypes()
    let elements = ArrayList<LLVMValueRef>()
    var idx: Int64 = 0
    while (idx < chirExpr.GetNumOfOperands()) {
        let operand = chirExpr.GetOperand(idx)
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
    return irBuilder.CreateAggregateValue(resultCGType.GetLLVMType(), elements, name: chirExpr.GetExprKindName())
}

private func GenerateCommonEnum(irBuilder: IRBuilder2, chirExpr: Expression): LLVMValueRef {
    let cgMod = irBuilder.GetCGModule()
    let cgCtx = cgMod.GetCGContext()
    irBuilder.EmitLocation(CHIRExprWrapper(chirExpr))
    let enumType = StaticCast<EnumType>(chirExpr.GetResultType().getOrThrow())
    let enumIdxExpr = StaticCast<Constant>(StaticCast<LocalVar>(chirExpr.GetOperand(0)).GetExpr().getOrThrow())
    var enumCaseTi = cgMod.GetOrCreateEnumCtorTIOrTT(enumType, Int64(enumIdxExpr.GetUnsignedIntLitVal()))
    let genericArgs = GetGenericArgsFromCHIRType(enumType)
    if (!genericArgs.isEmpty()) {
        let typeArgs = ArrayList<Type>()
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
    let enumVal = irBuilder.CallClassIntrinsicAlloc(allocArgs)
    if (genericArgs.isEmpty()) {
        let elemTypes = ArrayList<LLVMTypeRef>()
        var idx: Int64 = 0
        while (idx < chirExpr.GetNumOfOperands()) {
            elemTypes.add(CGType.GetOrCreate(cgMod, chirExpr.GetOperand(idx).GetType().getOrThrow()).GetLLVMType())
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
        while (idx < chirExpr.GetNumOfOperands()) {
            let field = chirExpr.GetOperand(idx)
            let fieldType = field.GetType().getOrThrow()
            let fieldAddrType = GetRefCGType(irBuilder, fieldType)
            let fieldPtr = irBuilder.CreateStructGEP(layoutType, castedEnumValPtr, UInt32(idx))
            cgCtx.SetBasePtr(fieldPtr, enumVal)
            let cgAddr = CGValue(fieldPtr, fieldAddrType)
            irBuilder.CreateStore(cgMod.GetMappedCGValue(field), cgAddr)
            idx++
        }
    } else {
        var idx: Int64 = 0
        while (idx < chirExpr.GetNumOfOperands()) {
            let field = chirExpr.GetOperand(idx)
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
                let fieldCGType = CGType.GetOrCreate(cgMod, fieldType)
                let fieldAddrTypeRaw = unsafe { LLVMTypeOf(fieldAddr) }
                let fieldAddrspace = unsafe { LLVMGetPointerAddressSpace(fieldAddrTypeRaw) }
                fieldAddr = irBuilder.CreateBitCast(fieldAddr,
                    unsafe { LLVMPointerType(fieldCGType.GetLLVMType(), fieldAddrspace) })
            }
            cgCtx.SetBasePtr(fieldAddr, enumVal)
            let cgAddr = CGValue(fieldAddr, fieldAddrType)
            irBuilder.CreateStore(cgMod.GetMappedCGValue(field), cgAddr)
            idx++
        }
    }
    return enumVal
}

private func LoadRefAggregateElementIfNeeded(irBuilder: IRBuilder2, rawValue: LLVMValueRef, sourceTy: Type,
    storageTy: Type): LLVMValueRef {
    if (!sourceTy.IsRef() || !sourceTy.StripAllRefs().IsEqual(storageTy)) {
        return CastAggregateElementIfNeeded(irBuilder, rawValue, sourceTy, storageTy)
    }
    return irBuilder.CreateLoad(CGType.GetOrCreate(irBuilder.GetCGModule(), storageTy).GetLLVMType(), rawValue,
        name: "enum.field.load")
}

private func GenerateOptionLikeTEnum(irBuilder: IRBuilder2, chirExpr: Expression, resultTy: Type): LLVMValueRef {
    let enumTy = (resultTy as EnumType) ?? return LLVMNullValue()
    if (chirExpr.GetNumOfOperands() == 0) {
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
    let payload = irBuilder.GetPayloadFromObject(enumValue)
    let castedPayload = irBuilder.CreateBitCast(payload, i8PtrTy)
    let typeArgs = enumTy.GetTypeArgs()
    if (typeArgs.isEmpty()) {
        return enumValue
    }
    let associatedType = typeArgs[0]
    let hasAssociatedValue = chirExpr.GetNumOfOperands() > 1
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
        let associatedValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(1))
        irBuilder.CallGCWrite(associatedValue.GetRawValue(), enumValue, castedPayload, GCWriteStrength.STRONG, writeKind: RegionWriteKind(enumTy))
    } else {
        irBuilder.CallGCWrite(unsafe { LLVMConstNull(i8PtrTy) }, enumValue, castedPayload, GCWriteStrength.STRONG, writeKind: RegionWriteKind(enumTy))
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
        let associatedValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(1))
        let associatedCGType = CGType.GetOrCreate(irBuilder.GetCGModule(), associatedType)
        let associatedTypeSize = irBuilder.GetLayoutSize32(associatedType, associatedCGType)
        irBuilder.CallGCWriteGeneric(enumValue, associatedPtr, associatedValue.GetRawValue(), associatedTypeSize, writeKind: RegionWriteKind(enumTy))
        let selectorValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(0)).GetRawValue()
        let selectorPtr = irBuilder.CreateBitCast(irBuilder.GetPayloadFromObject(enumValue),
            unsafe { LLVMPointerType(i1Ty, 1u32) })
        irBuilder.CreateStore(selectorValue, selectorPtr)
        irBuilder.CreateBr(blocks[2])
        irBuilder.SetInsertPoint(blocks[2])
        return enumValue
    }
    let selectorValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(0)).GetRawValue()
    let selectorPtr = irBuilder.CreateBitCast(payload, unsafe { LLVMPointerType(i1Ty, 1u32) })
    irBuilder.CreateStore(selectorValue, selectorPtr)
    if (hasAssociatedValue) {
        let associatedOffset = irBuilder.CallGetFieldOffset(enumTypeInfo, 1u64, 0u64)
        let indices = ArrayList<LLVMValueRef>()
        indices.add(associatedOffset)
        let associatedPtr = irBuilder.CreateInBoundsGEP(i8Ty, castedPayload, indices)
        let associatedValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(1))
        let associatedCGType = CGType.GetOrCreate(irBuilder.GetCGModule(), associatedType)
        let associatedTypeSize = irBuilder.GetLayoutSize32(associatedType, associatedCGType)
        irBuilder.CallGCWriteGeneric(enumValue, associatedPtr, associatedValue.GetRawValue(), associatedTypeSize, writeKind: RegionWriteKind(enumTy))
    }
    irBuilder.CreateBr(blocks[2])

    irBuilder.SetInsertPoint(blocks[2])
    return enumValue
}

private func SoleTupleUser(cgMod: CGModule, fn: Function, result: LocalVar): Option<Expression> {
    if (let Some(frozen) <- cgMod.GetFrozenBody(fn)) {
        return cgMod.WithArenaBody(fn, frozen, { body =>
            let id = body.reader.ValueIdAt(UInt32(body.ValueIndex(result).getOrThrow()))
            if (body.reader.ReadValue(id).userLen == 1) {
                return Some(body.ExpressionAt(body.reader.User(id, 0)))
            }
            return Option<Expression>.None
        })
    }
    let users = result.GetUsersRef()
    return if (users.size == 1) { Some(users[0]) } else { None }
}

// Some-only sret destination forwarding for an option-like generic enum.
//
// The caller's sret slot is a headered AS1 object (possibly a stack-lowered alloca.generic)
// whose header already carries this Option's TypeInfo. A Some writes the tag and the whole
// associated payload, so it needs no zeroed destination; a None writes only the tag and stays
// on the fresh box. The CHIR result must flow only into Store(result, ret) in the same block,
// and nothing between the construction and that store may throw or touch the return slot:
// otherwise the destination would change earlier than the original single final copy.
private func FindForwardableSRetDestination(irBuilder: IRBuilder2, chirExpr: Expression, enumTy: EnumType,
    expectedPtrTy: LLVMTypeRef): Option<LLVMValueRef> {
    let cgMod = irBuilder.GetCGModule()
    if (cgMod.GetCGContext().GetCompileOptions().optimizationLevel == OptimizationLevel.O0) {
        return None
    }
    if (chirExpr.GetNumOfOperands() <= 1 || enumTy.GetTypeArgs().isEmpty()) {
        return None
    }
    let result = chirExpr.GetResult() ?? return None
    let parentFunc = chirExpr.GetTopLevelFunc() ?? return None
    let retValue = cgMod.GetCodeGenReturnValue(parentFunc) ?? return None
    let retSlotTy = retValue.GetType() ?? return None
    if (!retSlotTy.StripAllRefs().IsEqual(enumTy)) {
        return None
    }
    let retStore = SoleTupleUser(cgMod, parentFunc, result) ?? return None
    if (retStore.GetExprKind() != ExprKind.STORE || retStore.GetNumOfOperands() < 2 ||
        retStore.GetOperand(0) != result || retStore.GetOperand(1) != retValue) {
        return None
    }
    let block = chirExpr.GetParentBlock() ?? return None
    let storeBlock = retStore.GetParentBlock() ?? return None
    if (!refEq(block, storeBlock)) {
        return None
    }
    let exprs = block.GetExpressionsRef()
    var idx = 0
    while (idx < exprs.size && !refEq(exprs[idx], chirExpr)) {
        idx++
    }
    idx++
    var reachedStore = false
    while (idx < exprs.size) {
        let expr = exprs[idx]
        if (refEq(expr, retStore)) {
            reachedStore = true
            break
        }
        if (!IsNonThrowingWithoutRetAccess(cgMod, expr, retValue)) {
            return None
        }
        idx++
    }
    if (!reachedStore) {
        return None
    }
    // The real return slot: this function's own noalias sret parameter 0, mapped by Allocate(ret).
    let cgFunc = irBuilder.GetInsertCGFunction() ?? return None
    if (!cgFunc.IsSRet()) {
        return None
    }
    let llvmFunc = cgFunc.GetRawFunction()
    if (!HasAttributeAtIndex(llvmFunc, 1u32, "sret")) {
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

private func IsNonThrowingWithoutRetAccess(cgMod: CGModule, expr: Expression, retValue: LocalVar): Bool {
    var operandIdx = 0
    while (operandIdx < expr.GetNumOfOperands()) {
        if (expr.GetOperand(operandIdx) == retValue) {
            return false
        }
        operandIdx++
    }
    let kind = expr.GetExprKind()
    if (kind == ExprKind.CONSTANT || kind == ExprKind.DEBUGEXPR || kind == ExprKind.GET_ELEMENT_REF) {
        return true
    }
    if (kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF) {
        // Known-size stores use plain/barrier writes; a generic store may allocate a temporary box.
        if (expr.GetNumOfOperands() < 1) {
            return false
        }
        let storedTy = expr.GetOperand(0).GetType() ?? return false
        return IsKnownSizeNonGeneric(cgMod, storedTy)
    }
    if (kind == ExprKind.LT || kind == ExprKind.GT || kind == ExprKind.LE || kind == ExprKind.GE ||
        kind == ExprKind.EQUAL || kind == ExprKind.NOTEQUAL) {
        return true
    }
    if (kind == ExprKind.ADD || kind == ExprKind.SUB || kind == ExprKind.MUL) {
        // Mirrors BinaryExprDispatcher: NA/WRAPPING add/sub/mul lower without an overflow throw.
        let binary = (expr as BinaryExpressionBase) ?? return false
        let strategy = binary.GetOverflowStrategy()
        return strategy == OverflowStrategy.NA || strategy == OverflowStrategy.WRAPPING
    }
    if (kind == ExprKind.LOAD || kind == ExprKind.FIELD) {
        // Known-size loads are plain; generic/unknown-size loads allocate a box and can throw.
        let resultValue = expr.GetResult() ?? return false
        let resultTy = resultValue.GetType() ?? return false
        return IsKnownSizeNonGeneric(cgMod, resultTy)
    }
    return false
}

private func IsKnownSizeNonGeneric(cgMod: CGModule, ty: Type): Bool {
    return !ty.IsGeneric() && CGType.GetOrCreate(cgMod, ty).GetSize().isSome()
}

private func GenerateOptionLikeRefEnum(irBuilder: IRBuilder2, chirExpr: Expression, _: Type): LLVMValueRef {
    if (chirExpr.GetNumOfOperands() <= 1) {
        return unsafe { LLVMConstNull(CGType.GetRefType(irBuilder.GetLLVMContext())) }
    }
    let associatedOperand = chirExpr.GetOperand(1)
    return irBuilder.GetCGModule().GetMappedCGValue(associatedOperand).GetRawValue()
}

private func GenerateOptionLikeNonRefEnum(irBuilder: IRBuilder2, chirExpr: Expression, resultTy: Type,
    enumCGType: CGEnumType): LLVMValueRef {
    let hasAssociatedValue = chirExpr.GetNumOfOperands() > 1
    if (enumCGType.GetSize().isSome()) {
        let enumValue = irBuilder.CreateEntryAlloca(enumCGType, name: "enum.val")
        if (chirExpr.GetNumOfOperands() > 0) {
            let selectorValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(0))
            let selectorTy = chirExpr.GetOperand(0).GetType() ??
                irBuilder.GetCGContext().GetCHIRBuilder().context.GetBoolTy()
            let selectorPtr = irBuilder.CreateStructGEP(enumCGType.GetLLVMType(), enumValue, 0u32)
            let selectorAddr = CGValue(selectorPtr, GetRefCGType(irBuilder, selectorTy))
            CreateTypedStoreForAddress(irBuilder, selectorValue, selectorAddr)
        }
        let associatedValueType = enumCGType.GetAssociatedValueTypeOfOptionLike() ?? return enumValue
        let recordValue = if (hasAssociatedValue) {
            irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(1))
        } else {
            CGValue(irBuilder.CreateNullValue(associatedValueType),
                CGType.GetOrCreate(irBuilder.GetCGModule(), associatedValueType))
        }
        let associatedPtr = irBuilder.CreateStructGEP(enumCGType.GetLLVMType(), enumValue, 1u32)
        irBuilder.CreateStore(recordValue.GetRawValue(), associatedPtr, associatedValueType)
        return enumValue
    }
    let enumType = (resultTy as EnumType) ?? return LLVMNullValue()
    let enumTypeInfo = irBuilder.CreateTypeInfo(enumType)
    let enumValue = irBuilder.CallAllocaGeneric(enumType)
    let payload = irBuilder.GetPayloadFromObject(enumValue)
    if (chirExpr.GetNumOfOperands() > 0) {
        let selectorValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(0)).GetRawValue()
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
        let associatedValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.GetOperand(1))
        let associatedType = chirExpr.GetOperand(1).GetType() ?? return enumValue
        let associatedCGType = CGType.GetOrCreate(irBuilder.GetCGModule(), associatedType)
        irBuilder.CallGCWriteGeneric(enumValue, associatedPtr, associatedValue.GetRawValue(),
            irBuilder.GetSize32(associatedType, associatedCGType), writeKind: RegionWriteKind(enumType))
    }
    return enumValue
}

private func CastAggregateElementIfNeeded(irBuilder: IRBuilder2, rawValue: LLVMValueRef, sourceTy: Type,
    storageTy: Type): LLVMValueRef {
    if (sourceTy.IsEqual(storageTy)) {
        return rawValue
    }
    let storageLLVMType = CGType.GetOrCreate(irBuilder.GetCGModule(), storageTy).GetLLVMType()
    return CastValueToType(irBuilder, rawValue, sourceTy, storageTy, storageLLVMType)
}

private func GetRefCGType(irBuilder: IRBuilder2, ty: Type): CGType {
    return CGType.GetOrCreate(irBuilder.GetCGModule(), irBuilder.GetCGContext().GetCHIRBuilder().context.GetRefTy(ty))
}
