package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT

private func GenerateConstantVArray(irBuilder: IRBuilder2, varray: ArenaExpr, serialized: String): LLVMValueRef {
    let varrayType = varray.ResultType().getOrThrow()
    let constants = ArrayList<LLVMValueRef>()
    var idx: Int64 = 0
    while (idx < varray.OperandCount()) {
        let value = irBuilder.GetCGModule().GetMappedCGValue(varray.Operand(idx)).GetRawValue()
        if (!unsafe { LLVMIsAGlobalVariable(value) }.isNull()) {
            constants.add(unsafe { LLVMGetInitializer(value) })
        } else {
            constants.add(value)
        }
        idx++
    }
    let elementType = irBuilder.GetCGModule().GetArenaCGType(varrayType.GetElementType()).GetLLVMType()
    var constantValue = LLVMNullValue()
    if (constants.isEmpty()) {
        constantValue = unsafe { LLVMConstArray(elementType, CPointer<LLVMValueRef>(), 0u32) }
    } else {
        try (values = LibC.malloc<LLVMValueRef>(count: constants.size).asResource()) {
            var constantIdx: Int64 = 0
            while (constantIdx < constants.size) {
                unsafe { (values.value + constantIdx).write(constants[constantIdx]) }
                constantIdx++
            }
            constantValue = unsafe { LLVMConstArray(elementType, values.value, UInt32(constants.size)) }
        }
    }
    return irBuilder.GetCGModule().GetOrCreateGlobalVariable(constantValue, serialized, false)
}

public func GenerateVArray(irBuilder: IRBuilder2, varray: ArenaExpr): LLVMValueRef {
    let constantVArray = IsConstantVArray(varray)
    if (constantVArray[0]) {
        return GenerateConstantVArray(irBuilder, varray, constantVArray[1])
    }
    let varrayType = varray.ResultType().getOrThrow()
    let varrayCGType = irBuilder.GetCGModule().GetArenaCGType(varrayType)
    let llvmVArrayType = varrayCGType.GetLLVMType()
    let varrayPtr = irBuilder.CreateEntryAlloca(llvmVArrayType, name: "varray")
    var idx: UInt64 = 0u64
    while (idx < varrayType.GetSize()) {
        let indices = ArrayList<LLVMValueRef>([irBuilder.GetInt64(0), irBuilder.GetInt64(Int64(idx))])
        let elementPtr = irBuilder.CreateGEP(llvmVArrayType, varrayPtr, indices, name: "varray.idx${idx}E")
        let value = irBuilder.GetCGModule().GetMappedCGValue(varray.Operand(Int64(idx)))
        let elementPtrCGType = irBuilder.GetCGModule().GetArenaCGType(
            ArenaCGType.GetRefTypeOf(irBuilder.GetCGContext().declarations, varrayType.GetElementType()))
        irBuilder.CreateStore(value, CGValue(elementPtr, elementPtrCGType))
        idx++
    }
    return varrayPtr
}

public func GenerateVArrayBuilder(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (let Some(varrayBuilder) <- chirExpr.OfKind(ExprKind.VARRAY_BUILDER)) {
        let varrayTy = (RequiredVArrayBuilderResultType(varrayBuilder))
        let cgMod = irBuilder.GetCGModule()
        // Read the length from the VArray type: a zero-length VArray needs neither the
        // initializer callback nor an element store, so return the empty storage directly.
        let size = varrayTy.StripAllRefs().GetSize()
        if (size == 0) {
            return irBuilder.CreateEntryAlloca(cgMod.GetArenaCGType(varrayTy), name: "varray.empty")
        }
        let varrayLen = irBuilder.GetInt64(Int64(size))
        if (!IsVArrayBuilderInitedByItem(varrayBuilder)) {
            let autoEnvType = varrayBuilder.Operand(2).GetType().getOrThrow().StripAllRefs()
            CJC_ASSERT(IsAutoEnvBaseType(autoEnvType))
            let autoEnvOfInitFunc = cgMod.GetMappedCGValue(varrayBuilder.Operand(2))
            return irBuilder.VArrayInitedByLambda(varrayLen, autoEnvOfInitFunc, varrayTy)
        } else {
            let itemValue = cgMod.GetMappedCGValue(varrayBuilder.Operand(1))
            return irBuilder.VArrayInitedByItem(varrayLen, itemValue, varrayTy)
        }
    }
    return LLVMNullValue()
}

private func RequiredVArrayBuilderResultType(varrayBuilder: ArenaExpr): ArenaTypeRef {
    if (let Some(resultTy) <- varrayBuilder.ResultType()) {
        return resultTy
    }
    throw IllegalArgumentException("VArrayBuilder has no result type")
}

private func IsVArrayBuilderInitedByItem(varrayBuilder: ArenaExpr): Bool {
    let initFunc = varrayBuilder.Operand(2)
    return IsConstantNullValue(initFunc) || !IsAutoEnvValue(initFunc)
}

private func IsConstantNullValue(value: ArenaVal): Bool {
    if (let Some(localValue) <- value.AsLocalVar()) {
        if (let Some(ownerExpr) <- localValue.DefExpr()) {
            return ownerExpr.IsConstantNull()
        }
    }
    return false
}

private func IsAutoEnvValue(value: ArenaVal): Bool {
    if (let Some(valueTy) <- value.GetType()) {
        // Type.cpp:71 IsAutoEnvBase = classDef.decls.pkg.IsAutoEnvClass(classDef.id) && classDef->TestAttr(ABSTRACT).
        return valueTy.StripAllRefs().IsAutoEnvBase()
    }
    return false
}
