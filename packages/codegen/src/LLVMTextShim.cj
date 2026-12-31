package cjcj::codegen

@When[os == "JS"]
import std.collection.HashMap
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
const TX_FN: UInt32 = 0xFFFFFFFF
@When[os == "JS"]
private let txLock: Mutex = Mutex()
@When[os == "JS"]
private let txStrings: HashMap<String, CString> = HashMap<String, CString>()

@When[os == "JS"]
func TxH<T>(obj: LLObj): CPointer<T> where T <: CType {
    return unsafe { CPointer<T>(CPointer<UInt8>() + Int64(LLHandles.Of(obj))) }
}

// Absent IR objects are null handles in the LLVM-C API.
@When[os == "JS"]
func TxOptionalHandle<T, V>(obj: ?V): CPointer<T> where T <: CType, V <: LLObj {
    match (obj) {
        case Some(value) => TxH<T>(value)
        case None => CPointer<T>()
    }
}

@When[os == "JS"]
func TxBool(value: Bool): Int32 {
    return if (value) { 1 } else { 0 }
}

// Strings owned by the IR live as long as the process, like LLVM-C's borrowed names.
@When[os == "JS"]
func TxC(text: String): CString {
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
func TxNull(): CString {
    return unsafe { CString(CPointer<UInt8>()) }
}

@When[os == "JS"]
func TxS(text: CString): String {
    return if (text.isNull()) { "" } else { text.toString() }
}

@When[os == "JS"]
func TxBytes(text: CString, size: Int64, terminate: Bool): Array<UInt8> {
    let chars = text.getChars()
    return Array<UInt8>(if (terminate) { size + 1 } else { size }, {i =>
        if (i < size) { unsafe { (chars + i).read() } } else { 0u8 }
    })
}

@When[os == "JS"]
func TxN(text: CString, size: UIntNative): String {
    return if (text.isNull() || size == 0) { "" } else { String.fromUtf8(TxBytes(text, Int64(size), false)) }
}

@When[os == "JS"]
func TxD(p: LLVMMetadataRef): ?LLMD {
    return if (p.isNull()) { None } else { TxObj(p.toUIntNative()) as LLMD }
}

@When[os == "JS"]
func TxI(p: LLVMValueRef): LLInst {
    return (TxObj(p.toUIntNative()) as LLInst) ?? throw IllegalArgumentException("lltext: not an instruction")
}

@When[os == "JS"]
func TxG(p: LLVMValueRef): LLGlobal {
    return (TxObj(p.toUIntNative()) as LLGlobal) ?? throw IllegalArgumentException("lltext: not a global")
}

@When[os == "JS"]
func TxA(p: LLVMValueRef): LLArg {
    return (TxObj(p.toUIntNative()) as LLArg) ?? throw IllegalArgumentException("lltext: not an argument")
}

@When[os == "JS"]
func TxAt(p: LLVMValueRef): LLAttrs {
    return if (let i: LLInst <- TxV(p)) { i.attrs } else { TxG(p).attrs }
}

@When[os == "JS"]
func TxOp(v: LLValue, op: Int32): Bool {
    return v.kind == VK.Inst && v.opcode == op
}

@When[os == "JS"]
func TxTs(p: CPointer<LLVMTypeRef>, count: UInt32): Array<LLType> {
    return Array<LLType>(Int64(count), {i => TxT(unsafe { (p + i).read() })})
}

@When[os == "JS"]
func TxVs(p: CPointer<LLVMValueRef>, count: UInt32): Array<LLValue> {
    return Array<LLValue>(Int64(count), {i => TxV(unsafe { (p + i).read() })})
}

@When[os == "JS"]
func TxMds(p: CPointer<LLVMMetadataRef>, count: UIntNative): Array<?LLMD> {
    return Array<?LLMD>(Int64(count), {i => TxD(unsafe { (p + i).read() })})
}

@When[os == "JS"]
private func TxObj(handle: UIntNative): LLObj {
    return LLHandles.Get(handle) ?? throw IllegalArgumentException("lltext: null or stale handle")
}

@When[os == "JS"]
func TxC0(p: LLVMContextRef): LLContext {
    return (TxObj(p.toUIntNative()) as LLContext) ?? throw IllegalArgumentException("lltext: bad LLContext handle")
}

@When[os == "JS"]
func TxM(p: LLVMModuleRef): LLModule {
    return (TxObj(p.toUIntNative()) as LLModule) ?? throw IllegalArgumentException("lltext: bad LLModule handle")
}

@When[os == "JS"]
func TxT(p: LLVMTypeRef): LLType {
    return (TxObj(p.toUIntNative()) as LLType) ?? throw IllegalArgumentException("lltext: bad LLType handle")
}

@When[os == "JS"]
func TxV(p: LLVMValueRef): LLValue {
    return (TxObj(p.toUIntNative()) as LLValue) ?? throw IllegalArgumentException("lltext: bad LLValue handle")
}

@When[os == "JS"]
func TxB(p: LLVMBasicBlockRef): LLBlock {
    return (TxObj(p.toUIntNative()) as LLBlock) ?? throw IllegalArgumentException("lltext: bad LLBlock handle")
}

@When[os == "JS"]
func TxBd(p: LLVMBuilderRef): LLBuilder {
    return (TxObj(p.toUIntNative()) as LLBuilder) ?? throw IllegalArgumentException("lltext: bad LLBuilder handle")
}

@When[os == "JS"]
func TxNm(p: LLVMNamedMDNodeRef): LLNamedMD {
    return (TxObj(p.toUIntNative()) as LLNamedMD) ?? throw IllegalArgumentException("lltext: bad LLNamedMD handle")
}

@When[os == "JS"]
func TxEn(p: LLVMValueMetadataEntry): LLMDEntries {
    return (TxObj(p.toUIntNative()) as LLMDEntries) ?? throw IllegalArgumentException("lltext: bad LLMDEntries handle")
}

@When[os == "JS"]
func TxAt0(p: LLVMAttributeRef): LLAttr {
    return (TxObj(p.toUIntNative()) as LLAttr) ?? throw IllegalArgumentException("lltext: bad LLAttr handle")
}

@When[os == "JS"]
func TxU(p: LLVMUseRef): LLUse {
    return (TxObj(p.toUIntNative()) as LLUse) ?? throw IllegalArgumentException("lltext: bad LLUse handle")
}

@When[os == "JS"]
func TxCd(p: LLVMComdatRef): LLComdat {
    return (TxObj(p.toUIntNative()) as LLComdat) ?? throw IllegalArgumentException("lltext: bad LLComdat handle")
}

@When[os == "JS"]
func TxDb(p: LLVMDIBuilderRef): LLDIBuilder {
    return (TxObj(p.toUIntNative()) as LLDIBuilder) ?? throw IllegalArgumentException("lltext: bad LLDIBuilder handle")
}

@When[os == "JS"]
func TxLi(p: LLVMSelfhostLoopInfoRef): LLLoopInfo {
    return (TxObj(p.toUIntNative()) as LLLoopInfo) ?? throw IllegalArgumentException("lltext: bad LLLoopInfo handle")
}

@When[os == "JS"]
func TxLp(p: LLVMSelfhostLoopRef): LLLoop {
    return (TxObj(p.toUIntNative()) as LLLoop) ?? throw IllegalArgumentException("lltext: bad LLLoop handle")
}

@When[os == "JS"]
func TxTd(p: LLVMTargetDataRef): LLLayout {
    return (TxObj(p.toUIntNative()) as LLLayout) ?? throw IllegalArgumentException("lltext: bad LLLayout handle")
}

@When[os == "JS"]
func TxMb(p: LLVMMemoryBufferRef): LLBuffer {
    return (TxObj(p.toUIntNative()) as LLBuffer) ?? throw IllegalArgumentException("lltext: bad LLBuffer handle")
}

@When[os == "JS"]
foreign {
    func strcmp(lhs: CString, rhs: CString): Int32
    func strlen(str: CString): UIntNative
    func memcpy(dest: CPointer<UInt8>, src: CString, count: UIntNative): CPointer<UInt8>
}
