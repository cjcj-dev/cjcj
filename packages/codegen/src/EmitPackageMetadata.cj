package cjcj::codegen

import std.collection.*
import std.sort.*
import cjcj::utils.CJC_ASSERT

// LLVM's native metadata printer is disabled on Wasm. Its global attributes still
// identify the data records; the Wasm runtime's CFileTable and wasm-ld use these segment names.
private let WASM_METADATA_ATTRIBUTES: Array<(String, String)> = [
    (GC_KLASS_ATTR, "typeinfo"), (TYPE_TEMPLATE_ATTR, "typetemplate"),
    (GC_MTABLE_ATTR, "mtable"), (GC_TI_EXT_ATTR, "type_ext"), ("CFileGCTib", "gctib"),
    (GENERIC_TYPEINFO_ATTR, "reflect_generic_ti"), ("CFileStaticGenericTI", "static_generic_ti"),
    ("InnerTypeExtensions", "innerty_eds"), ("OuterTypeExtensions", "outerty_eds"),
    (CJTYPE_NAME_ATTR, "type_fields"), (CJTI_OFFSETS_ATTR, "type_fields"),
    (CJTI_TYPE_ARGS_ATTR, "type_fields"), (CJTI_FIELDS_ATTR, "type_fields"),
    (CJTT_FIELDS_FNS_ATTR, "type_fields"), (CJTI_UPPER_BOUNDS_ATTR, "type_fields"),
    (CJED_FUNC_TABLE_ATTR, "type_fields"),
    ("CFileReflectPkgInfo", "reflect_pkginfo"),
    ("CFileReflectStr", "reflect_gv"),
    ("CFileReflect", "reflect_gv")
]

func SetWasmMetadataSection(global: LLVMValueRef, suffix: String): Unit {
    try (section = unsafe { LibC.mallocCString("cjmetadata_" + suffix) }.asResource()) {
        unsafe { LLVMSetSection(global, section.value) }
    }
}

private func PlaceWasmMetadata(module: LLVMModuleHandle, used: ArrayList<LLVMValueRef>): Unit {
    for ((attribute, suffix) in WASM_METADATA_ATTRIBUTES) {
        try (key = unsafe { LibC.mallocCString(attribute) }.asResource()) {
            var global = unsafe { LLVMGetFirstGlobal(module.raw) }
            while (!global.isNull()) {
                if (unsafe { LLVMIsDeclaration(global) == 0 &&
                    LLVMSelfhostGlobalObjectHasEmptySection(global) != 0 &&
                    LLVMSelfhostGlobalVariableHasAttribute(global, key.value, UInt32(attribute.size)) != 0 }) {
                    SetWasmMetadataSection(global, suffix)
                    used.add(global)
                }
                global = unsafe { LLVMGetNextGlobal(global) }
            }
        }
    }
}

func EmitStaticGenericTIsAndLLVMUsed(cgMod: CGModule): Unit {
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        let usedValues = ArrayList<LLVMValueRef>()
        let options = cgMod.GetCGContext().GetCompileOptions()
        if (!options.freestanding) {
            let staticGITable = EmitStaticGenericTITable(cgMod)
            if (options.target.IsWasm()) {
                PlaceWasmMetadata(moduleHandle, usedValues)
            } else if (!staticGITable.isNull()) {
                usedValues.add(staticGITable)
            }
        }
        let llvmContext = cgMod.GetLLVMContext().raw
        let llvmUsedNames = ArrayList<String>()
        for (usedName in cgMod.GetCGContext().GetLLVMUsedVars()) {
            llvmUsedNames.add(usedName)
        }
        sort(llvmUsedNames, by: { left: String, right: String => CompareString(left, right) })
        for (usedName in llvmUsedNames) {
            var usedValue = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(usedName) }.asResource()) {
                usedValue = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
                if (usedValue.isNull()) {
                    usedValue = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                }
            }
            if (!usedValue.isNull()) {
                usedValues.add(usedValue)
            }
        }
        if (usedValues.isEmpty()) {
            return
        }
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext), 0u32) }
        let usedArrayType = unsafe { LLVMArrayType(i8PtrType, UInt32(usedValues.size)) }
        var llvmUsed = LLVMNullValue()
        try (nameCString = unsafe { LibC.mallocCString("llvm.used") }.asResource()) {
            llvmUsed = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
            if (llvmUsed.isNull()) {
                llvmUsed = unsafe { LLVMAddGlobal(moduleHandle.raw, usedArrayType, nameCString.value) }
            }
        }
        let initializerValues = ArrayList<LLVMValueRef>()
        for (value in usedValues) {
            initializerValues.add(unsafe { LLVMConstBitCast(value, i8PtrType) })
        }
        unsafe {
            LLVMSetInitializer(llvmUsed, ConstLLVMArray(i8PtrType, initializerValues))
            LLVMSetLinkage(llvmUsed, LLVMLinkageValue(LLVMLinkage.Appending))
        }
        try (sectionName = unsafe { LibC.mallocCString("llvm.metadata") }.asResource()) {
            unsafe { LLVMSetSection(llvmUsed, sectionName.value) }
        }
    }
}

internal func EmitStaticGenericTITable(cgMod: CGModule): LLVMValueRef {
    let staticGINames = cgMod.GetCGContext().GetStaticGINames()
    let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(cgMod.GetLLVMContext())
    let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(cgMod.GetLLVMContext())
    let values = ArrayList<LLVMValueRef>()
    let emittedNames = HashSet<String>()
    let orderedStaticGINames = ArrayList<String>()
    for (typeInfoName in staticGINames) {
        orderedStaticGINames.add(typeInfoName)
    }
    sort(orderedStaticGINames, by: { left: String, right: String => CompareString(left, right) })
    for (typeInfoName in orderedStaticGINames) {
        let staticGI = GetOrInsertCodeGenGlobal(cgMod, typeInfoName, typeInfoType)
        if (ShouldEmitStaticGI(staticGI)) {
            CJC_ASSERT(unsafe { LLVMIsDeclaration(staticGI) } == 0)
            values.add(staticGI)
            emittedNames.add(typeInfoName)
        }
    }
    for (reflectStaticGIName in cgMod.GetCGContext().GetReflectGeneratedStaticGINames()) {
        if (emittedNames.contains(reflectStaticGIName)) {
            continue
        }
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            var staticGI = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(reflectStaticGIName) }.asResource()) {
                staticGI = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
            }
            if (!staticGI.isNull()) {
                CJC_ASSERT(unsafe { LLVMIsDeclaration(staticGI) } == 0)
                values.add(staticGI)
                emittedNames.add(reflectStaticGIName)
            }
        }
    }
    if (values.isEmpty()) {
        return LLVMNullValue()
    }
    let sortedValues = TopologicalSortStaticGIs(cgMod, values)
    let arrayType = unsafe { LLVMArrayType(typeInfoPtrType, UInt32(values.size)) }
    let table = GetOrInsertCodeGenGlobal(cgMod, "StaticGenericTIs", arrayType)
    unsafe {
        LLVMSetInitializer(table, TypeInfoConstArray(typeInfoPtrType, sortedValues))
        LLVMSetLinkage(table, LLVMLinkageValue(LLVMLinkage.Private))
        LLVMSetGlobalConstant(table, 0)
    }
    addAttribute(table, "CFileStaticGenericTI")
    return table
}

// Reuse the static-GI instantiations for FE TypeInfo registration.
func EmitPrespecializedTypeInfos(cgMod: CGModule): Unit {
    let options = cgMod.GetCGContext().GetCompileOptions()
    if (options.target.IsWasm()) {
        return
    }
    let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(cgMod.GetLLVMContext())
    let emittedNames = HashSet<String>()
    let orderedStaticGINames = ArrayList<String>()
    for (typeInfoName in cgMod.GetCGContext().GetStaticGINames()) {
        orderedStaticGINames.add(typeInfoName)
    }
    sort(orderedStaticGINames, by: { left: String, right: String => CompareString(left, right) })
    for (typeInfoName in orderedStaticGINames) {
        let staticGI = GetOrInsertCodeGenGlobal(cgMod, typeInfoName, typeInfoType)
        if (ShouldEmitStaticGI(staticGI)) {
            CJC_ASSERT(unsafe { LLVMIsDeclaration(staticGI) } == 0)
            EmitPrespecializedTypeInfoRecord(cgMod, typeInfoName, staticGI)
            emittedNames.add(typeInfoName)
        }
    }
    for (reflectStaticGIName in cgMod.GetCGContext().GetReflectGeneratedStaticGINames()) {
        if (emittedNames.contains(reflectStaticGIName)) {
            continue
        }
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            var staticGI = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(reflectStaticGIName) }.asResource()) {
                staticGI = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
            }
            if (!staticGI.isNull()) {
                CJC_ASSERT(unsafe { LLVMIsDeclaration(staticGI) } == 0)
                EmitPrespecializedTypeInfoRecord(cgMod, reflectStaticGIName, staticGI)
                emittedNames.add(reflectStaticGIName)
            }
        }
    }
}

// TYPEINFO_METADATA_V2.md C1 authorizes this cjcj-only optimization: the existing STATIC_GI
// TypeInfo initializer is already the DYN_TypeInfo binary mirror. Clone it as a separately keyed
// COMDAT so the existing static-GI table keeps its local-relative target while CFileKlass places the
// clone in the ordinary FE TypeInfo registration section.
private func EmitPrespecializedTypeInfoRecord(cgMod: CGModule, typeInfoName: String,
    typeInfo: LLVMValueRef): Unit {
    let moduleHandle = cgMod.GetLLVMModule() ?? return ()
    let prespecializedName = typeInfoName + ".cjcj.prespec"
    var record = LLVMNullValue()
    try (recordName = unsafe { LibC.mallocCString(prespecializedName) }.asResource()) {
        unsafe {
            record = LLVMGetNamedGlobal(moduleHandle.raw, recordName.value)
            if (record.isNull()) {
                record = LLVMAddGlobal(moduleHandle.raw, LLVMGlobalGetValueType(typeInfo), recordName.value)
            }
            LLVMSetInitializer(record, LLVMGetInitializer(typeInfo))
            LLVMSetLinkage(record, LLVMLinkageValue(LLVMLinkage.LinkOnceODR))
            LLVMSetGlobalConstant(record, 0)
            LLVMSelfhostGlobalVariableCopyAttributes(record, typeInfo)
            addAttribute(record, GC_KLASS_ATTR)
        }
        CJC_ASSERT(unsafe { LLVMGetInitializer(record) }.toUIntNative() ==
            unsafe { LLVMGetInitializer(typeInfo) }.toUIntNative())
        try (metadataCount = LibC.malloc<UIntNative>().asResource()) {
            unsafe { metadataCount.value.write(UIntNative(0)) }
            let entries = unsafe { LLVMGlobalCopyAllMetadata(typeInfo, metadataCount.value) }
            let count = unsafe { metadataCount.value.read() }
            var metadataIdx: UInt32 = 0u32
            while (metadataIdx < UInt32(count)) {
                unsafe {
                    LLVMGlobalSetMetadata(record, LLVMValueMetadataEntriesGetKind(entries, metadataIdx),
                        LLVMValueMetadataEntriesGetMetadata(entries, metadataIdx))
                }
                metadataIdx++
            }
            if (!entries.isNull()) {
                unsafe { LLVMDisposeValueMetadataEntries(entries) }
            }
        }
        AttachComdatIfSupported(record, prespecializedName, moduleHandle,
            cgMod.GetCGContext().GetCompileOptions().target)
    }
}

internal func ShouldEmitStaticGI(staticGI: LLVMValueRef): Bool {
    if (!CGFunction.HasNoUse(staticGI)) {
        return true
    }
    let linkage = unsafe { LLVMGetLinkage(staticGI) }
    return !IsLocalLinkageValue(linkage) && linkage != LLVMLinkageValue(LLVMLinkage.LinkOnceODR)
}

private func IsLocalLinkageValue(linkage: Int32): Bool {
    return linkage == LLVMLinkageValue(LLVMLinkage.Internal) || linkage == LLVMLinkageValue(LLVMLinkage.Private)
}

internal func TopologicalSortStaticGIs(cgMod: CGModule, content: ArrayList<LLVMValueRef>): ArrayList<LLVMValueRef> {
    let indices = HashMap<UIntNative, Int64>()
    for (i in 0..content.size) { indices[content[i].toUIntNative()] = i }
    let incoming = Array<ArrayList<Int64>>(content.size, { _ => ArrayList<Int64>() })
    let outgoing = Array<ArrayList<Int64>>(content.size, { _ => ArrayList<Int64>() })
    let indegrees = Array<Int64>(content.size, repeat: 0)
    for (pair in cgMod.GetCGContext().GetDependentPartialOrderOfTypes()) {
        let target = indices.get(pair.bigger.toUIntNative()) ?? continue
        if (let Some(source) <- indices.get(pair.smaller.toUIntNative())) {
            incoming[target].add(source)
        }
    }
    let queue = ArrayList<Int64>(content.size)
    let lastTarget = Array<Int64>(content.size, repeat: -1)
    for (target in 0..content.size) {
        // Visit successors in content order, the same order as initial roots.
        for (source in incoming[target]) {
            if (lastTarget[source] != target) {
                outgoing[source].add(target)
                indegrees[target]++
                lastTarget[source] = target
            }
        }
        if (indegrees[target] == 0) { queue.add(target) }
    }
    let result = ArrayList<LLVMValueRef>(content.size)
    var next = 0i64
    while (next < queue.size) {
        let current = queue[next]
        next++
        result.add(content[current])
        for (target in outgoing[current]) {
            indegrees[target]--
            if (indegrees[target] == 0) { queue.add(target) }
        }
    }
    CJC_ASSERT(result.size == content.size)
    return result
}

internal func ConstLLVMArray(elementType: LLVMTypeRef, values: ArrayList<LLVMValueRef>): LLVMValueRef {
    if (values.isEmpty()) {
        return unsafe { LLVMConstArray(elementType, CPointer<LLVMValueRef>(), 0u32) }
    }
    var result = LLVMNullValue()
    try (valuePtr = LibC.malloc<LLVMValueRef>(count: values.size).asResource()) {
        var idx: Int64 = 0
        while (idx < values.size) {
            unsafe { (valuePtr.value + idx).write(values[idx]) }
            idx++
        }
        result = unsafe { LLVMConstArray(elementType, valuePtr.value, UInt32(values.size)) }
    }
    return result
}
