package cjcj::codegen

@When[os == "JS"]
import std.collection.ArrayList
@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
private func TxPos(b: LLBuilder, i: LLInst): Unit {
    b.block = i.parent
    b.before = Some(i)
    b.dbg = i.dbg
}

@When[os == "JS"]
private func TxPad(b: LLBuilder, op: Int32, parent: LLVMValueRef, args: Array<LLValue>, name: String): LLInst {
    let token = b.ctx.Simple(TK_TOKEN, "token")
    let ops = ArrayList<LLValue>()
    ops.add(if (parent.isNull()) { b.ctx.Null(token) } else { TxV(parent) })
    ops.add(all: args)
    return b.Emit(op, token, ops.toArray(), name)
}

@When[os == "JS"]
unsafe func LLVMSelfhostMarkNoTail(call: LLVMValueRef): Unit {
    let i = TxI(call)
    i.tail = 3
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetInsertPointInstruction(builder: LLVMBuilderRef): LLVMValueRef {
    return TxOptionalHandle(TxBd(builder).before)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateCall(builder: LLVMBuilderRef, functionTy: LLVMTypeRef, callee: LLVMValueRef,
    args: CPointer<LLVMValueRef>, argCount: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Call(TxT(functionTy), TxV(callee), TxVs(args, argCount), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreatePointerCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).PointerCast(TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostSetAnyRegCallingConv(inst: LLVMValueRef): Unit {
    let i = TxI(inst)
    i.cc = 13
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostBuilderSetFastMath(builder: LLVMBuilderRef): Unit {
    let b = TxBd(builder)
    b.fast = true
    ()
}

@When[os == "JS"]
unsafe func LLVMCreateBuilderInContext(context: LLVMContextRef): LLVMBuilderRef {
    return TxH<LLVMOpaqueBuilder>(LLBuilder(TxC0(context)))
}

@When[os == "JS"]
unsafe func LLVMDisposeBuilder(builder: LLVMBuilderRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMGetCurrentDebugLocation2(builder: LLVMBuilderRef): LLVMMetadataRef {
    return TxOptionalHandle(TxBd(builder).dbg)
}

@When[os == "JS"]
unsafe func LLVMSetCurrentDebugLocation2(builder: LLVMBuilderRef, location: LLVMMetadataRef): Unit {
    let b = TxBd(builder)
    b.dbg = TxD(location)
    ()
}

@When[os == "JS"]
unsafe func LLVMInstructionSetDebugLoc(inst: LLVMValueRef, location: LLVMMetadataRef): Unit {
    let i = TxI(inst)
    i.dbg = TxD(location)
    ()
}

@When[os == "JS"]
unsafe func LLVMGetInsertBlock(builder: LLVMBuilderRef): LLVMBasicBlockRef {
    return TxOptionalHandle(TxBd(builder).block)
}

@When[os == "JS"]
unsafe func LLVMClearInsertionPosition(builder: LLVMBuilderRef): Unit {
    let b = TxBd(builder)
    b.block = None
    b.before = None
    ()
}

@When[os == "JS"]
unsafe func LLVMAppendBasicBlockInContext(context: LLVMContextRef, fn: LLVMValueRef, name: CString): LLVMBasicBlockRef {
    let b = LLBlock(TxC0(context))
    b.name = TxS(name)
    b.Attach(TxG(fn), None)
    return TxH<LLVMOpaqueBasicBlock>(b)
}

@When[os == "JS"]
unsafe func LLVMInsertBasicBlockInContext(context: LLVMContextRef, insertBeforeBB: LLVMBasicBlockRef,
    name: CString): LLVMBasicBlockRef {
    let b = LLBlock(TxC0(context))
    b.name = TxS(name)
    b.Attach(TxB(insertBeforeBB).fn.getOrThrow(), Some(TxB(insertBeforeBB)))
    return TxH<LLVMOpaqueBasicBlock>(b)
}

@When[os == "JS"]
unsafe func LLVMPositionBuilderAtEnd(builder: LLVMBuilderRef, block: LLVMBasicBlockRef): Unit {
    let b = TxBd(builder)
    b.block = Some(TxB(block))
    b.before = None
    ()
}

@When[os == "JS"]
unsafe func LLVMPositionBuilderBefore(builder: LLVMBuilderRef, inst: LLVMValueRef): Unit {
    TxPos(TxBd(builder), TxI(inst))
    ()
}

@When[os == "JS"]
unsafe func LLVMPositionBuilderBeforeInstrAndDbgRecords(builder: LLVMBuilderRef, inst: LLVMValueRef): Unit {
    TxPos(TxBd(builder), TxI(inst))
    ()
}

@When[os == "JS"]
private func TxVoidInstruction(builder: LLVMBuilderRef, opcode: Int32, operands: Array<LLValue>): LLVMValueRef {
    let b = TxBd(builder)
    return TxH<LLVMOpaqueValue>(b.Emit(opcode, b.ctx.Void(), operands, ""))
}

@When[os == "JS"]
unsafe func LLVMBuildRetVoid(builder: LLVMBuilderRef): LLVMValueRef {
    return TxVoidInstruction(builder, OP_RET, Array<LLValue>())
}

@When[os == "JS"]
unsafe func LLVMBuildRet(builder: LLVMBuilderRef, value: LLVMValueRef): LLVMValueRef {
    return TxVoidInstruction(builder, OP_RET, [TxV(value)])
}

@When[os == "JS"]
unsafe func LLVMBuildBr(builder: LLVMBuilderRef, dest: LLVMBasicBlockRef): LLVMValueRef {
    return TxVoidInstruction(builder, OP_BR, [TxB(dest)])
}

@When[os == "JS"]
unsafe func LLVMBuildCondBr(builder: LLVMBuilderRef, cond: LLVMValueRef, trueDest: LLVMBasicBlockRef,
    falseDest: LLVMBasicBlockRef): LLVMValueRef {
    return TxVoidInstruction(builder, OP_CONDBR, [TxV(cond), TxB(falseDest), TxB(trueDest)])
}

@When[os == "JS"]
unsafe func LLVMBuildSwitch(builder: LLVMBuilderRef, value: LLVMValueRef, elseBlock: LLVMBasicBlockRef,
    numCases: UInt32): LLVMValueRef {
    return TxVoidInstruction(builder, OP_SWITCH, [TxV(value), TxB(elseBlock)])
}

@When[os == "JS"]
unsafe func LLVMAddCase(switchValue: LLVMValueRef, onValue: LLVMValueRef, dest: LLVMBasicBlockRef): Unit {
    TxV(switchValue).AddOp(TxV(onValue))
    TxV(switchValue).AddOp(TxB(dest))
    ()
}

@When[os == "JS"]
unsafe func LLVMBuildInsertValue(builder: LLVMBuilderRef, aggregate: LLVMValueRef, element: LLVMValueRef,
    index: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).InsertValue(TxV(aggregate), TxV(element), index, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildExtractValue(builder: LLVMBuilderRef, aggregate: LLVMValueRef, index: UInt32,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).ExtractValue(TxV(aggregate), index, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildInsertElement(builder: LLVMBuilderRef, vector: LLVMValueRef, element: LLVMValueRef,
    index: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_INSERTELEMENT, TxV(vector).ty,
        [TxV(vector), TxV(element), TxV(index)], TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildShuffleVector(builder: LLVMBuilderRef, vector1: LLVMValueRef, vector2: LLVMValueRef,
    mask: LLVMValueRef, name: CString): LLVMValueRef {
    let b = TxBd(builder)
    let first = TxV(vector1)
    let indices = TxV(mask)
    let element = first.ty.elem ?? throw IllegalArgumentException("lltext: expected vector element type")
    let result = b.ctx.VectorOf(element, indices.ty.count)
    return TxH<LLVMOpaqueValue>(b.Emit(OP_SHUFFLE, result, [first, TxV(vector2), indices], TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildCall2(builder: LLVMBuilderRef, functionType: LLVMTypeRef, fn: LLVMValueRef,
    args: CPointer<LLVMValueRef>, numArgs: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Call(TxT(functionType), TxV(fn), TxVs(args, numArgs), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildInvoke2(builder: LLVMBuilderRef, functionType: LLVMTypeRef, fn: LLVMValueRef,
    args: CPointer<LLVMValueRef>, numArgs: UInt32, thenBlock: LLVMBasicBlockRef, catchBlock: LLVMBasicBlockRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Invoke(TxT(functionType), TxV(fn), TxVs(args, numArgs),
        TxB(thenBlock), TxB(catchBlock), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildResume(builder: LLVMBuilderRef, exception: LLVMValueRef): LLVMValueRef {
    return TxVoidInstruction(builder, OP_RESUME, [TxV(exception)])
}

@When[os == "JS"]
unsafe func LLVMBuildLandingPad(builder: LLVMBuilderRef, valueType: LLVMTypeRef, personality: LLVMValueRef,
    numClauses: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_LANDINGPAD, TxT(valueType), Array<LLValue>(), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildCleanupRet(builder: LLVMBuilderRef, catchPad: LLVMValueRef,
    block: LLVMBasicBlockRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMBuildCleanupRet is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMBuildCatchRet(builder: LLVMBuilderRef, catchPad: LLVMValueRef, block: LLVMBasicBlockRef): LLVMValueRef {
    return TxVoidInstruction(builder, OP_CATCHRET, [TxV(catchPad), TxB(block)])
}

@When[os == "JS"]
unsafe func LLVMBuildCatchPad(builder: LLVMBuilderRef, parentPad: LLVMValueRef, args: CPointer<LLVMValueRef>,
    numArgs: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxPad(TxBd(builder), OP_CATCHPAD, parentPad, TxVs(args, numArgs), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildCleanupPad(builder: LLVMBuilderRef, parentPad: LLVMValueRef, args: CPointer<LLVMValueRef>,
    numArgs: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxPad(TxBd(builder), OP_CLEANUPPAD, parentPad, TxVs(args, numArgs), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildCatchSwitch(builder: LLVMBuilderRef, parentPad: LLVMValueRef, unwindBlock: LLVMBasicBlockRef,
    numHandlers: UInt32, name: CString): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMBuildCatchSwitch is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetNumClauses(landingPad: LLVMValueRef): UInt32 {
    return UInt32(TxV(landingPad).ops.size)
}

@When[os == "JS"]
unsafe func LLVMGetClause(landingPad: LLVMValueRef, index: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxV(landingPad).Op(Int64(index)))
}

@When[os == "JS"]
unsafe func LLVMAddClause(landingPad: LLVMValueRef, clauseVal: LLVMValueRef): Unit {
    TxV(landingPad).AddOp(TxV(clauseVal))
    ()
}

@When[os == "JS"]
unsafe func LLVMIsCleanup(landingPad: LLVMValueRef): Int32 {
    return TxBool(TxI(landingPad).cleanup)
}

@When[os == "JS"]
unsafe func LLVMSetCleanup(landingPad: LLVMValueRef, value: Int32): Unit {
    let i = TxI(landingPad)
    i.cleanup = value != 0
    ()
}

@When[os == "JS"]
unsafe func LLVMAddHandler(catchSwitch: LLVMValueRef, dest: LLVMBasicBlockRef): Unit {
    TxV(catchSwitch).AddOp(TxB(dest))
    ()
}

@When[os == "JS"]
unsafe func LLVMBuildGEP2(builder: LLVMBuilderRef, elementType: LLVMTypeRef, pointer: LLVMValueRef,
    indices: CPointer<LLVMValueRef>, numIndices: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).GEP(TxT(elementType), TxV(pointer), TxVs(indices, numIndices),
        false, false, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildInBoundsGEP2(builder: LLVMBuilderRef, elementType: LLVMTypeRef, pointer: LLVMValueRef,
    indices: CPointer<LLVMValueRef>, numIndices: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).GEP(TxT(elementType), TxV(pointer), TxVs(indices, numIndices),
        true, false, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildStructGEP2(builder: LLVMBuilderRef, elementType: LLVMTypeRef, pointer: LLVMValueRef,
    index: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).StructGEP(TxT(elementType), TxV(pointer), index, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildPhi(builder: LLVMBuilderRef, valueType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_PHI, TxT(valueType), Array<LLValue>(), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMAddIncoming(phiNode: LLVMValueRef, incomingValues: CPointer<LLVMValueRef>,
    incomingBlocks: CPointer<LLVMBasicBlockRef>, count: UInt32): Unit {
    for (i in 0..Int64(count)) {
        let phi = TxI(phiNode)
        phi.AddOp(TxV((incomingValues + i).read()))
        phi.phiBlocks.add(TxB((incomingBlocks + i).read()))
    }
    ()
}

@When[os == "JS"]
unsafe func LLVMBuildSelect(builder: LLVMBuilderRef, cond: LLVMValueRef, trueValue: LLVMValueRef,
    falseValue: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Select(TxV(cond), TxV(trueValue), TxV(falseValue), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildUnreachable(builder: LLVMBuilderRef): LLVMValueRef {
    return TxVoidInstruction(builder, OP_UNREACHABLE, Array<LLValue>())
}

@When[os == "JS"]
unsafe func LLVMCanValueUseFastMathFlags(inst: LLVMValueRef): Int32 {
    throw UnsupportedException("lltext: LLVMCanValueUseFastMathFlags is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSetFastMathFlags(inst: LLVMValueRef, flags: UInt32): Unit {
    throw UnsupportedException("lltext: LLVMSetFastMathFlags is not supported by the text IR backend")
}
