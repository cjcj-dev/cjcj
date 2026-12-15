package cjcj::codegen

import std.collection.*

public func GenerateAllocate(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let actualAllocatedTy = chirExpr.TypeArg(0)
    if (actualAllocatedTy.IsClass()) {
        let obj = irBuilder.CallClassIntrinsicAlloc(actualAllocatedTy)
        if (IsAutoEnvType(actualAllocatedTy)) {
            InitializeAutoEnvCallableAbi(irBuilder, obj, actualAllocatedTy)
        }
        return obj
    }
    let cgType = irBuilder.GetCGModule().GetArenaCGType(actualAllocatedTy)
    let allocaInst = irBuilder.CreateEntryAlloca(cgType, name: "alloca")
    // Keep deferred-init GC locals out of the undef-phi stackmap hole.
    // Function storage uses an addrspace(0) raw function-pointer cell.
    if (!actualAllocatedTy.IsFunc()) {
        let valueType = cgType.GetLLVMType()
        if (!valueType.isNull() && irBuilder.IsTypeContainsRef(valueType)) {
            irBuilder.CreateStore(unsafe { LLVMConstNull(valueType) }, allocaInst)
        }
    }
    return allocaInst
}

private func InitializeAutoEnvCallableAbi(irBuilder: IRBuilder2, obj: LLVMValueRef, allocatedTy: ArenaTypeRef): Unit {
    let classTy = (allocatedTy.AsClassType()) ?? return
    let payload = irBuilder.GetPayloadFromObject(obj)
    let i8Type = unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) }
    let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
    let i8PtrSlotType = unsafe { LLVMPointerType(i8PtrType, 1u32) }
    let typedPayload = irBuilder.CreateBitCast(payload, i8PtrSlotType, name: "autoenv.payload")
    let methods = classTy.GetClassDef().GetMethods()
    var idx: Int64 = 0
    while (idx < methods.size) {
        let rawMethod = irBuilder.GetCGModule().GetOrInsertCGFunction(methods[idx]).GetRawFunction()
        let methodPtr = irBuilder.CreateBitCast(rawMethod, i8PtrType, name: "autoenv.method")
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(irBuilder.GetLLVMContext().raw), UInt64(idx), 0) })
        let slot = irBuilder.CreateInBoundsGEP(i8PtrType, typedPayload, indices, name: "autoenv.method.addr")
        irBuilder.CreateStore(methodPtr, slot)
        idx++
    }
    let nullMethodPtr = unsafe { LLVMConstNull(i8PtrType) }
    while (idx < 2) {
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(irBuilder.GetLLVMContext().raw), UInt64(idx), 0) })
        let slot = irBuilder.CreateInBoundsGEP(i8PtrType, typedPayload, indices, name: "autoenv.method.addr")
        irBuilder.CreateStore(nullMethodPtr, slot)
        idx++
    }
}
