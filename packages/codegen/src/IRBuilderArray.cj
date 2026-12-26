package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.OptimizationLevel
import cjcj::utils.CJC_ASSERT

private let ARRAY_COPY_REF_INTRINSIC_NAME: String = "llvm.cj.array.copy.ref"
private let ARRAY_COPY_STRUCT_INTRINSIC_NAME: String = "llvm.cj.array.copy.struct"
private let ARRAY_COPY_GENERIC_INTRINSIC_NAME: String = "llvm.cj.array.copy.generic"

// struct Array<T> { rawptr; start; len } in std.core.
private let STRUCT_ARRAY_TYPE_PREFIX: String = "record.std.core:Array<"
private let STRUCT_ARRAY_LENGTH_FIELD: UInt32 = 2
private let STRUCT_STRING_TYPE_NAME: String = "record.std.core:String"
private let STRUCT_STRING_LENGTH_FIELD: UInt32 = 2

private class ByteArrayInfo {
    public let arrPtr: LLVMValueRef
    public let arrType: LLVMTypeRef
    public let dataSize: LLVMValueRef
    public let index: LLVMValueRef

    public init(arrPtr: LLVMValueRef, arrType: LLVMTypeRef, dataSize: LLVMValueRef, index: LLVMValueRef) {
        this.arrPtr = arrPtr
        this.arrType = arrType
        this.dataSize = dataSize
        this.index = index
    }
}

private func CreateArrayMemSet(irBuilder: IRBuilder2, arrInfo: ByteArrayInfo, value: LLVMValueRef): Unit {
    let valueType = unsafe { LLVMTypeOf(value) }
    let isInputValid = irBuilder.GetCGModule().GetTypeSize(valueType) == 1u64
    CJC_ASSERT(isInputValid)
    let memSetValue = if (unsafe { LLVMGetTypeKind(valueType) } == BUILDER_LLVM_INTEGER_TYPE_KIND &&
        unsafe { LLVMGetIntTypeWidth(valueType) } == 8u32) {
        value
    } else {
        irBuilder.CreateZExt(value, unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) })
    }
    let dataPtr = irBuilder.CreateGEP(arrInfo.arrType, arrInfo.arrPtr, ArrayList<LLVMValueRef>(
        [irBuilder.GetInt32(0), irBuilder.GetInt32(1), arrInfo.index]))
    let _ = irBuilder.CreateMemSet(dataPtr, memSetValue, arrInfo.dataSize, align: 1u32)
}

private func InitByteArrayData(irBuilder: IRBuilder2, arrPtr: LLVMValueRef, arrayLen: LLVMValueRef,
    value: LLVMValueRef, arrayType: LLVMTypeRef): Unit {
    let arrayPtr = irBuilder.CreateBitCast(irBuilder.GetPayloadFromObject(arrPtr),
        unsafe { LLVMPointerType(arrayType, 1u32) })
    let valType = unsafe { LLVMTypeOf(value) }
    let initValue = if (unsafe { LLVMGetTypeKind(valType) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
        let i8Type = unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) }
        let addressSpace = unsafe { LLVMGetPointerAddressSpace(valType) }
        irBuilder.CreateLoad(i8Type, irBuilder.CreateBitCast(value, unsafe { LLVMPointerType(i8Type, addressSpace) }))
    } else {
        value
    }
    if (unsafe { LLVMSelfhostIsConstantInt(arrayLen) } != 0 &&
        unsafe { LLVMConstIntGetZExtValue(arrayLen) } <= 2147483647u64) {
        CreateArrayMemSet(irBuilder, ByteArrayInfo(arrayPtr, arrayType, arrayLen, irBuilder.GetInt64(0)), initValue)
        return
    }

    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("byte.arr.init.start"),
        GenNameForBB("byte.arr.init.body"), GenNameForBB("byte.arr.init.end")]))
    CJC_ASSERT(blocks.size >= 3)
    let whileLoopHeader = blocks[0]
    let whileLoopBody = blocks[1]
    let afterWhileLoop = blocks[2]
    let sizeOf2G = irBuilder.GetInt64(2147483647)
    let i64Ty = unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }
    let iterator = irBuilder.CreateEntryAlloca(i64Ty, name: "iterator")
    irBuilder.CreateStore(irBuilder.GetInt64(0), iterator)
    irBuilder.CreateBr(whileLoopHeader)

    irBuilder.SetInsertPoint(whileLoopHeader)
    let iteratorPlus2G = irBuilder.CreateBinary(ExprKind.ADD, irBuilder.CreateLoad(i64Ty, iterator), sizeOf2G)
    let cmpResult = irBuilder.CreateICmp(LLVMIntPredicate.SLT, iteratorPlus2G, arrayLen, name: "max.size")
    irBuilder.CreateCondBr(cmpResult, whileLoopBody, afterWhileLoop)

    irBuilder.SetInsertPoint(whileLoopBody)
    let iteratorIndex = irBuilder.CreateLoad(i64Ty, iterator)
    CreateArrayMemSet(irBuilder, ByteArrayInfo(arrayPtr, arrayType, sizeOf2G, iteratorIndex), initValue)
    let newIterator = irBuilder.CreateBinary(ExprKind.ADD, iteratorIndex, sizeOf2G)
    irBuilder.CreateStore(newIterator, iterator)
    irBuilder.CreateBr(whileLoopHeader)

    irBuilder.SetInsertPoint(afterWhileLoop)
    let index = irBuilder.CreateLoad(i64Ty, iterator)
    let residualSize = irBuilder.CreateBinary(ExprKind.SUB, arrayLen, index)
    CreateArrayMemSet(irBuilder, ByteArrayInfo(arrayPtr, arrayType, residualSize, index), initValue)
}

private func InitArrayDataUG(irBuilder: IRBuilder2, arrPtr: LLVMValueRef, arrayLen: LLVMValueRef,
    value: LLVMValueRef, _: LLVMTypeRef, arrTy: ArenaTypeRef): Unit {
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("arr.init.start"),
        GenNameForBB("arr.init.body"), GenNameForBB("arr.init.end")]))
    CJC_ASSERT(blocks.size >= 3)
    let startBB = blocks[0]
    let bodyBB = blocks[1]
    let endBB = blocks[2]
    let isNotZeroLen = irBuilder.GenerateCallExpectFunction(irBuilder.CreateICmp(LLVMIntPredicate.NE, arrayLen,
        irBuilder.GetInt64(0)), irBuilder.GetTrue())
    irBuilder.CreateCondBr(isNotZeroLen, startBB, endBB)
    irBuilder.SetInsertPoint(startBB)
    let i64Ty = unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }
    let iterator = irBuilder.CreateEntryAlloca(i64Ty, name: "iterator")
    irBuilder.CreateStore(irBuilder.GetInt64(0), iterator, isVolatile: true)
    irBuilder.CreateBr(bodyBB)

    irBuilder.SetInsertPoint(bodyBB)
    let index = irBuilder.CreateLoad(i64Ty, iterator)
    var offset = irBuilder.CallIntrinsicGetFieldOffset(ArrayList<LLVMValueRef>([
        irBuilder.CreateTypeInfo(arrTy), index, irBuilder.GetInt32(8)]))
    offset = irBuilder.CreateBinary(ExprKind.ADD, offset, unsafe {
        LLVMConstInt(LLVMTypeOf(offset), irBuilder.GetPayloadOffset(), 0)
    })
    let fieldType = arrTy.GetElementType()
    var fieldAddr = irBuilder.CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) },
        arrPtr, ArrayList<LLVMValueRef>([offset]))
    let fieldAddrCGType = irBuilder.GetCGModule().GetArenaCGType(
        ArenaCGType.GetRefTypeOf(irBuilder.GetCGContext().declarations, fieldType))
    let fieldCGType = irBuilder.GetCGModule().GetArenaCGType(fieldType)
    if (!fieldType.IsGeneric()) {
        fieldAddr = irBuilder.CreateBitCast(fieldAddr, unsafe { LLVMPointerType(fieldCGType.GetLLVMType(), 1u32) })
    }
    irBuilder.GetCGContext().SetBasePtr(fieldAddr, arrPtr)
    if (irBuilder.IsStaticHeapClassOrRawArrayType(arrTy) &&
        irBuilder.IsProvenManagedHeapBase(arrPtr) &&
        (irBuilder.GetPointerAddressSpace(fieldAddr) ?? 0u32) == 1u32) {
        irBuilder.GetCGContext().MarkProvenHeapSlot(fieldAddr)
    }
    // Array element slots are never a Reference._value referent.
    CreateTypedStoreForAddress(irBuilder, CGValue(value, fieldCGType), CGValue(fieldAddr, fieldAddrCGType),
        strength: GCWriteStrength.STRONG, writeKind: RegionWriteKind(arrTy))
    let incremented = irBuilder.CreateBinary(ExprKind.ADD, index, irBuilder.GetInt64(1))
    irBuilder.CreateStore(incremented, iterator)
    let cmpResult = irBuilder.CreateICmp(LLVMIntPredicate.SLT, incremented, arrayLen, name: "iterator.size.cmp")
    irBuilder.CreateCondBr(cmpResult, bodyBB, endBB)
    irBuilder.SetInsertPoint(endBB)
}

private func InitArrayData(irBuilder: IRBuilder2, arrPtr: LLVMValueRef, arrayLen: LLVMValueRef,
    value: LLVMValueRef, arrayType: LLVMTypeRef, arrTy: ArenaTypeRef, writeKind: ModalWriteKind,
    fresh: Bool): Unit {
    let preheader = irBuilder.GetInsertBlock()
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("arr.init.body"),
        GenNameForBB("arr.init.end")]))
    let bodyBB = blocks[0]
    let endBB = blocks[1]
    irBuilder.CreateBr(bodyBB)
    irBuilder.SetInsertPoint(bodyBB)
    let i64Ty = unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }
    let index = irBuilder.CreatePHI(i64Ty, name: "iterator")
    let arrHead = irBuilder.CreateBitCast(irBuilder.GetPayloadFromObject(arrPtr),
        unsafe { LLVMPointerType(arrayType, 1u32) })
    let elemPtr = irBuilder.CreateGEP(arrayType, arrHead, ArrayList<LLVMValueRef>([
        irBuilder.GetInt32(0), irBuilder.GetInt32(1), index]))
    let elemType = unsafe { LLVMGetElementType(LLVMStructGetTypeAtIndex(arrayType, 1u32)) }
    let isOrdinaryWrite = match (writeKind) {
        case ModalWriteKind.ORDINARY => true
        case _ => false
    }
    if (isOrdinaryWrite && irBuilder.IsStaticHeapClassOrRawArrayType(arrTy) &&
        irBuilder.IsProvenManagedHeapBase(arrPtr) &&
        (irBuilder.GetPointerAddressSpace(elemPtr) ?? 0u32) == 1u32) {
        irBuilder.GetCGContext().MarkProvenHeapSlot(elemPtr)
    }
    let elemKind = unsafe { LLVMGetTypeKind(elemType) }
    if (elemKind == BUILDER_LLVM_STRUCT_TYPE_KIND || elemKind == BUILDER_LLVM_ARRAY_TYPE_KIND) {
        if (!fresh || !isOrdinaryWrite || !irBuilder.TryFillFreshArrayElement(elemType, arrPtr, elemPtr, value)) {
            irBuilder.StoreHeapPayload(elemType, arrPtr, elemPtr, value, writeKind: writeKind)
        }
    } else if (elemType.toUIntNative() == ArenaCGType.GetRefType(irBuilder.GetLLVMContext()).toUIntNative()) {
        irBuilder.CallGCWrite(value, arrPtr, elemPtr, GCWriteStrength.STRONG, writeKind: writeKind)
    } else {
        irBuilder.CreateStore(value, elemPtr)
    }
    let incremented = irBuilder.CreateBinary(ExprKind.ADD, index, irBuilder.GetInt64(1))
    let latch = irBuilder.GetInsertBlock()
    irBuilder.AddIncoming(index, ArrayList<LLVMValueRef>([irBuilder.GetInt64(0), incremented]),
        ArrayList<LLVMBasicBlockRef>([preheader, latch]))
    let cmpResult = irBuilder.CreateICmp(LLVMIntPredicate.SLT, incremented, arrayLen, name: "iterator.size.cmp")
    irBuilder.CreateCondBr(cmpResult, bodyBB, endBB)
    irBuilder.SetInsertPoint(endBB)
}

extend IRBuilder2 {
    func TryFillFreshArrayElement(layout: LLVMTypeRef, array: LLVMValueRef, destination: LLVMValueRef,
        source: LLVMValueRef): Bool {
        let options = GetCGContext().GetCompileOptions()
        if ((options.optimizationLevel != OptimizationLevel.O2 && options.optimizationLevel != OptimizationLevel.O3) ||
            options.enableCompileDebug || !GetCGContext().IsProvenHeapSlot(destination) ||
            unsafe { LLVMGetTypeKind(layout) } != BUILDER_LLVM_STRUCT_TYPE_KIND ||
            (GetPointerAddressSpace(source) ?? 1u32) != 0u32 ||
            unsafe { LLVMIsAAllocaInst(source) }.isNull() ||
            unsafe { LLVMGetAllocatedType(source) }.toUIntNative() != layout.toUIntNative() ||
            cgMod.GetTypeSize(layout) > 64u64 || !IsTypeContainsRef(layout) || !HasScalarFillFields(layout)) {
            return false
        }
        CopyAggregateTyped(layout, source, destination, owner: array, fresh: true)
        return true
    }

    private func HasScalarFillFields(layout: LLVMTypeRef): Bool {
        let count = unsafe { LLVMCountStructElementTypes(layout) }
        for (index in 0u32..count) {
            let field = unsafe { LLVMStructGetTypeAtIndex(layout, index) }
            let kind = unsafe { LLVMGetTypeKind(field) }
            if (cgMod.GetTypeSize(field) == 0u64 || kind == BUILDER_LLVM_ARRAY_TYPE_KIND ||
                kind == BUILDER_LLVM_VECTOR_TYPE_KIND || kind == BUILDER_LLVM_SCALABLE_VECTOR_TYPE_KIND) {
                return false
            }
            if (kind == BUILDER_LLVM_STRUCT_TYPE_KIND && !HasScalarFillFields(field)) { return false }
        }
        return true
    }

    public func CallVArrayIntrinsicIndexCheck(arrayPtr: CGValue, indices: ArrayList<LLVMValueRef>): Unit {
        var arrayType = arrayPtr.GetCGType().getOrThrow().GetPointeeCGType().getOrThrow().GetLLVMType()
        for (index in indices) {
            CJC_ASSERT(unsafe { LLVMGetTypeKind(arrayType) } == BUILDER_LLVM_ARRAY_TYPE_KIND)
            let len = unsafe {
                LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), UInt64(LLVMGetArrayLength(arrayType)), 0)
            }
            CallIntrinsicIndexCheck(len, index)
            let elementType = unsafe { LLVMGetElementType(arrayType) }
            if (elementType.isNull() || unsafe { LLVMGetTypeKind(elementType) } != BUILDER_LLVM_ARRAY_TYPE_KIND) {
                return
            }
            arrayType = elementType
        }
    }

    public func CallArrayIntrinsicGetSize(array: LLVMValueRef): LLVMValueRef {
        return LoadArrayLength(GetPayloadFromObject(array))
    }

    // Array<T>.len is written only by the std.core initializers. Each of them
    // either allocates a RawArray of that length first, which throws for a
    // negative size, or has already rejected a negative length. Zero-filled
    // storage reads as length 0. A violated !range is poison, not UB, so a
    // speculated load stays sound.
    func TryAttachStructArrayLengthRange(loaded: LLVMValueRef, addr: LLVMValueRef): Unit {
        if (loaded.isNull() || unsafe { LLVMIsALoadInst(loaded) }.isNull() ||
            unsafe { LLVMIsAGetElementPtrInst(addr) }.isNull()) {
            return
        }
        let i64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        if (unsafe { LLVMTypeOf(loaded) }.toUIntNative() != i64Type.toUIntNative()) {
            return
        }
        let operandCount = unsafe { LLVMGetNumOperands(addr) }
        if (operandCount < 3) {
            return
        }
        // Walk to the struct that directly contains the addressed field.
        var owner = unsafe { LLVMGetGEPSourceElementType(addr) }
        for (i in 2..operandCount) {
            if (owner.isNull() || unsafe { LLVMGetTypeKind(owner) } != BUILDER_LLVM_STRUCT_TYPE_KIND) {
                return
            }
            let index = unsafe { LLVMGetOperand(addr, UInt32(i)) }
            if (unsafe { LLVMIsAConstantInt(index) }.isNull()) {
                return
            }
            let field = UInt32(unsafe { LLVMConstIntGetZExtValue(index) })
            if (i + 1 < operandCount) {
                owner = unsafe { LLVMStructGetTypeAtIndex(owner, field) }
            } else if (field != STRUCT_ARRAY_LENGTH_FIELD) {
                return
            }
        }
        let name = unsafe { LLVMGetStructName(owner) }
        if (name.isNull() || !name.toString().startsWith(STRUCT_ARRAY_TYPE_PREFIX)) {
            return
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "range", GetCGContext().GetArrayLengthRange())
    }

    // String is an immutable view: its length is fixed when the value is built.
    // Keep this matcher exact so !invariant.load never reaches a mutable field.
    func TryAttachStructStringLengthMetadata(loaded: LLVMValueRef, addr: LLVMValueRef): Unit {
        if (loaded.isNull() || unsafe { LLVMIsALoadInst(loaded) }.isNull() ||
            unsafe { LLVMIsAGetElementPtrInst(addr) }.isNull()) {
            return
        }
        let i32Type = unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        if (unsafe { LLVMTypeOf(loaded) }.toUIntNative() != i32Type.toUIntNative()) {
            return
        }
        let operandCount = unsafe { LLVMGetNumOperands(addr) }
        if (operandCount < 3) {
            return
        }
        var owner = unsafe { LLVMGetGEPSourceElementType(addr) }
        for (i in 2..operandCount) {
            if (owner.isNull() || unsafe { LLVMGetTypeKind(owner) } != BUILDER_LLVM_STRUCT_TYPE_KIND) {
                return
            }
            let index = unsafe { LLVMGetOperand(addr, UInt32(i)) }
            if (unsafe { LLVMIsAConstantInt(index) }.isNull()) {
                return
            }
            let field = UInt32(unsafe { LLVMConstIntGetZExtValue(index) })
            if (i + 1 < operandCount) {
                owner = unsafe { LLVMStructGetTypeAtIndex(owner, field) }
            } else if (field != STRUCT_STRING_LENGTH_FIELD) {
                return
            }
        }
        let name = unsafe { LLVMGetStructName(owner) }
        if (name.isNull() || name.toString() != STRUCT_STRING_TYPE_NAME) {
            return
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "invariant.load", GetCGContext().GetEmptyMDTuple())
    }

    private func LoadArrayLength(payload: LLVMValueRef): LLVMValueRef {
        let i64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let arrayBaseType = ArenaCGType.GetArrayBaseType(GetCGContext())
        let payloadPtr = CreateBitCast(payload,
            unsafe { LLVMPointerType(arrayBaseType, 1u32) }, name: "array.base")
        let ptrToArrayLen = CreateBitCast(payloadPtr, unsafe { LLVMPointerType(i64Type, 1u32) },
            name: "array.len.ptr")
        // Every allocated array has a nonnegative Int64 length, including
        // empty arrays. The header field is a scalar for every element type.
        let length = BuildPlainLoad(i64Type, ptrToArrayLen, "array.len")
        LLVMSetInstructionMetadata(GetLLVMContext(), length, "range", GetCGContext().GetArrayLengthRange())
        // MArray::SetLength initializes the header before allocation returns.
        // Element writes and GC relocation preserve its value.
        LLVMSetInstructionMetadata(GetLLVMContext(), length, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return length
    }

    public func CallArrayIntrinsicIndexCheck(array: LLVMValueRef, index: LLVMValueRef): Unit {
        EmitIndexCheck(CallArrayIntrinsicGetSize(array), index, true)
    }

    public func CallIntrinsicIndexCheck(len: LLVMValueRef, index: LLVMValueRef): Unit {
        EmitIndexCheck(len, index, false)
    }

    private func EmitIndexCheck(len: LLVMValueRef, index: LLVMValueRef, nonnegativeLength: Bool): Unit {
        let indexI64 = CastIntegerToInt64(index)
        let lenI64 = CastIntegerToInt64(len)
        let isThrow = if (nonnegativeLength || (unsafe { LLVMSelfhostIsConstantInt(lenI64) } != 0 &&
            unsafe { LLVMConstIntGetZExtValue(lenI64) } <= UInt64(Int64.Max))) {
            // A negative signed index is greater than every legal array length as an unsigned integer.
            CreateICmp(LLVMIntPredicate.UGE, indexI64, lenI64, name: "arr.idx.throw")
        } else {
            let negative = CreateICmp(LLVMIntPredicate.SLT, indexI64, GetInt64(0))
            let pastEnd = CreateICmp(LLVMIntPredicate.SGE, indexI64, lenI64)
            CreateBinary(ExprKind.OR, negative, pastEnd, name: "arr.idx.throw")
        }
        if (unsafe { LLVMSelfhostIsNullConstant(isThrow) } != 0) { return }
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["arr.if.then", "arr.if.else"]))
        if (blocks.size < 2) {
            return
        }
        let idxCheckBr = CreateCondBr(isThrow, blocks[0], blocks[1])
        AttachColdBranchWeights(idxCheckBr, true)
        SetInsertPoint(blocks[0])
        CreateOutOfBoundException()
        let _ = CreateUnreachable()
        SetInsertPoint(blocks[1])
    }

    public func GetArrayElementAddr(rawArrayTy: ArenaTypeRef, array: LLVMValueRef, index: LLVMValueRef,
        isChecked: Bool): LLVMValueRef {
        // A RawArray has storage for its object header and length even when empty.
        let payload = GetPayloadFromObject(array, inBounds: true)
        if (isChecked) {
            EmitIndexCheck(LoadArrayLength(payload), index, true)
        }
        let arrayLayoutType = ArenaCGType.GenerateArrayLayoutType(cgMod, rawArrayTy)
        let typedPayload = CreateBitCast(payload, unsafe { LLVMPointerType(arrayLayoutType, 1u32) },
            name: "arr.payload")
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), 0u64, 0) })
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), 1u64, 0) })
        indices.add(CastIntegerToInt64(index))
        let elemPtr = CreateInBoundsGEP(arrayLayoutType, typedPayload, indices, name: "arr.idx.get.gep")
        if (IsStaticHeapClassOrRawArrayType(rawArrayTy) && IsProvenManagedHeapBase(array) &&
            (GetPointerAddressSpace(elemPtr) ?? 0u32) == 1u32) {
            GetCGContext().MarkProvenHeapSlot(elemPtr)
        }
        return elemPtr
    }

    public func CallArrayIntrinsicGet(rawArrayTy: ArenaTypeRef, array: LLVMValueRef, index: LLVMValueRef,
        isChecked: Bool): LLVMValueRef {
        let elementCHIRType = rawArrayTy.GetElementType()
        let elementCGType = cgMod.GetArenaCGType(elementCHIRType)
        let elementType = elementCGType.GetLLVMType()
        let rawArrayCGType = cgMod.GetArenaCGType(rawArrayTy)
        var elementPtr = LLVMNullValue()
        if (rawArrayCGType.GetSize().isNone()) {
            var offset = CreateBinary(ExprKind.MUL, GetSize_64(elementCHIRType), index)
            offset = CreateBinary(ExprKind.ADD, offset, GetInt64(Int64(GetPayloadOffset() + RuntimeLayout.ArrayLengthSize)))
            elementPtr = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, array,
                ArrayList<LLVMValueRef>([offset]))
            let arrayAddressSpace = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(array)) }
            elementPtr = CreateBitCast(elementPtr, unsafe { LLVMPointerType(elementType, arrayAddressSpace) })
            GetCGContext().SetBasePtr(elementPtr, array)
            if (arrayAddressSpace == 1u32 && IsStaticHeapClassOrRawArrayType(rawArrayTy) &&
                IsProvenManagedHeapBase(array)) {
                GetCGContext().MarkProvenHeapSlot(elementPtr)
            }
        } else {
            elementPtr = GetArrayElementAddr(rawArrayTy, array, index, isChecked)
        }
        let loaded = CreateLoad(elementType, elementPtr, name: "arr.idx.get")
        if (elementCHIRType.IsEnum()) {
            LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "untrusted_ref", GetCGContext().GetEmptyMDTuple())
        }
        return loaded
    }

    public func CallArrayIntrinsicSet(rawArrayTy: ArenaTypeRef, array: LLVMValueRef, index: LLVMValueRef,
        elementValue: CGValue, isChecked: Bool): LLVMValueRef {
        let elementCHIRType = rawArrayTy.GetElementType()
        let elementCGType = cgMod.GetArenaCGType(elementCHIRType)
        let elementType = elementCGType.GetLLVMType()
        let rawArrayCGType = cgMod.GetArenaCGType(rawArrayTy)
        if (rawArrayCGType.GetSize().isNone()) {
            var offset = CreateBinary(ExprKind.MUL, GetSize_64(elementCHIRType), index)
            offset = CreateBinary(ExprKind.ADD, offset, GetInt64(Int64(GetPayloadOffset() + RuntimeLayout.ArrayLengthSize)))
            var fieldAddr = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, array,
                ArrayList<LLVMValueRef>([offset]))
            let arrayAddressSpace = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(array)) }
            fieldAddr = CreateBitCast(fieldAddr, unsafe { LLVMPointerType(elementType, arrayAddressSpace) })
            GetCGContext().SetBasePtr(fieldAddr, array)
            if (arrayAddressSpace == 1u32 && IsStaticHeapClassOrRawArrayType(rawArrayTy) &&
                IsProvenManagedHeapBase(array)) {
                GetCGContext().MarkProvenHeapSlot(fieldAddr)
            }
            let fieldAddrCGType = cgMod.GetArenaCGType(
                GetCGContext().declarations.GetRefTy(elementCHIRType))
            // Same element slot as the sized path below, which already writes STRONG.
            return CreateTypedStoreForAddress(this, elementValue, CGValue(fieldAddr, fieldAddrCGType),
                strength: GCWriteStrength.STRONG, writeKind: RegionWriteKind(rawArrayTy))
        }
        let rawValue = elementValue.GetRawValue()
        let elementPtr = GetArrayElementAddr(rawArrayTy, array, index, isChecked)
        let kind = unsafe { LLVMGetTypeKind(elementType) }
        if (kind == BUILDER_LLVM_STRUCT_TYPE_KIND || kind == BUILDER_LLVM_ARRAY_TYPE_KIND) {
            return StoreHeapPayload(elementType, array, elementPtr, rawValue, writeKind: RegionWriteKind(rawArrayTy))
        } else if (elementType.toUIntNative() == ArenaCGType.GetRefType(GetLLVMContext()).toUIntNative()) {
            return CallGCWrite(rawValue, array, elementPtr, GCWriteStrength.STRONG, writeKind: RegionWriteKind(rawArrayTy))
        } else {
            return CreateStore(rawValue, elementPtr)
        }
    }

    public func CallArrayIntrinsicCopy(rawArrayTy: ArenaTypeRef, srcArray: LLVMValueRef): LLVMValueRef {
        let srcLen = CallArrayIntrinsicGetSize(srcArray)
        let dstArray = AllocateArray(rawArrayTy, srcLen)
        if (dstArray.isNull()) {
            return LLVMNullValue()
        }
        CallArrayIntrinsicCopyTo(rawArrayTy, srcArray, dstArray, GetInt64(0), GetInt64(0), srcLen)
        return dstArray
    }

    public func CallArrayIntrinsicCopyTo(rawArrayTy: ArenaTypeRef, srcArray: LLVMValueRef, dstArray: LLVMValueRef,
        srcStart: LLVMValueRef, dstStart: LLVMValueRef, copyLen: LLVMValueRef): LLVMValueRef {
        let elementSizeValue = GetSize_64(rawArrayTy.GetElementType())
        let copyLenI64 = CastIntegerToInt64(copyLen)
        let dataSize = CreateBinary(ExprKind.MUL, copyLenI64, elementSizeValue, name: "arr.data.len")
        let elemType = cgMod.GetArenaCGType(rawArrayTy.GetElementType())
        let elemLLVMType = elemType.GetLLVMType()
        let isRefFree = elemType.GetSize().isSome() && !IsTypeContainsRef(elemLLVMType)
        let arrayLayoutType = ArenaCGType.GenerateArrayLayoutType(cgMod, rawArrayTy)
        let srcData = CreateStructGEP(arrayLayoutType, CreateBitCast(GetPayloadFromObject(srcArray),
            unsafe { LLVMPointerType(arrayLayoutType, 1u32) }, name: "src.arr.ptr"), 1u32, name: "src.arr.data")
        let dstData = CreateStructGEP(arrayLayoutType, CreateBitCast(GetPayloadFromObject(dstArray),
            unsafe { LLVMPointerType(arrayLayoutType, 1u32) }, name: "dst.arr.ptr"), 1u32, name: "dst.arr.data")
        let srcIndex = CastIntegerToInt64(srcStart)
        let dstIndex = CastIntegerToInt64(dstStart)
        // CJIRVerifier.cpp:1874-1947 recognizes the (0, 1) ArrayLayout
        // selector followed by an element GEP or a byte GEP.
        let (srcArrPtr, dstArrPtr) = if (isRefFree &&
            elemType.GetSize().getOrThrow() == Int64(cgMod.GetTypeSize(elemLLVMType))) {
            let elementPtrType = unsafe { LLVMPointerType(elemLLVMType, 1u32) }
            (CreateGEP(elemLLVMType, CreateBitCast(srcData, elementPtrType),
                ArrayList<LLVMValueRef>([srcIndex]), name: "src.arr.elem"),
                CreateGEP(elemLLVMType, CreateBitCast(dstData, elementPtrType),
                ArrayList<LLVMValueRef>([dstIndex]), name: "dst.arr.elem"))
        } else {
            let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
            let bytePtrType = unsafe { LLVMPointerType(i8Type, 1u32) }
            let srcByteIndex = CreateBinary(ExprKind.MUL, srcIndex, elementSizeValue, name: "src.index")
            let dstByteIndex = CreateBinary(ExprKind.MUL, dstIndex, elementSizeValue, name: "dst.index")
            (CreateGEP(i8Type, CreateBitCast(srcData, bytePtrType),
                ArrayList<LLVMValueRef>([srcByteIndex]), name: "src.arr.i8"),
                CreateGEP(i8Type, CreateBitCast(dstData, bytePtrType),
                ArrayList<LLVMValueRef>([dstByteIndex]), name: "dst.arr.i8"))
        }
        let copy = ArrayCopyToInfo(srcArray, dstArray, srcArrPtr, dstArrPtr, dataSize, elemType)
        if (isRefFree) {
            // Keep the full range in one memmove so either overlap direction works.
            CreateCopyTo(copy)
        } else {
            ArrayCopyInChunks(copy)
        }
        return LLVMNullValue()
    }

    public func AcquireRawData(args: ArenaOperands): LLVMValueRef {
        let llvmArgs = ArrayList<LLVMValueRef>()
        for (operandIndex in 0..args.size) {
            let arg = args[operandIndex]
            llvmArgs.add(cgMod.GetMappedCGValue(arg).GetRawValue())
        }
        CJC_ASSERT(llvmArgs.size == 1)
        let int1Ty = unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
        let tmp = CreateEntryAlloca(int1Ty)
        let _ = CreateStore(GetFalse(), tmp)
        let isCopyPtr = CreateBitCast(tmp, unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) })
        let callArgs = ArrayList<LLVMValueRef>()
        callArgs.add(llvmArgs[0])
        callArgs.add(isCopyPtr)
        return CreateIntrinsicCall("llvm.cj.acquire.rawdata", ArrayList<LLVMTypeRef>(), callArgs)
    }

    public func ReleaseRawData(args: ArenaOperands): LLVMValueRef {
        let llvmArgs = ArrayList<LLVMValueRef>()
        for (operandIndex in 0..args.size) {
            let arg = args[operandIndex]
            llvmArgs.add(cgMod.GetMappedCGValue(arg).GetRawValue())
        }
        CJC_ASSERT(llvmArgs.size == 2)
        let mode = unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), 0u64, 0) }
        let callArgs = ArrayList<LLVMValueRef>()
        callArgs.add(llvmArgs[0])
        callArgs.add(llvmArgs[1])
        callArgs.add(mode)
        return CreateIntrinsicCall("llvm.cj.release.rawdata", ArrayList<LLVMTypeRef>(), callArgs)
    }

    public func CallArrayInit(arrPtr: LLVMValueRef, arrayLen: LLVMValueRef, elemValue: LLVMValueRef,
        arrTy: ArenaTypeRef, fresh!: Bool = false): Unit {
        if (unsafe { LLVMSelfhostIsNullConstant(elemValue) } != 0) {
            return
        }
        let arrayType = ArenaCGType.GenerateArrayLayoutType(cgMod, arrTy)
        let elemCGType = cgMod.GetArenaCGType(arrTy.GetElementType())
        if (elemCGType.GetSize().isNone()) {
            InitArrayDataUG(this, arrPtr, arrayLen, elemValue, arrayType, arrTy)
            return
        }
        let elemType = unsafe { LLVMTypeOf(elemValue) }
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([
            GenNameForBB("arr.init.non-opt"), GenNameForBB("arr.init.opt")]))
        CJC_ASSERT(blocks.size >= 2)
        let nonOptBB = blocks[0]
        let optBB = blocks[1]
        var isValNull = LLVMNullValue()
        if (IsFPType(elemType)) {
            try (name = InstructionName("val.is-zero")) {
                isValNull = unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OEQ),
                    elemValue, LLVMConstReal(elemType, 0.0), name.value) }
            }
        } else {
            isValNull = CreateICmp(LLVMIntPredicate.EQ, elemValue, unsafe { LLVMConstNull(elemType) },
                name: "val.is-null")
        }
        let isZeroSize = CreateICmp(LLVMIntPredicate.EQ, arrayLen, GetInt64(0), name: "size.is-zero")
        CreateCondBr(CreateBinary(ExprKind.OR, isZeroSize, isValNull), optBB, nonOptBB)
        SetInsertPoint(nonOptBB)
        let typeSize = GetCGModule().GetTypeSize(elemType)
        CJC_ASSERT(typeSize > 0u64)
        if (typeSize == 1u64) {
            InitByteArrayData(this, arrPtr, arrayLen, elemValue, arrayType)
            CreateBr(optBB)
            SetInsertPoint(optBB)
            return
        }
        InitArrayData(this, arrPtr, arrayLen, elemValue, arrayType, arrTy, RegionWriteKind(arrTy), fresh)
        CreateBr(optBB)
        SetInsertPoint(optBB)
    }

    public func CreateVArrayGEP(varrayPtr: CGValue, indices: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        indices.add(GetInt64(0), at: 0)
        let elementType = varrayPtr.GetCGType().getOrThrow().GetPointeeCGType().getOrThrow().GetLLVMType()
        let varrayType = if (!elementType.isNull() &&
            unsafe { LLVMGetTypeKind(elementType) } == BUILDER_LLVM_ARRAY_TYPE_KIND) {
            elementType
        } else {
            LLVMNullType()
        }
        return CreateGEP(varrayType, varrayPtr.GetRawValue(), indices, name: name)
    }

    public func VArrayInitedByLambda(varrayLen: LLVMValueRef, autoEnv: CGValue,
        vArrayType: ArenaTypeRef): LLVMValueRef {
        let autoEnvCGType = autoEnv.GetCGType().getOrThrow()
        let autoEnvClassTy = autoEnvCGType.GetOriginal().StripAllRefs()
        let autoEnvClsDef = autoEnvClassTy.GetClassDef()
        let methods = autoEnvClsDef.GetMethods()
        CJC_ASSERT(methods.size == 1)
        let abstractMethod = methods[methods.size - 1]
        let abstractMethodIdx = GetMethodIdxInAutoEnvObject(abstractMethod.GetSrcCodeIdentifier())
        let initFuncCGType = cgMod.BuildCallSignature(abstractMethod.GetType().getOrThrow(), isMethod: true)
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let autoEnvPayload = GetPayloadFromObject(autoEnv.GetRawValue())
        let autoEnvPayloadPtr = CreateBitCast(autoEnvPayload, unsafe { LLVMPointerType(i8PtrType, 1u32) })
        let funcPtrIndices = ArrayList<LLVMValueRef>()
        funcPtrIndices.add(unsafe {
            LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), abstractMethodIdx, 0)
        })
        var initFuncPtr = CreateGEP(i8PtrType, autoEnvPayloadPtr, funcPtrIndices, name: "virtualFPtr")
        initFuncPtr = CreateLoad(i8PtrType, initFuncPtr)
        initFuncPtr = CreateBitCast(initFuncPtr, unsafe { LLVMPointerType(initFuncCGType.LLVMType(), 0u32) })

        let arrayCGType = cgMod.GetArenaCGType(vArrayType)
        let varrPtr = CreateEntryAlloca(arrayCGType, name: "varray.initialized.by.lambda")
        let blockNames = ArrayList<String>()
        blockNames.add(GenNameForBB("varr.init.start"))
        blockNames.add(GenNameForBB("varr.init.body"))
        blockNames.add(GenNameForBB("varr.init.end"))
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        let startBB = blocks[0]
        let bodyBB = blocks[1]
        let endBB = blocks[2]
        CreateBr(startBB)

        SetInsertPoint(startBB)
        let indexCGType = cgMod.GetArenaCGType(GetCGContext().declarations.GetInt64Ty())
        let iterator = CreateEntryAlloca(indexCGType, name: "iterator")
        CreateStore(GetInt64(0), iterator)
        CreateBr(bodyBB)

        SetInsertPoint(bodyBB)
        let index = CreateLoad(indexCGType.GetLLVMType(), iterator)
        let cgValueOfIdx = CGValue(index, indexCGType)
        let args = ArrayList<CGValue>()
        args.add(autoEnv)
        args.add(cgValueOfIdx)
        let value = CreateCallOrInvoke(initFuncCGType, initFuncPtr, args)
        let elemType = vArrayType.GetElementType()
        let elemCGType = cgMod.GetArenaCGType(elemType)
        let elemRefType = GetCGContext().declarations.GetRefTy(elemType)
        let elemPtrCGType = cgMod.GetArenaCGType(elemRefType)
        let elemIndices = ArrayList<LLVMValueRef>()
        elemIndices.add(GetInt64(0))
        elemIndices.add(index)
        let elemPtr = CreateGEP(arrayCGType.GetLLVMType(), varrPtr, elemIndices, name: "varr.idx")
        if (elemCGType.IsVArrayType() || elemCGType.IsStructType()) {
            CreateStore(CGValue(value, elemPtrCGType), CGValue(elemPtr, elemPtrCGType))
        } else {
            CreateStore(CGValue(value, elemCGType), CGValue(elemPtr, elemPtrCGType))
        }

        let incremented = CreateBinary(ExprKind.ADD, index, GetInt64(1), name: "iterator.next")
        CreateStore(incremented, iterator)
        let cmpResult = CreateICmp(LLVMIntPredicate.SLT, incremented, varrayLen, name: "iterator.size.cmp")
        CreateCondBr(cmpResult, bodyBB, endBB)

        SetInsertPoint(endBB)
        return varrPtr
    }

    public func VArrayInitedByItem(varrayLen: LLVMValueRef, cgVal: CGValue, vArrayType: ArenaTypeRef): LLVMValueRef {
        let arrayCGType = cgMod.GetArenaCGType(vArrayType)
        let arrayType = arrayCGType.GetLLVMType()
        let varrPtr = CreateEntryAlloca(arrayCGType, name: "varray.initialized.by.item")
        let blockNames = ArrayList<String>()
        blockNames.add(GenNameForBB("varr.init.start"))
        blockNames.add(GenNameForBB("varr.init.body"))
        blockNames.add(GenNameForBB("varr.init.end"))
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        let startBB = blocks[0]
        let bodyBB = blocks[1]
        let endBB = blocks[2]
        CreateBr(startBB)

        SetInsertPoint(startBB)
        let indexCGType = cgMod.GetArenaCGType(GetCGContext().declarations.GetInt64Ty())
        let iterator = CreateEntryAlloca(indexCGType, name: "iterator")
        CreateStore(GetInt64(0), iterator)
        CreateBr(bodyBB)

        SetInsertPoint(bodyBB)
        let index = CreateLoad(indexCGType.GetLLVMType(), iterator)
        let elemIndices = ArrayList<LLVMValueRef>()
        elemIndices.add(GetInt64(0))
        elemIndices.add(index)
        let elemPtr = CreateGEP(arrayType, varrPtr, elemIndices, name: "varr.idx")
        let vArrayTypeValue = vArrayType
        let elementRefTy = GetCGContext().declarations.GetRefTy(vArrayTypeValue.GetElementType())
        let elementPtrCGType = cgMod.GetArenaCGType(elementRefTy)
        CreateStore(cgVal, CGValue(elemPtr, elementPtrCGType))
        let incremented = CreateBinary(ExprKind.ADD, index, GetInt64(1), name: "iterator.next")
        CreateStore(incremented, iterator)
        let cmpResult = CreateICmp(LLVMIntPredicate.SLT, incremented, varrayLen, name: "iterator.size.cmp")
        CreateCondBr(cmpResult, bodyBB, endBB)

        SetInsertPoint(endBB)
        return varrPtr
    }

    public func CreateCopyTo(arrayCopyToInfo: ArrayCopyToInfo): Unit {
        let elemCGType = arrayCopyToInfo.elemType
        let src = arrayCopyToInfo.srcArrPtr
        let dst = arrayCopyToInfo.dstArrPtr
        let elemLLVMType = elemCGType.GetLLVMType()
        let intrinsicName = if (elemCGType.GetSize().isNone()) {
            ARRAY_COPY_GENERIC_INTRINSIC_NAME
        } else if (!IsTypeContainsRef(elemLLVMType)) {
            let align = cgMod.GetPrefTypeAlignment(elemLLVMType)
            CreateMemMove(dst, align, src, align, arrayCopyToInfo.dataSize)
            return
        } else if (elemLLVMType.toUIntNative() == ArenaCGType.GetRefType(GetLLVMContext()).toUIntNative()) {
            ARRAY_COPY_REF_INTRINSIC_NAME
        } else {
            ARRAY_COPY_STRUCT_INTRINSIC_NAME
        }
        let dataSize = CreateZExtOrTrunc(arrayCopyToInfo.dataSize, GetSizetLLVMType())
        let call = CreateArrayCopyIntrinsic(intrinsicName, arrayCopyToInfo.dstBP, dst, arrayCopyToInfo.srcBP, src,
            dataSize)
        if (intrinsicName == ARRAY_COPY_STRUCT_INTRINSIC_NAME) {
            // Array-copy operands are byte-addressed, so the lowering cannot
            // recover the managed fields from their LLVM pointer types. Carry
            // the element layout explicitly for reference-bearing aggregates.
            LLVMSetInstructionMetadata(GetLLVMContext(), call, "AggType",
                LLVMCreateLayoutMetadata(GetLLVMContext(), elemLLVMType))
        }
    }

    // Keep the final segment outside the loop so a single copy bypasses the
    // loop backedge, including its GC safepoint.
    private func ArrayCopyInChunks(arrayCopyToInfo: ArrayCopyToInfo): Unit {
        let copyLen = arrayCopyToInfo.dataSize
        if (unsafe { LLVMSelfhostIsConstantInt(copyLen) } != 0 &&
            unsafe { LLVMConstIntGetZExtValue(copyLen) } <= 2147483647u64) {
            CreateCopyTo(arrayCopyToInfo)
            return
        }

        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("arr.copy.cond"),
            GenNameForBB("arr.copy.body"), GenNameForBB("arr.copy.remainder"),
            GenNameForBB("arr.copy.tail"), GenNameForBB("arr.copy.exit")]))
        let header = blocks[0]
        let body = blocks[1]
        let remainder = blocks[2]
        let tail = blocks[3]
        let exit = blocks[4]
        // CodeGen/Base/IntrinsicsDispatcher.cpp:231-233: fixed 8-byte-aligned INT32_MAX chunk.
        // Do not query elemType.GetSize() here: for generic/unknown element types it is 0/None and
        // incorrectly ICE'd std.unittest* while upstream still emits the copy loop.
        let sizeOfSingleCopy = GetInt64(2147483640)
        let i64Ty = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let preBlock = GetInsertBlock()
        CreateBr(header)

        SetInsertPoint(header)
        let offset = CreatePHI(i64Ty, name: "offset")
        AddIncoming(offset, ArrayList<LLVMValueRef>([GetInt64(0)]), ArrayList<LLVMBasicBlockRef>([preBlock]))
        let remaining = CreateBinary(ExprKind.SUB, copyLen, offset)
        let isLarge = CreateICmp(LLVMIntPredicate.UGT, remaining, sizeOfSingleCopy, name: "arr.copy.large")
        CreateCondBr(isLarge, body, remainder)

        SetInsertPoint(body)
        CopyArraySegment(arrayCopyToInfo, offset, sizeOfSingleCopy)
        let nextOffset = CreateBinary(ExprKind.ADD, offset, sizeOfSingleCopy)
        let backEdge = GetInsertBlock()
        CreateBr(header)
        AddIncoming(offset, ArrayList<LLVMValueRef>([nextOffset]), ArrayList<LLVMBasicBlockRef>([backEdge]))

        SetInsertPoint(remainder)
        let hasRemainder = CreateICmp(LLVMIntPredicate.NE, remaining, GetInt64(0), name: "arr.copy.nonempty")
        CreateCondBr(hasRemainder, tail, exit)
        SetInsertPoint(tail)
        CopyArraySegment(arrayCopyToInfo, offset, remaining)
        CreateBr(exit)
        SetInsertPoint(exit)
    }

    private func CopyArraySegment(copy: ArrayCopyToInfo, offset: LLVMValueRef, size: LLVMValueRef): Unit {
        let byteType = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let indices = ArrayList<LLVMValueRef>([offset])
        let src = CreateGEP(byteType, copy.srcArrPtr, indices, name: "src.arr.chunk")
        let dst = CreateGEP(byteType, copy.dstArrPtr, indices, name: "dst.arr.chunk")
        CreateCopyTo(ArrayCopyToInfo(copy.srcBP, copy.dstBP, src, dst, size, copy.elemType))
    }

    private func CreateArrayCopyIntrinsic(intrinsicName: String, dstBase: LLVMValueRef, dstData: LLVMValueRef,
        srcBase: LLVMValueRef, srcData: LLVMValueRef, dataSize: LLVMValueRef): LLVMValueRef {
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(unsafe { LLVMTypeOf(dataSize) })
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(dstBase, ArenaCGType.GetRefType(GetLLVMContext()), name: "array.copy.dst.base"))
        args.add(CreatePointerCast(dstData, ArenaCGType.GetRefType(GetLLVMContext()), name: "array.copy.dst"))
        args.add(CreatePointerCast(srcBase, ArenaCGType.GetRefType(GetLLVMContext()), name: "array.copy.src.base"))
        args.add(CreatePointerCast(srcData, ArenaCGType.GetRefType(GetLLVMContext()), name: "array.copy.src"))
        args.add(dataSize)
        return CreateIntrinsicCall(intrinsicName, overloadedTypes, args)
    }
}
