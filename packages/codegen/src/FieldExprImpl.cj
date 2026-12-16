package cjcj::codegen

import cjcj::chir.*
import std.collection.*

public func GenerateFieldExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    if (let Some(fieldExpr) <- chirExpr.OfKind(ExprKind.FIELD)) {
        let _ = irBuilder.GetCGModule().GetMappedCGValue(fieldExpr.Operand(0))
        if (let Some(localBase) <- fieldExpr.Operand(0).AsLocalVar()) {
            if (let Some(ownerExpr) <- localBase.DefExpr()) {
                if (let Some(typeCastExpr) <- ownerExpr.AsTypeCast()) {
                    if (typeCastExpr.Operand(0).GetType().getOrThrow().IsEnum() &&
                        typeCastExpr.ResultType().getOrThrow().IsTuple()) {
                        return irBuilder.CreateEnumGEP(fieldExpr)
                    }
                }
            }
        }
        if (fieldExpr.Operand(0).GetType().getOrThrow().IsEnum()) {
            return irBuilder.CreateEnumGEP(fieldExpr)
        }
        return GenerateFieldByPath(irBuilder, fieldExpr.Operand(0), fieldExpr.IndexPath(), "field")
    }
    if (let Some(fieldByNameExpr) <- chirExpr.OfKind(ExprKind.FIELD_BY_NAME)) {
        return GenerateFieldByName(irBuilder, fieldByNameExpr)
    }
    return LLVMNullValue()
}

private func GenerateFieldByName(irBuilder: IRBuilder2, fieldExpr: ArenaExpr): LLVMValueRef {
    let base = fieldExpr.Operand(0)
    if (let Some(baseTy) <- base.GetType()) {
        if (let Some(path) <- BuildFieldPathByNames(baseTy, fieldExpr.NamePath())) {
            return GenerateFieldByPath(irBuilder, base, path, "field")
        }
    }
    return LLVMNullValue()
}

private func GenerateFieldByPath(irBuilder: IRBuilder2, base: ArenaVal,
    path: ArrayList<UInt64>, name: String): LLVMValueRef {
    let baseValue = irBuilder.GetCGModule().GetMappedCGValue(base)
    if (let Some(baseCGType) <- baseValue.GetCGType()) {
        if (baseCGType.IsPointerType()) {
            let fieldValue = irBuilder.CreateGEP(baseValue, path, name: name)
            let baseType = unsafe { LLVMTypeOf(baseValue.GetRawValue()) }
            if (!baseType.isNull() && unsafe { LLVMGetTypeKind(baseType) } == 12 &&
                unsafe { LLVMGetPointerAddressSpace(baseType) } == 1u32) {
                irBuilder.GetCGContext().SetBasePtr(fieldValue.GetRawValue(), baseValue.GetRawValue())
            }
            return irBuilder.CreateLoad(fieldValue)
        }
        if (!path.isEmpty()) {
            var extracted = baseValue.GetRawValue()
            var current = baseCGType
            for (step in 0..path.size) {
                let logical = path[step]
                extracted = irBuilder.CreateExtractValue(extracted, current.layout.PhysicalFieldIndex(UInt32(logical)),
                    name: name)
                if (step + 1 < path.size) { current = current.GetContainedTypeAt(logical) }
            }
            return extracted
        }
    }
    return LLVMNullValue()
}

private func BuildFieldPathByNames(baseTy: ArenaTypeRef, names: ArrayList<String>): Option<ArrayList<UInt64>> {
    if (names.isEmpty()) {
        return None
    }
    let path = ArrayList<UInt64>()
    var currentTy = baseTy.StripAllRefs()
    for (name in names) {
        if (let Some(customTy) <- (currentTy.AsCustomType())) {
            let fields = customTy.GetCustomTypeDef().GetAllInstanceVars()
            var idx: Int64 = 0
            var found = false
            while (idx < fields.size) {
                let fieldInfo = fields[idx]
                if (fieldInfo.name == name || fieldInfo.rawMangledName == name) {
                    path.add(UInt64(idx))
                    currentTy = fieldInfo.ty.StripAllRefs()
                    found = true
                    break
                }
                idx++
            }
            if (!found) {
                return None
            }
        } else {
            return None
        }
    }
    return Some(path)
}
