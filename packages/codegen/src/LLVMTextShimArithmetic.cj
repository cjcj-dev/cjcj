package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
unsafe func LLVMBuildAdd(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(8, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSub(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(10, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildMul(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(12, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSDiv(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(15, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildUDiv(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(14, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSRem(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(18, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildURem(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(17, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildShl(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(20, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildAShr(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(22, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildLShr(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(21, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFAdd(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(9, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFSub(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(11, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFMul(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(13, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFDiv(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(16, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFRem(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(19, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildNeg(builder: LLVMBuilderRef, value: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(10, TxV(value).ty.ctx.Null(TxV(value).ty), TxV(value), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFNeg(builder: LLVMBuilderRef, value: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).FNeg(TxV(value), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildNot(builder: LLVMBuilderRef, value: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(25, TxV(value),
        TxV(value).ty.ctx.ConstInt(TxV(value).ty, 0xFFFFFFFFFFFFFFFFu64, true), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildAnd(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(23, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildOr(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(24, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildXor(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(25, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildICmp(builder: LLVMBuilderRef, op: Int32, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cmp(OP_ICMP, op, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFCmp(builder: LLVMBuilderRef, op: Int32, left: LLVMValueRef, right: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cmp(OP_FCMP, op, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildTrunc(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(30, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildZExt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(31, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSExt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(32, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFPTrunc(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(37, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFPExt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(38, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFPToUI(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(33, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFPToSI(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(34, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildUIToFP(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(35, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSIToFP(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(36, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildPtrToInt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(39, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildIntToPtr(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(40, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildPointerCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).PointerCast(TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildBitCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(41, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildAddrSpaceCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(60, TxV(value), TxT(destType), TxS(name)))
}
