package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
private func TxSret(attrs: LLAttrs): ?LLAttr {
    if (let Some(attr) <- attrs.Find(1, "sret", false)) { return attr }
    return attrs.Find(2, "sret", false)
}

@When[os == "JS"]
unsafe func LLVMSelfhostCallBaseHasStructRetAttr(callBase: LLVMValueRef): Int32 {
    return TxBool(TxSret(TxAt(callBase)).isSome())
}

@When[os == "JS"]
unsafe func LLVMSelfhostFunctionHasStructRetAttr(fn: LLVMValueRef): Int32 {
    return TxBool(TxSret(TxAt(fn)).isSome())
}

@When[os == "JS"]
unsafe func LLVMSelfhostCallBaseGetStructRetAttr(callBase: LLVMValueRef): LLVMAttributeRef {
    return TxOptionalHandle(TxSret(TxAt(callBase)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostCallBaseAddAttributeAtIndex(callBase: LLVMValueRef, index: UInt32,
    attr: LLVMAttributeRef): Unit {
    TxAt(callBase).Add(index, TxAt0(attr))
    ()
}

@When[os == "JS"]
unsafe func LLVMGetEnumAttributeKindForName(name: CString, len: UIntNative): UInt32 {
    return LLNames.AttrId(TxN(name, len))
}

@When[os == "JS"]
unsafe func LLVMCreateEnumAttribute(context: LLVMContextRef, kindID: UInt32, value: UInt64): LLVMAttributeRef {
    return TxH<LLVMOpaqueAttribute>(TxC0(context).EnumAttr(kindID, value, None))
}

@When[os == "JS"]
unsafe func LLVMCreateTypeAttribute(context: LLVMContextRef, kindID: UInt32, attrType: LLVMTypeRef): LLVMAttributeRef {
    return TxH<LLVMOpaqueAttribute>(TxC0(context).EnumAttr(kindID, 0, Some(TxT(attrType))))
}

@When[os == "JS"]
unsafe func LLVMCreateStringAttribute(context: LLVMContextRef, key: CString, keyLen: UInt32, attrValue: CString,
    attrValueLen: UInt32): LLVMAttributeRef {
    return TxH<LLVMOpaqueAttribute>(TxC0(context).StringAttr(TxN(key, UIntNative(keyLen)),
        TxN(attrValue, UIntNative(attrValueLen))))
}

@When[os == "JS"]
unsafe func LLVMGetEnumAttributeKind(attr: LLVMAttributeRef): UInt32 {
    throw UnsupportedException("lltext: LLVMGetEnumAttributeKind is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetEnumAttributeValue(attr: LLVMAttributeRef): UInt64 {
    return TxAt0(attr).intValue
}

@When[os == "JS"]
unsafe func LLVMGetTypeAttributeValue(attr: LLVMAttributeRef): LLVMTypeRef {
    return TxOptionalHandle(TxAt0(attr).typeValue)
}

@When[os == "JS"]
unsafe func LLVMGetStringAttributeKind(attr: LLVMAttributeRef, len: CPointer<UInt32>): CString {
    len.write(UInt32(TxAt0(attr).key.size))
    return TxC(TxAt0(attr).key)
}

@When[os == "JS"]
unsafe func LLVMGetStringAttributeValue(attr: LLVMAttributeRef, len: CPointer<UInt32>): CString {
    len.write(UInt32(TxAt0(attr).strValue.size))
    return TxC(TxAt0(attr).strValue)
}

@When[os == "JS"]
unsafe func LLVMIsEnumAttribute(attr: LLVMAttributeRef): Int32 {
    throw UnsupportedException("lltext: LLVMIsEnumAttribute is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMIsStringAttribute(attr: LLVMAttributeRef): Int32 {
    return TxBool(TxAt0(attr).isString)
}

@When[os == "JS"]
unsafe func LLVMIsTypeAttribute(attr: LLVMAttributeRef): Int32 {
    return TxBool(TxAt0(attr).typeValue.isSome())
}

@When[os == "JS"]
unsafe func LLVMAddAttributeAtIndex(fn: LLVMValueRef, index: UInt32, attr: LLVMAttributeRef): Unit {
    TxAt(fn).Add(index, TxAt0(attr))
    ()
}

@When[os == "JS"]
unsafe func LLVMAddCallSiteAttribute(callSite: LLVMValueRef, index: UInt32, attr: LLVMAttributeRef): Unit {
    TxAt(callSite).Add(index, TxAt0(attr))
    ()
}

@When[os == "JS"]
unsafe func LLVMGetAttributeCountAtIndex(fn: LLVMValueRef, index: UInt32): UInt32 {
    throw UnsupportedException("lltext: LLVMGetAttributeCountAtIndex is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetAttributesAtIndex(fn: LLVMValueRef, index: UInt32, attrs: CPointer<LLVMAttributeRef>): Unit {
    throw UnsupportedException("lltext: LLVMGetAttributesAtIndex is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetEnumAttributeAtIndex(fn: LLVMValueRef, index: UInt32, kindID: UInt32): LLVMAttributeRef {
    let name = LLNames.TryName(kindID) ?? return LLVMAttributeRef()
    return TxOptionalHandle(TxAt(fn).Find(index, name, false))
}

@When[os == "JS"]
unsafe func LLVMGetStringAttributeAtIndex(fn: LLVMValueRef, index: UInt32, key: CString,
    keyLen: UInt32): LLVMAttributeRef {
    return TxOptionalHandle(TxAt(fn).Find(index, TxN(key, UIntNative(keyLen)), true))
}

@When[os == "JS"]
unsafe func LLVMRemoveEnumAttributeAtIndex(fn: LLVMValueRef, index: UInt32, kindID: UInt32): Unit {
    if (let Some(name) <- LLNames.TryName(kindID)) {
        TxAt(fn).Remove(index, name, false)
    }
    ()
}

@When[os == "JS"]
unsafe func LLVMRemoveStringAttributeAtIndex(fn: LLVMValueRef, index: UInt32, key: CString, keyLen: UInt32): Unit {
    TxAt(fn).Remove(index, TxN(key, UIntNative(keyLen)), true)
    ()
}

@When[os == "JS"]
unsafe func LLVMRemoveCallSiteEnumAttribute(callSite: LLVMValueRef, index: UInt32, kindID: UInt32): Unit {
    if (let Some(name) <- LLNames.TryName(kindID)) {
        TxAt(callSite).Remove(index, name, false)
    }
    ()
}

@When[os == "JS"]
unsafe func LLVMRemoveCallSiteStringAttribute(callSite: LLVMValueRef, index: UInt32, key: CString,
    keyLen: UInt32): Unit {
    TxAt(callSite).Remove(index, TxN(key, UIntNative(keyLen)), true)
    ()
}

@When[os == "JS"]
unsafe func LLVMGetCallSiteAttributeCount(call: LLVMValueRef, idx: UInt32): UInt32 {
    return UInt32(TxAt(call).At(idx).size)
}

@When[os == "JS"]
unsafe func LLVMGetCallSiteAttributes(call: LLVMValueRef, idx: UInt32, attrs: CPointer<LLVMAttributeRef>): Unit {
    let a = TxAt(call).At(idx)
    for (i in 0..a.size) { (attrs + i).write(TxH<LLVMOpaqueAttribute>(a[i])) }
    ()
}
