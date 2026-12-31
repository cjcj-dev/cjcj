package cjcj::codegen

import cjcj::chir.*
import std.collection.ArrayList
import cjcj::option.OptimizationLevel
import cjcj::utils.CJC_ASSERT

private let LLVM_ALLOCA_OPCODE: Int32 = 26
private let LLVM_POINTER_TYPE_KIND: Int32 = 12

public func HandleMemoryExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let kind = chirExpr.Kind()
    if (kind == ExprKind.ALLOCATE || kind == ExprKind.TRY_ALLOCATE) {
        if (let Some(allocateExpr) <- chirExpr.OfKind(ExprKind.ALLOCATE)) {
            if (let Some(retValueStorage) <- TryGetSpecialRetValueStorage(irBuilder, allocateExpr)) {
                return retValueStorage
            }
            if (let Some(homes) <- allocateExpr.state.homes && let Some(home) <- homes.LocalStorage(allocateExpr)) {
                return home
            }
            irBuilder.EmitLocation(allocateExpr)
        }
        let result = GenerateAllocate(irBuilder, chirExpr)
        if (let Some(allocateExpr) <- chirExpr.OfKind(ExprKind.ALLOCATE)) {
            TryEmitNullInitForDebugLocalClass(irBuilder, allocateExpr, result)
        }
        return result
    }
    if (kind == ExprKind.LOAD) {
        return HandleLoadExpr(irBuilder, chirExpr)
    }
    if (kind == ExprKind.STORE) {
        return GenerateStore(irBuilder, chirExpr)
    }
    if (kind == ExprKind.GET_ELEMENT_REF || kind == ExprKind.GET_ELEMENT_BY_NAME) {
        return GenerateGetElementRef(irBuilder, chirExpr)
    }
    if (kind == ExprKind.STORE_ELEMENT_REF || kind == ExprKind.STORE_ELEMENT_BY_NAME) {
        return GenerateStoreElementRef(irBuilder, chirExpr)
    }
    return LLVMNullValue()
}

public func HandleLoadExpr(irBuilder: IRBuilder2, load: ArenaExpr): LLVMValueRef {
    irBuilder.EmitLocation(load)
    let value = irBuilder.GetCGModule().GetMappedCGValue(load.Operand(0))
    CJC_ASSERT(value.GetCGType().getOrThrow().kind == TypeKind.TYPE_REFTYPE)
    if (let Some(homes) <- load.state.homes && homes.IsBorrowed(load)) {
        return value.GetRawValue()
    }
    let elementType = value.GetCGType().getOrThrow().GetPointeeCGType().getOrThrow().GetLLVMType()
    if (elementType.toUIntNative() == ArenaCGType.GetRefType(irBuilder.GetLLVMContext()).toUIntNative() &&
        IsWeakReferentLoad(irBuilder, load.Operand(0), load)) {
        let addr = value.GetRawValue()
        let base = irBuilder.GetTrackedManagedBase(addr).getOrThrow()
        return irBuilder.CallGCReadWeakRef(ArrayList<LLVMValueRef>([base, addr]))
    }
    if (IsVolatileReferenceAddress(irBuilder, load.Operand(0))) {
        return irBuilder.CallReferenceVolatileLoad(value.GetRawValue())
    }
    return irBuilder.CreateLoad(value)
}

private func TryGetSpecialRetValueStorage(irBuilder: IRBuilder2, allocateExpr: ArenaExpr): Option<LLVMValueRef> {
    let parentFunc = allocateExpr.TopLevelFunc()
    let resultValue = allocateExpr.Result() ?? return None
    let returnValue = irBuilder.GetCGModule().GetCodeGenReturnValue(parentFunc) ?? return None
    if (returnValue != resultValue) {
        return None
    }

    let function = irBuilder.GetCGModule().GetOrInsertCGFunction(parentFunc)
    let llvmFunc = function.GetRawFunction()
    if (function.IsSRet() || unsafe { LLVMSelfhostFunctionHasStructRetAttr(llvmFunc) } != 0) {
        return Some(unsafe { LLVMGetParam(llvmFunc, 0u32) })
    }

    let overrideSrcFuncType = parentFunc.GetOverrideSrcFuncType() ?? return None
    if (!allocateExpr.TypeArg(0).StripAllRefs().IsBox()) {
        return None
    }
    let retValueCGType = irBuilder.GetCGModule().GetArenaCGType(overrideSrcFuncType.GetReturnType())
    if (retValueCGType.GetSize().isSome()) {
        return Some(irBuilder.CreateEntryAlloca(retValueCGType))
    }
    return None
}

private func TryEmitNullInitForDebugLocalClass(irBuilder: IRBuilder2, allocateExpr: ArenaExpr,
    result: LLVMValueRef): Unit {
    if (irBuilder.GetCGContext().GetCompileOptions().optimizationLevel != OptimizationLevel.O0) {
        return
    }
    let localVar = match (allocateExpr.Result()) {
        case Some(value) => value
        case None => return
    }
    if (localVar.GetSrcCodeIdentifier().isEmpty()) {
        return
    }
    let chirType = allocateExpr.TypeArg(0).StripAllRefs()
    if (!chirType.IsClass() || result.isNull() || unsafe { LLVMIsAInstruction(result) }.isNull() ||
        unsafe { LLVMGetInstructionOpcode(result) } != LLVM_ALLOCA_OPCODE) {
        return
    }

    let allocatedType = unsafe { LLVMGetAllocatedType(result) }
    if (allocatedType.isNull() || unsafe { LLVMGetTypeKind(allocatedType) } != LLVM_POINTER_TYPE_KIND) {
        return
    }
    let currentBlock = irBuilder.GetInsertBlock()
    if (currentBlock.isNull()) {
        return
    }
    let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(irBuilder.GetBuilder().raw) }
    let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
    if (currentFunction.isNull()) {
        return
    }
    let entryBlock = unsafe { LLVMGetEntryBasicBlock(currentFunction) }
    let terminator = unsafe { LLVMGetBasicBlockTerminator(entryBlock) }
    if (terminator.isNull()) {
        return
    }
    try (debugLocGuard = TemporarilySetDebugLocInThisScope(irBuilder, LLVMNullMetadata())) {
        irBuilder.SetInsertPointBefore(terminator)
        let _ = irBuilder.CreateStore(unsafe { LLVMConstNull(allocatedType) }, result)
    }
    irBuilder.SetInsertPoint(currentBlock, currentInsertPoint)
}
