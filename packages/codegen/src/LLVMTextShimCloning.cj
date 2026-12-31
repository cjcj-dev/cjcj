package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
unsafe func LLVMSelfhostCreateValueToValueMap(): LLVMSelfhostValueToValueMapRef {
    throw UnsupportedException("lltext: LLVMSelfhostCreateValueToValueMap is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDisposeValueToValueMap(valueMap: LLVMSelfhostValueToValueMapRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostDisposeValueToValueMap is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostValueToValueMapSet(valueMap: LLVMSelfhostValueToValueMapRef, source: LLVMValueRef,
    dest: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostValueToValueMapSet is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostMapValue(value: LLVMValueRef, valueMap: LLVMSelfhostValueToValueMapRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostMapValue is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostMapMetadata(metadata: LLVMMetadataRef,
    valueMap: LLVMSelfhostValueToValueMapRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostMapMetadata is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostCloneFunctionInto(newFunction: LLVMValueRef, oldFunction: LLVMValueRef,
    valueMap: LLVMSelfhostValueToValueMapRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostCloneFunctionInto is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostThreadJspiOwner(module: LLVMModuleRef, roots: CPointer<LLVMValueRef>, rootCount: UInt32,
    imports: CPointer<LLVMValueRef>, fibers: CPointer<LLVMValueRef>, legacies: CPointer<LLVMValueRef>,
    importCount: UInt32): Unit {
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
unsafe func LLVMSelfhostCloneBasicBlock(basicBlock: LLVMBasicBlockRef, valueMap: LLVMSelfhostValueToValueMapRef,
    function: LLVMValueRef): LLVMBasicBlockRef {
    throw UnsupportedException("lltext: LLVMSelfhostCloneBasicBlock is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostBasicBlockDropAllReferences(basicBlock: LLVMBasicBlockRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostBasicBlockDropAllReferences is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostGlobalObjectClearMetadata(globalObject: LLVMValueRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostGlobalObjectClearMetadata is not supported by the text IR backend")
}
