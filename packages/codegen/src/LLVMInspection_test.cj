package cjcj::codegen

import std.collection.ArrayList
import std.env.getVariable

foreign {
    func LLVMSelfhostGetStoreCJStrength(store: LLVMValueRef): UInt32
    func LLVMSelfhostIsDSOLocal(value: LLVMValueRef): UInt8
}

func CJPassPluginArg(): String {
    let lib = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/lib/"
    @When[os == "Windows"]
    let extension = ".dll"
    @When[os == "macOS"]
    let extension = ".dylib"
    @When[os != "Windows" && os != "macOS"]
    let extension = ".so"
    return "-load-pass-plugin=" + lib + "libcjcj-llvm-passes-plugin" + extension
}

func RequireLLVMFunction(module: LLVMModuleHandle, name: String): LLVMValueRef {
    var fn = LLVMNullValue()
    try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
        fn = unsafe { LLVMGetNamedFunction(module.raw, symbol.value) }
    }
    if (fn.isNull()) { throw IllegalStateException("missing function " + name) }
    return fn
}

// The LLVM 23 printer omits StoreInst's CJ strength. Read it before disposing
// of the module, and check explicit barrier calls by their strength operand.
func ReferenceWriteStrengths(module: LLVMModuleHandle, name: String): Array<UInt32> {
    let fn = RequireLLVMFunction(module, name)
    let result = ArrayList<UInt32>()
    let managed = { value: LLVMValueRef =>
        let ty = unsafe { LLVMTypeOf(value) }
        unsafe { LLVMGetTypeKind(ty) == BUILDER_LLVM_POINTER_TYPE_KIND && LLVMGetPointerAddressSpace(ty) == 1u32 }
    }
    unsafe {
        var block = LLVMGetFirstBasicBlock(fn)
        while (!block.isNull()) {
            var inst = LLVMGetFirstInstruction(block)
            while (!inst.isNull()) {
                if (LLVMGetInstructionOpcode(inst) == 28 && managed(LLVMGetOperand(inst, 0u32)) &&
                    managed(LLVMGetOperand(inst, 1u32))) {
                    result.add(LLVMSelfhostGetStoreCJStrength(inst))
                } else if (!LLVMIsACallInst(inst).isNull() &&
                    LLVMCStringToString(LLVMGetValueName(LLVMGetCalledValue(inst))) == Some("llvm.cj.gcwrite.ref")) {
                    if (LLVMGetNumArgOperands(inst) != 4u32 || LLVMIsAConstantInt(LLVMGetOperand(inst, 3u32)).isNull()) {
                        throw IllegalStateException("expected a constant gcwrite.ref strength in " + name)
                    }
                    result.add(UInt32(LLVMConstIntGetZExtValue(LLVMGetOperand(inst, 3u32))))
                }
                inst = LLVMGetNextInstruction(inst)
            }
            block = LLVMGetNextBasicBlock(block)
        }
    }
    return result.toArray()
}
