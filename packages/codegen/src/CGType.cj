package cjcj::codegen

import std.collection.*
import cjcj::basic.Linkage
import cjcj::chir.CHIRBuilder
import cjcj::chir.CustomType
import cjcj::chir.EnumType
import cjcj::chir.GenericType
import cjcj::chir.LinkTypeInfo
import cjcj::chir.RefType
import cjcj::chir.Type
import cjcj::chir.TypeKind
import cjcj::chir.GetCustomTypeIdentifier
import cjcj::chir.GetCustomTypeDefIdentifier
import cjcj::chir.GetTypeArgsQualifiedName
import cjcj::chir.GetTypeQualifiedName
import cjcj::utils.CJC_ASSERT

private let TYPEINFO_TYPE_NAME = unsafe { LibC.mallocCString("TypeInfo") }
private let TYPETEMPLATE_TYPE_NAME = unsafe { LibC.mallocCString("TypeTemplate") }
private let EXTENSIONDEF_TYPE_NAME = unsafe { LibC.mallocCString("ExtensionDef") }

private let LLVM_FUNCTION_TYPE_KIND: Int32 = 9
private let LLVM_STRUCT_TYPE_KIND: Int32 = 10
private let LLVM_ARRAY_TYPE_KIND: Int32 = 11
private let LLVM_POINTER_TYPE_KIND: Int32 = 12

public enum CGTypeKind {
    | OTHERS
    | CG_PRIMITIVE
    | CG_FUNCTION
    | CG_ENUM
    | CG_CLASS
    | CG_REF
    | CG_TI
}

public func CGTypeKindIndex(kind: CGTypeKind): Int64 {
    return match (kind) {
        case CGTypeKind.OTHERS => 0
        case CGTypeKind.CG_PRIMITIVE => 1
        case CGTypeKind.CG_FUNCTION => 2
        case CGTypeKind.CG_ENUM => 3
        case CGTypeKind.CG_CLASS => 4
        case CGTypeKind.CG_REF => 5
        case CGTypeKind.CG_TI => 6
    }
}

extend CGTypeKind <: Equatable<CGTypeKind> {
    public operator func ==(right: CGTypeKind): Bool { return CGTypeKindIndex(this) == CGTypeKindIndex(right) }
    public operator func !=(right: CGTypeKind): Bool { return !(this == right) }
}

public enum CGGenericKind {
    | UNKNOWN
    | STATIC_GI
    | DYNAMIC_GI
    | CONCRETE
}

private func CGGenericKindIndex(kind: CGGenericKind): Int64 {
    return match (kind) {
        case CGGenericKind.UNKNOWN => 0
        case CGGenericKind.STATIC_GI => 1
        case CGGenericKind.DYNAMIC_GI => 2
        case CGGenericKind.CONCRETE => 3
    }
}

extend CGGenericKind <: Equatable<CGGenericKind> {
    public operator func ==(right: CGGenericKind): Bool {
        return CGGenericKindIndex(this) == CGGenericKindIndex(right)
    }

    public operator func !=(right: CGGenericKind): Bool {
        return !(this == right)
    }
}

public func ContainsGenericType(ty: Type): Bool {
    if (ty.IsGeneric()) {
        return true
    }
    for (argTy in ty.GetTypeArgs()) {
        if (ContainsGenericType(argTy)) {
            return true
        }
    }
    return false
}

private func HasGenericTypeArg(ty: Type): Bool {
    if (ty.IsGeneric() || ty.IsThis()) {
        return true
    }
    for (argTy in ty.GetTypeArgs()) {
        if (HasGenericTypeArg(argTy)) {
            return true
        }
    }
    return false
}

public class TypeExtraInfo {
    public var addrspace: UInt32 = 0u32
    public init() {}

    public init(addrspace: UInt32) {
        this.addrspace = addrspace
    }
}

public open class CGType {
    protected let cgMod: CGModule
    protected let cgCtx: CGContext
    protected let chirType: Type
    protected var llvmType: Option<LLVMTypeRef> = None
    // Recursive C function signatures may temporarily use an empty struct pointer.
    protected var incompleteCFunc: Bool = false
    func HasIncompleteCFuncType(): Bool { return incompleteCFunc }
    protected var layoutType: Option<LLVMTypeRef> = None
    protected let containedCGTypes: ArrayList<CGType> = ArrayList<CGType>()
    protected var cgTypeKind: CGTypeKind
    protected var addrspace: UInt32 = 0u32
    protected var size: Option<Int64> = None
    protected var align: Option<Int64> = None
    protected var typeInfo: Option<LLVMValueRef> = None
    protected var typeTemplate: Option<LLVMValueRef> = None
    private var containedGenerated: Bool = false
    private let cgGenericKind: CGGenericKind

    public init(cgMod: CGModule, cgCtx: CGContext, chirType: Type, cgTypeKind!: CGTypeKind = CGTypeKind.OTHERS) {
        this.cgMod = cgMod
        this.cgCtx = cgCtx
        this.chirType = chirType
        this.cgTypeKind = cgTypeKind
        cgGenericKind = CGType.GetCGGenericKind(chirType)
    }

    public func Complete(): Unit {
        if (llvmType.isNone()) {
            if (addrspace == 0 &&
                !(this is CGTIType) && chirType.GetTypeKind() != TypeKind.TYPE_INVALID) {
                let id = cgMod.ArenaTypeId(chirType)
                if (let Some(layout) <- cgMod.TryGetArenaTypeLayout(id)) {
                    incompleteCFunc = layout.incompleteCFunc
                    llvmType = layout.valueType
                    if (!layout.layoutType.isNull()) { layoutType = layout.layoutType }
                    size = layout.knownSize
                    align = layout.knownAlignment
                    cgMod.arenaLayoutCount++
                    return
                }
                cgMod.legacyLayoutCount++
            }
            llvmType = GenLLVMType()
            CalculateSizeAndAlign()
        }
    }

    public func GetLLVMType(): LLVMTypeRef {
        if (let Some(rawType) <- llvmType) {
            return rawType
        }
        return LLVMNullType()
    }

    public func GetLayoutType(): LLVMTypeRef {
        if (let Some(rawLayout) <- layoutType) {
            return rawLayout
        }
        return LLVMNullType()
    }

    func GetCGModule(): CGModule { return cgMod }
    public func GetOriginal(): Type { return chirType }

    public func IsPointerType(addrSpace!: UInt32 = 0u32): Bool {
        if (chirType.IsRef()) {
            return true
        }
        let rawTy = GetLLVMType()
        return !chirType.IsFunc() && !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetPointerAddressSpace(rawTy) } == addrSpace
    }

    public func IsStructType(): Bool {
        let rawTy = GetLLVMType()
        return !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 10
    }
    public func IsVArrayType(): Bool {
        let rawTy = GetLLVMType()
        return !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 11
    }
    public func IsStructPtrType(): Bool {
        if (!IsPointerType()) {
            return false
        }
        let elementType = GetPointeeCGType().getOrThrow().GetLLVMType()
        CJC_ASSERT(!elementType.isNull())
        return unsafe { LLVMGetTypeKind(elementType) } == LLVM_STRUCT_TYPE_KIND
    }
    public func IsRefType(): Bool {
        let rawTy = GetLLVMType()
        return !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetPointerAddressSpace(rawTy) } == 1u32
    }
    public func IsReference(): Bool {
        if (chirType.IsRef()) {
            let baseType = chirType.GetTypeArgs()[0]
            if (baseType.IsClass() || baseType.IsRawArray() || baseType.IsBox()) {
                return true
            }
        }
        if (chirType.IsBox() || chirType.IsClass() || chirType.IsRawArray()) {
            return true
        }
        if (chirType.IsEnum()) {
            return if (let Some(enumCGType) <- (this as CGEnumType)) { enumCGType.IsCommonEnum() } else { false }
        }
        if (let Some(genericTy) <- (chirType as GenericType)) {
            for (upperBound in genericTy.GetUpperBounds()) {
                if (CGType.GetOrCreate(cgMod, upperBound).IsReference()) {
                    return true
                }
            }
        }
        return false
    }
    public open func IsOptionLikeRef(): Bool {
        if (let Some(enumCGType) <- (this as CGEnumType)) {
            return enumCGType.IsOptionLikeRef()
        }
        return false
    }
    public func IsFuncPtrType(): Bool {
        if (!IsPointerType()) {
            return false
        }
        let elementType = GetPointeeCGType().getOrThrow().GetLLVMType()
        CJC_ASSERT(!elementType.isNull())
        return unsafe { LLVMGetTypeKind(elementType) } == LLVM_FUNCTION_TYPE_KIND
    }
    public func IsCGFunction(): Bool { return cgTypeKind == CGTypeKind.CG_FUNCTION }
    public func IsCGTI(): Bool { return cgTypeKind == CGTypeKind.CG_TI }
    public func IsLoadablePtrType(): Bool {
        if (!IsPointerType()) {
            return false
        }
        if (chirType.IsCPointer() || chirType.IsCString()) {
            return IsLoadableCPointer()
        }
        if (IsFuncPtrType()) {
            return false
        }
        if (IsStructPtrType() || IsRefType() || IsVArrayPtrType()) {
            return false
        }
        return true
    }
    public func IsLoadableCPointer(): Bool {
        let rawTy = GetLLVMType()
        return !rawTy.isNull() && IsPointerType() && GetPointeeCGType().getOrThrow().IsPointerType()
    }
    public func IsVArrayPtrType(): Bool {
        if (!IsPointerType()) {
            return false
        }
        let elementType = GetPointeeCGType().getOrThrow().GetLLVMType()
        CJC_ASSERT(!elementType.isNull())
        return unsafe { LLVMGetTypeKind(elementType) } == LLVM_ARRAY_TYPE_KIND
    }
    public func GetAddrspace(): UInt32 { return addrspace }
    public func GetSize(): Option<Int64> { return size }
    public func GetAlign(): Option<Int64> { return align }
    public func IsConcrete(): Bool { return cgGenericKind == CGGenericKind.CONCRETE }
    public func IsStaticGI(): Bool { return cgGenericKind == CGGenericKind.STATIC_GI }
    public func IsDynamicGI(): Bool { return cgGenericKind == CGGenericKind.DYNAMIC_GI }

    private func EnsureContainedCGTypes(): Unit {
        if (!containedGenerated) {
            GenContainedCGTypes()
            containedGenerated = true
        }
    }

    public func GetContainedTypes(): ArrayList<CGType> {
        EnsureContainedCGTypes()
        let out = ArrayList<CGType>()
        for (value in containedCGTypes) { out.add(value) }
        return out
    }

    public func GetPointeeCGType(): Option<CGType> {
        if (chirType.IsGeneric()) {
            return Some(this)
        }
        EnsureContainedCGTypes()
        if (containedCGTypes.isEmpty()) {
            return None
        }
        return containedCGTypes[0]
    }

    public func GetContainedTypeAt(idx: UInt64): CGType {
        EnsureContainedCGTypes()
        let index = Int64(idx)
        CJC_ASSERT(index >= 0 && index < containedCGTypes.size)
        return containedCGTypes[index]
    }

    public func GetOrCreateTypeInfo(): LLVMValueRef {
        if (chirType.IsThis() || chirType.IsRef()) {
            throw IllegalArgumentException("typeinfo is not valid for " + chirType.ToString())
        }
        if (let Some(existingInfo) <- typeInfo) { return existingInfo }
        let result = cgMod.GetArenaLLVMDeclarations().RequestTypeInfo(cgMod.ArenaTypeId(chirType))
        typeInfo = result
        cgMod.arenaTypeInfoCount++
        return result
    }

    // Mirror C++ CGType::GenTypeInfo (CGType.cpp:616): define this type's concrete TypeInfo global.
    // Invoked from CGModule.GenTypeInfo()'s drain loop.
    public func GenTypeInfo(): Unit {
        CJC_ASSERT(!IsDynamicGI())
        if (let Some(ti) <- typeInfo) {
            PreActionOfGenTypeInfo()
            if (let Some(rawLayout) <- layoutType) {
                let structName = LLVMCStringToString(unsafe { LLVMGetStructName(rawLayout) }) ?? ""
                if (!structName.isEmpty()) {
                    if (!LLVMGlobalHasMetadata(cgMod.GetLLVMContext(), ti, GC_TYPE_META_NAME)) {
                        LLVMSetGlobalStringMetadata(cgMod.GetLLVMContext(), ti, GC_TYPE_META_NAME, structName)
                    }
                    cgCtx.AddGeneratedStructType(structName)
                }
            }
            if (unsafe { LLVMIsDeclaration(ti) } == 0) {
                return
            }
            if (chirType.IsPrimitive() || chirType.IsVoid() || chirType.IsCString()) {
                return
            }
            if (IsConcrete() && cgMod.GetCGContext().IsCustomTypeOfOtherLLVMModule(chirType)) {
                if (let Some(customType) <- (chirType as CustomType)) {
                    if (customType.GetCustomTypeDef().Get<LinkTypeInfo, Linkage>() == Linkage.EXTERNAL_WEAK) {
                        unsafe { LLVMSetLinkage(ti, LLVMLinkageValue(LLVMLinkage.ExternalWeak)) }
                    }
                }
                return
            }
            DefineTypeInfoGlobalIfNeeded(cgMod, chirType, ti)
            PostActionOfGenTypeInfo()
        }
    }

    public func GetOrCreateTypeTemplate(): LLVMValueRef {
        if (let Some(existingTemplate) <- typeTemplate) {
            return existingTemplate
        }
        let createdTemplate = GetOrCreateTypeTemplateGlobal(cgMod, chirType)
        CJC_ASSERT(!createdTemplate.isNull())
        typeTemplate = createdTemplate
        cgMod.DelayGenTypeTemplate(this)
        return createdTemplate
    }

    public open func GenTypeTemplate(): Unit {}

    protected open func GenLLVMType(): LLVMTypeRef { return LLVMNullType() }
    protected open func GenContainedCGTypes(): Unit {}
    protected open func CalculateSizeAndAlign(): Unit { size = None; align = None }
    protected open func PreActionOfGenTypeInfo(): Unit {}
    protected open func PostActionOfGenTypeInfo(): Unit {}

    public static func GetCGGenericKind(chirType: Type): CGGenericKind {
        let hasGenericTypeArg = HasGenericTypeArg(chirType)
        if (hasGenericTypeArg) {
            return CGGenericKind.DYNAMIC_GI
        } else if (chirType.GetTypeArgs().isEmpty()) {
            return CGGenericKind.CONCRETE
        } else {
            return CGGenericKind.STATIC_GI
        }
    }

    public static func GetOrCreate(cgModule: CGModule, chirTy: Type): CGType {
        return cgModule.GetCGContext().GetOrCreateDefaultCGType(cgModule, chirTy)
    }

    public static func GetOrCreate(cgModule: CGModule, chirTy: Type, extraInfo!: TypeExtraInfo): CGType {
        return cgModule.GetCGContext().GetOrCreateCGType(cgModule, chirTy, extraInfo)
    }

    public static func GetOrCreateEnumCtorLayoutType(cgModule: CGModule, enumTy: EnumType,
        ctorIndex: Int64, paramTypes: ArrayList<Type>): LLVMTypeRef {
        var className = enumTy.GetEnumDef().GetPackageName() + ":" +
            GetCustomTypeDefIdentifier(enumTy.GetEnumDef()) + ":" + ctorIndex.toString()
        if (!enumTy.GetTypeArgs().isEmpty()) {
            className += "<" + GetTypeArgsQualifiedName(enumTy.GetTypeArgs()) + ">"
        }
        let layoutName = GetClassObjLayoutName(className)
        var enumCtorLayoutType = LLVMNullType()
        try (nameCString = unsafe { LibC.mallocCString(layoutName) }.asResource()) {
            enumCtorLayoutType = unsafe { LLVMGetTypeByName2(cgModule.GetLLVMContext().raw, nameCString.value) }
        }
        if (!enumCtorLayoutType.isNull()) {
            return enumCtorLayoutType
        }
        let fieldTypes = ArrayList<Type>()
        let cgEnumType = (CGType.GetOrCreate(cgModule, enumTy) as CGEnumType).getOrThrow()
        fieldTypes.add(if (cgEnumType.IsOptionLike()) {
            cgModule.GetCGContext().GetCHIRBuilder().context.GetBoolTy()
        } else {
            cgModule.GetCGContext().GetCHIRBuilder().context.GetInt32Ty()
        })
        for (paramType in paramTypes) {
            fieldTypes.add(paramType)
        }
        return GetLLVMStructType(cgModule, fieldTypes, layoutName)
    }

    public static func GetUnitType(context: LLVMContextHandle): LLVMTypeRef {
        var result = LLVMNullType()
        try (nameCString = unsafe { LibC.mallocCString(UNIT_TYPE_STR) }.asResource()) {
            result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
            if (!result.isNull()) {
                return result
            }
            result = unsafe { LLVMStructCreateNamed(context.raw, nameCString.value) }
        }
        let fields = ArrayList<LLVMTypeRef>()
        SetStructTypeBody(result, fields)
        return result
    }

    public static func GetRefType(context: LLVMContextHandle): LLVMTypeRef {
        return unsafe { LLVMPointerType(LLVMInt8TypeInContext(context.raw), 1u32) }
    }

    public static func GetLandingPadType(context: LLVMContextHandle): LLVMTypeRef {
        return unsafe { LLVMTokenTypeInContext(context.raw) }
    }

    public static func GetArrayBaseType(cgCtx: CGContext): LLVMTypeRef {
        return GetArrayBaseType(cgCtx.GetLLVMContext())
    }

    static func GetArrayBaseType(context: LLVMContextHandle): LLVMTypeRef {
        var result = LLVMNullType()
        var created = false
        try (nameCString = unsafe { LibC.mallocCString("ArrayBase") }.asResource()) {
            result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
            if (result.isNull()) {
                result = unsafe { LLVMStructCreateNamed(context.raw, nameCString.value) }
                created = true
            }
        }
        if (created) {
            let body = ArrayList<LLVMTypeRef>(Array<LLVMTypeRef>(ArrayBaseFields.ARRAY_BASE_FIELDS_NUM,
                { _: Int64 => LLVMNullType() }))
            // ArrayBase is the length in the payload, not the object header.
            CJC_ASSERT(RuntimeLayout.ArrayLengthSize == 8u64)
            body[ArrayBaseFields.ARRAY_BASE_ARRAY_LEN] = unsafe { LLVMInt64TypeInContext(context.raw) }
            SetStructTypeBody(result, body)
        }
        return result
    }

    public static func GetBitMapType(context: LLVMContextHandle): LLVMTypeRef {
        var result = LLVMNullType()
        try (nameCString = unsafe { LibC.mallocCString("BitMap") }.asResource()) {
            result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
            if (!result.isNull()) {
                return result
            }
            result = unsafe { LLVMStructCreateNamed(context.raw, nameCString.value) }
        }
        let body = ArrayList<LLVMTypeRef>()
        body.add(unsafe { LLVMInt32TypeInContext(context.raw) })
        body.add(unsafe { LLVMArrayType(LLVMInt8TypeInContext(context.raw), 0u32) })
        SetStructTypeBody(result, body)
        return result
    }

    public static func GetCodeGenFunctionType(_: LLVMContextHandle, retType: LLVMTypeRef): LLVMTypeRef {
        return unsafe { LLVMFunctionType(retType, CPointer<LLVMTypeRef>(), 0u32, 0) }
    }

    public static func GetCodeGenFunctionType(_: LLVMContextHandle, retType: LLVMTypeRef,
        paramTypes: ArrayList<LLVMTypeRef>, variadic!: Bool = false): LLVMTypeRef {
        if (paramTypes.isEmpty()) {
            return unsafe { LLVMFunctionType(retType, CPointer<LLVMTypeRef>(), 0u32, if (variadic) { 1 } else { 0 }) }
        }
        var result = LLVMNullType()
        try (paramPtr = LibC.malloc<LLVMTypeRef>(count: paramTypes.size).asResource()) {
            var idx: Int64 = 0
            while (idx < paramTypes.size) {
                unsafe { (paramPtr.value + idx).write(paramTypes[idx]) }
                idx++
            }
            result = unsafe { LLVMFunctionType(retType, paramPtr.value, UInt32(paramTypes.size), if (variadic) { 1 } else { 0 }) }
        }
        return result
    }

    public static func GetRefTypeOf(chirBuilder: CHIRBuilder, typeOfCHIR: Type): RefType {
        return chirBuilder.context.GetRefTy(typeOfCHIR)
    }

    public static func GetRefTypeOfCHIRInt8(chirBuilder: CHIRBuilder): RefType {
        return GetRefTypeOf(chirBuilder, chirBuilder.context.GetInt8Ty())
    }

    public static func GetInt64CGType(cgMod: CGModule): CGType {
        return CGType.GetOrCreate(cgMod, cgMod.GetCGContext().GetCHIRBuilder().context.GetInt64Ty())
    }

    public static func GetUInt32CGType(cgMod: CGModule): CGType {
        return CGType.GetOrCreate(cgMod, cgMod.GetCGContext().GetCHIRBuilder().context.GetUInt32Ty())
    }

    public static func GetUnitCGType(cgMod: CGModule): CGType {
        return CGType.GetOrCreate(cgMod, cgMod.GetCGContext().GetCHIRBuilder().context.GetUnitTy())
    }

    public static func GetNothingCGType(cgMod: CGModule): CGType {
        return CGType.GetOrCreate(cgMod, cgMod.GetCGContext().GetCHIRBuilder().context.GetNothingType())
    }

    public static func GetZeroSizedCGType(cgMod: CGModule): CGType {
        return CGType.GetOrCreate(cgMod, cgMod.GetCGContext().GetCHIRBuilder().GetZeroSizedTy())
    }

    public static func GetCStringCGType(cgMod: CGModule): CGType {
        return CGType.GetOrCreate(cgMod, cgMod.GetCGContext().GetCHIRBuilder().context.GetCStringTy())
    }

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
        let extensionDefPtrPtrTy = unsafe { LLVMPointerType(CGType.GetOrCreateExtensionDefPtrType(context), 0u32) }
        let bitMapPtrTy = unsafe { LLVMPointerType(CGType.GetBitMapType(context), 0u32) }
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
        return unsafe { LLVMPointerType(CGType.GetOrCreateTypeInfoType(context), 0u32) }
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
        let extensionDefPtrPtrTy = unsafe { LLVMPointerType(CGType.GetOrCreateExtensionDefPtrType(context), 0u32) }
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
        return unsafe { LLVMPointerType(CGType.GetOrCreateExtensionDefType(context), 0u32) }
    }

    public static func GetNameOfTypeInfoGV(chirType: Type): String {
        return GetTypeQualifiedName(chirType) + ".ti"
    }

    public static func GetRuntimeTypeName(chirType: Type): String {
        if (let Some(customTy) <- (chirType as CustomType)) {
            let def = customTy.GetCustomTypeDef()
            var name = if (def.GetPackageName().isEmpty()) {
                def.GetSrcCodeIdentifier()
            } else {
                def.GetPackageName() + ":" + def.GetSrcCodeIdentifier()
            }
            let typeArgs = chirType.GetTypeArgs()
            if (!typeArgs.isEmpty()) {
                var argsText = ""
                var idx: Int64 = 0
                for (argTy in typeArgs) {
                    if (idx > 0) {
                        argsText += ","
                    }
                    argsText += CGType.GetRuntimeTypeName(argTy)
                    idx++
                }
                name += "<" + argsText + ">"
            }
            return name
        }
        return chirType.ToString()
    }

    public static func GetNameOfTypeTemplateGV(chirType: Type): String {
        if (chirType.IsTuple()) {
            return "Tuple.tt"
        }
        if (chirType.IsRawArray()) {
            return "RawArray.tt"
        }
        if (chirType.IsVArray()) {
            return "VArray.tt"
        }
        if (chirType.IsCPointer()) {
            return "CPointer.tt"
        }
        if (chirType.IsFunc() || chirType.IsCFunc()) {
            return "CFunc.tt"
        }
        if (chirType.IsBox()) {
            return "Box.tt"
        }
        if (let Some(customTy) <- (chirType as CustomType)) {
            if (IsAutoEnvBaseType(customTy)) {
                return "Closure.tt"
            }
            let def = customTy.GetCustomTypeDef()
            let packageName = if (let Some(genericDecl) <- def.GetGenericDecl()) {
                genericDecl.GetPackageName()
            } else {
                def.GetPackageName()
            }
            return packageName + ":" + GetCustomTypeIdentifier(customTy) + ".tt"
        }
        return chirType.ToString() + ".tt"
    }
}

public class CGTIType <: CGType {
    public init(cgMod: CGModule) {
        super(cgMod, cgMod.GetCGContext(), Type(TypeKind.TYPE_INVALID), cgTypeKind: CGTypeKind.CG_TI)
    }

    protected override func GenLLVMType(): LLVMTypeRef {
        return CGType.GetOrCreateTypeInfoPtrType(cgCtx.GetLLVMContext())
    }
}

public class CGTypeMgr {
    public static func GetConcreteCGTypeFor(cgMod: CGModule, chirType: Type, extraInfo!: TypeExtraInfo = TypeExtraInfo()): CGType {
        return match (chirType.GetTypeKind()) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 | TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 |
                TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 | TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 |
                TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE | TypeKind.TYPE_FLOAT16 |
                TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 | TypeKind.TYPE_RUNE | TypeKind.TYPE_BOOLEAN |
                TypeKind.TYPE_UNIT | TypeKind.TYPE_NOTHING | TypeKind.TYPE_VOID =>
                    CGPrimitiveType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_CSTRING => CGCStringType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_TUPLE => CGTupleType(cgMod, cgMod.GetCGContext(), chirType, extraInfo)
            case TypeKind.TYPE_STRUCT => CGStructType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_ENUM => CGEnumType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_FUNC => CGType(cgMod, cgMod.GetCGContext(), chirType, cgTypeKind: CGTypeKind.CG_FUNCTION)
            case TypeKind.TYPE_CLASS => CGClassType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_VARRAY => CGVArrayType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_RAWARRAY => CGArrayType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_REFTYPE => CGRefType(cgMod, cgMod.GetCGContext(), chirType, extraInfo.addrspace)
            case TypeKind.TYPE_BOXTYPE => CGBoxType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_CPOINTER => CGCPointerType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_GENERIC => CGGenericType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_THIS => CGThisType(cgMod, cgMod.GetCGContext(), chirType)
            case TypeKind.TYPE_INVALID => CGType(cgMod, cgMod.GetCGContext(), chirType)
        }
    }
}
