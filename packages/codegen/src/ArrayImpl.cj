package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.OptimizationLevel
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, CJC_ASSERT_WITH_MSG, IsDebugAssertEnabled}

private let LLVM_STRUCT_TYPE_KIND: Int32 = 10
private let LLVM_ARRAY_TYPE_KIND: Int32 = 11
private let LLVM_VECTOR_TYPE_KIND: Int32 = 13
private let LLVM_SCALABLE_VECTOR_TYPE_KIND: Int32 = 17

public func GenerateRawArrayAllocate(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    CJC_ASSERT_WITH_MSG(chirExpr.FirstSuccessor() == 1,
        "RawArrayAllocate's argument size is not equal to 1.")
    let rawArrayTy = FindRawArrayType(chirExpr.ResultType().getOrThrow()).getOrThrow()
    let length = chirExpr.Operand(0)
    let lengthValue = irBuilder.GetCGModule().GetMappedCGValue(length).GetRawValue()
    if (let Some(lengthLocal) <- length.AsLocalVar()) {
        if (let Some(lengthExpr) <- lengthLocal.DefExpr()) {
            if (lengthExpr.Kind() == ExprKind.CONSTANT) {
                let constExpr = lengthExpr
                if (constExpr.GetSignedIntLitVal() >= 0) {
                    return irBuilder.AllocateArray(rawArrayTy, lengthValue)
                }
            }
        }
    }
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>(
        [GenNameForBB("arr.alloc.throw"), GenNameForBB("arr.alloc.body")]))
    CJC_ASSERT(blocks.size == 2)
    let throwBlock = blocks[0]
    let bodyBlock = blocks[1]
    let zeroValue = unsafe { LLVMConstInt(LLVMTypeOf(lengthValue), 0u64, 0) }
    let isValidLength = irBuilder.CreateICmp(LLVMIntPredicate.SGE, lengthValue, zeroValue,
        name: "arr.alloc.size.valid")
    let expectedValidLength = irBuilder.GenerateCallExpectFunction(isValidLength, irBuilder.GetTrue())
    let sizeCheckBr = irBuilder.CreateCondBr(expectedValidLength, bodyBlock, throwBlock)
    irBuilder.AttachColdBranchWeights(sizeCheckBr, false)

    irBuilder.SetInsertPoint(throwBlock)
    irBuilder.CreateNegativeArraySizeException()
    irBuilder.CreateUnreachable()

    irBuilder.SetInsertPoint(bodyBlock)
    return irBuilder.AllocateArray(rawArrayTy, lengthValue)
}

public func GenerateRawArrayLiteralInit(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (let Some(arrayLiteralInit) <- chirExpr.OfKind(ExprKind.RAW_ARRAY_LITERAL_INIT)) {
        return CallArrayIntrinsicInitWithContent(irBuilder, arrayLiteralInit)
    }
    if (chirExpr.OperandCount() == 0) {
        return LLVMNullValue()
    }
    let rawArrayValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(0))
    if (let Some(rawArrayTy) <- GetRawArrayType(rawArrayValue)) {
        let elementCGType = irBuilder.GetCGModule().GetArenaCGType(rawArrayTy.GetElementType())
        var elementIdx: Int64 = 1
        while (elementIdx < chirExpr.OperandCount()) {
            let elementValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(elementIdx))
            let rawIndex = elementIdx - 1
            let elementPtr = irBuilder.CreateGEP(rawArrayValue, ArrayList<UInt64>([UInt64(rawIndex)]),
                name: "arr.idx${rawIndex}E").GetRawValue()
            StoreRawArrayElement(irBuilder, rawArrayValue.GetRawValue(), elementCGType, elementValue, elementPtr,
                RegionWriteKind(rawArrayTy))
            elementIdx++
        }
        return rawArrayValue.GetRawValue()
    }
    return LLVMNullValue()
}

private func CallArrayIntrinsicInitWithContent(irBuilder: IRBuilder2,
    arrayLiteralInit: ArenaExpr): LLVMValueRef {
    let rawArrayValue = irBuilder.GetCGModule().GetMappedCGValue(arrayLiteralInit.Operand(0))
    CJC_ASSERT(GetRawArrayType(rawArrayValue).isSome())
    if (let Some(rawArrayTy) <- GetRawArrayType(rawArrayValue)) {
        let elements = arrayLiteralInit.Operands(1)
        let constantArray = IsConstantArrayElements(elements)
        if (constantArray[0]) {
            let params = ArrayList<CGValue>(elements.size)
            for (operandIndex in 0..elements.size) {
                let element = elements[operandIndex]
                params.add(irBuilder.GetCGModule().GetMappedCGValue(element))
            }
            return CallArrayIntrinsicAllocWithConstantContent(irBuilder, rawArrayValue.GetRawValue(), params,
                rawArrayTy, constantArray[1])
        }
        let elementCGType = irBuilder.GetCGModule().GetArenaCGType(rawArrayTy.GetElementType())
        var elementIdx: Int64 = 0
        while (elementIdx < elements.size) {
            let elementValue = irBuilder.GetCGModule().GetMappedCGValue(elements[elementIdx])
            let elementPtr = irBuilder.CreateGEP(rawArrayValue, ArrayList<UInt64>([UInt64(elementIdx)]),
                name: "arr.idx${elementIdx}E").GetRawValue()
            StoreRawArrayElement(irBuilder, rawArrayValue.GetRawValue(), elementCGType, elementValue, elementPtr,
                RegionWriteKind(rawArrayTy))
            elementIdx++
        }
        return rawArrayValue.GetRawValue()
    }
    return LLVMNullValue()
}

private func CallArrayIntrinsicAllocWithConstantContent(irBuilder: IRBuilder2, array: LLVMValueRef,
    args: ArrayList<CGValue>, arrTy: ArenaTypeRef, serialized: String): LLVMValueRef {
    if (IsDebugAssertEnabled()) {
        CJC_ASSERT(IsAllConstantValue(args))
    }
    let constants = ArrayList<LLVMValueRef>()
    for (arg in args) {
        let raw = arg.GetRawValue()
        if (!unsafe { LLVMIsAGlobalVariable(raw) }.isNull()) {
            constants.add(unsafe { LLVMGetInitializer(raw) })
        } else {
            constants.add(raw)
        }
    }
    return InitArrayFilledWithConstant(irBuilder, array, arrTy, constants, serialized)
}

private func InitArrayFilledWithConstant(irBuilder: IRBuilder2, array: LLVMValueRef, arrTy: ArenaTypeRef,
    arrayConstantElems: ArrayList<LLVMValueRef>, serialized: String): LLVMValueRef {
    let cgMod = irBuilder.GetCGModule()
    let arrayType = ArenaCGType.GenerateArrayLayoutType(cgMod, arrTy)
    let elementCGType = cgMod.GetArenaCGType(arrTy.GetElementType())
    let elemType = if (elementCGType.IsStructPtrType()) {
        elementCGType.GetPointeeCGType().getOrThrow()
    } else {
        elementCGType
    }
    let elemLLVMType = elemType.GetLLVMType()
    var constVal = LLVMNullValue()
    if (arrayConstantElems.isEmpty()) {
        constVal = unsafe { LLVMConstArray(elemLLVMType, CPointer<LLVMValueRef>(), 0u32) }
    } else {
        try (valuePtr = LibC.malloc<LLVMValueRef>(count: arrayConstantElems.size).asResource()) {
            var idx: Int64 = 0
            while (idx < arrayConstantElems.size) {
                unsafe { (valuePtr.value + idx).write(arrayConstantElems[idx]) }
                idx++
            }
            constVal = unsafe { LLVMConstArray(elemLLVMType, valuePtr.value, UInt32(arrayConstantElems.size)) }
        }
    }
    let arrayConstant = cgMod.GetOrCreateGlobalVariable(constVal, serialized, false)
    let dataSize = irBuilder.GetSizeT(cgMod.GetTypeSize(unsafe { LLVMGlobalGetValueType(arrayConstant) }))
    if (!arrayConstantElems.isEmpty() && elemType.GetSize().isSome() && !irBuilder.IsTypeContainsRef(elemLLVMType)) {
        // The immutable AS0 constant holds no managed slot and the RawArray is
        // freshly allocated, so its payload needs no GC barrier (ZGC
        // zBarrierSet.inline.hpp:395-426 only barriers zpointer slots).  Copy
        // from the AS0 global into the indexed element address (0, 1, 0)
        // instead of reinterpreting the global as an AS1 object view.
        let dstElemPtr = irBuilder.GetArrayElementAddr(arrTy, array, irBuilder.GetInt64(0), false)
        irBuilder.CopyNoRefOrMemCpy(unsafe { LLVMGlobalGetValueType(arrayConstant) }, dstElemPtr,
            arrayConstant, dataSize)
        return array
    }
    let arrPayloadPtr = irBuilder.GetPayloadFromObject(array)
    let arrPtr = irBuilder.CreateBitCast(arrPayloadPtr, unsafe { LLVMPointerType(arrayType, 1u32) },
        name: "arr.ptr")
    let arrDataPtr = irBuilder.CreateStructGEP(arrayType, arrPtr, 1u32, name: "arr.data")
    // The constant global is not a managed object; use a typed null source
    // base token.  LLVMNullValue() is a null C handle and crashes in
    // CreatePointerCast; LLVMConstNull(RefType) is the IR null object.
    let nullSrcBase = unsafe { LLVMConstNull(ArenaCGType.GetRefType(irBuilder.GetLLVMContext())) }
    irBuilder.CreateCopyTo(ArrayCopyToInfo(nullSrcBase, array, arrayConstant, arrDataPtr, dataSize, elemType))
    return array
}

public func GenerateRawArrayInitByValue(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let rawArrayInitByValue = chirExpr
    let cgMod = irBuilder.GetCGModule()
    let valueOperand = rawArrayInitByValue.Operand(2)
    let elemValue = cgMod.GetMappedCGValue(valueOperand)
    let sizeVal = cgMod.GetMappedCGValue(rawArrayInitByValue.Operand(1)).GetRawValue()
    let rawArrayType = rawArrayInitByValue.Operand(0).GetType().getOrThrow().GetTypeArgs()[0]
    let arrTy = rawArrayType
    let array = cgMod.GetMappedCGValue(rawArrayInitByValue.Operand(0)).GetRawValue()
    let isNullValue = if (let Some(localVar) <- valueOperand.AsLocalVar()) {
        localVar.DefExpr().getOrThrow().IsConstantNull()
    } else {
        false
    }
    if (isNullValue) {
        return array
    }
    let fresh = ArenaIsFreshArrayFill(chirExpr.state.reader, chirExpr.id,
        chirExpr.Operand(0).id, chirExpr.Operand(1).id)
    irBuilder.CallArrayInit(array, sizeVal, elemValue.GetRawValue(), arrTy, fresh: fresh)
    return array
}

private func FindRawArrayType(ty: ArenaTypeRef): Option<ArenaTypeRef> {
    if (let Some(rawArrayTy) <- (ty.AsRawArrayType())) {
        return rawArrayTy
    }
    let stripped = ty.StripAllRefs()
    if (let Some(rawArrayTy) <- (stripped.AsRawArrayType())) {
        return rawArrayTy
    }
    return None
}

private func GetRawArrayType(rawArrayValue: CGValue): Option<ArenaTypeRef> {
    if (let Some(rawArrayCGType) <- rawArrayValue.GetCGType()) {
        return FindRawArrayType(rawArrayCGType.GetOriginal())
    }
    return None
}

public func GenerateStore(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (chirExpr.OperandCount() < 2) {
        return LLVMNullValue()
    }
    // CHIR Store operands are (value, location): operand 0 is the value being stored, operand 1
    // is the destination address (a Ref). See chir Store.GetValue()/GetLocation().
    let valueOperand = chirExpr.Operand(0)
    let addrOperand = chirExpr.Operand(1)
    if (ShouldSkipNoOpStore(irBuilder.GetCGModule(), valueOperand, addrOperand)) {
        return LLVMNullValue()
    }
    if (let Some(homes) <- chirExpr.state.homes && homes.IsPlacedStore(chirExpr)) {
        return LLVMNullValue()
    }
    irBuilder.EmitLocation(chirExpr, removable: true)
    let value = irBuilder.GetCGModule().GetMappedCGValue(valueOperand)
    if (valueOperand.TestAttr(Attribute.FOREIGN)) {
        CJC_ASSERT(!unsafe { LLVMIsAFunction(value.GetRawValue()) }.isNull())
        if (!irBuilder.GetCGModule().GetCGContext().GetCompileOptions().freestanding &&
            !valueOperand.TestAttr(Attribute.FAST_NATIVE)) {
            AddFnAttr(value.GetRawValue(), CJ2C_ATTR)
        }
    }
    let addr = irBuilder.GetCGModule().GetMappedCGValue(addrOperand)
    if (let Some(boxRetStore) <- TryGenerateBoxRetValueStore(irBuilder, chirExpr, valueOperand, addrOperand, value, addr)) {
        return boxRetStore
    }
    return CreateTypedStoreForAddress(irBuilder, value, addr,
        strength: GetAddressStoreStrength(irBuilder, addrOperand, chirExpr),
        writeKind: ClassifyAddressWrite(irBuilder, addrOperand),
        isVolatileReference: IsVolatileReferenceAddress(irBuilder, addrOperand))
}

private func TryGenerateBoxRetValueStore(irBuilder: IRBuilder2, chirExpr: ArenaExpr, valueOperand: ArenaVal,
    addrOperand: ArenaVal, value: CGValue, addr: CGValue): Option<LLVMValueRef> {
    let addrLocal = addrOperand.AsLocalVar() ?? return None
    if (!addrLocal.IsRetValue()) {
        return None
    }
    let topLevelFunc = chirExpr.TopLevelFunc()
    let overrideSrcFuncType = topLevelFunc.GetOverrideSrcFuncType() ?? return None
    let addrTy = addrOperand.GetType() ?? return None
    let addrDerefTy = addrTy.StripAllRefs()
    if (!addrDerefTy.IsBox()) {
        return None
    }
    let typeArgs = addrDerefTy.GetTypeArgs()
    if (typeArgs.isEmpty()) {
        return None
    }

    let overrideSrcRetType = overrideSrcFuncType.GetReturnType()
    let retAddrType = irBuilder.GetCGContext().declarations.GetRefTy(overrideSrcRetType)
    let retAddrCGType = irBuilder.GetCGModule().GetArenaCGType(retAddrType)
    let retValueCGType = irBuilder.GetCGModule().GetArenaCGType(overrideSrcRetType)
    let needBoxExpr = overrideSrcRetType.IsGeneric() || retValueCGType.GetSize().isNone()
    let storeValCGType = if (overrideSrcRetType.IsGeneric()) { retValueCGType } else { retAddrCGType }
    var valueToStore = value.GetRawValue()
    if (!needBoxExpr) {
        if (let Some(valueLocal) <- valueOperand.AsLocalVar()) {
            if (let Some(ownerExpr) <- valueLocal.DefExpr()) {
                if (let Some(boxExpr) <- ownerExpr.OfKind(ExprKind.BOX)) {
                    valueToStore = irBuilder.GetCGModule().GetMappedCGValue(boxExpr.Operand(0)).GetRawValue()
                }
            }
        }
    }

    let typedValue = CGValue(valueToStore, storeValCGType, isSRetArg: value.IsSRetArg())
    let typedAddr = CGValue(addr.GetRawValue(), retAddrCGType, isSRetArg: addr.IsSRetArg())
    return Some(irBuilder.CreateStore(typedValue, typedAddr, typeArgs[0]))
}

public func CreateTypedStoreForAddress(irBuilder: IRBuilder2, value: CGValue, addr: CGValue,
    boxType!: Option<ArenaTypeRef> = None, strength!: GCWriteStrength = GCWriteStrength.UNKNOWN,
    writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY, isVolatileReference!: Bool = false): LLVMValueRef {
    if (isVolatileReference) {
        return irBuilder.CallReferenceVolatileStore(value.GetRawValue(), addr.GetRawValue())
    }
    if (let Some(genericStore) <- irBuilder.TryCreateGenericStore(value, addr, boxType: boxType, strength: strength, writeKind: writeKind)) {
        return genericStore
    }
    if (let Some(memberStore) <- irBuilder.TryCreateManagedMemberStore(value, addr, strength, writeKind: writeKind)) {
        return memberStore
    }
    if (let Some(valueCGType) <- value.GetCGType()) {
        let addrCGType = addr.GetCGType().getOrThrow()
        let destCGType = addrCGType.GetPointeeCGType().getOrThrow()
        if (destCGType.kind != TypeKind.TYPE_REFTYPE && valueCGType.kind == TypeKind.TYPE_REFTYPE) {
            let valueElementCGType = valueCGType.GetPointeeCGType().getOrThrow()
            if (valueElementCGType.GetSize().isSome()) {
                if (destCGType.GetSize().isNone()) {
                    let dataPtr = irBuilder.GetPayloadFromObject(addr.GetRawValue())
                    let layout = valueElementCGType.GetLayoutType()
                    let payload = if (layout.isNull()) { valueElementCGType.GetLLVMType() } else { layout }
                    return irBuilder.StoreHeapPayload(payload, addr.GetRawValue(), dataPtr, value.GetRawValue(),
                        writeKind: writeKind)
                }
            } else {
                CJC_ASSERT(destCGType.GetSize().isNone())
                if (IsAddressSpacePointer(addr.GetRawValue(), 1u32) &&
                    IsAddressSpacePointer(value.GetRawValue(), 0u32)) {
                    let size = irBuilder.GetSize32(valueCGType.GetOriginal(), valueCGType)
                    return irBuilder.CallGCWriteGenericPayload(addr.GetRawValue(), value.GetRawValue(), size)
                }
                let typeInfo = irBuilder.CreateTypeInfo(boxType ?? valueCGType.GetOriginal())
                let isLocal = match (writeKind) {
                    case ModalWriteKind.ORDINARY => false
                    case _ => true
                }
                return irBuilder.CallAssignGeneric(addr.GetRawValue(), value.GetRawValue(), typeInfo,
                    isLocal: isLocal)
            }
        }
    }
    if (let Some(structPtrStore) <- TryStoreStructPtrValueForAddress(irBuilder, value, addr, writeKind)) {
        return structPtrStore
    }
    if (let Some(valueCGType) <- value.GetCGType()) {
        if (let Some(addrCGType) <- addr.GetCGType()) {
            if (valueCGType.IsVArrayPtrType() && addrCGType.IsVArrayPtrType()) {
                let valueType = valueCGType.GetPointeeCGType().getOrThrow().GetLLVMType()
                if (!irBuilder.IsTypeContainsRef(valueType)) {
                    irBuilder.CopyNativeAggregate(valueType, value.GetRawValue(), addr.GetRawValue())
                    return LLVMNullValue()
                }
                let size = irBuilder.GetSizeT(irBuilder.GetCGModule().GetTypeSize(valueType))
                irBuilder.CopyReferenceAggregateToNative(valueType, addr.GetRawValue(),
                    value.GetRawValue(), size)
                return LLVMNullValue()
            }
        }
    }
    let storedValue = StoreValueForAddress(irBuilder, value, addr)
    if (let Some(staticAggregateStore) <- TryStoreStaticAggregateValueForAddress(irBuilder, storedValue, addr)) {
        return staticAggregateStore
    }
    if (ShouldUseGCStaticWriteBarrier(irBuilder, addr) && ShouldUseGCStaticRefWriteBarrier(addr)) {
        return irBuilder.CallGCWriteStaticRef(storedValue, addr.GetRawValue())
    }
    return irBuilder.CreateStore(storedValue, addr.GetRawValue())
}

private func IsPointerLLVMValue(value: LLVMValueRef): Bool {
    let rawTy = unsafe { LLVMTypeOf(value) }
    return !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 12
}

private func IsPointerLLVMType(ty: LLVMTypeRef): Bool {
    return !ty.isNull() && unsafe { LLVMGetTypeKind(ty) } == 12
}

private func IsBareGCRefLLVMType(ty: LLVMTypeRef): Bool {
    return IsPointerLLVMType(ty) && unsafe { LLVMGetPointerAddressSpace(ty) } == 1u32
}

private func ShouldUseGCStaticWriteBarrier(irBuilder: IRBuilder2, addr: CGValue): Bool {
    if (!irBuilder.IsGlobalVariableBasePtr(addr.GetRawValue())) {
        return false
    }
    let addrCGType = addr.GetCGType() ?? return false
    let destCGType = addrCGType.GetPointeeCGType() ?? return false
    return irBuilder.IsTypeContainsRef(destCGType.GetLLVMType())
}

private func ShouldUseGCStaticRefWriteBarrier(addr: CGValue): Bool {
    let addrCGType = addr.GetCGType() ?? return false
    let destCGType = addrCGType.GetPointeeCGType() ?? return false
    return IsBareGCRefLLVMType(destCGType.GetLLVMType())
}

private func StoreValueForAddress(irBuilder: IRBuilder2, value: CGValue, addr: CGValue): LLVMValueRef {
    let raw = value.GetRawValue()
    if (!IsPointerLLVMValue(raw)) {
        return raw
    }
    if (let Some(valueCGType) <- value.GetCGType()) {
        let valueTy = valueCGType.GetOriginal().StripAllRefs()
        if (valueCGType.kind != TypeKind.TYPE_REFTYPE && (valueTy.IsStruct() || valueTy.IsTuple() || valueTy.IsVArray())) {
            return irBuilder.CreateLoad(valueCGType.GetLLVMType(), raw, name: "store.value")
        }
    }
    if (let Some(addrCGType) <- addr.GetCGType()) {
        if (let Some(destCGType) <- addrCGType.GetPointeeCGType()) {
            let destTy = destCGType.GetLLVMType()
            let valueCGType = value.GetCGType() ?? return raw
            if (ShouldLoadInlineValueForAddressStore(valueCGType, destCGType)) {
                if (ShouldLoadInlineObjectPayloadForAddressStore(valueCGType)) {
                    let payload = irBuilder.GetPayloadFromObject(raw)
                    let payloadPtr = irBuilder.CreateBitCast(payload,
                        unsafe { LLVMPointerType(destCGType.GetLLVMType(), 1u32) }, name: "store.ref.payload")
                    if (IsBareGCRefLLVMType(destCGType.GetLLVMType())) {
                        return irBuilder.CallGCReadRef(raw, payloadPtr)
                    }
                    return irBuilder.CreateLoad(destCGType.GetLLVMType(), payloadPtr, name: "store.ref.payload.value")
                }
                return irBuilder.CreateLoad(destCGType.GetLLVMType(), raw, name: "store.ref.value")
            }
            if (destCGType.IsVArrayType()) {
                return irBuilder.CreateLoad(destTy, raw, name: "store.value")
            }
            if (IsPointerLLVMType(destTy)) {
                return irBuilder.CreatePointerCast(raw, destTy, name: "store.ptr.cast")
            }
        }
    }
    return raw
}

private func ShouldLoadInlineValueForAddressStore(valueCGType: ArenaCGType, destCGType: ArenaCGType): Bool {
    if (valueCGType.kind != TypeKind.TYPE_REFTYPE || destCGType.kind == TypeKind.TYPE_REFTYPE || destCGType.GetSize().isNone()) {
        return false
    }
    if (IsBareGCRefLLVMType(destCGType.GetLLVMType())) {
        return false
    }
    let destTy = destCGType.GetOriginal().StripAllRefs()
    if (destTy.IsCPointer() || destTy.IsCString() || destTy.IsCFunc()) {
        return false
    }
    let valueElementCGType = valueCGType.GetPointeeCGType() ?? return false
    let valueElementTy = valueElementCGType.GetOriginal().StripAllRefs()
    if (valueElementTy.IsCPointer() || valueElementTy.IsCString() || valueElementTy.IsCFunc()) {
        return false
    }
    return valueElementTy.IsEqual(destTy)
}

private func ShouldLoadInlineObjectPayloadForAddressStore(valueCGType: ArenaCGType): Bool {
    let valueTy = valueCGType.GetOriginal().StripAllRefs()
    if (valueTy.IsRawArray() || valueTy.IsClass() || valueTy.IsBox() || valueTy.IsString()) {
        return true
    }
    let valueElementCGType = valueCGType.GetPointeeCGType() ?? return false
    return !(valueElementCGType.IsStructType() || valueElementCGType.IsVArrayType())
}

private func TryStoreStructPtrValueForAddress(irBuilder: IRBuilder2, value: CGValue,
    addr: CGValue, writeKind: ModalWriteKind): Option<LLVMValueRef> {
    let raw = value.GetRawValue()
    if (!IsPointerLLVMValue(raw)) {
        return None
    }
    let valueCGType = value.GetCGType() ?? return None
    let addrCGType = addr.GetCGType() ?? return None
    let destCGType = addrCGType.GetPointeeCGType() ?? return None
    let destKind = unsafe { LLVMGetTypeKind(destCGType.GetLLVMType()) }
    if (destKind != LLVM_STRUCT_TYPE_KIND && destKind != LLVM_ARRAY_TYPE_KIND) {
        return None
    }
    let valueTy = valueCGType.GetOriginal().StripAllRefs()
    let pointerBackedEnumValue = valueCGType.IsOptionLikeNonRef() || valueCGType.IsOptionLikeStructNiche()
    if (!(valueCGType.IsStructPtrType() || valueTy.IsString() ||
        (valueCGType.IsReference() && valueTy.IsEnum() && !IsAddressSpacePointer(raw, 1u32)) ||
        (!valueCGType.IsReference() && (valueTy.IsStruct() || valueTy.IsTuple() || valueTy.IsEnum() ||
            valueTy.IsVArray())) ||
        pointerBackedEnumValue)) {
        return None
    }
    let fieldSize = destCGType.GetSize() ?? 0
    if (fieldSize == 0) {
        return Some(LLVMNullValue())
    }
    let aggregateType = destCGType.GetLLVMType()
    let dest = addr.GetRawValue()
    if (irBuilder.IsTypeContainsRef(aggregateType)) {
        let untrusted = irBuilder.IsUntrustedRefCHIRType(destCGType.GetOriginal())
        let fieldSizeValue = irBuilder.GetSizeT(UInt64(fieldSize))
        if (irBuilder.IsGlobalVariableBasePtr(dest)) {
            let source = irBuilder.ReadManagedAggregateSourceIfNeeded(raw, aggregateType, fieldSizeValue,
                untrustedRef: untrusted)
            return Some(CallGCWriteStaticStruct(irBuilder, dest, source, fieldSizeValue, aggregateType))
        }
        if (IsAddressSpacePointer(dest, 1u32) && !irBuilder.IsPlainLocalReferenceAddress(dest)) {
            let source = irBuilder.ReadManagedAggregateSourceIfNeeded(raw, aggregateType, fieldSizeValue,
                untrustedRef: untrusted)
            let baseObj = irBuilder.GetTrackedManagedBase(dest) ?? dest
            return Some(irBuilder.CallGCWriteStruct(baseObj, dest, source, fieldSizeValue, aggregateType,
                writeKind: writeKind))
        }
        irBuilder.CopyReferenceAggregateToNative(aggregateType, dest, raw, fieldSizeValue, untrustedRef: untrusted)
    } else {
        // Carry the aggregate layout through the no-reference intrinsic for
        // both records and byte-array enum layouts. A typed load/store sequence
        // can be folded back into an unproven memcpy when the source is an
        // opaque by-pointer argument.
        return Some(irBuilder.CopyNoRefOrMemCpy(aggregateType, dest, raw, irBuilder.GetSizeT(UInt64(fieldSize))))
    }
    return Some(LLVMNullValue())
}

private func TryStoreStaticAggregateValueForAddress(irBuilder: IRBuilder2, storedValue: LLVMValueRef,
    addr: CGValue): Option<LLVMValueRef> {
    if (!ShouldUseGCStaticWriteBarrier(irBuilder, addr) || ShouldUseGCStaticRefWriteBarrier(addr)) {
        return None
    }
    let addrCGType = addr.GetCGType() ?? return None
    let destCGType = addrCGType.GetPointeeCGType() ?? return None
    let aggregateType = destCGType.GetLLVMType()
    let fieldSizeValue = irBuilder.GetSizeT(UInt64(destCGType.GetSize() ?? 0))
    let storedType = unsafe { LLVMTypeOf(storedValue) }
    let source = if (IsPointerLLVMType(storedType)) {
        irBuilder.ReadManagedAggregateSourceIfNeeded(storedValue, aggregateType, fieldSizeValue,
            untrustedRef: irBuilder.IsUntrustedRefCHIRType(destCGType.GetOriginal()))
    } else {
        let kind = unsafe { LLVMGetTypeKind(storedType) }
        if (kind != LLVM_STRUCT_TYPE_KIND && kind != LLVM_ARRAY_TYPE_KIND && kind != LLVM_VECTOR_TYPE_KIND &&
            kind != LLVM_SCALABLE_VECTOR_TYPE_KIND) {
            return None
        }
        let temp = irBuilder.CreateEntryAlloca(aggregateType, name: "gcwrite.static.agg.tmp")
        let _ = irBuilder.CreateStore(storedValue, temp)
        temp
    }
    return Some(CallGCWriteStaticStruct(irBuilder, addr.GetRawValue(), source, fieldSizeValue, aggregateType))
}

private func CallGCWriteStaticStruct(irBuilder: IRBuilder2, dest: LLVMValueRef, source: LLVMValueRef,
    size: LLVMValueRef, aggType: LLVMTypeRef): LLVMValueRef {
    let sizeType = unsafe { LLVMTypeOf(size) }
    if (!sizeType.isNull() && unsafe { LLVMGetTypeKind(sizeType) } == 8 &&
        unsafe { LLVMIsAInstruction(size) }.isNull() && unsafe { LLVMIsAArgument(size) }.isNull() &&
        unsafe { LLVMConstIntGetZExtValue(size) } == 0u64) {
        return LLVMNullValue()
    }
    irBuilder.CheckNoWriteBarrierRec()
    return irBuilder.CallGCWriteStaticAgg(aggType, ArrayList<LLVMValueRef>([dest, source, size]))
}

public func GenerateGetElementRef(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (chirExpr.OperandCount() == 0) {
        return LLVMNullValue()
    }
    let baseValue = irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(0))
    if (let Some(staticElementRef) <- chirExpr.OfKind(ExprKind.GET_ELEMENT_REF)) {
        irBuilder.EmitLocation(staticElementRef)
        let path = staticElementRef.IndexPath()
        if (path.isEmpty()) {
            return LLVMNullValue()
        }
        let base = staticElementRef.Operand(0)
        CJC_ASSERT(base.GetType().getOrThrow().IsRef() || base.GetType().getOrThrow().IsGeneric())
        if (let Some(enumType) <- (DeRef(base.GetType().getOrThrow()).AsEnumType())) {
            CJC_ASSERT(path[0] == 0u64)
            let cgEnumType = irBuilder.GetCGModule().GetArenaCGType(enumType)
            let layoutType = cgEnumType.GetLayoutType()
            let value = irBuilder.CreateLoad(baseValue)
            if (cgEnumType.IsCommonEnum()) {
                let payload = irBuilder.GetPayloadFromObject(value)
                let tagLLVMType = unsafe {
                    LLVMPointerType(LLVMInt32TypeInContext(irBuilder.GetLLVMContext().raw), 1u32)
                }
                return irBuilder.CreateBitCast(payload, tagLLVMType)
            }
            if (cgEnumType.IsOptionLikeNonRef()) {
                let payload = if (cgEnumType.GetSize().isSome()) {
                    value
                } else {
                    irBuilder.CreateBitCast(irBuilder.GetPayloadFromObject(value),
                        unsafe { LLVMPointerType(layoutType, 1u32) })
                }
                return irBuilder.CreateStructGEP(layoutType, payload, 0u32)
            }
            if (cgEnumType.IsOptionLikeRef() || cgEnumType.IsOptionLikeStructNiche()) {
                let retValue = irBuilder.CreateEntryAlloca(
                    unsafe { LLVMInt1TypeInContext(irBuilder.GetLLVMContext().raw) })
                let tag = irBuilder.GetOptionLikeReferenceTag(cgEnumType, value)
                irBuilder.CreateStore(tag, retValue)
                return retValue
            }
            if (cgEnumType.IsOptionLikeT()) {
                return GetElementRefOfOptionLikeT(irBuilder, enumType, cgEnumType.IsAntiOptionLike(), value)
            }
            if (cgEnumType.IsAllAssociatedValuesAreNonRef()) {
                let tagLLVMType = unsafe {
                    LLVMPointerType(LLVMInt32TypeInContext(irBuilder.GetLLVMContext().raw), 0u32)
                }
                return irBuilder.CreateBitCast(value, tagLLVMType)
            }
            if (cgEnumType.IsZeroSizeEnum()) {
                let i32Type = unsafe { LLVMInt32TypeInContext(irBuilder.GetLLVMContext().raw) }
                let retValue = irBuilder.CreateEntryAlloca(i32Type)
                irBuilder.CreateStore(unsafe { LLVMConstInt(i32Type, 0u64, 0) }, retValue)
                return retValue
            }
            CJC_ABORT()
        }
        return irBuilder.CreateGEP(baseValue, path, name: "gep").GetRawValue()
    }
    if (let Some(elementByName) <- chirExpr.OfKind(ExprKind.GET_ELEMENT_BY_NAME)) {
        if (let Some(locationTy) <- elementByName.Operand(0).GetType()) {
            if (let Some(path) <- ResolveElementPathByNames(
                irBuilder.GetCGModule(), locationTy, elementByName.NamePath())) {
                if (path.isEmpty()) {
                    return LLVMNullValue()
                }
                return irBuilder.CreateGEP(baseValue, path, name: "gep").GetRawValue()
            }
        }
        return LLVMNullValue()
    }
    let indices = BuildElementIndices(irBuilder, chirExpr)
    if (indices.isEmpty()) {
        return LLVMNullValue()
    }
    return CreateElementAddress(irBuilder, baseValue, indices, "gep")
}

private func GetElementRefOfOptionLikeT(irBuilder: IRBuilder2, chirEnumType: ArenaTypeRef,
    isAntiOptionLike: Bool, enumValue: LLVMValueRef): LLVMValueRef {
    let i1Type = unsafe { LLVMInt1TypeInContext(irBuilder.GetLLVMContext().raw) }
    let retValue = irBuilder.CreateEntryAlloca(i1Type)
    let payload = irBuilder.GetPayloadFromObject(enumValue)
    let isRef = irBuilder.CreateTypeInfoIsReferenceCall(chirEnumType.GetTypeArgs()[0])
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>(["ref", "nonRef", "end"]))
    CJC_ASSERT(blocks.size == 3)
    irBuilder.CreateCondBr(isRef, blocks[0], blocks[1])

    irBuilder.SetInsertPoint(blocks[0])
    let refPayload = irBuilder.CallGCRead(ArrayList<LLVMValueRef>([enumValue, payload]))
    let refResult = if (isAntiOptionLike) {
        irBuilder.CallIntrinsicIsNonNull(refPayload)
    } else {
        irBuilder.CallIntrinsicIsNull(refPayload)
    }
    irBuilder.CreateStore(refResult, retValue)
    irBuilder.CreateBr(blocks[2])

    irBuilder.SetInsertPoint(blocks[1])
    let i1PtrType = unsafe { LLVMPointerType(i1Type, 1u32) }
    let nonRefResult = irBuilder.CreateLoad(i1Type, irBuilder.CreateBitCast(payload, i1PtrType))
    irBuilder.CreateStore(nonRefResult, retValue)
    irBuilder.CreateBr(blocks[2])

    irBuilder.SetInsertPoint(blocks[2])
    return retValue
}

public func GenerateStoreElementRef(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (let Some(storeElementRef) <- chirExpr.OfKind(ExprKind.STORE_ELEMENT_REF)) {
        let path = storeElementRef.IndexPath()
        let rhs = storeElementRef.Operand(0)
        let lhs = storeElementRef.Operand(1)
        let locationTy = lhs.GetType().getOrThrow()
        CJC_ASSERT(locationTy.IsRef() && !path.isEmpty())
        let storeValue = irBuilder.GetCGModule().GetMappedCGValue(rhs)
        let storePlace = irBuilder.GetCGModule().GetMappedCGValue(lhs)
        let srcCGType = irBuilder.GetCGModule().ResolveType(rhs.TypeId())
        if (srcCGType.GetSize().isNone() && IsThisArgOfStructMethod(rhs)) {
            let copySource = if (HasAttributeAtIndex(irBuilder.GetInsertFunction(), UInt32.Max,
                THIS_PARAM_HAS_TI_ATTR)) {
                irBuilder.GetPayloadFromObject(storeValue.GetRawValue())
            } else {
                storeValue.GetRawValue()
            }
            let typeInfoOfSrc = irBuilder.CreateTypeInfo(srcCGType.GetOriginal())
            let size = irBuilder.GetLayoutSize32(srcCGType.GetOriginal(), srcCGType)
            let parameters = ArrayList<LLVMValueRef>()
            parameters.add(typeInfoOfSrc)
            parameters.add(size)
            let tmp = irBuilder.CallClassIntrinsicAlloc(parameters)
            // An unsized generic struct lowers to the i8 placeholder,
            // so its LLVM type never reports managed
            // slots although the instantiated payload may hold references.
            // Copy through the TypeInfo-driven generic barrier, exactly as the
            // Box twin does (TypeCastImpl.cj:160-183): a tracked heap `this`
            // becomes gcread.generic(tmp, this.basePtr, this, size), whose
            // runtime copy applies the load barrier to every source reference
            // before publishing it into the fresh box (ZGC
            // zBarrierSet.inline.hpp:329-346 oop_copy_one).
            irBuilder.CallGCWriteGenericPayloadFromSrc(tmp, copySource, size, typeInfoOfSrc)
            let destAddr = irBuilder.CreateGEP(storePlace, path)
            let destElementType = destAddr.GetCGType().getOrThrow().GetPointeeCGType().getOrThrow()
            return irBuilder.CreateStore(CGValue(tmp, destElementType), destAddr)
        }
        if (ShouldSkipNoOpElementStore(rhs, lhs)) {
            return LLVMNullValue()
        }
        if (let Some(homes) <- chirExpr.state.homes && homes.IsPlacedStore(chirExpr)) {
            return LLVMNullValue()
        }
        irBuilder.EmitLocation(storeElementRef)
        let storeAddr = irBuilder.CreateGEP(storePlace, path, name: "store.elem.addr")
        if (rhs.TestAttr(Attribute.FOREIGN)) {
            if (!irBuilder.GetCGModule().GetCGContext().GetCompileOptions().freestanding &&
                !rhs.TestAttr(Attribute.FAST_NATIVE)) {
                AddFnAttr(storeValue.GetRawValue(), CJ2C_ATTR)
            }
        }
        return CreateTypedStoreForAddress(irBuilder, storeValue, storeAddr,
            strength: GetMemberStoreStrength(irBuilder, lhs, path, chirExpr),
            writeKind: ClassifyMemberWrite(irBuilder, lhs, path),
            isVolatileReference: IsVolatileReferenceMember(irBuilder, lhs, path))
    }
    if (let Some(storeByName) <- chirExpr.OfKind(ExprKind.STORE_ELEMENT_BY_NAME)) {
        if (let Some(locationTy) <- storeByName.Operand(1).GetType()) {
            if (let Some(path) <- ResolveElementPathByNames(
                irBuilder.GetCGModule(), locationTy, storeByName.NamePath())) {
                if (ShouldSkipNoOpElementStore(storeByName.Operand(0), storeByName.Operand(1))) {
                    return LLVMNullValue()
                }
                let byNameValue = irBuilder.GetCGModule().GetMappedCGValue(storeByName.Operand(0))
                let byNamePlace = irBuilder.GetCGModule().GetMappedCGValue(storeByName.Operand(1))
                let byNameAddr = irBuilder.CreateGEP(byNamePlace, path, name: "store.elem.addr")
                if (byNameAddr.GetRawValue().isNull()) {
                    return LLVMNullValue()
                }
                if (storeByName.Operand(0).TestAttr(Attribute.FOREIGN)) {
                    if (!irBuilder.GetCGModule().GetCGContext().GetCompileOptions().freestanding &&
                        !storeByName.Operand(0).TestAttr(Attribute.FAST_NATIVE)) {
                        AddFnAttr(byNameValue.GetRawValue(), CJ2C_ATTR)
                    }
                }
                return CreateTypedStoreForAddress(irBuilder, byNameValue, byNameAddr,
                    strength: GetMemberStoreStrength(irBuilder, storeByName.Operand(1), path, chirExpr),
                    writeKind: ClassifyMemberWrite(irBuilder, storeByName.Operand(1), path),
                    isVolatileReference: IsVolatileReferenceMember(irBuilder, storeByName.Operand(1), path))
            }
        }
    }
    return LLVMNullValue()
}

private func IsAddressSpacePointer(value: LLVMValueRef, addressSpace: UInt32): Bool {
    let rawTy = unsafe { LLVMTypeOf(value) }
    return !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 12 &&
        unsafe { LLVMGetPointerAddressSpace(rawTy) } == addressSpace
}

private func StoreRawArrayElement(irBuilder: IRBuilder2, rawArrayValue: LLVMValueRef, elementCGType: ArenaCGType,
    elementValue: CGValue, elementPtr: LLVMValueRef, writeKind: ModalWriteKind): LLVMValueRef {
    let rawElementValue = elementValue.GetRawValue()
    // Enums with associated non-reference values use a byte-array LLVM
    // representation even though their CHIR kind is TYPE_ENUM. Treat every
    // aggregate LLVM element as an aggregate copy so an opaque by-pointer
    // value cannot fall through to a bare store/memcpy.
    let elementKind = unsafe { LLVMGetTypeKind(elementCGType.GetLLVMType()) }
    if (elementKind == LLVM_STRUCT_TYPE_KIND || elementKind == LLVM_ARRAY_TYPE_KIND) {
        return StoreRawArrayAggregateElement(irBuilder, rawArrayValue, elementCGType, elementValue, elementPtr,
            writeKind)
    }
    if (elementCGType.IsReference()) {
        return irBuilder.CallGCWrite(rawElementValue, rawArrayValue, elementPtr, GCWriteStrength.STRONG,
            writeKind: writeKind)
    }
    return irBuilder.CreateStore(rawElementValue, elementPtr)
}

private func StoreRawArrayAggregateElement(irBuilder: IRBuilder2, rawArrayValue: LLVMValueRef,
    elementCGType: ArenaCGType, elementValue: CGValue, elementPtr: LLVMValueRef,
    writeKind: ModalWriteKind): LLVMValueRef {
    let rawElementValue = elementValue.GetRawValue()
    let valueCGType = elementValue.GetCGType() ?? return irBuilder.CreateStore(rawElementValue, elementPtr)
    let elementType = elementCGType.GetLLVMType()
    if (!IsPointerBackedRawArrayAggregateValue(valueCGType, elementCGType)) {
        if (!irBuilder.IsTypeContainsRef(elementType)) {
            // First-class aggregates and enum byte-array values still need a
            // typed source address before publication into the heap array.
            return irBuilder.StoreHeapPayload(elementType, rawArrayValue, elementPtr, rawElementValue,
                writeKind: writeKind)
        }
        if (unsafe { LLVMTypeOf(rawElementValue) }.toUIntNative() == elementType.toUIntNative() &&
            irBuilder.IsTypeContainsRef(elementType)) {
            return irBuilder.StoreHeapPayload(elementType, rawArrayValue, elementPtr, rawElementValue,
                writeKind: writeKind)
        }
        return irBuilder.CreateStore(rawElementValue, elementPtr)
    }
    let size = if (let Some(elementSize) <- elementCGType.GetSize()) { elementSize } else { 0 }
    let sizeValue = irBuilder.GetSizeT(UInt64(size))
    if (irBuilder.IsTypeContainsRef(elementType)) {
        let source = irBuilder.ReadManagedAggregateSourceIfNeeded(rawElementValue, elementType, sizeValue,
            untrustedRef: irBuilder.IsUntrustedRefCHIRType(elementCGType.GetOriginal()))
        return irBuilder.CallGCWriteStruct(rawArrayValue, elementPtr, source, sizeValue, elementType,
            writeKind: writeKind)
    }
    // Typed no-ref copy instead of a bare memcpy whose source provenance the
    // CJ IR verifier cannot recover.
    return irBuilder.CopyNoRefOrMemCpy(elementType, elementPtr, rawElementValue, sizeValue)
}

private func IsPointerBackedRawArrayAggregateValue(valueCGType: ArenaCGType, elementCGType: ArenaCGType): Bool {
    if (valueCGType.IsStructPtrType() && elementCGType.IsStructType()) {
        return true
    }
    if (IsVArrayPtrValue(valueCGType) && elementCGType.IsVArrayType()) {
        return true
    }
    if (valueCGType.GetOriginal().StripAllRefs().IsString() && elementCGType.IsStructType()) {
        return true
    }
    if (!valueCGType.IsReference()) {
        return false
    }
    let valueElementCGType = valueCGType.GetPointeeCGType() ?? return false
    return valueElementCGType.GetOriginal().StripAllRefs().IsEqual(elementCGType.GetOriginal().StripAllRefs())
}

private func IsVArrayPtrValue(cgType: ArenaCGType): Bool {
    if (!cgType.IsPointerType()) {
        return false
    }
    let elementType = cgType.GetPointeeCGType() ?? return false
    return elementType.IsVArrayType()
}

private func ShouldSkipNoOpStore(cgMod: CGModule, value: ArenaVal, location: ArenaVal): Bool {
    if (IsConstantNullClassValue(value)) {
        return true
    }
    return IsNoOpStoreToRet(cgMod, value, location)
}

// Upstream 1bac07c4 MemoryExprDispatcher.cpp:69, IsNoOpStoreToRet.
private func IsNoOpStoreToRet(cgMod: CGModule, value: ArenaVal, location: ArenaVal): Bool {
    let localLocation = location.AsLocalVar() ?? return false
    if (!localLocation.IsRetValue()) {
        return false
    }
    if (value.GetType().getOrThrow().IsUnit()) {
        return true
    }
    if (cgMod.GetCGContext().GetCompileOptions().optimizationLevel == OptimizationLevel.O0) {
        return false
    }
    if (!(value.IsLocalVar())) {
        return false
    }
    let valueCG = cgMod.GetMappedValue(value) ?? return false
    let addrCG = cgMod.GetMappedValue(location) ?? return false
    return valueCG.GetRawValue().toUIntNative() == addrCG.GetRawValue().toUIntNative()
}

// Element stores address a field, not the return slot itself. Upstream
// MemoryExprDispatcher.cpp:285-290 retains only null-class and unit-ret skips here.
private func ShouldSkipNoOpElementStore(value: ArenaVal, location: ArenaVal): Bool {
    if (IsConstantNullClassValue(value)) {
        return true
    }
    if (let Some(localLocation) <- location.AsLocalVar()) {
        if (localLocation.IsRetValue()) {
            if (let Some(valueTy) <- value.GetType()) {
                return valueTy.IsUnit()
            }
        }
    }
    return false
}

private func IsConstantNullClassValue(value: ArenaVal): Bool {
    if (let Some(localValue) <- value.AsLocalVar()) {
        if (let Some(ownerExpr) <- localValue.DefExpr()) {
            if (ownerExpr.IsConstantNull()) {
                if (let Some(valueTy) <- value.GetType()) {
                    return valueTy.IsClass()
                }
            }
        }
    }
    return false
}

private func BuildElementIndices(irBuilder: IRBuilder2, chirExpr: ArenaExpr): ArrayList<LLVMValueRef> {
    if (let Some(staticElementRef) <- chirExpr.OfKind(ExprKind.GET_ELEMENT_REF)) {
        return BuildStaticElementIndices(irBuilder, staticElementRef.IndexPath())
    }
    if (let Some(elementByName) <- chirExpr.OfKind(ExprKind.GET_ELEMENT_BY_NAME)) {
        if (let Some(locationTy) <- elementByName.Operand(0).GetType()) {
            if (let Some(path) <- ResolveElementPathByNames(
                irBuilder.GetCGModule(), locationTy, elementByName.NamePath())) {
                return BuildStaticElementIndices(irBuilder, path)
            }
        }
        return ArrayList<LLVMValueRef>()
    }
    let dynamicIndices = ArrayList<LLVMValueRef>()
    var idx: Int64 = 1
    while (idx < chirExpr.OperandCount()) {
        dynamicIndices.add(irBuilder.GetCGModule().GetMappedCGValue(chirExpr.Operand(idx)).GetRawValue())
        idx++
    }
    return dynamicIndices
}

private func BuildStaticElementIndices(irBuilder: IRBuilder2, path: ArrayList<UInt64>): ArrayList<LLVMValueRef> {
    let indices = ArrayList<LLVMValueRef>()
    if (path.isEmpty()) {
        return indices
    }
    indices.add(LLVMConstI32(irBuilder, 0u64))
    for (pathItem in path) {
        indices.add(LLVMConstI32(irBuilder, pathItem))
    }
    return indices
}

private func LLVMConstI32(irBuilder: IRBuilder2, value: UInt64): LLVMValueRef {
    return unsafe { LLVMConstInt(LLVMInt32TypeInContext(irBuilder.GetLLVMContext().raw), value, 0) }
}

private func CreateElementAddress(irBuilder: IRBuilder2, baseValue: CGValue, indices: ArrayList<LLVMValueRef>,
    name: String): LLVMValueRef {
    if (indices.isEmpty()) {
        return baseValue.GetRawValue()
    }
    if (let Some(baseType) <- baseValue.GetCGType()) {
        if (let Some(elementType) <- baseType.GetPointeeCGType()) {
            if (let Some(rawArrayTy) <- (baseType.GetOriginal().StripAllRefs().AsRawArrayType())) {
                let layoutType = ArenaCGType.GenerateArrayLayoutType(irBuilder.GetCGModule(), rawArrayTy)
                let payload = irBuilder.GetPayloadFromObject(baseValue.GetRawValue())
                let typedPayload = irBuilder.CreateBitCast(payload,
                    unsafe { LLVMPointerType(layoutType, 1u32) }, name: name + ".payload")
                let arrayIndices = ArrayList<LLVMValueRef>()
                arrayIndices.add(LLVMConstI32(irBuilder, 0u64))
                arrayIndices.add(LLVMConstI32(irBuilder, 1u64))
                let start = if (indices.size > 1) { 1 } else { 0 }
                var idx = start
                while (idx < indices.size) {
                    arrayIndices.add(indices[idx])
                    idx++
                }
                return irBuilder.CreateGEP(layoutType, typedPayload, arrayIndices, name: name)
            }
            if (baseType.GetOriginal().StripAllRefs().IsClass()) {
                let layoutType = elementType.GetLayoutType()
                let payload = irBuilder.GetPayloadFromObject(baseValue.GetRawValue())
                let typedPayload = irBuilder.CreateBitCast(payload,
                    unsafe { LLVMPointerType(layoutType, 1u32) }, name: name + ".payload")
                return irBuilder.CreateGEP(layoutType, typedPayload,
                    AdjustAutoEnvClassFieldIndices(baseType.GetOriginal(), indices), name: name)
            }
            return irBuilder.CreateGEP(elementType.GetLLVMType(), baseValue.GetRawValue(), indices, name: name)
        }
        if (baseType.IsStructType() || baseType.IsVArrayType()) {
            let baseSlot = irBuilder.CreateEntryAlloca(baseType, name: name + ".base")
            irBuilder.CreateStore(baseValue.GetRawValue(), baseSlot)
            return irBuilder.CreateGEP(baseType.GetLLVMType(), baseSlot, indices, name: name)
        }
        return irBuilder.CreateGEP(baseType.GetLLVMType(), baseValue.GetRawValue(), indices, name: name)
    }
    return LLVMNullValue()
}

private func AdjustAutoEnvClassFieldIndices(baseTy: ArenaTypeRef, indices: ArrayList<LLVMValueRef>): ArrayList<LLVMValueRef> {
    let prefix = AutoEnvCallableAbiFieldCount(baseTy)
    if (prefix == 0u64 || indices.size < 2) {
        return indices
    }
    let adjusted = ArrayList<LLVMValueRef>()
    var idx: Int64 = 0
    while (idx < indices.size) {
        if (idx == 1) {
            let rawIndex = unsafe { LLVMConstIntGetZExtValue(indices[idx]) }
            adjusted.add(unsafe { LLVMConstInt(LLVMTypeOf(indices[idx]), rawIndex + prefix, 0) })
        } else {
            adjusted.add(indices[idx])
        }
        idx++
    }
    return adjusted
}

private func AutoEnvCallableAbiFieldCount(baseTy: ArenaTypeRef): UInt64 {
    return if (IsAutoEnvType(baseTy)) { 2u64 } else { 0u64 }
}

public func ResolveElementPathByNames(cgMod: CGModule, baseTy: ArenaTypeRef,
    names: ArrayList<String>): Option<ArrayList<UInt64>> {
    if (names.isEmpty()) {
        return None
    }
    let path = ArrayList<UInt64>()
    var currentTy = baseTy.StripAllRefs()
    for (name in names) {
        if (let Some(customTy) <- (currentTy.AsCustomType())) {
            let fields = customTy.GetCustomTypeDef().GetAllInstanceVars()
            let fieldTypes = customTy.GetInstantiatedMemberTys(cgMod.GetCGContext().declarations)
            var fieldIdx: Int64 = 0
            var found = false
            while (fieldIdx < fields.size) {
                let fieldInfo = fields[fieldIdx]
                if (fieldInfo.name == name || fieldInfo.rawMangledName == name) {
                    path.add(UInt64(fieldIdx))
                    currentTy = if (fieldIdx < fieldTypes.size) {
                        fieldTypes[fieldIdx].StripAllRefs()
                    } else {
                        fieldInfo.ty.StripAllRefs()
                    }
                    found = true
                    break
                }
                fieldIdx++
            }
            if (!found) {
                return None
            }
        } else {
            return None
        }
    }
    return Some(path)
}
