package cjcj::codegen

@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
private func TxSized(t: LLType): Bool {
    if (t.isOpaque || t.kind == TK_VOID || t.kind == TK_FUNC || t.kind == TK_LABEL || t.kind == TK_METADATA) {
        return false
    }
    for (e in t.elems) {
        if (!TxSized(e)) {
            return false
        }
    }
    return if (let Some(e) <- t.elem) { TxSized(e) } else { true }
}

@When[os == "JS"]
unsafe func LLVMVoidTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Void())
}

@When[os == "JS"]
unsafe func LLVMInt1TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(1))
}

@When[os == "JS"]
unsafe func LLVMInt8TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(8))
}

@When[os == "JS"]
unsafe func LLVMInt16TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(16))
}

@When[os == "JS"]
unsafe func LLVMInt32TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(32))
}

@When[os == "JS"]
unsafe func LLVMInt64TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(64))
}

@When[os == "JS"]
unsafe func LLVMIntTypeInContext(context: LLVMContextRef, numBits: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(numBits))
}

@When[os == "JS"]
unsafe func LLVMHalfTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Simple(TK_HALF, "half"))
}

@When[os == "JS"]
unsafe func LLVMFloatTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Simple(TK_FLOAT, "float"))
}

@When[os == "JS"]
unsafe func LLVMDoubleTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Simple(TK_DOUBLE, "double"))
}

@When[os == "JS"]
unsafe func LLVMX86FP80TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    throw UnsupportedException("lltext: LLVMX86FP80TypeInContext is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMFP128TypeInContext(context: LLVMContextRef): LLVMTypeRef {
    throw UnsupportedException("lltext: LLVMFP128TypeInContext is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMTokenTypeInContext(context: LLVMContextRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Simple(TK_TOKEN, "token"))
}

@When[os == "JS"]
unsafe func LLVMPointerType(elementType: LLVMTypeRef, addressSpace: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(elementType).ctx.Ptr(addressSpace))
}

@When[os == "JS"]
unsafe func LLVMArrayType(elementType: LLVMTypeRef, elementCount: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(elementType).ctx.ArrayOf(TxT(elementType), UInt64(elementCount)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostArrayType64(elementType: LLVMTypeRef, elementCount: UInt64): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(elementType).ctx.ArrayOf(TxT(elementType), elementCount))
}

@When[os == "JS"]
unsafe func LLVMVectorType(elementType: LLVMTypeRef, elementCount: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(elementType).ctx.VectorOf(TxT(elementType), UInt64(elementCount)))
}

@When[os == "JS"]
unsafe func LLVMStructTypeInContext(context: LLVMContextRef, elementTypes: CPointer<LLVMTypeRef>, elementCount: UInt32,
    packed: Int32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).StructOf(TxTs(elementTypes, elementCount), packed != 0))
}

@When[os == "JS"]
unsafe func LLVMGetTypeByName2(context: LLVMContextRef, name: CString): LLVMTypeRef {
    return TxOptionalHandle(TxC0(context).namedStructs.get(TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMStructCreateNamed(context: LLVMContextRef, name: CString): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).NamedStruct(TxS(name)))
}

@When[os == "JS"]
unsafe func LLVMGetStructName(structTy: LLVMTypeRef): CString {
    return if (TxT(structTy).name.isEmpty()) { TxNull() } else { TxC(TxT(structTy).name) }
}

@When[os == "JS"]
unsafe func LLVMSelfhostSetStructBodyForCJ(structTy: LLVMTypeRef, elementTypes: CPointer<LLVMTypeRef>,
    elementCount: UInt32, packed: Int32): Unit {
    let t = TxT(structTy)
    if (!t.isOpaque && t.packed != (packed != 0)) { throw IllegalStateException("struct packing mismatch: " + t.text) }
    t.elems = TxTs(elementTypes, elementCount)
    t.packed = packed != 0
    t.isOpaque = false
    ()
}

@When[os == "JS"]
unsafe func LLVMIsPackedStruct(structTy: LLVMTypeRef): Int32 {
    return TxBool(TxT(structTy).packed)
}

@When[os == "JS"]
unsafe func LLVMIsLiteralStruct(structTy: LLVMTypeRef): Int32 {
    return TxBool(TxT(structTy).name.isEmpty())
}

@When[os == "JS"]
unsafe func LLVMIsOpaqueStruct(structTy: LLVMTypeRef): Int32 {
    return TxBool(TxT(structTy).isOpaque)
}

@When[os == "JS"]
unsafe func LLVMTypeIsSized(ty: LLVMTypeRef): Int32 {
    return TxBool(TxSized(TxT(ty)))
}

@When[os == "JS"]
unsafe func LLVMFunctionType(returnType: LLVMTypeRef, paramTypes: CPointer<LLVMTypeRef>, paramCount: UInt32,
    isVarArg: Int32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(returnType).ctx.FuncOf(TxT(returnType), TxTs(paramTypes, paramCount), isVarArg != 0))
}

@When[os == "JS"]
unsafe func LLVMGetTypeKind(valueType: LLVMTypeRef): Int32 {
    return TxT(valueType).kind
}

@When[os == "JS"]
unsafe func LLVMCountStructElementTypes(structTy: LLVMTypeRef): UInt32 {
    return UInt32(TxT(structTy).elems.size)
}

@When[os == "JS"]
unsafe func LLVMStructGetTypeAtIndex(structTy: LLVMTypeRef, index: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxT(structTy).elems[Int64(index)])
}

@When[os == "JS"]
unsafe func LLVMGetStructElementTypes(structTy: LLVMTypeRef, dest: CPointer<LLVMTypeRef>): Unit {
    for (i in 0..TxT(structTy).elems.size) { (dest + i).write(TxH<LLVMOpaqueType>(TxT(structTy).elems[i])) }
    ()
}

@When[os == "JS"]
unsafe func LLVMGetArrayLength(arrayTy: LLVMTypeRef): UInt32 {
    return UInt32(TxT(arrayTy).count)
}

@When[os == "JS"]
unsafe func LLVMGetAllocatedType(alloca: LLVMValueRef): LLVMTypeRef {
    return TxOptionalHandle(TxV(alloca).srcTy)
}

@When[os == "JS"]
unsafe func LLVMGetGEPSourceElementType(gep: LLVMValueRef): LLVMTypeRef {
    return TxOptionalHandle(TxV(gep).srcTy)
}

@When[os == "JS"]
unsafe func LLVMPointerTypeIsOpaque(ty: LLVMTypeRef): Int32 {
    throw UnsupportedException("lltext: LLVMPointerTypeIsOpaque is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetElementType(valueType: LLVMTypeRef): LLVMTypeRef {
    return TxOptionalHandle(TxT(valueType).elem)
}

@When[os == "JS"]
unsafe func LLVMGetReturnType(functionType: LLVMTypeRef): LLVMTypeRef {
    return TxOptionalHandle(TxT(functionType).elem)
}

@When[os == "JS"]
unsafe func LLVMIsFunctionVarArg(functionType: LLVMTypeRef): Int32 {
    return TxBool(TxT(functionType).vararg)
}

@When[os == "JS"]
unsafe func LLVMCountParamTypes(functionType: LLVMTypeRef): UInt32 {
    return UInt32(TxT(functionType).elems.size)
}

@When[os == "JS"]
unsafe func LLVMGetParamTypes(functionType: LLVMTypeRef, dest: CPointer<LLVMTypeRef>): Unit {
    for (i in 0..TxT(functionType).elems.size) { (dest + i).write(TxH<LLVMOpaqueType>(TxT(functionType).elems[i])) }
    ()
}

@When[os == "JS"]
unsafe func LLVMSelfhostGetPrimitiveSizeInBits(ty: LLVMTypeRef): UInt64 {
    let t = TxT(ty)
    return if (t.kind == TK_PTR || t.IsAggregate()) { 0u64 } else { LLLayout("").SizeBits(t) }
}

@When[os == "JS"]
unsafe func LLVMTypeOf(value: LLVMValueRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxV(value).ty)
}

@When[os == "JS"]
unsafe func LLVMGetTypeContext(ty: LLVMTypeRef): LLVMContextRef {
    return TxH<LLVMOpaqueContext>(TxT(ty).ctx)
}

@When[os == "JS"]
unsafe func LLVMGetValueContext(value: LLVMValueRef): LLVMContextRef {
    throw UnsupportedException("lltext: LLVMGetValueContext is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetIntTypeWidth(integerTy: LLVMTypeRef): UInt32 {
    return TxT(integerTy).bits
}

@When[os == "JS"]
unsafe func LLVMGetPointerAddressSpace(pointerType: LLVMTypeRef): UInt32 {
    return TxT(pointerType).bits
}

@When[os == "JS"]
unsafe func LLVMGetDefaultTargetTriple(): CString {
    return LibC.mallocCString("wasm32-unknown-unknown")
}

@When[os == "JS"]
unsafe func LLVMGetModuleDataLayout(module: LLVMModuleRef): LLVMTargetDataRef {
    return TxH<LLVMOpaqueTargetData>(TxM(module).layout)
}

@When[os == "JS"]
unsafe func LLVMCreateTargetData(stringRep: CString): LLVMTargetDataRef {
    return TxH<LLVMOpaqueTargetData>(LLLayout(TxS(stringRep)))
}

@When[os == "JS"]
unsafe func LLVMDisposeTargetData(targetData: LLVMTargetDataRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMCopyStringRepOfTargetData(targetData: LLVMTargetDataRef): CString {
    return LibC.mallocCString(TxTd(targetData).text)
}

@When[os == "JS"]
unsafe func LLVMPointerSize(targetData: LLVMTargetDataRef): UInt32 {
    return UInt32(TxTd(targetData).PtrSize(0))
}

@When[os == "JS"]
unsafe func LLVMPointerSizeForAS(targetData: LLVMTargetDataRef, addressSpace: UInt32): UInt32 {
    return UInt32(TxTd(targetData).PtrSize(addressSpace))
}

@When[os == "JS"]
unsafe func LLVMIntPtrTypeInContext(context: LLVMContextRef, targetData: LLVMTargetDataRef): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(UInt32(TxTd(targetData).PtrSize(0) * 8)))
}

@When[os == "JS"]
unsafe func LLVMIntPtrTypeForASInContext(context: LLVMContextRef, targetData: LLVMTargetDataRef,
    addressSpace: UInt32): LLVMTypeRef {
    return TxH<LLVMOpaqueType>(TxC0(context).Int(UInt32(TxTd(targetData).PtrSize(addressSpace) * 8)))
}

@When[os == "JS"]
unsafe func LLVMSizeOfTypeInBits(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt64 {
    return TxTd(targetData).SizeBits(TxT(valueType))
}

@When[os == "JS"]
unsafe func LLVMStoreSizeOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt64 {
    return TxTd(targetData).StoreSize(TxT(valueType))
}

@When[os == "JS"]
unsafe func LLVMABISizeOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt64 {
    return TxTd(targetData).AllocSize(TxT(valueType))
}

@When[os == "JS"]
unsafe func LLVMABIAlignmentOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt32 {
    return UInt32(TxTd(targetData).Align(TxT(valueType)))
}

@When[os == "JS"]
unsafe func LLVMCallFrameAlignmentOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt32 {
    return UInt32(TxTd(targetData).Align(TxT(valueType)))
}

@When[os == "JS"]
unsafe func LLVMPreferredAlignmentOfType(targetData: LLVMTargetDataRef, valueType: LLVMTypeRef): UInt32 {
    return UInt32(TxTd(targetData).PrefAlign(TxT(valueType)))
}

@When[os == "JS"]
unsafe func LLVMPreferredAlignmentOfGlobal(targetData: LLVMTargetDataRef, globalVar: LLVMValueRef): UInt32 {
    return UInt32(TxTd(targetData).PrefAlign(TxG(globalVar).valueTy))
}

@When[os == "JS"]
unsafe func LLVMElementAtOffset(targetData: LLVMTargetDataRef, structTy: LLVMTypeRef, offset: UInt64): UInt32 {
    return UInt32(TxTd(targetData).ElementAt(TxT(structTy), offset))
}

@When[os == "JS"]
unsafe func LLVMOffsetOfElement(targetData: LLVMTargetDataRef, structTy: LLVMTypeRef, element: UInt32): UInt64 {
    return TxTd(targetData).StructLayout(TxT(structTy))[0][Int64(element)]
}
