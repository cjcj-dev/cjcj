package cjcj::codegen

import cjcj::chir.*
import std.collection.*

public func GenerateInlineAsm(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let cgMod = irBuilder.GetCGModule()
    let llvmCtx = irBuilder.GetLLVMContext().raw
    let builder = irBuilder.GetBuilder().raw

    let tplId = UInt32(chirExpr.PayloadWord(0))
    let conId = UInt32(chirExpr.PayloadWord(1))
    let flags = chirExpr.PayloadWord(2)

    let template = if (tplId != ARENA_INVALID_ID) { ArenaCodeGenString(chirExpr.state.reader, tplId) } else { "" }
    let constraints = if (conId != ARENA_INVALID_ID) { ArenaCodeGenString(chirExpr.state.reader, conId) } else { "" }

    let hasSideEffects: Int32 = if ((flags & INLINE_ASM_FLAG_SIDE_EFFECT) != 0u64) { 1i32 } else { 0i32 }
    let isAlignStack: Int32 = if ((flags & INLINE_ASM_FLAG_ALIGN_STACK) != 0u64) { 1i32 } else { 0i32 }
    let dialect: Int32 = if ((flags & INLINE_ASM_FLAG_INTEL_DIALECT) != 0u64) { 1i32 } else { 0i32 }
    let isNoReturn = (flags & INLINE_ASM_FLAG_NORETURN) != 0u64
    let outputCount = Int64(flags >> 32)

    // 1. Collect input LLVM values & types.
    let numInputs = chirExpr.OperandCount()
    let inputVals = ArrayList<LLVMValueRef>(numInputs)
    let inputTypes = ArrayList<LLVMTypeRef>(numInputs)
    for (i in 0..numInputs) {
        let cgVal = cgMod.GetMappedCGValue(chirExpr.Operand(i))
        let rawVal = cgVal.GetRawValue()
        inputVals.add(rawVal)
        inputTypes.add(unsafe { LLVMTypeOf(rawVal) })
    }

    // 2. Determine LLVM return type:
    //    - 0 outputs -> void
    //    - 1 output  -> single output LLVM type
    //    - K >= 2    -> anonymous literal struct { T0, T1, ..., T_{K-1} }
    let retLLVMType: LLVMTypeRef = if (outputCount <= 0) {
        unsafe { LLVMVoidTypeInContext(llvmCtx) }
    } else if (outputCount == 1) {
        let resTy = chirExpr.ResultType().getOrThrow()
        cgMod.GetArenaCGType(resTy).GetLLVMType()
    } else {
        let resTy = chirExpr.ResultType().getOrThrow()
        let elemTys = resTy.GetTypeArgs()
        var structTy = LLVMNullType()
        try (elemPtr = LibC.malloc<LLVMTypeRef>(count: elemTys.size).asResource()) {
            for (i in 0..elemTys.size) {
                let llvmElemTy = cgMod.GetArenaCGType(elemTys[i]).GetLLVMType()
                unsafe { (elemPtr.value + i).write(llvmElemTy) }
            }
            structTy = unsafe { LLVMStructTypeInContext(llvmCtx, elemPtr.value, UInt32(elemTys.size), 0i32) }
        }
        structTy
    }

    // 3. Build InlineAsm FunctionType.
    var fnType = LLVMNullType()
    if (numInputs == 0) {
        fnType = unsafe { LLVMFunctionType(retLLVMType, CPointer<LLVMTypeRef>(), 0u32, 0i32) }
    } else {
        try (paramPtr = LibC.malloc<LLVMTypeRef>(count: numInputs).asResource()) {
            for (i in 0..numInputs) {
                unsafe { (paramPtr.value + i).write(inputTypes[i]) }
            }
            fnType = unsafe { LLVMFunctionType(retLLVMType, paramPtr.value, UInt32(numInputs), 0i32) }
        }
    }

    // 4. Construct LLVM InlineAsm callee via LLVM 23 shim (canThrow = false).
    var inlineAsmVal = LLVMNullValue()
    try (tplCStr = unsafe { LibC.mallocCString(template) }.asResource(),
         conCStr = unsafe { LibC.mallocCString(constraints) }.asResource()) {
        inlineAsmVal = unsafe {
            LLVMSelfhostGetInlineAsm(fnType, tplCStr.value, UIntNative(template.size),
                conCStr.value, UIntNative(constraints.size),
                hasSideEffects, isAlignStack, dialect, 0i32)
        }
    }

    // 5. Emit direct LLVM call (no GC barriers, no heap alloc, no C2NStub).
    var callVal = LLVMNullValue()
    if (numInputs == 0) {
        callVal = unsafe {
            LLVMBuildCall2(builder, fnType, inlineAsmVal, CPointer<LLVMValueRef>(), 0u32, EMPTY_CSTRING)
        }
    } else {
        try (argPtr = LibC.malloc<LLVMValueRef>(count: numInputs).asResource()) {
            for (i in 0..numInputs) {
                unsafe { (argPtr.value + i).write(inputVals[i]) }
            }
            callVal = unsafe {
                LLVMBuildCall2(builder, fnType, inlineAsmVal, argPtr.value, UInt32(numInputs), EMPTY_CSTRING)
            }
        }
    }

    // Mark inline asm call as gc-leaf-function so GC statepoint rewriting never wraps it.
    AddAttributeAtIndex(callVal, UInt32.Max, FAST_NATIVE_ATTR)

    if (isNoReturn) {
        let _ = irBuilder.CreateUnreachable()
        return LLVMNullValue()
    }
    if (outputCount <= 0) {
        return LLVMNullValue()
    }
    return callVal
}
