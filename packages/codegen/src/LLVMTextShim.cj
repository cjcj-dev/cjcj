package cjcj::codegen

@When[os == "JS"]
import std.collection.{ArrayList, HashMap}
@When[os == "JS"]
import cjcj::basic.VfsFile as File
@When[os == "JS"]
import std.sync.Mutex
@When[os == "JS"]
import cjcj::lltext.*

/*
 * The LLVM-C surface CodeGen uses, implemented over the in-memory IR model in
 * cjcj::lltext. Browser builds have no libLLVM: modules are written as textual
 * IR for a separate opt/llc step. Native builds keep the foreign declarations.
 */
@When[os == "JS"]
private const TX_FN: UInt32 = 0xFFFFFFFF
@When[os == "JS"]
private let txLock: Mutex = Mutex()
@When[os == "JS"]
private let txStrings: HashMap<String, CString> = HashMap<String, CString>()

@When[os == "JS"]
private func TxH<T>(obj: LLObj): CPointer<T> where T <: CType {
    return unsafe { CPointer<T>(CPointer<UInt8>() + Int64(LLHandles.Of(obj))) }
}

@When[os == "JS"]
private func TxBool(value: Bool): Int32 {
    return if (value) { 1 } else { 0 }
}

// Strings owned by the IR live as long as the process, like LLVM-C's borrowed names.
@When[os == "JS"]
private func TxC(text: String): CString {
    synchronized(txLock) {
        if (let Some(c) <- txStrings.get(text)) {
            return c
        }
        let c = unsafe { LibC.mallocCString(text) }
        txStrings[text] = c
        return c
    }
}

@When[os == "JS"]
private func TxNull(): CString {
    return unsafe { CString(CPointer<UInt8>()) }
}

@When[os == "JS"]
private func TxS(text: CString): String {
    return if (text.isNull()) { "" } else { text.toString() }
}

@When[os == "JS"]
private func TxBytes(text: CString, size: Int64, terminate: Bool): Array<UInt8> {
    let chars = text.getChars()
    return Array<UInt8>(if (terminate) { size + 1 } else { size }, {i =>
        if (i < size) { unsafe { (chars + i).read() } } else { 0u8 }
    })
}

@When[os == "JS"]
private func TxN(text: CString, size: UIntNative): String {
    return if (text.isNull() || size == 0) { "" } else { String.fromUtf8(TxBytes(text, Int64(size), false)) }
}

@When[os == "JS"]
private func TxQ(text: String): String {
    return "\"" + LLPrinter.Escape(text.toArray()) + "\""
}

@When[os == "JS"]
private func TxD(p: LLVMMetadataRef): ?LLMD {
    return if (p.isNull()) { None } else { TxObj(p.toUIntNative()) as LLMD }
}

@When[os == "JS"]
private func TxI(p: LLVMValueRef): LLInst {
    return (TxObj(p.toUIntNative()) as LLInst) ?? throw IllegalArgumentException("lltext: not an instruction")
}

@When[os == "JS"]
private func TxG(p: LLVMValueRef): LLGlobal {
    return (TxObj(p.toUIntNative()) as LLGlobal) ?? throw IllegalArgumentException("lltext: not a global")
}

@When[os == "JS"]
private func TxA(p: LLVMValueRef): LLArg {
    return (TxObj(p.toUIntNative()) as LLArg) ?? throw IllegalArgumentException("lltext: not an argument")
}

@When[os == "JS"]
private func TxArg(f: LLGlobal, index: Int64): ?LLArg {
    return if (index >= 0 && index < f.args.size) { Some(f.args[index]) } else { None }
}

@When[os == "JS"]
private func TxAt(p: LLVMValueRef): LLAttrs {
    return if (let i: LLInst <- TxV(p)) { i.attrs } else { TxG(p).attrs }
}

@When[os == "JS"]
private func TxMdOf(v: LLValue): LLMDAttach {
    return match (v) {
        case i: LLInst => i.mds
        case g: LLGlobal => g.mds
        case _ => LLMDAttach()
    }
}

@When[os == "JS"]
private func TxMdKind(v: LLValue): Int64 {
    return if (let Some(m) <- v.md) { m.kind } else { -1 }
}

@When[os == "JS"]
private func TxMdOperand(c: LLContext, m: ?LLMD): ?LLValue {
    let node = m ?? return None
    return node.value ?? c.MDValue(node)
}

@When[os == "JS"]
private func TxOp(v: LLValue, op: Int32): Bool {
    return v.kind == VK.Inst && v.opcode == op
}

@When[os == "JS"]
private func TxSret(attrs: LLAttrs): ?LLAttr {
    return if (let Some(a) <- attrs.Find(1, "sret", false)) { Some(a) } else { attrs.Find(2, "sret", false) }
}

@When[os == "JS"]
private func TxNamed(m: LLModule, name: String, kind: VK): ?LLValue {
    let v = m.symtab.Get(name) ?? return None
    return if (v.kind == kind) { Some(v) } else { None }
}

@When[os == "JS"]
private func TxSized(t: LLType): Bool {
    if (t.isOpaque || t.kind == TK_VOID || t.kind == TK_FUNC || t.kind == TK_LABEL || t.kind == TK_METADATA) {
        return false
    }
    for (e in t.elems) {
        if (!TxSized(e)) {
            return false
        }
    }
    return if (let Some(e) <- t.elem) { TxSized(e) } else { true }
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
private func TxPos(b: LLBuilder, i: LLInst): Unit {
    b.block = i.parent
    b.before = Some(i)
    b.dbg = i.dbg
}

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
private func TxFail(success: UInt32): UInt32 {
    return match (success) {
        case 2 | 5 => 2
        case 4 | 6 => 4
        case _ => 7
    }
}

@When[os == "JS"]
private func TxTs(p: CPointer<LLVMTypeRef>, count: UInt32): Array<LLType> {
    return Array<LLType>(Int64(count), {i => TxT(unsafe { (p + i).read() })})
}

@When[os == "JS"]
private func TxVs(p: CPointer<LLVMValueRef>, count: UInt32): Array<LLValue> {
    return Array<LLValue>(Int64(count), {i => TxV(unsafe { (p + i).read() })})
}

@When[os == "JS"]
private func TxMds(p: CPointer<LLVMMetadataRef>, count: UIntNative): Array<?LLMD> {
    return Array<?LLMD>(Int64(count), {i => TxD(unsafe { (p + i).read() })})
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
class LLBuffer <: LLObj {
    LLBuffer(let text: String) {}
}

@When[os == "JS"]
private func TxFs(key: String, text: String): LLField {
    let f = LLField(key)
    f.raw = text
    f.text = if (text.isEmpty()) { "" } else { TxQ(text) }
    return f
}

@When[os == "JS"]
private func TxFn(key: String, value: UInt64): LLField {
    let f = LLField(key)
    f.num = value
    f.text = if (value == 0 && key != "line") { "" } else { value.toString() }
    return f
}

@When[os == "JS"]
private func TxFb(key: String, value: Bool): LLField {
    let f = LLField(key)
    f.text = if (value) { "true" } else if (key == "splitDebugInlining") { "false" } else { "" }
    return f
}

@When[os == "JS"]
private func TxFm(key: String, node: ?LLMD): LLField {
    let f = LLField(key)
    f.md = node
    return f
}

@When[os == "JS"]
private func TxFz(key: String, node: ?LLMD): LLField {
    let f = TxFm(key, node)
    f.text = "null"
    return f
}

// Fields at their default value are left out, as LLVM's own writer does.
@When[os == "JS"]
private func TxKeep(fields: Array<LLField>): Array<LLField> {
    let kept = ArrayList<LLField>()
    for (f in fields) {
        let required = f.key == "filename" || f.key == "directory"
        if (f.md.isSome() || !f.text.isEmpty() || required) {
            if (f.md.isNone() && f.text.isEmpty()) {
                f.text = "\"\""
            }
            kept.add(f)
        }
    }
    return kept.toArray()
}

@When[os == "JS"]
private func TxDI(b: LLDIBuilder, tag: String, isDistinct: Bool, fields: Array<LLField>): LLMD {
    return b.mod.ctx.DINode(tag, isDistinct, TxKeep(fields))
}

@When[os == "JS"]
private func TxSp(isLocal: Int32, isDefinition: Int32, isOptimized: Int32): UInt32 {
    return (if (isLocal != 0) { 4u32 } else { 0u32 }) | (if (isDefinition != 0) { 8u32 } else { 0u32 }) |
        (if (isOptimized != 0) { 16u32 } else { 0u32 })
}

@When[os == "JS"]
private func TxFunc(b: LLDIBuilder, scope: ?LLMD, name: String, linkageName: String, file: ?LLMD, line: UInt32,
    ty: ?LLMD, scopeLine: UInt32, flags: UInt32, spFlags: UInt32, declaration: ?LLMD): LLMD {
    let isDefinition = (spFlags & 8) != 0
    return TxDI(b, "DISubprogram", isDefinition, [TxFs("name", name), TxFs("linkageName", linkageName),
        TxFm("scope", scope), TxFm("file", file), TxFn("line", UInt64(line)), TxFm("type", ty),
        TxFn("scopeLine", UInt64(scopeLine)), TxFn("flags", UInt64(flags)), TxFn("spFlags", UInt64(spFlags)),
        TxFm("unit", if (isDefinition) { b.unit } else { None }), TxFm("declaration", declaration)])
}

@When[os == "JS"]
private func TxNum(m: ?LLMD, key: String): UInt64 {
    return m?.Field(key)?.num ?? 0
}

@When[os == "JS"]
private func TxSub(m: ?LLMD, key: String): ?LLMD {
    let node = m ?? return None
    let f = node.Field(key) ?? return None
    return f.md
}

@When[os == "JS"]
private func TxObj(handle: UIntNative): LLObj {
    return LLHandles.Get(handle) ?? throw IllegalArgumentException("lltext: null or stale handle")
}

@When[os == "JS"]
private func TxC0(p: LLVMContextRef): LLContext {
    return (TxObj(p.toUIntNative()) as LLContext) ?? throw IllegalArgumentException("lltext: bad LLContext handle")
}

@When[os == "JS"]
private func TxM(p: LLVMModuleRef): LLModule {
    return (TxObj(p.toUIntNative()) as LLModule) ?? throw IllegalArgumentException("lltext: bad LLModule handle")
}

@When[os == "JS"]
private func TxT(p: LLVMTypeRef): LLType {
    return (TxObj(p.toUIntNative()) as LLType) ?? throw IllegalArgumentException("lltext: bad LLType handle")
}

@When[os == "JS"]
private func TxV(p: LLVMValueRef): LLValue {
    return (TxObj(p.toUIntNative()) as LLValue) ?? throw IllegalArgumentException("lltext: bad LLValue handle")
}

@When[os == "JS"]
private func TxB(p: LLVMBasicBlockRef): LLBlock {
    return (TxObj(p.toUIntNative()) as LLBlock) ?? throw IllegalArgumentException("lltext: bad LLBlock handle")
}

@When[os == "JS"]
private func TxBd(p: LLVMBuilderRef): LLBuilder {
    return (TxObj(p.toUIntNative()) as LLBuilder) ?? throw IllegalArgumentException("lltext: bad LLBuilder handle")
}

@When[os == "JS"]
private func TxNm(p: LLVMNamedMDNodeRef): LLNamedMD {
    return (TxObj(p.toUIntNative()) as LLNamedMD) ?? throw IllegalArgumentException("lltext: bad LLNamedMD handle")
}

@When[os == "JS"]
private func TxEn(p: LLVMValueMetadataEntry): LLMDEntries {
    return (TxObj(p.toUIntNative()) as LLMDEntries) ?? throw IllegalArgumentException("lltext: bad LLMDEntries handle")
}

@When[os == "JS"]
private func TxAt0(p: LLVMAttributeRef): LLAttr {
    return (TxObj(p.toUIntNative()) as LLAttr) ?? throw IllegalArgumentException("lltext: bad LLAttr handle")
}

@When[os == "JS"]
private func TxU(p: LLVMUseRef): LLUse {
    return (TxObj(p.toUIntNative()) as LLUse) ?? throw IllegalArgumentException("lltext: bad LLUse handle")
}

@When[os == "JS"]
private func TxCd(p: LLVMComdatRef): LLComdat {
    return (TxObj(p.toUIntNative()) as LLComdat) ?? throw IllegalArgumentException("lltext: bad LLComdat handle")
}

@When[os == "JS"]
private func TxDb(p: LLVMDIBuilderRef): LLDIBuilder {
    return (TxObj(p.toUIntNative()) as LLDIBuilder) ?? throw IllegalArgumentException("lltext: bad LLDIBuilder handle")
}

@When[os == "JS"]
private func TxLi(p: LLVMSelfhostLoopInfoRef): LLLoopInfo {
    return (TxObj(p.toUIntNative()) as LLLoopInfo) ?? throw IllegalArgumentException("lltext: bad LLLoopInfo handle")
}

@When[os == "JS"]
private func TxLp(p: LLVMSelfhostLoopRef): LLLoop {
    return (TxObj(p.toUIntNative()) as LLLoop) ?? throw IllegalArgumentException("lltext: bad LLLoop handle")
}

@When[os == "JS"]
private func TxTd(p: LLVMTargetDataRef): LLLayout {
    return (TxObj(p.toUIntNative()) as LLLayout) ?? throw IllegalArgumentException("lltext: bad LLLayout handle")
}

@When[os == "JS"]
private func TxMb(p: LLVMMemoryBufferRef): LLBuffer {
    return (TxObj(p.toUIntNative()) as LLBuffer) ?? throw IllegalArgumentException("lltext: bad LLBuffer handle")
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
unsafe func LLVMAddModuleFlag(module: LLVMModuleRef, behavior: Int32, key: CString, keyLen: UIntNative, value: LLVMMetadataRef): Unit {
    let c = TxM(module).ctx
    let flags = TxM(module).NamedMD("llvm.module.flags", true).getOrThrow()
    flags.ops.add(c.MDNode([Some(c.ValueMD(c.ConstInt(c.Int(32), UInt64(behavior) + 1, false))), Some(c.MDString(TxN(key, keyLen))), TxD(value)]))
    ()
}

@When[os == "JS"]
unsafe func LLVMGetFirstNamedMetadata(module: LLVMModuleRef): LLVMNamedMDNodeRef {
    if (TxM(module).named.size > 0) { return TxH<LLVMOpaqueNamedMDNode>(TxM(module).named[0]) }
    return CPointer<LLVMOpaqueNamedMDNode>()
}

@When[os == "JS"]
unsafe func LLVMGetLastNamedMetadata(module: LLVMModuleRef): LLVMNamedMDNodeRef {
    throw UnsupportedException("lltext: LLVMGetLastNamedMetadata is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetNextNamedMetadata(namedMDNode: LLVMNamedMDNodeRef): LLVMNamedMDNodeRef {
    if (let Some(o) <- (TxNm(namedMDNode).next)) { return TxH<LLVMOpaqueNamedMDNode>(o) }
    return CPointer<LLVMOpaqueNamedMDNode>()
}

@When[os == "JS"]
unsafe func LLVMGetPreviousNamedMetadata(namedMDNode: LLVMNamedMDNodeRef): LLVMNamedMDNodeRef {
    throw UnsupportedException("lltext: LLVMGetPreviousNamedMetadata is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetNamedMetadata(module: LLVMModuleRef, name: CString, nameLen: UIntNative): LLVMNamedMDNodeRef {
    if (let Some(o) <- (TxM(module).NamedMD(TxN(name, nameLen), false))) { return TxH<LLVMOpaqueNamedMDNode>(o) }
    return CPointer<LLVMOpaqueNamedMDNode>()
}

@When[os == "JS"]
unsafe func LLVMGetOrInsertNamedMetadata(module: LLVMModuleRef, name: CString, nameLen: UIntNative): LLVMNamedMDNodeRef {
    if (let Some(o) <- (TxM(module).NamedMD(TxN(name, nameLen), true))) { return TxH<LLVMOpaqueNamedMDNode>(o) }
    return CPointer<LLVMOpaqueNamedMDNode>()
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
    if (let Some(n) <- TxM(module).NamedMD(TxS(name), false)) { for (i in 0..n.ops.size) { (dest + i).write(TxH<LLVMOpaqueValue>(TxM(module).ctx.MDValue(n.ops[i]))) } }
    ()
}

@When[os == "JS"]
unsafe func LLVMAddNamedMetadataOperand(module: LLVMModuleRef, name: CString, value: LLVMValueRef): Unit {
    TxM(module).NamedMD(TxS(name), true).getOrThrow().ops.add(TxM(module).ctx.NodeOf(TxV(value)))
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
unsafe func LLVMVoidTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Void())
}

@When[os == "JS"]
unsafe func LLVMInt1TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(1))
}

@When[os == "JS"]
unsafe func LLVMInt8TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(8))
}

@When[os == "JS"]
unsafe func LLVMInt16TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(16))
}

@When[os == "JS"]
unsafe func LLVMInt32TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(32))
}

@When[os == "JS"]
unsafe func LLVMInt64TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(64))
}

@When[os == "JS"]
unsafe func LLVMIntTypeInContext(context: LLVMContextRef, numBits: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(numBits))
}

@When[os == "JS"]
unsafe func LLVMHalfTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Simple(TK_HALF, "half"))
}

@When[os == "JS"]
unsafe func LLVMFloatTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Simple(TK_FLOAT, "float"))
}

@When[os == "JS"]
unsafe func LLVMDoubleTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Simple(TK_DOUBLE, "double"))
}

@When[os == "JS"]
unsafe func LLVMX86FP80TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    throw UnsupportedException("lltext: LLVMX86FP80TypeInContext is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMFP128TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    throw UnsupportedException("lltext: LLVMFP128TypeInContext is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMTokenTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Simple(TK_TOKEN, "token"))
}

@When[os == "JS"]
unsafe func LLVMPointerType(elementType: LLVMTypeRef, addressSpace: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(elementType).ctx.Ptr(addressSpace))
}

@When[os == "JS"]
unsafe func LLVMArrayType(elementType: LLVMTypeRef, elementCount: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(elementType).ctx.ArrayOf(TxT(elementType), UInt64(elementCount)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostArrayType64(elementType: LLVMTypeRef, elementCount: UInt64): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(elementType).ctx.ArrayOf(TxT(elementType), elementCount))
}

@When[os == "JS"]
unsafe func LLVMVectorType(elementType: LLVMTypeRef, elementCount: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(elementType).ctx.VectorOf(TxT(elementType), UInt64(elementCount)))
}

@When[os == "JS"]
unsafe func LLVMStructTypeInContext(context: LLVMContextRef, elementTypes: CPointer<LLVMTypeRef>, elementCount: UInt32, packed: Int32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).StructOf(TxTs(elementTypes, elementCount), packed != 0))
}

@When[os == "JS"]
unsafe func LLVMGetTypeByName2(context: LLVMContextRef, name: CString): LLVMTypeRef {
    if (let Some(o) <- (TxC0(context).namedStructs.get(TxS(name)))) { return TxH<LLVMOpaqueType>(o) }
    return CPointer<LLVMOpaqueType>()
}

@When[os == "JS"]
unsafe func LLVMStructCreateNamed(context: LLVMContextRef, name: CString): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).NamedStruct(TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMGetStructName(structTy: LLVMTypeRef): CString {
    return if (TxT(structTy).name.isEmpty()) { TxNull() } else { TxC(TxT(structTy).name) }
}

@When[os == "JS"]
unsafe func LLVMSelfhostSetStructBodyForCJ(structTy: LLVMTypeRef, elementTypes: CPointer<LLVMTypeRef>, elementCount: UInt32, packed: Int32): Unit {
    let t = TxT(structTy)
    if (!t.isOpaque && t.packed != (packed != 0)) { throw IllegalStateException("struct packing mismatch: " + t.text) }
    t.elems = TxTs(elementTypes, elementCount)
    t.packed = packed != 0
    t.isOpaque = false
    ()
}

@When[os == "JS"]
unsafe func LLVMIsPackedStruct(structTy: LLVMTypeRef): Int32 {
    return TxBool(TxT(structTy).packed)
}

@When[os == "JS"]
unsafe func LLVMIsLiteralStruct(structTy: LLVMTypeRef): Int32 {
    return TxBool(TxT(structTy).name.isEmpty())
}

@When[os == "JS"]
unsafe func LLVMIsOpaqueStruct(structTy: LLVMTypeRef): Int32 {
    return TxBool(TxT(structTy).isOpaque)
}

@When[os == "JS"]
unsafe func LLVMTypeIsSized(ty: LLVMTypeRef): Int32 {
    return TxBool(TxSized(TxT(ty)))
}

@When[os == "JS"]
unsafe func LLVMFunctionType(returnType: LLVMTypeRef, paramTypes: CPointer<LLVMTypeRef>, paramCount: UInt32, isVarArg: Int32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(returnType).ctx.FuncOf(TxT(returnType), TxTs(paramTypes, paramCount), isVarArg != 0))
}

@When[os == "JS"]
unsafe func LLVMGetTypeKind(valueType: LLVMTypeRef): Int32 {
    return TxT(valueType).kind
}

@When[os == "JS"]
unsafe func LLVMCountStructElementTypes(structTy: LLVMTypeRef): UInt32 {
    return UInt32(TxT(structTy).elems.size)
}

@When[os == "JS"]
unsafe func LLVMStructGetTypeAtIndex(structTy: LLVMTypeRef, index: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(structTy).elems[Int64(index)])
}

@When[os == "JS"]
unsafe func LLVMGetStructElementTypes(structTy: LLVMTypeRef, dest: CPointer<LLVMTypeRef>): Unit {
    for (i in 0..TxT(structTy).elems.size) { (dest + i).write(TxH<LLVMOpaqueType>(TxT(structTy).elems[i])) }
    ()
}

@When[os == "JS"]
unsafe func LLVMGetArrayLength(arrayTy: LLVMTypeRef): UInt32 {
    return UInt32(TxT(arrayTy).count)
}

@When[os == "JS"]
unsafe func LLVMGetAllocatedType(alloca: LLVMValueRef): LLVMTypeRef {
    if (let Some(o) <- (TxV(alloca).srcTy)) { return TxH<LLVMOpaqueType>(o) }
    return CPointer<LLVMOpaqueType>()
}

@When[os == "JS"]
unsafe func LLVMGetGEPSourceElementType(gep: LLVMValueRef): LLVMTypeRef {
    if (let Some(o) <- (TxV(gep).srcTy)) { return TxH<LLVMOpaqueType>(o) }
    return CPointer<LLVMOpaqueType>()
}

@When[os == "JS"]
unsafe func LLVMPointerTypeIsOpaque(ty: LLVMTypeRef): Int32 {
    throw UnsupportedException("lltext: LLVMPointerTypeIsOpaque is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetElementType(valueType: LLVMTypeRef): LLVMTypeRef {
    if (let Some(o) <- (TxT(valueType).elem)) { return TxH<LLVMOpaqueType>(o) }
    return CPointer<LLVMOpaqueType>()
}

@When[os == "JS"]
unsafe func LLVMGetReturnType(functionType: LLVMTypeRef): LLVMTypeRef {
    if (let Some(o) <- (TxT(functionType).elem)) { return TxH<LLVMOpaqueType>(o) }
    return CPointer<LLVMOpaqueType>()
}

@When[os == "JS"]
unsafe func LLVMIsFunctionVarArg(functionType: LLVMTypeRef): Int32 {
    return TxBool(TxT(functionType).vararg)
}

@When[os == "JS"]
unsafe func LLVMCountParamTypes(functionType: LLVMTypeRef): UInt32 {
    return UInt32(TxT(functionType).elems.size)
}

@When[os == "JS"]
unsafe func LLVMGetParamTypes(functionType: LLVMTypeRef, dest: CPointer<LLVMTypeRef>): Unit {
    for (i in 0..TxT(functionType).elems.size) { (dest + i).write(TxH<LLVMOpaqueType>(TxT(functionType).elems[i])) }
    ()
}

@When[os == "JS"]
unsafe func LLVMAddFunction(module: LLVMModuleRef, name: CString, functionType: LLVMTypeRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxM(module).AddFunction(TxS(name), TxT(functionType)))
}

@When[os == "JS"]
unsafe func LLVMGetNamedFunction(module: LLVMModuleRef, name: CString): LLVMValueRef {
    if (let Some(o) <- (TxNamed(TxM(module), TxS(name), VK.Func))) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMLookupIntrinsicID(name: CString, nameLen: UIntNative): UInt32 {
    return LLIntrinsics.Lookup(TxN(name, nameLen))
}

@When[os == "JS"]
unsafe func LLVMGetIntrinsicDeclaration(module: LLVMModuleRef, id: UInt32, paramTypes: CPointer<LLVMTypeRef>, paramCount: UIntNative): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(LLIntrinsics.Declare(TxM(module), id, TxTs(paramTypes, UInt32(paramCount))))
}

@When[os == "JS"]
unsafe func LLVMIntrinsicGetType(context: LLVMContextRef, id: UInt32, paramTypes: CPointer<LLVMTypeRef>, paramCount: UIntNative): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(LLIntrinsics.TypeOf(TxC0(context), id, TxTs(paramTypes, UInt32(paramCount))))
}

@When[os == "JS"]
unsafe func LLVMGetFirstFunction(module: LLVMModuleRef): LLVMValueRef {
    if (let Some(o) <- (TxM(module).functions.first)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMGetNextFunction(fn: LLVMValueRef): LLVMValueRef {
    if (let Some(o) <- (TxV(fn).next)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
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
    if (let Some(o) <- (TxNamed(TxM(module), TxS(name), VK.GVar))) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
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
    if (let Some(o) <- (TxM(module).globals.first)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMGetNextGlobal(global: LLVMValueRef): LLVMValueRef {
    if (let Some(o) <- (TxV(global).next)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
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
unsafe func LLVMGlobalObjectAddStringAttribute(gv: LLVMValueRef, k: CString, kLen: UInt32, v: CString, vLen: UInt32): Unit {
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
    if (let Some(o) <- (TxArg(TxG(fn), 0))) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMGetNextParam(arg: LLVMValueRef): LLVMValueRef {
    if (let Some(o) <- (TxArg(TxA(arg).fn, TxA(arg).index + 1))) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMGetPreviousParam(arg: LLVMValueRef): LLVMValueRef {
    if (let Some(o) <- (TxArg(TxA(arg).fn, TxA(arg).index - 1))) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMHasPersonalityFn(fn: LLVMValueRef): Int32 {
    return TxBool(TxG(fn).personality.value.isSome())
}

@When[os == "JS"]
unsafe func LLVMGetPersonalityFn(fn: LLVMValueRef): LLVMValueRef {
    if (let Some(o) <- (TxG(fn).personality.value)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMSetPersonalityFn(fn: LLVMValueRef, personalityFn: LLVMValueRef): Unit {
    TxG(fn).SetPersonality(if (personalityFn.isNull()) { None } else { Some(TxV(personalityFn)) })
    ()
}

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
    if (let Some(o) <- (TxG(fn).blocks.first)) { return TxH<LLVMOpaqueBasicBlock>(o) }
    return CPointer<LLVMOpaqueBasicBlock>()
}

@When[os == "JS"]
unsafe func LLVMGetNextBasicBlock(block: LLVMBasicBlockRef): LLVMBasicBlockRef {
    if (let Some(o) <- (TxB(block).next)) { return TxH<LLVMOpaqueBasicBlock>(o) }
    return CPointer<LLVMOpaqueBasicBlock>()
}

@When[os == "JS"]
unsafe func LLVMGetEntryBasicBlock(fn: LLVMValueRef): LLVMBasicBlockRef {
    if (let Some(o) <- (TxG(fn).blocks.first)) { return TxH<LLVMOpaqueBasicBlock>(o) }
    return CPointer<LLVMOpaqueBasicBlock>()
}

@When[os == "JS"]
unsafe func LLVMGetBasicBlockParent(block: LLVMBasicBlockRef): LLVMValueRef {
    if (let Some(o) <- (TxB(block).fn)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMGetBasicBlockName(block: LLVMBasicBlockRef): CString {
    return TxC(TxB(block).name)
}

@When[os == "JS"]
unsafe func LLVMGetBasicBlockTerminator(block: LLVMBasicBlockRef): LLVMValueRef {
    if (let Some(o) <- (TxB(block).terminator)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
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
    if (let Some(o) <- (TxB(block).insts.first)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMGetLastInstruction(block: LLVMBasicBlockRef): LLVMValueRef {
    if (let Some(o) <- (TxB(block).insts.last)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMGetNextInstruction(inst: LLVMValueRef): LLVMValueRef {
    if (let Some(o) <- (TxV(inst).next)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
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
    if (let Some(o) <- (TxI(inst).parent)) { return TxH<LLVMOpaqueBasicBlock>(o) }
    return CPointer<LLVMOpaqueBasicBlock>()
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
unsafe func LLVMGetFirstUse(value: LLVMValueRef): LLVMUseRef {
    if (let Some(o) <- (TxV(value).firstUse)) { return TxH<LLVMOpaqueUse>(o) }
    return CPointer<LLVMOpaqueUse>()
}

@When[os == "JS"]
unsafe func LLVMGetNextUse(useRef: LLVMUseRef): LLVMUseRef {
    if (let Some(o) <- (TxU(useRef).next)) { return TxH<LLVMOpaqueUse>(o) }
    return CPointer<LLVMOpaqueUse>()
}

@When[os == "JS"]
unsafe func LLVMGetUser(useRef: LLVMUseRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxU(useRef).user)
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetNearestCommonAncestorOfBasicBlocks(basicBlocks: CPointer<LLVMBasicBlockRef>, count: UInt32): LLVMBasicBlockRef {
    if (let Some(o) <- (NearestCommonDominator(Array<LLBlock>(Int64(count), {i => TxB(unsafe { (basicBlocks + i).read() })})))) { return TxH<LLVMOpaqueBasicBlock>(o) }
    return CPointer<LLVMOpaqueBasicBlock>()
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
unsafe func LLVMSelfhostLoopInfoGetLoopFor(loopInfo: LLVMSelfhostLoopInfoRef, block: LLVMBasicBlockRef): LLVMSelfhostLoopRef {
    if (let Some(o) <- (TxLi(loopInfo).LoopFor(TxB(block)))) { return TxH<LLVMOpaqueSelfhostLoop>(o) }
    return CPointer<LLVMOpaqueSelfhostLoop>()
}

@When[os == "JS"]
unsafe func LLVMSelfhostLoopGetOutermostLoop(loopRef: LLVMSelfhostLoopRef): LLVMSelfhostLoopRef {
    var l = TxLp(loopRef)
    while (let Some(p) <- l.parent) { l = p }
    return TxH<LLVMOpaqueSelfhostLoop>(l)
}

@When[os == "JS"]
unsafe func LLVMSelfhostLoopGetLoopPreheader(loopRef: LLVMSelfhostLoopRef): LLVMBasicBlockRef {
    if (let Some(o) <- (TxLp(loopRef).Preheader())) { return TxH<LLVMOpaqueBasicBlock>(o) }
    return CPointer<LLVMOpaqueBasicBlock>()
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
unsafe func LLVMSelfhostGetBasicBlockPredecessors(block: LLVMBasicBlockRef, predecessors: CPointer<LLVMBasicBlockRef>): Unit {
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
unsafe func LLVMSelfhostSplitBasicBlock(block: LLVMBasicBlockRef, beforeInst: LLVMValueRef, name: CString): LLVMBasicBlockRef {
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
unsafe func LLVMSelfhostCallBaseHasStructRetAttr(callBase: LLVMValueRef): Int32 {
    return TxBool(TxSret(TxAt(callBase)).isSome())
}

@When[os == "JS"]
unsafe func LLVMSelfhostFunctionHasStructRetAttr(fn: LLVMValueRef): Int32 {
    return TxBool(TxSret(TxAt(fn)).isSome())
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
unsafe func LLVMSelfhostCallBaseGetStructRetAttr(callBase: LLVMValueRef): LLVMAttributeRef {
    if (let Some(o) <- (TxSret(TxAt(callBase)))) { return TxH<LLVMOpaqueAttribute>(o) }
    return CPointer<LLVMOpaqueAttribute>()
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
unsafe func LLVMSelfhostCallBaseAddAttributeAtIndex(callBase: LLVMValueRef, index: UInt32, attr: LLVMAttributeRef): Unit {
    TxAt(callBase).Add(index, TxAt0(attr))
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
unsafe func LLVMSelfhostMarkNoTail(call: LLVMValueRef): Unit {
    let i = TxI(call)
    i.tail = 3
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetInsertPointInstruction(builder: LLVMBuilderRef): LLVMValueRef {
    if (let Some(o) <- (TxBd(builder).before)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateCall(builder: LLVMBuilderRef, functionTy: LLVMTypeRef, callee: LLVMValueRef, args: CPointer<LLVMValueRef>, argCount: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Call(TxT(functionTy), TxV(callee), TxVs(args, argCount), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreatePointerCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).PointerCast(TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostSetAnyRegCallingConv(inst: LLVMValueRef): Unit {
    let i = TxI(inst)
    i.cc = 13
    ()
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
unsafe func LLVMSelfhostBuilderSetFastMath(builder: LLVMBuilderRef): Unit {
    let b = TxBd(builder)
    b.fast = true
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateAtomicCmpXchg(builder: LLVMBuilderRef, ptr: LLVMValueRef, cmp: LLVMValueRef, newValue: LLVMValueRef, alignBytes: UInt32, successOrdering: UInt32, failureOrdering: UInt32, isWeak: Int32): LLVMValueRef {
    let b = TxBd(builder)
    let c = b.ctx
    let i = b.Emit(OP_CMPXCHG, c.StructOf([TxV(cmp).ty, c.Int(1)], false), [TxV(ptr), TxV(cmp), TxV(newValue)], "")
    i.align = alignBytes
    i.ordering = TxOrder(successOrdering)
    i.failOrdering = TxFail(i.ordering)
    i.weak = isWeak != 0
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateAtomicRMW(builder: LLVMBuilderRef, op: UInt32, ptr: LLVMValueRef, value: LLVMValueRef, alignBytes: UInt32, ordering: UInt32): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_RMW, TxV(value).ty, [TxV(ptr), TxV(value)], "")
    i.pred = Int32(op)
    i.align = alignBytes
    i.ordering = TxOrder(ordering)
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateAtomicLoad(builder: LLVMBuilderRef, valueType: LLVMTypeRef, ptr: LLVMValueRef, alignBytes: UInt32, ordering: UInt32, name: CString): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_LOAD, TxT(valueType), [TxV(ptr)], TxS(name))
    i.align = alignBytes
    i.ordering = TxOrder(ordering)
    if (i.ordering == 5 || i.ordering == 6) { i.ordering = 7 }
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateAtomicStore(builder: LLVMBuilderRef, value: LLVMValueRef, ptr: LLVMValueRef, alignBytes: UInt32, ordering: UInt32): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_STORE, TxBd(builder).ctx.Void(), [TxV(value), TxV(ptr)], "")
    i.align = alignBytes
    i.ordering = TxOrder(ordering)
    if (i.ordering == 4 || i.ordering == 6) { i.ordering = 7 }
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateFence(builder: LLVMBuilderRef, ordering: UInt32, singleThread: Int32): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_FENCE, TxBd(builder).ctx.Void(), Array<LLValue>(), "")
    i.ordering = TxOrder(ordering)
    i.singleThread = singleThread != 0
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateVolatileLoad(builder: LLVMBuilderRef, valueType: LLVMTypeRef, ptr: LLVMValueRef, alignBytes: UInt32, name: CString): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_LOAD, TxT(valueType), [TxV(ptr)], TxS(name))
    i.align = alignBytes
    i.volatile = true
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateVolatileStore(builder: LLVMBuilderRef, value: LLVMValueRef, ptr: LLVMValueRef, alignBytes: UInt32): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_STORE, TxBd(builder).ctx.Void(), [TxV(value), TxV(ptr)], "")
    i.align = alignBytes
    i.volatile = true
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostInstructionSetMetadata(inst: LLVMValueRef, kind: CString, kindLen: UInt32, metadata: LLVMMetadataRef): Unit {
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
unsafe func LLVMSelfhostCreateGCReadStaticAgg(builder: LLVMBuilderRef, module: LLVMModuleRef, aggType: LLVMTypeRef, dest: LLVMValueRef, source: LLVMValueRef, size: LLVMValueRef, sizeType: LLVMTypeRef): LLVMValueRef {
    if (let Some(o) <- (TxBd(builder).StaticAggregate(TxM(module), "llvm.cj.gcread.static.struct", TxV(dest), TxV(source), TxV(size), TxT(sizeType), false))) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateGCWriteStaticAgg(builder: LLVMBuilderRef, module: LLVMModuleRef, aggType: LLVMTypeRef, dest: LLVMValueRef, source: LLVMValueRef, size: LLVMValueRef, sizeType: LLVMTypeRef): LLVMValueRef {
    if (TxV(size).IsNull()) { return LLVMValueRef() }
    if (let Some(o) <- (TxBd(builder).StaticAggregate(TxM(module), "llvm.cj.gcwrite.static.struct", TxV(dest), TxV(source), TxV(size), TxT(sizeType), false))) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateCopyNoRefStruct(builder: LLVMBuilderRef, module: LLVMModuleRef, aggType: LLVMTypeRef, dest: LLVMValueRef, source: LLVMValueRef, size: LLVMValueRef, sizeType: LLVMTypeRef): LLVMValueRef {
    let i = TxBd(builder).StaticAggregate(TxM(module), "llvm.cj.copy.no.ref.struct", TxV(dest), TxV(source), TxV(size), TxT(sizeType), true).getOrThrow()
    let c = TxM(module).ctx
    i.attrs.Add(TX_FN, c.EnumAttr(LLNames.Id("nounwind"), 0, None))
    i.attrs.Add(TX_FN, c.StringAttr("gc-leaf-function", ""))
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetPrimitiveSizeInBits(ty: LLVMTypeRef): UInt64 {
    return if (TxT(ty).kind == TK_PTR || TxT(ty).IsAggregate()) { 0u64 } else { LLLayout("").SizeBits(TxT(ty)) }
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetFirstUse(value: LLVMValueRef): LLVMUseRef {
    if (let Some(o) <- (TxV(value).firstUse)) { return TxH<LLVMOpaqueUse>(o) }
    return CPointer<LLVMOpaqueUse>()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetNextUse(useRef: LLVMUseRef): LLVMUseRef {
    if (let Some(o) <- (TxU(useRef).next)) { return TxH<LLVMOpaqueUse>(o) }
    return CPointer<LLVMOpaqueUse>()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetUserInstruction(useRef: LLVMUseRef): LLVMValueRef {
    if (let Some(o) <- (TxU(useRef).user as LLInst)) { return TxH<LLVMOpaqueValue>(o) }
    return CPointer<LLVMOpaqueValue>()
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
unsafe func LLVMMoveBasicBlockAfter(block: LLVMBasicBlockRef, movePos: LLVMBasicBlockRef): Unit {
    let b = TxB(block)
    let f = TxB(movePos).fn.getOrThrow()
    b.fn.getOrThrow().blocks.Remove(b)
    f.blocks.InsertBefore(b, TxB(movePos).next)
    b.fn = Some(f)
    ()
}

@When[os == "JS"]
unsafe func LLVMSizeOf(ty: LLVMTypeRef): LLVMValueRef {
    let c = TxT(ty).ctx
    return TxH<LLVMOpaqueValue>(c.ConstExpr(39, c.Int(64), None, false, [c.ConstGEP(TxT(ty), c.Null(c.Ptr(0)), [c.ConstInt(c.Int(32), 1, false)], false)]))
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
unsafe func LLVMConstStringInContext(context: LLVMContextRef, str: CString, length: UInt32, dontNullTerminate: Int32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxC0(context).ConstBytes(TxBytes(str, Int64(length), dontNullTerminate == 0)))
}

@When[os == "JS"]
unsafe func LLVMConstArray(elementType: LLVMTypeRef, constantVals: CPointer<LLVMValueRef>, length: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(elementType).ctx.ConstAggregate(TxT(elementType).ctx.ArrayOf(TxT(elementType), UInt64(length)), TxVs(constantVals, length)))
}

@When[os == "JS"]
unsafe func LLVMConstNamedStruct(structTy: LLVMTypeRef, constantVals: CPointer<LLVMValueRef>, count: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(structTy).ctx.ConstAggregate(TxT(structTy), TxVs(constantVals, count)))
}

@When[os == "JS"]
unsafe func LLVMConstStructInContext(context: LLVMContextRef, constantVals: CPointer<LLVMValueRef>, count: UInt32, packed: Int32): LLVMValueRef {
    let v = TxVs(constantVals, count)
    return TxH<LLVMOpaqueValue>(TxC0(context).ConstAggregate(TxC0(context).StructOf(Array<LLType>(v.size, {i => v[i].ty}), packed != 0), v))
}

@When[os == "JS"]
unsafe func LLVMConstBitCast(constantVal: LLVMValueRef, toType: LLVMTypeRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(if (refEq(TxV(constantVal).ty, TxT(toType))) { TxV(constantVal) } else { TxT(toType).ctx.FoldCast(41, TxV(constantVal), TxT(toType)).getOrThrow() })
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
unsafe func LLVMConstInBoundsGEP2(ty: LLVMTypeRef, constantVal: LLVMValueRef, constantIndices: CPointer<LLVMValueRef>, numIndices: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxT(ty).ctx.ConstGEP(TxT(ty), TxV(constantVal), TxVs(constantIndices, numIndices), true))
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
unsafe func LLVMMDNodeInContext2(context: LLVMContextRef, metadata: CPointer<LLVMMetadataRef>, count: UIntNative): LLVMMetadataRef {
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
    let c = TxV(value).ty.ctx
    let m = TxV(value).md.getOrThrow()
    for (i in 0..m.ops.size) { (dest + i).write((match (TxMdOperand(c, m.ops[i])) { case Some(o) => TxH<LLVMOpaqueValue>(o) case None => CPointer<LLVMOpaqueValue>() })) }
    ()
}

@When[os == "JS"]
unsafe func LLVMHasMetadata(value: LLVMValueRef): Int32 {
    return TxBool(if (let i: LLInst <- TxV(value)) { i.dbg.isSome() || i.mds.items.size > 0 } else { false })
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
unsafe func LLVMTypeOf(value: LLVMValueRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxV(value).ty)
}

@When[os == "JS"]
unsafe func LLVMGetTypeContext(ty: LLVMTypeRef): LLVMContextRef {
    return TxH<LLVMOpaqueContext>(TxT(ty).ctx)
}

@When[os == "JS"]
unsafe func LLVMGetValueContext(value: LLVMValueRef): LLVMContextRef {
    throw UnsupportedException("lltext: LLVMGetValueContext is not supported by the text IR backend")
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
unsafe func LLVMGetIntTypeWidth(integerTy: LLVMTypeRef): UInt32 {
    return TxT(integerTy).bits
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
    if (let Some(o) <- (TxBd(builder).dbg)) { return TxH<LLVMOpaqueMetadata>(o) }
    return CPointer<LLVMOpaqueMetadata>()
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
    if (let Some(o) <- (TxBd(builder).block)) { return TxH<LLVMOpaqueBasicBlock>(o) }
    return CPointer<LLVMOpaqueBasicBlock>()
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
unsafe func LLVMInsertBasicBlockInContext(context: LLVMContextRef, insertBeforeBB: LLVMBasicBlockRef, name: CString): LLVMBasicBlockRef {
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
unsafe func LLVMBuildRetVoid(builder: LLVMBuilderRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_RET, TxBd(builder).ctx.Void(), Array<LLValue>(), ""))
}

@When[os == "JS"]
unsafe func LLVMBuildRet(builder: LLVMBuilderRef, value: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_RET, TxBd(builder).ctx.Void(), [TxV(value)], ""))
}

@When[os == "JS"]
unsafe func LLVMBuildBr(builder: LLVMBuilderRef, dest: LLVMBasicBlockRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_BR, TxBd(builder).ctx.Void(), [TxB(dest)], ""))
}

@When[os == "JS"]
unsafe func LLVMBuildCondBr(builder: LLVMBuilderRef, cond: LLVMValueRef, trueDest: LLVMBasicBlockRef, falseDest: LLVMBasicBlockRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_CONDBR, TxBd(builder).ctx.Void(), [TxV(cond), TxB(falseDest), TxB(trueDest)], ""))
}

@When[os == "JS"]
unsafe func LLVMBuildSwitch(builder: LLVMBuilderRef, value: LLVMValueRef, elseBlock: LLVMBasicBlockRef, numCases: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_SWITCH, TxBd(builder).ctx.Void(), [TxV(value), TxB(elseBlock)], ""))
}

@When[os == "JS"]
unsafe func LLVMAddCase(switchValue: LLVMValueRef, onValue: LLVMValueRef, dest: LLVMBasicBlockRef): Unit {
    TxV(switchValue).AddOp(TxV(onValue))
    TxV(switchValue).AddOp(TxB(dest))
    ()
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
unsafe func LLVMBuildArrayAlloca(builder: LLVMBuilderRef, valueType: LLVMTypeRef, value: LLVMValueRef, name: CString): LLVMValueRef {
    let i = TxBd(builder).Emit(OP_ALLOCA, TxBd(builder).ctx.Ptr(0), [TxV(value)], TxS(name))
    i.srcTy = Some(TxT(valueType))
    return TxH<LLVMOpaqueValue>(i)
}

@When[os == "JS"]
unsafe func LLVMBuildLoad2(builder: LLVMBuilderRef, valueType: LLVMTypeRef, pointer: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_LOAD, TxT(valueType), [TxV(pointer)], TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildStore(builder: LLVMBuilderRef, value: LLVMValueRef, pointer: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_STORE, TxBd(builder).ctx.Void(), [TxV(value), TxV(pointer)], ""))
}

@When[os == "JS"]
unsafe func LLVMSetVolatile(memoryAccessInst: LLVMValueRef, isVolatile: Int32): Unit {
    let i = TxI(memoryAccessInst)
    i.volatile = isVolatile != 0
    ()
}

@When[os == "JS"]
unsafe func LLVMBuildMemSet(builder: LLVMBuilderRef, pointer: LLVMValueRef, value: LLVMValueRef, len: LLVMValueRef, align: UInt32): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).MemSet(TxV(pointer), TxV(value), TxV(len), align))
}

@When[os == "JS"]
unsafe func LLVMBuildMemCpy(builder: LLVMBuilderRef, dest: LLVMValueRef, destAlign: UInt32, src: LLVMValueRef, srcAlign: UInt32, size: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).MemTransfer("llvm.memcpy", TxV(dest), destAlign, TxV(src), srcAlign, TxV(size)))
}

@When[os == "JS"]
unsafe func LLVMBuildMemMove(builder: LLVMBuilderRef, dest: LLVMValueRef, destAlign: UInt32, src: LLVMValueRef, srcAlign: UInt32, size: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).MemTransfer("llvm.memmove", TxV(dest), destAlign, TxV(src), srcAlign, TxV(size)))
}

@When[os == "JS"]
unsafe func LLVMGetPointerAddressSpace(pointerType: LLVMTypeRef): UInt32 {
    return TxT(pointerType).bits
}

@When[os == "JS"]
unsafe func LLVMBuildAdd(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(8, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSub(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(10, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildMul(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(12, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSDiv(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(15, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildUDiv(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(14, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSRem(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(18, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildURem(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(17, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildShl(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(20, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildAShr(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(22, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildLShr(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(21, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFAdd(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(9, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFSub(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(11, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFMul(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(13, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFDiv(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(16, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFRem(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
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
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(25, TxV(value), TxV(value).ty.ctx.ConstInt(TxV(value).ty, 0xFFFFFFFFFFFFFFFFu64, true), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildAnd(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(23, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildOr(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(24, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildXor(builder: LLVMBuilderRef, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Bin(25, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildICmp(builder: LLVMBuilderRef, op: Int32, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cmp(OP_ICMP, op, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFCmp(builder: LLVMBuilderRef, op: Int32, left: LLVMValueRef, right: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cmp(OP_FCMP, op, TxV(left), TxV(right), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildTrunc(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(30, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildZExt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(31, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSExt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(32, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFPTrunc(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(37, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFPExt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(38, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFPToUI(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(33, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildFPToSI(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(34, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildUIToFP(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(35, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildSIToFP(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(36, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildPtrToInt(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(39, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildIntToPtr(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(40, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildPointerCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).PointerCast(TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildBitCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(41, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildAddrSpaceCast(builder: LLVMBuilderRef, value: LLVMValueRef, destType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Cast(60, TxV(value), TxT(destType), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildInsertValue(builder: LLVMBuilderRef, aggregate: LLVMValueRef, element: LLVMValueRef, index: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).InsertValue(TxV(aggregate), TxV(element), index, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildExtractValue(builder: LLVMBuilderRef, aggregate: LLVMValueRef, index: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).ExtractValue(TxV(aggregate), index, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildInsertElement(builder: LLVMBuilderRef, vector: LLVMValueRef, element: LLVMValueRef, index: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_INSERTELEMENT, TxV(vector).ty, [TxV(vector), TxV(element), TxV(index)], TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildShuffleVector(builder: LLVMBuilderRef, vector1: LLVMValueRef, vector2: LLVMValueRef, mask: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_SHUFFLE, TxBd(builder).ctx.VectorOf(TxV(vector1).ty.elem.getOrThrow(), TxV(mask).ty.count), [TxV(vector1), TxV(vector2), TxV(mask)], TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildCall2(builder: LLVMBuilderRef, functionType: LLVMTypeRef, fn: LLVMValueRef, args: CPointer<LLVMValueRef>, numArgs: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Call(TxT(functionType), TxV(fn), TxVs(args, numArgs), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildInvoke2(builder: LLVMBuilderRef, functionType: LLVMTypeRef, fn: LLVMValueRef, args: CPointer<LLVMValueRef>, numArgs: UInt32, thenBlock: LLVMBasicBlockRef, catchBlock: LLVMBasicBlockRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Invoke(TxT(functionType), TxV(fn), TxVs(args, numArgs), TxB(thenBlock), TxB(catchBlock), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildResume(builder: LLVMBuilderRef, exception: LLVMValueRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_RESUME, TxBd(builder).ctx.Void(), [TxV(exception)], ""))
}

@When[os == "JS"]
unsafe func LLVMBuildLandingPad(builder: LLVMBuilderRef, valueType: LLVMTypeRef, personality: LLVMValueRef, numClauses: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_LANDINGPAD, TxT(valueType), Array<LLValue>(), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildCleanupRet(builder: LLVMBuilderRef, catchPad: LLVMValueRef, block: LLVMBasicBlockRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMBuildCleanupRet is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMBuildCatchRet(builder: LLVMBuilderRef, catchPad: LLVMValueRef, block: LLVMBasicBlockRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_CATCHRET, TxBd(builder).ctx.Void(), [TxV(catchPad), TxB(block)], ""))
}

@When[os == "JS"]
unsafe func LLVMBuildCatchPad(builder: LLVMBuilderRef, parentPad: LLVMValueRef, args: CPointer<LLVMValueRef>, numArgs: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxPad(TxBd(builder), OP_CATCHPAD, parentPad, TxVs(args, numArgs), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildCleanupPad(builder: LLVMBuilderRef, parentPad: LLVMValueRef, args: CPointer<LLVMValueRef>, numArgs: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxPad(TxBd(builder), OP_CLEANUPPAD, parentPad, TxVs(args, numArgs), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildCatchSwitch(builder: LLVMBuilderRef, parentPad: LLVMValueRef, unwindBlock: LLVMBasicBlockRef, numHandlers: UInt32, name: CString): LLVMValueRef {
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
unsafe func LLVMBuildGEP2(builder: LLVMBuilderRef, elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: CPointer<LLVMValueRef>, numIndices: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).GEP(TxT(elementType), TxV(pointer), TxVs(indices, numIndices), false, false, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildInBoundsGEP2(builder: LLVMBuilderRef, elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: CPointer<LLVMValueRef>, numIndices: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).GEP(TxT(elementType), TxV(pointer), TxVs(indices, numIndices), true, false, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildStructGEP2(builder: LLVMBuilderRef, elementType: LLVMTypeRef, pointer: LLVMValueRef, index: UInt32, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).StructGEP(TxT(elementType), TxV(pointer), index, TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildPhi(builder: LLVMBuilderRef, valueType: LLVMTypeRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_PHI, TxT(valueType), Array<LLValue>(), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMAddIncoming(phiNode: LLVMValueRef, incomingValues: CPointer<LLVMValueRef>, incomingBlocks: CPointer<LLVMBasicBlockRef>, count: UInt32): Unit {
    for (i in 0..Int64(count)) { TxV(phiNode).AddOp(TxV((incomingValues + i).read())); TxI(phiNode).phiBlocks.add(TxB((incomingBlocks + i).read())) }
    ()
}

@When[os == "JS"]
unsafe func LLVMBuildSelect(builder: LLVMBuilderRef, cond: LLVMValueRef, trueValue: LLVMValueRef, falseValue: LLVMValueRef, name: CString): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Select(TxV(cond), TxV(trueValue), TxV(falseValue), TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMBuildUnreachable(builder: LLVMBuilderRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxBd(builder).Emit(OP_UNREACHABLE, TxBd(builder).ctx.Void(), Array<LLValue>(), ""))
}

@When[os == "JS"]
unsafe func LLVMCanValueUseFastMathFlags(inst: LLVMValueRef): Int32 {
    throw UnsupportedException("lltext: LLVMCanValueUseFastMathFlags is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSetFastMathFlags(inst: LLVMValueRef, flags: UInt32): Unit {
    throw UnsupportedException("lltext: LLVMSetFastMathFlags is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetEnumAttributeKindForName(name: CString, len: UIntNative): UInt32 {
    return LLNames.AttrId(TxN(name, len))
}

@When[os == "JS"]
unsafe func LLVMCreateEnumAttribute(context: LLVMContextRef, kindID: UInt32, value: UInt64): LLVMAttributeRef {
    return TxH<LLVMOpaqueAttribute>(TxC0(context).EnumAttr(kindID, value, None))
}

@When[os == "JS"]
unsafe func LLVMCreateTypeAttribute(context: LLVMContextRef, kindID: UInt32, attrType: LLVMTypeRef): LLVMAttributeRef {
    return TxH<LLVMOpaqueAttribute>(TxC0(context).EnumAttr(kindID, 0, Some(TxT(attrType))))
}

@When[os == "JS"]
unsafe func LLVMCreateStringAttribute(context: LLVMContextRef, key: CString, keyLen: UInt32, attrValue: CString, attrValueLen: UInt32): LLVMAttributeRef {
    return TxH<LLVMOpaqueAttribute>(TxC0(context).StringAttr(TxN(key, UIntNative(keyLen)), TxN(attrValue, UIntNative(attrValueLen))))
}

@When[os == "JS"]
unsafe func LLVMGetEnumAttributeKind(attr: LLVMAttributeRef): UInt32 {
    throw UnsupportedException("lltext: LLVMGetEnumAttributeKind is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetEnumAttributeValue(attr: LLVMAttributeRef): UInt64 {
    return TxAt0(attr).intValue
}

@When[os == "JS"]
unsafe func LLVMGetTypeAttributeValue(attr: LLVMAttributeRef): LLVMTypeRef {
    if (let Some(o) <- (TxAt0(attr).typeValue)) { return TxH<LLVMOpaqueType>(o) }
    return CPointer<LLVMOpaqueType>()
}

@When[os == "JS"]
unsafe func LLVMGetStringAttributeKind(attr: LLVMAttributeRef, len: CPointer<UInt32>): CString {
    len.write(UInt32(TxAt0(attr).key.size))
    return TxC(TxAt0(attr).key)
}

@When[os == "JS"]
unsafe func LLVMGetStringAttributeValue(attr: LLVMAttributeRef, len: CPointer<UInt32>): CString {
    len.write(UInt32(TxAt0(attr).strValue.size))
    return TxC(TxAt0(attr).strValue)
}

@When[os == "JS"]
unsafe func LLVMIsEnumAttribute(attr: LLVMAttributeRef): Int32 {
    throw UnsupportedException("lltext: LLVMIsEnumAttribute is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMIsStringAttribute(attr: LLVMAttributeRef): Int32 {
    return TxBool(TxAt0(attr).isString)
}

@When[os == "JS"]
unsafe func LLVMIsTypeAttribute(attr: LLVMAttributeRef): Int32 {
    return TxBool(TxAt0(attr).typeValue.isSome())
}

@When[os == "JS"]
unsafe func LLVMAddAttributeAtIndex(fn: LLVMValueRef, index: UInt32, attr: LLVMAttributeRef): Unit {
    TxAt(fn).Add(index, TxAt0(attr))
    ()
}

@When[os == "JS"]
unsafe func LLVMAddCallSiteAttribute(callSite: LLVMValueRef, index: UInt32, attr: LLVMAttributeRef): Unit {
    TxAt(callSite).Add(index, TxAt0(attr))
    ()
}

@When[os == "JS"]
unsafe func LLVMGetAttributeCountAtIndex(fn: LLVMValueRef, index: UInt32): UInt32 {
    throw UnsupportedException("lltext: LLVMGetAttributeCountAtIndex is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetAttributesAtIndex(fn: LLVMValueRef, index: UInt32, attrs: CPointer<LLVMAttributeRef>): Unit {
    throw UnsupportedException("lltext: LLVMGetAttributesAtIndex is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetEnumAttributeAtIndex(fn: LLVMValueRef, index: UInt32, kindID: UInt32): LLVMAttributeRef {
    if (let Some(name) <- LLNames.TryName(kindID)) {
        if (let Some(o) <- (TxAt(fn).Find(index, name, false))) { return TxH<LLVMOpaqueAttribute>(o) }
    }
    return CPointer<LLVMOpaqueAttribute>()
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
unsafe func LLVMGetStringAttributeAtIndex(fn: LLVMValueRef, index: UInt32, key: CString, keyLen: UInt32): LLVMAttributeRef {
    if (let Some(o) <- (TxAt(fn).Find(index, TxN(key, UIntNative(keyLen)), true))) { return TxH<LLVMOpaqueAttribute>(o) }
    return CPointer<LLVMOpaqueAttribute>()
}

@When[os == "JS"]
unsafe func LLVMRemoveEnumAttributeAtIndex(fn: LLVMValueRef, index: UInt32, kindID: UInt32): Unit {
    if (let Some(name) <- LLNames.TryName(kindID)) {
        TxAt(fn).Remove(index, name, false)
    }
    ()
}

@When[os == "JS"]
unsafe func LLVMRemoveStringAttributeAtIndex(fn: LLVMValueRef, index: UInt32, key: CString, keyLen: UInt32): Unit {
    TxAt(fn).Remove(index, TxN(key, UIntNative(keyLen)), true)
    ()
}

@When[os == "JS"]
unsafe func LLVMRemoveCallSiteEnumAttribute(callSite: LLVMValueRef, index: UInt32, kindID: UInt32): Unit {
    if (let Some(name) <- LLNames.TryName(kindID)) {
        TxAt(callSite).Remove(index, name, false)
    }
    ()
}

@When[os == "JS"]
unsafe func LLVMRemoveCallSiteStringAttribute(callSite: LLVMValueRef, index: UInt32, key: CString, keyLen: UInt32): Unit {
    TxAt(callSite).Remove(index, TxN(key, UIntNative(keyLen)), true)
    ()
}

@When[os == "JS"]
unsafe func LLVMDebugMetadataVersion(): UInt32 {
    return 3u32
}

@When[os == "JS"]
unsafe func LLVMCreateDIBuilder(module: LLVMModuleRef): LLVMDIBuilderRef {
    return TxH<LLVMOpaqueDIBuilder>(LLDIBuilder(TxM(module)))
}

@When[os == "JS"]
unsafe func LLVMDisposeDIBuilder(builder: LLVMDIBuilderRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMDIBuilderFinalize(builder: LLVMDIBuilderRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMDIBuilderFinalizeSubprogram(builder: LLVMDIBuilderRef, subprogram: LLVMMetadataRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateFile(builder: LLVMDIBuilderRef, filename: CString, filenameLen: UIntNative, directory: CString, directoryLen: UIntNative): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxDI(TxDb(builder), "DIFile", false, [TxFs("filename", TxN(filename, filenameLen)), TxFs("directory", TxN(directory, directoryLen))]))
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateCompileUnit(builder: LLVMDIBuilderRef, language: Int32, fileRef: LLVMMetadataRef, producer: CString, producerLen: UIntNative, isOptimized: Int32, flags: CString, flagsLen: UIntNative, runtimeVersion: UInt32, splitName: CString, splitNameLen: UIntNative, emissionKind: Int32, dwoId: UInt32, splitDebugInlining: Int32, debugInfoForProfiling: Int32, sysRoot: CString, sysRootLen: UIntNative, sdk: CString, sdkLen: UIntNative): LLVMMetadataRef {
    let b = TxDb(builder)
    let cu = TxDI(b, "DICompileUnit", true, [TxFn("language", UInt64(language) + 1), TxFm("file", TxD(fileRef)), TxFs("producer", TxN(producer, producerLen)), TxFb("isOptimized", isOptimized != 0), TxFs("flags", TxN(flags, flagsLen)), TxFn("runtimeVersion", UInt64(runtimeVersion)), TxFn("emissionKind", UInt64(emissionKind)), TxFb("splitDebugInlining", splitDebugInlining != 0)])
    b.unit = Some(cu)
    b.mod.NamedMD("llvm.dbg.cu", true).getOrThrow().ops.add(cu)
    return TxH<LLVMOpaqueMetadata>(cu)
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateNameSpace(builder: LLVMDIBuilderRef, parentScope: LLVMMetadataRef, name: CString, nameLen: UIntNative, exportSymbols: Int32): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxDI(TxDb(builder), "DINamespace", false, [TxFs("name", TxN(name, nameLen)), TxFz("scope", TxD(parentScope)), TxFb("exportSymbols", exportSymbols != 0)]))
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateDebugLocation(context: LLVMContextRef, line: UInt32, column: UInt32, scope: LLVMMetadataRef, inlinedAt: LLVMMetadataRef): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxC0(context).DINode("DILocation", false, TxKeep([TxFn("line", UInt64(line)), TxFn("column", UInt64(column)), TxFm("scope", TxD(scope)), TxFm("inlinedAt", TxD(inlinedAt))])))
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateExpression(builder: LLVMDIBuilderRef, addr: CPointer<UInt64>, length: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateExpression is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderInsertDeclareAtEnd(builder: LLVMDIBuilderRef, storage: LLVMValueRef, varInfo: LLVMMetadataRef, expr: LLVMMetadataRef, debugLoc: LLVMMetadataRef, block: LLVMBasicBlockRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderInsertDeclareAtEnd is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateAutoVariable(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef, alwaysPreserve: Int32, flags: UInt32, alignInBits: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateAutoVariable is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateParameterVariable(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, argNo: UInt32, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef, alwaysPreserve: Int32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateParameterVariable is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderGetOrCreateTypeArray(builder: LLVMDIBuilderRef, data: CPointer<LLVMMetadataRef>, numElements: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderGetOrCreateTypeArray is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateLexicalBlock(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, file: LLVMMetadataRef, line: UInt32, column: UInt32): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxDI(TxDb(builder), "DILexicalBlock", true, [TxFm("scope", TxD(scope)), TxFm("file", TxD(file)), TxFn("line", UInt64(line)), TxFn("column", UInt64(column))]))
}

@When[os == "JS"]
unsafe func LLVMDIScopeGetFile(scope: LLVMMetadataRef): LLVMMetadataRef {
    if (let Some(o) <- (TxSub(TxD(scope), "file"))) { return TxH<LLVMOpaqueMetadata>(o) }
    return CPointer<LLVMOpaqueMetadata>()
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateSubroutineType(builder: LLVMDIBuilderRef, file: LLVMMetadataRef, parameterTypes: CPointer<LLVMMetadataRef>, numParameterTypes: UInt32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateSubroutineType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateFunction(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef, isLocalToUnit: Int32, isDefinition: Int32, scopeLine: UInt32, flags: UInt32, isOptimized: Int32): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxFunc(TxDb(builder), TxD(scope), TxN(name, nameLen), TxN(linkageName, linkageNameLen), TxD(file), lineNo, TxD(ty), scopeLine, flags, TxSp(isLocalToUnit, isDefinition, isOptimized), None))
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateGlobalVariableExpression(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef, localToUnit: Int32, expression: LLVMMetadataRef, declaration: LLVMMetadataRef, alignInBits: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateGlobalVariableExpression is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateBasicType(builder: LLVMDIBuilderRef, name: CString, nameLen: UIntNative, sizeInBits: UInt64, encoding: UInt32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateBasicType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateQualifiedType(builder: LLVMDIBuilderRef, tag: UInt32, fromTy: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateQualifiedType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateTypedef(builder: LLVMDIBuilderRef, ty: LLVMMetadataRef, name: CString, nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, scope: LLVMMetadataRef, alignInBits: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateTypedef is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateStructType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32, derivedFrom: LLVMMetadataRef, elements: CPointer<LLVMMetadataRef>, numElements: UInt32, runtimeLang: UInt32, vtableHolder: LLVMMetadataRef, uniqueId: CString, uniqueIdLen: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateStructType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateReplaceableCompositeType(builder: LLVMDIBuilderRef, tag: UInt32, name: CString, nameLen: UIntNative, scope: LLVMMetadataRef, file: LLVMMetadataRef, lineNo: UInt32, runtimeLang: UInt32, sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32, uniqueId: CString, uniqueIdLen: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateReplaceableCompositeType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderGetOrCreateSubrange(builder: LLVMDIBuilderRef, lowerBound: Int64, count: Int64): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderGetOrCreateSubrange is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderGetOrCreateArray(builder: LLVMDIBuilderRef, data: CPointer<LLVMMetadataRef>, numElements: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderGetOrCreateArray is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateInheritance(builder: LLVMDIBuilderRef, ty: LLVMMetadataRef, baseTy: LLVMMetadataRef, baseOffset: UInt64, vbPtrOffset: UInt32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateInheritance is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateEnumerator(builder: LLVMDIBuilderRef, name: CString, nameLen: UIntNative, value: Int64, isUnsigned: Int32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateEnumerator is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateEnumerationType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32, elements: CPointer<LLVMMetadataRef>, numElements: UInt32, classTy: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateEnumerationType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDITypeGetSizeInBits(diType: LLVMMetadataRef): UInt64 {
    throw UnsupportedException("lltext: LLVMDITypeGetSizeInBits is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDITypeGetAlignInBits(diType: LLVMMetadataRef): UInt32 {
    throw UnsupportedException("lltext: LLVMDITypeGetAlignInBits is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreatePointerType(builder: LLVMDIBuilderRef, pointeeTy: LLVMMetadataRef, sizeInBits: UInt64, alignInBits: UInt32, addressSpace: UInt32, name: CString, nameLen: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreatePointerType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateMemberPointerType(builder: LLVMDIBuilderRef, pointeeType: LLVMMetadataRef, classType: LLVMMetadataRef, sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateMemberPointerType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateNullPtrType(builder: LLVMDIBuilderRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateNullPtrType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateMemberType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32, offsetInBits: UInt64, flags: UInt32, ty: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateMemberType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetSubprogram(function: LLVMValueRef): LLVMMetadataRef {
    if (let Some(o) <- (TxG(function).subprogram)) { return TxH<LLVMOpaqueMetadata>(o) }
    return CPointer<LLVMOpaqueMetadata>()
}

@When[os == "JS"]
unsafe func LLVMSetSubprogram(function: LLVMValueRef, subprogram: LLVMMetadataRef): Unit {
    let g = TxG(function)
    g.subprogram = TxD(subprogram)
    ()
}

@When[os == "JS"]
unsafe func LLVMDISubprogramGetLine(subprogram: LLVMMetadataRef): UInt32 {
    return UInt32(TxNum(TxD(subprogram), "line"))
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateSubroutineType(builder: LLVMDIBuilderRef, parameterTypes: CPointer<LLVMMetadataRef>, numParameterTypes: UIntNative, flags: UInt32): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxDI(TxDb(builder), "DISubroutineType", false, [TxFn("flags", UInt64(flags)), TxFm("types", Some(TxDb(builder).mod.ctx.MDNode(TxMds(parameterTypes, numParameterTypes))))]))
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateFunction(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef, scopeLine: UInt32, flags: UInt32, spFlags: UInt32, templateParams: LLVMMetadataRef, declaration: LLVMMetadataRef): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxFunc(TxDb(builder), TxD(scope), TxN(name, nameLen), TxN(linkageName, linkageNameLen), TxD(file), lineNo, TxD(ty), scopeLine, flags, spFlags, TxD(declaration)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateMethod(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef, vtableIndex: UInt32, thisAdjustment: Int32, vtableHolder: LLVMMetadataRef, flags: UInt32, spFlags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderCreateMethod is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderReplaceArrays(builder: LLVMDIBuilderRef, composite: LLVMMetadataRef, elements: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderReplaceArrays is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateArrayType(builder: LLVMDIBuilderRef, sizeInBits: UInt64, alignInBits: UInt32, ty: LLVMMetadataRef, subscripts: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderCreateArrayType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostMDNodeReplaceWithDistinct(composite: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostMDNodeReplaceWithDistinct is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateEnumerationType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString, nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32, elements: CPointer<LLVMMetadataRef>, count: UIntNative, underlyingType: LLVMMetadataRef, uniqueIdentifier: CString, uniqueIdentifierLen: UIntNative, isScoped: Bool): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderCreateEnumerationType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDICompositeTypeGetElements(composite: LLVMMetadataRef, elements: CPointer<LLVMMetadataRef>, capacity: UIntNative): UIntNative {
    throw UnsupportedException("lltext: LLVMSelfhostDICompositeTypeGetElements is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDINodeGetTag(node: LLVMMetadataRef): UInt32 {
    throw UnsupportedException("lltext: LLVMSelfhostDINodeGetTag is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIDerivedTypeGetBaseType(diType: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIDerivedTypeGetBaseType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDISubprogramGetLinkageName(subprogram: LLVMMetadataRef, length: CPointer<UIntNative>): CString {
    let s = TxD(subprogram)?.Field("linkageName")?.raw ?? ""
    length.write(UIntNative(s.size))
    return TxC(s)
}

@When[os == "JS"]
unsafe func LLVMSelfhostDILocationGet(context: LLVMContextRef, line: UInt32, column: UInt32, scope: LLVMMetadataRef, inlinedAt: LLVMMetadataRef, isImplicitCode: Bool): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxC0(context).DINode("DILocation", false, TxKeep([TxFn("line", UInt64(line)), TxFn("column", UInt64(column)), TxFm("scope", TxD(scope)), TxFm("inlinedAt", TxD(inlinedAt)), TxFb("isImplicitCode", isImplicitCode)])))
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateValueToValueMap(): LLVMSelfhostValueToValueMapRef {
    throw UnsupportedException("lltext: LLVMSelfhostCreateValueToValueMap is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDisposeValueToValueMap(valueMap: LLVMSelfhostValueToValueMapRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostDisposeValueToValueMap is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostValueToValueMapSet(valueMap: LLVMSelfhostValueToValueMapRef, source: LLVMValueRef, dest: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostValueToValueMapSet is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostMapValue(value: LLVMValueRef, valueMap: LLVMSelfhostValueToValueMapRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostMapValue is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostMapMetadata(metadata: LLVMMetadataRef, valueMap: LLVMSelfhostValueToValueMapRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostMapMetadata is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostCloneFunctionInto(newFunction: LLVMValueRef, oldFunction: LLVMValueRef, valueMap: LLVMSelfhostValueToValueMapRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostCloneFunctionInto is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostThreadJspiOwner(module: LLVMModuleRef, roots: CPointer<LLVMValueRef>, rootCount: UInt32, imports: CPointer<LLVMValueRef>, fibers: CPointer<LLVMValueRef>, legacies: CPointer<LLVMValueRef>, importCount: UInt32): Unit {
    let rCount = Int64(rootCount)
    let iCount = Int64(importCount)
    let rootArr = Array<LLGlobal>(rCount, { i => TxG((roots + i).read()) })
    let impArr = Array<LLGlobal>(iCount, { i => TxG((imports + i).read()) })
    let fibArr = Array<LLGlobal>(iCount, { i => TxG((fibers + i).read()) })
    let legArr = Array<LLGlobal>(iCount, { i => TxG((legacies + i).read()) })
    let updated = ThreadJspiOwner(TxM(module), rootArr, impArr, fibArr, legArr)
    for (i in 0..rCount) {
        (roots + i).write(TxH<LLVMOpaqueValue>(updated[i]))
    }
}

@When[os == "JS"]
unsafe func LLVMSelfhostCloneBasicBlock(basicBlock: LLVMBasicBlockRef, valueMap: LLVMSelfhostValueToValueMapRef, function: LLVMValueRef): LLVMBasicBlockRef {
    throw UnsupportedException("lltext: LLVMSelfhostCloneBasicBlock is not supported by the text IR backend")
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
unsafe func LLVMSelfhostFunctionCreateWithAddressSpace(fnTy: LLVMTypeRef, linkage: UInt32, addrSpace: UInt32, name: CString, nameLen: UInt32, module: LLVMModuleRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostFunctionCreateWithAddressSpace is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostFunctionCopyAttributesFrom(dest: LLVMValueRef, source: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostFunctionCopyAttributesFrom is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDISubprogramReplaceUnit(subprogram: LLVMMetadataRef, compileUnit: LLVMMetadataRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostDISubprogramReplaceUnit is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostBasicBlockDropAllReferences(basicBlock: LLVMBasicBlockRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostBasicBlockDropAllReferences is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalObjectClearMetadata(globalObject: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostGlobalObjectClearMetadata is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostModuleGetFirstDICompileUnit(module: LLVMModuleRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostModuleGetFirstDICompileUnit is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDICompileUnitGetGlobalVariables(compileUnit: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDICompileUnitGetGlobalVariables is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateTempGlobalsTuple(module: LLVMModuleRef, currentGlobalVars: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostCreateTempGlobalsTuple is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostTempTuplePushBack(temp: LLVMMetadataRef, metadata: LLVMMetadataRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostTempTuplePushBack is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostTempTupleReplaceWithPermanent(temp: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostTempTupleReplaceWithPermanent is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDICompileUnitReplaceGlobalVariables(compileUnit: LLVMMetadataRef, permanent: LLVMMetadataRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostDICompileUnitReplaceGlobalVariables is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetUser(useRef: LLVMUseRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostGetUser is not supported by the text IR backend")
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
unsafe func LLVMSelfhostNamedMetadataClearOperands(module: LLVMModuleRef, name: CString, nameLen: UInt32): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostNamedMetadataClearOperands is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostNamedMetadataEraseFromParent(module: LLVMModuleRef, name: CString, nameLen: UInt32): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostNamedMetadataEraseFromParent is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func CJCLLVMHasStoreCJStrength(): UInt8 {
    return 0u8
}

@When[os == "JS"]
unsafe func CJCSetStoreCJStrength(storeInst: LLVMValueRef, strength: UInt32): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetInlineAsm(fnTy: LLVMTypeRef, asmStr: CString, asmLen: UIntNative, constraints: CString, constraintsLen: UIntNative, hasSideEffects: Int32, isAlignStack: Int32, dialect: Int32, canThrow: Int32): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostGetInlineAsm is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostAppendModuleInlineAsm(module: LLVMModuleRef, asmStr: CString, asmLen: UIntNative): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostAppendModuleInlineAsm is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetDefaultTargetTriple(): CString {
    return LibC.mallocCString("wasm32-unknown-unknown")
}

@When[os == "JS"]
unsafe func LLVMGetModuleDataLayout(module: LLVMModuleRef): LLVMTargetDataRef {
    return TxH<LLVMOpaqueTargetData>(TxM(module).layout)
}

@When[os == "JS"]
unsafe func LLVMCreateTargetData(stringRep: CString): LLVMTargetDataRef {
    return TxH<LLVMOpaqueTargetData>(LLLayout(TxS(stringRep)))
}

@When[os == "JS"]
unsafe func LLVMDisposeTargetData(targetData: LLVMTargetDataRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMCopyStringRepOfTargetData(targetData: LLVMTargetDataRef): CString {
    return LibC.mallocCString(TxTd(targetData).text)
}

@When[os == "JS"]
unsafe func LLVMPointerSize(targetData: LLVMTargetDataRef): UInt32 {
    return UInt32(TxTd(targetData).PtrSize(0))
}

@When[os == "JS"]
unsafe func LLVMPointerSizeForAS(targetData: LLVMTargetDataRef, addressSpace: UInt32): UInt32 {
    return UInt32(TxTd(targetData).PtrSize(addressSpace))
}

@When[os == "JS"]
unsafe func LLVMIntPtrTypeInContext(context: LLVMContextRef, targetData: LLVMTargetDataRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(UInt32(TxTd(targetData).PtrSize(0) * 8)))
}

@When[os == "JS"]
unsafe func LLVMIntPtrTypeForASInContext(context: LLVMContextRef, targetData: LLVMTargetDataRef, addressSpace: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(UInt32(TxTd(targetData).PtrSize(addressSpace) * 8)))
}

@When[os == "JS"]
unsafe func LLVMSizeOfTypeInBits(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt64 {
    return TxTd(targetData).SizeBits(TxT(valueType))
}

@When[os == "JS"]
unsafe func LLVMStoreSizeOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt64 {
    return TxTd(targetData).StoreSize(TxT(valueType))
}

@When[os == "JS"]
unsafe func LLVMABISizeOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt64 {
    return TxTd(targetData).AllocSize(TxT(valueType))
}

@When[os == "JS"]
unsafe func LLVMABIAlignmentOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt32 {
    return UInt32(TxTd(targetData).Align(TxT(valueType)))
}

@When[os == "JS"]
unsafe func LLVMCallFrameAlignmentOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt32 {
    return UInt32(TxTd(targetData).Align(TxT(valueType)))
}

@When[os == "JS"]
unsafe func LLVMPreferredAlignmentOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt32 {
    return UInt32(TxTd(targetData).PrefAlign(TxT(valueType)))
}

@When[os == "JS"]
unsafe func LLVMPreferredAlignmentOfGlobal(targetData: LLVMTargetDataRef, globalVar: LLVMValueRef): UInt32 {
    return UInt32(TxTd(targetData).PrefAlign(TxG(globalVar).valueTy))
}

@When[os == "JS"]
unsafe func LLVMElementAtOffset(targetData: LLVMTargetDataRef, structTy: LLVMTypeRef, offset: UInt64): UInt32 {
    return UInt32(TxTd(targetData).ElementAt(TxT(structTy), offset))
}

@When[os == "JS"]
unsafe func LLVMOffsetOfElement(targetData: LLVMTargetDataRef, structTy: LLVMTypeRef, element: UInt32): UInt64 {
    return TxTd(targetData).StructLayout(TxT(structTy))[0][Int64(element)]
}

@When[os == "JS"]
unsafe func LLVMContextSetDiagnosticHandler(context: LLVMContextRef, handler: CFunc<(CPointer<Unit>, CPointer<Unit>) -> Unit>, data: CPointer<Unit>): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMCreateMemoryBufferWithContentsOfFile(path: CString, outMemBuf: CPointer<LLVMMemoryBufferRef>, outMessage: CPointer<CString>): Int32 {
    throw UnsupportedException("lltext: LLVMCreateMemoryBufferWithContentsOfFile is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMCreateMemoryBufferWithMemoryRange(inputData: CString, inputDataLength: UIntNative, bufferName: CString, requiresNullTerminator: Int32): LLVMMemoryBufferRef {
    return TxH<LLVMOpaqueMemoryBuffer>(LLBuffer(TxN(inputData, inputDataLength)))
}

@When[os == "JS"]
unsafe func LLVMCreateMemoryBufferWithMemoryRangeCopy(inputData: CString, inputDataLength: UIntNative, bufferName: CString): LLVMMemoryBufferRef {
    return TxH<LLVMOpaqueMemoryBuffer>(LLBuffer(TxN(inputData, inputDataLength)))
}

@When[os == "JS"]
unsafe func LLVMGetBufferStart(memBuf: LLVMMemoryBufferRef): CString {
    return TxC(TxMb(memBuf).text)
}

@When[os == "JS"]
unsafe func LLVMGetBufferSize(memBuf: LLVMMemoryBufferRef): UIntNative {
    return UIntNative(TxMb(memBuf).text.size)
}

@When[os == "JS"]
unsafe func LLVMDisposeMemoryBuffer(memBuf: LLVMMemoryBufferRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMParseBitcode2(memBuf: LLVMMemoryBufferRef, outModule: CPointer<LLVMModuleRef>): Int32 {
    throw UnsupportedException("lltext: LLVMParseBitcode2 is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMParseBitcodeInContext2(context: LLVMContextRef, memBuf: LLVMMemoryBufferRef, outModule: CPointer<LLVMModuleRef>): Int32 {
    throw UnsupportedException("lltext: LLVMParseBitcodeInContext2 is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetBitcodeModule2(memBuf: LLVMMemoryBufferRef, outModule: CPointer<LLVMModuleRef>): Int32 {
    throw UnsupportedException("lltext: LLVMGetBitcodeModule2 is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetBitcodeModuleInContext2(context: LLVMContextRef, memBuf: LLVMMemoryBufferRef, outModule: CPointer<LLVMModuleRef>): Int32 {
    throw UnsupportedException("lltext: LLVMGetBitcodeModuleInContext2 is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMParseIRInContext(context: LLVMContextRef, memBuf: LLVMMemoryBufferRef, outModule: CPointer<LLVMModuleRef>, outMessage: CPointer<CString>): Int32 {
    throw UnsupportedException("lltext: LLVMParseIRInContext is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMWriteBitcodeToFD(module: LLVMModuleRef, fd: Int32, shouldClose: Int32, unbuffered: Int32): Int32 {
    throw UnsupportedException("lltext: LLVMWriteBitcodeToFD is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMWriteBitcodeToFileHandle(module: LLVMModuleRef, handle: Int32): Int32 {
    throw UnsupportedException("lltext: LLVMWriteBitcodeToFileHandle is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMWriteBitcodeToMemoryBuffer(module: LLVMModuleRef): LLVMMemoryBufferRef {
    return TxH<LLVMOpaqueMemoryBuffer>(LLBuffer(LLPrinter.Print(TxM(module))))
}

@When[os == "JS"]
unsafe func LLVMVerifyModule(module: LLVMModuleRef, action: Int32, outMessage: CPointer<CString>): Int32 {
    if (!outMessage.isNull()) { outMessage.write(LibC.mallocCString("")) }
    return 0i32
}

@When[os == "JS"]
unsafe func LLVMVerifyFunction(fn: LLVMValueRef, action: Int32): Int32 {
    return 0i32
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
unsafe func CJCLLVMHasTargetForTriple(triple: CString): UInt8 {
    return 0u8
}

@When[os == "JS"]
unsafe func LLVMSelfhostInitBackend(argc: Int32, argv: CPointer<CString>, outError: CPointer<CString>): Int32 {
    return 0i32
}

@When[os == "JS"]
unsafe func LLVMSelfhostCompileModuleToObject(mod: LLVMModuleRef, cfg: CPointer<NativeBackendConfig>, path: CString, outError: CPointer<CString>): Int32 {
    throw UnsupportedException("lltext: LLVMSelfhostCompileModuleToObject is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMBasicBlockAsValue(block: LLVMBasicBlockRef): LLVMValueRef {
    return TxH<LLVMOpaqueValue>(TxB(block))
}

@When[os == "JS"]
unsafe func LLVMInstructionGetDebugLoc(inst: LLVMValueRef): LLVMMetadataRef {
    if (let Some(o) <- (TxI(inst).dbg)) { return TxH<LLVMOpaqueMetadata>(o) }
    return CPointer<LLVMOpaqueMetadata>()
}

@When[os == "JS"]
unsafe func LLVMDILocationGetLine(location: LLVMMetadataRef): UInt32 {
    return UInt32(TxNum(TxD(location), "line"))
}

@When[os == "JS"]
unsafe func LLVMDILocationGetColumn(location: LLVMMetadataRef): UInt32 {
    return UInt32(TxNum(TxD(location), "column"))
}

@When[os == "JS"]
unsafe func LLVMGetGC(fn: LLVMValueRef): CString {
    return if (TxG(fn).gc.isEmpty()) { TxNull() } else { TxC(TxG(fn).gc) }
}

@When[os == "JS"]
unsafe func LLVMGetCalledFunctionType(call: LLVMValueRef): LLVMTypeRef {
    if (let Some(o) <- (TxI(call).fnTy)) { return TxH<LLVMOpaqueType>(o) }
    return CPointer<LLVMOpaqueType>()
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

@When[os == "JS"]
unsafe func LLVMGetCallSiteAttributeCount(call: LLVMValueRef, idx: UInt32): UInt32 {
    return UInt32(TxAt(call).At(idx).size)
}

@When[os == "JS"]
unsafe func LLVMGetCallSiteAttributes(call: LLVMValueRef, idx: UInt32, attrs: CPointer<LLVMAttributeRef>): Unit {
    let a = TxAt(call).At(idx)
    for (i in 0..a.size) { (attrs + i).write(TxH<LLVMOpaqueAttribute>(a[i])) }
    ()
}

@When[os == "JS"]
@C
unsafe func LLVMInstructionGetAllMetadataOtherThanDebugLoc(inst: LLVMValueRef, numEntries: CPointer<UIntNative>): LLVMValueMetadataEntry {
    let e = TxI(inst).mds.items.toArray()
    numEntries.write(UIntNative(e.size))
    return TxH<LLVMOpaqueValueMetadataEntry>(LLMDEntries(e))
}

@When[os == "JS"]
foreign {
    func strcmp(lhs: CString, rhs: CString): Int32
    func strlen(str: CString): UIntNative
    func memcpy(dest: CPointer<UInt8>, src: CString, count: UIntNative): CPointer<UInt8>
}
