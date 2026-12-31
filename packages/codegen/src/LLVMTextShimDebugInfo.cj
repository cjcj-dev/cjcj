package cjcj::codegen

@When[os == "JS"]
import std.collection.ArrayList
@When[os == "JS"]
import cjcj::lltext.*

@When[os == "JS"]
private func TxQ(text: String): String {
    return "\"" + LLPrinter.Escape(text.toArray()) + "\""
}

@When[os == "JS"]
private func TxStringField(key: String, text: String): LLField {
    let f = LLField(key)
    f.raw = text
    f.text = if (text.isEmpty()) { "" } else { TxQ(text) }
    return f
}

@When[os == "JS"]
private func TxNumberField(key: String, value: UInt64): LLField {
    let f = LLField(key)
    f.num = value
    f.text = if (value == 0 && key != "line") { "" } else { value.toString() }
    return f
}

@When[os == "JS"]
private func TxBoolField(key: String, value: Bool): LLField {
    let f = LLField(key)
    f.text = if (value) { "true" } else if (key == "splitDebugInlining") { "false" } else { "" }
    return f
}

@When[os == "JS"]
private func TxMetadataField(key: String, node: ?LLMD): LLField {
    let f = LLField(key)
    f.md = node
    return f
}

@When[os == "JS"]
private func TxNullableField(key: String, node: ?LLMD): LLField {
    let f = TxMetadataField(key, node)
    f.text = "null"
    return f
}

// Fields at their default value are left out, as LLVM's own writer does.
@When[os == "JS"]
private func TxDebugFields(fields: Array<LLField>): Array<LLField> {
    let kept = ArrayList<LLField>()
    for (f in fields) {
        if (let None <- f.md && f.text.isEmpty()) {
            if (f.key != "filename" && f.key != "directory") { continue }
            f.text = "\"\""
        }
        kept.add(f)
    }
    return kept.toArray()
}

@When[os == "JS"]
private func TxDI(b: LLDIBuilder, tag: String, isDistinct: Bool, fields: Array<LLField>): LLMD {
    return b.mod.ctx.DINode(tag, isDistinct, TxDebugFields(fields))
}

@When[os == "JS"]
private func TxSubprogramFlags(isLocal: Int32, isDefinition: Int32, isOptimized: Int32): UInt32 {
    return (if (isLocal != 0) { 4u32 } else { 0u32 }) | (if (isDefinition != 0) { 8u32 } else { 0u32 }) |
        (if (isOptimized != 0) { 16u32 } else { 0u32 })
}

@When[os == "JS"]
private func TxSubprogram(b: LLDIBuilder, scope: ?LLMD, name: String, linkageName: String, file: ?LLMD, line: UInt32,
    ty: ?LLMD, scopeLine: UInt32, flags: UInt32, spFlags: UInt32, declaration: ?LLMD): LLMD {
    let isDefinition = (spFlags & 8) != 0
    return TxDI(b, "DISubprogram", isDefinition, [
        TxStringField("name", name),
        TxStringField("linkageName", linkageName),
        TxMetadataField("scope", scope),
        TxMetadataField("file", file),
        TxNumberField("line", UInt64(line)),
        TxMetadataField("type", ty),
        TxNumberField("scopeLine", UInt64(scopeLine)),
        TxNumberField("flags", UInt64(flags)),
        TxNumberField("spFlags", UInt64(spFlags)),
        TxMetadataField("unit", if (isDefinition) { b.unit } else { None }),
        TxMetadataField("declaration", declaration)
    ])
}

@When[os == "JS"]
private func TxNum(m: ?LLMD, key: String): UInt64 {
    return m?.Field(key)?.num ?? 0
}

@When[os == "JS"]
private func TxSub(m: ?LLMD, key: String): ?LLMD {
    let node = m ?? return None
    let f = node.Field(key) ?? return None
    return f.md
}

@When[os == "JS"]
unsafe func LLVMDebugMetadataVersion(): UInt32 {
    return 3u32
}

@When[os == "JS"]
unsafe func LLVMCreateDIBuilder(module: LLVMModuleRef): LLVMDIBuilderRef {
    return TxH<LLVMOpaqueDIBuilder>(LLDIBuilder(TxM(module)))
}

@When[os == "JS"]
unsafe func LLVMDisposeDIBuilder(builder: LLVMDIBuilderRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMDIBuilderFinalize(builder: LLVMDIBuilderRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMDIBuilderFinalizeSubprogram(builder: LLVMDIBuilderRef, subprogram: LLVMMetadataRef): Unit {
    ()
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateFile(builder: LLVMDIBuilderRef, filename: CString, filenameLen: UIntNative,
    directory: CString, directoryLen: UIntNative): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxDI(TxDb(builder), "DIFile", false, [
        TxStringField("filename", TxN(filename, filenameLen)),
        TxStringField("directory", TxN(directory, directoryLen))
    ]))
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateCompileUnit(builder: LLVMDIBuilderRef, language: Int32, fileRef: LLVMMetadataRef,
    producer: CString, producerLen: UIntNative, isOptimized: Int32, flags: CString, flagsLen: UIntNative,
    runtimeVersion: UInt32, splitName: CString, splitNameLen: UIntNative, emissionKind: Int32, dwoId: UInt32,
    splitDebugInlining: Int32, debugInfoForProfiling: Int32, sysRoot: CString, sysRootLen: UIntNative, sdk: CString,
    sdkLen: UIntNative): LLVMMetadataRef {
    let b = TxDb(builder)
    let cu = TxDI(b, "DICompileUnit", true, [
        TxNumberField("language", UInt64(language) + 1),
        TxMetadataField("file", TxD(fileRef)),
        TxStringField("producer", TxN(producer, producerLen)),
        TxBoolField("isOptimized", isOptimized != 0),
        TxStringField("flags", TxN(flags, flagsLen)),
        TxNumberField("runtimeVersion", UInt64(runtimeVersion)),
        TxNumberField("emissionKind", UInt64(emissionKind)),
        TxBoolField("splitDebugInlining", splitDebugInlining != 0)
    ])
    b.unit = Some(cu)
    b.mod.NamedMD("llvm.dbg.cu", true).getOrThrow().ops.add(cu)
    return TxH<LLVMOpaqueMetadata>(cu)
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateNameSpace(builder: LLVMDIBuilderRef, parentScope: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, exportSymbols: Int32): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxDI(TxDb(builder), "DINamespace", false, [
        TxStringField("name", TxN(name, nameLen)),
        TxNullableField("scope", TxD(parentScope)),
        TxBoolField("exportSymbols", exportSymbols != 0)
    ]))
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateDebugLocation(context: LLVMContextRef, line: UInt32, column: UInt32,
    scope: LLVMMetadataRef, inlinedAt: LLVMMetadataRef): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxC0(context).DINode("DILocation", false, TxDebugFields([
        TxNumberField("line", UInt64(line)),
        TxNumberField("column", UInt64(column)),
        TxMetadataField("scope", TxD(scope)),
        TxMetadataField("inlinedAt", TxD(inlinedAt))
    ])))
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateExpression(builder: LLVMDIBuilderRef, addr: CPointer<UInt64>,
    length: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateExpression is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderInsertDeclareAtEnd(builder: LLVMDIBuilderRef, storage: LLVMValueRef,
    varInfo: LLVMMetadataRef, expr: LLVMMetadataRef, debugLoc: LLVMMetadataRef,
    block: LLVMBasicBlockRef): LLVMValueRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderInsertDeclareAtEnd is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateAutoVariable(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef, alwaysPreserve: Int32,
    flags: UInt32, alignInBits: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateAutoVariable is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateParameterVariable(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, argNo: UInt32, file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef,
    alwaysPreserve: Int32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateParameterVariable is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderGetOrCreateTypeArray(builder: LLVMDIBuilderRef, data: CPointer<LLVMMetadataRef>,
    numElements: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderGetOrCreateTypeArray is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateLexicalBlock(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, file: LLVMMetadataRef,
    line: UInt32, column: UInt32): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxDI(TxDb(builder), "DILexicalBlock", true, [
        TxMetadataField("scope", TxD(scope)),
        TxMetadataField("file", TxD(file)),
        TxNumberField("line", UInt64(line)),
        TxNumberField("column", UInt64(column))
    ]))
}

@When[os == "JS"]
unsafe func LLVMDIScopeGetFile(scope: LLVMMetadataRef): LLVMMetadataRef {
    return TxOptionalHandle(TxSub(TxD(scope), "file"))
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateSubroutineType(builder: LLVMDIBuilderRef, file: LLVMMetadataRef,
    parameterTypes: CPointer<LLVMMetadataRef>, numParameterTypes: UInt32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateSubroutineType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateFunction(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32,
    ty: LLVMMetadataRef, isLocalToUnit: Int32, isDefinition: Int32, scopeLine: UInt32, flags: UInt32,
    isOptimized: Int32): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxSubprogram(TxDb(builder), TxD(scope), TxN(name, nameLen),
        TxN(linkageName, linkageNameLen), TxD(file), lineNo, TxD(ty), scopeLine, flags,
        TxSubprogramFlags(isLocalToUnit, isDefinition, isOptimized), None))
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateGlobalVariableExpression(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef,
    name: CString, nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef,
    lineNo: UInt32, ty: LLVMMetadataRef, localToUnit: Int32, expression: LLVMMetadataRef, declaration: LLVMMetadataRef,
    alignInBits: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateGlobalVariableExpression is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateBasicType(builder: LLVMDIBuilderRef, name: CString, nameLen: UIntNative,
    sizeInBits: UInt64, encoding: UInt32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateBasicType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateQualifiedType(builder: LLVMDIBuilderRef, tag: UInt32,
    fromTy: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateQualifiedType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateTypedef(builder: LLVMDIBuilderRef, ty: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, scope: LLVMMetadataRef,
    alignInBits: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateTypedef is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateStructType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32,
    derivedFrom: LLVMMetadataRef, elements: CPointer<LLVMMetadataRef>, numElements: UInt32, runtimeLang: UInt32,
    vtableHolder: LLVMMetadataRef, uniqueId: CString, uniqueIdLen: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateStructType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateReplaceableCompositeType(builder: LLVMDIBuilderRef, tag: UInt32, name: CString,
    nameLen: UIntNative, scope: LLVMMetadataRef, file: LLVMMetadataRef, lineNo: UInt32, runtimeLang: UInt32,
    sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32, uniqueId: CString,
    uniqueIdLen: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateReplaceableCompositeType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderGetOrCreateSubrange(builder: LLVMDIBuilderRef, lowerBound: Int64,
    count: Int64): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderGetOrCreateSubrange is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderGetOrCreateArray(builder: LLVMDIBuilderRef, data: CPointer<LLVMMetadataRef>,
    numElements: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderGetOrCreateArray is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateInheritance(builder: LLVMDIBuilderRef, ty: LLVMMetadataRef, baseTy: LLVMMetadataRef,
    baseOffset: UInt64, vbPtrOffset: UInt32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateInheritance is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateEnumerator(builder: LLVMDIBuilderRef, name: CString, nameLen: UIntNative, value: Int64,
    isUnsigned: Int32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateEnumerator is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateEnumerationType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32,
    elements: CPointer<LLVMMetadataRef>, numElements: UInt32, classTy: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateEnumerationType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDITypeGetSizeInBits(diType: LLVMMetadataRef): UInt64 {
    throw UnsupportedException("lltext: LLVMDITypeGetSizeInBits is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDITypeGetAlignInBits(diType: LLVMMetadataRef): UInt32 {
    throw UnsupportedException("lltext: LLVMDITypeGetAlignInBits is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreatePointerType(builder: LLVMDIBuilderRef, pointeeTy: LLVMMetadataRef, sizeInBits: UInt64,
    alignInBits: UInt32, addressSpace: UInt32, name: CString, nameLen: UIntNative): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreatePointerType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateMemberPointerType(builder: LLVMDIBuilderRef, pointeeType: LLVMMetadataRef,
    classType: LLVMMetadataRef, sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateMemberPointerType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateNullPtrType(builder: LLVMDIBuilderRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateNullPtrType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMDIBuilderCreateMemberType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32,
    offsetInBits: UInt64, flags: UInt32, ty: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMDIBuilderCreateMemberType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMGetSubprogram(function: LLVMValueRef): LLVMMetadataRef {
    return TxOptionalHandle(TxG(function).subprogram)
}

@When[os == "JS"]
unsafe func LLVMSetSubprogram(function: LLVMValueRef, subprogram: LLVMMetadataRef): Unit {
    let g = TxG(function)
    g.subprogram = TxD(subprogram)
    ()
}

@When[os == "JS"]
unsafe func LLVMDISubprogramGetLine(subprogram: LLVMMetadataRef): UInt32 {
    return UInt32(TxNum(TxD(subprogram), "line"))
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateSubroutineType(builder: LLVMDIBuilderRef,
    parameterTypes: CPointer<LLVMMetadataRef>, numParameterTypes: UIntNative, flags: UInt32): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxDI(TxDb(builder), "DISubroutineType", false, [
        TxNumberField("flags", UInt64(flags)),
        TxMetadataField("types", Some(TxDb(builder).mod.ctx.MDNode(TxMds(parameterTypes, numParameterTypes))))
    ]))
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateFunction(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32,
    ty: LLVMMetadataRef, scopeLine: UInt32, flags: UInt32, spFlags: UInt32, templateParams: LLVMMetadataRef,
    declaration: LLVMMetadataRef): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxSubprogram(TxDb(builder), TxD(scope), TxN(name, nameLen),
        TxN(linkageName, linkageNameLen), TxD(file), lineNo, TxD(ty), scopeLine, flags, spFlags, TxD(declaration)))
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateMethod(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef, name: CString,
    nameLen: UIntNative, linkageName: CString, linkageNameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32,
    ty: LLVMMetadataRef, vtableIndex: UInt32, thisAdjustment: Int32, vtableHolder: LLVMMetadataRef, flags: UInt32,
    spFlags: UInt32): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderCreateMethod is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderReplaceArrays(builder: LLVMDIBuilderRef, composite: LLVMMetadataRef,
    elements: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderReplaceArrays is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateArrayType(builder: LLVMDIBuilderRef, sizeInBits: UInt64, alignInBits: UInt32,
    ty: LLVMMetadataRef, subscripts: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderCreateArrayType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostMDNodeReplaceWithDistinct(composite: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostMDNodeReplaceWithDistinct is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIBuilderCreateEnumerationType(builder: LLVMDIBuilderRef, scope: LLVMMetadataRef,
    name: CString, nameLen: UIntNative, file: LLVMMetadataRef, lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32,
    elements: CPointer<LLVMMetadataRef>, count: UIntNative, underlyingType: LLVMMetadataRef, uniqueIdentifier: CString,
    uniqueIdentifierLen: UIntNative, isScoped: Bool): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIBuilderCreateEnumerationType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDICompositeTypeGetElements(composite: LLVMMetadataRef, elements: CPointer<LLVMMetadataRef>,
    capacity: UIntNative): UIntNative {
    throw UnsupportedException("lltext: LLVMSelfhostDICompositeTypeGetElements is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDINodeGetTag(node: LLVMMetadataRef): UInt32 {
    throw UnsupportedException("lltext: LLVMSelfhostDINodeGetTag is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDIDerivedTypeGetBaseType(diType: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDIDerivedTypeGetBaseType is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDISubprogramGetLinkageName(subprogram: LLVMMetadataRef, length: CPointer<UIntNative>): CString {
    let s = TxD(subprogram)?.Field("linkageName")?.raw ?? ""
    length.write(UIntNative(s.size))
    return TxC(s)
}

@When[os == "JS"]
unsafe func LLVMSelfhostDILocationGet(context: LLVMContextRef, line: UInt32, column: UInt32, scope: LLVMMetadataRef,
    inlinedAt: LLVMMetadataRef, isImplicitCode: Bool): LLVMMetadataRef {
    return TxH<LLVMOpaqueMetadata>(TxC0(context).DINode("DILocation", false, TxDebugFields([
        TxNumberField("line", UInt64(line)),
        TxNumberField("column", UInt64(column)),
        TxMetadataField("scope", TxD(scope)),
        TxMetadataField("inlinedAt", TxD(inlinedAt)),
        TxBoolField("isImplicitCode", isImplicitCode)
    ])))
}

@When[os == "JS"]
unsafe func LLVMSelfhostDISubprogramReplaceUnit(subprogram: LLVMMetadataRef, compileUnit: LLVMMetadataRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostDISubprogramReplaceUnit is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostModuleGetFirstDICompileUnit(module: LLVMModuleRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostModuleGetFirstDICompileUnit is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDICompileUnitGetGlobalVariables(compileUnit: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostDICompileUnitGetGlobalVariables is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostCreateTempGlobalsTuple(module: LLVMModuleRef,
    currentGlobalVars: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostCreateTempGlobalsTuple is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostTempTuplePushBack(temp: LLVMMetadataRef, metadata: LLVMMetadataRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostTempTuplePushBack is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostTempTupleReplaceWithPermanent(temp: LLVMMetadataRef): LLVMMetadataRef {
    throw UnsupportedException("lltext: LLVMSelfhostTempTupleReplaceWithPermanent is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMSelfhostDICompileUnitReplaceGlobalVariables(compileUnit: LLVMMetadataRef,
    permanent: LLVMMetadataRef): Unit {
    throw UnsupportedException("lltext: LLVMSelfhostDICompileUnitReplaceGlobalVariables is not supported by the text IR backend")
}

@When[os == "JS"]
unsafe func LLVMInstructionGetDebugLoc(inst: LLVMValueRef): LLVMMetadataRef {
    return TxOptionalHandle(TxI(inst).dbg)
}

@When[os == "JS"]
unsafe func LLVMDILocationGetLine(location: LLVMMetadataRef): UInt32 {
    return UInt32(TxNum(TxD(location), "line"))
}

@When[os == "JS"]
unsafe func LLVMDILocationGetColumn(location: LLVMMetadataRef): UInt32 {
    return UInt32(TxNum(TxD(location), "column"))
}
