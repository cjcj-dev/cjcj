package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.{ArchType, EnvironmentType, OptimizationLevel}
import cjcj::utils.CJC_ASSERT

private let CJ_MEMSET_INTRINSIC_NAME: String = "llvm.cj.memset"
private let MIN_ANDROID_ARM32_ENUM_ALIGN: UInt32 = 4u32

// Mirrors CodeGen/IRBuilder.h:267-286 IRBuilder2::CodeGenFieldInfo.
public class CodeGenFieldInfo {
    public var className: String
    public var qualifiedName: String
    public var fieldName: String
    public var fieldChirType: Option<ArenaTypeRef>
    public var fieldType: Option<ArenaCGType>
    public var instance: LLVMValueRef
    public let baseTy: ArenaTypeRef

    public init(className: String, qualifiedName: String, fieldName: String, fieldChirType: Option<ArenaTypeRef>,
        fieldType: Option<ArenaCGType>, instance: LLVMValueRef, baseTy: ArenaTypeRef) {
        this.className = className
        this.qualifiedName = qualifiedName
        this.fieldName = fieldName
        this.fieldChirType = fieldChirType
        this.fieldType = fieldType
        this.instance = instance
        this.baseTy = baseTy
    }
}

extend IRBuilder2 {
    public func CreateEntryAlloca(valueType: LLVMTypeRef, name!: String = ""): LLVMValueRef {
        CJC_ASSERT(!valueType.isNull())
        let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
        CJC_ASSERT(!currentBlock.isNull())
        let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        CJC_ASSERT(!currentFunction.isNull())
        let currentLocation = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
        SetInsertPointToAllocas(currentFunction)
        let result = CreateAllocaAtCurrentPoint(valueType, name)
        // GC stackmaps may mark AS1/ref slots live before the first store (workerfix:
        // PerformCHIRCompilation FA-104 live at +823, first store at +0xA28). Residual
        // stack garbage then aborts in CheckAndPush via IsVaildType. Prefer late live
        // over early: null-init at birth so safepoints before assignment see null.
        // Official AddZeroInitForStructWithRefField (CGFunction.cpp:304-358) only covers
        // struct allocas at first-use NCA and misses plain AS1 pointer cells + safepoint
        // windows that are not IR uses — do not replicate that hole.
        if (IsTypeContainsRef(valueType)) {
            let nullVal = unsafe { LLVMConstNull(valueType) }
            CreateStore(nullVal, result)
        }
        RestoreInsertPoint(currentBlock, currentInsertPoint)
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, currentLocation) }
        return result
    }

    internal func CreateAllocaAtCurrentPoint(valueType: LLVMTypeRef, name: String): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty()) {
            result = unsafe { LLVMBuildAlloca(builder.raw, valueType, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMBuildAlloca(builder.raw, valueType, nameCString.value) }
            }
        }
        if (let Some(requestedAlign) <- cgMod.GetCGContext().GetLLVMTypeAlignment(valueType)) {
            if (requestedAlign > cgMod.GetABITypeAlignment(valueType)) {
                unsafe { LLVMSetAlignment(result, requestedAlign) }
            }
        }
        return result
    }

    public func CreateEntryAlloca(cgType: ArenaCGType, name!: String = ""): LLVMValueRef {
        if (cgType.GetSize().isSome()) {
            let allocatedType = if (cgType.kind == TypeKind.TYPE_FUNC) {
                let signature = cgMod.BuildCallSignature(cgType.GetOriginal())
                unsafe { LLVMPointerType(signature.LLVMType(), 0u32) }
            } else {
                cgType.GetLLVMType()
            }
            let allocaInst = CreateEntryAlloca(allocatedType, name: name)
            if (let Some(requestedAlign) <- cgType.GetAlign()) {
                let abiAlign = Int64(cgMod.GetABITypeAlignment(allocatedType))
                if (requestedAlign > abiAlign) {
                    unsafe { LLVMSetAlignment(allocaInst, UInt32(requestedAlign)) }
                }
            }
            let options = cgMod.GetCGContext().GetCompileOptions()
            let isOptionLikeNonRef = cgType.IsOptionLikeNonRef()
            let isAllAssociatedValuesAreNonRef = cgType.IsAllAssociatedValuesAreNonRef()
            if ((unsafe { LLVMGetTypeKind(allocatedType) } == BUILDER_LLVM_STRUCT_TYPE_KIND && options.enableCompileDebug &&
                options.optimizationLevel == OptimizationLevel.O0) || (options.cjdbMode && isOptionLikeNonRef)) {
                CreateMemsetStructWith0(allocaInst)
            }
            let target = GetCGContext().GetCompileOptions().target
            if (target.arch == ArchType.ARM32 && target.env == EnvironmentType.ANDROID &&
                isAllAssociatedValuesAreNonRef) {
                unsafe { LLVMSetAlignment(allocaInst, MIN_ANDROID_ARM32_ENUM_ALIGN) }
            }
            return allocaInst
        }

        if (cgType.kind == TypeKind.TYPE_GENERIC) {
            let refType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
            return CreateEntryAlloca(refType, name: name)
        }

        let typeInfoValue = CreateTypeInfo(cgType.GetOriginal())
        let size = GetLayoutSize32(cgType.GetOriginal(), cgType)
        var allocaInst = LLVMNullValue()
        try (debugLocGuard = TemporarilySetDebugLocInThisScope(this, LLVMNullMetadata())) {
            allocaInst = CallAllocaGenericWithTypeInfoAndSize(cgType.GetOriginal(), typeInfoValue, size)
        }
        return allocaInst
    }

    // Alignment belongs to the address, not its pointee type. In particular a
    // packed field keeps its parent's guarantee across GEPs and pointer casts.
    // Reconstruct from the IR so facts survive different expression builders.
    private func AlignmentAtOffset(alignment: UInt32, offset: UInt64): UInt32 {
        var result = alignment
        while (result > 1u32 && offset % UInt64(result) != 0u64) {
            result /= 2u32
        }
        return result
    }

    public func GetAddressAlignment(address: LLVMValueRef): UInt32 {
        let isAlloca = !unsafe { LLVMIsAAllocaInst(address) }.isNull()
        if (isAlloca || !unsafe { LLVMIsAGlobalVariable(address) }.isNull()) {
            let explicitAlign = unsafe { LLVMGetAlignment(address) }
            if (explicitAlign != 0u32) { return explicitAlign }
            let storageType = if (isAlloca) { unsafe { LLVMGetAllocatedType(address) } }
                else { unsafe { LLVMGlobalGetValueType(address) } }
            return cgMod.GetABITypeAlignment(storageType)
        }
        if (!unsafe { LLVMIsABitCastInst(address) }.isNull() ||
            !unsafe { LLVMIsAAddrSpaceCastInst(address) }.isNull()) {
            return GetAddressAlignment(unsafe { LLVMGetOperand(address, 0u32) })
        }
        if (!unsafe { LLVMIsAGetElementPtrInst(address) }.isNull()) {
            let base = unsafe { LLVMGetOperand(address, 0u32) }
            var alignment = GetAddressAlignment(base)
            if (alignment == 1u32) { return alignment }
            var element = unsafe { LLVMGetGEPSourceElementType(address) }
            let count = UInt32(unsafe { LLVMGetNumOperands(address) })
            var index = 1u32
            while (index < count) {
                let operand = unsafe { LLVMGetOperand(address, index) }
                let constant = unsafe { LLVMSelfhostIsConstantInt(operand) } != 0
                if (index > 1u32 && unsafe { LLVMGetTypeKind(element) } == BUILDER_LLVM_STRUCT_TYPE_KIND) {
                    CJC_ASSERT(constant)
                    let field = UInt32(unsafe { LLVMConstIntGetZExtValue(operand) })
                    alignment = AlignmentAtOffset(alignment, cgMod.GetOffsetOfElement(element, field))
                    element = unsafe { LLVMStructGetTypeAtIndex(element, field) }
                } else {
                    if (index > 1u32) {
                        let kind = unsafe { LLVMGetTypeKind(element) }
                        CJC_ASSERT(kind == BUILDER_LLVM_ARRAY_TYPE_KIND || kind == BUILDER_LLVM_VECTOR_TYPE_KIND ||
                            kind == BUILDER_LLVM_SCALABLE_VECTOR_TYPE_KIND)
                        element = unsafe { LLVMGetElementType(element) }
                    }
                    let stride = cgMod.GetTypeSize(element)
                    // Only the low alignment bits matter; avoid overflow for
                    // negative indices represented as unsigned LLVM constants.
                    let factor = if (constant) {
                        unsafe { LLVMConstIntGetZExtValue(operand) } % UInt64(alignment)
                    } else { 1u64 }
                    alignment = AlignmentAtOffset(alignment, (stride % UInt64(alignment)) * factor)
                }
                index++
            }
            return alignment
        }
        if (!unsafe { LLVMIsAArgument(address) }.isNull()) {
            let fn = unsafe { LLVMGetParamParent(address) }
            if (!fn.isNull()) {
                var param = unsafe { LLVMGetFirstParam(fn) }
                var paramIdx: UInt32 = 0u32
                while (!param.isNull()) {
                    if (param.toUIntNative() == address.toUIntNative()) {
                        let attr = GetAttributeAtIndex(fn, paramIdx + 1u32, "align")
                        if (!attr.isNull()) {
                            let value = unsafe { LLVMGetEnumAttributeValue(attr) }
                            if (value > 1u64) { return UInt32(value) }
                        }
                        break
                    }
                    param = unsafe { LLVMGetNextParam(param) }
                    paramIdx++
                }
            }
            return 1u32
        }
        if (!GetCGContext().GetCompileOptions().target.IsWasm() &&
            !GetCGContext().GetCompileOptions().target.Is32BitPointer() &&
            (GetPointerAddressSpace(address) ?? 0u32) == 1u32) {
            if (IsManagedAS1RefLoadInst(address)) {
                return UInt32(RuntimeLayout.ObjectHeaderSize)
            }
            if (!unsafe { LLVMIsACallInst(address) }.isNull()) {
                let calleeName = DirectCalleeName(address)
                if (calleeName == "llvm.cj.gcread.ref" || calleeName == "llvm.cj.gcread.static.ref" ||
                    calleeName == "llvm.cj.gcread.weakref" || calleeName == "llvm.cj.malloc.object" ||
                    calleeName == "llvm.cj.malloc.local.object" || calleeName == "llvm.cj.malloc.array" ||
                    calleeName == "llvm.cj.malloc.local.array" || calleeName == "llvm.cj.malloc.array.generic" ||
                    calleeName == "llvm.cj.malloc.local.array.generic") {
                    return UInt32(RuntimeLayout.ObjectHeaderSize)
                }
            }
        }
        // A raw pointer, join, or constant expression has no proven alignment.
        // Do not promote its guarantee from a cast's destination type.
        return 1u32
    }

    internal func SetMemoryAlignment(instruction: LLVMValueRef, address: LLVMValueRef): Unit {
        unsafe { LLVMSetAlignment(instruction, GetAddressAlignment(address)) }
    }

    // Colour ABI: AS1 dest may still carry colour bits (Walker.WalkNode store of
    // visitedByWalkerID: lea 0x8(%r14); mov %ecx,0x84(%rax) with no peel — REPORT-
    // walkernode2). Symmetric to CreateLoad's addr at :1118 /
    // a0fa6500. Official CreateStore is plain (CJNativeIRBuilder.cpp) — correct only
    // while heap refs stay uncoloured. Helper = UncolorIfGCPtr :1386 (AddressMask
    // same as CJBarrierLowering::uncolorIfGCPtr).
    public func CreateStore(value: LLVMValueRef, addr: LLVMValueRef, isVolatile!: Bool = false): LLVMValueRef {
        let store = unsafe { LLVMBuildStore(builder.raw, value, addr) }
        SetMemoryAlignment(store, addr)
        if (isVolatile) {
            unsafe { LLVMSetVolatile(store, 1) }
        }
        return store
    }

    public func CreateStore(value: LLVMValueRef, dest: CGValue): LLVMValueRef {
        return CreateStore(value, dest.GetRawValue())
    }

    public func CreateStore(value: CGValue, dest: CGValue): LLVMValueRef {
        return CreateTypedStoreForAddress(this, value, dest)
    }

    public func CreateStore(value: LLVMValueRef, dest: LLVMValueRef, elementType: ArenaTypeRef): LLVMValueRef {
        let refType = GetCGContext().declarations.GetRefTy(elementType)
        let refCGType = cgMod.GetArenaCGType(refType)
        return CreateStore(CGValue(value, refCGType), CGValue(dest, refCGType))
    }

    public func CreateStore(value: CGValue, dest: CGValue, elementType: ArenaTypeRef): LLVMValueRef {
        return CreateTypedStoreForAddress(this, value, dest, boxType: Some(elementType))
    }

    public func IsGlobalVariableBasePtr(value: LLVMValueRef): Bool {
        return !unsafe { LLVMIsAGlobalVariable(LLVMSelfhostStripInBoundsOffsets(value)) }.isNull()
    }

    public func TryCreateGenericStore(value: CGValue, dest: CGValue, boxType!: Option<ArenaTypeRef> = None,
        strength!: GCWriteStrength = GCWriteStrength.UNKNOWN, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): Option<LLVMValueRef> {
        let valueCGType = value.GetCGType() ?? return None
        let destCGType = dest.GetCGType() ?? return None
        let destElementCGType = destCGType.GetPointeeCGType() ?? return None
        if (!(valueCGType.kind == TypeKind.TYPE_GENERIC && valueCGType.GetSize().isNone() &&
            destElementCGType.kind == TypeKind.TYPE_GENERIC && destElementCGType.GetSize().isNone())) {
            return None
        }

        let rawValue = value.GetRawValue()
        let rawDest = dest.GetRawValue()
        if (GetTrackedBasePtr(rawDest).isSome()) {
            return None
        }
        let destTy = destElementCGType.GetOriginal()
        let typeInfoTy = boxType ?? destTy
        let typeInfo = CreateTypeInfo(typeInfoTy)
        let managedBase = GetTrackedManagedBase(rawDest)
        let i8PtrTy1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
        let rawDestType = unsafe { LLVMTypeOf(rawDest) }
        let rawDestAddrSpace = if (!rawDestType.isNull() && unsafe { LLVMGetTypeKind(rawDestType) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
            unsafe { LLVMGetPointerAddressSpace(rawDestType) }
        } else {
            0u32
        }
        let genericDest = CreateBitCast(rawDest, unsafe { LLVMPointerType(i8PtrTy1, rawDestAddrSpace) },
            name: "generic.store.dest")
        let genericSize = if (managedBase.isSome()) { GetSize32(typeInfoTy, valueCGType) } else { LLVMNullValue() }
        let blockNames = ArrayList<String>()
        blockNames.add("handle_store_ref")
        blockNames.add("handle_store_non_ref")
        blockNames.add("store_exit")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 3) {
            return Some(LLVMNullValue())
        }
        let baseTypeInfoTy = typeInfoTy.StripAllRefs()
        if (baseTypeInfoTy.IsGeneric()) {
            CreateCondBr(CreateTypeInfoIsReferenceCall(typeInfoTy), blocks[0], blocks[1])
        } else if (cgMod.GetArenaCGType(baseTypeInfoTy).IsReference()) {
            CreateBr(blocks[0])
        } else {
            CreateBr(blocks[1])
        }

        SetInsertPoint(blocks[0])
        if (let Some(baseObject) <- managedBase) {
            CallGCWrite(rawValue, baseObject, rawDest, strength, writeKind: writeKind)
        } else {
            CreateStore(rawValue, genericDest)
        }
        CreateBr(blocks[2])

        SetInsertPoint(blocks[1])
        if (let Some(baseObject) <- managedBase) {
            CallGCWriteGeneric(baseObject, rawDest, rawValue, genericSize, writeKind: writeKind)
        } else {
            let destStorage = if (dest.IsSRetArg() && IsLLVMArgument(rawDest)) {
                CreateLoad(destElementCGType.GetLLVMType(), rawDest, name: "generic.store.sret")
            } else {
                let tmp = CallAllocaGenericWithTypeInfo(typeInfoTy, typeInfo)
                CreateStore(tmp, genericDest)
                tmp
            }
            CallAssignGeneric(destStorage, rawValue, typeInfo, isLocal: typeInfoTy.IsLocalRegion())
        }
        CreateBr(blocks[2])

        SetInsertPoint(blocks[2])
        return Some(LLVMNullValue())
    }

    public func StoreGenericMemberValue(baseObject: LLVMValueRef, dest: LLVMValueRef, value: CGValue,
        baseTy: ArenaTypeRef, fieldTy: Option<ArenaTypeRef>): LLVMValueRef {
        let valueCGType = value.GetCGType() ?? return LLVMNullValue()
        let valueTy = valueCGType.GetOriginal().StripAllRefs()
        let rawValue = value.GetRawValue()
        let typeInfo = GetGenericFieldTypeInfo(baseTy, fieldTy) ?? CreateTypeInfo(valueTy)
        let source = if (valueCGType.GetSize().isSome() && !valueCGType.IsReference()) {
            let tmp = CallAllocaGenericWithTypeInfo(valueTy, typeInfo)
            StoreValueToObjectPayload(tmp, rawValue, valueTy)
            tmp
        } else {
            rawValue
        }
        let blockNames = ArrayList<String>()
        blockNames.add("gcwrite_ref")
        blockNames.add("gcwrite_non_ref")
        blockNames.add("gcwrite_exit")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 3) {
            return LLVMNullValue()
        }
        CreateCondBr(CreateTypeInfoIsReferenceCall(typeInfo), blocks[0], blocks[1])

        SetInsertPoint(blocks[0])
        CallGCWrite(source, baseObject, dest, GCWriteStrength.UNKNOWN)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[1])
        CallGCWriteGeneric(baseObject, dest, source, GetSize32(valueTy, valueCGType))
        CreateBr(blocks[2])

        SetInsertPoint(blocks[2])
        return LLVMNullValue()
    }

    public func LoadGenericFieldValue(baseObject: LLVMValueRef, source: LLVMValueRef, elementType: ArenaCGType,
        baseTy: ArenaTypeRef, fieldTy: Option<ArenaTypeRef>): LLVMValueRef {
        let valueTy = elementType.GetOriginal().StripAllRefs()
        let typeInfo = GetGenericFieldTypeInfo(baseTy, fieldTy) ?? CreateTypeInfo(valueTy)
        let blockNames = ArrayList<String>()
        blockNames.add("handle_load_ref")
        blockNames.add("handle_load_non_ref")
        blockNames.add("load_exit")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 3) {
            return LLVMNullValue()
        }
        CreateCondBr(CreateTypeInfoIsReferenceCall(typeInfo), blocks[0], blocks[1])

        SetInsertPoint(blocks[0])
        let refValue = CallGCReadRef(baseObject, source)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[1])
        let size = GetLayoutSize32ForAllocaGeneric(elementType, typeInfo)
        let baseIsLocal = baseTy.IsLocalRegion() || baseTy.StripAllRefs().IsLocalRegion()
        let value = CallAllocaGenericWithTypeInfoAndSize(valueTy, typeInfo, size, isLocal: baseIsLocal)
        CallGCReadGeneric(value, baseObject, source, size)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[2])
        let phi = CreatePHI(elementType.GetLLVMType(), name: "load.generic")
        let values = ArrayList<LLVMValueRef>()
        values.add(refValue)
        values.add(value)
        let incomingBlocks = ArrayList<LLVMBasicBlockRef>()
        incomingBlocks.add(blocks[0])
        incomingBlocks.add(blocks[1])
        AddIncoming(phi, values, incomingBlocks)
        return phi
    }

    private func GetGenericFieldTypeInfo(baseTy: ArenaTypeRef, fieldTy: Option<ArenaTypeRef>): Option<LLVMValueRef> {
        let genericFieldTy = (fieldTy ?? return None).StripAllRefs()
        if (!genericFieldTy.IsGeneric()) {
            return None
        }
        let customTy = (baseTy.StripAllRefs().AsCustomType()) ?? return None
        var idx: Int64 = 0
        for (arg in customTy.GetGenericArgs()) {
            if (arg.StripAllRefs().IsEqual(genericFieldTy)) {
                return Some(GetTypeInfoFromTypeInfoArgs(CreateTypeInfo(customTy), idx))
            }
            idx++
        }
        return None
    }

    private func GetFreshZeroedHeapAllocHeaderSize(value: LLVMValueRef): Option<UInt64> {
        if (value.isNull() || unsafe { LLVMIsACallInst(value) }.isNull()) {
            return None
        }
        let calleeName = DirectCalleeName(value)
        let headerSize = if (calleeName == MALLOC_OBJECT_INTRINSIC_NAME ||
            calleeName == "llvm.cj.malloc.local.object") {
            RuntimeLayout.ObjectHeaderSize
        } else if (calleeName == MALLOC_ARRAY_INTRINSIC_NAME ||
            calleeName == "llvm.cj.malloc.local.array" ||
            calleeName == MALLOC_ARRAY_GENERIC_INTRINSIC_NAME ||
            calleeName == "llvm.cj.malloc.local.array.generic") {
            RuntimeLayout.ObjectHeaderSize + RuntimeLayout.ArrayLengthSize
        } else {
            return None
        }
        let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
        if (currentBlock.isNull()) {
            return None
        }
        let allocBlock = unsafe { LLVMGetInstructionParent(value) }
        if (allocBlock.isNull() || allocBlock.toUIntNative() != currentBlock.toUIntNative()) {
            return None
        }
        let insertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
        var cursor = unsafe { LLVMGetNextInstruction(value) }
        var steps: Int64 = 0
        while (!cursor.isNull()) {
            if (!insertPoint.isNull() && cursor.toUIntNative() == insertPoint.toUIntNative()) {
                break
            }
            steps++
            if (steps > 32) {
                return None
            }
            if (unsafe { LLVMIsABitCastInst(cursor) }.isNull() &&
                unsafe { LLVMIsAAddrSpaceCastInst(cursor) }.isNull() &&
                unsafe { LLVMIsAGetElementPtrInst(cursor) }.isNull() &&
                unsafe { LLVMIsALoadInst(cursor) }.isNull()) {
                return None
            }
            cursor = unsafe { LLVMGetNextInstruction(cursor) }
        }
        return Some(headerSize)
    }

    internal func IsFreshHeapAllocPayloadPointer(pointer: LLVMValueRef): Bool {
        if (pointer.isNull()) {
            return false
        }
        var current = pointer
        // Reject negative and wrapping offsets in the target's GEP index width.
        // Otherwise a backwards GEP into the header can look like fresh payload.
        let maxOffset = if (GetPtrSize() == 4u64) { UInt64(Int32.Max) } else { UInt64(Int64.Max) }
        var totalOffset: UInt64 = 0u64
        var depth: Int64 = 0
        while (!current.isNull() && depth < 16) {
            depth++
            if (!unsafe { LLVMIsABitCastInst(current) }.isNull() ||
                !unsafe { LLVMIsAAddrSpaceCastInst(current) }.isNull()) {
                current = unsafe { LLVMGetOperand(current, 0u32) }
                continue
            }
            if (!unsafe { LLVMIsAGetElementPtrInst(current) }.isNull()) {
                let base = unsafe { LLVMGetOperand(current, 0u32) }
                var element = unsafe { LLVMGetGEPSourceElementType(current) }
                let count = UInt32(unsafe { LLVMGetNumOperands(current) })
                var index = 1u32
                while (index < count) {
                    let operand = unsafe { LLVMGetOperand(current, index) }
                    if (unsafe { LLVMSelfhostIsConstantInt(operand) } == 0) {
                        return false
                    }
                    let idxVal = unsafe { LLVMConstIntGetZExtValue(operand) }
                    // GEP sign-extends narrow indices, so a set top bit is a negative offset.
                    let idxWidth = unsafe { LLVMGetIntTypeWidth(LLVMTypeOf(operand)) }
                    if (idxWidth > 0u32 && idxWidth <= 64u32 && (idxVal >> (idxWidth - 1u32)) != 0u64) {
                        return false
                    }
                    if (index > 1u32 && unsafe { LLVMGetTypeKind(element) } == BUILDER_LLVM_STRUCT_TYPE_KIND) {
                        if (idxVal > UInt64(UInt32.Max)) {
                            return false
                        }
                        let field = UInt32(idxVal)
                        let fieldOffset = cgMod.GetOffsetOfElement(element, field)
                        if (fieldOffset > maxOffset - totalOffset) {
                            return false
                        }
                        totalOffset += fieldOffset
                        element = unsafe { LLVMStructGetTypeAtIndex(element, field) }
                    } else {
                        if (index > 1u32) {
                            let kind = unsafe { LLVMGetTypeKind(element) }
                            if (kind != BUILDER_LLVM_ARRAY_TYPE_KIND && kind != BUILDER_LLVM_VECTOR_TYPE_KIND) {
                                return false
                            }
                            element = unsafe { LLVMGetElementType(element) }
                        }
                        if (idxVal > maxOffset) {
                            return false
                        }
                        let elemSize = cgMod.GetTypeSize(element)
                        if (elemSize > 0u64 && idxVal > (maxOffset - totalOffset) / elemSize) {
                            return false
                        }
                        totalOffset += elemSize * idxVal
                    }
                    index++
                }
                current = base
                continue
            }
            if (let Some(headerSize) <- GetFreshZeroedHeapAllocHeaderSize(current)) {
                return totalOffset >= headerSize
            }
            return false
        }
        return false
    }

    public func CreateMemSet(pointer: LLVMValueRef, value: LLVMValueRef, len: LLVMValueRef,
        align!: UInt32 = 0u32): LLVMValueRef {
        let _ = align
        if (!len.isNull() && unsafe { LLVMSelfhostIsConstantInt(len) } != 0 &&
            unsafe { LLVMConstIntGetZExtValue(len) } == 0u64) {
            return LLVMNullValue()
        }
        if (!value.isNull() && unsafe { LLVMSelfhostIsNullConstant(value) } != 0 &&
            IsFreshHeapAllocPayloadPointer(pointer)) {
            return LLVMNullValue()
        }
        return unsafe { LLVMBuildMemSet(builder.raw, pointer, value, CreateZExtOrTrunc(len, GetSizetLLVMType()),
            GetAddressAlignment(pointer)) }
    }

    public func CreateMemCpy(dest: LLVMValueRef, _: UInt32, src: LLVMValueRef, _: UInt32,
        size: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildMemCpy(builder.raw, dest, GetAddressAlignment(dest),
            src, GetAddressAlignment(src), CreateZExtOrTrunc(size, GetSizetLLVMType())) }
    }

    public func CreateMemMove(dest: LLVMValueRef, _: UInt32, src: LLVMValueRef, _: UInt32,
        size: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildMemMove(builder.raw, dest, GetAddressAlignment(dest),
            src, GetAddressAlignment(src), CreateZExtOrTrunc(size, GetSizetLLVMType())) }
    }

    // A fresh Wasm box has an eight-byte header on a four-byte-pointer machine.
    // Initialize its fields from native storage, applying the ordinary strong
    // barrier to each managed reference before publishing the object.
    internal func InitializeWasmBox(ty: LLVMTypeRef, source: LLVMValueRef, box: LLVMValueRef,
        payload: LLVMValueRef): Bool {
        if (!GetCGContext().GetCompileOptions().target.IsWasm() ||
            unsafe { LLVMGetTypeKind(ty) } != BUILDER_LLVM_STRUCT_TYPE_KIND ||
            unsafe { LLVMIsOpaqueStruct(ty) } != 0 || !IsTypeContainsRef(ty) ||
            (GetPointerAddressSpace(source) ?? 1u32) != 0u32) {
            return false
        }
        CheckNoWriteBarrierRec()
        CopyAggregateTyped(ty, source, payload, owner: box)
        return true
    }

    public func CreateCJMemSetStructWith0(addr: LLVMValueRef): LLVMValueRef {
        let allocatedType = unsafe { LLVMGetAllocatedType(addr) }
        CJC_ASSERT(unsafe { LLVMGetTypeKind(allocatedType) } == BUILDER_LLVM_STRUCT_TYPE_KIND)
        let currentLocation = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, LLVMNullMetadata()) }
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let pointerType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let dest = CreateBitCast(addr, pointerType, name: "cj.memset.addr")
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(pointerType)
        let len = unsafe {
            LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(allocatedType), 0)
        }
        let align = GetAddressAlignment(dest)
        let zero = unsafe { LLVMConstInt(i8Type, 0u64, 0) }
        // llvm.cj.memset has a fixed i64 length, unlike llvm.memset.
        // CJSpecificOpt.cpp removes dead allocas initialized by cj.memset
        // before lowering the remaining calls to llvm.memset.
        let callee = GetOrInsertIntrinsicDeclaration(CJ_MEMSET_INTRINSIC_NAME, overloadedTypes)
        let memsetCall = if (callee.isNull()) {
            CreateMemSet(dest, zero, len, align: align)
        } else {
            let call = CreateCall(callee, unsafe { LLVMGlobalGetValueType(callee) },
                ArrayList<LLVMValueRef>([dest, zero, len, GetFalse()]))
            let attr = unsafe { LLVMCreateEnumAttribute(GetLLVMContext().raw, GetAttributeKind("align"), UInt64(align)) }
            unsafe { LLVMAddCallSiteAttribute(call, 1u32, attr) }
            call
        }
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, currentLocation) }
        return memsetCall
    }

    public func CreateMemsetStructWith0(addr: LLVMValueRef, allocatedType: LLVMTypeRef): LLVMValueRef {
        if (cgMod.GetTypeSize(allocatedType) == 0u64) {
            return LLVMNullValue()
        }
        let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
        CJC_ASSERT(!currentBlock.isNull())
        let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        CJC_ASSERT(!currentFunction.isNull())
        let currentLocation = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
        SetInsertPointToAllocas(currentFunction)
        let entryBlock = unsafe { LLVMGetEntryBasicBlock(currentFunction) }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(entryBlock) }
        CJC_ASSERT(!terminator.isNull())
        SetInsertPointBefore(terminator)

        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let pointerType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let dest = CreateBitCast(addr, pointerType, name: "memset.addr")
        let len = GetSizeT(cgMod.GetTypeSize(allocatedType))
        let align = cgMod.GetABITypeAlignment(allocatedType)
        let result = CreateMemSet(dest, unsafe { LLVMConstInt(i8Type, 0u64, 0) }, len, align: align)

        RestoreInsertPoint(currentBlock, currentInsertPoint)
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, currentLocation) }
        return result
    }

    // Mirrors CodeGen/CJNative/CJNativeIRBuilder.cpp:899-921 IRBuilder2::CreateMemsetStructWith0.
    public func CreateMemsetStructWith0(addr: LLVMValueRef): LLVMValueRef {
        let allocatedType = unsafe { LLVMGetAllocatedType(addr) }
        CJC_ASSERT(unsafe { LLVMGetTypeKind(allocatedType) } == BUILDER_LLVM_STRUCT_TYPE_KIND)
        return CreateMemsetStructWith0(addr, allocatedType)
    }

    public func CreateGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        return CreateIndexedGEP(elementType, pointer, indices, name, true)
    }

    public func CreateInBoundsGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        return CreateGEP(elementType, pointer, indices, name: name)
    }

    public func CreateRawGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        return CreateIndexedGEP(elementType, pointer, indices, name, false)
    }

    private func CreateIndexedGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: ArrayList<LLVMValueRef>,
        name: String, inBounds: Bool): LLVMValueRef {
        if (indices.isEmpty()) {
            return pointer
        }
        // Language indices and bounds checks can be i64 even on wasm32. Narrow
        // only at address formation, leaving the caller's operands intact.
        let addressIndices = if (GetCGContext().GetCompileOptions().target.Is32BitPointer()) {
            let native = ArrayList<LLVMValueRef>(indices.size)
            let word = GetSizetLLVMType()
            for (index in indices) { native.add(CreateSExtOrTrunc(index, word)) }
            native
        } else { indices }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let idxPtr = operands.Copy(addressIndices)
            let count = UInt32(indices.size)
            result = if (inBounds) {
                unsafe { LLVMBuildInBoundsGEP2(builder.raw, elementType, pointer, idxPtr, count, nameCString.value) }
            } else {
                unsafe { LLVMBuildGEP2(builder.raw, elementType, pointer, idxPtr, count, nameCString.value) }
            }
        }
        PropagateBasePtr(pointer, result)
        return result
    }

    public func CreateStructGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, index: UInt32,
        name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty()) {
            result = unsafe { LLVMBuildStructGEP2(builder.raw, elementType, pointer, index, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMBuildStructGEP2(builder.raw, elementType, pointer, index, nameCString.value) }
            }
        }
        PropagateBasePtr(pointer, result)
        if (GetCGContext().IsProvenHeapSlot(pointer) &&
            (GetPointerAddressSpace(pointer) ?? 0u32) == 1u32 &&
            (GetPointerAddressSpace(result) ?? 0u32) == 1u32) {
            GetCGContext().MarkProvenHeapSlot(result)
        }
        return result
    }

    // These intermediate names are useful when inspecting debug IR. Optimized
    // bitcode only needs the name supplied for the field address itself.
    private func AddressTemporaryName(prefix: String, suffix: String): String {
        return if (nameAddressTemporaries) { prefix + suffix } else { "" }
    }

    public func CreateGEP(cgVal: CGValue, idxList: ArrayList<UInt64>, name!: String = ""): CGValue {
        var ret = cgVal.GetRawValue()
        let pointerCGType = cgVal.GetCGType() ?? throw IllegalArgumentException("expected CGValue with ArenaCGType")
        var eleType = pointerCGType.GetPointeeCGType() ?? throw IllegalArgumentException("expected pointer ArenaCGType")
        var basePtr = GetTrackedBasePtr(ret)
        var hasSkippedTypeInfo = basePtr.isSome() && !eleType.IsReference()
        // A generic tuple loaded from an sret slot tracks itself as owner.
        // Unlike a derived field address, it still points at the object header.
        if (let Some(owner) <- basePtr && owner.toUIntNative() == ret.toUIntNative() &&
            eleType.kind == TypeKind.TYPE_TUPLE && eleType.GetSize().isNone() &&
            (GetPointerAddressSpace(ret) ?? 0u32) == 1u32) {
            hasSkippedTypeInfo = false
        }
        var provenHeapSlot = GetCGContext().IsProvenHeapSlot(ret) &&
            (GetPointerAddressSpace(ret) ?? 0u32) == 1u32
        let retType = unsafe { LLVMTypeOf(ret) }
        if (basePtr.isNone() && eleType.GetSize().isNone() && !retType.isNull() &&
            unsafe { LLVMGetTypeKind(retType) } == BUILDER_LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetPointerAddressSpace(retType) } == 1u32) {
            basePtr = Some(ret)
        }
        for (idx in idxList) {
            if (eleType.IsReference() || eleType.IsOptionLikeRef()) {
                basePtr = Some(ret)
            }
            let stepEleIsStaticHeap = IsStaticHeapClassOrRawArrayType(eleType.GetOriginal()) &&
                IsProvenManagedHeapBase(ret)
            var stepSkippedHeader = false
            let offsetForAutoEnv = if (IsAutoEnvType(eleType.GetOriginal())) { 2u64 } else { 0u64 }
            if (chirExpr.isSome() && eleType.GetSize().isNone()) {
                let typeInfo = CreateTypeInfo(eleType.GetOriginal())
                let preOffset = if (eleType.kind == TypeKind.TYPE_RAWARRAY) { RuntimeLayout.ArrayLengthSize } else { 0u64 }
                var offset = CallGetFieldOffset(typeInfo, idx + offsetForAutoEnv, preOffset)
                var skipPayloadOffset = false
                if (let Some(currentFunction) <- cgFunction) {
                    let rawFunction = currentFunction.GetRawFunction()
                    if (HasAttributeAtIndex(rawFunction, UInt32.Max, HAS_WITH_TI_WRAPPER_ATTR) ||
                        HasAttributeAtIndex(rawFunction, UInt32.Max, THIS_PARAM_HAS_BP)) {
                        if (let Some(expr) <- chirExpr && expr.state.Root().paramLen > 0) {
                            if (let Some(receiver) <- cgMod.GetMappedValue(expr.state.ParameterAt(0))) {
                                let raw = receiver.GetRawValue()
                                skipPayloadOffset = !raw.isNull() && raw.toUIntNative() == ret.toUIntNative()
                            }
                        }
                    }
                }
                if (skipPayloadOffset) {
                    // CJNativeIRBuilder.cpp:1256: headerless this consumes the one-header budget.
                    hasSkippedTypeInfo = true
                    stepSkippedHeader = true
                } else if (!hasSkippedTypeInfo) {
                    let payloadOffset = unsafe {
                        LLVMConstInt(LLVMTypeOf(offset), GetPayloadOffset(), 0)
                    }
                    offset = CreateBinary(ExprKind.ADD, offset, payloadOffset)
                    hasSkippedTypeInfo = true
                }
                let indices = ArrayList<LLVMValueRef>()
                indices.add(offset)
                ret = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, ret, indices,
                    name: name)
            } else if (eleType.kind == TypeKind.TYPE_CLASS) {
                ret = GetPayloadFromObject(ret)
                let layoutType = eleType.GetLayoutType()
                ret = CreateBitCast(ret, unsafe { LLVMPointerType(layoutType, 1u32) }, name: AddressTemporaryName(name, ".payload"))
                ret = CreateStructGEP(layoutType, ret, UInt32(idx + offsetForAutoEnv), name: name)
            } else if (eleType.kind == TypeKind.TYPE_RAWARRAY) {
                let rawArrayTy = (eleType.GetOriginal().AsRawArrayType()) ??
                    throw IllegalArgumentException("expected raw array type")
                ret = GetArrayElementAddr(rawArrayTy, ret, GetInt64(Int64(idx)), false)
            } else {
                let retRawType = unsafe { LLVMTypeOf(ret) }
                let retAddrspace = if (!retRawType.isNull() &&
                    unsafe { LLVMGetTypeKind(retRawType) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
                    unsafe { LLVMGetPointerAddressSpace(retRawType) }
                } else {
                    0u32
                }
                ret = CreateBitCast(ret, unsafe { LLVMPointerType(eleType.GetLLVMType(), retAddrspace) },
                    name: AddressTemporaryName(name, ".base"))
                let physical = eleType.layout.PhysicalFieldIndex(UInt32(idx))
                ret = CreateStructGEP(eleType.GetLLVMType(), ret, physical, name: name)
            }
            if (stepEleIsStaticHeap && !stepSkippedHeader) {
                provenHeapSlot = true
            }
            if (eleType.kind == TypeKind.TYPE_RAWARRAY) {
                eleType = eleType.GetPointeeCGType() ??
                    throw IllegalArgumentException("expected array element ArenaCGType")
            } else {
                eleType = eleType.GetContainedTypeAt(idx + offsetForAutoEnv)
                if (eleType.kind != TypeKind.TYPE_GENERIC) {
                    let retRawType = unsafe { LLVMTypeOf(ret) }
                    let retAddrspace = if (!retRawType.isNull() &&
                        unsafe { LLVMGetTypeKind(retRawType) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
                        unsafe { LLVMGetPointerAddressSpace(retRawType) }
                    } else {
                        0u32
                    }
                    ret = CreateBitCast(ret, unsafe { LLVMPointerType(eleType.GetLLVMType(), retAddrspace) },
                        name: AddressTemporaryName(name, ".cast"))
                }
            }
            if (let Some(trackedBase) <- basePtr) {
                TrackBasePtr(ret, trackedBase)
            }
        }
        if (provenHeapSlot && (GetPointerAddressSpace(ret) ?? 0u32) == 1u32) {
            if (let Some(trackedBase) <- GetTrackedManagedBase(ret)) {
                if (IsProvenManagedHeapBase(trackedBase)) {
                    GetCGContext().MarkProvenHeapSlot(ret)
                }
            }
        }
        let refTy = GetCGContext().declarations.GetRefTy(eleType.GetOriginal())
        return CGValue(ret, cgMod.GetArenaCGType(refTy))
    }

    public func GetPayloadFromObject(objectValue: LLVMValueRef, inBounds!: Bool = false): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let objectSlotType = unsafe { LLVMPointerType(i8PtrType, 1u32) }
        // C++: CJNativeIRBuilder.cpp:2199-2204 GetPayloadFromObject; object header is always
        // ObjectHeaderSize (8 bytes), so payload is 2 pointer slots on 32-bit targets and 1 on 64-bit.
        let objectSlot = CreateBitCast(objectValue, objectSlotType, name: AddressTemporaryName("", "obj.payload.slot"))
        CJC_ASSERT(RuntimeLayout.ObjectHeaderSize % GetPtrSize() == 0u64)
        let headerSlots = RuntimeLayout.ObjectHeaderSize / GetPtrSize()
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), headerSlots, 0) })
        let payload = CreateIndexedGEP(i8PtrType, objectSlot, indices, AddressTemporaryName("", "obj.payload"), inBounds)
        TrackBasePtr(payload, objectValue)
        return payload
    }

    public func CreateConstGEP1_32(elementType: LLVMTypeRef, pointer: LLVMValueRef, index: UInt32,
        name!: String = ""): LLVMValueRef {
        return CreateGEP(elementType, pointer,
            ArrayList<LLVMValueRef>([unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw),
                UInt64(index), 0) }]), name: name)
    }

    public func AllocateArray(rawArrayTy: ArenaTypeRef, length: LLVMValueRef): LLVMValueRef {
        // C++: CodeGen/CJNative/CJNativeIRBuilder.cpp:1168-1185 IRBuilder2::AllocateArray.
        let rawTypeInfo = CreateTypeInfo(rawArrayTy)
        let rawTypeInfoArg = CreateBitCast(rawTypeInfo,
            unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }, name: "rawarray.ti")
        let lengthArg = CastIntegerToInt64(length)
        let isArrayElementGeneric = cgMod.GetArenaCGType(rawArrayTy.GetElementType()).IsDynamicGI()
        let args = ArrayList<LLVMValueRef>()
        args.add(rawTypeInfoArg)
        args.add(lengthArg)
        let intrinsicName = if (isArrayElementGeneric) {
            if (rawArrayTy.IsLocalRegion()) { "llvm.cj.malloc.local.array.generic" } else { MALLOC_ARRAY_GENERIC_INTRINSIC_NAME }
        } else {
            args.add(GetSize_64(rawArrayTy.GetElementType()))
            if (rawArrayTy.IsLocalRegion()) { "llvm.cj.malloc.local.array" } else { MALLOC_ARRAY_INTRINSIC_NAME }
        }
        CheckNoHeapAlloc(intrinsicName)
        let arrayValue = CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args, name: "rawarray")
        if (arrayValue.isNull()) {
            return LLVMNullValue()
        }
        AddRetAttr(arrayValue, "noalias")
        return arrayValue
    }

    public func CallClassIntrinsicAlloc(classTy: ArenaTypeRef): LLVMValueRef {
        return CallClassIntrinsicAlloc(classTy, classTy.IsLocalRegion())
    }

    internal func CallClassIntrinsicAlloc(classTy: ArenaTypeRef, isLocal: Bool): LLVMValueRef {
        let objectValue = CallClassIntrinsicAlloc(ArrayList<LLVMValueRef>([CreateTypeInfo(classTy),
            GetLayoutSize_32(classTy)]), isLocal: isLocal)
        if (!objectValue.isNull()) {
            if (classTy.IsClass()) {
                AddClassMallocMetadata(objectValue, classTy)
            }
            if (IsSizeTrustedInCompileUnit(cgMod, classTy)) {
                LLVMSetInstructionMetadata(GetLLVMContext(), objectValue, "TrustedSize",
                    GetCGContext().GetEmptyMDTuple())
            }
        }
        return objectValue
    }

    public func CallClassIntrinsicAlloc(parameters: ArrayList<LLVMValueRef>, isLocal!: Bool = false): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType, name: "class.ti"))
        args.add(parameters[1])
        let intrinsicName = if (isLocal) { "llvm.cj.malloc.local.object" } else { MALLOC_OBJECT_INTRINSIC_NAME }
        CheckNoHeapAlloc(intrinsicName)
        let objectValue = CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args,
            name: "class.alloc")
        if (!objectValue.isNull()) {
            AddRetAttr(objectValue, "noalias")
        }
        return objectValue
    }

    public func CallRegisterFinalizer(receiver: LLVMValueRef): LLVMValueRef {
        let typeInfo = GetTypeInfoFromObject(receiver)
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let flagIndex = UInt32(TypeInfoLayout.flagIndex)
        let flagAddress = CreateStructGEP(typeInfoType, typeInfo, flagIndex, name: "finalizer.flags.addr")
        let flagType = unsafe { LLVMStructGetTypeAtIndex(typeInfoType, flagIndex) }
        let flags = CreateLoad(flagType, flagAddress, name: "finalizer.flags")
        let mask = unsafe { LLVMConstInt(flagType, 2u64, 0) }
        let needsRegistration = CreateICmp(LLVMIntPredicate.NE, CreateAnd(flags, mask),
            unsafe { LLVMConstNull(flagType) }, name: "finalizer.required")
        let originalBlock = GetInsertBlock()
        let registerBlock = CreateAndInsertBasicBlock("finalizer.register")
        let returnBlock = CreateAndInsertBasicBlock("finalizer.return")
        CreateCondBr(needsRegistration, registerBlock, returnBlock)
        SetInsertPoint(registerBlock)
        let refType = ArenaCGType.GetRefType(GetLLVMContext())
        let functionType = MakeFunctionType(refType, ArrayList<LLVMTypeRef>([refType]))
        let callee = GetOrCreateIntrinsicFunction("CJ_MCC_OnFinalizerCreated", functionType,
            refType, false, ArrayList<String>(["cj-runtime"]))
        let registered = CreateCallOrInvoke(callee,
            ArrayList<LLVMValueRef>([CreateBitCast(receiver, refType)]))
        // An invoke creates a new normal continuation. The exceptional edge has
        // no returned receiver and must not be an incoming edge of this PHI.
        let registeredBlock = GetInsertBlock()
        CreateBr(returnBlock)
        SetInsertPoint(returnBlock)
        let updated = CreatePHI(refType, name: "finalizer.receiver")
        AddIncoming(updated, ArrayList<LLVMValueRef>([receiver, registered]),
            ArrayList<LLVMBasicBlockRef>([originalBlock, registeredBlock]))
        return updated
    }

    private func AddClassMallocMetadata(objectValue: LLVMValueRef, classTy: ArenaTypeRef): Unit {
        let classType = classTy
        CJC_ASSERT(!classTy.IsAutoEnvBase())
        let classDef = classType.GetClassDef()
        let mallocType = ArrayList<LLVMMetadataRef>()
        if (classDef.GetFinalizer().isSome()) {
            mallocType.add(LLVMCreateMDString(GetLLVMContext(), "HasFinalizer"))
        }
        if (IsCoreFutureClass(classDef) || IsSyncRelatedClass(classDef) || IsWeakRefClass(classDef)) {
            let name = match (classDef.GetSrcCodeIdentifier()) {
                case "ReferenceMutex" => "Mutex"
                case "ReferenceMonitor" => "Monitor"
                case other => other
            }
            mallocType.add(LLVMCreateMDString(GetLLVMContext(), name))
        }
        if (!mallocType.isEmpty()) {
            LLVMSetInstructionMetadata(GetLLVMContext(), objectValue, "MallocType",
                LLVMCreateMDTuple(GetLLVMContext(), mallocType))
        }
    }

    public func CallValueIntrinsicAlloc(sourceTy: ArenaTypeRef, targetTy: ArenaTypeRef): LLVMValueRef {
        let valueTy = sourceTy.StripAllRefs()
        let valueCGType = cgMod.GetArenaCGType(valueTy)
        let typeInfo = if (valueCGType.IsDynamicGI()) {
            CreateTypeInfo(valueTy)
        } else {
            valueCGType.GetTypeInfo()
        }
        let typeInfoArg = CreateBitCast(typeInfo, unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw),
            0u32) }, name: "generic.ti")
        let args = ArrayList<LLVMValueRef>()
        args.add(typeInfoArg)
        args.add(GetLayoutSize32(valueTy, valueCGType))
        let intrinsicName = if (targetTy.StripAllRefs().IsLocalRegion()) {
            "llvm.cj.malloc.local.object"
        } else {
            MALLOC_OBJECT_INTRINSIC_NAME
        }
        CheckNoHeapAlloc(intrinsicName)
        let objectValue = CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args,
            name: "generic.alloc")
        if (!objectValue.isNull()) {
            AddRetAttr(objectValue, "noalias")
        }
        return objectValue
    }

    public func StoreValueToObjectPayload(objectValue: LLVMValueRef, sourceValue: LLVMValueRef, sourceTy: ArenaTypeRef,
        writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): Unit {
        let valueTy = sourceTy.StripAllRefs()
        if (valueTy.IsUnit()) {
            return
        }
        let valueCGType = cgMod.GetArenaCGType(valueTy)
        // Fresh TLAB heap allocations already have zeroed payloads. Skip storing
        // a compile-time zero/null value directly into a freshly allocated box.
        let srcRawTy = if (sourceValue.isNull()) { LLVMNullType() } else { unsafe { LLVMTypeOf(sourceValue) } }
        let isByAddrAggregateSource = (valueCGType.IsStructType() || valueCGType.IsVArrayType()) &&
            !srcRawTy.isNull() && unsafe { LLVMGetTypeKind(srcRawTy) } == BUILDER_LLVM_POINTER_TYPE_KIND
        if (!isByAddrAggregateSource && !ShouldLoadGenericAggregateBoxSource(sourceValue, valueTy, valueCGType) &&
            !sourceValue.isNull() && unsafe { LLVMSelfhostIsNullConstant(sourceValue) } != 0 &&
            GetFreshZeroedHeapAllocHeaderSize(objectValue).isSome()) {
            return
        }
        let payload = GetPayloadFromObject(objectValue)
        let payloadType = unsafe { LLVMPointerType(valueCGType.GetLLVMType(), 1u32) }
        let typedPayload = CreateBitCast(payload, payloadType, name: "generic.payload")
        if ((valueCGType.IsStructType() || valueCGType.IsVArrayType()) &&
            IsTypeContainsRef(valueCGType.GetLLVMType())) {
            let size = GetSizeT(cgMod.GetTypeSize(valueCGType.GetLLVMType()))
            CallGCWriteAgg(valueCGType.GetLayoutType(),
                ArrayList<LLVMValueRef>([objectValue, typedPayload, sourceValue, size]),
                untrustedRef: Some(IsUntrustedRefCHIRType(valueTy)), writeKind: writeKind)
            return
        }
        let storedValue = if (ShouldLoadGenericAggregateBoxSource(sourceValue, valueTy, valueCGType)) {
            CreateLoad(valueCGType.GetLLVMType(), sourceValue, name: "generic.payload.value")
        } else {
            sourceValue
        }
        if (valueCGType.IsReference() || valueCGType.IsOptionLikeRef()) {
            CallGCWrite(storedValue, objectValue, typedPayload, GCWriteStrength.STRONG, writeKind: writeKind)
            return
        }
        if ((valueTy.IsStruct() || valueTy.IsTuple() || valueCGType.IsOptionLikeStructNiche()) &&
            IsTypeContainsRef(valueCGType.GetLLVMType())) {
            let storedValueType = unsafe { LLVMTypeOf(storedValue) }
            let sourcePtr = if (!storedValueType.isNull() && unsafe { LLVMGetTypeKind(storedValueType) } == 12) {
                storedValue
            } else {
                let tmp = CreateEntryAlloca(valueCGType, name: "generic.tuple")
                StoreAggregateArgToSlot(storedValue, tmp)
                tmp
            }
            let size = GetSizeT(cgMod.GetTypeSize(valueCGType.GetLLVMType()))
            CallGCWriteAgg(valueCGType.GetLayoutType(),
                ArrayList<LLVMValueRef>([objectValue, typedPayload, sourcePtr, size]),
                untrustedRef: Some(IsUntrustedRefCHIRType(valueTy)), writeKind: writeKind)
            return
        }
        let addrType = cgMod.GetArenaCGType(GetCGContext().declarations.GetRefTy(valueTy),
            addrSpace: 1u32)
        CreateStore(CGValue(storedValue, valueCGType), CGValue(typedPayload, addrType))
    }

    private func ShouldLoadGenericAggregateBoxSource(sourceValue: LLVMValueRef, valueTy: ArenaTypeRef, valueCGType: ArenaCGType): Bool {
        if (!(valueTy.IsStruct() || valueTy.IsTuple() || valueTy.IsEnum() || valueTy.IsVArray() || valueTy.IsUnit())) {
            return false
        }
        if (valueCGType.IsOptionLikeRef()) { return false }
        if (valueCGType.GetSize().isNone()) {
            return false
        }
        let rawTy = unsafe { LLVMTypeOf(sourceValue) }
        return !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 12
    }
}
