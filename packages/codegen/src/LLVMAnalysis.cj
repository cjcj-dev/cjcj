package cjcj::codegen

@When[os != "JS"]
foreign {
    func LLVMVerifyModule(module: LLVMModuleRef, action: Int32, outMessage: CPointer<CString>): Int32
    func LLVMVerifyFunction(fn: LLVMValueRef, action: Int32): Int32
    func LLVMViewFunctionCFG(fn: LLVMValueRef): Unit
    func LLVMViewFunctionCFGOnly(fn: LLVMValueRef): Unit
}

public class LLVMModuleVerifyResult {
    public let ok: Bool
    public let message: String

    public init(ok: Bool, message!: String = "") {
        this.ok = ok
        this.message = message
    }
}

public func VerifyModule(module: LLVMModuleHandle,
    action!: LLVMVerifierFailureAction = LLVMVerifierFailureAction.ReturnStatus): LLVMModuleVerifyResult {
    if (module.raw.isNull()) {
        return LLVMModuleVerifyResult(false, message: "cannot verify null LLVM module")
    }
    var result = LLVMModuleVerifyResult(false, message: "LLVM module verification failed")
    try (outMessage = LibC.malloc<CString>().asResource()) {
        unsafe { outMessage.value.write(CString(CPointer<UInt8>())) }
        let status = unsafe { LLVMVerifyModule(module.raw, LLVMVerifierFailureActionValue(action), outMessage.value) }
        let message = LLVMConsumeMessage(unsafe { outMessage.value.read() })
        if (status == 0) {
            result = LLVMModuleVerifyResult(true, message: message)
        } else {
            let detail = if (message.isEmpty()) { "LLVM module verification failed" } else { message }
            result = LLVMModuleVerifyResult(false, message: detail)
        }
    }
    return result
}

public func VerifyFunction(fn: LLVMValueRef): Bool {
    if (fn.isNull()) {
        return false
    }
    let status = unsafe {
        LLVMVerifyFunction(fn, LLVMVerifierFailureActionValue(LLVMVerifierFailureAction.ReturnStatus))
    }
    return status == 0
}
