package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
private func TxMdOf(v: LLValue): LLMDAttach {
    return match (v) {
        case i: LLInst => i.mds
        case g: LLGlobal => g.mds
        case _ => LLMDAttach()
    }
}

@When[os == "JS"]
func TxMdKind(v: LLValue): Int64 {
    return v.md?.kind ?? -1
}

@When[os == "JS"]
private func TxMdOperand(c: LLContext, m: ?LLMD): ?LLValue {
    let node = m ?? return None
    return node.value ?? c.MDValue(node)
}

@When[os == "JS"]
unsafe func LLVMSelfhostInstructionSetMetadata(inst: LLVMValueRef, kind: CString, kindLen: UInt32,
    metadata: LLVMMetadataRef): Unit {
    TxI(inst).mds.Set(LLNames.Id(TxN(kind, UIntNative(kindLen))), TxD(metadata))
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostInstructionCopyMetadata(dest: LLVMValueRef, src: LLVMValueRef): Unit {
    let d = TxI(dest)
    d.dbg = TxI(src).dbg
    for ((k, m) in TxI(src).mds.items) { d.mds.Set(k, Some(m)) }
    ()
}

@When[os == "JS"]
unsafe func LLVMGetMDKindIDInContext(context: LLVMContextRef, name: CString, nameLen: UInt32): UInt32 {
    return LLNames.Id(TxN(name, UIntNative(nameLen)))
}

@When[os == "JS"]
unsafe func LLVMGetMDKindID(name: CString, nameLen: UInt32): UInt32 {
    return LLNames.Id(TxN(name, UIntNative(nameLen)))
}

@When[os == "JS"]
unsafe func LLVMMDStringInContext2(context: LLVMContextRef, str: CString, length: UIntNative): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxC0(context).MDString(TxN(str, length)))
}

@When[os == "JS"]
unsafe func LLVMMDNodeInContext2(context: LLVMContextRef, metadata: CPointer<LLVMMetadataRef>,
    count: UIntNative): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxC0(context).MDNode(TxMds(metadata, count)))
}

@When[os == "JS"]
unsafe func LLVMMetadataAsValue(context: LLVMContextRef, metadata: LLVMMetadataRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxC0(context).MDValue(TxD(metadata).getOrThrow()))
}

@When[os == "JS"]
unsafe func LLVMValueAsMetadata(value: LLVMValueRef): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxV(value).ty.ctx.ValueMD(TxV(value)))
}

@When[os == "JS"]
unsafe func LLVMGetMDString(value: LLVMValueRef, len: CPointer<UInt32>): CString {
    let v = TxV(value)
    if (let Some(m) <- v.md && m.kind == 0) { len.write(UInt32(m.str.size)); return TxC(m.str) }
    len.write(0)
    return TxNull()
}

@When[os == "JS"]
unsafe func LLVMGetMDNodeNumOperands(value: LLVMValueRef): UInt32 {
    let v = TxV(value)
    if (let Some(m) <- v.md && m.kind == 1) { return UInt32(m.ops.size) }
    return 1u32
}

@When[os == "JS"]
unsafe func LLVMGetMDNodeOperands(value: LLVMValueRef, dest: CPointer<LLVMValueRef>): Unit {
    let v = TxV(value)
    let node = v.md.getOrThrow()
    for (i in 0..node.ops.size) {
        let operand: LLVMValueRef = TxOptionalHandle(TxMdOperand(v.ty.ctx, node.ops[i]))
        (dest + i).write(operand)
    }
}

@When[os == "JS"]
unsafe func LLVMHasMetadata(value: LLVMValueRef): Int32 {
    let inst = (TxV(value) as LLInst) ?? return 0
    return TxBool(inst.dbg.isSome() || !inst.mds.items.isEmpty())
}

@When[os == "JS"]
unsafe func LLVMGetMetadata(value: LLVMValueRef, kindID: UInt32): LLVMValueRef {
    let v = TxV(value)
    let m = TxMdOf(v).Get(kindID) ?? return LLVMValueRef()
    return TxH<LLVMOpaqueValue>(v.ty.ctx.MDValue(m))
}

@When[os == "JS"]
unsafe func LLVMSetMetadata(value: LLVMValueRef, kindID: UInt32, node: LLVMValueRef): Unit {
    TxMdOf(TxV(value)).Set(kindID, if (node.isNull()) { None } else { Some(TxV(node).ty.ctx.NodeOf(TxV(node))) })
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostNamedMetadataClearOperands(module: LLVMModuleRef, name: CString, nameLen: UInt32): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostNamedMetadataClearOperands is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostNamedMetadataEraseFromParent(module: LLVMModuleRef, name: CString, nameLen: UInt32): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostNamedMetadataEraseFromParent is not supported by the text IR backend")
}

@When[os == "JS"]
@C
unsafe func LLVMInstructionGetAllMetadataOtherThanDebugLoc(inst: LLVMValueRef,
    numEntries: CPointer<UIntNative>): LLVMValueMetadataEntry {
    let e = TxI(inst).mds.items.toArray()
    numEntries.write(UIntNative(e.size))
    return TxH<LLVMOpaqueValueMetadataEntry>(LLMDEntries(e))
}
