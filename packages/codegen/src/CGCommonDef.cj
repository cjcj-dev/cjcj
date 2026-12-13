package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::basic.Linkage as BasicLinkage

public let INTEGER_CONVERT_MAP = HashMap<TypeKind, TypeKind>([
    (TypeKind.TYPE_UINT8, TypeKind.TYPE_INT8),
    (TypeKind.TYPE_UINT16, TypeKind.TYPE_INT16),
    (TypeKind.TYPE_UINT32, TypeKind.TYPE_INT32),
    (TypeKind.TYPE_UINT64, TypeKind.TYPE_INT64),
    (TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_INT_NATIVE)
])

public enum GenericTypeInfoFields {
    | GENERIC_TYPEINFO_NAME
    | GENERIC_TYPEINFO_TYPE_KIND
    | GENERIC_TYPEINFO_UPPERBOUNDS_NUM
    | GENERIC_TYPEINFO_UPPERBOUNDS
    | GENERIC_TYPE_INFO_FIELDS_NUM
}

public enum GenericCustomTypeInfoFields {
    | GENERIC_CUSTOM_TYPEINFO_NAME
    | GENERIC_CUSTOM_TYPEINFO_TYPE_KIND
    | GENERIC_CUSTOM_TYPEINFO_TYPE_ARGS_NUM
    | GENERIC_CUSTOM_TYPEINFO_TYPE_ARGS
    | GENERIC_CUSTOM_TYPEINFO_SOURCE_GENERIC
    | GENERIC_CUSTOM_TYPE_INFO_FIELDS_NUM
}

public enum TypeTemplateFields {
    | TYPETEMPLATE_NAME
    | TYPETEMPLATE_TYPE_KIND
    | TYPETEMPLATE_FLAG
    | TYPETEMPLATE_FIELDS_NUM
    | TYPETEMPLATE_TYPE_ARGS_NUM
    | TYPETEMPLATE_FIELDS_FNS
    | TYPETEMPLATE_SUPER_FN
    | TYPETEMPLATE_FINALIZER
    | TYPETEMPLATE_REFLECTION
    | TYPETEMPLATE_EXTENSIONDEF_PTR
    | TYPETEMPLATE_INHERITED_CLASS_NUM
    | TYPE_TEMPLATE_FIELDS_NUM
}

public enum ExtensionDefFields {
    | TYPE_PARAM_COUNT
    | IS_INTERFACE_TI
    | FLAG
    | FUNC_TABLE_SIZE
    | TARGET_TYPE
    | INTERFACE_FN_OR_INTERFACE_TI
    | WHERE_CONDITION_FN
    | FUNC_TABLE
    | EXTENSION_DEF_FIELDS_NUM
}

public class ArrayBaseFields {
    public static let ARRAY_BASE_ARRAY_LEN: Int64 = 0
    public static let ARRAY_BASE_FIELDS_NUM: Int64 = 1
}

public enum BitMapFields {
    | BITMAP_NUMS
    | BITMAP_BITMAP
    | BITMAP_FIELDS_NUM
}

public class IntrinsicFuncInfo {
    public let funcName: String
    public let attributes: ArrayList<String> = ArrayList<String>()

    public init(funcName: String, attributes: Array<String>) {
        this.funcName = funcName
        for (attr in attributes) {
            this.attributes.add(attr)
        }
    }
}

public class GenericTypeAndPath {
    public let genericType: ArenaTypeRef
    public let path: ArrayList<Int64> = ArrayList<Int64>()

    public init(genericType: ArenaTypeRef, path: ArrayList<Int64>) {
        this.genericType = genericType
        for (value in path) {
            this.path.add(value)
        }
    }

    public func GetPath(): ArrayList<Int64> {
        return path.clone()
    }
}

public func IsCHIRWrapper(chirFuncName: String): Bool {
    return chirFuncName.endsWith("_cc_imported_wrapper") || chirFuncName.endsWith("_cc_wrapper") ||
        chirFuncName.endsWith("_cc_abstractFunc_wrapper")
}

public func CHIRLinkage2LLVMLinkage(chirLinkage: BasicLinkage): LLVMLinkage {
    return match (chirLinkage) {
        case BasicLinkage.WEAK_ODR => LLVMLinkage.WeakODR
        case BasicLinkage.EXTERNAL => LLVMLinkage.External
        case BasicLinkage.INTERNAL => LLVMLinkage.Internal
        case BasicLinkage.LINKONCE_ODR => LLVMLinkage.LinkOnceODR
        case BasicLinkage.EXTERNAL_WEAK => LLVMLinkage.External
    }
}

public func AddLinkageTypeMetadata(globalObject: LLVMValueRef, linkageType: LLVMLinkage, markByMD: Bool): Unit {
    if (!markByMD) {
        unsafe { LLVMSetLinkage(globalObject, LLVMLinkageValue(linkageType)) }
        return
    }
    let linkageTypeStr = match (linkageType) {
        case LLVMLinkage.External => "ExternalLinkage"
        case LLVMLinkage.AvailableExternally => "AvailableExternallyLinkage"
        case LLVMLinkage.LinkOnceAny => "LinkOnceAnyLinkage"
        case LLVMLinkage.LinkOnceODR => "LinkOnceODRLinkage"
        case LLVMLinkage.WeakAny => "WeakAnyLinkage"
        case LLVMLinkage.WeakODR => "WeakODRLinkage"
        case LLVMLinkage.Appending => "AppendingLinkage"
        case LLVMLinkage.Internal => "InternalLinkage"
        case LLVMLinkage.Private => "PrivateLinkage"
        case LLVMLinkage.ExternalWeak => "ExternalWeakLinkage"
        case LLVMLinkage.Common => "CommonLinkage"
    }
    let context = LLVMContextHandle(unsafe { LLVMGetTypeContext(LLVMTypeOf(globalObject)) }, owned: false)
    LLVMSetGlobalStringMetadata(context, globalObject, "LinkageType", linkageTypeStr)
}

public func GetLinkageTypeOfGlobalObject(globalObject: LLVMValueRef): LLVMLinkage {
    let context = LLVMContextHandle(unsafe { LLVMGetTypeContext(LLVMTypeOf(globalObject)) }, owned: false)
    let kindID = LLVMGetMDKindID(context, "LinkageType")
    if (kindID != 0u32) {
        try (countPtr = LibC.malloc<UIntNative>().asResource()) {
            unsafe { countPtr.value.write(UIntNative(0)) }
            let entries = unsafe { LLVMGlobalCopyAllMetadata(globalObject, countPtr.value) }
            let count = unsafe { countPtr.value.read() }
            if (!entries.isNull()) {
                var idx: UInt32 = 0u32
                while (idx < UInt32(count)) {
                    if (unsafe { LLVMValueMetadataEntriesGetKind(entries, idx) } == kindID) {
                        let metadata = unsafe { LLVMValueMetadataEntriesGetMetadata(entries, idx) }
                        let operands = LLVMGetMDNodeOperands(LLVMMetadataToValue(context, metadata))
                        unsafe { LLVMDisposeValueMetadataEntries(entries) }
                        if (!operands.isEmpty()) {
                            if (let Some(linkageTypeStr) <- LLVMGetMDStringValue(operands[0])) {
                                return match (linkageTypeStr) {
                                    case "ExternalLinkage" => LLVMLinkage.External
                                    case "AvailableExternallyLinkage" => LLVMLinkage.AvailableExternally
                                    case "LinkOnceAnyLinkage" => LLVMLinkage.LinkOnceAny
                                    case "LinkOnceODRLinkage" => LLVMLinkage.LinkOnceODR
                                    case "WeakAnyLinkage" => LLVMLinkage.WeakAny
                                    case "WeakODRLinkage" => LLVMLinkage.WeakODR
                                    case "AppendingLinkage" => LLVMLinkage.Appending
                                    case "InternalLinkage" => LLVMLinkage.Internal
                                    case "PrivateLinkage" => LLVMLinkage.Private
                                    case "ExternalWeakLinkage" => LLVMLinkage.ExternalWeak
                                    case "CommonLinkage" => LLVMLinkage.Common
                                    case _ => throw IllegalArgumentException("unexpected LinkageType metadata: " +
                                        linkageTypeStr)
                                }
                            }
                        }
                        throw IllegalArgumentException("unexpected LinkageType metadata")
                    }
                    idx++
                }
                unsafe { LLVMDisposeValueMetadataEntries(entries) }
            }
        }
    }
    let linkage = unsafe { LLVMGetLinkage(globalObject) }
    return match (linkage) {
        case 0 => LLVMLinkage.External
        case 1 => LLVMLinkage.AvailableExternally
        case 2 => LLVMLinkage.LinkOnceAny
        case 3 => LLVMLinkage.LinkOnceODR
        case 5 => LLVMLinkage.WeakAny
        case 6 => LLVMLinkage.WeakODR
        case 7 => LLVMLinkage.Appending
        case 8 => LLVMLinkage.Internal
        case 9 => LLVMLinkage.Private
        case 12 => LLVMLinkage.ExternalWeak
        case 14 => LLVMLinkage.Common
        case _ => LLVMLinkage.External
    }
}

private let TYPEINFO_TYPE_NAME = unsafe { LibC.mallocCString("TypeInfo") }
private let TYPETEMPLATE_TYPE_NAME = unsafe { LibC.mallocCString("TypeTemplate") }
private let EXTENSIONDEF_TYPE_NAME = unsafe { LibC.mallocCString("ExtensionDef") }

extend ArenaCGType {
    public static func GetOrCreateTypeInfoType(context: LLVMContextHandle): LLVMTypeRef {
        if (!context.typeInfoType.isNull()) {
            return context.typeInfoType
        }
        let name = TYPEINFO_TYPE_NAME
        let existing = unsafe { LLVMGetTypeByName2(context.raw, name) }
        if (!existing.isNull()) {
            context.typeInfoType = existing
            return existing
        }
        let result = unsafe { LLVMStructCreateNamed(context.raw, name) }
        context.typeInfoType = result
        let i8Ty = unsafe { LLVMInt8TypeInContext(context.raw) }
        let i16Ty = unsafe { LLVMInt16TypeInContext(context.raw) }
        let i32Ty = unsafe { LLVMInt32TypeInContext(context.raw) }
        let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
        let i32PtrTy = unsafe { LLVMPointerType(i32Ty, 0u32) }
        let typeInfoPtrTy = unsafe { LLVMPointerType(result, 0u32) }
        let extensionDefPtrPtrTy = unsafe { LLVMPointerType(ArenaCGType.GetOrCreateExtensionDefPtrType(context), 0u32) }
        let bitMapPtrTy = unsafe { LLVMPointerType(ArenaCGType.GetBitMapType(context), 0u32) }
        let body = ArrayList<LLVMTypeRef>(Array<LLVMTypeRef>(TypeInfoLayout.FieldCount, { _: Int64 => LLVMNullType() }))
        body[TypeInfoLayout.typeInfoNameIndex] = i8PtrTy
        body[TypeInfoLayout.typeIndex] = i8Ty
        body[TypeInfoLayout.flagIndex] = i8Ty
        body[TypeInfoLayout.fieldNumIndex] = i16Ty
        body[TypeInfoLayout.instanceSizeIndex] = i32Ty
        body[TypeInfoLayout.gctibIndex] = bitMapPtrTy
        body[TypeInfoLayout.uuidIndex] = i32Ty
        body[TypeInfoLayout.alignIndex] = i8Ty
        body[TypeInfoLayout.typeArgsNumIndex] = i8Ty
        body[TypeInfoLayout.validInheritNumIndex] = i16Ty
        body[TypeInfoLayout.fieldOffsetsIndex] = i32PtrTy
        body[TypeInfoLayout.sourceGenericIndex] = i8PtrTy
        body[TypeInfoLayout.typeArgsIndex] = i8PtrTy
        body[TypeInfoLayout.fieldsIndex] = i8PtrTy
        body[TypeInfoLayout.superTypeInfoIndex] = typeInfoPtrTy
        body[TypeInfoLayout.vExtensionDataStartIndex] = extensionDefPtrPtrTy
        body[TypeInfoLayout.mTableDescIndex] = i8PtrTy
        body[TypeInfoLayout.reflectInfoIndex] = i8PtrTy
        SetStructTypeBody(result, body)
        return result
    }

    public static func GetOrCreateTypeInfoPtrType(context: LLVMContextHandle): LLVMTypeRef {
        return unsafe { LLVMPointerType(ArenaCGType.GetOrCreateTypeInfoType(context), 0u32) }
    }

    public static func GetClassTTExtTypeVer1(context: LLVMContextHandle): LLVMTypeRef {
        let name = "ext_class_type_ver_1"
        var result = LLVMNullType()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
        }
        if (!result.isNull()) {
            return result
        }
        result = GetOrCreateNamedStructType(context, name)
        let i8Ty = unsafe { LLVMInt8TypeInContext(context.raw) }
        let body = ArrayList<LLVMTypeRef>()
        body.add(unsafe { LLVMPointerType(i8Ty, 0u32) })
        body.add(unsafe { LLVMInt16TypeInContext(context.raw) })
        body.add(unsafe { LLVMInt32TypeInContext(context.raw) })
        body.add(i8Ty)
        SetStructTypeBody(result, body)
        return result
    }

    public static func GetOrCreateTypeTemplateType(context: LLVMContextHandle): LLVMTypeRef {
        if (!context.typeTemplateType.isNull()) {
            return context.typeTemplateType
        }
        let name = TYPETEMPLATE_TYPE_NAME
        let existing = unsafe { LLVMGetTypeByName2(context.raw, name) }
        if (!existing.isNull()) {
            context.typeTemplateType = existing
            return existing
        }
        let result = unsafe { LLVMStructCreateNamed(context.raw, name) }
        context.typeTemplateType = result
        let i8Ty = unsafe { LLVMInt8TypeInContext(context.raw) }
        let i16Ty = unsafe { LLVMInt16TypeInContext(context.raw) }
        let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
        let extensionDefPtrPtrTy = unsafe { LLVMPointerType(ArenaCGType.GetOrCreateExtensionDefPtrType(context), 0u32) }
        let body = ArrayList<LLVMTypeRef>()
        body.add(i8PtrTy)
        body.add(i8Ty)
        body.add(i8Ty)
        body.add(i16Ty)
        body.add(i16Ty)
        body.add(i8PtrTy)
        body.add(i8PtrTy)
        body.add(i8PtrTy)
        body.add(i8PtrTy)
        body.add(extensionDefPtrPtrTy)
        body.add(i16Ty)
        SetStructTypeBody(result, body)
        return result
    }

    public static func GetOrCreateExtensionDefType(context: LLVMContextHandle): LLVMTypeRef {
        if (!context.extensionDefType.isNull()) {
            return context.extensionDefType
        }
        let name = EXTENSIONDEF_TYPE_NAME
        let existing = unsafe { LLVMGetTypeByName2(context.raw, name) }
        if (!existing.isNull()) {
            context.extensionDefType = existing
            return existing
        }
        let result = unsafe { LLVMStructCreateNamed(context.raw, name) }
        context.extensionDefType = result
        let i8Ty = unsafe { LLVMInt8TypeInContext(context.raw) }
        let i16Ty = unsafe { LLVMInt16TypeInContext(context.raw) }
        let i32Ty = unsafe { LLVMInt32TypeInContext(context.raw) }
        let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
        let body = ArrayList<LLVMTypeRef>()
        body.add(i32Ty)
        body.add(i8Ty)
        body.add(i8Ty)
        body.add(i16Ty)
        body.add(i8PtrTy)
        body.add(i8PtrTy)
        body.add(i8PtrTy)
        body.add(i8PtrTy)
        SetStructTypeBody(result, body)
        return result
    }

    public static func GetOrCreateExtensionDefPtrType(context: LLVMContextHandle): LLVMTypeRef {
        return unsafe { LLVMPointerType(ArenaCGType.GetOrCreateExtensionDefType(context), 0u32) }
    }
}
