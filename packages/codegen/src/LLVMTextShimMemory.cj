package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

// The shim's ordering encoding to LLVM's AtomicOrdering.
@When[os == "JS"]
private func TxOrder(code: UInt32): UInt32 {
    return match (code) {
        case 0 => 2
        case 1 | 2 => 4
        case 3 => 5
        case 4 => 6
        case _ => 7
    }
}

@When[os == "JS"]
private func TxFailureOrder(success: UInt32): UInt32 {
    return match (success) {
        case 2 | 5 => 2
        case 4 | 6 => 4
        case _ => 7
    }
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateAtomicCmpXchg(builder: LLVMBuilderRef, ptr: LLVMValueRef, cmp: LLVMValueRef,
    newValue: LLVMValueRef, alignBytes: UInt32, successOrdering: UInt32, failureOrdering: UInt32,
    isWeak: Int32): LLVMValueRef {
    let b = TxBd(builder)
    let c = b.ctx
    let i = b.Emit(OP_CMPXCHG, c.StructOf([TxV(cmp).ty, c.Int(1)], false), [TxV(ptr), TxV(cmp), TxV(newValue)], "")
    i.align = alignBytes
    i.ordering = TxOrder(successOrdering)
    i.failOrdering = TxFailureOrder(i.ordering)
    i.weak = isWeak != 0
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateAtomicRMW(builder: LLVMBuilderRef, op: UInt32, ptr: LLVMValueRef, value: LLVMValueRef,
    alignBytes: UInt32, ordering: UInt32): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_RMW, TxV(value).ty, [TxV(ptr), TxV(value)], "")
    i.pred = Int32(op)
    i.align = alignBytes
    i.ordering = TxOrder(ordering)
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateAtomicLoad(builder: LLVMBuilderRef, valueType: LLVMTypeRef, ptr: LLVMValueRef,
    alignBytes: UInt32, ordering: UInt32, name: CString): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_LOAD, TxT(valueType), [TxV(ptr)], TxS(name))
    i.align = alignBytes
    i.ordering = TxOrder(ordering)
    if (i.ordering == 5 || i.ordering == 6) { i.ordering = 7 }
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateAtomicStore(builder: LLVMBuilderRef, value: LLVMValueRef, ptr: LLVMValueRef,
    alignBytes: UInt32, ordering: UInt32): LLVMValueRef {
    let b = TxBd(builder)
    let i = b.Emit(OP_STORE, b.ctx.Void(), [TxV(value), TxV(ptr)], "")
    i.align = alignBytes
    i.ordering = TxOrder(ordering)
    if (i.ordering == 4 || i.ordering == 6) { i.ordering = 7 }
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateFence(builder: LLVMBuilderRef, ordering: UInt32, singleThread: Int32): LLVMValueRef {
    let b = TxBd(builder)
    let i = b.Emit(OP_FENCE, b.ctx.Void(), Array<LLValue>(), "")
    i.ordering = TxOrder(ordering)
    i.singleThread = singleThread != 0
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateVolatileLoad(builder: LLVMBuilderRef, valueType: LLVMTypeRef, ptr: LLVMValueRef,
    alignBytes: UInt32, name: CString): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_LOAD, TxT(valueType), [TxV(ptr)], TxS(name))
    i.align = alignBytes
    i.volatile = true
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateVolatileStore(builder: LLVMBuilderRef, value: LLVMValueRef, ptr: LLVMValueRef,
    alignBytes: UInt32): LLVMValueRef {
    let b = TxBd(builder)
    let i = b.Emit(OP_STORE, b.ctx.Void(), [TxV(value), TxV(ptr)], "")
    i.align = alignBytes
    i.volatile = true
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateGCReadStaticAgg(builder: LLVMBuilderRef, module: LLVMModuleRef, aggType: LLVMTypeRef,
    dest: LLVMValueRef, source: LLVMValueRef, size: LLVMValueRef, sizeType: LLVMTypeRef): LLVMValueRef {
    return TxOptionalHandle(TxBd(builder).StaticAggregate(TxM(module), "llvm.cj.gcread.static.struct",
        TxV(dest), TxV(source), TxV(size), TxT(sizeType), false))
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateGCWriteStaticAgg(builder: LLVMBuilderRef, module: LLVMModuleRef, aggType: LLVMTypeRef,
    dest: LLVMValueRef, source: LLVMValueRef, size: LLVMValueRef, sizeType: LLVMTypeRef): LLVMValueRef {
    if (TxV(size).IsNull()) { return LLVMValueRef() }
    return TxOptionalHandle(TxBd(builder).StaticAggregate(TxM(module), "llvm.cj.gcwrite.static.struct",
        TxV(dest), TxV(source), TxV(size), TxT(sizeType), false))
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateCopyNoRefStruct(builder: LLVMBuilderRef, module: LLVMModuleRef, aggType: LLVMTypeRef,
    dest: LLVMValueRef, source: LLVMValueRef, size: LLVMValueRef, sizeType: LLVMTypeRef): LLVMValueRef {
    let i = TxBd(builder).StaticAggregate(TxM(module), "llvm.cj.copy.no.ref.struct", TxV(dest), TxV(source),
        TxV(size), TxT(sizeType), true).getOrThrow()
    let c = TxM(module).ctx
    i.attrs.Add(TX_FN, c.EnumAttr(LLNames.Id("nounwind"), 0, None))
    i.attrs.Add(TX_FN, c.StringAttr("gc-leaf-function", ""))
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMBuildAlloca(builder: LLVMBuilderRef, valueType: LLVMTypeRef, name: CString): LLVMValueRef {
    // LLVM gives every scalar alloca an `i32 1` array-size operand, and passes read it back.
    let ctx = TxBd(builder).ctx
    let i = TxBd(builder).Emit(OP_ALLOCA, ctx.Ptr(0), [ctx.ConstInt(ctx.Int(32), 1, false)], TxS(name))
    i.srcTy = Some(TxT(valueType))
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMBuildArrayAlloca(builder: LLVMBuilderRef, valueType: LLVMTypeRef, value: LLVMValueRef,
    name: CString): LLVMValueRef {
    let b = TxBd(builder)
    let i = b.Emit(OP_ALLOCA, b.ctx.Ptr(0), [TxV(value)], TxS(name))
    i.srcTy = Some(TxT(valueType))
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMBuildLoad2(builder: LLVMBuilderRef, valueType: LLVMTypeRef, pointer: LLVMValueRef,
    name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_LOAD, TxT(valueType), [TxV(pointer)], TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildStore(builder: LLVMBuilderRef, value: LLVMValueRef, pointer: LLVMValueRef): LLVMValueRef {
    let b = TxBd(builder)
    return TxH<LLVMOpaqueValue>(b.Emit(OP_STORE, b.ctx.Void(), [TxV(value), TxV(pointer)], ""))
}

@When[os == "JS"]
unsafe func LLVMSetVolatile(memoryAccessInst: LLVMValueRef, isVolatile: Int32): Unit {
    let i = TxI(memoryAccessInst)
    i.volatile = isVolatile != 0
    ()
}

@When[os == "JS"]
unsafe func LLVMBuildMemSet(builder: LLVMBuilderRef, pointer: LLVMValueRef, value: LLVMValueRef, len: LLVMValueRef,
    align: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).MemSet(TxV(pointer), TxV(value), TxV(len), align))
}

@When[os == "JS"]
unsafe func LLVMBuildMemCpy(builder: LLVMBuilderRef, dest: LLVMValueRef, destAlign: UInt32, src: LLVMValueRef,
    srcAlign: UInt32, size: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).MemTransfer("llvm.memcpy", TxV(dest), destAlign, TxV(src),
        srcAlign, TxV(size)))
}

@When[os == "JS"]
unsafe func LLVMBuildMemMove(builder: LLVMBuilderRef, dest: LLVMValueRef, destAlign: UInt32, src: LLVMValueRef,
    srcAlign: UInt32, size: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).MemTransfer("llvm.memmove", TxV(dest), destAlign, TxV(src),
        srcAlign, TxV(size)))
}

@When[os == "JS"]
unsafe func CJCLLVMHasStoreCJStrength(): UInt8 {
    return 0u8
}

@When[os == "JS"]
unsafe func CJCSetStoreCJStrength(storeInst: LLVMValueRef, strength: UInt32): Unit {
    ()
}
