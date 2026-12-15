package cjcj::codegen

import std.collection.*

public func LLVMNullNamedMDNode(): LLVMNamedMDNodeRef { return LLVMNamedMDNodeRef() }

private func LLVMGetModuleContextHandle(module: LLVMModuleHandle): Option<LLVMContextHandle> {
    return module.context
}

private let globalMetadataKindIDs = LLVMNameIDCache({ name, size => unsafe { LLVMGetMDKindID(name, UInt32(size)) } })

public func LLVMGetMDKindID(context: LLVMContextHandle, name: String): UInt32 {
    if (context.raw.isNull() || name.isEmpty()) {
        return 0u32
    }
    let kinds = context.metadataKindIDs
    if (let Some(kind) <- kinds.get(name)) {
        return kind
    }
    var kind = 0u32
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        kind = unsafe { LLVMGetMDKindIDInContext(context.raw, nameCString.value, UInt32(name.size)) }
        kinds[name] = kind
    }
    return kind
}

public func LLVMGetGlobalMDKindID(name: String): UInt32 {
    if (name.isEmpty()) {
        return 0u32
    }
    return globalMetadataKindIDs.Get(name)
}

public func LLVMCreateMDString(context: LLVMContextHandle, value: String): LLVMMetadataRef {
    if (context.raw.isNull()) {
        return LLVMNullMetadata()
    }
    var result = LLVMNullMetadata()
    try (valueCString = unsafe { LibC.mallocCString(value) }.asResource()) {
        result = unsafe { LLVMMDStringInContext2(context.raw, valueCString.value, UIntNative(value.size)) }
    }
    return result
}

public func LLVMCreateMDTuple(context: LLVMContextHandle, operands: ArrayList<LLVMMetadataRef>): LLVMMetadataRef {
    if (context.raw.isNull()) {
        return LLVMNullMetadata()
    }
    if (operands.isEmpty()) {
        return unsafe { LLVMMDNodeInContext2(context.raw, CPointer<LLVMMetadataRef>(), 0) }
    }
    var result = LLVMNullMetadata()
    try (operandPtr = LibC.malloc<LLVMMetadataRef>(count: operands.size).asResource()) {
        var idx: Int64 = 0
        while (idx < operands.size) {
            unsafe { (operandPtr.value + idx).write(operands[idx]) }
            idx++
        }
        result = unsafe { LLVMMDNodeInContext2(context.raw, operandPtr.value, UIntNative(operands.size)) }
    }
    return result
}

public func LLVMCreateMDTuple(context: LLVMContextHandle, operand: LLVMMetadataRef): LLVMMetadataRef {
    let operands = ArrayList<LLVMMetadataRef>()
    operands.add(operand)
    return LLVMCreateMDTuple(context, operands)
}

public func LLVMCreateMDTupleFromStrings(context: LLVMContextHandle, values: ArrayList<String>): LLVMMetadataRef {
    let operands = ArrayList<LLVMMetadataRef>()
    for (value in values) {
        operands.add(LLVMCreateMDString(context, value))
    }
    return LLVMCreateMDTuple(context, operands)
}

public func LLVMCreateMDTupleFromString(context: LLVMContextHandle, value: String): LLVMMetadataRef {
    return LLVMCreateMDTuple(context, LLVMCreateMDString(context, value))
}

public func LLVMMetadataToValue(context: LLVMContextHandle, metadata: LLVMMetadataRef): LLVMValueRef {
    if (context.raw.isNull() || metadata.isNull()) {
        return LLVMNullValue()
    }
    return unsafe { LLVMMetadataAsValue(context.raw, metadata) }
}

public func LLVMValueToMetadata(value: LLVMValueRef): LLVMMetadataRef {
    if (value.isNull()) {
        return LLVMNullMetadata()
    }
    return unsafe { LLVMValueAsMetadata(value) }
}

public func LLVMGetMDStringValue(value: LLVMValueRef): Option<String> {
    if (value.isNull() || unsafe { LLVMIsAMDString(value) }.isNull()) {
        return None
    }
    var result: Option<String> = None
    try (lenPtr = LibC.malloc<UInt32>().asResource()) {
        unsafe { lenPtr.value.write(0u32) }
        let rawValue = unsafe { LLVMGetMDString(value, lenPtr.value) }
        let valueLen = unsafe { lenPtr.value.read() }
        result = LLVMCStringToString(rawValue, UIntNative(valueLen))
    }
    return result
}

public func LLVMGetMDNodeOperands(value: LLVMValueRef): ArrayList<LLVMValueRef> {
    let operands = ArrayList<LLVMValueRef>()
    if (value.isNull() || unsafe { LLVMIsAMDNode(value) }.isNull()) {
        return operands
    }
    let count = unsafe { LLVMGetMDNodeNumOperands(value) }
    if (count == 0u32) {
        return operands
    }
    try (operandPtr = LibC.malloc<LLVMValueRef>(count: Int64(count)).asResource()) {
        unsafe { LLVMGetMDNodeOperands(value, operandPtr.value) }
        var idx: Int64 = 0
        while (idx < Int64(count)) {
            operands.add(unsafe { (operandPtr.value + idx).read() })
            idx++
        }
    }
    return operands
}

public func LLVMGetNamedMetadata(module: LLVMModuleHandle, name: String): LLVMNamedMDNodeRef {
    if (module.raw.isNull() || name.isEmpty()) {
        return LLVMNullNamedMDNode()
    }
    var result = LLVMNullNamedMDNode()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedMetadata(module.raw, nameCString.value, UIntNative(name.size)) }
    }
    return result
}

public func LLVMGetOrInsertNamedMetadata(module: LLVMModuleHandle, name: String): LLVMNamedMDNodeRef {
    if (module.raw.isNull() || name.isEmpty()) {
        return LLVMNullNamedMDNode()
    }
    var result = LLVMNullNamedMDNode()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetOrInsertNamedMetadata(module.raw, nameCString.value, UIntNative(name.size)) }
    }
    return result
}

public func LLVMGetNamedMetadataName(namedMDNode: LLVMNamedMDNodeRef): String {
    if (namedMDNode.isNull()) {
        return ""
    }
    var result = ""
    try (lenPtr = LibC.malloc<UIntNative>().asResource()) {
        unsafe { lenPtr.value.write(0) }
        let rawName = unsafe { LLVMGetNamedMetadataName(namedMDNode, lenPtr.value) }
        result = LLVMCStringToString(rawName, unsafe { lenPtr.value.read() }) ?? ""
    }
    return result
}

public func LLVMGetNamedMetadataNames(module: LLVMModuleHandle): ArrayList<String> {
    let names = ArrayList<String>()
    if (module.raw.isNull()) {
        return names
    }
    var namedMDNode = unsafe { LLVMGetFirstNamedMetadata(module.raw) }
    while (!namedMDNode.isNull()) {
        let name = LLVMGetNamedMetadataName(namedMDNode)
        if (!name.isEmpty()) {
            names.add(name)
        }
        namedMDNode = unsafe { LLVMGetNextNamedMetadata(namedMDNode) }
    }
    return names
}

public func LLVMGetNamedMetadataOperandValues(module: LLVMModuleHandle, name: String): ArrayList<LLVMValueRef> {
    let operands = ArrayList<LLVMValueRef>()
    if (module.raw.isNull() || name.isEmpty()) {
        return operands
    }
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        let count = unsafe { LLVMGetNamedMetadataNumOperands(module.raw, nameCString.value) }
        if (count == 0u32) {
            return operands
        }
        try (operandPtr = LibC.malloc<LLVMValueRef>(count: Int64(count)).asResource()) {
            unsafe { LLVMGetNamedMetadataOperands(module.raw, nameCString.value, operandPtr.value) }
            var idx: Int64 = 0
            while (idx < Int64(count)) {
                operands.add(unsafe { (operandPtr.value + idx).read() })
                idx++
            }
        }
    }
    return operands
}

public func LLVMAddNamedMetadataOperand(module: LLVMModuleHandle, name: String, metadata: LLVMMetadataRef): Unit {
    if (module.raw.isNull() || name.isEmpty() || metadata.isNull()) {
        return
    }
    if (let Some(context) <- LLVMGetModuleContextHandle(module)) {
        let metadataValue = LLVMMetadataToValue(context, metadata)
        if (metadataValue.isNull()) {
            return
        }
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            unsafe { LLVMAddNamedMetadataOperand(module.raw, nameCString.value, metadataValue) }
        }
    }
}

public func LLVMAddNamedMetadataStringOperand(module: LLVMModuleHandle, name: String, value: String): Unit {
    if (let Some(context) <- LLVMGetModuleContextHandle(module)) {
        LLVMAddNamedMetadataOperand(module, name, LLVMCreateMDTupleFromString(context, value))
    }
}

public func LLVMSetInstructionMetadata(context: LLVMContextHandle, value: LLVMValueRef, name: String,
    metadata: LLVMMetadataRef): Unit {
    if (value.isNull() || metadata.isNull()) {
        return
    }
    if (context.raw.isNull() || name.isEmpty()) {
        return
    }
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        unsafe { LLVMSelfhostInstructionSetMetadata(value, nameCString.value, UInt32(name.size), metadata) }
    }
}

public func LLVMEraseInstructionMetadata(context: LLVMContextHandle, value: LLVMValueRef, name: String): Unit {
    if (context.raw.isNull() || name.isEmpty() || value.isNull()) {
        return
    }
    let kindID = LLVMGetMDKindID(context, name)
    unsafe { LLVMSetMetadata(value, kindID, LLVMNullValue()) }
}

public func LLVMHasInstructionMetadata(value: LLVMValueRef): Bool {
    return !value.isNull() && unsafe { LLVMHasMetadata(value) } != 0
}

public func LLVMGetInstructionMetadata(context: LLVMContextHandle, value: LLVMValueRef,
    name: String): Option<LLVMValueRef> {
    if (context.raw.isNull() || name.isEmpty() || value.isNull()) {
        return None
    }
    let kindID = LLVMGetMDKindID(context, name)
    let metadataValue = unsafe { LLVMGetMetadata(value, kindID) }
    if (metadataValue.isNull()) {
        return None
    }
    return Some(metadataValue)
}

public func LLVMGlobalHasMetadata(context: LLVMContextHandle, global: LLVMValueRef, name: String): Bool {
    let kindID = LLVMGetMDKindID(context, name)
    var found = false
    try (count = LibC.malloc<UIntNative>().asResource()) {
        let entries = unsafe { LLVMGlobalCopyAllMetadata(global, count.value) }
        var index = 0u32
        while (index < UInt32(unsafe { count.value.read() })) {
            if (unsafe { LLVMValueMetadataEntriesGetKind(entries, index) } == kindID) {
                found = true
                break
            }
            index++
        }
        unsafe { LLVMDisposeValueMetadataEntries(entries) }
    }
    return found
}

public func LLVMSetGlobalMetadata(context: LLVMContextHandle, global: LLVMValueRef, name: String,
    metadata: LLVMMetadataRef): Unit {
    if (context.raw.isNull() || name.isEmpty() || global.isNull() || metadata.isNull()) {
        return
    }
    let kindID = LLVMGetMDKindID(context, name)
    unsafe { LLVMGlobalSetMetadata(global, kindID, metadata) }
}

public func LLVMEraseGlobalMetadata(context: LLVMContextHandle, global: LLVMValueRef, name: String): Unit {
    if (context.raw.isNull() || name.isEmpty() || global.isNull()) {
        return
    }
    let kindID = LLVMGetMDKindID(context, name)
    unsafe { LLVMGlobalEraseMetadata(global, kindID) }
}

public func LLVMSetGlobalStringMetadata(context: LLVMContextHandle, global: LLVMValueRef, name: String,
    value: String): Unit {
    LLVMSetGlobalMetadata(context, global, name, LLVMCreateMDTupleFromString(context, value))
}

public func LLVMCreateLayoutMetadata(context: LLVMContextHandle, structType: LLVMTypeRef): LLVMMetadataRef {
    if (context.raw.isNull() || structType.isNull()) {
        return LLVMNullMetadata()
    }
    return LLVMCreateMDTuple(context, LLVMValueToMetadata(unsafe { LLVMGetUndef(structType) }))
}

public func LLVMGetLayoutMetadataType(node: LLVMValueRef): Option<LLVMTypeRef> {
    let operands = LLVMGetMDNodeOperands(node)
    if (operands.size != 1) {
        return None
    }
    let ty = unsafe { LLVMTypeOf(operands[0]) }
    if (ty.isNull() || unsafe { LLVMGetTypeKind(ty) } != 10) {
        return None
    }
    return Some(ty)
}

public func LLVMSetGlobalLayoutMetadata(context: LLVMContextHandle, global: LLVMValueRef, name: String,
    structType: LLVMTypeRef): Unit {
    if (structType.isNull() || unsafe { LLVMGetTypeKind(structType) } != 10) {
        return
    }
    LLVMSetGlobalMetadata(context, global, name, LLVMCreateLayoutMetadata(context, structType))
}

public func LLVMGetGlobalMetadata(context: LLVMContextHandle, global: LLVMValueRef,
    name: String): Option<LLVMValueRef> {
    if (context.raw.isNull() || global.isNull() || name.isEmpty()) {
        return None
    }
    let kindID = LLVMGetMDKindID(context, name)
    var result: Option<LLVMValueRef> = None
    try (count = LibC.malloc<UIntNative>().asResource()) {
        let entries = unsafe { LLVMGlobalCopyAllMetadata(global, count.value) }
        var index = 0u32
        while (index < UInt32(unsafe { count.value.read() })) {
            if (unsafe { LLVMValueMetadataEntriesGetKind(entries, index) } == kindID) {
                let md = unsafe { LLVMValueMetadataEntriesGetMetadata(entries, index) }
                result = Some(LLVMMetadataToValue(context, md))
                break
            }
            index++
        }
        unsafe { LLVMDisposeValueMetadataEntries(entries) }
    }
    return result
}

private func GetMDKindIDRaw(rawCtx: LLVMContextRef, name: String): UInt32 {
    if (rawCtx.isNull() || name.isEmpty()) {
        return 0u32
    }
    var kind = 0u32
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        kind = unsafe { LLVMGetMDKindIDInContext(rawCtx, nameCString.value, UInt32(name.size)) }
    }
    return kind
}

private func GetGlobalMetadataRaw(rawCtx: LLVMContextRef, global: LLVMValueRef,
    kindID: UInt32): Option<LLVMValueRef> {
    if (rawCtx.isNull() || global.isNull()) {
        return None
    }
    var result: Option<LLVMValueRef> = None
    try (count = LibC.malloc<UIntNative>().asResource()) {
        let entries = unsafe { LLVMGlobalCopyAllMetadata(global, count.value) }
        var index = 0u32
        while (index < UInt32(unsafe { count.value.read() })) {
            if (unsafe { LLVMValueMetadataEntriesGetKind(entries, index) } == kindID) {
                let md = unsafe { LLVMValueMetadataEntriesGetMetadata(entries, index) }
                result = Some(unsafe { LLVMMetadataAsValue(rawCtx, md) })
                break
            }
            index++
        }
        unsafe { LLVMDisposeValueMetadataEntries(entries) }
    }
    return result
}

public func GetCJParamLayout(fn: LLVMValueRef, paramIdx: UInt32): Option<LLVMTypeRef> {
    if (fn.isNull()) {
        return None
    }
    let rawCtx = unsafe { LLVMGetTypeContext(LLVMTypeOf(fn)) }
    if (rawCtx.isNull()) {
        return None
    }
    let kindID = GetMDKindIDRaw(rawCtx, "cj.param.layouts")
    let node = GetGlobalMetadataRaw(rawCtx, fn, kindID) ?? return None
    let operands = LLVMGetMDNodeOperands(node)
    if (operands.size % 2 != 0) {
        return None
    }
    var i: Int64 = 0
    while (i < operands.size) {
        let idxVal = operands[i]
        let idxTy = unsafe { LLVMTypeOf(idxVal) }
        if (!idxTy.isNull() && unsafe { LLVMGetTypeKind(idxTy) } == 8 &&
            unsafe { LLVMConstIntGetZExtValue(idxVal) } == UInt64(paramIdx)) {
            let layoutTy = unsafe { LLVMTypeOf(operands[i + 1]) }
            if (!layoutTy.isNull() && unsafe { LLVMGetTypeKind(layoutTy) } == 10) {
                return Some(layoutTy)
            }
            return None
        }
        i += 2
    }
    return None
}

public func SetCJParamLayout(fn: LLVMValueRef, paramIdx: UInt32, structType: LLVMTypeRef): Unit {
    if (fn.isNull() || structType.isNull() || unsafe { LLVMGetTypeKind(structType) } != 10) {
        return
    }
    let rawCtx = unsafe { LLVMGetTypeContext(LLVMTypeOf(fn)) }
    if (rawCtx.isNull()) {
        return
    }
    let kindID = GetMDKindIDRaw(rawCtx, "cj.param.layouts")
    let newOps = ArrayList<LLVMMetadataRef>()
    var replaced = false
    if (let Some(existing) <- GetGlobalMetadataRaw(rawCtx, fn, kindID)) {
        let operands = LLVMGetMDNodeOperands(existing)
        if (operands.size % 2 == 0) {
            var i: Int64 = 0
            while (i < operands.size) {
                let idxVal = operands[i]
                let idxTy = unsafe { LLVMTypeOf(idxVal) }
                if (!idxTy.isNull() && unsafe { LLVMGetTypeKind(idxTy) } == 8 &&
                    unsafe { LLVMConstIntGetZExtValue(idxVal) } == UInt64(paramIdx)) {
                    newOps.add(LLVMValueToMetadata(idxVal))
                    newOps.add(LLVMValueToMetadata(unsafe { LLVMGetUndef(structType) }))
                    replaced = true
                } else {
                    newOps.add(LLVMValueToMetadata(operands[i]))
                    newOps.add(LLVMValueToMetadata(operands[i + 1]))
                }
                i += 2
            }
        }
    }
    if (!replaced) {
        let idxVal = unsafe { LLVMConstInt(LLVMInt32TypeInContext(rawCtx), UInt64(paramIdx), 0) }
        newOps.add(LLVMValueToMetadata(idxVal))
        newOps.add(LLVMValueToMetadata(unsafe { LLVMGetUndef(structType) }))
    }
    try (operandPtr = LibC.malloc<LLVMMetadataRef>(count: newOps.size).asResource()) {
        var idx: Int64 = 0
        while (idx < newOps.size) {
            unsafe { (operandPtr.value + idx).write(newOps[idx]) }
            idx++
        }
        let mdNode = unsafe { LLVMMDNodeInContext2(rawCtx, operandPtr.value, UIntNative(newOps.size)) }
        unsafe { LLVMGlobalSetMetadata(fn, kindID, mdNode) }
    }
}
