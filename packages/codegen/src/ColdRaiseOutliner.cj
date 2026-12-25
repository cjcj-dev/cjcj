package cjcj::codegen

import std.collection.*
import std.sort.sort
import cjcj::option.{OptimizationLevel, enumIndex}

@When[os != "JS"]
foreign func LLVMBasicBlockAsValue(block: LLVMBasicBlockRef): LLVMValueRef
@When[os != "JS"]
foreign func LLVMInstructionGetDebugLoc(inst: LLVMValueRef): LLVMMetadataRef
@When[os != "JS"]
foreign func LLVMDILocationGetLine(location: LLVMMetadataRef): UInt32
@When[os != "JS"]
foreign func LLVMDILocationGetColumn(location: LLVMMetadataRef): UInt32
@When[os != "JS"]
foreign func LLVMGetGC(fn: LLVMValueRef): CString
@When[os != "JS"]
foreign func LLVMGetCalledFunctionType(call: LLVMValueRef): LLVMTypeRef
@When[os != "JS"]
foreign func LLVMRemoveBasicBlockFromParent(block: LLVMBasicBlockRef): Unit
@When[os != "JS"]
foreign func LLVMAppendExistingBasicBlock(fn: LLVMValueRef, block: LLVMBasicBlockRef): Unit
@When[os != "JS"]
foreign func LLVMIsAConstantInt(value: LLVMValueRef): LLVMValueRef
@When[os != "JS"]
foreign func LLVMGetVolatile(inst: LLVMValueRef): Int32
@When[os != "JS"]
foreign func LLVMGetOrdering(inst: LLVMValueRef): Int32
@When[os != "JS"]
foreign func LLVMIsInBounds(gep: LLVMValueRef): Int32
@When[os != "JS"]
foreign func LLVMGetInstructionCallConv(inst: LLVMValueRef): UInt32
@When[os != "JS"]
foreign func LLVMGetCallSiteAttributeCount(call: LLVMValueRef, idx: UInt32): UInt32
@When[os != "JS"]
foreign func LLVMGetCallSiteAttributes(call: LLVMValueRef, idx: UInt32, attrs: CPointer<LLVMAttributeRef>): Unit
@When[os != "JS"]
foreign func LLVMInstructionGetAllMetadataOtherThanDebugLoc(inst: LLVMValueRef, numEntries: CPointer<UIntNative>): LLVMValueMetadataEntry

// llvm-c/Core.h LLVMOpcode / LLVMTypeKind values used by the cold raise outliner.
private const COLD_RAISE_OPCODE_RET: Int32 = 1
private const COLD_RAISE_OPCODE_UNREACHABLE: Int32 = 7
private const COLD_RAISE_OPCODE_ALLOCA: Int32 = 26
private const COLD_RAISE_OPCODE_LOAD: Int32 = 27
private const COLD_RAISE_OPCODE_STORE: Int32 = 28
private const COLD_RAISE_OPCODE_GEP: Int32 = 29
private const COLD_RAISE_OPCODE_BITCAST: Int32 = 41
private const COLD_RAISE_OPCODE_ICMP: Int32 = 42
private const COLD_RAISE_OPCODE_PHI: Int32 = 44
private const COLD_RAISE_OPCODE_CALL: Int32 = 45
private const COLD_RAISE_OPCODE_EXTRACTVALUE: Int32 = 53
private const COLD_RAISE_OPCODE_LANDINGPAD: Int32 = 59
private const COLD_RAISE_OPCODE_ADDRSPACECAST: Int32 = 60
// LLVM 23 split LLVMBr (2) into LLVMUncondBr (70) and LLVMCondBr (71).
private const LLVM_UNCOND_BR_OPCODE: Int32 = 70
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
// Small acyclic cold-exit dispatchers (e.g. virtual method implementations
// delegating to a few module-local helpers after null/tag guards) can exceed
// the default O2 inline threshold (225) solely because their helpers inline
// bottom-up first, while still fitting comfortably under inlinehint's 325.
private const COLD_EXIT_DISPATCHER_MAX_HOT_INSTS: Int64 = 96
private const COLD_EXIT_DISPATCHER_MAX_CALLS: Int64 = 4
private const COLD_TRAMPOLINE_MAX_INSTS: Int64 = 6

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

// A call on the hot path that keeps a function an accessor leaf: an LLVM
// intrinsic other than allocation. Calls to noreturn functions are cold exits.
private func IsHotPathIntrinsicCall(callee: LLVMValueRef): Bool {
    let name = ColdRaiseValueName(callee)
    return name.startsWith("llvm.") && !name.startsWith("llvm.cj.malloc")
}

private func HasControlFlowCycle(rawFunction: LLVMValueRef): Bool {
    // 0 = unvisited, 1 = visiting (on stack), 2 = finished
    let state = HashMap<UIntNative, Int64>()
    let entry = unsafe { LLVMGetEntryBasicBlock(rawFunction) }
    if (entry.isNull()) { return false }
    let stack = ArrayList<(LLVMBasicBlockRef, UInt32)>()
    let entryKey = entry.toUIntNative()
    state[entryKey] = 1
    stack.add((entry, 0u32))
    while (!stack.isEmpty()) {
        let topIdx = stack.size - 1
        let (bb, nextSucc) = stack[topIdx]
        let term = unsafe { LLVMGetBasicBlockTerminator(bb) }
        let succCount = if (term.isNull()) { 0u32 } else { unsafe { LLVMGetNumSuccessors(term) } }
        if (nextSucc >= succCount) {
            state[bb.toUIntNative()] = 2
            stack.remove(at: topIdx)
            continue
        }
        stack[topIdx] = (bb, nextSucc + 1u32)
        let succ = unsafe { LLVMGetSuccessor(term, nextSucc) }
        if (succ.isNull()) { continue }
        let succKey = succ.toUIntNative()
        let succState = state.get(succKey) ?? 0
        if (succState == 1) { return true }
        if (succState == 0) {
            state[succKey] = 1
            stack.add((succ, 0u32))
        }
    }
    return false
}

/**
 * Tags small checked accessors and small acyclic cold-exit dispatchers with
 * inlinehint (inline threshold 225 -> 325 at O2). A leaf accessor qualifies
 * when it is not noinline, has at least one cold exit (an unreachable-terminated
 * block or a call to a noreturn function), every other call is a non-allocating
 * intrinsic, it contains no invoke, and its remaining hot-path instructions fit
 * COLD_EXIT_HINT_MAX_HOT_INSTS. A small acyclic dispatcher additionally allows
 * up to COLD_EXIT_DISPATCHER_MAX_CALLS direct calls to defined, non-self,
 * non-noinline, non-cold module helpers when its hot-path instructions fit
 * COLD_EXIT_DISPATCHER_MAX_HOT_INSTS and its CFG has no loops. Cold blocks are
 * not counted: the cangjie-pipeline InlineCost skips them too.
 * Only the inline threshold changes; the IR is untouched.
 */
func MarkColdExitAccessorInlineHint(rawFunction: LLVMValueRef): Bool {
    if (rawFunction.isNull() || unsafe { LLVMIsDeclaration(rawFunction) } != 0 ||
        HasAttributeAtIndex(rawFunction, UInt32.Max, "noinline") ||
        HasAttributeAtIndex(rawFunction, UInt32.Max, "inlinehint") ||
        HasAttributeAtIndex(rawFunction, UInt32.Max, "cold") ||
        HasAttributeAtIndex(rawFunction, UInt32.Max, "optsize") ||
        HasAttributeAtIndex(rawFunction, UInt32.Max, "minsize") ||
        HasAttributeAtIndex(rawFunction, UInt32.Max, "optnone")) {
        return false
    }
    var hotInsts: Int64 = 0
    var coldExits: Int64 = 0
    var directDefinedCalls: Int64 = 0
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
                        // Allow a small number of direct calls to module-local,
                        // non-recursive, non-noinline, non-cold helpers.
                        if (unsafe { LLVMIsDeclaration(callee) } != 0 ||
                            callee.toUIntNative() == rawFunction.toUIntNative() ||
                            HasAttributeAtIndex(callee, UInt32.Max, "noinline") ||
                            HasAttributeAtIndex(callee, UInt32.Max, "cold") ||
                            ColdRaiseValueName(callee).startsWith("llvm.")) {
                            return false
                        }
                        directDefinedCalls++
                        if (directDefinedCalls > COLD_EXIT_DISPATCHER_MAX_CALLS) {
                            return false
                        }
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
    if (directDefinedCalls > 0) {
        if (hotInsts > COLD_EXIT_DISPATCHER_MAX_HOT_INSTS || HasControlFlowCycle(rawFunction)) {
            return false
        }
    }
    AddFnAttr(rawFunction, "inlinehint")
    return true
}

// Re-run after all function bodies in the module are emitted so small acyclic
// cold-exit dispatchers whose helpers appear later in the module see their
// callees as defined functions rather than forward declarations.
func HintColdExitDispatchers(module: LLVMModuleRef): Unit {
    var fn = unsafe { LLVMGetFirstFunction(module) }
    while (!fn.isNull()) {
        let _ = MarkColdExitAccessorInlineHint(fn)
        fn = unsafe { LLVMGetNextFunction(fn) }
    }
}

private func IsColdExit(block: LLVMBasicBlockRef): Bool {
    let term = unsafe { LLVMGetBasicBlockTerminator(block) }
    if (term.isNull()) { return false }
    let opcode = unsafe { LLVMGetInstructionOpcode(term) }
    if (opcode == COLD_RAISE_OPCODE_UNREACHABLE) { return true }
    // CHIR ends an outlined throw with APPLY + EXIT. The ret becomes
    // unreachable only later, during CGFunction.RemoveUnreachableBlocks.
    if (opcode != COLD_RAISE_OPCODE_RET) { return false }
    var inst = unsafe { LLVMGetFirstInstruction(block) }
    while (inst.toUIntNative() != term.toUIntNative()) {
        if (!unsafe { LLVMIsACallInst(inst) }.isNull()) {
            let callee = unsafe { LLVMGetCalledValue(inst) }
            if (!unsafe { LLVMIsAFunction(callee) }.isNull() && HasAttributeAtIndex(callee, UInt32.Max, "cold") &&
                HasAttributeAtIndex(callee, UInt32.Max, "noreturn")) {
                return true
            }
        }
        inst = unsafe { LLVMGetNextInstruction(inst) }
    }
    return false
}

// Extract the underlying value tested by a conditional branch's icmp,
// unwrapping CHIR's `%eq = icmp eq i1 (%inner = icmp ...), true/false` wrapper
// and stripping GEP/load on a tag slot so Option<Ref> and Option<Scalar> checks
// against the same scrutinee match, while unrelated hot checks do not.
private func ExtractBranchTestedValue(branch: LLVMValueRef): LLVMValueRef {
    if (branch.isNull() || unsafe { LLVMGetNumOperands(branch) } < 1) { return LLVMNullValue() }
    var cond = unsafe { LLVMGetOperand(branch, 0u32) }
    if (cond.isNull() || unsafe { LLVMIsAInstruction(cond) }.isNull() ||
        unsafe { LLVMGetInstructionOpcode(cond) } != COLD_RAISE_OPCODE_ICMP) {
        return cond
    }
    var lhs = unsafe { LLVMGetOperand(cond, 0u32) }
    let rhs = unsafe { LLVMGetOperand(cond, 1u32) }
    // Unwrap `%Equal = icmp eq i1 %inner, true/false`
    if (!lhs.isNull() && !rhs.isNull() && !unsafe { LLVMIsAConstantInt(rhs) }.isNull() &&
        !unsafe { LLVMIsAInstruction(lhs) }.isNull() &&
        unsafe { LLVMGetInstructionOpcode(lhs) } == COLD_RAISE_OPCODE_ICMP) {
        cond = lhs
        lhs = unsafe { LLVMGetOperand(cond, 0u32) }
    }
    if (!lhs.isNull() && !unsafe { LLVMIsAInstruction(lhs) }.isNull() &&
        unsafe { LLVMGetInstructionOpcode(lhs) } == COLD_RAISE_OPCODE_LOAD) {
        let ptr = unsafe { LLVMGetOperand(lhs, 0u32) }
        if (!ptr.isNull() && !unsafe { LLVMIsAGetElementPtrInst(ptr) }.isNull()) {
            return unsafe { LLVMGetOperand(ptr, 0u32) }
        }
        return ptr
    }
    return lhs
}

private func MergeHasDifferingPhi(mergeBlock: LLVMBasicBlockRef, predA: LLVMBasicBlockRef,
    predB: LLVMBasicBlockRef): Bool {
    var inst = unsafe { LLVMGetFirstInstruction(mergeBlock) }
    while (!inst.isNull() && unsafe { LLVMGetInstructionOpcode(inst) } == COLD_RAISE_OPCODE_PHI) {
        let count = unsafe { LLVMCountIncoming(inst) }
        var valA = LLVMNullValue()
        var valB = LLVMNullValue()
        var foundA = false
        var foundB = false
        var i: UInt32 = 0u32
        while (i < count) {
            let bb = unsafe { LLVMGetIncomingBlock(inst, i) }
            if (bb.toUIntNative() == predA.toUIntNative()) {
                valA = unsafe { LLVMGetIncomingValue(inst, i) }
                foundA = true
            } else if (bb.toUIntNative() == predB.toUIntNative()) {
                valB = unsafe { LLVMGetIncomingValue(inst, i) }
                foundB = true
            }
            i++
        }
        if (foundA && foundB && valA.toUIntNative() != valB.toUIntNative()) {
            return true
        }
        inst = unsafe { LLVMGetNextInstruction(inst) }
    }
    return false
}

// CHIR lowers Option.getOrThrow() as a two-step check diamond:
//   pred:    br %isSome, label %some, label %recheck
//   some:    store ...; br label %merge
//   recheck: %isNone = ...; br %isNone, label %cold.raise, label %merge
// When SimplifyCFG folds pred -> recheck -> cold.raise, pred's branch survives
// and recheck's !prof is lost unless pred itself is also weighted cold toward
// recheck. Require that recheck tests the exact same scrutinee value as pred
// and that merge has no differing PHI values between recheck and otherSucc,
// preventing normal `if (cond) { x = 1 } else { if (err) throw }` from being
// mis-weighted as cold.
private func IsRedundantColdCheckTrampoline(predBranch: LLVMValueRef, candidate: LLVMBasicBlockRef,
    otherSucc: LLVMBasicBlockRef): Bool {
    let term = unsafe { LLVMGetBasicBlockTerminator(candidate) }
    if (term.isNull() || unsafe { LLVMSelfhostIsBranchInst(term) == 0 || LLVMGetNumSuccessors(term) != 2 }) {
        return false
    }
    let s0 = unsafe { LLVMGetSuccessor(term, 0u32) }
    let s1 = unsafe { LLVMGetSuccessor(term, 1u32) }
    let c0 = IsColdExit(s0)
    let c1 = IsColdExit(s1)
    if (c0 == c1) { return false }
    let nonColdSucc = if (c0) { s1 } else { s0 }
    if (otherSucc.toUIntNative() != nonColdSucc.toUIntNative()) {
        let otherTerm = unsafe { LLVMGetBasicBlockTerminator(otherSucc) }
        if (otherTerm.isNull() || unsafe { LLVMSelfhostIsBranchInst(otherTerm) == 0 || LLVMGetNumSuccessors(otherTerm) != 1 }) {
            return false
        }
        if (unsafe { LLVMGetSuccessor(otherTerm, 0u32) }.toUIntNative() != nonColdSucc.toUIntNative()) {
            return false
        }
    }
    if (MergeHasDifferingPhi(nonColdSucc, candidate, otherSucc)) { return false }
    let predTested = ExtractBranchTestedValue(predBranch)
    let candTested = ExtractBranchTestedValue(term)
    if (predTested.isNull() || candTested.isNull() ||
        predTested.toUIntNative() != candTested.toUIntNative()) {
        return false
    }
    var count: Int64 = 0
    var inst = unsafe { LLVMGetFirstInstruction(candidate) }
    while (!inst.isNull() && inst.toUIntNative() != term.toUIntNative()) {
        if (!IsColdRaiseDebugIntrinsic(inst)) {
            count++
            if (count > COLD_TRAMPOLINE_MAX_INSTS) { return false }
            let op = unsafe { LLVMGetInstructionOpcode(inst) }
            let pureCheck = op == COLD_RAISE_OPCODE_ICMP || op == COLD_RAISE_OPCODE_LOAD ||
                op == COLD_RAISE_OPCODE_GEP || op == COLD_RAISE_OPCODE_BITCAST ||
                op == COLD_RAISE_OPCODE_EXTRACTVALUE
            if (!pureCheck || (op == COLD_RAISE_OPCODE_LOAD && unsafe { LLVMGetVolatile(inst) } != 0)) {
                return false
            }
        }
        inst = unsafe { LLVMGetNextInstruction(inst) }
    }
    return true
}

// CHIR-inlined checks branch to throw blocks just like intrinsic checks, but
// only the latter have weights when the function body is first emitted.
private func WeightColdExit(ctx: CGContext, block: LLVMBasicBlockRef): Unit {
    let branch = unsafe { LLVMGetBasicBlockTerminator(block) }
    if (branch.isNull() || unsafe { LLVMSelfhostIsBranchInst(branch) == 0 || LLVMGetNumSuccessors(branch) != 2 }) {
        return
    }
    let s0 = unsafe { LLVMGetSuccessor(branch, 0u32) }
    let s1 = unsafe { LLVMGetSuccessor(branch, 1u32) }
    let coldTrue = IsColdExit(s0) || IsRedundantColdCheckTrampoline(branch, s0, s1)
    let coldFalse = IsColdExit(s1) || IsRedundantColdCheckTrampoline(branch, s1, s0)
    if (coldTrue == coldFalse || LLVMGetInstructionMetadata(ctx.GetLLVMContext(), branch, "prof").isSome()) {
        return
    }
    let weights = if (coldTrue) { ctx.GetColdTrueBranchWeightsMD() } else { ctx.GetColdFalseBranchWeightsMD() }
    LLVMSetInstructionMetadata(ctx.GetLLVMContext(), branch, "prof", weights)
}

func OutlineColdRaiseBlocksUnchecked(cgMod: CGModule, rawFunction: LLVMValueRef): Int64 {
    // CHIR may already have split the exception constructor into a cold
    // helper. Another outline adds a managed frame on the same cold path.
    if (rawFunction.isNull() || unsafe { LLVMIsDeclaration(rawFunction) } != 0 ||
        HasAttributeAtIndex(rawFunction, UInt32.Max, "cold")) {
        return 0
    }
    let entry = unsafe { LLVMGetEntryBasicBlock(rawFunction) }
    let candidates = ArrayList<(LLVMBasicBlockRef, LLVMValueRef)>()
    var block = unsafe { LLVMGetFirstBasicBlock(rawFunction) }
    while (!block.isNull()) {
        WeightColdExit(cgMod.GetCGContext(), block)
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
    let callee = unsafe { LLVMGetCalledValue(call) }
    // In opaque mode a bitcast can leave the declaration as the callee of a different signature.
    if (callee.isNull() || unsafe { LLVMIsAFunction(callee) }.isNull() ||
        unsafe { LLVMGetCalledFunctionType(call) }.toUIntNative() !=
            unsafe { LLVMGlobalGetValueType(callee) }.toUIntNative()) {
        return ""
    }
    return ColdRaiseValueName(callee)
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
    if (unsafe { LLVMGetPointerAddressSpace(ty) } != 1u32) {
        return false
    }
    // Opaque managed pointers have no pointee type. The argument and instruction
    // checks in IsTransferableLiveIn distinguish base references from derived ones.
    let canonical = unsafe { LLVMPointerType(LLVMInt8TypeInContext(LLVMGetTypeContext(ty)), 1u32) }
    return ty.toUIntNative() == canonical.toUIntNative()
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
// value with the same GC meaning: scalars, canonical AS1 base references
// (`ptr addrspace(1)` or `i8 addrspace(1)*`), and ordinary AS0 pointer arguments.
private func IsTransferableLiveIn(cgCtx: CGContext, rawFunction: LLVMValueRef, value: LLVMValueRef): Bool {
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
    // Opaque pointers no longer tell a derived pointer from a base reference by type. The helper would treat its
    // parameter as a base, so a derived value must stay in the parent. The builder records a loaded reference as its
    // own base, so only a base other than the value itself marks a derived pointer.
    if (let Some(base) <- cgCtx.GetBasePtrOf(value) && base.toUIntNative() != value.toUIntNative()) {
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

private func CollectEntryInitCall(user: LLVMValueRef, address: LLVMValueRef,
    initializers: ArrayList<LLVMValueRef>): Bool {
    if (unsafe { LLVMIsACallInst(user) }.isNull()) {
        return false
    }
    let name = ColdRaiseCalleeName(user)
    let count = unsafe { LLVMGetNumOperands(user) }
    if (name.startsWith("llvm.lifetime.start.") || name.startsWith("llvm.lifetime.end.")) {
        return count == 2 && unsafe { LLVMGetOperand(user, 0u32) }.toUIntNative() == address.toUIntNative()
    }
    if (!(name == "llvm.cj.memset" || name.startsWith("llvm.cj.memset.") || name.startsWith("llvm.memset.")) ||
        count != 5 || unsafe { LLVMGetOperand(user, 0u32) }.toUIntNative() != address.toUIntNative()) {
        return false
    }
    let fill = unsafe { LLVMGetOperand(user, 1u32) }
    let length = unsafe { LLVMGetOperand(user, 2u32) }
    let volatileFlag = unsafe { LLVMGetOperand(user, 3u32) }
    let flagType = unsafe { LLVMTypeOf(volatileFlag) }
    if (unsafe { LLVMIsNull(fill) } == 0 || unsafe { LLVMIsAConstantInt(length) }.isNull() ||
        flagType.toUIntNative() != unsafe { LLVMInt1TypeInContext(LLVMGetTypeContext(flagType)) }.toUIntNative() ||
        unsafe { LLVMIsNull(volatileFlag) } == 0) {
        return false
    }
    initializers.add(user)
    return true
}

// Outside the raise block, allow only entry initialization and lifetime markers.
// Record the writes so the recreated slot starts with the same contents.
private func CollectRaisePrivateInitializers(alloca: LLVMValueRef, block: LLVMBasicBlockRef,
    initializers: ArrayList<LLVMValueRef>): Bool {
    let home = unsafe { LLVMGetInstructionParent(alloca) }
    let allocatedType = unsafe { LLVMGetAllocatedType(alloca) }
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
            if (unsafe { LLVMGetOperand(user, 1u32) }.toUIntNative() != alloca.toUIntNative() ||
                !IsPlainStructZeroStore(user, allocatedType)) {
                return false
            }
            initializers.add(user)
            continue
        }
        if (CollectEntryInitCall(user, alloca, initializers)) {
            continue
        }
        if (opcode != COLD_RAISE_OPCODE_BITCAST) {
            return false
        }
        var castUse = unsafe { LLVMGetFirstUse(user) }
        while (!castUse.isNull()) {
            let castUser = unsafe { LLVMGetUser(castUse) }
            castUse = unsafe { LLVMGetNextUse(castUse) }
            if (!IsInBlock(castUser, home) || !CollectEntryInitCall(castUser, user, initializers)) {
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

private func CanRecreateAlloca(alloca: LLVMValueRef, entry: LLVMBasicBlockRef, block: LLVMBasicBlockRef,
    initializers: ArrayList<LLVMValueRef>): Bool {
    let count = unsafe { LLVMGetOperand(alloca, 0u32) }
    let one = unsafe { LLVMConstInt(LLVMTypeOf(count), 1u64, 0) }
    // CreateEntryAlloca allocates one object in the module's stack address space.
    return IsInBlock(alloca, entry) && count.toUIntNative() == one.toUIntNative() &&
        unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(alloca)) } == 0u32 &&
        (IsDataFreeAlloca(alloca) || CollectRaisePrivateInitializers(alloca, block, initializers))
}

private func ReplayEntryInitializers(builder: IRBuilder2, alloca: LLVMValueRef,
    initializers: ArrayList<LLVMValueRef>): Unit {
    let ordered = initializers.toArray()
    // Use lists need not follow instruction order. A memset also writes padding.
    if (ordered.size > 1) {
        sort(ordered, by: { left: LLVMValueRef, right: LLVMValueRef =>
            if (left.toUIntNative() == right.toUIntNative()) { return Ordering.EQ }
            return if (unsafe { LLVMSelfhostInstructionComesBefore(left, right) } != 0) {
                Ordering.LT
            } else {
                Ordering.GT
            }
        })
    }
    for (initializer in ordered) {
        if (unsafe { LLVMGetInstructionOpcode(initializer) } == COLD_RAISE_OPCODE_STORE) {
            let _ = builder.CreateStore(unsafe { LLVMGetOperand(initializer, 0u32) }, alloca)
        } else {
            let addressType = unsafe { LLVMTypeOf(LLVMGetOperand(initializer, 0u32)) }
            let dest = builder.CreateBitCast(alloca, addressType)
            let args = unsafe { [dest, LLVMGetOperand(initializer, 1u32), LLVMGetOperand(initializer, 2u32),
                LLVMGetOperand(initializer, 3u32)] }
            let _ = builder.CreateCall(unsafe { LLVMGetCalledValue(initializer) },
                unsafe { LLVMGetCalledFunctionType(initializer) }, ArrayList<LLVMValueRef>(args))
        }
    }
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

private func StripColdRaiseHelperDebugInfo(cgMod: CGModule, helper: LLVMValueRef): Unit {
    if (!unsafe { LLVMGetSubprogram(helper) }.isNull()) {
        // LLVM implements setSubprogram(nullptr) as removing MD_dbg; its C setter requires a nonnull DISubprogram.
        LLVMEraseGlobalMetadata(cgMod.GetLLVMContext(), helper, "dbg")
    }
    var bb = unsafe { LLVMGetFirstBasicBlock(helper) }
    while (!bb.isNull()) {
        var inst = unsafe { LLVMGetFirstInstruction(bb) }
        while (!inst.isNull()) {
            unsafe { LLVMInstructionSetDebugLoc(inst, LLVMNullMetadata()) }
            inst = unsafe { LLVMGetNextInstruction(inst) }
        }
        bb = unsafe { LLVMGetNextBasicBlock(bb) }
    }
}

// Opcodes a helper may contain and still be deduplicated; any other opcode only disables dedup for that helper.
// A helper is an entry block ending in an unconditional `br` plus one cold block ending in `unreachable`, so
// LLVMCondBr (71) cannot occur and is deliberately not listed.
private func IsColdRaiseDedupOpcode(opcode: Int32): Bool {
    return opcode == LLVM_UNCOND_BR_OPCODE || opcode == COLD_RAISE_OPCODE_UNREACHABLE ||
        (opcode >= COLD_RAISE_OPCODE_ALLOCA && opcode <= COLD_RAISE_OPCODE_BITCAST) ||
        opcode == COLD_RAISE_OPCODE_CALL || opcode == COLD_RAISE_OPCODE_ADDRSPACECAST
}

private func AppendCallSiteAttrs(builder: StringBuilder, call: LLVMValueRef, idx: UInt32): Unit {
    let count = unsafe { LLVMGetCallSiteAttributeCount(call, idx) }
    if (count == 0u32) {
        return
    }
    try (buf = LibC.malloc<LLVMAttributeRef>(count: Int64(count)).asResource()) {
        unsafe { LLVMGetCallSiteAttributes(call, idx, buf.value) }
        builder.append("@${idx}[")
        for (k in 0..Int64(count)) {
            if (k > 0) { builder.append(",") }
            let attr = unsafe { (buf.value + k).read() }
            builder.append(attr.toUIntNative().toString())
        }
        builder.append("]")
    }
}

private func AppendInstMetadata(builder: StringBuilder, inst: LLVMValueRef): Unit {
    var numEntries: UIntNative = 0
    let entries = unsafe { LLVMInstructionGetAllMetadataOtherThanDebugLoc(inst, inout numEntries) }
    if (entries.isNull() || numEntries == 0) {
        if (!entries.isNull()) {
            unsafe { LLVMDisposeValueMetadataEntries(entries) }
        }
        return
    }
    builder.append("!{")
    for (k in 0u32..UInt32(numEntries)) {
        if (k > 0u32) { builder.append(",") }
        let kind = unsafe { LLVMValueMetadataEntriesGetKind(entries, k) }
        let md = unsafe { LLVMValueMetadataEntriesGetMetadata(entries, k) }
        builder.append("${kind}:${md.toUIntNative()}")
    }
    builder.append("}")
    unsafe { LLVMDisposeValueMetadataEntries(entries) }
}

// O(block-size) structural fingerprint using LLVMContext pointer-interned
// types, constants, globals, attributes and metadata (avoids O(module) IR printing).
private func ColdRaiseStructuralKey(helper: LLVMValueRef, helperType: LLVMTypeRef,
    paramAttrKey: String): Option<String> {
    let sb = StringBuilder()
    sb.append("ty:${helperType.toUIntNative()}|pa:${paramAttrKey}|")
    if (unsafe { LLVMHasPersonalityFn(helper) } != 0) {
        sb.append("pers:${unsafe { LLVMGetPersonalityFn(helper) }.toUIntNative()}|")
    }
    let paramIndex = HashMap<UIntNative, Int64>()
    let paramCount = unsafe { LLVMCountParams(helper) }
    for (i in 0u32..paramCount) {
        paramIndex[unsafe { LLVMGetParam(helper, i) }.toUIntNative()] = Int64(i)
    }
    let bbIndex = HashMap<UIntNative, Int64>()
    var bb = unsafe { LLVMGetFirstBasicBlock(helper) }
    var bbNum: Int64 = 0
    while (!bb.isNull()) {
        bbIndex[unsafe { LLVMBasicBlockAsValue(bb) }.toUIntNative()] = bbNum
        bbNum++
        bb = unsafe { LLVMGetNextBasicBlock(bb) }
    }
    let instIndex = HashMap<UIntNative, Int64>()
    var instNum: Int64 = 0
    bb = unsafe { LLVMGetFirstBasicBlock(helper) }
    while (!bb.isNull()) {
        sb.append("B{")
        var inst = unsafe { LLVMGetFirstInstruction(bb) }
        while (!inst.isNull()) {
            let opcode = unsafe { LLVMGetInstructionOpcode(inst) }
            if (!IsColdRaiseDedupOpcode(opcode)) {
                return None
            }
            sb.append("${opcode}:${unsafe { LLVMTypeOf(inst) }.toUIntNative()}")
            if (opcode == 26) {
                sb.append(":at=${unsafe { LLVMGetAllocatedType(inst) }.toUIntNative()}:al=${unsafe { LLVMGetAlignment(inst) }}")
            } else if (opcode == 27 || opcode == 28) {
                // Skip dedup on atomic memory ops to avoid syncscope/singlethread aliasing.
                if (unsafe { LLVMGetOrdering(inst) } != 0) {
                    return None
                }
                sb.append(":al=${unsafe { LLVMGetAlignment(inst) }}:v=${unsafe { LLVMGetVolatile(inst) }}")
            } else if (opcode == 29) {
                sb.append(":et=${unsafe { LLVMGetGEPSourceElementType(inst) }.toUIntNative()}:ib=${unsafe { LLVMIsInBounds(inst) }}")
            } else if (opcode == 45) {
                let numOps = unsafe { LLVMGetNumOperands(inst) }
                let numArgs = Int32(unsafe { LLVMGetNumArgOperands(inst) })
                if (numOps <= 0i32 || numArgs != numOps - 1i32 || unsafe { LLVMIsTailCall(inst) } != 0) {
                    return None
                }
                sb.append(":ft=${unsafe { LLVMGetCalledFunctionType(inst) }.toUIntNative()}:cc=${unsafe { LLVMGetInstructionCallConv(inst) }}")
                AppendCallSiteAttrs(sb, inst, 0u32)
                AppendCallSiteAttrs(sb, inst, UInt32.Max)
                for (ai in 0i32..numArgs) {
                    AppendCallSiteAttrs(sb, inst, UInt32(ai + 1i32))
                }
            }
            sb.append("(")
            let numOps = unsafe { LLVMGetNumOperands(inst) }
            for (oi in 0i32..numOps) {
                if (oi > 0i32) { sb.append(",") }
                let op = unsafe { LLVMGetOperand(inst, UInt32(oi)) }
                if (op.isNull()) {
                    sb.append("null")
                    continue
                }
                let raw = op.toUIntNative()
                if (let Some(pi) <- paramIndex.get(raw)) {
                    sb.append("p${pi}")
                } else if (let Some(ii) <- instIndex.get(raw)) {
                    sb.append("i${ii}")
                } else if (let Some(bi) <- bbIndex.get(raw)) {
                    sb.append("b${bi}")
                } else if (unsafe { LLVMIsAInstruction(op) }.isNull() && unsafe { LLVMIsAArgument(op) }.isNull()) {
                    // Constant, GlobalValue or Function: pointer-interned in LLVMContext/Module.
                    sb.append("c${raw}")
                } else {
                    return None
                }
            }
            sb.append(")")
            AppendInstMetadata(sb, inst)
            sb.append(";")
            instIndex[inst.toUIntNative()] = instNum
            instNum++
            inst = unsafe { LLVMGetNextInstruction(inst) }
        }
        sb.append("}")
        bb = unsafe { LLVMGetNextBasicBlock(bb) }
    }
    return Some(sb.toString())
}

func TryOutlineColdRaiseBlock(cgMod: CGModule, rawFunction: LLVMValueRef, block: LLVMBasicBlockRef,
    throwCall: LLVMValueRef, index: Int64): Bool {
    // 1. Classify every operand defined outside the block.
    let liveIns = ArrayList<LLVMValueRef>()
    let allocas = ArrayList<LLVMValueRef>()
    let allocaInitializers = ArrayList<ArrayList<LLVMValueRef>>()
    let entry = unsafe { LLVMGetEntryBasicBlock(rawFunction) }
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
                    if (IndexOfValue(allocas, operand) < 0) {
                        let initializers = ArrayList<LLVMValueRef>()
                        if (!CanRecreateAlloca(operand, entry, block, initializers)) {
                            return false
                        }
                        allocas.add(operand)
                        allocaInitializers.add(initializers)
                    }
                    continue
                }
                if (!IsTransferableLiveIn(cgMod.GetCGContext(), rawFunction, operand)) {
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
    let helperType = ColdRaiseFunctionType(context, liveIns)
    var helper = LLVMNullValue()
    try (name = unsafe { LibC.mallocCString(helperName) }.asResource()) {
        helper = unsafe { LLVMAddFunction(llvmModule, name.value, helperType) }
    }
    AddLinkageTypeMetadata(helper, LLVMLinkage.Internal, false)
    SetCangjieGC(helper)
    cgMod.SetExceptionIntrinsicPersonality(helper)
    AddFnAttr(helper, "noinline")
    AddFnAttr(helper, "noreturn")
    AddFnAttr(helper, "cold")
    AddFnAttr(helper, "optsize")
    AddFnAttr(helper, "minsize")
    let forwardNoAlias = ParentAllowsABIForwardedNoAlias(rawFunction)
    var paramAttrKey = ""
    for (i in 0..liveIns.size) {
        let liveIn = liveIns[i]
        let liveInTy = unsafe { LLVMTypeOf(liveIn) }
        if (unsafe { LLVMIsAArgument(liveIn) }.isNull() ||
            unsafe { LLVMGetTypeKind(liveInTy) } != COLD_RAISE_TYPE_POINTER ||
            unsafe { LLVMGetPointerAddressSpace(liveInTy) } != 0u32) {
            continue
        }
        // IsTransferableLiveIn already checked that this is a parent parameter.
        let parentParamIdx = UInt32(FindParamIndex(rawFunction, liveIn))
        let parentAttrIdx = parentParamIdx + 1u32
        if (let Some(layoutTy) <- GetCJParamLayout(rawFunction, parentParamIdx)) {
            SetCJParamLayout(helper, UInt32(i), layoutTy)
            let layoutSpelling = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(layoutTy) })
            paramAttrKey += "p" + i.toString() + ":agg=" + layoutSpelling + ";"
        }
        if (forwardNoAlias && HasAttributeAtIndex(rawFunction, parentAttrIdx, "noalias")) {
            AddParamAttr(helper, UInt32(i), "noalias")
            paramAttrKey += "p" + i.toString() + ":noalias;"
        }
    }
    let throwLoc = unsafe { LLVMInstructionGetDebugLoc(throwCall) }

    var chosenHelper = helper
    try (parentBuilder = IRBuilder2(cgMod)) {
        var stub = LLVMNullBasicBlock()
        try (name = unsafe { LibC.mallocCString("cold.raise") }.asResource()) {
            stub = unsafe { LLVMInsertBasicBlockInContext(context, block, name.value) }
        }
        unsafe { LLVMReplaceAllUsesWith(LLVMBasicBlockAsValue(block), LLVMBasicBlockAsValue(stub)) }

        // 3. Splice the raise block into the helper behind a fresh entry.
        let replacements = ArrayList<LLVMValueRef>()
        try (helperBuilder = IRBuilder2(cgMod)) {
            var helperEntry = LLVMNullBasicBlock()
            // CreateEntryAlloca and the GC zero-init pass must see the replayed slots in this block.
            try (name = unsafe { LibC.mallocCString("allocas") }.asResource()) {
                helperEntry = unsafe { LLVMAppendBasicBlockInContext(context, helper, name.value) }
            }
            unsafe {
                LLVMRemoveBasicBlockFromParent(block)
                LLVMAppendExistingBasicBlock(helper, block)
            }
            helperBuilder.SetInsertPoint(helperEntry)
            let entryBr = helperBuilder.CreateBr(block)
            unsafe { LLVMInstructionSetDebugLoc(entryBr, LLVMNullMetadata()) }
            helperBuilder.SetInsertPointBefore(entryBr)
            for (i in 0..allocas.size) {
                let alloca = allocas[i]
                let allocatedType = unsafe { LLVMGetAllocatedType(alloca) }
                let initializers = allocaInitializers[i]
                let fresh = if (initializers.isEmpty()) {
                    helperBuilder.CreateEntryAlloca(allocatedType)
                } else {
                    helperBuilder.CreateAllocaAtCurrentPoint(allocatedType, "")
                }
                unsafe { LLVMSetAlignment(fresh, LLVMGetAlignment(alloca)) }
                if (!initializers.isEmpty()) {
                    ReplayEntryInitializers(helperBuilder, fresh, initializers)
                }
                replacements.add(fresh)
            }
        }

        // 4. Remap operands, drop dbg intrinsics, clear debug locs for canonical dedup.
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
                unsafe { LLVMInstructionSetDebugLoc(moved, LLVMNullMetadata()) }
            }
            moved = unsafe { LLVMGetNextInstruction(moved) }
        }
        for (debugCall in dead) {
            cgMod.GetCGContext().PurgeDeletedValue(debugCall)
            unsafe { LLVMInstructionEraseFromParent(debugCall) }
        }

        // Same as the generated runtime exception helpers: they bypass CGFunction.Opt.
        CGFunction.AddZeroInitForStructWithRefField(cgMod, helper)

        // Do not share caller-named helpers across functions in incremental builds,
        // where recompiling only the first caller would overwrite or drop the shared symbol.
        var reused = false
        if (!cgMod.GetCGContext().GetCompileOptions().enIncrementalCompilation) {
            if (let Some(dedupKey) <- ColdRaiseStructuralKey(helper, helperType, paramAttrKey)) {
                if (let Some(existing) <- cgMod.GetColdRaiseHelper(dedupKey)) {
                    // Shared across multiple call sites: clear any single-site line info
                    // on the helper so stack traces rely on each caller's exact throwLoc.
                    StripColdRaiseHelperDebugInfo(cgMod, existing)
                    cgMod.GetCGContext().PurgeDeletedFunction(helper)
                    unsafe { LLVMDeleteFunction(helper) }
                    chosenHelper = existing
                    reused = true
                } else {
                    cgMod.CacheColdRaiseHelper(dedupKey, helper)
                }
            }
        }
        if (!reused) {
            let helperScope = ColdRaiseHelperSubprogram(cgMod, rawFunction, helper, throwLoc)
            if (!helperScope.isNull()) {
                let helperLoc = unsafe {
                    LLVMDIBuilderCreateDebugLocation(context, LLVMDILocationGetLine(throwLoc),
                        LLVMDILocationGetColumn(throwLoc), helperScope, LLVMNullMetadata())
                }
                var inst = unsafe { LLVMGetFirstInstruction(block) }
                while (!inst.isNull()) {
                    unsafe { LLVMInstructionSetDebugLoc(inst, helperLoc) }
                    inst = unsafe { LLVMGetNextInstruction(inst) }
                }
            }
        }

        // 5. The parent keeps only the call. It is a plain call: the block had no
        // landing pad, and the helper unwinds straight to the parent's caller.
        parentBuilder.SetInsertPoint(stub)
        let call = parentBuilder.CreateCall(chosenHelper, helperType, liveIns)
        // Required by the verifier once the helper owns a DISubprogram.
        if (!throwLoc.isNull()) {
            unsafe { LLVMInstructionSetDebugLoc(call, throwLoc) }
        }
        let _ = parentBuilder.CreateUnreachable()
    }
    return true
}
