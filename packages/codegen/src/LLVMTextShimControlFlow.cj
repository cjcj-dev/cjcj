package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
unsafe func LLVMCountBasicBlocks(fn: LLVMValueRef): UInt32 {
    return UInt32(TxG(fn).blocks.size)
}

@When[os == "JS"]
unsafe func LLVMGetBasicBlocks(fn: LLVMValueRef, basicBlocks: CPointer<LLVMBasicBlockRef>): Unit {
    throw UnsupportedException("lltext: LLVMGetBasicBlocks is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetFirstBasicBlock(fn: LLVMValueRef): LLVMBasicBlockRef {
    return TxOptionalHandle(TxG(fn).blocks.first)
}

@When[os == "JS"]
unsafe func LLVMGetNextBasicBlock(block: LLVMBasicBlockRef): LLVMBasicBlockRef {
    return TxOptionalHandle(TxB(block).next)
}

@When[os == "JS"]
unsafe func LLVMGetEntryBasicBlock(fn: LLVMValueRef): LLVMBasicBlockRef {
    return TxOptionalHandle(TxG(fn).blocks.first)
}

@When[os == "JS"]
unsafe func LLVMGetBasicBlockParent(block: LLVMBasicBlockRef): LLVMValueRef {
    return TxOptionalHandle(TxB(block).fn)
}

@When[os == "JS"]
unsafe func LLVMGetBasicBlockName(block: LLVMBasicBlockRef): CString {
    return TxC(TxB(block).name)
}

@When[os == "JS"]
unsafe func LLVMGetBasicBlockTerminator(block: LLVMBasicBlockRef): LLVMValueRef {
    return TxOptionalHandle(TxB(block).terminator)
}

@When[os == "JS"]
unsafe func LLVMGetNumSuccessors(term: LLVMValueRef): UInt32 {
    return UInt32(TxI(term).Successors().size)
}

@When[os == "JS"]
unsafe func LLVMGetSuccessor(term: LLVMValueRef, index: UInt32): LLVMBasicBlockRef {
    return TxH<LLVMOpaqueBasicBlock>(TxI(term).Successors()[Int64(index)])
}

@When[os == "JS"]
unsafe func LLVMSetSuccessor(term: LLVMValueRef, index: UInt32, block: LLVMBasicBlockRef): Unit {
    TxI(term).SetSuccessor(Int64(index), TxB(block))
    ()
}

@When[os == "JS"]
unsafe func LLVMDeleteBasicBlock(block: LLVMBasicBlockRef): Unit {
    DeleteBlock(TxB(block))
    ()
}

@When[os == "JS"]
unsafe func LLVMGetFirstInstruction(block: LLVMBasicBlockRef): LLVMValueRef {
    return TxOptionalHandle(TxB(block).insts.first)
}

@When[os == "JS"]
unsafe func LLVMGetLastInstruction(block: LLVMBasicBlockRef): LLVMValueRef {
    return TxOptionalHandle(TxB(block).insts.last)
}

@When[os == "JS"]
unsafe func LLVMGetNextInstruction(inst: LLVMValueRef): LLVMValueRef {
    return TxOptionalHandle(TxV(inst).next)
}

@When[os == "JS"]
unsafe func LLVMGetCalledValue(inst: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxI(inst).callee)
}

@When[os == "JS"]
unsafe func LLVMGetNumArgOperands(inst: LLVMValueRef): UInt32 {
    return UInt32(TxI(inst).argCount)
}

@When[os == "JS"]
unsafe func LLVMGetInstructionParent(inst: LLVMValueRef): LLVMBasicBlockRef {
    return TxOptionalHandle(TxI(inst).parent)
}

@When[os == "JS"]
unsafe func LLVMGetInstructionOpcode(inst: LLVMValueRef): Int32 {
    return if (let i: LLInst <- TxV(inst)) { i.opcode } else { 0i32 }
}

@When[os == "JS"]
unsafe func LLVMIsTailCall(call: LLVMValueRef): Int32 {
    return TxBool(TxI(call).tail == 1 || TxI(call).tail == 2)
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetNearestCommonAncestorOfBasicBlocks(basicBlocks: CPointer<LLVMBasicBlockRef>,
    count: UInt32): LLVMBasicBlockRef {
    return TxOptionalHandle(NearestCommonDominator(Array<LLBlock>(Int64(count),
        {i => TxB(unsafe { (basicBlocks + i).read() })})))
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateLoopInfo(fn: LLVMValueRef): LLVMSelfhostLoopInfoRef {
    return TxH<LLVMOpaqueSelfhostLoopInfo>(LLLoopInfo(TxG(fn)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostDisposeLoopInfo(loopInfo: LLVMSelfhostLoopInfoRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostLoopInfoGetLoopFor(loopInfo: LLVMSelfhostLoopInfoRef,
    block: LLVMBasicBlockRef): LLVMSelfhostLoopRef {
    return TxOptionalHandle(TxLi(loopInfo).LoopFor(TxB(block)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostLoopGetOutermostLoop(loopRef: LLVMSelfhostLoopRef): LLVMSelfhostLoopRef {
    var l = TxLp(loopRef)
    while (let Some(p) <- l.parent) { l = p }
    return TxH<LLVMOpaqueSelfhostLoop>(l)
}

@When[os == "JS"]
unsafe func LLVMSelfhostLoopGetLoopPreheader(loopRef: LLVMSelfhostLoopRef): LLVMBasicBlockRef {
    return TxOptionalHandle(TxLp(loopRef).Preheader())
}

@When[os == "JS"]
unsafe func LLVMSelfhostLoopGetHeader(loopRef: LLVMSelfhostLoopRef): LLVMBasicBlockRef {
    return TxH<LLVMOpaqueBasicBlock>(TxLp(loopRef).header)
}

@When[os == "JS"]
unsafe func LLVMSelfhostLoopContainsBasicBlock(loopRef: LLVMSelfhostLoopRef, block: LLVMBasicBlockRef): Int32 {
    return TxBool(TxLp(loopRef).Contains(TxB(block)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetBasicBlockPredecessorCount(block: LLVMBasicBlockRef): UInt32 {
    return UInt32(TxB(block).Predecessors().size)
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetBasicBlockPredecessors(block: LLVMBasicBlockRef,
    predecessors: CPointer<LLVMBasicBlockRef>): Unit {
    let p = TxB(block).Predecessors()
    for (i in 0..p.size) { (predecessors + i).write(TxH<LLVMOpaqueBasicBlock>(p[i])) }
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostBasicBlockGetUniqueSuccessor(block: LLVMBasicBlockRef): LLVMBasicBlockRef {
    let s = TxB(block).Successors()
    if (s.size == 0) { return LLVMBasicBlockRef() }
    for (x in s) { if (!refEq(x, s[0])) { return LLVMBasicBlockRef() } }
    return TxH<LLVMOpaqueBasicBlock>(s[0])
}

@When[os == "JS"]
unsafe func LLVMSelfhostIsBranchInst(inst: LLVMValueRef): Int32 {
    return TxBool(TxOp(TxV(inst), OP_BR) || TxOp(TxV(inst), OP_CONDBR))
}

@When[os == "JS"]
unsafe func LLVMSelfhostSplitBasicBlock(block: LLVMBasicBlockRef, beforeInst: LLVMValueRef,
    name: CString): LLVMBasicBlockRef {
    return TxH<LLVMOpaqueBasicBlock>(SplitBlock(TxB(block), TxI(beforeInst), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostRemoveUnreachableBlocks(fn: LLVMValueRef): Unit {
    RemoveUnreachable(TxG(fn))
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostInstructionComesBefore(inst: LLVMValueRef, other: LLVMValueRef): Int32 {
    var cur = TxV(inst).next
    while (let Some(v) <- cur) { if (refEq(v, TxV(other))) { return 1i32 }; cur = v.next }
    return 0i32
}

@When[os == "JS"]
unsafe func LLVMSelfhostInstructionMoveBefore(inst: LLVMValueRef, other: LLVMValueRef): Unit {
    let i = TxI(inst)
    let o = TxI(other)
    if (refEq(i, o)) { return }
    i.Unlink()
    i.InsertAt(o.parent.getOrThrow(), Some(o))
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostInvokeGetNormalDest(invokeInst: LLVMValueRef): LLVMBasicBlockRef {
    return TxH<LLVMOpaqueBasicBlock>(TxI(invokeInst).Successors()[0])
}

@When[os == "JS"]
unsafe func LLVMSelfhostInvokeGetUnwindDest(invokeInst: LLVMValueRef): LLVMBasicBlockRef {
    return TxH<LLVMOpaqueBasicBlock>(TxI(invokeInst).Successors()[1])
}

@When[os == "JS"]
unsafe func LLVMSelfhostBasicBlockGetFirstInsertionPoint(block: LLVMBasicBlockRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostBasicBlockGetFirstInsertionPoint is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMMoveBasicBlockAfter(block: LLVMBasicBlockRef, movePos: LLVMBasicBlockRef): Unit {
    let b = TxB(block)
    let f = TxB(movePos).fn.getOrThrow()
    b.fn.getOrThrow().blocks.Remove(b)
    f.blocks.InsertBefore(b, TxB(movePos).next)
    b.fn = Some(f)
    ()
}

@When[os == "JS"]
unsafe func LLVMViewFunctionCFG(fn: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMViewFunctionCFG is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMViewFunctionCFGOnly(fn: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMViewFunctionCFGOnly is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMCountIncoming(phi: LLVMValueRef): UInt32 {
    return UInt32(TxV(phi).ops.size)
}

@When[os == "JS"]
unsafe func LLVMGetIncomingValue(phi: LLVMValueRef, index: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxV(phi).Op(Int64(index)))
}

@When[os == "JS"]
unsafe func LLVMGetIncomingBlock(phi: LLVMValueRef, index: UInt32): LLVMBasicBlockRef {
    return TxH<LLVMOpaqueBasicBlock>(TxI(phi).phiBlocks[Int64(index)])
}

@When[os == "JS"]
unsafe func LLVMIsAPHINode(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxOp(TxV(value), OP_PHI)) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMBasicBlockAsValue(block: LLVMBasicBlockRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxB(block))
}

@When[os == "JS"]
unsafe func LLVMGetCalledFunctionType(call: LLVMValueRef): LLVMTypeRef {
    return TxOptionalHandle(TxI(call).fnTy)
}

@When[os == "JS"]
unsafe func LLVMRemoveBasicBlockFromParent(block: LLVMBasicBlockRef): Unit {
    TxB(block).Detach()
    ()
}

@When[os == "JS"]
unsafe func LLVMAppendExistingBasicBlock(fn: LLVMValueRef, block: LLVMBasicBlockRef): Unit {
    TxB(block).Attach(TxG(fn), None)
    ()
}
