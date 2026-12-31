package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{CJC_ASSERT, InternalError}

private let ASSIGN_GENERIC_INTRINSIC_NAME: String = "llvm.cj.assign.generic"
private let GCREAD_GENERIC_INTRINSIC_NAME: String = "llvm.cj.gcread.generic"
private let GCWRITE_GENERIC_INTRINSIC_NAME: String = "llvm.cj.gcwrite.generic"
private let GCWRITE_GENERIC_PAYLOAD_INTRINSIC_NAME: String = "llvm.cj.gcwrite.generic.payload"
private let GCWRITE_REF_INTRINSIC_NAME: String = "llvm.cj.gcwrite.ref"
private let GCREAD_WEAK_REF_INTRINSIC_NAME: String = "llvm.cj.gcread.weakref"
private let GCREAD_STATIC_REF_INTRINSIC_NAME: String = "llvm.cj.gcread.static.ref"
private let GCWRITE_STATIC_REF_INTRINSIC_NAME: String = "llvm.cj.gcwrite.static.ref"

extend IRBuilder2 {
    internal func IsLLVMArgument(value: LLVMValueRef): Bool {
        return !value.isNull() && !unsafe { LLVMIsAArgument(value) }.isNull()
    }

    // ZGC uncolored local roots: the storage owner determines the load kind.
    // A field of an sret/local aggregate is still stack storage after GEP/casts.
    public func IsPlainLocalReferenceAddress(address: LLVMValueRef): Bool {
        var base = address
        while (!base.isNull()) {
            if (!unsafe { LLVMIsAAllocaInst(base) }.isNull()) {
                return true
            }
            // By-reference value arguments are native ABI storage, including
            // String/Array records passed by pointer. Their oop fields are plain.
            if (!unsafe { LLVMIsAArgument(base) }.isNull() &&
                unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(base)) } == 0u32) {
                return true
            }
            if (!unsafe { LLVMIsAGetElementPtrInst(base) }.isNull() ||
                !unsafe { LLVMIsABitCastInst(base) }.isNull() ||
                !unsafe { LLVMIsAAddrSpaceCastInst(base) }.isNull()) {
                base = unsafe { LLVMGetOperand(base, 0u32) }
            } else {
                return false
            }
        }
        return false
    }

    internal func TrackBasePtr(value: LLVMValueRef, baseObject: LLVMValueRef): Unit {
        if (value.isNull()) {
            return
        }
        GetCGContext().SetBasePtr(value, baseObject)
    }

    public func GetTrackedBasePtr(value: LLVMValueRef): Option<LLVMValueRef> {
        if (value.isNull()) {
            return None
        }
        return GetCGContext().GetBasePtrOf(value)
    }

    internal func GetPointerAddressSpace(value: LLVMValueRef): Option<UInt32> {
        let valueType = unsafe { LLVMTypeOf(value) }
        if (valueType.isNull() || unsafe { LLVMGetTypeKind(valueType) } != 12) {
            return None
        }
        return Some(unsafe { LLVMGetPointerAddressSpace(valueType) })
    }

    private func DirectCallOrInvokeCalleeName(value: LLVMValueRef): String {
        if (value.isNull()) {
            return ""
        }
        if (unsafe { LLVMIsACallInst(value) }.isNull() && unsafe { LLVMIsAInvokeInst(value) }.isNull()) {
            return ""
        }
        let callee = unsafe { LLVMGetCalledValue(value) }
        if (callee.isNull() || unsafe { LLVMIsAFunction(callee) }.isNull()) {
            return ""
        }
        return LLVMCStringToString(unsafe { LLVMGetValueName(callee) }) ?? ""
    }

    // Strip same-address-space BitCast/GEP pointer offsets without ever crossing AddrSpaceCast or IntToPtr.
    private func StripSameAddrSpacePointerOffsets(value: LLVMValueRef, expectedAS: UInt32): LLVMValueRef {
        var current = value
        var steps: Int64 = 0
        while (!current.isNull() && steps < 32) {
            if ((GetPointerAddressSpace(current) ?? UInt32.Max) != expectedAS) {
                return LLVMNullValue()
            }
            if (!unsafe { LLVMIsAGlobalVariable(current) }.isNull()) {
                return current
            }
            if (!unsafe { LLVMIsABitCastInst(current) }.isNull() ||
                !unsafe { LLVMIsAGetElementPtrInst(current) }.isNull()) {
                current = unsafe { LLVMGetOperand(current, 0u32) }
                steps++
                continue
            }
            if (!unsafe { LLVMIsAConstant(current) }.isNull() && unsafe { LLVMGetNumOperands(current) } >= 1) {
                let op0 = unsafe { LLVMGetOperand(current, 0u32) }
                if (!op0.isNull() && (GetPointerAddressSpace(op0) ?? UInt32.Max) == expectedAS) {
                    let curStripped = unsafe { LLVMSelfhostStripInBoundsOffsets(current) }
                    let op0Stripped = unsafe { LLVMSelfhostStripInBoundsOffsets(op0) }
                    if (!curStripped.isNull() && curStripped.toUIntNative() == op0Stripped.toUIntNative()) {
                        current = op0
                        steps++
                        continue
                    }
                }
            }
            break
        }
        if (current.isNull() || (GetPointerAddressSpace(current) ?? UInt32.Max) != expectedAS) {
            return LLVMNullValue()
        }
        return current
    }

    // Prove that a `llvm.cj.gcread.static.ref(slotPtr)` slot originates from an actual AS0 GlobalVariable
    // (rejecting arbitrary fallback pointers from generic loads in CreateLoad).
    private func IsProvenGlobalStaticSlot(slotPtr: LLVMValueRef): Bool {
        let base = StripSameAddrSpacePointerOffsets(slotPtr, 0u32)
        return !base.isNull() && !unsafe { LLVMIsAGlobalVariable(base) }.isNull()
    }

    internal func IsManagedAS1RefLoadInst(value: LLVMValueRef): Bool {
        if (value.isNull() || unsafe { LLVMIsALoadInst(value) }.isNull()) {
            return false
        }
        if ((GetPointerAddressSpace(value) ?? 0u32) != 1u32) {
            return false
        }
        let slot = unsafe { LLVMGetOperand(value, 0u32) }
        if (slot.isNull() || (GetPointerAddressSpace(slot) ?? 0u32) != 1u32) {
            return false
        }
        if (LLVMGetInstructionMetadata(GetLLVMContext(), value, "cj.plain.slot").isSome() ||
            LLVMGetInstructionMetadata(GetLLVMContext(), value, "cj.colored.value").isSome()) {
            return false
        }
        return !IsPlainLocalReferenceAddress(slot)
    }

    private func ParamIndexOfArgument(arg: LLVMValueRef): Option<(LLVMValueRef, UInt32)> {
        if (arg.isNull() || unsafe { LLVMIsAArgument(arg) }.isNull()) {
            return None
        }
        let fn = unsafe { LLVMGetParamParent(arg) }
        if (fn.isNull()) {
            return None
        }
        var param = unsafe { LLVMGetFirstParam(fn) }
        var idx: UInt32 = 0u32
        while (!param.isNull()) {
            if (param.toUIntNative() == arg.toUIntNative()) {
                return Some((fn, idx))
            }
            param = unsafe { LLVMGetNextParam(param) }
            idx++
        }
        return None
    }

    private func KeepsIntrinsicPointerRec(value: LLVMValueRef, checkSlotThis: Bool,
        visited: HashSet<UIntNative>, remaining: Box<Int64>): Bool {
        if (value.isNull()) {
            return true
        }
        let stripped = StripSameAddrSpacePointerOffsets(value, 1u32)
        let cur = if (stripped.isNull()) { value } else { stripped }
        let key = cur.toUIntNative()
        if (!visited.add(key)) {
            return false
        }
        if (remaining.value <= 0) {
            return true // fail closed on deep CFG/pointer chains
        }
        remaining.value--

        if (!checkSlotThis) {
            if (!unsafe { LLVMIsAConstantPointerNull(cur) }.isNull()) {
                return true
            }
            if (!unsafe { LLVMIsAInstruction(cur) }.isNull() &&
                unsafe { LLVMGetInstructionOpcode(cur) } == 40) {
                return true
            }
            if (!unsafe { LLVMIsAConstantExpr(cur) }.isNull() &&
                unsafe { LLVMGetConstOpcode(cur) } == 40) {
                return true
            }
        }
        if (!unsafe { LLVMIsAAddrSpaceCastInst(cur) }.isNull() ||
            (!unsafe { LLVMIsAConstantExpr(cur) }.isNull() && unsafe { LLVMGetConstOpcode(cur) } == 60)) {
            let src = unsafe { LLVMGetOperand(cur, 0u32) }
            if ((GetPointerAddressSpace(src) ?? 0u32) != 1u32) {
                return true
            }
            return KeepsIntrinsicPointerRec(src, checkSlotThis, visited, remaining)
        }
        if (!unsafe { LLVMIsASelectInst(cur) }.isNull()) {
            return KeepsIntrinsicPointerRec(unsafe { LLVMGetOperand(cur, 1u32) }, checkSlotThis, visited, remaining) ||
                KeepsIntrinsicPointerRec(unsafe { LLVMGetOperand(cur, 2u32) }, checkSlotThis, visited, remaining)
        }
        if (!unsafe { LLVMIsAPHINode(cur) }.isNull()) {
            let count = unsafe { LLVMGetNumOperands(cur) }
            if (count <= 0) {
                return true
            }
            for (i in 0..count) {
                if (KeepsIntrinsicPointerRec(unsafe { LLVMGetOperand(cur, UInt32(i)) }, checkSlotThis, visited, remaining)) {
                    return true
                }
            }
            return false
        }
        if (let Some((fn, argNo)) <- ParamIndexOfArgument(cur)) {
            if (HasStringAttributeAtIndex(fn, UInt32.Max, STRUCT_MUT_FUNC_ATTR)) {
                let thisIndex: UInt32 = if (HasAttributeAtIndex(fn, 1u32, "sret")) { 1u32 } else { 0u32 }
                if (checkSlotThis) {
                    if (argNo == thisIndex) { return true }
                } else if (argNo == thisIndex + 1u32) {
                    return true
                }
            }
        }
        return false
    }

    // Mirror LLVM CJBarrierSplit::keepsIntrinsicBaseObj (CJBarrierSplit.cpp:326-346):
    // only record_mut ($BP companion owner / this receiver), explicit inttoptr/null
    // global-struct sentinels (including across PHI/select/addrspacecast), or non-AS1/plain
    // slots retain the baseObj-carrying barrier intrinsic. Ordinary managed heap accesses
    // emit native AS1 load/store when the linked LLVM supports StoreInst::setCJStoreStrength.
    private func KeepsIntrinsicBaseObj(baseObj: LLVMValueRef, slot: LLVMValueRef): Bool {
        if (slot.isNull() || (GetPointerAddressSpace(slot) ?? 0u32) != 1u32 ||
            IsPlainLocalReferenceAddress(slot)) {
            return true
        }
        if (baseObj.isNull()) {
            return true
        }
        if (KeepsIntrinsicPointerRec(baseObj, false, HashSet<UIntNative>(), Box<Int64>(64))) {
            return true
        }
        if (KeepsIntrinsicPointerRec(slot, true, HashSet<UIntNative>(), Box<Int64>(64))) {
            return true
        }
        return false
    }

    // Tier A: Positive, fail-closed proof that `value` is a globally escaped GC-managed heap root
    // (static global ref from a proven GlobalVariable slot, or weakref/gcread.ref where BOTH owner
    // operand 0 and the stripped field slot base of operand 1 are proven Tier A). Such references cannot
    // hold stack-promoted PEA objects (CJPartialEscapeAnalysis.cpp:594-609) or @local! objects,
    // so chaining gcread.ref through them preserves managed-heap provenance.
    private func IsProvenGlobalEscapedHeapBaseRec(value: LLVMValueRef, active: HashSet<UIntNative>,
        memo: HashMap<UIntNative, Bool>): Bool {
        if (value.isNull() || (GetPointerAddressSpace(value) ?? 0u32) != 1u32) {
            return false
        }
        let key = value.toUIntNative()
        if (let Some(cached) <- memo.get(key)) {
            return cached
        }
        if (active.size >= 32 || memo.size >= 64 || !active.add(key)) {
            return false
        }
        var proven = false
        if (!unsafe { LLVMIsAConstant(value) }.isNull() ||
            !unsafe { LLVMIsAAllocaInst(value) }.isNull() ||
            !unsafe { LLVMIsAAddrSpaceCastInst(value) }.isNull() ||
            !unsafe { LLVMIsAArgument(value) }.isNull() ||
            (!unsafe { LLVMIsAInstruction(value) }.isNull() &&
                unsafe { LLVMGetInstructionOpcode(value) } == 40)) {
            proven = false
        } else if (!unsafe { LLVMIsACallInst(value) }.isNull() || !unsafe { LLVMIsAInvokeInst(value) }.isNull()) {
            let calleeName = DirectCallOrInvokeCalleeName(value)
            if (calleeName == GCREAD_STATIC_REF_INTRINSIC_NAME) {
                proven = unsafe { LLVMGetNumOperands(value) } >= 1 &&
                    IsProvenGlobalStaticSlot(unsafe { LLVMGetOperand(value, 0u32) })
            } else if (calleeName == "llvm.cj.gcread.ref" ||
                calleeName == GCREAD_WEAK_REF_INTRINSIC_NAME) {
                if (unsafe { LLVMGetNumOperands(value) } >= 2) {
                    let ownerOp = unsafe { LLVMGetOperand(value, 0u32) }
                    let slotBase = StripSameAddrSpacePointerOffsets(unsafe { LLVMGetOperand(value, 1u32) }, 1u32)
                    proven = !slotBase.isNull() &&
                        IsProvenGlobalEscapedHeapBaseRec(ownerOp, active, memo) &&
                        IsProvenGlobalEscapedHeapBaseRec(slotBase, active, memo)
                }
            }
        } else if (IsManagedAS1RefLoadInst(value)) {
            let slotBase = StripSameAddrSpacePointerOffsets(unsafe { LLVMGetOperand(value, 0u32) }, 1u32)
            proven = !slotBase.isNull() && IsProvenGlobalEscapedHeapBaseRec(slotBase, active, memo)
        } else if (!unsafe { LLVMIsABitCastInst(value) }.isNull()) {
            proven = IsProvenGlobalEscapedHeapBaseRec(unsafe { LLVMGetOperand(value, 0u32) }, active, memo)
        } else if (!unsafe { LLVMIsASelectInst(value) }.isNull()) {
            proven = IsProvenGlobalEscapedHeapBaseRec(unsafe { LLVMGetOperand(value, 1u32) }, active, memo) &&
                IsProvenGlobalEscapedHeapBaseRec(unsafe { LLVMGetOperand(value, 2u32) }, active, memo)
        } else if (!unsafe { LLVMIsAPHINode(value) }.isNull()) {
            let count = unsafe { LLVMCountIncoming(value) }
            if (count > 0u32) {
                var allProven = true
                var idx: UInt32 = 0u32
                while (idx < count) {
                    if (!IsProvenGlobalEscapedHeapBaseRec(unsafe { LLVMGetIncomingValue(value, idx) }, active, memo)) {
                        allProven = false
                        break
                    }
                    idx++
                }
                proven = allProven
            }
        }
        active.remove(key)
        memo[key] = proven
        return proven
    }

    // Tier B: Positive, fail-closed proof that `value` addresses a GC-managed heap object for direct
    // slot metadata `!cj.heap.slot` (ZGC zBarrierSetC2.cpp:342,362; LLVM CJBarrierLowering.cpp:877,920-928;
    // CJPartialEscapeAnalysis.cpp:594-609).
    // - Function `Argument` values ALWAYS fail closed: callers may pass PEA stack-promoted closures/objects
    //   (`alloca + addrspacecast`), `@local!` allocations, or globals across the call boundary where callee
    //   `CJBarrierLowering` cannot see the caller's `AllocaInst`.
    // - Same-function `MALLOC_*` allocations are proven for direct field accesses only (if PEA later stack-promotes
    //   them in the same function, `CJBarrierLowering.cpp:925` `hasProvenNonHeapDestination` intercepts the
    //   `AllocaInst`); `gcread.ref`/`gcread.weakref`/`gcread.static.ref` delegate to Tier A (single source of truth),
    //   requiring proven global static slots and matching owner+slot provenance.
    internal func IsProvenManagedHeapBase(value: LLVMValueRef): Bool {
        let managedActive = HashSet<UIntNative>()
        let managedMemo = HashMap<UIntNative, Bool>()
        let globalActive = HashSet<UIntNative>()
        let globalMemo = HashMap<UIntNative, Bool>()
        return IsProvenManagedHeapBaseRec(value, managedActive, managedMemo, globalActive, globalMemo)
    }

    private func IsProvenManagedHeapBaseRec(value: LLVMValueRef, active: HashSet<UIntNative>,
        memo: HashMap<UIntNative, Bool>, globalActive: HashSet<UIntNative>,
        globalMemo: HashMap<UIntNative, Bool>): Bool {
        if (value.isNull() || (GetPointerAddressSpace(value) ?? 0u32) != 1u32) {
            return false
        }
        let key = value.toUIntNative()
        if (let Some(cached) <- memo.get(key)) {
            return cached
        }
        if (active.size >= 32 || memo.size >= 64 || !active.add(key)) {
            return false
        }
        var proven = false
        if (!unsafe { LLVMIsAConstant(value) }.isNull() ||
            !unsafe { LLVMIsAAllocaInst(value) }.isNull() ||
            !unsafe { LLVMIsAAddrSpaceCastInst(value) }.isNull() ||
            !unsafe { LLVMIsAArgument(value) }.isNull() ||
            (!unsafe { LLVMIsAInstruction(value) }.isNull() &&
                unsafe { LLVMGetInstructionOpcode(value) } == 40)) {
            proven = false
        } else if (!unsafe { LLVMIsACallInst(value) }.isNull() || !unsafe { LLVMIsAInvokeInst(value) }.isNull()) {
            let calleeName = DirectCallOrInvokeCalleeName(value)
            if (calleeName == MALLOC_OBJECT_INTRINSIC_NAME ||
                calleeName == MALLOC_ARRAY_INTRINSIC_NAME ||
                calleeName == MALLOC_ARRAY_GENERIC_INTRINSIC_NAME) {
                proven = true
            } else if (calleeName == GCREAD_STATIC_REF_INTRINSIC_NAME ||
                calleeName == GCREAD_WEAK_REF_INTRINSIC_NAME ||
                calleeName == "llvm.cj.gcread.ref") {
                proven = IsProvenGlobalEscapedHeapBaseRec(value, globalActive, globalMemo)
            }
        } else if (IsManagedAS1RefLoadInst(value)) {
            proven = IsProvenGlobalEscapedHeapBaseRec(value, globalActive, globalMemo)
        } else if (!unsafe { LLVMIsABitCastInst(value) }.isNull()) {
            proven = IsProvenManagedHeapBaseRec(unsafe { LLVMGetOperand(value, 0u32) }, active, memo,
                globalActive, globalMemo)
        } else if (!unsafe { LLVMIsASelectInst(value) }.isNull()) {
            proven = IsProvenManagedHeapBaseRec(unsafe { LLVMGetOperand(value, 1u32) }, active, memo,
                globalActive, globalMemo) &&
                IsProvenManagedHeapBaseRec(unsafe { LLVMGetOperand(value, 2u32) }, active, memo,
                    globalActive, globalMemo)
        } else if (!unsafe { LLVMIsAPHINode(value) }.isNull()) {
            let count = unsafe { LLVMCountIncoming(value) }
            if (count > 0u32) {
                var allProven = true
                var idx: UInt32 = 0u32
                while (idx < count) {
                    if (!IsProvenManagedHeapBaseRec(unsafe { LLVMGetIncomingValue(value, idx) }, active, memo,
                        globalActive, globalMemo)) {
                        allProven = false
                        break
                    }
                    idx++
                }
                proven = allProven
            }
        }
        active.remove(key)
        memo[key] = proven
        return proven
    }

    internal func IsStaticHeapClassOrRawArrayType(chirTy: ArenaTypeRef): Bool {
        if (chirTy.IsModal()) {
            return false
        }
        let baseTy = DeRef(chirTy)
        if (baseTy.IsModal()) {
            return false
        }
        if (let Some(classTy) <- (baseTy.AsClassType())) {
            return !classTy.GetClassDef().IsInterface()
        }
        return baseTy.IsRawArray()
    }

    private func IsConstantOwner(value: LLVMValueRef, bits: UInt64): Bool {
        if (value.isNull()) {
            return bits == 0u64
        }
        if (!unsafe { LLVMIsAConstantPointerNull(value) }.isNull()) {
            return bits == 0u64
        }
        return false
    }

    private func IsStackPlainOwner(value: LLVMValueRef): Bool {
        return IsConstantOwner(value, 0u64)
    }

    public func GetTrackedManagedBase(value: LLVMValueRef): Option<LLVMValueRef> {
        if (IsPlainLocalReferenceAddress(value) || IsStackPlainOwner(value)) {
            return None
        }
        let baseObject = GetTrackedBasePtr(value) ?? return None
        if (IsStackPlainOwner(baseObject) || IsConstantOwner(baseObject, 1u64)) {
            return None
        }
        if ((GetPointerAddressSpace(baseObject) ?? 0u32) == 1u32) {
            return Some(baseObject)
        }
        return None
    }

    public func TryCreateManagedMemberStore(value: CGValue, dest: CGValue,
        strength: GCWriteStrength, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): Option<LLVMValueRef> {
        let baseObject = GetTrackedManagedBase(dest.GetRawValue()) ?? return None
        let valueCGType = value.GetCGType() ?? return None
        let destCGType = dest.GetCGType() ?? return None
        let destElementCGType = destCGType.GetPointeeCGType() ?? return None
        if (destElementCGType.GetSize().isNone()) {
            return Some(StoreUnknownSizeManagedMemberValue(baseObject, dest.GetRawValue(), value, valueCGType,
                destElementCGType, strength, writeKind: writeKind))
        }
        if (valueCGType.IsStructPtrType()) {
            return Some(StoreStructManagedMemberValue(baseObject, dest.GetRawValue(), value, valueCGType,
                writeKind: writeKind))
        }
        if (IsVArrayPtrValue(valueCGType) && destElementCGType.IsVArrayType()) {
            return Some(StoreVArrayManagedMemberValue(baseObject, dest.GetRawValue(), value, valueCGType, writeKind))
        }
        if (valueCGType.IsReference() || valueCGType.IsOptionLikeRef()) {
            return Some(CallGCWrite(value.GetRawValue(), baseObject, dest.GetRawValue(), strength, writeKind: writeKind))
        }
        let layout = destElementCGType.GetLLVMType()
        let raw = value.GetRawValue()
        if ((destElementCGType.IsStructType() || destElementCGType.IsVArrayType()) &&
            unsafe { LLVMTypeOf(raw) }.toUIntNative() == layout.toUIntNative() && IsTypeContainsRef(layout)) {
            return Some(StoreHeapPayload(layout, baseObject, dest.GetRawValue(), raw, writeKind: writeKind))
        }
        return None
    }

    private func StoreUnknownSizeManagedMemberValue(baseObject: LLVMValueRef, dest: LLVMValueRef, value: CGValue,
        valueCGType: ArenaCGType, destElementCGType: ArenaCGType, strength: GCWriteStrength, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        let destTy = destElementCGType.GetOriginal()
        let blockNames = ArrayList<String>()
        blockNames.add("gcwrite_ref")
        blockNames.add("gcwrite_non_ref")
        blockNames.add("gcwrite_exit")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 3) {
            return LLVMNullValue()
        }
        let size = GetSize_32(valueCGType.GetOriginal())
        CreateCondBr(CreateTypeInfoIsReferenceCall(destTy), blocks[0], blocks[1])

        SetInsertPoint(blocks[0])
        CallGCWrite(value.GetRawValue(), baseObject, dest, strength, writeKind: writeKind)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[1])
        // A boxed primitive word has no reference slots. Copy only its payload,
        // retaining the generic barrier for records (even one-word records).
        if (let ModalWriteKind.ORDINARY <- writeKind && valueCGType.GetOriginal().IsGeneric() &&
            !GetCGContext().GetCompileOptions().target.Is32BitPointer()) {
            let kind = GetTypeKindFromTypeInfo(CreateTypeInfo(valueCGType.GetOriginal()))
            let scalar = CreateICmp(LLVMIntPredicate.ULT, kind, unsafe { LLVMConstInt(LLVMTypeOf(kind), UG_VARRAY, 0) })
            let word = CreateICmp(LLVMIntPredicate.EQ, size, GetInt32(8))
            let source = value.GetRawValue()
            let present = CreateICmp(LLVMIntPredicate.NE, source, unsafe { LLVMConstNull(LLVMTypeOf(source)) })
            let plain = CreateAnd(CreateAnd(scalar, word), present)
            let copy = CreateAndInsertBasicBlock("gcwrite.word")
            let generic = CreateAndInsertBasicBlock("gcwrite.generic")
            CreateCondBr(plain, copy, generic)
            SetInsertPoint(copy)
            CreateMemCpy(dest, 1u32, GetPayloadFromObject(value.GetRawValue()), 1u32, GetInt64(8))
            CreateBr(blocks[2])
            SetInsertPoint(generic)
        }
        CallGCWriteGeneric(baseObject, dest, value.GetRawValue(), size, writeKind: writeKind)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[2])
        return LLVMNullValue()
    }

    private func StoreStructManagedMemberValue(baseObject: LLVMValueRef, dest: LLVMValueRef, value: CGValue,
        valueCGType: ArenaCGType, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        let structCGType = valueCGType.GetPointeeCGType() ?? return CreateStore(value.GetRawValue(), dest)
        let structType = structCGType.GetLLVMType()
        let size = GetSizeT(cgMod.GetTypeSize(structType))
        if (IsTypeContainsRef(structType)) {
            return CallGCWriteAgg(structType, ArrayList<LLVMValueRef>([baseObject, dest, value.GetRawValue(), size]),
                writeKind: writeKind)
        }
        CopyNativeAggregate(structType, value.GetRawValue(), dest)
        return LLVMNullValue()
    }

    private func StoreVArrayManagedMemberValue(baseObject: LLVMValueRef, dest: LLVMValueRef, value: CGValue,
        valueCGType: ArenaCGType, writeKind: ModalWriteKind): LLVMValueRef {
        let varrayCGType = valueCGType.GetPointeeCGType() ?? return CreateStore(value.GetRawValue(), dest)
        let varrayType = varrayCGType.GetLLVMType()
        let size = GetSizeT(cgMod.GetTypeSize(varrayType))
        if (IsTypeContainsRef(varrayType)) {
            return CallGCWriteAgg(varrayCGType.GetLayoutType(),
                ArrayList<LLVMValueRef>([baseObject, dest, value.GetRawValue(), size]), writeKind: writeKind)
        }
        CopyNativeAggregate(varrayType, value.GetRawValue(), dest)
        return LLVMNullValue()
    }

    public func IsUntrustedRefCHIRType(ty: ArenaTypeRef): Bool {
        return IsUntrustedRefCHIRTypeRec(ty, HashSet<ChirTypeId>())
    }

    private func IsUntrustedRefCHIRTypeRec(ty: ArenaTypeRef, visited: HashSet<ChirTypeId>): Bool {
        let stripped = DeRef(ty)
        if (!visited.add(stripped.id)) {
            return false
        }
        if (stripped.IsEnum()) {
            return true
        }
        if (stripped.IsStruct()) {
            for (memberTy in stripped.GetInstantiatedMemberTys(GetCGContext().declarations)) {
                if (IsUntrustedRefCHIRTypeRec(memberTy, visited)) {
                    return true
                }
            }
            return false
        }
        if (stripped.IsTuple()) {
            for (elemTy in stripped.GetElementTypes()) {
                if (IsUntrustedRefCHIRTypeRec(elemTy, visited)) {
                    return true
                }
            }
            return false
        }
        if (stripped.IsVArray()) {
            return IsUntrustedRefCHIRTypeRec(stripped.GetElementType(), visited)
        }
        return false
    }

    private func AttachUntrustedRefIfNeeded(call: LLVMValueRef, untrustedRef: Bool): Unit {
        if (untrustedRef && !call.isNull()) {
            LLVMSetInstructionMetadata(GetLLVMContext(), call, "untrusted_ref", GetCGContext().GetEmptyMDTuple())
        }
    }

    internal func ReadManagedAggregateSourceIfNeeded(source: LLVMValueRef, structType: LLVMTypeRef,
        size: LLVMValueRef, sourceBase!: Option<LLVMValueRef> = None, untrustedRef!: Bool = false): LLVMValueRef {
        let sourceRoot = unsafe { LLVMSelfhostStripInBoundsOffsets(source) }
        let isGlobal = !unsafe { LLVMIsAGlobalVariable(sourceRoot) }.isNull()
        if (isGlobal) {
            if (unsafe { LLVMIsGlobalConstant(sourceRoot) } != 0) {
                return source
            }
        } else if ((GetPointerAddressSpace(source) ?? 0u32) != 1u32 || IsPlainLocalReferenceAddress(source)) {
            return source
        }
        let tempType = if (unsafe { LLVMGetTypeKind(structType) } == BUILDER_LLVM_STRUCT_TYPE_KIND) {
            structType
        } else {
            // CJ IR requires a struct stack root for arrays that contain references.
            CreateAnonymousStructType(ArrayList<LLVMTypeRef>([structType]))
        }
        let temp = CreateEntryAlloca(tempType, name: "gcwrite.agg.tmp")
        // The native CJ IR verifier requires cj.memset on struct roots.
        if (!GetCGContext().GetCompileOptions().target.IsWasm()) {
            CreateCJMemSetStructWith0(temp)
        }
        let address = CreateBitCast(temp, unsafe { LLVMPointerType(structType, 0u32) })
        if (isGlobal) {
            CallGCReadStaticAgg(structType, ArrayList<LLVMValueRef>([address, source, size]),
                untrustedRef: untrustedRef)
        } else {
            let base = sourceBase ?? GetTrackedManagedBase(source) ?? source
            CallGCReadAgg(structType, ArrayList<LLVMValueRef>([address, base, source, size]),
                untrustedRef: untrustedRef)
        }
        return address
    }

    private func IsVArrayPtrValue(cgType: ArenaCGType): Bool {
        if (!cgType.IsPointerType()) {
            return false
        }
        let elementType = cgType.GetPointeeCGType() ?? return false
        return elementType.IsVArrayType()
    }

    internal func PropagateBasePtr(source: LLVMValueRef, result: LLVMValueRef): Unit {
        if (source.isNull() || result.isNull()) {
            return
        }
        if (let Some(baseObject) <- GetTrackedBasePtr(source)) {
            TrackBasePtr(result, baseObject)
            return
        }
        if ((GetPointerAddressSpace(source) ?? 0u32) == 1u32) {
            TrackBasePtr(result, source)
        }
    }

    // baseprop: multi-operand join (PHI/select). Same base → attach; conflicting managed bases → ICE.
    internal func PropagateBasePtrFromOperands(result: LLVMValueRef, operands: ArrayList<LLVMValueRef>): Unit {
        if (result.isNull() || operands.isEmpty()) {
            return
        }
        var commonBase = LLVMNullValue()
        var hasBase = false
        for (operand in operands) {
            if (operand.isNull()) {
                continue
            }
            if (let Some(basePtr) <- GetTrackedBasePtr(operand)) {
                if (!hasBase) {
                    commonBase = basePtr
                    hasBase = true
                } else if (commonBase.toUIntNative() != basePtr.toUIntNative()) {
                    let managedConflict =
                        (GetPointerAddressSpace(commonBase) ?? 0u32) == 1u32 ||
                        (GetPointerAddressSpace(basePtr) ?? 0u32) == 1u32
                    if (managedConflict) {
                        InternalError(
                            "baseprop: PHI/select operands carry conflicting managed basePtr")
                    }
                    return
                }
            }
        }
        if (hasBase) {
            TrackBasePtr(result, commonBase)
        }
    }

    public func CallReferenceRuntime(kind: IntrinsicKind, args: ArenaOperands): LLVMValueRef {
        let name = match (kind) {
            case IntrinsicKind.REFERENCE_INVOKE_FINALIZE => "CJ_MCC_ReferenceInvokeFinalize"
            case IntrinsicKind.REFERENCE_WAIT_PENDING => "CJ_MCC_ReferenceWaitPending"
            case IntrinsicKind.REFERENCE_RUNTIME_RUNNING => "CJ_MCC_ReferenceRuntimeRunning"
            case IntrinsicKind.REFERENCE_NANO_TIME => "CJ_MCC_ReferenceNanoTime"
            case _ => throw IllegalArgumentException("invalid Reference runtime operation")
        }
        let returnType = match (kind) {
            case IntrinsicKind.REFERENCE_WAIT_PENDING => ArenaCGType.GetRefType(GetLLVMContext())
            case IntrinsicKind.REFERENCE_RUNTIME_RUNNING => unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
            case IntrinsicKind.REFERENCE_NANO_TIME => unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
            case _ => unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }
        }
        let parameters = RawValuesOfCGValues(MapIntrinsicArguments(args))
        let functionTy = MakeFunctionTypeFromArgs(returnType, parameters)
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction(name, functionTy), parameters)
    }

    public func PublishReferenceMethods(methods: ArrayList<LLVMValueRef>): Unit {
        let functionTy = MakeFunctionTypeFromArgs(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }, methods)
        let _ = CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_SetReferenceMethods", functionTy), methods)
    }

    public func CallReferenceVolatileLoad(address: LLVMValueRef): LLVMValueRef {
        let base = GetTrackedManagedBase(address).getOrThrow()
        let refPlaceTy = unsafe { LLVMPointerType(ArenaCGType.GetRefType(GetLLVMContext()), 1u32) }
        let args = ArrayList<LLVMValueRef>([base, CreatePointerCast(address, refPlaceTy),
            GetInt32(SEQ_CST_AS_INT32)])
        CheckNoReadBarrierRec()
        return CallMappedLLVMIntrinsic(IntrinsicKind.ATOMIC_LOAD, args, ArrayList<LLVMTypeRef>())
    }

    public func CallReferenceVolatileStore(value: LLVMValueRef, address: LLVMValueRef): LLVMValueRef {
        let base = GetTrackedManagedBase(address).getOrThrow()
        let refTy = ArenaCGType.GetRefType(GetLLVMContext())
        let refPlaceTy = unsafe { LLVMPointerType(refTy, 1u32) }
        let args = ArrayList<LLVMValueRef>([CreatePointerCast(value, refTy), base,
            CreatePointerCast(address, refPlaceTy), GetInt32(SEQ_CST_AS_INT32)])
        CheckNoWriteBarrierRec()
        return CallMappedLLVMIntrinsic(IntrinsicKind.ATOMIC_STORE, args, ArrayList<LLVMTypeRef>())
    }

    public func CallGCReadWeakRef(args: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(args.size == 2)
        let refTy = ArenaCGType.GetRefType(GetLLVMContext())
        let refPlaceTy = unsafe { LLVMPointerType(refTy, 1u32) }
        let fixedArgs = ArrayList<LLVMValueRef>()
        fixedArgs.add(CreatePointerCast(args[0], refTy, name: "gcread.weak.base"))
        fixedArgs.add(CreatePointerCast(args[1], refPlaceTy, name: "gcread.weak.place"))
        CheckNoReadBarrierRec()
        return CreateIntrinsicCallNoInvoke(GCREAD_WEAK_REF_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), fixedArgs,
            name: "gcread.weak")
    }

    public func CreateRefStore(cgValue: CGValue, basePtr: LLVMValueRef, place: LLVMValueRef,
        isBaseObjStruct: Bool, strength!: GCWriteStrength = GCWriteStrength.UNKNOWN): Unit {
        let currentFunction = GetInsertFunction()
        CJC_ASSERT(!currentFunction.isNull())
        let inStructMut = HasAttributeAtIndex(currentFunction, UInt32.Max, STRUCT_MUT_FUNC_ATTR)
        let valueCGType = cgValue.GetCGType().getOrThrow()
        let value = cgValue.GetRawValue()
        var base = basePtr
        let isDstAddrspace1 = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(base)) } == 1u32
        // $BP three-way (GPT-6 P01): 0/null = stack plain, 1 = global colored, else heap.
        if (IsStackPlainOwner(base) || IsPlainLocalReferenceAddress(place)) {
            if (valueCGType.IsPointerType()) {
                CreateStore(cgValue, CGValue(place, valueCGType))
            } else {
                CreateStore(value, place)
            }
            return
        }
        if (isBaseObjStruct) {
            if (IsGlobalVariableBasePtr(place) && valueCGType.IsPointerType() &&
                IsTypeContainsRef(valueCGType.GetPointeeCGType().getOrThrow().GetLLVMType())) {
                CreateWriteBarrierForGlobalVariable(cgValue, CGValue(place, valueCGType))
                return
            }
            if (!inStructMut || unsafe { LLVMIsAArgument(base) }.isNull()) {
                if (valueCGType.IsPointerType()) {
                    CreateStore(cgValue, CGValue(place, valueCGType))
                } else {
                    CreateStore(value, place)
                }
                return
            } else {
                let baseName = LLVMCStringToString(unsafe { LLVMGetValueName(base) }) ?? ""
                if (baseName == "this") {
                    base = unsafe { LLVMGetNextParam(base) }
                }
            }
        }
        if (valueCGType.IsStructPtrType()) {
            let structCGType = valueCGType.GetPointeeCGType().getOrThrow()
            let structType = structCGType.GetLLVMType()
            let size = GetSizeT(cgMod.GetTypeSize(structType))
            if (IsTypeContainsRef(structType)) {
                let untrusted = IsUntrustedRefCHIRType(structCGType.GetOriginal())
                if (isDstAddrspace1) {
                    StoreStructManagedMemberValue(base, place, cgValue, valueCGType)
                } else if (IsGlobalVariableBasePtr(place)) {
                    let source = ReadManagedAggregateSourceIfNeeded(value, structType, size, untrustedRef: untrusted)
                    CallGCWriteStaticAgg(structType, ArrayList<LLVMValueRef>([place, source, size]))
                } else {
                    CopyReferenceAggregateToNative(structType, place, value, size, untrustedRef: untrusted)
                }
            } else {
                // A bare memcpy leaves the payload provenance of an opaque
                // source (e.g. a by-pointer struct argument) unknown to the CJ
                // IR verifier; the typed no-ref copy carries the layout.
                CopyNoRefOrMemCpy(structType, place, value, size)
            }
        } else if (isDstAddrspace1 && valueCGType.IsVArrayPtrType()) {
            let valueType = valueCGType.GetPointeeCGType().getOrThrow()
            StoreHeapPayload(valueType.GetLLVMType(), base, place, value)
        } else if (isDstAddrspace1 && valueCGType.IsRefType()) {
            CallGCWrite(value, base, place, strength)
        } else {
            CreateStore(value, place)
        }
    }

    func CopyReferenceAggregateToNative(aggregateType: LLVMTypeRef, destination: LLVMValueRef,
        source: LLVMValueRef, size: LLVMValueRef, untrustedRef!: Bool = false): Unit {
        if ((GetPointerAddressSpace(destination) ?? 0u32) == 1u32) {
            // Aggregate read barriers require an AS0 destination, even for AS1 stack aliases.
            let staged = ReadManagedAggregateSourceIfNeeded(source, aggregateType, size, untrustedRef: untrustedRef)
            // CJ IR restricts addrspacecast users to calls and stores. Address
            // fields through the backing slot when the destination is a cast.
            let slot = if (unsafe { LLVMIsAAddrSpaceCastInst(destination) }.isNull()) {
                destination
            } else {
                unsafe { LLVMGetOperand(destination, 0u32) }
            }
            CopyNativeAggregate(aggregateType, staged, slot)
            return
        }
        let sourceRoot = unsafe { LLVMSelfhostStripInBoundsOffsets(source) }
        if (!unsafe { LLVMIsAGlobalVariable(sourceRoot) }.isNull() &&
            unsafe { LLVMIsGlobalConstant(sourceRoot) } == 0) {
            CallGCReadStaticAgg(aggregateType, ArrayList<LLVMValueRef>([destination, source, size]),
                untrustedRef: untrustedRef)
        } else if ((GetPointerAddressSpace(source) ?? 0u32) == 1u32 &&
            !IsPlainLocalReferenceAddress(source)) {
            let base = GetTrackedManagedBase(source) ?? source
            CallGCReadAgg(aggregateType, ArrayList<LLVMValueRef>([destination, base, source, size]),
                untrustedRef: untrustedRef)
        } else {
            CopyNativeAggregate(aggregateType, source, destination)
        }
    }

    public func CreateVArrayStore(cgValue: CGValue, place: LLVMValueRef): Unit {
        var basePtr = unsafe { LLVMConstNull(ArenaCGType.GetRefType(GetLLVMContext())) }
        var isBaseObjStruct = true
        if (let Some(tracked) <- GetTrackedManagedBase(place)) {
            basePtr = tracked
            isBaseObjStruct = false
        } else {
            var operand = place
            while (!operand.isNull()) {
                if (!unsafe { LLVMIsAGetElementPtrInst(operand) }.isNull()) {
                    operand = unsafe { LLVMGetOperand(operand, 0u32) }
                    if (let Some(tracked) <- GetTrackedManagedBase(operand)) {
                        basePtr = tracked
                        isBaseObjStruct = false
                        break
                    }
                    continue
                }
                if (!unsafe { LLVMIsABitCastInst(operand) }.isNull()) {
                    basePtr = unsafe { LLVMGetOperand(operand, 0u32) }
                    isBaseObjStruct = (GetPointerAddressSpace(basePtr) ?? 0u32) != 1u32
                    break
                }
                if ((GetPointerAddressSpace(operand) ?? 0u32) == 1u32 &&
                    !IsPlainLocalReferenceAddress(operand) && !IsStackPlainOwner(operand)) {
                    basePtr = operand
                    isBaseObjStruct = false
                }
                break
            }
        }
        // A VArray element slot is never a Reference._value referent.
        CreateRefStore(cgValue, basePtr, place, isBaseObjStruct, strength: GCWriteStrength.STRONG)
    }

    public func CallAssignGeneric(dest: LLVMValueRef, source: LLVMValueRef, typeInfo: LLVMValueRef,
        isLocal!: Bool = false): LLVMValueRef {
        return CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>([dest, source, typeInfo]), isLocal: isLocal)
    }

    public func CallIntrinsicAssignGeneric(parameters: ArrayList<LLVMValueRef>, isLocal!: Bool = false): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let args = ArrayList<LLVMValueRef>()
        args.add(parameters[0])
        args.add(parameters[1])
        args.add(CreateBitCast(parameters[2],
            unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) },
            name: "assign.generic.ti"))
        let name = if (isLocal) { "llvm.cj.assign.local.generic" } else { ASSIGN_GENERIC_INTRINSIC_NAME }
        return CreateIntrinsicCallNoInvoke(name, ArrayList<LLVMTypeRef>(), args)
    }

    public func CallGCWrite(value: LLVMValueRef, baseObj: LLVMValueRef, fieldPtr: LLVMValueRef,
        strength: GCWriteStrength, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        let gcRefType = ArenaCGType.GetRefType(GetLLVMContext())
        let gcRefPtrType = unsafe { LLVMPointerType(gcRefType, 1u32) }
        let isOrdinary = match (writeKind) {
            case ModalWriteKind.ORDINARY => true
            case _ => false
        }
        let isKnownStrength = match (strength) {
            case GCWriteStrength.STRONG | GCWriteStrength.NO_KEEP_ALIVE => true
            case _ => false
        }
        if (!cgMod.needsSerializableBarriers && HasLLVMStoreCJStrength() && isOrdinary && isKnownStrength &&
            !KeepsIntrinsicBaseObj(baseObj, fieldPtr)) {
            CheckNoWriteBarrierRec()
            let val = CreatePointerCast(value, gcRefType, name: "gcwrite.val")
            let slot = CreatePointerCast(fieldPtr, gcRefPtrType, name: "gcwrite.field")
            let store = CreateStore(val, slot)
            unsafe { CJCSetStoreCJStrength(store, UInt32(strength.Encode())) }
            SetHeapSlotMetadata(store, baseObj, fieldPtr)
            return store
        }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(value, gcRefType, name: "gcwrite.val"))
        args.add(CreatePointerCast(baseObj, gcRefType, name: "gcwrite.base"))
        args.add(CreatePointerCast(fieldPtr, gcRefPtrType, name: "gcwrite.field"))
        let name = match (writeKind) {
            case ModalWriteKind.ORDINARY =>
                args.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), strength.Encode(), 0) })
                GCWRITE_REF_INTRINSIC_NAME
            case ModalWriteKind.MAYBE_LOCAL => "llvm.cj.maybe.local.write.ref"
            case ModalWriteKind.DEMODE => "llvm.cj.demode.write.ref"
        }
        CheckNoWriteBarrierRec()
        let call = CreateIntrinsicCallNoInvoke(name, ArrayList<LLVMTypeRef>(), args)
        if (isOrdinary) { SetHeapSlotMetadata(call, baseObj, fieldPtr) }
        return call
    }

    private func SetHeapSlotMetadata(call: LLVMValueRef, owner: LLVMValueRef, slot: LLVMValueRef): Unit {
        if (call.isNull() || !GetCGContext().IsProvenHeapSlot(slot)) { return }
        let base = StripSameAddrSpacePointerOffsets(slot, 1u32)
        if (base.isNull() ||
            base.toUIntNative() != StripSameAddrSpacePointerOffsets(owner, 1u32).toUIntNative() ||
            !IsProvenManagedHeapBase(base)) { return }
        LLVMSetInstructionMetadata(GetLLVMContext(), call, "cj.heap.slot", GetCGContext().GetEmptyMDTuple())
    }

    public func CallGCWriteStaticRef(value: LLVMValueRef, place: LLVMValueRef): LLVMValueRef {
        let args = ArrayList<LLVMValueRef>()
        args.add(value)
        args.add(place)
        CheckNoWriteBarrierRec()
        return CreateIntrinsicCallNoInvoke(GCWRITE_STATIC_REF_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args)
    }

    private func SetAggTypeMetadata(call: LLVMValueRef, aggregateType: LLVMTypeRef): Unit {
        if (call.isNull()) { return }
        if (aggregateType.isNull() || unsafe { LLVMTypeIsSized(aggregateType) } == 0) {
            InternalError("struct barrier requires a sized LLVM aggregate")
            return
        }
        let layout = if (unsafe { LLVMGetTypeKind(aggregateType) } == BUILDER_LLVM_STRUCT_TYPE_KIND) {
            aggregateType
        } else {
            CreateAnonymousStructType(ArrayList<LLVMTypeRef>([aggregateType]))
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), call, "AggType",
            LLVMCreateLayoutMetadata(GetLLVMContext(), layout))
    }

    public func CallGCWriteStaticAgg(structType: LLVMTypeRef,
        args: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(args.size == 3)
        CheckNoWriteBarrierRec()
        var call = LLVMNullValue()
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            call = unsafe {
                LLVMSelfhostCreateGCWriteStaticAgg(builder.raw, moduleHandle.raw, structType, args[0], args[1],
                    args[2], GetSizetLLVMType())
            }
        }
        SetAggTypeMetadata(call, structType)
        return call
    }

    public func CopyNoRefOrMemCpy(aggregateType: LLVMTypeRef, dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        // The source and destination operands have already been emitted by every
        // caller before reaching this helper. A zero-layout no-reference
        // aggregate therefore has no bytes to transfer, while skipping only the
        // copy here preserves any operand-evaluation side effects.
        if (!IsTypeContainsRef(aggregateType) && cgMod.GetTypeSize(aggregateType) == 0u64) {
            return LLVMNullValue()
        }
        // A heap-derived address must stay in AS1 so statepoint rewriting can
        // replace it after a moving safepoint. The native no-ref intrinsic
        // converts its operands to AS0; CSE can then retain an entry address
        // across a call even when the managed base has been relocated.
        if ((GetPointerAddressSpace(source) ?? 0u32) == 1u32 ||
            (GetPointerAddressSpace(dest) ?? 0u32) == 1u32) {
            CJC_ASSERT(!IsTypeContainsRef(aggregateType))
            CopyNativeAggregate(aggregateType, source, dest)
            return LLVMNullValue()
        }
        if (TryCopySmallScalarSubaggregate(aggregateType, dest, source, size)) {
            return LLVMNullValue()
        }
        let call = CallCopyNoRefStruct(aggregateType, dest, source, size)
        if (call.isNull()) {
            InternalError("llvm.cj.copy.no.ref.struct emission returned null")
        }
        return call
    }

    public func CallCopyNoRefStruct(structType: LLVMTypeRef, dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        var call = LLVMNullValue()
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            call = unsafe {
                LLVMSelfhostCreateCopyNoRefStruct(builder.raw, moduleHandle.raw, structType, dest, source, size,
                    GetSizetLLVMType())
            }
        }
        if (call.isNull()) {
            InternalError("llvm.cj.copy.no.ref.struct call is null")
        }
        SetAggTypeMetadata(call, structType)
        return call
    }

    public func CreateWriteBarrierForGlobalVariable(value: CGValue, globalVar: CGValue): LLVMValueRef {
        let valueType = value.GetCGType().getOrThrow()
        var inst = LLVMNullValue()
        if (valueType.IsStructPtrType()) {
            let pointeeType = valueType.GetPointeeCGType().getOrThrow()
            let structType = pointeeType.GetLLVMType()
            let size = GetSizeT(cgMod.GetTypeSize(structType))
            let source = ReadManagedAggregateSourceIfNeeded(value.GetRawValue(), structType, size,
                untrustedRef: IsUntrustedRefCHIRType(pointeeType.GetOriginal()))
            inst = CallGCWriteStaticAgg(structType, ArrayList<LLVMValueRef>([globalVar.GetRawValue(), source, size]))
        } else {
            inst = CallGCWriteStaticRef(value.GetRawValue(), globalVar.GetRawValue())
        }
        if (!unsafe { LLVMIsAConstantPointerNull(value.GetRawValue()) }.isNull() && !inst.isNull()) {
            LLVMEraseInstructionMetadata(GetLLVMContext(), inst, "dbg")
        }
        return inst
    }

    public func CallGCWriteGeneric(baseObject: LLVMValueRef, dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let basePtrTy = ArenaCGType.GetRefType(GetLLVMContext())
        let destPtrTy = unsafe { LLVMPointerType(i8Type, 1u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(baseObject, basePtrTy, name: "gcwrite.generic.base"))
        args.add(CreatePointerCast(dest, destPtrTy, name: "gcwrite.generic.dest"))
        args.add(source)
        args.add(size)
        CheckNoWriteBarrierRec()
        let name = match (writeKind) {
            case ModalWriteKind.ORDINARY => GCWRITE_GENERIC_INTRINSIC_NAME
            case _ => "llvm.cj.maybe.local.write.generic"
        }
        return CreateIntrinsicCallNoInvoke(name, ArrayList<LLVMTypeRef>(), args)
    }

    public func CallGCWriteGenericPayload(dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        let sourceAddrSpace = GetPointerAddressSpace(source)
        if (sourceAddrSpace.isNone() || sourceAddrSpace.getOrThrow() != 0u32) {
            InternalError("generic payload source must be an addrspace(0) pointer")
            return LLVMNullValue()
        }
        let sourceType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(dest)
        args.add(CreatePointerCast(source, sourceType, name: "gcwrite.generic.payload.source"))
        args.add(size)
        CheckNoWriteBarrierRec()
        return CreateIntrinsicCallNoInvoke(GCWRITE_GENERIC_PAYLOAD_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args)
    }

    // Return the AS0 origin of a direct AS0 -> AS1 native view.  The LLVM
    // operator query deliberately covers both instructions and constant
    // expressions; treating only instructions here would silently misclassify
    // a constant-expression native view as a whole managed object.
    public static func GetNativePayloadSource(addrSpaceCast: LLVMValueRef): LLVMValueRef {
        let source = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(addrSpaceCast) }
        if (source.isNull()) {
            InternalError("generic payload native view is not an addrspace cast")
            return LLVMNullValue()
        }
        if (unsafe { LLVMSelfhostIsAddrSpaceCastOperator(source) } != 0) {
            let nestedSource = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(source) }
            let nestedType = unsafe { LLVMTypeOf(nestedSource) }
            let isManagedRoundTrip = !nestedType.isNull() &&
                unsafe { LLVMGetTypeKind(nestedType) } == BUILDER_LLVM_POINTER_TYPE_KIND &&
                unsafe { LLVMGetPointerAddressSpace(nestedType) } == 1u32
            if (isManagedRoundTrip) {
                InternalError("managed payload source round-trip")
                return LLVMNullValue()
            }
        }
        return source
    }

    public func CallGCWriteGenericPayloadFromSrc(dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef, typeInfo: LLVMValueRef, isLocal!: Bool = false): LLVMValueRef {
        let sourceAddrSpace = GetPointerAddressSpace(source)
        if (sourceAddrSpace.isNone()) {
            InternalError("generic payload source must be a pointer")
            return LLVMNullValue()
        }
        if (sourceAddrSpace.getOrThrow() == 0u32) {
            return CallGCWriteGenericPayload(dest, source, size)
        }
        if (let Some(baseObject) <- GetTrackedManagedBase(source)) {
            return CallGCReadGeneric(dest, baseObject, source, size)
        }
        if (unsafe { LLVMSelfhostIsAddrSpaceCastOperator(source) } != 0) {
            let nativeSource = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(source) }
            if ((GetPointerAddressSpace(nativeSource) ?? 1u32) == 0u32) {
                let checkedNativeSource = IRBuilder2.GetNativePayloadSource(source)
                if (checkedNativeSource.isNull()) {
                    return LLVMNullValue()
                }
                return CallGCWriteGenericPayload(dest, checkedNativeSource, size)
            }
        }
        if (typeInfo.isNull()) {
            InternalError("whole managed generic payload source requires TypeInfo")
            return LLVMNullValue()
        }
        return CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>([dest, source, typeInfo]), isLocal: isLocal)
    }

    public func CallGCReadRef(baseObject: LLVMValueRef, place: LLVMValueRef): LLVMValueRef {
        CheckNoReadBarrierRec()
        let refTy = ArenaCGType.GetRefType(GetLLVMContext())
        let refPlaceTy = unsafe { LLVMPointerType(refTy, 1u32) }
        let slot = CreatePointerCast(place, refPlaceTy, name: "gcread.ref.place")
        if (!HasLLVMStoreCJStrength() || KeepsIntrinsicBaseObj(baseObject, place)) {
            let args = ArrayList<LLVMValueRef>()
            args.add(CreatePointerCast(baseObject, refTy, name: "gcread.ref.base"))
            args.add(slot)
            let call = CreateIntrinsicCallNoInvoke("llvm.cj.gcread.ref", ArrayList<LLVMTypeRef>(), args, name: "gcread.ref")
            SetHeapSlotMetadata(call, baseObject, place)
            return call
        }
        let load = BuildPlainLoad(refTy, slot, "gcread.ref")
        SetHeapSlotMetadata(load, baseObject, place)
        return load
    }

    public func CallGCRead(args: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(args.size == 2)
        return CallGCReadRef(args[0], args[1])
    }

    public func CallGCReadStaticRef(place: LLVMValueRef): LLVMValueRef {
        CheckNoReadBarrierRec()
        let refTy = ArenaCGType.GetRefType(GetLLVMContext())
        let refPlaceTy = unsafe { LLVMPointerType(refTy, 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(place, refPlaceTy, name: "gcread.static.place"))
        return CreateIntrinsicCallNoInvoke(GCREAD_STATIC_REF_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args)
    }

    public func CallGCReadStaticAgg(structType: LLVMTypeRef, args: ArrayList<LLVMValueRef>,
        untrustedRef!: Bool = false): LLVMValueRef {
        CJC_ASSERT(args.size == 3)
        CheckNoReadBarrierRec()
        var call = LLVMNullValue()
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            call = unsafe {
                LLVMSelfhostCreateGCReadStaticAgg(builder.raw, moduleHandle.raw, structType, args[0], args[1], args[2],
                    GetSizetLLVMType())
            }
        }
        SetAggTypeMetadata(call, structType)
        AttachUntrustedRefIfNeeded(call, untrustedRef)
        return call
    }

    // The callee name of a direct call or invoke instruction, or "" for any other value.
    internal func DirectCalleeName(value: LLVMValueRef): String {
        if (value.isNull() || unsafe { LLVMIsAInstruction(value) }.isNull()) { return "" }
        let opcode = unsafe { LLVMGetInstructionOpcode(value) }
        if (opcode != 45 && opcode != 5) { return "" } // 45: LLVMCall, 5: LLVMInvoke
        let callee = unsafe { LLVMGetCalledValue(value) }
        if (callee.isNull()) { return "" }
        return LLVMCStringToString(unsafe { LLVMGetValueName(callee) }) ?? ""
    }

    private func IsLocalAllocBase(value: LLVMValueRef): Bool {
        match (DirectCalleeName(value)) {
            case "llvm.cj.alloca.local.generic" | "llvm.cj.malloc.local.object" |
                "llvm.cj.malloc.local.array" | "llvm.cj.malloc.local.array.generic" => true
            case _ => false
        }
    }

    public func CallGCReadGeneric(dest: LLVMValueRef, baseObject: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        // A value read out of a local generic box/object/array is local as well, although its CHIR type may have lost
        // the mode (the (K, V) element of an `Array<(K, V)> @local!` in generic code). Its fresh destination box joins
        // the region instead of the heap, where the runtime escape check (StoreMaybeLocalRef) rejects the local
        // references the read copies (modal_std_collection forin_tuple_local).
        if (DirectCalleeName(dest) == ALLOCA_GENERIC_INTRINSIC_NAME && IsLocalAllocBase(baseObject)) {
            let localAlloca = GetOrInsertIntrinsicDeclaration("llvm.cj.alloca.local.generic")
            let numOps = unsafe { LLVMGetNumOperands(dest) }
            if (!localAlloca.isNull() && numOps >= 1) {
                unsafe { LLVMSetOperand(dest, UInt32(numOps - 1), localAlloca) }
            }
        }
        let args = ArrayList<LLVMValueRef>()
        args.add(dest)
        args.add(CreatePointerCast(baseObject, ArenaCGType.GetRefType(GetLLVMContext()), name: "gcread.generic.base"))
        args.add(CreatePointerCast(source,
            unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) },
            name: "gcread.generic.source"))
        args.add(size)
        CheckNoReadBarrierRec()
        return CreateIntrinsicCallNoInvoke(GCREAD_GENERIC_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args)
    }

    public func CallGCWriteStruct(baseObject: LLVMValueRef, dest: LLVMValueRef, rawSource: LLVMValueRef,
        size: LLVMValueRef, structType: LLVMTypeRef,
        writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        let source = MaterializeAggSource(rawSource)
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let destPtrTy = unsafe { LLVMPointerType(i8Type, 1u32) }
        let sourceRawTy = unsafe { LLVMTypeOf(source) }
        let sourceAddrSpace = if (!sourceRawTy.isNull() && unsafe { LLVMGetTypeKind(sourceRawTy) } == 12) {
            unsafe { LLVMGetPointerAddressSpace(sourceRawTy) }
        } else {
            0u32
        }
        let sourcePtrTy = unsafe { LLVMPointerType(i8Type, sourceAddrSpace) }
        let sizeType = GetSizetLLVMType()
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(sourcePtrTy)
        overloadedTypes.add(sizeType)
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(baseObject, ArenaCGType.GetRefType(GetLLVMContext()), name: "gcwrite.struct.base"))
        args.add(CreatePointerCast(dest, destPtrTy, name: "gcwrite.struct.dest"))
        args.add(CreatePointerCast(source, sourcePtrTy, name: "gcwrite.struct.source"))
        args.add(CreateZExtOrTrunc(size, sizeType, name: "gcwrite.struct.size"))
        CheckNoWriteBarrierRec()
        let name = match (writeKind) {
            case ModalWriteKind.ORDINARY => "llvm.cj.gcwrite.struct"
            case _ => "llvm.cj.maybe.local.write.struct"
        }
        let call = CreateIntrinsicCallNoInvoke(name, overloadedTypes, args)
        SetAggTypeMetadata(call, structType)
        if (let ModalWriteKind.ORDINARY <- writeKind) { SetHeapSlotMetadata(call, baseObject, dest) }
        return call
    }

    // Struct barriers copy bytes from a source address. A first-class aggregate
    // (e.g. the SSA String of a local string literal, CreateLocalStringLiteral) has no address,
    // so it is spilled to an entry slot first; an addrspacecast of the value itself is invalid IR.
    internal func MaterializeAggSource(source: LLVMValueRef): LLVMValueRef {
        let ty = unsafe { LLVMTypeOf(source) }
        if (ty.isNull() || unsafe { LLVMGetTypeKind(ty) } == BUILDER_LLVM_POINTER_TYPE_KIND) { return source }
        let slot = CreateEntryAlloca(ty, name: "gcwrite.agg.spill")
        CreateStore(source, slot)
        return slot
    }

    // Classify the storage being copied. A byte-backed enum and a VArray of
    // managed references both have LLVM array type.
    func StoreHeapPayload(payload: LLVMTypeRef, base: LLVMValueRef, dest: LLVMValueRef,
        source: LLVMValueRef, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        let size = GetSizeT(cgMod.GetTypeSize(payload))
        if (IsTypeContainsRef(payload)) {
            return CallGCWriteAgg(payload, ArrayList<LLVMValueRef>([base, dest, source, size]), writeKind: writeKind)
        }
        let address = MaterializeAggSource(source)
        let kind = unsafe { LLVMGetTypeKind(payload) }
        if (kind == BUILDER_LLVM_STRUCT_TYPE_KIND || kind == BUILDER_LLVM_ARRAY_TYPE_KIND) {
            CopyNoRefOrMemCpy(payload, dest, address, size)
            return LLVMNullValue()
        }
        let align = cgMod.GetABITypeAlignment(payload)
        return CreateMemCpy(dest, align, address, align, size)
    }

    public func CallGCWriteAgg(structType: LLVMTypeRef, args: ArrayList<LLVMValueRef>,
        sourceBase!: Option<LLVMValueRef> = None, untrustedRef!: Option<Bool> = None,
        writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        CJC_ASSERT(args.size == 4)
        let sizeValue = args[3]
        let sizeType = unsafe { LLVMTypeOf(sizeValue) }
        if (!sizeType.isNull() && unsafe { LLVMGetTypeKind(sizeType) } == 8 &&
            unsafe { LLVMIsAInstruction(sizeValue) }.isNull() && unsafe { LLVMIsAArgument(sizeValue) }.isNull() &&
            unsafe { LLVMConstIntGetZExtValue(sizeValue) } == 0u64) {
            return LLVMNullValue()
        }
        // Both the write barrier and Wasm box initialization need plain source slots.
        let address = MaterializeAggSource(args[2])
        let resolvedUntrusted = untrustedRef ?? { =>
            if (let Some(expr) <- chirExpr) {
                if (expr.OperandCount() > 0) {
                    if (let Some(opTy) <- expr.Operand(0).GetType()) {
                        return IsUntrustedRefCHIRType(opTy)
                    }
                }
            }
            return false
        }()
        let source = ReadManagedAggregateSourceIfNeeded(address, structType, sizeValue, sourceBase: sourceBase,
            untrustedRef: resolvedUntrusted)
        if (let ModalWriteKind.ORDINARY <- writeKind && GetCGContext().GetCompileOptions().target.IsWasm() &&
            DirectCalleeName(args[0]) == MALLOC_OBJECT_INTRINSIC_NAME &&
            unsafe { LLVMSelfhostIsConstantInt(sizeValue) } != 0 &&
            unsafe { LLVMConstIntGetZExtValue(sizeValue) } == cgMod.GetTypeSize(structType) &&
            InitializeWasmBox(structType, source, args[0], args[1])) {
            return unsafe { LLVMGetLastInstruction(GetInsertBlock()) }
        }
        return CallGCWriteStruct(args[0], args[1], source, sizeValue, structType, writeKind: writeKind)
    }

    public func CallGCReadStruct(dest: LLVMValueRef, baseObject: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef, structType: LLVMTypeRef, untrustedRef!: Bool = false): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let destRawTy = unsafe { LLVMTypeOf(dest) }
        let destAddrSpace = if (!destRawTy.isNull() && unsafe { LLVMGetTypeKind(destRawTy) } == 12) {
            unsafe { LLVMGetPointerAddressSpace(destRawTy) }
        } else {
            0u32
        }
        let destPtrTy = unsafe { LLVMPointerType(i8Type, destAddrSpace) }
        let sourcePtrTy = unsafe { LLVMPointerType(i8Type, 1u32) }
        let sizeType = GetSizetLLVMType()
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(sizeType)
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(dest, destPtrTy, name: "gcread.struct.dest"))
        args.add(CreatePointerCast(baseObject, ArenaCGType.GetRefType(GetLLVMContext()), name: "gcread.struct.base"))
        args.add(CreatePointerCast(source, sourcePtrTy, name: "gcread.struct.source"))
        args.add(CreateZExtOrTrunc(size, sizeType, name: "gcread.struct.size"))
        CheckNoReadBarrierRec()
        let call = CreateIntrinsicCallNoInvoke("llvm.cj.gcread.struct", overloadedTypes, args)
        SetAggTypeMetadata(call, structType)
        SetHeapSlotMetadata(call, baseObject, source)
        AttachUntrustedRefIfNeeded(call, untrustedRef)
        return call
    }

    public func CallGCReadAgg(structType: LLVMTypeRef, args: ArrayList<LLVMValueRef>,
        untrustedRef!: Bool = false): LLVMValueRef {
        CJC_ASSERT(args.size == 4)
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let destRawTy = unsafe { LLVMTypeOf(args[0]) }
        let destAddrSpace = if (!destRawTy.isNull() && unsafe { LLVMGetTypeKind(destRawTy) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
            unsafe { LLVMGetPointerAddressSpace(destRawTy) }
        } else {
            0u32
        }
        let destPtrTy = unsafe { LLVMPointerType(i8Type, destAddrSpace) }
        let sourceRawTy = unsafe { LLVMTypeOf(args[2]) }
        let sourceAddrSpace = if (!sourceRawTy.isNull() &&
            unsafe { LLVMGetTypeKind(sourceRawTy) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
            unsafe { LLVMGetPointerAddressSpace(sourceRawTy) }
        } else {
            0u32
        }
        let sourcePtrTy = unsafe { LLVMPointerType(i8Type, sourceAddrSpace) }
        let sizeType = GetSizetLLVMType()
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(sizeType)
        let fixedArgs = ArrayList<LLVMValueRef>()
        fixedArgs.add(CreatePointerCast(args[0], destPtrTy, name: "gcread.agg.dest"))
        fixedArgs.add(CreatePointerCast(args[1], ArenaCGType.GetRefType(GetLLVMContext()), name: "gcread.agg.base"))
        fixedArgs.add(CreatePointerCast(args[2], sourcePtrTy, name: "gcread.agg.source"))
        fixedArgs.add(CreateZExtOrTrunc(args[3], sizeType, name: "gcread.agg.size"))
        CheckNoReadBarrierRec()
        let call = CreateIntrinsicCallNoInvoke("llvm.cj.gcread.struct", overloadedTypes, fixedArgs)
        SetAggTypeMetadata(call, structType)
        SetHeapSlotMetadata(call, args[1], args[2])
        AttachUntrustedRefIfNeeded(call, untrustedRef)
        return call
    }

    public func IsTypeContainsRef(llvmTy: LLVMTypeRef): Bool {
        if (llvmTy.isNull()) {
            return false
        }
        let cgCtx = GetCGContext()
        if (let Some(cached) <- cgCtx.GetTypeContainsRef(llvmTy)) {
            return cached
        }
        let kind = unsafe { LLVMGetTypeKind(llvmTy) }
        if (kind == BUILDER_LLVM_STRUCT_TYPE_KIND && unsafe { LLVMIsOpaqueStruct(llvmTy) } != 0) {
            return false
        }
        var result = false
        if (kind == BUILDER_LLVM_POINTER_TYPE_KIND) {
            result = unsafe { LLVMGetPointerAddressSpace(llvmTy) } == 1u32
        } else if (kind == BUILDER_LLVM_STRUCT_TYPE_KIND) {
            let elementCount = unsafe { LLVMCountStructElementTypes(llvmTy) }
            var idx: UInt32 = 0
            while (idx < elementCount) {
                if (IsTypeContainsRef(unsafe { LLVMStructGetTypeAtIndex(llvmTy, idx) })) {
                    result = true
                    break
                }
                idx++
            }
        } else if (kind == BUILDER_LLVM_ARRAY_TYPE_KIND) {
            result = unsafe { LLVMGetArrayLength(llvmTy) } != 0u32 &&
                IsTypeContainsRef(unsafe { LLVMGetElementType(llvmTy) })
        } else if (kind == BUILDER_LLVM_VECTOR_TYPE_KIND || kind == BUILDER_LLVM_SCALABLE_VECTOR_TYPE_KIND) {
            result = IsTypeContainsRef(unsafe { LLVMGetElementType(llvmTy) })
        }
        cgCtx.SetTypeContainsRef(llvmTy, result)
        return result
    }
}
