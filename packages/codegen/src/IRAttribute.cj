package cjcj::codegen

import cjcj::chir.*


private let LLVM_INTEGER_TYPE_KIND: Int32 = 8
private let LLVM_STRUCT_TYPE_KIND: Int32 = 10
private let LLVM_POINTER_TYPE_KIND: Int32 = 12
private let LLVM_ZEROEXT_ATTR: String = "zeroext"

private let attributeKinds = LLVMNameIDCache({ name, size => unsafe { LLVMGetEnumAttributeKindForName(name, size) } })

func GetAttributeKind(attrName: String): UInt32 {
    return attributeKinds.Get(attrName)
}

private func GetLLVMValueContext(value: LLVMValueRef): LLVMContextRef {
    if (value.isNull()) {
        return LLVMNullContext()
    }
    return unsafe { LLVMGetTypeContext(LLVMTypeOf(value)) }
}

private func IsLLVMFunction(value: LLVMValueRef): Bool {
    return !value.isNull() && !unsafe { LLVMIsAFunction(value) }.isNull()
}

private func IsLLVMInt1Type(valueType: LLVMTypeRef): Bool {
    return !valueType.isNull() && unsafe { LLVMGetTypeKind(valueType) } == LLVM_INTEGER_TYPE_KIND &&
        unsafe { LLVMGetIntTypeWidth(valueType) } == 1u32
}

public func GetStringAttributeKindName(attr: LLVMAttributeRef): Option<String> {
    if (attr.isNull() || unsafe { LLVMIsStringAttribute(attr) } == 0) {
        return None
    }
    var result: Option<String> = None
    try (lenPtr = LibC.malloc<UInt32>().asResource()) {
        unsafe { lenPtr.value.write(0u32) }
        let rawKind = unsafe { LLVMGetStringAttributeKind(attr, lenPtr.value) }
        let kindLen = unsafe { lenPtr.value.read() }
        result = LLVMCStringToString(rawKind, UIntNative(kindLen))
    }
    return result
}

public func GetStringAttributeValue(attr: LLVMAttributeRef): Option<String> {
    if (attr.isNull() || unsafe { LLVMIsStringAttribute(attr) } == 0) {
        return None
    }
    var result: Option<String> = None
    try (lenPtr = LibC.malloc<UInt32>().asResource()) {
        unsafe { lenPtr.value.write(0u32) }
        let rawAttrValue = unsafe { LLVMGetStringAttributeValue(attr, lenPtr.value) }
        let attrValueLen = unsafe { lenPtr.value.read() }
        result = LLVMCStringToString(rawAttrValue, UIntNative(attrValueLen))
    }
    return result
}

public func GetStringAttributeAtIndex(llvmValue: LLVMValueRef, idx: UInt32, attrName: String): LLVMAttributeRef {
    if (llvmValue.isNull() || attrName.isEmpty()) {
        return LLVMNullAttribute()
    }
    var result = LLVMNullAttribute()
    try (attrCString = unsafe { LibC.mallocCString(attrName) }.asResource()) {
        result = unsafe { LLVMGetStringAttributeAtIndex(llvmValue, idx, attrCString.value, UInt32(attrName.size)) }
    }
    return result
}

public func HasStringAttributeAtIndex(llvmValue: LLVMValueRef, idx: UInt32, attrName: String): Bool {
    return !GetStringAttributeAtIndex(llvmValue, idx, attrName).isNull()
}

public func GetStringAttributeValueAtIndex(llvmValue: LLVMValueRef, idx: UInt32, attrName: String): Option<String> {
    return GetStringAttributeValue(GetStringAttributeAtIndex(llvmValue, idx, attrName))
}

public func GetAttributeAtIndex(llvmValue: LLVMValueRef, idx: UInt32, attrName: String): LLVMAttributeRef {
    if (llvmValue.isNull() || attrName.isEmpty()) {
        return LLVMNullAttribute()
    }
    let attrKind = GetAttributeKind(attrName)
    if (attrKind == 0u32) {
        return GetStringAttributeAtIndex(llvmValue, idx, attrName)
    }
    // LLVM's enum-kind lookup also accepts type and integer attributes such as byval and align.
    return unsafe { LLVMGetEnumAttributeAtIndex(llvmValue, idx, attrKind) }
}

public func HasAttributeAtIndex(llvmValue: LLVMValueRef, idx: UInt32, attrName: String): Bool {
    return !GetAttributeAtIndex(llvmValue, idx, attrName).isNull()
}

public func GetTypeAttributeValueAtIndex(llvmValue: LLVMValueRef, idx: UInt32, attrName: String): Option<LLVMTypeRef> {
    let attr = GetAttributeAtIndex(llvmValue, idx, attrName)
    if (attr.isNull() || unsafe { LLVMIsTypeAttribute(attr) } == 0) {
        return None
    }
    let attrType = unsafe { LLVMGetTypeAttributeValue(attr) }
    if (attrType.isNull()) {
        return None
    }
    return Some(attrType)
}

public func AddAttributeAtIndex(callBase: LLVMValueRef, idx: UInt32, attrName: String): Unit {
    if (callBase.isNull() || attrName.isEmpty()) {
        return
    }
    if (IsLLVMFunction(callBase) && HasAttributeAtIndex(callBase, idx, attrName)) {
        return
    }
    let attrKind = GetAttributeKind(attrName)
    let attrContext = GetLLVMValueContext(callBase)
    if (attrContext.isNull()) {
        return
    }
    if (attrKind == 0u32) {
        AddStringAttributeAtIndex(callBase, idx, attrName)
        return
    }
    let attr = unsafe { LLVMCreateEnumAttribute(attrContext, attrKind, 0u64) }
    if (IsLLVMFunction(callBase)) {
        unsafe { LLVMAddAttributeAtIndex(callBase, idx, attr) }
    } else {
        unsafe { LLVMAddCallSiteAttribute(callBase, idx, attr) }
    }
}

public func AddStringAttributeAtIndex(llvmValue: LLVMValueRef, idx: UInt32, attrName: String,
    attrValue!: String = ""): Unit {
    if (llvmValue.isNull() || attrName.isEmpty()) {
        return
    }
    if (IsLLVMFunction(llvmValue) && HasStringAttributeAtIndex(llvmValue, idx, attrName)) {
        return
    }
    let attrContext = GetLLVMValueContext(llvmValue)
    if (attrContext.isNull()) {
        return
    }
    try (attrCString = unsafe { LibC.mallocCString(attrName) }.asResource(),
        attrValueCString = unsafe { LibC.mallocCString(attrValue) }.asResource()) {
        let attr = unsafe {
            LLVMCreateStringAttribute(attrContext, attrCString.value, UInt32(attrName.size), attrValueCString.value,
                UInt32(attrValue.size))
        }
        if (!attr.isNull()) {
            if (IsLLVMFunction(llvmValue)) {
                unsafe { LLVMAddAttributeAtIndex(llvmValue, idx, attr) }
            } else {
                unsafe { LLVMAddCallSiteAttribute(llvmValue, idx, attr) }
            }
        }
    }
}

public func AddTypeAttributeAtIndex(callBase: LLVMValueRef, idx: UInt32, attrName: String,
    attrType: LLVMTypeRef): Unit {
    if (callBase.isNull() || attrType.isNull()) {
        return
    }
    if (IsLLVMFunction(callBase) && HasAttributeAtIndex(callBase, idx, attrName)) {
        return
    }
    let attrKind = GetAttributeKind(attrName)
    let attrContext = GetLLVMValueContext(callBase)
    if (attrKind == 0u32 || attrContext.isNull()) {
        return
    }
    let attr = unsafe { LLVMCreateTypeAttribute(attrContext, attrKind, attrType) }
    if (IsLLVMFunction(callBase)) {
        unsafe { LLVMAddAttributeAtIndex(callBase, idx, attr) }
    } else {
        unsafe { LLVMAddCallSiteAttribute(callBase, idx, attr) }
    }
}

public func RemoveAttributeAtIndex(llvmValue: LLVMValueRef, idx: UInt32, attrName: String): Unit {
    if (llvmValue.isNull() || attrName.isEmpty()) {
        return
    }
    let attrKind = GetAttributeKind(attrName)
    if (attrKind != 0u32) {
        if (IsLLVMFunction(llvmValue)) {
            unsafe { LLVMRemoveEnumAttributeAtIndex(llvmValue, idx, attrKind) }
        } else {
            unsafe { LLVMRemoveCallSiteEnumAttribute(llvmValue, idx, attrKind) }
        }
    }
    try (attrCString = unsafe { LibC.mallocCString(attrName) }.asResource()) {
        if (IsLLVMFunction(llvmValue)) {
            unsafe { LLVMRemoveStringAttributeAtIndex(llvmValue, idx, attrCString.value, UInt32(attrName.size)) }
        } else {
            unsafe { LLVMRemoveCallSiteStringAttribute(llvmValue, idx, attrCString.value, UInt32(attrName.size)) }
        }
    }
}

// Record aggregate parameter layouts via type-bearing !cj.param.layouts metadata
// (!{i32 paramIdx, %StructTy undef, ...}). VArray storage is an LLVM array, not a struct.
func AddAggregateParamAttribute(fn: LLVMValueRef, paramIdx: UInt32, storage: LLVMTypeRef, size!: Int64 = 0,
    isCoreArray!: Bool = false): Unit {
    if (unsafe { LLVMGetTypeKind(storage) } != LLVM_STRUCT_TYPE_KIND ||
        unsafe { LLVMTypeIsSized(storage) } == 0 ||
        paramIdx >= unsafe { LLVMCountParams(fn) }) {
        return
    }
    let paramTy = unsafe { LLVMTypeOf(LLVMGetParam(fn, paramIdx)) }
    if (unsafe { LLVMGetTypeKind(paramTy) } != LLVM_POINTER_TYPE_KIND || unsafe { LLVMGetPointerAddressSpace(paramTy) } != 0) {
        return
    }
    SetCJParamLayout(fn, paramIdx, storage)
    if (isCoreArray && size > 0) {
        // The native value argument points to a full Array view even
        // when the array is empty. The promise covers the view's
        // storage only, independent of the backing array or its bounds.
        AddDereferenceableParamAttribute(fn, paramIdx, UInt64(size))
    }
}

func AddDereferenceableParamAttribute(fn: LLVMValueRef, paramIdx: UInt32, size: UInt64): Unit {
    let kind = GetAttributeKind("dereferenceable")
    if (kind != 0u32 && size != 0u64 && !HasAttributeAtIndex(fn, paramIdx + 1u32, "dereferenceable")) {
        let attr = unsafe { LLVMCreateEnumAttribute(GetLLVMValueContext(fn), kind, size) }
        unsafe { LLVMAddAttributeAtIndex(fn, paramIdx + 1u32, attr) }
    }
}

func AddDereferenceableOrNullParamAttribute(fn: LLVMValueRef, paramIdx: UInt32, size: UInt64): Unit {
    let kind = GetAttributeKind("dereferenceable_or_null")
    if (kind != 0u32 && size != 0u64 && !HasAttributeAtIndex(fn, paramIdx + 1u32, "dereferenceable") &&
        !HasAttributeAtIndex(fn, paramIdx + 1u32, "dereferenceable_or_null")) {
        let attr = unsafe { LLVMCreateEnumAttribute(GetLLVMValueContext(fn), kind, size) }
        unsafe { LLVMAddAttributeAtIndex(fn, paramIdx + 1u32, attr) }
    }
}

func AddAlignParamAttribute(fn: LLVMValueRef, paramIdx: UInt32, alignment: UInt64): Unit {
    let kind = GetAttributeKind("align")
    if (kind != 0u32 && alignment > 1u64 && !HasAttributeAtIndex(fn, paramIdx + 1u32, "align")) {
        let attr = unsafe { LLVMCreateEnumAttribute(GetLLVMValueContext(fn), kind, alignment) }
        unsafe { LLVMAddAttributeAtIndex(fn, paramIdx + 1u32, attr) }
    }
}

func AddDereferenceableRetAttribute(fn: LLVMValueRef, size: UInt64): Unit {
    let kind = GetAttributeKind("dereferenceable")
    if (kind != 0u32 && size != 0u64 && !HasAttributeAtIndex(fn, 0u32, "dereferenceable")) {
        let attr = unsafe { LLVMCreateEnumAttribute(GetLLVMValueContext(fn), kind, size) }
        unsafe { LLVMAddAttributeAtIndex(fn, 0u32, attr) }
    }
}

func AddAlignRetAttribute(fn: LLVMValueRef, alignment: UInt64): Unit {
    let kind = GetAttributeKind("align")
    if (kind != 0u32 && alignment > 1u64 && !HasAttributeAtIndex(fn, 0u32, "align")) {
        let attr = unsafe { LLVMCreateEnumAttribute(GetLLVMValueContext(fn), kind, alignment) }
        unsafe { LLVMAddAttributeAtIndex(fn, 0u32, attr) }
    }
}

public func AddParamAttr(callBase: LLVMValueRef, paramIdx: UInt32, attrName: String): Unit {
    AddAttributeAtIndex(callBase, paramIdx + 1u32, attrName)
}

// LLVM 21 represents non-capturing pointer arguments with the structured
// captures attribute. Keep this in one helper so call sites cannot silently
// fall back to the legacy nocapture spelling.
public func AddCapturesNoneAttribute(callBase: LLVMValueRef, paramIdx: UInt32): Unit {
    if (callBase.isNull()) { return }
    let idx = paramIdx + 1u32
    let kind = GetAttributeKind("captures")
    let context = GetLLVMValueContext(callBase)
    if (kind == 0u32 || context.isNull()) { return }
    if (IsLLVMFunction(callBase) && HasAttributeAtIndex(callBase, idx, "captures")) {
        RemoveAttributeAtIndex(callBase, idx, "nocapture")
        return
    }
    let attr = unsafe { LLVMCreateEnumAttribute(context, kind, 0u64) }
    if (IsLLVMFunction(callBase)) {
        unsafe { LLVMAddAttributeAtIndex(callBase, idx, attr) }
    } else {
        unsafe { LLVMAddCallSiteAttribute(callBase, idx, attr) }
    }
    RemoveAttributeAtIndex(callBase, idx, "nocapture")
}

// Values of the `memory` attribute. MemoryEffects stores two ModRef bits for each
// of its six locations (llvm/Support/ModRef.h). Ref is 1.
let MEMORY_NONE: UInt64 = 0
let MEMORY_READ: UInt64 = 0x555

// `memory` is an integer attribute. LLVM ignores a string attribute with the same
// name, and rejects `readnone` and `readonly` outside parameters.
func AddMemoryAttribute(value: LLVMValueRef, effects: UInt64): Unit {
    if (value.isNull()) { return }
    let kind = GetAttributeKind("memory")
    let context = GetLLVMValueContext(value)
    if (kind == 0u32 || context.isNull()) { return }
    let attr = unsafe { LLVMCreateEnumAttribute(context, kind, effects) }
    if (IsLLVMFunction(value)) {
        unsafe { LLVMAddAttributeAtIndex(value, UInt32.Max, attr) }
    } else {
        unsafe { LLVMAddCallSiteAttribute(value, UInt32.Max, attr) }
    }
}

public func AddRetAttr(callBase: LLVMValueRef, attrName: String): Unit {
    AddAttributeAtIndex(callBase, 0u32, attrName)
}

private func IsNoundefScalarType(ty: LLVMTypeRef): Bool {
    if (ty.isNull()) { return false }
    let kind = unsafe { LLVMGetTypeKind(ty) }
    if (kind == LLVM_INTEGER_TYPE_KIND) {
        let width = unsafe { LLVMGetIntTypeWidth(ty) }
        return width == 1u32 || width == 8u32 || width == 16u32 || width == 32u32 || width == 64u32
    }
    return kind == 2 || kind == 3
}

public func AddNoundefScalarAttributes(fn: LLVMValueRef, includeReturn!: Bool = true): Unit {
    if (fn.isNull() || HasAttributeAtIndex(fn, 1u32, "sret") ||
        unsafe { LLVMIsFunctionVarArg(LLVMGlobalGetValueType(fn)) } != 0) { return }
    let count = unsafe { LLVMCountParams(fn) }
    for (i in 0u32..count) {
        if (IsNoundefScalarType(unsafe { LLVMTypeOf(LLVMGetParam(fn, i)) })) {
            AddParamAttr(fn, i, "noundef")
        }
    }
    if (includeReturn && IsNoundefScalarType(unsafe { LLVMGetReturnType(LLVMGlobalGetValueType(fn)) })) {
        AddRetAttr(fn, "noundef")
    }
}

public func AddFnAttr(fn: LLVMValueRef, attrName: String, attrValue!: String = ""): Unit {
    if (attrValue.isEmpty()) {
        AddAttributeAtIndex(fn, UInt32.Max, attrName)
        return
    }
    AddStringAttributeAtIndex(fn, UInt32.Max, attrName, attrValue: attrValue)
}

public func AddFnStringAttr(fn: LLVMValueRef, attrName: String, attrValue!: String = ""): Unit {
    AddStringAttributeAtIndex(fn, UInt32.Max, attrName, attrValue: attrValue)
}

public func addAttribute(gv: LLVMValueRef, name: String, value!: String = ""): Unit {
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource(),
        valueCString = unsafe { LibC.mallocCString(value) }.asResource()) {
        unsafe {
            LLVMGlobalObjectAddStringAttribute(gv, nameCString.value, UInt32(name.toArray().size),
                valueCString.value, UInt32(value.toArray().size))
        }
    }
}

public func RemoveParamAttr(callBase: LLVMValueRef, paramIdx: UInt32, attrName: String): Unit {
    RemoveAttributeAtIndex(callBase, paramIdx + 1u32, attrName)
}

public func RemoveRetAttr(callBase: LLVMValueRef, attrName: String): Unit {
    RemoveAttributeAtIndex(callBase, 0u32, attrName)
}

public func RemoveFnAttr(fn: LLVMValueRef, attrName: String): Unit {
    RemoveAttributeAtIndex(fn, UInt32.Max, attrName)
}

public func AddSRetAttribute(value: LLVMValueRef, sretType: LLVMTypeRef): Unit {
    AddTypeAttributeAtIndex(value, 1u32, "sret", sretType)
    AddParamAttr(value, 0u32, "writable")
}

// Inlining can expose constant fields in a caller's result slot to scalar replacement.
// Give this shape the ordinary LLVM inline-hint budget when the module has one direct use.
func HintSingleUseStructReturns(module: LLVMModuleRef): Unit {
    var fn = unsafe { LLVMGetFirstFunction(module) }
    while (!fn.isNull()) {
        HintSingleUseStructReturn(fn)
        fn = unsafe { LLVMGetNextFunction(fn) }
    }
}

private func HintSingleUseStructReturn(fn: LLVMValueRef): Unit {
    let count = unsafe { LLVMCountParams(fn) }
    if (count < 2 || unsafe { LLVMIsDeclaration(fn) } != 0) { return }
    let useRef = unsafe { LLVMGetFirstUse(fn) }
    if (useRef.isNull() || !unsafe { LLVMGetNextUse(useRef) }.isNull()) { return }
    let call = unsafe { LLVMGetUser(useRef) }
    if (unsafe { LLVMIsACallInst(call) }.isNull() ||
        unsafe { LLVMGetCalledValue(call) }.toUIntNative() != fn.toUIntNative() ||
        unsafe { LLVMGetNumArgOperands(call) } != count ||
        unsafe { LLVMGetBasicBlockParent(LLVMGetInstructionParent(call)) }.toUIntNative() == fn.toUIntNative() ||
        unsafe { LLVMIsAAllocaInst(LLVMGetOperand(call, 0u32)) }.isNull()) { return }
    let result = GetTypeAttributeValueAtIndex(fn, 1u32, "sret") ?? return ()
    if (unsafe { LLVMGetTypeKind(result) } != LLVM_STRUCT_TYPE_KIND ||
        unsafe { LLVMCountStructElementTypes(result) } < 2 || HasAttributeAtIndex(fn, UInt32.Max, "noinline")) { return }
    for (i in 1u32..count) {
        if (unsafe { LLVMSelfhostIsConstantInt(LLVMGetOperand(call, i)) } != 0) {
            AddFnAttr(fn, "inlinehint")
            return
        }
    }
}

public func AddByValAttribute(value: LLVMValueRef, byValType: LLVMTypeRef, align!: UInt64 = 0u64): Unit {
    AddByValAttribute(value, 0u32, byValType, align: align)
}

public func AddByValAttribute(value: LLVMValueRef, paramIdx: UInt32, byValType: LLVMTypeRef,
    align!: UInt64 = 0u64): Unit {
    if (value.isNull() || byValType.isNull()) {
        return
    }
    let idx = paramIdx + 1u32
    if (IsLLVMFunction(value) && HasAttributeAtIndex(value, idx, "byval")) {
        return
    }
    let attrKind = GetAttributeKind("byval")
    let attrContext = GetLLVMValueContext(value)
    if (attrKind == 0u32 || attrContext.isNull()) {
        return
    }
    let attr = unsafe { LLVMCreateTypeAttribute(attrContext, attrKind, byValType) }
    if (IsLLVMFunction(value)) {
        unsafe { LLVMAddAttributeAtIndex(value, idx, attr) }
    } else {
        unsafe { LLVMAddCallSiteAttribute(value, idx, attr) }
    }
    // With no explicit alignment LLVM uses the target ABI for the byval copy.
    if (align == 0u64) { return }
    let alignKind = GetAttributeKind("align")
    if (alignKind == 0u32) {
        return
    }
    let alignAttr = unsafe { LLVMCreateEnumAttribute(attrContext, alignKind, align) }
    if (IsLLVMFunction(value)) {
        unsafe { LLVMAddAttributeAtIndex(value, idx, alignAttr) }
    } else {
        unsafe { LLVMAddCallSiteAttribute(value, idx, alignAttr) }
    }
}

public func AddNoAliasAttribute(value: LLVMValueRef): Unit {
    AddAttributeAtIndex(value, 1u32, "noalias")
}

public func SetZExtAttrForCFunc(callBase: LLVMValueRef, functionType: LLVMTypeRef): Unit {
    if (callBase.isNull() || functionType.isNull()) {
        return
    }
    if (IsLLVMInt1Type(unsafe { LLVMGetReturnType(functionType) })) {
        AddRetAttr(callBase, LLVM_ZEROEXT_ATTR)
    }
    let paramCount = unsafe { LLVMCountParamTypes(functionType) }
    if (paramCount == 0u32) {
        return
    }
    try (paramTypes = LibC.malloc<LLVMTypeRef>(count: Int64(paramCount)).asResource()) {
        unsafe { LLVMGetParamTypes(functionType, paramTypes.value) }
        var idx: UInt32 = 0u32
        while (idx < paramCount) {
            let paramType = unsafe { (paramTypes.value + Int64(idx)).read() }
            if (IsLLVMInt1Type(paramType)) {
                AddParamAttr(callBase, idx, LLVM_ZEROEXT_ATTR)
            }
            idx++
        }
    }
}

public func ShouldReturnVoid(fn: ArenaFunction): Bool {
    if (ArenaConstructorReturnsReceiver(fn)) {
        return false
    }
    let kind = fn.GetFuncKind()
    return kind == FuncKind.CLASS_CONSTRUCTOR || kind == FuncKind.PRIMAL_CLASS_CONSTRUCTOR ||
        kind == FuncKind.STRUCT_CONSTRUCTOR || kind == FuncKind.PRIMAL_STRUCT_CONSTRUCTOR ||
        kind == FuncKind.GLOBALVAR_INIT || kind == FuncKind.FINALIZER
}

// CGFunction and the target C ABI attach the typed sret attribute when
// constructing the declaration. Complete its parameter attributes for emission.
public func SetSRetNoAlias(llvmFunc: LLVMValueRef): Unit {
    if (HasAttributeAtIndex(llvmFunc, 1u32, "sret")) {
        AddNoAliasAttribute(llvmFunc)
    }
}
