package cjcj::codegen

import cjcj::chir.*
import std.collection.*

let DW_ATE_signed: UInt32 = 5u32
let DW_ATE_unsigned: UInt32 = 7u32
let DW_ATE_unsigned_char: UInt32 = 8u32
let DW_ATE_float: UInt32 = 4u32
let DW_ATE_boolean: UInt32 = 2u32
let DW_ATE_UTF: UInt32 = 16u32
let DW_OP_deref: UInt64 = 0x06u64
let DW_TAG_const_type: UInt32 = 0x26u32
let DW_TAG_typedef: UInt32 = 0x16u32
let DW_TAG_subprogram: UInt32 = 0x2eu32
private let DW_TAG_structure_type: UInt32 = 0x13u32
let DW_TAG_class_type: UInt32 = 0x02u32
let FlagZero: UInt32 = 0u32
let FlagArtificial: UInt32 = 64u32
let FlagVirtual: UInt32 = 32u32
let FlagPrototyped: UInt32 = 256u32
let FlagObjectPointer: UInt32 = 1024u32
let FlagProtected: UInt32 = 2u32
let FlagPublic: UInt32 = 3u32
let FlagStaticMember: UInt32 = 4096u32
let FlagTypePassByReference: UInt32 = 8388608u32
let SPFlagPureVirtual: UInt32 = 2u32
let SPFlagDefinition: UInt32 = 8u32

extend DIBuilder {
    func CreateFile(filename: String, directory: String): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (filenameCString = unsafe { LibC.mallocCString(filename) }.asResource(),
            directoryCString = unsafe { LibC.mallocCString(directory) }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreateFile(raw, filenameCString.value, UIntNative(filename.size),
                    directoryCString.value, UIntNative(directory.size))
            }
        }
        return result
    }

    func createBasicType(name: String, sizeInBits: UInt64, encoding: UInt32): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreateBasicType(raw, nameCString.value, UIntNative(name.size), sizeInBits, encoding,
                    FlagZero)
            }
        }
        return result
    }

    func createTypedef(diType: LLVMMetadataRef, name: String, file: LLVMMetadataRef,
        lineNo: UInt32, scope: LLVMMetadataRef): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreateTypedef(raw, diType, nameCString.value, UIntNative(name.size), file,
                    lineNo, scope, 0u32)
            }
        }
        return result
    }

    // Recursive member emission needs a stable node before its member array is complete.
    // A uniqued empty structure can be shared by two in-flight definitions with the
    // same name and layout; completing one must not replace the other's members.
    func createForwardStruct(scope: LLVMMetadataRef, name: String, file: LLVMMetadataRef,
        lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32, identifier: String): LLVMMetadataRef {
        return replaceWithDistinct(createReplaceableCompositeType(DW_TAG_structure_type, name, scope,
            file, lineNo, 0u32, sizeInBits, alignInBits, flags, identifier))
    }

    func createStructType(scope: LLVMMetadataRef, name: String, file: LLVMMetadataRef,
        lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32, flags: UInt32,
        derivedFrom: LLVMMetadataRef, elements: ArrayList<LLVMMetadataRef>, runtimeLang: UInt32,
        vtableHolder: LLVMMetadataRef, uniqueId: String): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource(),
            uniqueIdCString = unsafe { LibC.mallocCString(uniqueId) }.asResource(),
            elementsPtr = LibC.malloc<LLVMMetadataRef>(count: elements.size).asResource()) {
            for (idx in 0..elements.size) {
                unsafe { (elementsPtr.value + idx).write(elements[idx]) }
            }
            result = unsafe {
                LLVMDIBuilderCreateStructType(raw, scope, nameCString.value, UIntNative(name.size), file, lineNo,
                    sizeInBits, alignInBits, flags, derivedFrom, elementsPtr.value, UInt32(elements.size),
                    runtimeLang, vtableHolder, uniqueIdCString.value, UIntNative(uniqueId.size))
            }
        }
        return result
    }

    func getOrCreateArray(elements: ArrayList<LLVMMetadataRef>): LLVMMetadataRef {
        if (elements.isEmpty()) {
            return unsafe { LLVMDIBuilderGetOrCreateArray(raw, CPointer<LLVMMetadataRef>(), 0) }
        }
        var result = LLVMNullMetadata()
        try (elementsPtr = LibC.malloc<LLVMMetadataRef>(count: elements.size).asResource()) {
            for (idx in 0..elements.size) {
                unsafe { (elementsPtr.value + idx).write(elements[idx]) }
            }
            result = unsafe { LLVMDIBuilderGetOrCreateArray(raw, elementsPtr.value, UIntNative(elements.size)) }
        }
        return result
    }

    func getOrCreateSubrange(lowerBound: Int64, count: Int64): LLVMMetadataRef {
        return unsafe { LLVMDIBuilderGetOrCreateSubrange(raw, lowerBound, count) }
    }

    func createArrayType(sizeInBits: UInt64, alignInBits: UInt32, ty: LLVMMetadataRef,
        subscripts: LLVMMetadataRef): LLVMMetadataRef {
        return unsafe { LLVMSelfhostDIBuilderCreateArrayType(raw, sizeInBits, alignInBits, ty, subscripts) }
    }

    func createReplaceableCompositeType(tag: UInt32, name: String, scope: LLVMMetadataRef,
        file: LLVMMetadataRef, lineNo: UInt32, runtimeLang: UInt32, sizeInBits: UInt64, alignInBits: UInt32,
        flags: UInt32, uniqueId: String): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource(),
            uniqueIdCString = unsafe { LibC.mallocCString(uniqueId) }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreateReplaceableCompositeType(raw, tag, nameCString.value, UIntNative(name.size),
                    scope, file, lineNo, runtimeLang, sizeInBits, alignInBits, flags, uniqueIdCString.value,
                    UIntNative(uniqueId.size))
            }
        }
        return result
    }

    func replaceWithDistinct(composite: LLVMMetadataRef): LLVMMetadataRef {
        return unsafe { LLVMSelfhostMDNodeReplaceWithDistinct(composite) }
    }

    func replaceArrays(composite: LLVMMetadataRef, elements: LLVMMetadataRef): LLVMMetadataRef {
        return unsafe { LLVMSelfhostDIBuilderReplaceArrays(raw, composite, elements) }
    }

    func createNameSpace(scope: LLVMMetadataRef, name: String, exportSymbols: Bool): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreateNameSpace(raw, scope, nameCString.value, UIntNative(name.size),
                    if (exportSymbols) { 1 } else { 0 })
            }
        }
        return result
    }

    func createInheritance(ty: LLVMMetadataRef, baseTy: LLVMMetadataRef, baseOffset: UInt64,
        vbPtrOffset: UInt32, flags: UInt32): LLVMMetadataRef {
        return unsafe { LLVMDIBuilderCreateInheritance(raw, ty, baseTy, baseOffset, vbPtrOffset, flags) }
    }

    func createEnumerator(name: String, value: Int64): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreateEnumerator(raw, nameCString.value, UIntNative(name.size), value, 0)
            }
        }
        return result
    }

    func createEnumerationType(scope: LLVMMetadataRef, name: String, file: LLVMMetadataRef,
        lineNo: UInt32, sizeInBits: UInt64, alignInBits: UInt32, elements: ArrayList<LLVMMetadataRef>,
        underlyingType: LLVMMetadataRef, uniqueIdentifier: String, isScoped: Bool): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource(),
            uniqueIdCString = unsafe { LibC.mallocCString(uniqueIdentifier) }.asResource(),
            elementsPtr = LibC.malloc<LLVMMetadataRef>(count: elements.size).asResource()) {
            for (idx in 0..elements.size) {
                unsafe { (elementsPtr.value + idx).write(elements[idx]) }
            }
            result = unsafe {
                LLVMSelfhostDIBuilderCreateEnumerationType(raw, scope, nameCString.value, UIntNative(name.size),
                    file, lineNo, sizeInBits, alignInBits, elementsPtr.value, UIntNative(elements.size),
                    underlyingType, uniqueIdCString.value, UIntNative(uniqueIdentifier.size), isScoped)
            }
        }
        return result
    }

    func getElements(composite: LLVMMetadataRef): ArrayList<LLVMMetadataRef> {
        let count = unsafe {
            LLVMSelfhostDICompositeTypeGetElements(composite, CPointer<LLVMMetadataRef>(), 0)
        }
        let result = ArrayList<LLVMMetadataRef>()
        if (count == 0) {
            return result
        }
        try (elementsPtr = LibC.malloc<LLVMMetadataRef>(count: Int64(count)).asResource()) {
            let actual = unsafe { LLVMSelfhostDICompositeTypeGetElements(composite, elementsPtr.value, count) }
            var idx: UIntNative = 0
            while (idx < actual) {
                result.add(unsafe { (elementsPtr.value + Int64(idx)).read() })
                idx++
            }
        }
        return result
    }

    func createMethod(scope: LLVMMetadataRef, name: String, linkageName: String, file: LLVMMetadataRef,
        lineNo: UInt32, ty: LLVMMetadataRef, vtableIndex: UInt32, thisAdjustment: Int32,
        vtableHolder: LLVMMetadataRef, flags: UInt32, spFlags: UInt32): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource(),
            linkageNameCString = unsafe { LibC.mallocCString(linkageName) }.asResource()) {
            result = unsafe {
                LLVMSelfhostDIBuilderCreateMethod(raw, scope, nameCString.value, UIntNative(name.size),
                    linkageNameCString.value, UIntNative(linkageName.size), file, lineNo, ty, vtableIndex,
                    thisAdjustment, vtableHolder, flags, spFlags)
            }
        }
        return result
    }

    func createFunction(scope: LLVMMetadataRef, name: String, linkageName: String, file: LLVMMetadataRef,
        lineNo: UInt32, ty: LLVMMetadataRef, scopeLine: UInt32, flags: UInt32,
        spFlags: UInt32): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource(),
            linkageNameCString = unsafe { LibC.mallocCString(linkageName) }.asResource()) {
            result = unsafe {
                LLVMSelfhostDIBuilderCreateFunction(raw, scope, nameCString.value, UIntNative(name.size),
                    linkageNameCString.value, UIntNative(linkageName.size), file, lineNo, ty, scopeLine, flags,
                    spFlags, LLVMNullMetadata(), LLVMNullMetadata())
            }
        }
        return result
    }

    func createNullPtrType(): LLVMMetadataRef {
        return unsafe { LLVMDIBuilderCreateNullPtrType(raw) }
    }

    func createMemberType(scope: LLVMMetadataRef, name: String, file: LLVMMetadataRef, lineNo: UInt32,
        sizeInBits: UInt64, alignInBits: UInt32, offsetInBits: UInt64, flags: UInt32,
        diType: LLVMMetadataRef): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreateMemberType(raw, scope, nameCString.value, UIntNative(name.size), file, lineNo,
                    sizeInBits, alignInBits, offsetInBits, flags, diType)
            }
        }
        return result
    }
}
