package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
unsafe func LLVMGetFirstUse(value: LLVMValueRef): LLVMUseRef {
    return TxOptionalHandle(TxV(value).firstUse)
}

@When[os == "JS"]
unsafe func LLVMGetNextUse(useRef: LLVMUseRef): LLVMUseRef {
    return TxOptionalHandle(TxU(useRef).next)
}

@When[os == "JS"]
unsafe func LLVMGetUser(useRef: LLVMUseRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxU(useRef).user)
}

@When[os == "JS"]
unsafe func LLVMSelfhostIsCallInst(inst: LLVMValueRef): Int32 {
    return TxBool(TxOp(TxV(inst), OP_CALL))
}

@When[os == "JS"]
unsafe func LLVMSelfhostIsInvokeInst(inst: LLVMValueRef): Int32 {
    return TxBool(TxOp(TxV(inst), OP_INVOKE))
}

@When[os == "JS"]
unsafe func LLVMSelfhostIsConstant(value: LLVMValueRef): Int32 {
    return TxBool(TxV(value).isConstant)
}

@When[os == "JS"]
unsafe func LLVMSelfhostIsConstantInt(value: LLVMValueRef): Int32 {
    return TxBool(TxV(value).kind == VK.CInt)
}

@When[os == "JS"]
unsafe func LLVMSelfhostIsAddrSpaceCastOperator(value: LLVMValueRef): Int32 {
    return TxBool(TxOp(TxV(value), 60) || (TxV(value).kind == VK.CExpr && TxV(value).opcode == 60))
}

@When[os == "JS"]
unsafe func LLVMSelfhostAddrSpaceCastOperatorGetOperand(value: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxV(value).Op(0))
}

@When[os == "JS"]
unsafe func LLVMSelfhostIsNullConstant(value: LLVMValueRef): Int32 {
    return TxBool(TxV(value).IsNull())
}

@When[os == "JS"]
unsafe func LLVMSelfhostCallBaseArgSize(callBase: LLVMValueRef): UInt32 {
    return UInt32(TxI(callBase).argCount)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCallBaseGetArgOperand(callBase: LLVMValueRef, index: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxI(callBase).Op(Int64(index)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetGEPResultElementType(gep: LLVMValueRef): LLVMTypeRef {
    let g = TxV(gep)
    return TxH<LLVMOpaqueType>(IndexedType(g.srcTy.getOrThrow(), Array<LLValue>(g.ops.size - 1, {i => g.Op(i + 1)})))
}

@When[os == "JS"]
unsafe func LLVMSelfhostStripInBoundsOffsets(value: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(StripInBounds(TxV(value)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetFirstUse(value: LLVMValueRef): LLVMUseRef {
    return TxOptionalHandle(TxV(value).firstUse)
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetNextUse(useRef: LLVMUseRef): LLVMUseRef {
    return TxOptionalHandle(TxU(useRef).next)
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetUserInstruction(useRef: LLVMUseRef): LLVMValueRef {
    return TxOptionalHandle(TxU(useRef).user as LLInst)
}

@When[os == "JS"]
unsafe func LLVMReplaceAllUsesWith(oldValue: LLVMValueRef, newValue: LLVMValueRef): Unit {
    TxV(oldValue).ty.ctx.ReplaceAll(TxV(oldValue), TxV(newValue))
    ()
}

@When[os == "JS"]
unsafe func LLVMInstructionEraseFromParent(inst: LLVMValueRef): Unit {
    TxI(inst).Erase()
    ()
}

@When[os == "JS"]
unsafe func LLVMSizeOf(ty: LLVMTypeRef): LLVMValueRef {
    let c = TxT(ty).ctx
    return TxH<LLVMOpaqueValue>(c.ConstExpr(39, c.Int(64), None, false,
        [c.ConstGEP(TxT(ty), c.Null(c.Ptr(0)), [c.ConstInt(c.Int(32), 1, false)], false)]))
}

@When[os == "JS"]
unsafe func LLVMConstNull(valueType: LLVMTypeRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(valueType).ctx.Null(TxT(valueType)))
}

@When[os == "JS"]
unsafe func LLVMIsNull(value: LLVMValueRef): Int32 {
    return TxBool(TxV(value).IsNull())
}

@When[os == "JS"]
unsafe func LLVMGetUndef(valueType: LLVMTypeRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(valueType).ctx.Undef(TxT(valueType)))
}

@When[os == "JS"]
unsafe func LLVMGetPoison(valueType: LLVMTypeRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(valueType).ctx.Poison(TxT(valueType)))
}

@When[os == "JS"]
unsafe func LLVMConstInt(intType: LLVMTypeRef, value: UInt64, signExtend: Int32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(intType).ctx.ConstInt(TxT(intType), value, signExtend != 0))
}

@When[os == "JS"]
unsafe func LLVMConstVector(scalarConstantVals: CPointer<LLVMValueRef>, size: UInt32): LLVMValueRef {
    let v = TxVs(scalarConstantVals, size)
    return TxH<LLVMOpaqueValue>(v[0].ty.ctx.ConstAggregate(v[0].ty.ctx.VectorOf(v[0].ty, UInt64(size)), v))
}

@When[os == "JS"]
unsafe func LLVMConstIntGetZExtValue(constantVal: LLVMValueRef): UInt64 {
    return TxV(constantVal).intBits
}

@When[os == "JS"]
unsafe func LLVMConstReal(realType: LLVMTypeRef, value: Float64): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(realType).ctx.ConstFp(TxT(realType), value))
}

@When[os == "JS"]
unsafe func LLVMConstStringInContext(context: LLVMContextRef, str: CString, length: UInt32,
    dontNullTerminate: Int32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxC0(context).ConstBytes(TxBytes(str, Int64(length), dontNullTerminate == 0)))
}

@When[os == "JS"]
unsafe func LLVMConstArray(elementType: LLVMTypeRef, constantVals: CPointer<LLVMValueRef>,
    length: UInt32): LLVMValueRef {
    let element = TxT(elementType)
    let ty = element.ctx.ArrayOf(element, UInt64(length))
    return TxH<LLVMOpaqueValue>(element.ctx.ConstAggregate(ty, TxVs(constantVals, length)))
}

@When[os == "JS"]
unsafe func LLVMConstNamedStruct(structTy: LLVMTypeRef, constantVals: CPointer<LLVMValueRef>,
    count: UInt32): LLVMValueRef {
    let ty = TxT(structTy)
    return TxH<LLVMOpaqueValue>(ty.ctx.ConstAggregate(ty, TxVs(constantVals, count)))
}

@When[os == "JS"]
unsafe func LLVMConstStructInContext(context: LLVMContextRef, constantVals: CPointer<LLVMValueRef>, count: UInt32,
    packed: Int32): LLVMValueRef {
    let v = TxVs(constantVals, count)
    return TxH<LLVMOpaqueValue>(TxC0(context).ConstAggregate(TxC0(context).StructOf(Array<LLType>(v.size,
        {i => v[i].ty}), packed != 0), v))
}

@When[os == "JS"]
unsafe func LLVMConstBitCast(constantVal: LLVMValueRef, toType: LLVMTypeRef): LLVMValueRef {
    let value = TxV(constantVal)
    let target = TxT(toType)
    if (refEq(value.ty, target)) { return constantVal }
    return TxH<LLVMOpaqueValue>(target.ctx.FoldCast(41, value, target).getOrThrow())
}

@When[os == "JS"]
unsafe func LLVMConstIntToPtr(constantVal: LLVMValueRef, toType: LLVMTypeRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(toType).ctx.FoldCast(40, TxV(constantVal), TxT(toType)).getOrThrow())
}

@When[os == "JS"]
unsafe func LLVMConstAddrSpaceCast(constantVal: LLVMValueRef, toType: LLVMTypeRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMConstAddrSpaceCast is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMConstInBoundsGEP2(ty: LLVMTypeRef, constantVal: LLVMValueRef, constantIndices: CPointer<LLVMValueRef>,
    numIndices: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(ty).ctx.ConstGEP(TxT(ty), TxV(constantVal), TxVs(constantIndices, numIndices), true))
}

@When[os == "JS"]
unsafe func LLVMIsAMDNode(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxMdKind(TxV(value)) > 0) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAMDString(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxMdKind(TxV(value)) == 0) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAGlobalVariable(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxV(value).kind == VK.GVar) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAGlobalObject(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxV(value).isGlobal) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAAllocaInst(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxOp(TxV(value), OP_ALLOCA)) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAFunction(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxV(value).kind == VK.Func) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAArgument(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxV(value).kind == VK.Arg) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAInstruction(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxV(value).kind == VK.Inst) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAConstant(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxV(value).isConstant) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAConstantExpr(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxV(value).kind == VK.CExpr) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMGetConstOpcode(constantVal: LLVMValueRef): Int32 {
    return TxV(constantVal).opcode
}

@When[os == "JS"]
unsafe func LLVMIsACallInst(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxOp(TxV(value), OP_CALL)) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAInvokeInst(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxOp(TxV(value), OP_INVOKE)) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsASelectInst(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxOp(TxV(value), OP_SELECT)) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsALoadInst(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxOp(TxV(value), OP_LOAD)) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAConstantPointerNull(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxV(value).kind == VK.CNull && TxV(value).ty.kind == TK_PTR) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAGetElementPtrInst(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxOp(TxV(value), OP_GEP)) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsABitCastInst(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxOp(TxV(value), 41)) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMIsAAddrSpaceCastInst(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxOp(TxV(value), 60)) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMSetOperand(user: LLVMValueRef, index: UInt32, value: LLVMValueRef): Unit {
    TxV(user).ops[Int64(index)].Set(Some(TxV(value)))
    ()
}

@When[os == "JS"]
unsafe func LLVMGetOperand(value: LLVMValueRef, index: UInt32): LLVMValueRef {
    if (Int64(index) < TxV(value).ops.size) { return TxH<LLVMOpaqueValue>(TxV(value).Op(Int64(index))) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMGetNumOperands(value: LLVMValueRef): Int32 {
    return Int32(TxV(value).ops.size)
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetUser(useRef: LLVMUseRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostGetUser is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMIsAConstantInt(value: LLVMValueRef): LLVMValueRef {
    return if (!value.isNull() && TxV(value).kind == VK.CInt) { value } else { LLVMValueRef() }
}

@When[os == "JS"]
unsafe func LLVMGetVolatile(inst: LLVMValueRef): Int32 {
    return TxBool(TxI(inst).volatile)
}

@When[os == "JS"]
unsafe func LLVMGetOrdering(inst: LLVMValueRef): Int32 {
    return Int32(TxI(inst).ordering)
}

@When[os == "JS"]
unsafe func LLVMIsInBounds(gep: LLVMValueRef): Int32 {
    return TxBool(TxV(gep).inbounds)
}

@When[os == "JS"]
unsafe func LLVMGetInstructionCallConv(inst: LLVMValueRef): UInt32 {
    return TxI(inst).cc
}
