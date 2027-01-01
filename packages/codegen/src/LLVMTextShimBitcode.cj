package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
class LLBuffer <: LLObj {
    LLBuffer(let text: String) {}
}

@When[os == "JS"]
unsafe func LLVMContextSetDiagnosticHandler(context: LLVMContextRef, handler: CFunc<(CPointer<Unit>,
    CPointer<Unit>) -> Unit>, data: CPointer<Unit>): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMCreateMemoryBufferWithContentsOfFile(path: CString, outMemBuf: CPointer<LLVMMemoryBufferRef>,
    outMessage: CPointer<CString>): Int32 {
    throw UnsupportedException("lltext: LLVMCreateMemoryBufferWithContentsOfFile is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMCreateMemoryBufferWithMemoryRange(inputData: CString, inputDataLength: UIntNative, bufferName: CString,
    requiresNullTerminator: Int32): LLVMMemoryBufferRef {
    return TxH<LLVMOpaqueMemoryBuffer>(LLBuffer(TxN(inputData, inputDataLength)))
}

@When[os == "JS"]
unsafe func LLVMCreateMemoryBufferWithMemoryRangeCopy(inputData: CString, inputDataLength: UIntNative,
    bufferName: CString): LLVMMemoryBufferRef {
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
unsafe func LLVMParseBitcodeInContext2(context: LLVMContextRef, memBuf: LLVMMemoryBufferRef,
    outModule: CPointer<LLVMModuleRef>): Int32 {
    throw UnsupportedException("lltext: LLVMParseBitcodeInContext2 is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetBitcodeModule2(memBuf: LLVMMemoryBufferRef, outModule: CPointer<LLVMModuleRef>): Int32 {
    throw UnsupportedException("lltext: LLVMGetBitcodeModule2 is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetBitcodeModuleInContext2(context: LLVMContextRef, memBuf: LLVMMemoryBufferRef,
    outModule: CPointer<LLVMModuleRef>): Int32 {
    throw UnsupportedException("lltext: LLVMGetBitcodeModuleInContext2 is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMParseIRInContext(context: LLVMContextRef, memBuf: LLVMMemoryBufferRef,
    outModule: CPointer<LLVMModuleRef>, outMessage: CPointer<CString>): Int32 {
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
    let result = VerifyTextModuleByHandle(module.toUIntNative())
    if (!outMessage.isNull()) {
        outMessage.write(LibC.mallocCString(result.message))
    }
    if (!result.ok) {
        DispatchTextVerifyFailure(action, result.message)
        return 1i32
    }
    return 0i32
}

@When[os == "JS"]
unsafe func LLVMVerifyFunction(fn: LLVMValueRef, action: Int32): Int32 {
    let result = VerifyTextFunctionByHandle(fn.toUIntNative())
    if (!result.ok) {
        DispatchTextVerifyFailure(action, result.message)
        return 1i32
    }
    return 0i32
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
unsafe func LLVMSelfhostCompileModuleToObject(mod: LLVMModuleRef, cfg: CPointer<NativeBackendConfig>, path: CString,
    outError: CPointer<CString>): Int32 {
    throw UnsupportedException("lltext: LLVMSelfhostCompileModuleToObject is not supported by the text IR backend")
}
