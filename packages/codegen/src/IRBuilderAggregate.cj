package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT

private func AttachEnumTagRange(builder: IRBuilder2, value: LLVMValueRef, enumType: ArenaTypeRef): Unit {
    if (!enumType.GetEnumDef().row.isExhaustive) { return }
    let count = enumType.GetEnumDef().row.constructors.len
    if (count < 2 || value.isNull()) { return }
    let ty = unsafe { LLVMTypeOf(value) }
    if (unsafe { LLVMGetTypeKind(ty) } != BUILDER_LLVM_INTEGER_TYPE_KIND) { return }
    let width = unsafe { LLVMGetIntTypeWidth(ty) }
    if (width < 2u32 || (width < 64u32 && UInt64(count) >= (1u64 << width))) { return }
    let low = LLVMValueToMetadata(unsafe { LLVMConstInt(ty, 0u64, 0) })
    let high = LLVMValueToMetadata(unsafe { LLVMConstInt(ty, UInt64(count), 0) })
    let range = LLVMCreateMDTuple(builder.GetCGContext().GetLLVMContext(), ArrayList<LLVMMetadataRef>([low, high]))
    LLVMSetInstructionMetadata(builder.GetLLVMContext(), value, "range", range)
}
extend IRBuilder2 {
    public func CreateAnonymousStructType(elementTypes: ArrayList<LLVMTypeRef>): LLVMTypeRef {
        if (elementTypes.isEmpty()) {
            return unsafe { LLVMStructTypeInContext(GetLLVMContext().raw, CPointer<LLVMTypeRef>(), 0u32, 0) }
        }
        var result = LLVMNullType()
        try (typePtr = LibC.malloc<LLVMTypeRef>(count: elementTypes.size).asResource()) {
            var idx: Int64 = 0
            while (idx < elementTypes.size) {
                unsafe { (typePtr.value + idx).write(elementTypes[idx]) }
                idx++
            }
            result = unsafe {
                LLVMStructTypeInContext(GetLLVMContext().raw, typePtr.value, UInt32(elementTypes.size), 0)
            }
        }
        return result
    }

    internal func CopyAggregateTyped(aggregateType: LLVMTypeRef, source: LLVMValueRef,
        destination: LLVMValueRef, owner!: LLVMValueRef = LLVMNullValue(), fresh!: Bool = false): Unit {
        let kind = unsafe { LLVMGetTypeKind(aggregateType) }
        if (kind == BUILDER_LLVM_STRUCT_TYPE_KIND) {
            CJC_ASSERT(unsafe { LLVMIsOpaqueStruct(aggregateType) } == 0)
            let fieldCount = unsafe { LLVMCountStructElementTypes(aggregateType) }
            var index = 0u32
            while (index < fieldCount) {
                let fieldType = unsafe { LLVMStructGetTypeAtIndex(aggregateType, index) }
                let sourceField = CreateStructGEP(aggregateType, source, index, name: "typed.copy.src.field")
                let destinationField = CreateStructGEP(
                    aggregateType, destination, index, name: "typed.copy.dst.field")
                CopyAggregateTyped(fieldType, sourceField, destinationField, owner: owner, fresh: fresh)
                index++
            }
            return
        }
        if (kind == BUILDER_LLVM_ARRAY_TYPE_KIND) {
            CopyArrayElements(aggregateType, source, destination, owner, fresh)
            return
        }
        if ((GetPointerAddressSpace(source) ?? 0u32) == 1u32 && IsTypeContainsRef(aggregateType)) {
            CheckNoReadBarrierRec()
        }
        var leaf = LLVMNullValue()
        try (nameCString = InstructionName("typed.copy.leaf")) {
            leaf = unsafe { LLVMBuildLoad2(builder.raw, aggregateType, source, nameCString.value) }
        }
        SetMemoryAlignment(leaf, source)
        if (!owner.isNull() && kind == BUILDER_LLVM_POINTER_TYPE_KIND && unsafe { LLVMGetPointerAddressSpace(aggregateType) } == 1u32) {
            if (fresh) {
                // Each element is visited once before the array is published. A
                // null source leaves the existing null slot and needs no barrier.
                let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["arr.init.write.ref", "arr.init.next.field"]))
                let nonNull = CreateICmp(LLVMIntPredicate.NE, leaf, unsafe { LLVMConstNull(aggregateType) })
                CreateCondBr(nonNull, blocks[0], blocks[1])
                SetInsertPoint(blocks[0])
                GetCGContext().MarkProvenHeapSlot(destination)
                CallGCWrite(leaf, owner, destination, GCWriteStrength.STRONG)
                CreateBr(blocks[1])
                SetInsertPoint(blocks[1])
            } else {
                CallGCWrite(leaf, owner, destination, GCWriteStrength.STRONG)
            }
        } else {
            let _ = CreateStore(leaf, destination)
        }
    }

    private func CopyArrayElements(arrayType: LLVMTypeRef, source: LLVMValueRef, destination: LLVMValueRef,
        owner: LLVMValueRef, fresh: Bool): Unit {
        let count = Int64(unsafe { LLVMGetArrayLength(arrayType) })
        let bytes = cgMod.GetTypeSize(arrayType)
        if (count == 0 || bytes == 0u64) { return }

        // A reference-free field can still belong to a managed array of reference-bearing records.
        let unrollLimit = 8
        if (count > unrollLimit && (GetPointerAddressSpace(source) ?? 1u32) == 0u32 &&
            (GetPointerAddressSpace(destination) ?? 1u32) == 0u32 && !IsTypeContainsRef(arrayType)) {
            let size = unsafe { LLVMConstInt(GetSizetLLVMType(), bytes, 0) }
            CallCopyNoRefStruct(arrayType, destination, source, size)
            return
        }
        let elementType = unsafe { LLVMGetElementType(arrayType) }
        let copyElement = { index: LLVMValueRef =>
            let indices = ArrayList<LLVMValueRef>([GetInt32(0), index])
            let src = CreateInBoundsGEP(arrayType, source, indices, name: "typed.copy.src.element")
            let dst = CreateInBoundsGEP(arrayType, destination, indices, name: "typed.copy.dst.element")
            CopyAggregateTyped(elementType, src, dst, owner: owner, fresh: fresh)
        }
        // Only unroll leaves so nested arrays cannot multiply the IR size.
        let kind = unsafe { LLVMGetTypeKind(elementType) }
        if (count <= unrollLimit && kind != BUILDER_LLVM_STRUCT_TYPE_KIND && kind != BUILDER_LLVM_ARRAY_TYPE_KIND) {
            for (index in 0..count) { copyElement(GetInt32(index)) }
            return
        }

        // A nested copy or a fresh slot's null check can move the insertion point to a new latch.
        let preheader = GetInsertBlock()
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["typed.copy.body", "typed.copy.end"]))
        CreateBr(blocks[0])
        SetInsertPoint(blocks[0])
        let index = CreatePHI(unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }, name: "typed.copy.index")
        copyElement(index)
        let next = CreateBinary(ExprKind.ADD, index, GetInt64(1))
        AddIncoming(index, ArrayList<LLVMValueRef>([GetInt64(0), next]),
            ArrayList<LLVMBasicBlockRef>([preheader, GetInsertBlock()]))
        CreateCondBr(CreateICmp(LLVMIntPredicate.NE, next, GetInt64(count)), blocks[0], blocks[1])
        SetInsertPoint(blocks[1])
    }

    // Reserve the native no-ref intrinsic for a local entry alloca copied
    // into the current function's typed noalias sret.
    private func TryCopyNativeResultAggregate(aggregateType: LLVMTypeRef, source: LLVMValueRef,
        destination: LLVMValueRef): Bool {
        if (unsafe { LLVMGetTypeKind(aggregateType) } != BUILDER_LLVM_STRUCT_TYPE_KIND ||
            unsafe { LLVMIsOpaqueStruct(aggregateType) } != 0 || IsTypeContainsRef(aggregateType) ||
            (LLVMCStringToString(unsafe { LLVMGetStructName(aggregateType) }) ?? "").isEmpty() ||
            (GetPointerAddressSpace(source) ?? 1u32) != 0u32 ||
            (GetPointerAddressSpace(destination) ?? 1u32) != 0u32 ||
            unsafe { LLVMIsAAllocaInst(source) }.isNull()) {
            return false
        }
        if (unsafe { LLVMGetAllocatedType(source) }.toUIntNative() != aggregateType.toUIntNative()) {
            return false
        }
        let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (unsafe { LLVMGetInstructionParent(source) }.toUIntNative() !=
            unsafe { LLVMGetEntryBasicBlock(currentFunction) }.toUIntNative() ||
            unsafe { LLVMCountParams(currentFunction) } == 0u32 ||
            unsafe { LLVMGetParam(currentFunction, 0u32) }.toUIntNative() != destination.toUIntNative() ||
            !HasAttributeAtIndex(currentFunction, 1u32, "noalias") ||
            (GetTypeAttributeValueAtIndex(currentFunction, 1u32, "sret") ?? LLVMNullType()).toUIntNative() !=
                aggregateType.toUIntNative() ||
            HasAttributeAtIndex(currentFunction, 1u32, "byval")) {
            return false
        }
        let count = unsafe { LLVMGetOperand(source, 0u32) }
        if (unsafe { LLVMSelfhostIsConstantInt(count) } == 0 ||
            unsafe { LLVMConstIntGetZExtValue(count) } != 1u64) {
            return false
        }
        let byteSize = cgMod.GetTypeSize(aggregateType)
        if (byteSize == 0u64) {
            return false
        }
        let size = unsafe { LLVMConstInt(GetSizetLLVMType(), byteSize, 0) }
        CallCopyNoRefStruct(aggregateType, destination, source, size)
        return true
    }

    private func CountPureScalarStructLeaves(ty: LLVMTypeRef, depth: Int64): Option<Int64> {
        if (depth > 8 || ty.isNull() || unsafe { LLVMTypeIsSized(ty) } == 0) {
            return None
        }
        let kind = unsafe { LLVMGetTypeKind(ty) }
        if (kind == BUILDER_LLVM_STRUCT_TYPE_KIND) {
            if (unsafe { LLVMIsOpaqueStruct(ty) } != 0) {
                return None
            }
            let count = unsafe { LLVMCountStructElementTypes(ty) }
            var total = 0i64
            var idx = 0u32
            while (idx < count) {
                let fieldTy = unsafe { LLVMStructGetTypeAtIndex(ty, idx) }
                if (cgMod.GetTypeSize(fieldTy) != 0u64) {
                    let sub = CountPureScalarStructLeaves(fieldTy, depth + 1) ?? return None
                    total += sub
                    if (total > 8) {
                        return None
                    }
                }
                idx++
            }
            return Some(total)
        }
        if (kind == BUILDER_LLVM_ARRAY_TYPE_KIND || kind == BUILDER_LLVM_VECTOR_TYPE_KIND ||
            kind == BUILDER_LLVM_SCALABLE_VECTOR_TYPE_KIND) {
            return None
        }
        if (kind == BUILDER_LLVM_POINTER_TYPE_KIND) {
            if (unsafe { LLVMGetPointerAddressSpace(ty) } != 0u32) {
                return None
            }
            return Some(1)
        }
        let isScalar = kind == BUILDER_LLVM_INTEGER_TYPE_KIND || (kind >= 1 && kind <= 6) || kind == 16
        if (isScalar && cgMod.GetTypeSize(ty) > 0u64) {
            return Some(1)
        }
        return None
    }

    private func StripAS0PointerOffsets(value: LLVMValueRef): (LLVMValueRef, Bool) {
        var current = value
        var zeroOffset = true
        var steps = 0i64
        while (!current.isNull() && steps < 32) {
            if ((GetPointerAddressSpace(current) ?? 1u32) != 0u32) {
                return (LLVMNullValue(), false)
            }
            if (!unsafe { LLVMIsABitCastInst(current) }.isNull()) {
                current = unsafe { LLVMGetOperand(current, 0u32) }
                steps++
                continue
            }
            if (!unsafe { LLVMIsAGetElementPtrInst(current) }.isNull()) {
                let numOps = UInt32(unsafe { LLVMGetNumOperands(current) })
                var idx = 1u32
                while (idx < numOps) {
                    let op = unsafe { LLVMGetOperand(current, idx) }
                    if (unsafe { LLVMSelfhostIsConstantInt(op) } == 0 ||
                        unsafe { LLVMConstIntGetZExtValue(op) } != 0u64) {
                        zeroOffset = false
                        break
                    }
                    idx++
                }
                current = unsafe { LLVMGetOperand(current, 0u32) }
                steps++
                continue
            }
            if (!unsafe { LLVMIsAConstantExpr(current) }.isNull() && unsafe { LLVMGetNumOperands(current) } >= 1) {
                let op0 = unsafe { LLVMGetOperand(current, 0u32) }
                if (!op0.isNull() && (GetPointerAddressSpace(op0) ?? 1u32) == 0u32) {
                    let curStripped = unsafe { LLVMSelfhostStripInBoundsOffsets(current) }
                    let op0Stripped = unsafe { LLVMSelfhostStripInBoundsOffsets(op0) }
                    if (!curStripped.isNull() && curStripped.toUIntNative() == op0Stripped.toUIntNative()) {
                        zeroOffset = false
                        current = op0
                        steps++
                        continue
                    }
                }
            }
            break
        }
        if (current.isNull() || (GetPointerAddressSpace(current) ?? 1u32) != 0u32) {
            return (LLVMNullValue(), false)
        }
        return (current, zeroOffset)
    }

    // Prove that an AS0 root pointer has a known reference-free backing layout so
    // decomposing into scalar loads/stores remains sound even if LLVM later folds
    // those accesses into memcpy (CJIRVerifier proves memcpy via root layout).
    // Returns Some(isWholeEarlyLoweredEndpoint) when proven, or None otherwise.
    private func CheckProvenNoRefAS0Root(root: LLVMValueRef, currentFunction: LLVMValueRef,
        copyBytes: UInt64): Option<Bool> {
        if (root.isNull()) {
            return None
        }
        if (!unsafe { LLVMIsAAllocaInst(root) }.isNull()) {
            let allocTy = unsafe { LLVMGetAllocatedType(root) }
            if (allocTy.isNull() || unsafe { LLVMTypeIsSized(allocTy) } == 0 || IsTypeContainsRef(allocTy)) {
                return None
            }
            let count = unsafe { LLVMGetOperand(root, 0u32) }
            let isEntrySingle = unsafe { LLVMSelfhostIsConstantInt(count) } != 0 &&
                unsafe { LLVMConstIntGetZExtValue(count) } == 1u64 &&
                unsafe { LLVMGetInstructionParent(root) }.toUIntNative() ==
                    unsafe { LLVMGetEntryBasicBlock(currentFunction) }.toUIntNative()
            return Some(isEntrySingle && cgMod.GetTypeSize(allocTy) == copyBytes)
        }
        if (!unsafe { LLVMIsAGlobalVariable(root) }.isNull()) {
            if (unsafe { LLVMIsGlobalConstant(root) } == 0) {
                return None
            }
            let valTy = unsafe { LLVMGlobalGetValueType(root) }
            if (valTy.isNull() || unsafe { LLVMTypeIsSized(valTy) } == 0 || IsTypeContainsRef(valTy)) {
                return None
            }
            return Some(false)
        }
        if (!unsafe { LLVMIsAArgument(root) }.isNull()) {
            let paramCount = unsafe { LLVMCountParams(currentFunction) }
            var paramIdx = 0u32
            var found = false
            while (paramIdx < paramCount) {
                if (unsafe { LLVMGetParam(currentFunction, paramIdx) }.toUIntNative() == root.toUIntNative()) {
                    found = true
                    break
                }
                paramIdx++
            }
            if (!found) {
                return None
            }
            let sretTy = GetTypeAttributeValueAtIndex(currentFunction, paramIdx + 1u32, "sret")
            let byvalTy = GetTypeAttributeValueAtIndex(currentFunction, paramIdx + 1u32, "byval")
            let paramLayout = sretTy ?? byvalTy ?? GetCJParamLayout(currentFunction, paramIdx) ?? return None
            if (paramLayout.isNull() || unsafe { LLVMTypeIsSized(paramLayout) } == 0 ||
                IsTypeContainsRef(paramLayout)) {
                return None
            }
            let isEarlySret = paramIdx == 0u32 && sretTy.isSome() && byvalTy.isNone() &&
                HasAttributeAtIndex(currentFunction, 1u32, "noalias") &&
                cgMod.GetTypeSize(paramLayout) == copyBytes
            return Some(isEarlySret)
        }
        return None
    }

    private func CollectScalarLeafLoads(ty: LLVMTypeRef, srcPtr: LLVMValueRef, dstPtr: LLVMValueRef,
        pendingStores: ArrayList<(LLVMValueRef, LLVMValueRef)>): Unit {
        let kind = unsafe { LLVMGetTypeKind(ty) }
        if (kind == BUILDER_LLVM_STRUCT_TYPE_KIND) {
            let count = unsafe { LLVMCountStructElementTypes(ty) }
            var idx = 0u32
            while (idx < count) {
                let fieldTy = unsafe { LLVMStructGetTypeAtIndex(ty, idx) }
                if (cgMod.GetTypeSize(fieldTy) != 0u64) {
                    let srcField = CreateStructGEP(ty, srcPtr, idx, name: "noref.subcopy.src")
                    let dstField = CreateStructGEP(ty, dstPtr, idx, name: "noref.subcopy.dst")
                    CollectScalarLeafLoads(fieldTy, srcField, dstField, pendingStores)
                }
                idx++
            }
            return
        }
        var leaf = LLVMNullValue()
        try (nameCString = InstructionName("noref.subcopy.leaf")) {
            leaf = unsafe { LLVMBuildLoad2(builder.raw, ty, srcPtr, nameCString.value) }
        }
        SetMemoryAlignment(leaf, srcPtr)
        pendingStores.add((leaf, dstPtr))
    }

    // CJRuntimeLowering::lowerNativeCopyEarly only lowers whole-object static alloca
    // and noalias sret transfers before SROA. Sub-aggregate GEP copies (nested tuples,
    // Option<Option<T>>, nested value structs) and constant-global reads would otherwise
    // keep @llvm.cj.copy.no.ref.struct opaque through the entire LLVM -O2 pipeline and
    // block SROA. Decompose small pure-scalar-leaf struct copies into overlap-safe scalar
    // loads followed by scalar stores whenever both endpoints have proven no-ref AS0 roots.
    internal func TryCopySmallScalarSubaggregate(aggregateType: LLVMTypeRef, dest: LLVMValueRef,
        source: LLVMValueRef, size: LLVMValueRef): Bool {
        if (aggregateType.isNull() || dest.isNull() || source.isNull() || size.isNull() ||
            unsafe { LLVMGetTypeKind(aggregateType) } != BUILDER_LLVM_STRUCT_TYPE_KIND ||
            unsafe { LLVMIsOpaqueStruct(aggregateType) } != 0 ||
            IsTypeContainsRef(aggregateType) ||
            (GetPointerAddressSpace(dest) ?? 1u32) != 0u32 ||
            (GetPointerAddressSpace(source) ?? 1u32) != 0u32) {
            return false
        }
        let byteSize = cgMod.GetTypeSize(aggregateType)
        if (byteSize == 0u64 || byteSize > 64u64 ||
            unsafe { LLVMSelfhostIsConstantInt(size) } == 0 ||
            unsafe { LLVMConstIntGetZExtValue(size) } != byteSize) {
            return false
        }
        let leafCount = CountPureScalarStructLeaves(aggregateType, 0) ?? return false
        if (leafCount < 1 || leafCount > 8) {
            return false
        }
        let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
        if (currentBlock.isNull()) {
            return false
        }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (currentFunction.isNull()) {
            return false
        }
        let (destRoot, destZeroOff) = StripAS0PointerOffsets(dest)
        let (srcRoot, srcZeroOff) = StripAS0PointerOffsets(source)
        let destEarly = CheckProvenNoRefAS0Root(destRoot, currentFunction, byteSize) ?? return false
        let srcEarly = CheckProvenNoRefAS0Root(srcRoot, currentFunction, byteSize) ?? return false
        let destIsAlloca = !unsafe { LLVMIsAAllocaInst(destRoot) }.isNull()
        let srcIsAlloca = !unsafe { LLVMIsAAllocaInst(srcRoot) }.isNull()
        // Keep @llvm.cj.copy.no.ref.struct for whole-object static alloca / noalias sret
        // copies that CJRuntimeLowering::lowerNativeCopyEarly already lowers before SROA.
        if (destZeroOff && srcZeroOff && destEarly && srcEarly &&
            destRoot.toUIntNative() != srcRoot.toUIntNative() && (destIsAlloca || srcIsAlloca)) {
            return false
        }
        let pendingStores = ArrayList<(LLVMValueRef, LLVMValueRef)>()
        CollectScalarLeafLoads(aggregateType, source, dest, pendingStores)
        for ((loadedVal, dstPtr) in pendingStores) {
            let _ = CreateStore(loadedVal, dstPtr)
        }
        return true
    }

    public func CopyNativeAggregate(aggregateType: LLVMTypeRef, source: LLVMValueRef,
        destination: LLVMValueRef): Unit {
        CJC_ASSERT(!aggregateType.isNull())
        let kind = unsafe { LLVMGetTypeKind(aggregateType) }
        CJC_ASSERT(kind == BUILDER_LLVM_STRUCT_TYPE_KIND || kind == BUILDER_LLVM_ARRAY_TYPE_KIND)
        if (TryCopyNativeResultAggregate(aggregateType, source, destination)) {
            return
        }
        // CJNativeIRBuilder.cpp:837-847 copies the bytes at these addresses.
        // Debug boxing may cast an object payload to pointer-to-argument type
        // (IRBuilder.cpp:379-385); that does not add a slot to dereference.
        // Our typed copy needs aggregate pointers for GEP, preserving each address.
        let sourceType = unsafe { LLVMPointerType(aggregateType, LLVMGetPointerAddressSpace(LLVMTypeOf(source))) }
        let destinationType = unsafe {
            LLVMPointerType(aggregateType, LLVMGetPointerAddressSpace(LLVMTypeOf(destination)))
        }
        let typedSource = CreateBitCast(source, sourceType, name: "typed.copy.source")
        let typedDestination = CreateBitCast(destination, destinationType, name: "typed.copy.destination")
        CopyAggregateTyped(aggregateType, typedSource, typedDestination)
    }

    public func CreateEnumGEP(field: ArenaExpr): LLVMValueRef {
        CJC_ASSERT(field.IndexPath().size == 1)
        let value = cgMod.GetMappedCGValue(field.Operand(0)).GetRawValue()
        if (unsafe { LLVMGetTypeKind(LLVMTypeOf(value)) } == BUILDER_LLVM_STRUCT_TYPE_KIND) {
            return CreateExtractValue(value, UInt32(field.IndexPath()[0]), name: "enum.field")
        }
        if (field.IndexPath()[0] == 0u64) {
            return GetEnumTag(field)
        }
        let resultValue = GetEnumAssociatedValue(field)
        if (cgMod.ResolveType(field.Result().getOrThrow().TypeId()).IsOptionLikeRef()) {
            LLVMSetInstructionMetadata(GetLLVMContext(), resultValue, "untrusted_ref",
                GetCGContext().GetEmptyMDTuple())
        }
        return resultValue
    }

    public func GetEnumTag(field: ArenaExpr): LLVMValueRef {
        let cgEnum = cgMod.GetMappedValue(field.Operand(0)).getOrThrow()
        CJC_ASSERT(field.Operand(0).GetType().getOrThrow().IsEnum())
        let enumValue = cgEnum.GetRawValue()
        let chirType = field.Operand(0).GetType().getOrThrow()
        let cgEnumType = cgMod.GetArenaCGType(chirType)
        let enumKind = cgEnumType.GetEnumKind()
        if (enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED ||
            enumKind == CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED) {
            return enumValue
        }
        if (enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED ||
            enumKind == CGEnumTypeKind.EXHAUSTIVE_OTHER) {
            let payload = GetPayloadFromObject(enumValue)
            let tagType = cgMod.ResolveType(field.Result().getOrThrow().TypeId()).GetLLVMType()
            let result = CreateLoad(tagType, CreateBitCast(payload, unsafe { LLVMPointerType(tagType, 1u32) }))
            AttachEnumTagRange(this, result, chirType)
            return result
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_NONREF) {
            let tagType = cgMod.ResolveType(field.Result().getOrThrow().TypeId()).GetLLVMType()
            let result = CreateLoad(tagType, CreateBitCast(enumValue, unsafe { LLVMPointerType(tagType, 0u32) }))
            AttachEnumTagRange(this, result, chirType)
            return result
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T) {
            let i1Type = unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
            let payload = GetPayloadFromObject(enumValue)
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["ref", "nonRef", "end"]))
            if (blocks.size != 3) {
                return LLVMNullValue()
            }
            CreateCondBr(CreateTypeInfoIsReferenceCall(chirType.GetTypeArgs()[0]), blocks[0], blocks[1])
            SetInsertPoint(blocks[0])
            let refPayload = CallGCRead(ArrayList<LLVMValueRef>([enumValue, payload]))
            let refResult = if (cgEnumType.IsAntiOptionLike()) {
                CallIntrinsicIsNonNull(refPayload)
            } else {
                CallIntrinsicIsNull(refPayload)
            }
            CreateBr(blocks[2])
            SetInsertPoint(blocks[1])
            let nonRefResult = CreateLoad(i1Type, CreateBitCast(payload, unsafe { LLVMPointerType(i1Type, 1u32) }))
            CreateBr(blocks[2])
            SetInsertPoint(blocks[2])
            let phi = CreatePHI(i1Type)
            AddIncoming(phi, ArrayList<LLVMValueRef>([refResult, nonRefResult]),
                ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
            return phi
        }
        if (cgEnumType.IsOptionLikeRef() || cgEnumType.IsOptionLikeStructNiche()) {
            return GetOptionLikeReferenceTag(cgEnumType, enumValue)
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF) {
            let i1Type = unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
            if (cgEnumType.GetSize().isSome()) {
                let enumType = cgEnumType.GetLLVMType()
                let addrSpace = GetPointerAddressSpace(enumValue) ?? 0u32
                let casted = CreateBitCast(enumValue, unsafe { LLVMPointerType(enumType, addrSpace) })
                return CreateLoad(i1Type, CreateStructGEP(enumType, casted, 0u32))
            }
            let casted = CreateBitCast(GetPayloadFromObject(enumValue), unsafe { LLVMPointerType(i1Type, 1u32) })
            return CreateLoad(i1Type, casted)
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE) {
            return GetInt32(0)
        }
        CJC_ASSERT(false)
        return LLVMNullValue()
    }

    func GetOptionLikeReferenceTag(enumType: ArenaCGType, value: LLVMValueRef): LLVMValueRef {
        // Eligibility proves that the aggregate address is also the reference slot address.
        // Use the usual reference load so managed and static storage receive their read barriers.
        let reference = if (enumType.IsOptionLikeStructNiche()) {
            CreateLoad(ArenaCGType.GetRefType(GetLLVMContext()), value, name: "enum.niche")
        } else { value }
        return if (enumType.IsAntiOptionLike()) { CallIntrinsicIsNonNull(reference) }
            else { CallIntrinsicIsNull(reference) }
    }

    private func GetOptionLikeNonRefAssociatedValue(enumType: ArenaTypeRef, associatedValueType: ArenaTypeRef,
        enumValueWithTI: LLVMValueRef): LLVMValueRef {
        let associatedValueTypeTI = CreateTypeInfo(associatedValueType)
        let sizeOfAssociatedValueType = GetLayoutSize_32(associatedValueType)
        let nonRefResult = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>(
            [associatedValueTypeTI, sizeOfAssociatedValueType]), isLocal: associatedValueType.IsLocalRegion())
        let typeInfo = CreateTypeInfo(enumType)
        let associatedValOffset = CallIntrinsicGetFieldOffset(ArrayList<LLVMValueRef>(
            [typeInfo, GetInt64(1), GetInt32(Int64(GetPayloadOffset()))]))
        let associatedValPtr = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) },
            enumValueWithTI, ArrayList<LLVMValueRef>([associatedValOffset]))
        CallGCReadGeneric(nonRefResult, enumValueWithTI, associatedValPtr, sizeOfAssociatedValueType)
        return nonRefResult
    }

    private func GetCommonEnumAssociatedValue(field: ArenaExpr, cgEnum: CGValue): LLVMValueRef {
        let elemTypes = ArrayList<LLVMTypeRef>()
        var isSized = true
        let args = field.Operand(0).GetType().getOrThrow().GetTypeArgs()
        var argIdx: Int64 = 0
        while (argIdx < args.size) {
            let cgType = cgMod.GetArenaCGType(args[argIdx])
            if (cgType.GetSize().isSome()) {
                elemTypes.add(cgType.GetLLVMType())
            } else {
                isSized = false
                break
            }
            argIdx++
        }
        let enumVal = cgEnum.GetRawValue()
        let associatedValIdx = UInt32(field.IndexPath()[0])
        if (isSized) {
            let layoutType = CreateAnonymousStructType(elemTypes)
            let castedEnumValPtr = CreateBitCast(GetPayloadFromObject(enumVal),
                unsafe { LLVMPointerType(layoutType, 1u32) })
            let fieldPtr = CreateStructGEP(layoutType, castedEnumValPtr, associatedValIdx)
            TrackBasePtr(fieldPtr, enumVal)
            return CreateLoad(elemTypes[Int64(associatedValIdx)], fieldPtr)
        }
        let typeCastExpr = field.Operand(0).DefExpr().getOrThrow()
        let chirEnumType = typeCastExpr.Operand(0).GetType().getOrThrow()
        CJC_ASSERT(typeCastExpr.Result().getOrThrow().GetEnumCaseIndex().isSome())
        let typeArgs = ArrayList<ArenaTypeRef>()
        for (typeArg in GetGenericArgsFromCHIRType(chirEnumType.GetEnumDef().GetType().getOrThrow())) {
            typeArgs.add(GetTypeInnerType(typeCastExpr.Operand(0).GetType().getOrThrow(), typeArg))
        }
        let fieldType = field.Result().getOrThrow().GetType().getOrThrow()
        let fieldAddrType = cgMod.GetArenaCGType(GetCGContext().declarations.GetRefTy(fieldType))
        let enumCaseTT = cgMod.GetOrCreateEnumCtorTIOrTT(chirEnumType,
            typeCastExpr.Result().getOrThrow().GetEnumCaseIndex().getOrThrow())
        let enumCaseTI = CallIntrinsicGetTypeInfo(ArrayList<LLVMValueRef>(
            [enumCaseTT, GetInt32(typeArgs.size), CreateTypeInfoArray(typeArgs)]))
        var fieldOffset = CallIntrinsicGetFieldOffset(ArrayList<LLVMValueRef>(
            [enumCaseTI, GetInt64(Int64(associatedValIdx))]))
        fieldOffset = CreateBinary(ExprKind.ADD, fieldOffset,
            unsafe { LLVMConstInt(LLVMTypeOf(fieldOffset), GetPayloadOffset(), 0) })
        var fieldAddr = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) },
            enumVal, ArrayList<LLVMValueRef>([fieldOffset]))
        if (!fieldType.IsGeneric()) {
            let fieldCGType = cgMod.GetArenaCGType(fieldType)
            let addrSpace = GetPointerAddressSpace(fieldAddr) ?? 0u32
            fieldAddr = CreateBitCast(fieldAddr, unsafe { LLVMPointerType(fieldCGType.GetLLVMType(), addrSpace) })
        }
        TrackBasePtr(fieldAddr, enumVal)
        return CreateLoad(CGValue(fieldAddr, fieldAddrType))
    }

    private func GetZeroSizeEnumAssociatedValue(field: ArenaExpr, cgEnum: CGValue): LLVMValueRef {
        let fieldType = field.Result().getOrThrow().GetType().getOrThrow()
        let fieldAddrType = cgMod.GetArenaCGType(GetCGContext().declarations.GetRefTy(fieldType))
        return CreateLoad(CGValue(cgEnum.GetRawValue(), fieldAddrType))
    }

    private func GetAssociatedNonRefEnumAssociatedValue(field: ArenaExpr, cgEnum: CGValue): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let associatedValIdx = UInt32(field.IndexPath()[0])
        let args = field.Operand(0).GetType().getOrThrow().GetTypeArgs()
        CJC_ASSERT(Int64(associatedValIdx) < args.size)
        let fieldTypes = ArrayList<ArenaTypeRef>()
        for (arg in args) {
            fieldTypes.add(arg)
        }
        let fieldPtr = if (ArenaCGType.NeedAndroidArm32AlignedEnumLayout(GetCGContext().GetCompileOptions().target)) {
            let layoutType = ArenaCGType.GetAndroidArm32AssociatedNonRefLayoutType(cgMod, fieldTypes)
            let casted = CreateBitCast(cgEnum.GetRawValue(), unsafe { LLVMPointerType(layoutType, 0u32) })
            CreateStructGEP(layoutType, casted, associatedValIdx, name: "enum.field.ptr")
        } else {
            let layout = ArenaCGType.ComputeAssociatedNonRefLayout(cgMod, fieldTypes)
            let casted = CreateBitCast(cgEnum.GetRawValue(), unsafe { LLVMPointerType(i8Type, 0u32) })
            CreateConstGEP1_32(i8Type, casted, layout.offsets[Int64(associatedValIdx)], name: "enum.field.ptr")
        }
        let retLLVMType = cgMod.ResolveType(field.Result().getOrThrow().TypeId()).GetLLVMType()
        return CreateLoad(retLLVMType, CreateBitCast(fieldPtr, unsafe { LLVMPointerType(retLLVMType, 0u32) }))
    }

    public func GetEnumAssociatedValue(field: ArenaExpr): LLVMValueRef {
        CJC_ASSERT(field.Operand(0).IsLocalVar())
        let typeCast = field.Operand(0).DefExpr().getOrThrow()
        let cgEnumType = cgMod.ResolveType(typeCast.Operand(0).TypeId())
        let cgEnum = cgMod.GetMappedValue(field.Operand(0)).getOrThrow()
        CJC_ASSERT(field.IndexPath().size == 1)
        let index = field.IndexPath()[0]
        let enumKind = cgEnumType.GetEnumKind()
        if (enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED ||
            enumKind == CGEnumTypeKind.EXHAUSTIVE_OTHER) {
            return GetCommonEnumAssociatedValue(field, cgEnum)
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE) {
            return GetZeroSizeEnumAssociatedValue(field, cgEnum)
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_NONREF) {
            return GetAssociatedNonRefEnumAssociatedValue(field, cgEnum)
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T) {
            CJC_ASSERT(index == 1u64)
            let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["ref", "nonRef", "end"]))
            if (blocks.size != 3) {
                return LLVMNullValue()
            }
            CreateCondBr(CreateTypeInfoIsReferenceCall(cgEnumType.GetOriginal().GetTypeArgs()[0]),
                blocks[0], blocks[1])
            SetInsertPoint(blocks[0])
            let enumValue = cgEnum.GetRawValue()
            let payload = CreateBitCast(GetPayloadFromObject(enumValue), i8PtrType)
            let refResult = CallGCRead(ArrayList<LLVMValueRef>([enumValue, payload]))
            CreateBr(blocks[2])
            SetInsertPoint(blocks[1])
            let associatedValueType = field.Result().getOrThrow().GetType().getOrThrow()
            let nonRefResult = GetOptionLikeNonRefAssociatedValue(cgEnum.GetCGType().getOrThrow().GetOriginal(),
                associatedValueType, enumValue)
            CreateBr(blocks[2])
            SetInsertPoint(blocks[2])
            let phi = CreatePHI(i8PtrType)
            AddIncoming(phi, ArrayList<LLVMValueRef>([refResult, nonRefResult]),
                ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
            return phi
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF || cgEnumType.IsOptionLikeStructNiche()) {
            CJC_ASSERT(index == 1u64)
            return cgEnum.GetRawValue()
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF) {
            CJC_ASSERT(index == 1u64)
            if (cgEnumType.GetSize().isSome()) {
                let enumVal = cgEnum.GetRawValue()
                let enumType = cgEnumType.GetLLVMType()
                let addrSpace = GetPointerAddressSpace(enumVal) ?? 0u32
                let casted = CreateBitCast(enumVal, unsafe { LLVMPointerType(enumType, addrSpace) })
                let associatedLLVMType = cgMod.GetArenaCGType(
                    field.Result().getOrThrow().GetType().getOrThrow()).GetLLVMType()
                return CreateLoad(associatedLLVMType, CreateStructGEP(enumType, casted, 1u32))
            }
            let associatedValueType = field.Result().getOrThrow().GetType().getOrThrow()
            return GetOptionLikeNonRefAssociatedValue(cgEnum.GetCGType().getOrThrow().GetOriginal(),
                associatedValueType, cgEnum.GetRawValue())
        }
        CJC_ASSERT(false)
        return LLVMNullValue()
    }

    public func CreateAggregateValue(aggregateType: LLVMTypeRef, elements: ArrayList<LLVMValueRef>,
        name!: String = "agg"): LLVMValueRef {
        var aggregate = unsafe { LLVMGetUndef(aggregateType) }
        var idx: Int64 = 0
        while (idx < elements.size) {
            try (nameCString = unsafe { LibC.mallocCString(name + ".${idx}") }.asResource()) {
                aggregate = unsafe { LLVMBuildInsertValue(builder.raw, aggregate, elements[idx], UInt32(idx), nameCString.value) }
            }
            idx++
        }
        return aggregate
    }

    public func CreateExtractValue(aggregate: LLVMValueRef, index: UInt32, name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildExtractValue(builder.raw, aggregate, index, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildExtractValue(builder.raw, aggregate, index, nameCString.value) }
        }
        return result
    }

    internal func EmitStringViewEquality(left: LLVMValueRef, right: LLVMValueRef,
        compareContents: () -> LLVMValueRef): LLVMValueRef {
        // Read only the view for length and identity checks. One-byte views
        // have exactly one byte to compare after both lengths are known.
        let layout = GetCGContext().GetCjStringType()
        let i32 = unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        let i1 = unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
        let field = { address: LLVMValueRef, index: UInt32 =>
            let fieldAddress = CreateStructGEP(layout, address, index)
            let loaded = BuildPlainLoad(i32, fieldAddress, "")
            if (index == 2u32) {
                TryAttachStructStringLengthMetadata(loaded, fieldAddress)
            }
            loaded
        }
        let leftLength = field(left, 2u32)
        let rightLength = field(right, 2u32)
        let sameLength = CreateICmp(LLVMIntPredicate.EQ, leftLength, rightLength, name: "string.same.length")
        let start = GetInsertBlock()
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["string.compare.view", "string.compare.size",
            "string.compare.byte", "string.compare.contents", "string.compare.end"]))
        let end = blocks[4]
        CreateCondBr(sameLength, blocks[0], end)

        SetInsertPoint(blocks[0])
        let refType = ArenaCGType.GetRefType(GetLLVMContext())
        let leftBacking = CreateReferenceLoad(refType, CreateStructGEP(layout, left, 0u32), "string.left.backing")
        let rightBacking = CreateReferenceLoad(refType, CreateStructGEP(layout, right, 0u32), "string.right.backing")
        let leftStart = field(left, 1u32)
        let rightStart = field(right, 1u32)
        let sameBacking = CreateICmp(LLVMIntPredicate.EQ, leftBacking, rightBacking)
        let sameStart = CreateICmp(LLVMIntPredicate.EQ, leftStart, rightStart)
        let empty = CreateICmp(LLVMIntPredicate.EQ, leftLength, GetInt32(0))
        let sameView = CreateOr(empty, CreateAnd(sameBacking, sameStart))
        CreateCondBr(sameView, end, blocks[1])

        SetInsertPoint(blocks[1])
        let oneByte = CreateICmp(LLVMIntPredicate.EQ, leftLength, GetInt32(1), name: "string.length.is.one")
        CreateCondBr(oneByte, blocks[2], blocks[3])

        SetInsertPoint(blocks[2])
        let byteType = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let leftByte = BuildPlainLoad(byteType, GetStringDataAddress(leftBacking, leftStart), "string.left.byte")
        let rightByte = BuildPlainLoad(byteType, GetStringDataAddress(rightBacking, rightStart), "string.right.byte")
        let bytesEqual = CreateICmp(LLVMIntPredicate.EQ, leftByte, rightByte)
        CreateBr(end)

        SetInsertPoint(blocks[3])
        let contentsEqual = compareContents()
        let contentsEnd = GetInsertBlock()
        CreateBr(end)
        SetInsertPoint(end)
        let result = CreatePHI(i1, name: "string.equal")
        AddIncoming(result, ArrayList<LLVMValueRef>([GetFalse(), GetTrue(), bytesEqual, contentsEqual]),
            ArrayList<LLVMBasicBlockRef>([start, blocks[0], blocks[2], contentsEnd]))
        return result
    }

    private func GetStringDataAddress(backing: LLVMValueRef, start: LLVMValueRef): LLVMValueRef {
        let ctx = GetLLVMContext().raw
        let index = CreateZExt(start, unsafe { LLVMInt64TypeInContext(ctx) })
        let offset = CreateBinary(ExprKind.ADD, index, GetInt64(Int64(RuntimeLayout.ArrayHeaderSize)))
        return CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(ctx) }, backing, ArrayList<LLVMValueRef>([offset]))
    }

    internal func EmitShortStringComparison(address: LLVMValueRef, bytes: Array<UInt8>,
        comparison: StringComparison): LLVMValueRef {
        let layout = GetCGContext().GetCjStringType()
        let ctx = GetLLVMContext().raw
        let i32 = unsafe { LLVMInt32TypeInContext(ctx) }
        let lengthAddress = CreateStructGEP(layout, address, 2u32)
        let length = BuildPlainLoad(i32, lengthAddress, "string.length")
        TryAttachStructStringLengthMetadata(length, lengthAddress)
        let predicate = match (comparison) {
            case StringComparison.Equal => LLVMIntPredicate.EQ
            case _ => LLVMIntPredicate.UGE
        }
        let matchesLength = CreateICmp(predicate, length, GetInt32(bytes.size))
        if (bytes.isEmpty()) { return matchesLength }

        let from = GetInsertBlock()
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["string.compare.bytes", "string.compare.end"]))
        let compare = blocks[0]
        let end = blocks[1]
        CreateCondBr(matchesLength, compare, end)
        SetInsertPoint(compare)
        let backing = CreateReferenceLoad(ArenaCGType.GetRefType(GetLLVMContext()), CreateStructGEP(layout, address, 0u32),
            "string.backing")
        let start = BuildPlainLoad(i32, CreateStructGEP(layout, address, 1u32), "string.start")
        let byteType = unsafe { LLVMInt8TypeInContext(ctx) }
        let view = GetStringDataAddress(backing, start)
        let data = match (comparison) {
            case StringComparison.Suffix =>
                // The guard proves the suffix fits. Widen the unsigned
                // displacement before indexing into the managed byte array.
                let distance = CreateBinary(ExprKind.SUB, length, GetInt32(bytes.size))
                let offset = CreateZExt(distance, unsafe { LLVMInt64TypeInContext(ctx) })
                CreateInBoundsGEP(byteType, view, ArrayList<LLVMValueRef>([offset]))
            case _ => view
        }

        // A non-power-of-two length uses two overlapping chunks within the
        // slice. This neither reads beyond the view nor assumes alignment.
        let width = match (bytes.size) {
            case 8 => 8i64
            case 4 | 5 | 6 | 7 => 4i64
            case 2 | 3 => 2i64
            case _ => 1i64
        }
        let chunkType = unsafe { LLVMIntTypeInContext(ctx, UInt32(width * 8)) }
        let chunkPtrType = unsafe { LLVMPointerType(chunkType, 1u32) }
        let compareChunk = { offset: Int64 =>
            var bits = 0u64
            for (i in 0..width) { bits |= UInt64(bytes[offset + i]) << UInt64(8 * i) }
            let position = CreateInBoundsGEP(byteType, data, ArrayList<LLVMValueRef>([GetInt64(offset)]))
            let value = BuildPlainLoad(chunkType, CreateBitCast(position, chunkPtrType), "string.bytes")
            CreateICmp(LLVMIntPredicate.EQ, value, unsafe { LLVMConstInt(chunkType, bits, 0) })
        }
        var equal = compareChunk(0)
        if (width != bytes.size) {
            equal = CreateBinary(ExprKind.AND, equal, compareChunk(bytes.size - width))
        }
        CreateBr(end)
        SetInsertPoint(end)
        let result = CreatePHI(unsafe { LLVMInt1TypeInContext(ctx) }, name: "string.equal")
        AddIncoming(result, ArrayList<LLVMValueRef>([GetFalse(), equal]),
            ArrayList<LLVMBasicBlockRef>([from, compare]))
        return result
    }

    // Every module literal slices the same managed array. Referent identity
    // stays fixed, while the static root itself can be updated by ZGC.
    internal func ReadStringLiteralCache(cache: LLVMValueRef, byteCount: Int64): LLVMValueRef {
        if (GetInsertBlock().isNull()) { return cache }
        let ctx = GetCGContext()
        let layout = ctx.GetCjStringType()
        let backing = CallGCReadStaticRef(ctx.GetOrCreateCjStringBacking(cgMod.GetLLVMModule().getOrThrow()))
        let value = CreateEntryAlloca(layout, name: "string.literal")
        CreateStore(backing, CreateStructGEP(layout, value, 0u32))
        // Packing determines the offset later, but the UTF-8 byte count
        // already matches the length installed by the materializer.
        let start = CreateLoad(unsafe { LLVMStructGetTypeAtIndex(layout, 1u32) }, CreateStructGEP(layout, cache, 1u32))
        LLVMSetInstructionMetadata(GetLLVMContext(), start, "invariant.load", ctx.GetEmptyMDTuple())
        CreateStore(start, CreateStructGEP(layout, value, 1u32))
        CreateStore(GetInt32(byteCount), CreateStructGEP(layout, value, 2u32))
        return value
    }

    internal func CreateLocalStringLiteral(value: String): LLVMValueRef {
        let context = GetCGContext().declarations
        let ty = context.GetRawArrayTy(context.GetUInt8Ty(), modal: ModalInfo(CHIRMode.MUST))
        let array = AllocateArray(ty, GetInt64(value.size))
        if (!value.isEmpty()) {
            var data = LLVMNullValue()
            try (bytes = unsafe { LibC.mallocCString(value) }.asResource()) {
                data = unsafe { LLVMConstStringInContext(GetLLVMContext().raw, bytes.value, UInt32(value.size), 1) }
            }
            let source = cgMod.GetOrCreateGlobalVariable(data, value, false)
            // Same indexed element address as the global literal materializer
            // (EmitCjStringLiteralIR.cj:152): AS0 constant bytes into a fresh
            // UInt8 RawArray payload carry no managed slot to barrier.
            let dest = GetArrayElementAddr(ty, array, GetInt64(0), false)
            CopyNoRefOrMemCpy(unsafe { LLVMGlobalGetValueType(source) }, dest, source, GetInt64(value.size))
        }
        return CreateAggregateValue(GetCGContext().GetCjStringType(),
            ArrayList<LLVMValueRef>([array, GetInt32(0), GetInt32(value.size)]), name: "localstr")
    }

    public func CreateStringLiteral(value: String): LLVMValueRef {
        let baseName = GetCjStringLiteralName(value)
        var cjStringName = baseName
        let cgCtx = GetCGContext()
        var collisionId: UIntNative = 1
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            while (true) {
                var namedValue = LLVMNullValue()
                try (nameCString = unsafe { LibC.mallocCString(cjStringName) }.asResource()) {
                    namedValue = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
                    if (namedValue.isNull()) {
                        namedValue = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                    }
                    if (namedValue.isNull()) {
                        namedValue = unsafe {
                            LLVMGetNamedGlobalAlias(moduleHandle.raw, nameCString.value, UIntNative(cjStringName.size))
                        }
                    }
                    if (namedValue.isNull()) {
                        namedValue = unsafe {
                            LLVMGetNamedGlobalIFunc(moduleHandle.raw, nameCString.value, UIntNative(cjStringName.size))
                        }
                    }
                }
                if (namedValue.isNull()) {
                    break
                }
                if (!unsafe { LLVMIsAGlobalVariable(namedValue) }.isNull()) {
                    if (let Some(existing) <- cgCtx.GetCJString(cjStringName)) {
                        if (existing == value) {
                            return ReadStringLiteralCache(namedValue, value.size)
                        }
                    }
                }
                cjStringName = baseName + "." + collisionId.toString()
                collisionId++
            }

            let _ = ArenaCGType.GenerateArrayLayoutTypeInfo(cgCtx, ARRAY_LAYOUT_PREFIX + "UInt8",
                unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) })
            var result = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(cjStringName) }.asResource()) {
                result = unsafe { LLVMAddGlobal(moduleHandle.raw, cgCtx.GetCjStringType(), nameCString.value) }
            }
            unsafe {
                LLVMSetInitializer(result, LLVMConstNull(cgCtx.GetCjStringType()))
                LLVMSetGlobalConstant(result, 0)
                addAttribute(result, CJSTRING_LITERAL_ATTR)
                LLVMSetLinkage(result, LLVMLinkageValue(LLVMLinkage.Private))
            }
            cgCtx.AddCJString(cjStringName, value, privateLiteral: true)
            return ReadStringLiteralCache(result, value.size)
        }
        throw IllegalStateException("cannot create string literal without an LLVM module")
    }
}
