package cjcj::codegen

@When[os == "JS"]
import cjcj::basic.VfsFile as File
@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
private func TxWrite(m: LLModule, path: String): Int32 {
    try {
        File.writeTo(path, LLPrinter.Print(m).toArray())
        return 0
    } catch (e: Exception) {
        eprintln("error: cannot write textual IR " + path + ": " + e.message)
        return 1
    }
}

@When[os == "JS"]
unsafe func LLVMContextCreate(): LLVMContextRef {
    return TxH<LLVMOpaqueContext>(LLContext())
}

@When[os == "JS"]
unsafe func LLVMContextDispose(context: LLVMContextRef): Unit {
    TxC0(context).Dispose()
    ()
}

@When[os == "JS"]
unsafe func LLVMModuleCreateWithNameInContext(moduleID: CString, context: LLVMContextRef): LLVMModuleRef {
    return TxH<LLVMOpaqueModule>(LLModule(TxC0(context), TxS(moduleID)))
}

@When[os == "JS"]
unsafe func LLVMDisposeModule(module: LLVMModuleRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMSetDataLayout(module: LLVMModuleRef, dataLayout: CString): Unit {
    TxM(module).SetLayout(TxS(dataLayout))
    ()
}

@When[os == "JS"]
unsafe func LLVMSetTarget(module: LLVMModuleRef, triple: CString): Unit {
    let m = TxM(module)
    m.triple = TxS(triple)
    ()
}

@When[os == "JS"]
unsafe func LLVMGetModuleContext(module: LLVMModuleRef): LLVMContextRef {
    return TxH<LLVMOpaqueContext>(TxM(module).ctx)
}

@When[os == "JS"]
unsafe func LLVMSetSourceFileName(module: LLVMModuleRef, name: CString, len: UIntNative): Unit {
    let m = TxM(module)
    m.sourceName = TxN(name, len)
    ()
}

@When[os == "JS"]
unsafe func LLVMGetSourceFileName(module: LLVMModuleRef, len: CPointer<UIntNative>): CString {
    len.write(UIntNative(TxM(module).sourceName.size))
    return TxC(TxM(module).sourceName)
}

@When[os == "JS"]
unsafe func LLVMAddModuleFlag(module: LLVMModuleRef, behavior: Int32, key: CString, keyLen: UIntNative,
    value: LLVMMetadataRef): Unit {
    let mod = TxM(module)
    let c = mod.ctx
    let flags = mod.NamedMD("llvm.module.flags", true).getOrThrow()
    let behaviorValue = c.ConstInt(c.Int(32), UInt64(behavior) + 1, false)
    flags.ops.add(c.MDNode([Some(c.ValueMD(behaviorValue)), Some(c.MDString(TxN(key, keyLen))), TxD(value)]))
    ()
}

@When[os == "JS"]
unsafe func LLVMGetFirstNamedMetadata(module: LLVMModuleRef): LLVMNamedMDNodeRef {
    let entries = TxM(module).named
    if (entries.isEmpty()) { return LLVMNamedMDNodeRef() }
    return TxH<LLVMOpaqueNamedMDNode>(entries[0])
}

@When[os == "JS"]
unsafe func LLVMGetLastNamedMetadata(module: LLVMModuleRef): LLVMNamedMDNodeRef {
    throw UnsupportedException("lltext: LLVMGetLastNamedMetadata is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetNextNamedMetadata(namedMDNode: LLVMNamedMDNodeRef): LLVMNamedMDNodeRef {
    return TxOptionalHandle(TxNm(namedMDNode).next)
}

@When[os == "JS"]
unsafe func LLVMGetPreviousNamedMetadata(namedMDNode: LLVMNamedMDNodeRef): LLVMNamedMDNodeRef {
    throw UnsupportedException("lltext: LLVMGetPreviousNamedMetadata is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetNamedMetadata(module: LLVMModuleRef, name: CString, nameLen: UIntNative): LLVMNamedMDNodeRef {
    return TxOptionalHandle(TxM(module).NamedMD(TxN(name, nameLen), false))
}

@When[os == "JS"]
unsafe func LLVMGetOrInsertNamedMetadata(module: LLVMModuleRef, name: CString,
    nameLen: UIntNative): LLVMNamedMDNodeRef {
    return TxOptionalHandle(TxM(module).NamedMD(TxN(name, nameLen), true))
}

@When[os == "JS"]
unsafe func LLVMGetNamedMetadataName(namedMDNode: LLVMNamedMDNodeRef, nameLen: CPointer<UIntNative>): CString {
    nameLen.write(UIntNative(TxNm(namedMDNode).name.size))
    return TxC(TxNm(namedMDNode).name)
}

@When[os == "JS"]
unsafe func LLVMGetNamedMetadataNumOperands(module: LLVMModuleRef, name: CString): UInt32 {
    return UInt32(TxM(module).NamedMD(TxS(name), false)?.ops.size ?? 0)
}

@When[os == "JS"]
unsafe func LLVMGetNamedMetadataOperands(module: LLVMModuleRef, name: CString, dest: CPointer<LLVMValueRef>): Unit {
    let mod = TxM(module)
    let node = mod.NamedMD(TxS(name), false) ?? return ()
    for (i in 0..node.ops.size) {
        (dest + i).write(TxH<LLVMOpaqueValue>(mod.ctx.MDValue(node.ops[i])))
    }
}

@When[os == "JS"]
unsafe func LLVMAddNamedMetadataOperand(module: LLVMModuleRef, name: CString, value: LLVMValueRef): Unit {
    let mod = TxM(module)
    mod.NamedMD(TxS(name), true).getOrThrow().ops.add(mod.ctx.NodeOf(TxV(value)))
    ()
}

@When[os == "JS"]
unsafe func LLVMWriteBitcodeToFile(module: LLVMModuleRef, path: CString): Int32 {
    return TxWrite(TxM(module), TxS(path))
}

@When[os == "JS"]
unsafe func LLVMPrintModuleToString(module: LLVMModuleRef): CString {
    return LibC.mallocCString(LLPrinter.Print(TxM(module)))
}

@When[os == "JS"]
unsafe func LLVMPrintTypeToString(ty: LLVMTypeRef): CString {
    return LibC.mallocCString(TxT(ty).text)
}

@When[os == "JS"]
unsafe func LLVMPrintValueToString(value: LLVMValueRef): CString {
    throw UnsupportedException("lltext: LLVMPrintValueToString is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDisposeMessage(message: CString): Unit {
    LibC.free(message)
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetInlineAsm(fnTy: LLVMTypeRef, asmStr: CString, asmLen: UIntNative, constraints: CString,
    constraintsLen: UIntNative, hasSideEffects: Int32, isAlignStack: Int32, dialect: Int32,
    canThrow: Int32): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostGetInlineAsm is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostAppendModuleInlineAsm(module: LLVMModuleRef, asmStr: CString, asmLen: UIntNative): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostAppendModuleInlineAsm is not supported by the text IR backend")
}
