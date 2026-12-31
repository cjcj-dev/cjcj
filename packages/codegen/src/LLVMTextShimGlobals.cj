package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
private func TxArg(f: LLGlobal, index: Int64): ?LLArg {
    return if (index >= 0 && index < f.args.size) { Some(f.args[index]) } else { None }
}

@When[os == "JS"]
private func TxNamed(m: LLModule, name: String, kind: VK): ?LLValue {
    let v = m.symtab.Get(name) ?? return None
    return if (v.kind == kind) { Some(v) } else { None }
}

@When[os == "JS"]
private func TxGetAlign(v: LLValue): UInt32 {
    if (let g: LLGlobal <- v) {
        return g.align
    }
    let i = (v as LLInst) ?? return 0
    if (i.align != 0) {
        return i.align
    }
    let layout = i.parent.getOrThrow().fn.getOrThrow().mod.layout
    let natural = match (i.opcode) {
        case 26 => layout.PrefAlign(i.srcTy.getOrThrow())
        case 28 => layout.Align(i.Op(0).ty)
        case _ => layout.Align(i.ty)
    }
    return UInt32(natural)
}

@When[os == "JS"]
unsafe func LLVMAddFunction(module: LLVMModuleRef, name: CString, functionType: LLVMTypeRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxM(module).AddFunction(TxS(name), TxT(functionType)))
}

@When[os == "JS"]
unsafe func LLVMGetNamedFunction(module: LLVMModuleRef, name: CString): LLVMValueRef {
    return TxOptionalHandle(TxNamed(TxM(module), TxS(name), VK.Func))
}

@When[os == "JS"]
unsafe func LLVMLookupIntrinsicID(name: CString, nameLen: UIntNative): UInt32 {
    return LLIntrinsics.Lookup(TxN(name, nameLen))
}

@When[os == "JS"]
unsafe func LLVMGetIntrinsicDeclaration(module: LLVMModuleRef, id: UInt32, paramTypes: CPointer<LLVMTypeRef>,
    paramCount: UIntNative): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(LLIntrinsics.Declare(TxM(module), id, TxTs(paramTypes, UInt32(paramCount))))
}

@When[os == "JS"]
unsafe func LLVMIntrinsicGetType(context: LLVMContextRef, id: UInt32, paramTypes: CPointer<LLVMTypeRef>,
    paramCount: UIntNative): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(LLIntrinsics.TypeOf(TxC0(context), id, TxTs(paramTypes, UInt32(paramCount))))
}

@When[os == "JS"]
unsafe func LLVMGetFirstFunction(module: LLVMModuleRef): LLVMValueRef {
    return TxOptionalHandle(TxM(module).functions.first)
}

@When[os == "JS"]
unsafe func LLVMGetNextFunction(fn: LLVMValueRef): LLVMValueRef {
    return TxOptionalHandle(TxV(fn).next)
}

@When[os == "JS"]
unsafe func LLVMDeleteFunction(fn: LLVMValueRef): Unit {
    TxG(fn).mod.Delete(TxG(fn))
    ()
}

@When[os == "JS"]
unsafe func LLVMSetGC(fn: LLVMValueRef, name: CString): Unit {
    let g = TxG(fn)
    g.gc = TxS(name)
    ()
}

@When[os == "JS"]
unsafe func LLVMAddGlobal(module: LLVMModuleRef, globalType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxM(module).AddGlobal(TxS(name), TxT(globalType)))
}

@When[os == "JS"]
unsafe func LLVMGetNamedGlobal(module: LLVMModuleRef, name: CString): LLVMValueRef {
    return TxOptionalHandle(TxNamed(TxM(module), TxS(name), VK.GVar))
}

@When[os == "JS"]
unsafe func LLVMGetNamedGlobalAlias(module: LLVMModuleRef, name: CString, nameLen: UIntNative): LLVMValueRef {
    return LLVMValueRef()
}

@When[os == "JS"]
unsafe func LLVMGetNamedGlobalIFunc(module: LLVMModuleRef, name: CString, nameLen: UIntNative): LLVMValueRef {
    return LLVMValueRef()
}

@When[os == "JS"]
unsafe func LLVMGlobalGetValueType(global: LLVMValueRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxG(global).valueTy)
}

@When[os == "JS"]
unsafe func LLVMGetFirstGlobal(module: LLVMModuleRef): LLVMValueRef {
    return TxOptionalHandle(TxM(module).globals.first)
}

@When[os == "JS"]
unsafe func LLVMGetNextGlobal(global: LLVMValueRef): LLVMValueRef {
    return TxOptionalHandle(TxV(global).next)
}

@When[os == "JS"]
unsafe func LLVMDeleteGlobal(global: LLVMValueRef): Unit {
    TxG(global).mod.Delete(TxG(global))
    ()
}

@When[os == "JS"]
unsafe func LLVMGetGlobalParent(global: LLVMValueRef): LLVMModuleRef {
    return TxH<LLVMOpaqueModule>(TxG(global).mod)
}

@When[os == "JS"]
unsafe func LLVMGetValueName(value: LLVMValueRef): CString {
    return TxC(TxV(value).name)
}

@When[os == "JS"]
unsafe func LLVMSetValueName2(value: LLVMValueRef, name: CString, nameLen: UIntNative): Unit {
    Rename(TxV(value), TxN(name, nameLen))
    ()
}

@When[os == "JS"]
unsafe func LLVMGetLinkage(global: LLVMValueRef): Int32 {
    return TxG(global).linkage
}

@When[os == "JS"]
unsafe func LLVMSetLinkage(global: LLVMValueRef, linkage: Int32): Unit {
    let g = TxG(global)
    g.linkage = linkage
    if (linkage == 8 || linkage == 9) { g.visibility = 0 }
    ()
}

@When[os == "JS"]
unsafe func LLVMGetUnnamedAddress(global: LLVMValueRef): Int32 {
    throw UnsupportedException("lltext: LLVMGetUnnamedAddress is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSetUnnamedAddress(global: LLVMValueRef, unnamedAddr: Int32): Unit {
    let g = TxG(global)
    g.unnamedAddr = unnamedAddr
    ()
}

@When[os == "JS"]
unsafe func LLVMIsDeclaration(global: LLVMValueRef): Int32 {
    return TxBool(TxG(global).isDecl)
}

@When[os == "JS"]
unsafe func LLVMIsGlobalConstant(global: LLVMValueRef): Int32 {
    return TxBool(TxG(global).isConst)
}

@When[os == "JS"]
unsafe func LLVMSetGlobalConstant(global: LLVMValueRef, isConstant: Int32): Unit {
    let g = TxG(global)
    g.isConst = isConstant != 0
    ()
}

@When[os == "JS"]
unsafe func LLVMGetVisibility(global: LLVMValueRef): Int32 {
    return TxG(global).visibility
}

@When[os == "JS"]
unsafe func LLVMSetVisibility(global: LLVMValueRef, visibility: Int32): Unit {
    let g = TxG(global)
    g.visibility = visibility
    ()
}

@When[os == "JS"]
unsafe func LLVMSetDLLStorageClass(global: LLVMValueRef, storageClass: Int32): Unit {
    let g = TxG(global)
    g.dllStorage = storageClass
    ()
}

@When[os == "JS"]
unsafe func LLVMGetThreadLocalMode(global: LLVMValueRef): Int32 {
    return TxG(global).threadLocal
}

@When[os == "JS"]
unsafe func LLVMSetThreadLocalMode(global: LLVMValueRef, mode: Int32): Unit {
    throw UnsupportedException("lltext: LLVMSetThreadLocalMode is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetInitializer(global: LLVMValueRef): LLVMValueRef {
    if (TxV(global).ops.size > 0) { return TxH<LLVMOpaqueValue>(TxV(global).Op(0)) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMSetInitializer(global: LLVMValueRef, constantVal: LLVMValueRef): Unit {
    TxV(global).DropOps()
    if (!constantVal.isNull()) { TxV(global).AddOp(TxV(constantVal)) }
    ()
}

@When[os == "JS"]
unsafe func LLVMGetAlignment(value: LLVMValueRef): UInt32 {
    return TxGetAlign(TxV(value))
}

@When[os == "JS"]
unsafe func LLVMSetAlignment(value: LLVMValueRef, bytes: UInt32): Unit {
    let v = TxV(value)
    if (let i: LLInst <- v) { i.align = bytes } else { let g = TxG(value); g.align = bytes }
    ()
}

@When[os == "JS"]
unsafe func LLVMSetSection(global: LLVMValueRef, section: CString): Unit {
    let g = TxG(global)
    g.section = TxS(section)
    ()
}

@When[os == "JS"]
unsafe func LLVMGetOrInsertComdat(module: LLVMModuleRef, name: CString): LLVMComdatRef {
    let m = TxM(module)
    m.comdats[TxS(name)] = 0
    return TxH<LLVMOpaqueComdat>(LLComdat(TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMSetComdat(global: LLVMValueRef, comdat: LLVMComdatRef): Unit {
    let g = TxG(global)
    g.comdat = if (comdat.isNull()) { "" } else { TxCd(comdat).name }
    ()
}

@When[os == "JS"]
unsafe func LLVMGlobalSetMetadata(global: LLVMValueRef, kind: UInt32, metadata: LLVMMetadataRef): Unit {
    TxG(global).mds.Set(kind, TxD(metadata))
    ()
}

@When[os == "JS"]
unsafe func LLVMGlobalEraseMetadata(global: LLVMValueRef, kind: UInt32): Unit {
    TxG(global).mds.Erase(kind)
    ()
}

@When[os == "JS"]
unsafe func LLVMGlobalClearMetadata(global: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMGlobalClearMetadata is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGlobalCopyAllMetadata(value: LLVMValueRef, numEntries: CPointer<UIntNative>): LLVMValueMetadataEntry {
    let e = TxG(value).mds.items.toArray()
    numEntries.write(UIntNative(e.size))
    return TxH<LLVMOpaqueValueMetadataEntry>(LLMDEntries(e))
}

@When[os == "JS"]
unsafe func LLVMDisposeValueMetadataEntries(entries: LLVMValueMetadataEntry): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMValueMetadataEntriesGetKind(entries: LLVMValueMetadataEntry, index: UInt32): UInt32 {
    return TxEn(entries).items[Int64(index)][0]
}

@When[os == "JS"]
unsafe func LLVMValueMetadataEntriesGetMetadata(entries: LLVMValueMetadataEntry, index: UInt32): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxEn(entries).items[Int64(index)][1])
}

@When[os == "JS"]
unsafe func LLVMGlobalObjectAddStringAttribute(gv: LLVMValueRef, k: CString, kLen: UInt32, v: CString,
    vLen: UInt32): Unit {
    TxG(gv).attrs.Add(TX_FN, TxG(gv).mod.ctx.StringAttr(TxN(k, UIntNative(kLen)), TxN(v, UIntNative(vLen))))
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalVariableAddDebugInfo(gv: LLVMValueRef, expression: LLVMMetadataRef): Unit {
    TxG(gv).mds.items.add((LLNames.Id("dbg"), TxD(expression).getOrThrow()))
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalVariableAddEnumAttribute(gv: LLVMValueRef, kindId: UInt32): Unit {
    TxG(gv).attrs.Add(TX_FN, TxG(gv).mod.ctx.EnumAttr(kindId, 0, None))
    ()
}

@When[os == "JS"]
unsafe func LLVMCountParams(fn: LLVMValueRef): UInt32 {
    return UInt32(TxG(fn).args.size)
}

@When[os == "JS"]
unsafe func LLVMGetParam(fn: LLVMValueRef, index: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxG(fn).args[Int64(index)])
}

@When[os == "JS"]
unsafe func LLVMGetParamParent(arg: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxA(arg).fn)
}

@When[os == "JS"]
unsafe func LLVMGetFirstParam(fn: LLVMValueRef): LLVMValueRef {
    return TxOptionalHandle(TxArg(TxG(fn), 0))
}

@When[os == "JS"]
unsafe func LLVMGetNextParam(arg: LLVMValueRef): LLVMValueRef {
    let current = TxA(arg)
    return TxOptionalHandle(TxArg(current.fn, current.index + 1))
}

@When[os == "JS"]
unsafe func LLVMGetPreviousParam(arg: LLVMValueRef): LLVMValueRef {
    let current = TxA(arg)
    return TxOptionalHandle(TxArg(current.fn, current.index - 1))
}

@When[os == "JS"]
unsafe func LLVMHasPersonalityFn(fn: LLVMValueRef): Int32 {
    return TxBool(TxG(fn).personality.value.isSome())
}

@When[os == "JS"]
unsafe func LLVMGetPersonalityFn(fn: LLVMValueRef): LLVMValueRef {
    return TxOptionalHandle(TxG(fn).personality.value)
}

@When[os == "JS"]
unsafe func LLVMSetPersonalityFn(fn: LLVMValueRef, personalityFn: LLVMValueRef): Unit {
    TxG(fn).SetPersonality(if (personalityFn.isNull()) { None } else { Some(TxV(personalityFn)) })
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostMarkPackageInitFunctions(root: LLVMValueRef): Unit {
    MarkPackageInit(TxG(root))
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalObjectHasEmptySection(globalObject: LLVMValueRef): Int32 {
    return TxBool(TxG(globalObject).section.isEmpty())
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalVariableCopyAttributes(dest: LLVMValueRef, source: LLVMValueRef): Unit {
    let dst = TxG(dest)
    let src = TxG(source)
    dst.attrs.sets.clear()
    for ((index, attrs) in src.attrs.sets) {
        for (attr in attrs) {
            dst.attrs.Add(index, attr)
        }
    }
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalVariableCopyAttributesFrom(dest: LLVMValueRef, source: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostGlobalVariableCopyAttributesFrom is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalVariableHasAttribute(gv: LLVMValueRef, kind: CString, kindLen: UInt32): Int32 {
    return TxBool(TxG(gv).attrs.Find(TX_FN, TxN(kind, UIntNative(kindLen)), true).isSome())
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalVariableRemoveAttribute(gv: LLVMValueRef, kind: CString, kindLen: UInt32): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostGlobalVariableRemoveAttribute is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostFunctionGetAddressSpace(function: LLVMValueRef): UInt32 {
    throw UnsupportedException("lltext: LLVMSelfhostFunctionGetAddressSpace is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostFunctionCreateWithAddressSpace(fnTy: LLVMTypeRef, linkage: UInt32, addrSpace: UInt32,
    name: CString, nameLen: UInt32, module: LLVMModuleRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostFunctionCreateWithAddressSpace is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostFunctionCopyAttributesFrom(dest: LLVMValueRef, source: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostFunctionCopyAttributesFrom is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalValueRemoveDeadConstantUsers(globalValue: LLVMValueRef): Unit {
    TxG(globalValue).mod.ctx.RemoveDeadConstantUsers(TxV(globalValue))
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalValueSetDSOLocal(globalValue: LLVMValueRef, local: Int32): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostGlobalValueSetDSOLocal is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetGC(fn: LLVMValueRef): CString {
    let gc = TxG(fn).gc
    return if (gc.isEmpty()) { TxNull() } else { TxC(gc) }
}
