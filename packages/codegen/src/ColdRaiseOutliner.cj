package cjcj::codegen

import std.collection.*
import cjcj::chir.Type
import cjcj::option.{OptimizationLevel, enumIndex}

foreign func LLVMBasicBlockAsValue(block: LLVMBasicBlockRef): LLVMValueRef
foreign func LLVMInstructionGetDebugLoc(inst: LLVMValueRef): LLVMMetadataRef
foreign func LLVMDILocationGetLine(location: LLVMMetadataRef): UInt32
foreign func LLVMDILocationGetColumn(location: LLVMMetadataRef): UInt32
foreign func LLVMPointerTypeIsOpaque(ty: LLVMTypeRef): Int32
foreign func LLVMGetGC(fn: LLVMValueRef): CString

// llvm-c/Core.h LLVMOpcode / LLVMTypeKind values used by the cold raise outliner.
private const COLD_RAISE_OPCODE_UNREACHABLE: Int32 = 7
private const COLD_RAISE_OPCODE_LOAD: Int32 = 27
private const COLD_RAISE_OPCODE_STORE: Int32 = 28
private const COLD_RAISE_OPCODE_BITCAST: Int32 = 41
private const COLD_RAISE_OPCODE_PHI: Int32 = 44
private const COLD_RAISE_OPCODE_CALL: Int32 = 45
private const COLD_RAISE_OPCODE_LANDINGPAD: Int32 = 59
private const COLD_RAISE_TYPE_HALF: Int32 = 1
private const COLD_RAISE_TYPE_FLOAT: Int32 = 2
private const COLD_RAISE_TYPE_DOUBLE: Int32 = 3
private const COLD_RAISE_TYPE_INTEGER: Int32 = 8
private const COLD_RAISE_TYPE_POINTER: Int32 = 12
private const COLD_RAISE_TYPE_STRUCT: Int32 = 10
private const COLD_RAISE_TYPE_METADATA: Int32 = 14
private const COLD_RAISE_TYPE_BFLOAT: Int32 = 18
// Malloc + constructor + throw: anything smaller is not worth a call frame.
private const COLD_RAISE_MIN_CALLS: Int64 = 3
// Counted on unoptimized codegen IR, and every non-debug hot instruction
// counts, including the casts, phis, branches and returns InlineCost treats as
// free. inlinehint only lifts the O2 threshold from 225 to 325 at about 5 per
// costed instruction, so the bodies it newly admits are a few dozen
// instructions. 256 keeps several times that for checked accessors such as
// Matrix.[](Int64,Int64) and stops tagging larger leaves, whose call sites
// would only run the cost analysis further before giving up. Untuned: no
// accessor was measured against it.
private const COLD_EXIT_HINT_MAX_HOT_INSTS: Int64 = 256

// The cap as the rest of the package sees it; the constant stays file-private.
func ColdExitHintMaxHotInsts(): Int64 {
    return COLD_EXIT_HINT_MAX_HOT_INSTS
}

/**
 * Moves user raise paths out of hot functions. A candidate is a single block,
 * not the entry block, whose terminator is `unreachable` directly preceded by a
 * plain `call` to the cj throw intrinsic. Such a block has no successors, so no
 * value it defines escapes it, and it contains no invoke (an invoke would be its
 * terminator), so it has no local landing pad: raise paths inside try/catch are
 * emitted as invokes and are never outlined.
 *
 * The block is spliced into an internal `gc "cangjie"` helper marked
 * cold/noinline/noreturn (the same recipe as the runtime exception helpers at
 * IRBuilder.cj:6063-6095), so StringBuilder/exception constructor statepoints
 * stay ordinary safepoints of a managed frame. Live-in scalars and GC base
 * references become parameters; region-private entry allocas are recreated in
 * the helper. Anything else (derived references, parent stack addresses,
 * aggregates, shared allocas) keeps the block in place.
 *
 * Debug info and stack traces. displayLineInfo defaults to true, so default O2
 * builds run with a line-info DIBuilder and the parent owns a DISubprogram; the
 * pass deliberately still runs there (only full -g and coverage opt out). The
 * moved instructions cannot keep parent-scoped locations (the verifier rejects a
 * !dbg whose subprogram is not the enclosing function's), and dbg intrinsics are
 * dropped. Instead:
 *  - parent has a DISubprogram and the throw has a location: the helper gets an
 *    artificial, line-only DISubprogram (DIBuilder.CreateColdHelperSubprogram,
 *    same file as the parent, empty name like every line-info-only subprogram)
 *    and every moved instruction is re-scoped to the throw's line:column in it.
 *    The replacing call in the parent carries the original throw location. A
 *    stack trace therefore shows the helper frame (<parent>.cold.raise.N) at the
 *    throw line, then the parent frame at the same line, the same shape as the
 *    `.cold.` runtime exception helpers at IRBuilder.cj:6063-6095 plus a
 *    correct line for the helper frame itself.
 *  - otherwise (no line info): the helper has no DISubprogram and no !dbg, exactly
 *    like the IRBuilder `.cold.` helpers; the parent frame keeps the throw line.
 */
public func OutlineColdRaiseBlocks(cgMod: CGModule, rawFunction: LLVMValueRef): Int64 {
    let options = cgMod.GetCGContext().GetCompileOptions()
    // displayLineInfo is intentionally not a gate: line info is handled by
    // ColdRaiseHelperSubprogram, so default O2 builds keep the outlining.
    if (enumIndex(options.optimizationLevel) < enumIndex(OptimizationLevel.O2) || options.enableCompileDebug ||
        options.enableCoverage) {
        return 0
    }
    let outlined = OutlineColdRaiseBlocksUnchecked(cgMod, rawFunction)
    let _ = MarkColdExitAccessorInlineHint(rawFunction)
    return outlined
}

/**
 * A CHIR function that returns Nothing cannot return normally. When it is also
 * NO_INLINE it is a throw boundary: either a raise-only helper body-checked by
 * ArenaFunctionInline.HasThrowBoundary or a `.throw.` helper built by
 * ArenaFunctionInline.OutlineThrowConstruction. Such helpers get the same
 * noreturn + cold recipe as the IRBuilder `.cold.` runtime exception helpers,
 * so callers see their call blocks as cold exits (CJ InlineCost skips
 * unreachable-terminated successors once SimplifyCFG cuts the dead `ret`
 * path after a noreturn call) and BranchProbabilityInfo weights the branch
 * into them as unlikely without explicit !prof metadata. Foreign functions
 * keep their declared C contract.
 */
public func IsColdNoReturnSignature(noInline: Bool, isForeign: Bool, returnType: Option<Type>): Bool {
    if (!noInline || isForeign) {
        return false
    }
    if (let Some(ty) <- returnType) {
        return ty.IsNothing()
    }
    return false
}

// A call on the hot path that keeps a function an accessor leaf: an LLVM
// intrinsic other than allocation. Calls to noreturn functions are cold exits.
private func IsHotPathIntrinsicCall(callee: LLVMValueRef): Bool {
    let name = ColdRaiseValueName(callee)
    return name.startsWith("llvm.") && !name.startsWith("llvm.cj.malloc")
}

/**
 * Tags small checked accessors with inlinehint (inline threshold 225 -> 325 at
 * O2). A function qualifies when it is not noinline, has at least one cold exit
 * (an unreachable-terminated block or a call to a noreturn function), every
 * other call is a non-allocating intrinsic, it contains no invoke, and its
 * remaining hot-path instructions fit COLD_EXIT_HINT_MAX_HOT_INSTS. Cold
 * blocks are not counted: the cangjie-pipeline InlineCost skips them too.
 * Only the inline threshold changes; the IR is untouched.
 */
func MarkColdExitAccessorInlineHint(rawFunction: LLVMValueRef): Bool {
    if (rawFunction.isNull() || unsafe { LLVMIsDeclaration(rawFunction) } != 0 ||
        HasAttributeAtIndex(rawFunction, UInt32.Max, "noinline") ||
        HasAttributeAtIndex(rawFunction, UInt32.Max, "inlinehint")) {
        return false
    }
    var hotInsts: Int64 = 0
    var coldExits: Int64 = 0
    var block = unsafe { LLVMGetFirstBasicBlock(rawFunction) }
    while (!block.isNull()) {
        let terminator = unsafe { LLVMGetBasicBlockTerminator(block) }
        if (!terminator.isNull() && unsafe { LLVMGetInstructionOpcode(terminator) } == COLD_RAISE_OPCODE_UNREACHABLE) {
            coldExits++
            block = unsafe { LLVMGetNextBasicBlock(block) }
            continue
        }
        var inst = unsafe { LLVMGetFirstInstruction(block) }
        while (!inst.isNull()) {
            if (!unsafe { LLVMIsAInvokeInst(inst) }.isNull()) {
                return false
            }
            if (!IsColdRaiseDebugIntrinsic(inst)) {
                var hot = true
                if (!unsafe { LLVMIsACallInst(inst) }.isNull()) {
                    let callee = unsafe { LLVMGetCalledValue(inst) }
                    if (callee.isNull() || unsafe { LLVMIsAFunction(callee) }.isNull()) {
                        return false
                    }
                    if (HasAttributeAtIndex(callee, UInt32.Max, "noreturn")) {
                        coldExits++
                        hot = false
                    } else if (!IsHotPathIntrinsicCall(callee)) {
                        return false
                    }
                }
                if (hot) {
                    hotInsts++
                    if (hotInsts > ColdExitHintMaxHotInsts()) {
                        return false
                    }
                }
            }
            inst = unsafe { LLVMGetNextInstruction(inst) }
        }
        block = unsafe { LLVMGetNextBasicBlock(block) }
    }
    if (coldExits == 0) {
        return false
    }
    AddFnAttr(rawFunction, "inlinehint")
    return true
}

func OutlineColdRaiseBlocksUnchecked(cgMod: CGModule, rawFunction: LLVMValueRef): Int64 {
    if (rawFunction.isNull() || unsafe { LLVMIsDeclaration(rawFunction) } != 0) {
        return 0
    }
    let entry = unsafe { LLVMGetEntryBasicBlock(rawFunction) }
    let candidates = ArrayList<(LLVMBasicBlockRef, LLVMValueRef)>()
    var block = unsafe { LLVMGetFirstBasicBlock(rawFunction) }
    while (!block.isNull()) {
        if (block.toUIntNative() != entry.toUIntNative()) {
            let throwCall = FindColdRaiseThrow(block)
            if (!throwCall.isNull()) {
                candidates.add((block, throwCall))
            }
        }
        block = unsafe { LLVMGetNextBasicBlock(block) }
    }
    var outlined: Int64 = 0
    for ((candidate, throwCall) in candidates) {
        if (TryOutlineColdRaiseBlock(cgMod, rawFunction, candidate, throwCall, outlined)) {
            outlined++
        }
    }
    return outlined
}

private func ColdRaiseValueName(value: LLVMValueRef): String {
    if (value.isNull()) {
        return ""
    }
    return LLVMCStringToString(unsafe { LLVMGetValueName(value) }) ?? ""
}

private func ColdRaiseCalleeName(call: LLVMValueRef): String {
    return ColdRaiseValueName(unsafe { LLVMGetCalledValue(call) })
}

private func IsColdRaiseDebugIntrinsic(inst: LLVMValueRef): Bool {
    return !unsafe { LLVMIsACallInst(inst) }.isNull() && ColdRaiseCalleeName(inst).startsWith("llvm.dbg.")
}

private func IsColdRaiseThrowCall(inst: LLVMValueRef): Bool {
    return !inst.isNull() && !unsafe { LLVMIsACallInst(inst) }.isNull() &&
        ColdRaiseCalleeName(inst).endsWith("cj.throw.exception")
}

// Returns the throw call of a cold raise block, or null when the block does not qualify.
func FindColdRaiseThrow(block: LLVMBasicBlockRef): LLVMValueRef {
    let terminator = unsafe { LLVMGetBasicBlockTerminator(block) }
    if (terminator.isNull() || unsafe { LLVMGetInstructionOpcode(terminator) } != COLD_RAISE_OPCODE_UNREACHABLE) {
        return LLVMNullValue()
    }
    var calls: Int64 = 0
    var last = LLVMNullValue()
    var inst = unsafe { LLVMGetFirstInstruction(block) }
    while (!inst.isNull() && inst.toUIntNative() != terminator.toUIntNative()) {
        let opcode = unsafe { LLVMGetInstructionOpcode(inst) }
        if (opcode == COLD_RAISE_OPCODE_PHI || opcode == COLD_RAISE_OPCODE_LANDINGPAD) {
            return LLVMNullValue()
        }
        if (!IsColdRaiseDebugIntrinsic(inst)) {
            if (opcode == COLD_RAISE_OPCODE_CALL) {
                calls++
            }
            last = inst
        }
        inst = unsafe { LLVMGetNextInstruction(inst) }
    }
    if (calls < COLD_RAISE_MIN_CALLS || !IsColdRaiseThrowCall(last)) {
        return LLVMNullValue()
    }
    return last
}

private func IsInBlock(value: LLVMValueRef, block: LLVMBasicBlockRef): Bool {
    return !unsafe { LLVMIsAInstruction(value) }.isNull() &&
        unsafe { LLVMGetInstructionParent(value) }.toUIntNative() == block.toUIntNative()
}

private func IsManagedBasePointerType(ty: LLVMTypeRef): Bool {
    if (unsafe { LLVMGetTypeKind(ty) } != COLD_RAISE_TYPE_POINTER ||
        unsafe { LLVMGetPointerAddressSpace(ty) } != 1u32 ||
        unsafe { LLVMPointerTypeIsOpaque(ty) } != 0) {
        return false
    }
    let elemTy = unsafe { LLVMGetElementType(ty) }
    return !elemTy.isNull() && unsafe { LLVMGetTypeKind(elemTy) } == COLD_RAISE_TYPE_INTEGER &&
        unsafe { LLVMGetIntTypeWidth(elemTy) } == 8u32
}

private func FindParamIndex(rawFunction: LLVMValueRef, value: LLVMValueRef): Int64 {
    let count = unsafe { LLVMCountParams(rawFunction) }
    var idx: UInt32 = 0u32
    while (idx < count) {
        if (unsafe { LLVMGetParam(rawFunction, idx) }.toUIntNative() == value.toUIntNative()) {
            return Int64(idx)
        }
        idx++
    }
    return -1
}

private func IsRecordMutThisParam(rawFunction: LLVMValueRef, paramIdx: Int64): Bool {
    if (!HasAttributeAtIndex(rawFunction, UInt32.Max, STRUCT_MUT_FUNC_ATTR)) {
        return false
    }
    let thisIdx: Int64 = if (HasAttributeAtIndex(rawFunction, 1u32, "sret")) { 1 } else { 0 }
    return paramIdx == thisIdx
}

private func HasCangjieGC(rawFunction: LLVMValueRef): Bool {
    if (rawFunction.isNull()) {
        return false
    }
    return (LLVMCStringToString(unsafe { LLVMGetGC(rawFunction) }) ?? "") == "cangjie"
}

private func ParentAllowsABIForwardedNoAlias(rawFunction: LLVMValueRef): Bool {
    return HasCangjieGC(rawFunction) &&
        !HasAttributeAtIndex(rawFunction, UInt32.Max, CFUNC_ATTR) &&
        !HasAttributeAtIndex(rawFunction, UInt32.Max, C2CJ_ATTR) &&
        !HasAttributeAtIndex(rawFunction, UInt32.Max, CJ2C_ATTR) &&
        !HasAttributeAtIndex(rawFunction, UInt32.Max, "pkg_c_wrapper") &&
        !HasAttributeAtIndex(rawFunction, UInt32.Max, CJSTUB_ATTR)
}

// A live-in may cross the call boundary only when the helper sees the same
// value with the same GC meaning: scalars, canonical `i8 addrspace(1)*` base
// references (never a `record_mut` derived `this`), and non-sret/non-byval
// `addrspace(0)` pointer arguments.
// CJIRVerifier::visitFunction requires every `addrspace(1)*` parameter of a
// non-`record_mut` `gc "cangjie"` function to be strictly `i8 addrspace(1)*`.
private func IsTransferableLiveIn(rawFunction: LLVMValueRef, value: LLVMValueRef): Bool {
    let ty = unsafe { LLVMTypeOf(value) }
    let kind = unsafe { LLVMGetTypeKind(ty) }
    if (kind == COLD_RAISE_TYPE_INTEGER || kind == COLD_RAISE_TYPE_HALF || kind == COLD_RAISE_TYPE_FLOAT ||
        kind == COLD_RAISE_TYPE_DOUBLE || kind == COLD_RAISE_TYPE_BFLOAT) {
        return true
    }
    if (kind != COLD_RAISE_TYPE_POINTER) {
        return false
    }
    let addrSpace = unsafe { LLVMGetPointerAddressSpace(ty) }
    let isArgument = !unsafe { LLVMIsAArgument(value) }.isNull()
    if (addrSpace == 0u32) {
        if (!isArgument) {
            return false
        }
        let paramIdx = FindParamIndex(rawFunction, value)
        if (paramIdx < 0) {
            return false
        }
        let attrIdx = UInt32(paramIdx) + 1u32
        return !HasAttributeAtIndex(rawFunction, attrIdx, "sret") &&
            !HasAttributeAtIndex(rawFunction, attrIdx, "byval")
    }
    if (!IsManagedBasePointerType(ty)) {
        return false
    }
    if (isArgument) {
        let paramIdx = FindParamIndex(rawFunction, value)
        return paramIdx >= 0 && !IsRecordMutThisParam(rawFunction, paramIdx)
    }
    // Loads and calls produce base references; GEP/cast results may be derived.
    let opcode = unsafe { LLVMGetInstructionOpcode(value) }
    return opcode == COLD_RAISE_OPCODE_LOAD || opcode == COLD_RAISE_OPCODE_CALL
}

private func IsEntryInitCall(user: LLVMValueRef): Bool {
    if (unsafe { LLVMIsACallInst(user) }.isNull()) {
        return false
    }
    let name = ColdRaiseCalleeName(user)
    // Exact names: llvm.cj.memset (IRBuilder.cj CJ_MEMSET_INTRINSIC_NAME, possibly
    // with an overload suffix) and the generic llvm.memset.* intrinsics.
    return name == "llvm.cj.memset" || name.startsWith("llvm.cj.memset.") || name.startsWith("llvm.memset.") ||
        name.startsWith("llvm.lifetime.")
}

// The alloca must not carry any value into the raise block: outside the block it
// may only be initialized (null/zero constant store, memset, lifetime markers), and only
// in its own (entry allocas) block. A constant store on the normal path is a
// real assignment (`var x = 1; ...; x = 2; throw E("${x}")`) and blocks outlining.
private func IsRaisePrivateAlloca(alloca: LLVMValueRef, block: LLVMBasicBlockRef): Bool {
    let home = unsafe { LLVMGetInstructionParent(alloca) }
    var use = unsafe { LLVMGetFirstUse(alloca) }
    while (!use.isNull()) {
        let user = unsafe { LLVMGetUser(use) }
        use = unsafe { LLVMGetNextUse(use) }
        if (IsInBlock(user, block)) {
            continue
        }
        if (!IsInBlock(user, home)) {
            return false
        }
        let opcode = unsafe { LLVMGetInstructionOpcode(user) }
        if (opcode == COLD_RAISE_OPCODE_STORE) {
            let stored = unsafe { LLVMGetOperand(user, 0u32) }
            // The helper's fresh alloca is only null/zero initialized, so only a
            // null/zero constant store may be left behind; anything else
            // (instructions, arguments, non-null constants) would be dropped.
            if (stored.toUIntNative() == alloca.toUIntNative() || unsafe { LLVMIsNull(stored) } != 1) {
                return false
            }
            continue
        }
        if (IsEntryInitCall(user)) {
            continue
        }
        if (opcode != COLD_RAISE_OPCODE_BITCAST) {
            return false
        }
        var castUse = unsafe { LLVMGetFirstUse(user) }
        while (!castUse.isNull()) {
            let castUser = unsafe { LLVMGetUser(castUse) }
            castUse = unsafe { LLVMGetNextUse(castUse) }
            if (!IsEntryInitCall(castUser) || !IsInBlock(castUser, home)) {
                return false
            }
        }
    }
    return true
}

// Empty-struct slots (e.g. the shared %Unit.Type sret scratch of Unit calls)
// hold no bytes, so a fresh slot in the helper is indistinguishable.
private func IsDataFreeAlloca(alloca: LLVMValueRef): Bool {
    let allocated = unsafe { LLVMGetAllocatedType(alloca) }
    return unsafe { LLVMGetTypeKind(allocated) } == COLD_RAISE_TYPE_STRUCT &&
        unsafe { LLVMCountStructElementTypes(allocated) } == 0u32
}

private func IndexOfValue(values: ArrayList<LLVMValueRef>, value: LLVMValueRef): Int64 {
    for (i in 0..values.size) {
        if (values[i].toUIntNative() == value.toUIntNative()) {
            return i
        }
    }
    return -1
}

// Returns the helper's artificial DISubprogram, or null when the parent carries no
// line info (no DIBuilder, no parent DISubprogram, or an unlocated throw).
private func ColdRaiseHelperSubprogram(cgMod: CGModule, parent: LLVMValueRef, helper: LLVMValueRef,
    throwLoc: LLVMMetadataRef): LLVMMetadataRef {
    let parentSubprogram = unsafe { LLVMGetSubprogram(parent) }
    if (throwLoc.isNull() || parentSubprogram.isNull()) {
        return LLVMNullMetadata()
    }
    if (let Some(diBuilder) <- cgMod.GetDIBuilder()) {
        return diBuilder.CreateColdHelperSubprogram(helper, parentSubprogram,
            unsafe { LLVMDILocationGetLine(throwLoc) })
    }
    return LLVMNullMetadata()
}

private func ColdRaiseFunctionType(context: LLVMContextRef, params: ArrayList<LLVMValueRef>): LLVMTypeRef {
    let voidType = unsafe { LLVMVoidTypeInContext(context) }
    if (params.isEmpty()) {
        return unsafe { LLVMFunctionType(voidType, CPointer<LLVMTypeRef>(), 0u32, 0) }
    }
    var functionType = LLVMNullType()
    try (storage = LibC.malloc<LLVMTypeRef>(count: params.size).asResource()) {
        for (i in 0..params.size) {
            unsafe { (storage.value + i).write(LLVMTypeOf(params[i])) }
        }
        functionType = unsafe { LLVMFunctionType(voidType, storage.value, UInt32(params.size), 0) }
    }
    return functionType
}

func TryOutlineColdRaiseBlock(cgMod: CGModule, rawFunction: LLVMValueRef, block: LLVMBasicBlockRef,
    throwCall: LLVMValueRef, index: Int64): Bool {
    // 1. Classify every operand defined outside the block.
    let liveIns = ArrayList<LLVMValueRef>()
    let allocas = ArrayList<LLVMValueRef>()
    let terminator = unsafe { LLVMGetBasicBlockTerminator(block) }
    var inst = unsafe { LLVMGetFirstInstruction(block) }
    while (!inst.isNull() && inst.toUIntNative() != terminator.toUIntNative()) {
        if (!IsColdRaiseDebugIntrinsic(inst)) {
            let count = unsafe { LLVMGetNumOperands(inst) }
            for (i in 0..Int64(count)) {
                let operand = unsafe { LLVMGetOperand(inst, UInt32(i)) }
                if (operand.isNull() || IsInBlock(operand, block)) {
                    continue
                }
                if (unsafe { LLVMGetTypeKind(LLVMTypeOf(operand)) } == COLD_RAISE_TYPE_METADATA) {
                    return false
                }
                let isArgument = !unsafe { LLVMIsAArgument(operand) }.isNull()
                let isInstruction = !unsafe { LLVMIsAInstruction(operand) }.isNull()
                if (!isArgument && !isInstruction) {
                    continue // constants, globals and functions are module-wide
                }
                if (!unsafe { LLVMIsAAllocaInst(operand) }.isNull()) {
                    if (!IsDataFreeAlloca(operand) && !IsRaisePrivateAlloca(operand, block)) {
                        return false
                    }
                    if (IndexOfValue(allocas, operand) < 0) {
                        allocas.add(operand)
                    }
                    continue
                }
                if (!IsTransferableLiveIn(rawFunction, operand)) {
                    return false
                }
                if (IndexOfValue(liveIns, operand) < 0) {
                    liveIns.add(operand)
                }
            }
        }
        inst = unsafe { LLVMGetNextInstruction(inst) }
    }

    // 2. Create the helper with the runtime exception helper recipe.
    let llvmModule = unsafe { LLVMGetGlobalParent(rawFunction) }
    let context = unsafe { LLVMGetModuleContext(llvmModule) }
    let helperName = ColdRaiseValueName(rawFunction) + ".cold.raise." + index.toString()
    let helper = cgMod.GetOrInsertFunction(helperName, ColdRaiseFunctionType(context, liveIns))
    if (unsafe { LLVMCountBasicBlocks(helper) } != 0u32) {
        return false
    }
    AddLinkageTypeMetadata(helper, LLVMLinkage.Internal, false)
    SetCangjieGC(helper)
    cgMod.SetExceptionIntrinsicPersonality(helper)
    AddFnAttr(helper, "noinline")
    AddFnAttr(helper, "noreturn")
    AddFnAttr(helper, "cold")
    if (ParentAllowsABIForwardedNoAlias(rawFunction)) {
        for (i in 0..liveIns.size) {
            let liveIn = liveIns[i]
            let liveInTy = unsafe { LLVMTypeOf(liveIn) }
            if (!unsafe { LLVMIsAArgument(liveIn) }.isNull() &&
                unsafe { LLVMGetTypeKind(liveInTy) } == COLD_RAISE_TYPE_POINTER &&
                unsafe { LLVMGetPointerAddressSpace(liveInTy) } == 0u32) {
                let parentIdx = FindParamIndex(rawFunction, liveIn)
                if (parentIdx >= 0 && HasAttributeAtIndex(rawFunction, UInt32(parentIdx) + 1u32, "noalias")) {
                    AddParamAttr(helper, UInt32(i), "noalias")
                }
            }
        }
    }
    let throwLoc = unsafe { LLVMInstructionGetDebugLoc(throwCall) }
    let helperScope = ColdRaiseHelperSubprogram(cgMod, rawFunction, helper, throwLoc)
    let helperLoc = if (helperScope.isNull()) {
        LLVMNullMetadata()
    } else {
        unsafe {
            LLVMDIBuilderCreateDebugLocation(context, LLVMDILocationGetLine(throwLoc),
                LLVMDILocationGetColumn(throwLoc), helperScope, LLVMNullMetadata())
        }
    }

    try (parentBuilder = IRBuilder2(cgMod), helperBuilder = IRBuilder2(cgMod),
        unwindScope = CodeGenUnwindBlockScope(cgMod, LLVMNullBasicBlock())) {
        // Positioning before the throw adopts its parent-scoped DILocation;
        // positioning at a block end keeps it for the replacement call.
        parentBuilder.SetInsertPointBefore(throwCall)
        var stub = LLVMNullBasicBlock()
        try (name = unsafe { LibC.mallocCString("cold.raise") }.asResource()) {
            stub = unsafe { LLVMInsertBasicBlockInContext(context, block, name.value) }
        }
        unsafe { LLVMReplaceAllUsesWith(LLVMBasicBlockAsValue(block), LLVMBasicBlockAsValue(stub)) }

        // 3. Splice the raise block into the helper behind a fresh entry.
        var helperEntry = LLVMNullBasicBlock()
        try (name = unsafe { LibC.mallocCString("entry") }.asResource()) {
            helperEntry = unsafe { LLVMAppendBasicBlockInContext(context, helper, name.value) }
        }
        unsafe { LLVMMoveBasicBlockAfter(block, helperEntry) }
        helperBuilder.SetInsertPoint(helperEntry)
        let entryBr = helperBuilder.CreateBr(block)
        unsafe { LLVMInstructionSetDebugLoc(entryBr, LLVMNullMetadata()) }
        helperBuilder.SetInsertPointBefore(entryBr)
        let replacements = ArrayList<LLVMValueRef>()
        for (alloca in allocas) {
            let fresh = helperBuilder.CreateEntryAlloca(unsafe { LLVMGetAllocatedType(alloca) })
            replacements.add(fresh)
        }

        // 4. Remap operands, drop dbg intrinsics, re-scope parent locations.
        let dead = ArrayList<LLVMValueRef>()
        var moved = unsafe { LLVMGetFirstInstruction(block) }
        while (!moved.isNull()) {
            if (IsColdRaiseDebugIntrinsic(moved)) {
                dead.add(moved)
            } else {
                let count = unsafe { LLVMGetNumOperands(moved) }
                for (i in 0..Int64(count)) {
                    let operand = unsafe { LLVMGetOperand(moved, UInt32(i)) }
                    if (operand.isNull()) {
                        continue
                    }
                    let paramIndex = IndexOfValue(liveIns, operand)
                    if (paramIndex >= 0) {
                        unsafe { LLVMSetOperand(moved, UInt32(i), LLVMGetParam(helper, UInt32(paramIndex))) }
                        continue
                    }
                    let allocaIndex = IndexOfValue(allocas, operand)
                    if (allocaIndex >= 0) {
                        unsafe { LLVMSetOperand(moved, UInt32(i), replacements[allocaIndex]) }
                    }
                }
                unsafe { LLVMInstructionSetDebugLoc(moved, helperLoc) }
            }
            moved = unsafe { LLVMGetNextInstruction(moved) }
        }
        for (debugCall in dead) {
            unsafe { LLVMInstructionEraseFromParent(debugCall) }
        }

        // 5. The parent keeps only the call. It is a plain call: the block had no
        // landing pad, and the helper unwinds straight to the parent's caller.
        parentBuilder.SetInsertPoint(stub)
        let call = parentBuilder.CreateCallOrInvoke(helper, liveIns)
        // Required by the verifier once the helper owns a DISubprogram.
        if (!throwLoc.isNull()) {
            unsafe { LLVMInstructionSetDebugLoc(call, throwLoc) }
        }
        let _ = parentBuilder.CreateUnreachable()
    }
    // Same as the generated runtime exception helpers: they bypass CGFunction.Opt.
    CGFunction.AddZeroInitForStructWithRefField(cgMod, helper)
    return true
}
