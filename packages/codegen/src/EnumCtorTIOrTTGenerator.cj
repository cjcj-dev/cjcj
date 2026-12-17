package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.OSType
import cjcj::utils.CJC_ASSERT

public class EnumCtorLayout {
    public var fieldTypes: ArrayList<ArenaTypeRef> = ArrayList<ArenaTypeRef>()
    public var size: UInt32 = 0u32
    public var align: UInt32 = 1u32
    public var offsets: LLVMValueRef = LLVMNullValue()

    public init() {}
}

public class EnumCtorTIOrTTGenerator {
    private let cgMod: CGModule
    private let cgCtx: CGContext
    private let chirEnumType: ArenaTypeRef
    private let ctorIndex: Int64

    public init(cgMod: CGModule, chirEnumType: ArenaTypeRef, ctorIndex: Int64) {
        this.cgMod = cgMod
        this.cgCtx = cgMod.GetCGContext()
        this.chirEnumType = chirEnumType
        this.ctorIndex = ctorIndex
    }

    public func Emit(): Unit {
        let cgEnumType = cgMod.GetArenaCGType(chirEnumType)
        if (cgEnumType.IsDynamicGI()) {
            EmitForDynamicGI()
        } else if (cgEnumType.IsStaticGI()) {
            EmitForStaticGI()
        } else if (cgEnumType.IsConcrete()) {
            EmitForConcrete()
        } else {
            CJC_ASSERT(false)
        }
    }

    private func EmitForDynamicGI(): Unit {
        let enumDef = chirEnumType.GetEnumDef()
        let tt = cgMod.GetOrCreateEnumCtorTIOrTT(chirEnumType, ctorIndex)
        if (unsafe { LLVMIsDeclaration(tt) } == 0 || enumDef.TestAttr(Attribute.IMPORTED) ||
            enumDef.TestAttr(Attribute.NON_RECOMPILE)) {
            return
        }
        if (!cgMod.OwnsCustomTypeDef(enumDef)) {
            return
        }

        GenerateGenericEnumCtorTypeTemplate(tt)
        var linkageType = LinkageOfCustomTypeDef(enumDef)
        if (LLVMLinkageValue(linkageType) == LLVMLinkageValue(LLVMLinkage.Internal)) {
            linkageType = if (enumDef.GetPackageName() != cgCtx.GetCurrentPkgName()) {
                LLVMLinkage.LinkOnceODR
            } else {
                LLVMLinkage.Private
            }
        }
        AddLinkageTypeMetadata(tt, linkageType, cgCtx.IsCGParallelEnabled())
    }

    private func EmitForStaticGI(): Unit {
        let ti = cgMod.GetOrCreateEnumCtorTIOrTT(chirEnumType, ctorIndex)
        if (unsafe { LLVMIsDeclaration(ti) } == 0) {
            return
        }

        GenerateNonGenericEnumCtorTypeInfo(ti)
        let linkageType = if (cgCtx.GetCompileOptions().target.os != OSType.WINDOWS) {
            LLVMLinkage.LinkOnceODR
        } else {
            LLVMLinkage.Private
        }
        AddLinkageTypeMetadata(ti, linkageType, false)
        if (cgCtx.GetCompileOptions().target.os == OSType.LINUX) {
            // Static cases are instantiated in each DSO, like the enclosing generic TI.
            unsafe { LLVMSetVisibility(ti, 1) }
        }
    }

    private func EmitForConcrete(): Unit {
        let enumDef = chirEnumType.GetEnumDef()
        let ti = cgMod.GetOrCreateEnumCtorTIOrTT(chirEnumType, ctorIndex)
        if (unsafe { LLVMIsDeclaration(ti) } == 0 || enumDef.TestAttr(Attribute.IMPORTED) ||
            enumDef.TestAttr(Attribute.NON_RECOMPILE)) {
            return
        }
        if (!cgMod.OwnsCustomTypeDef(enumDef)) {
            return
        }

        GenerateNonGenericEnumCtorTypeInfo(ti)
        var linkageType = LinkageOfCustomTypeDef(enumDef)
        if (LLVMLinkageValue(linkageType) == LLVMLinkageValue(LLVMLinkage.Internal)) {
            linkageType = if (enumDef.GetPackageName() != cgCtx.GetCurrentPkgName()) {
                LLVMLinkage.LinkOnceODR
            } else {
                LLVMLinkage.Private
            }
        }
        // Concrete cases are owned by the enum's package. Keep its linkage on Linux so
        // the backend can use a local alias without hiding the definition from importers.
        let os = cgCtx.GetCompileOptions().target.os
        if (os != OSType.WINDOWS && os != OSType.LINUX) {
            linkageType = LLVMLinkage.LinkOnceODR
        }
        AddLinkageTypeMetadata(ti, linkageType, cgCtx.IsCGParallelEnabled())
    }

    private func GenerateNonGenericEnumCtorTypeInfo(ti: LLVMValueRef): Unit {
        let llvmCtx = cgMod.GetLLVMContext()
        let i8Ty = unsafe { LLVMInt8TypeInContext(llvmCtx.raw) }
        let i16Ty = unsafe { LLVMInt16TypeInContext(llvmCtx.raw) }
        let i32Ty = unsafe { LLVMInt32TypeInContext(llvmCtx.raw) }
        let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
        let i8PtrNull = unsafe { LLVMConstNull(i8PtrTy) }

        let className = cgMod.GetEnumCaseClassName(chirEnumType, ctorIndex)
        let tiName = className + ".ti"
        let paramTypes = cgMod.EnumConstructorParams(chirEnumType, ctorIndex)
        let cgEnumType = cgMod.GetArenaCGType(chirEnumType)
        var layout = EnumCtorLayout()
        if (cgEnumType.IsOptionLikeRef() || cgEnumType.IsOptionLikeT()) {
            layout = GenLayoutForReferenceType(tiName, className)
        } else if (cgEnumType.IsOptionLikeStructNiche()) {
            let fields = ArrayList<ArenaTypeRef>([ArenaCGType.GetZeroSizedCGType(cgMod).GetOriginal(),
                cgEnumType.GetAssociatedValueTypeOfOptionLike().getOrThrow()])
            layout = ComputeLLVMLayout(fields, tiName, className)
            layout.size = UInt32(cgEnumType.GetSize().getOrThrow())
            layout.align = UInt32(cgEnumType.GetAlign().getOrThrow())
        } else if (cgEnumType.IsZeroSizeEnum()) {
            layout = GenLayoutForZeroSize(paramTypes, tiName, className)
        } else if (cgEnumType.IsTrivial()) {
            layout = GenLayoutForTrivial(tiName)
        } else {
            layout = GenLayoutForStructure(cgEnumType, paramTypes, tiName, className)
        }

        let fieldsTypes = layout.fieldTypes
        let fields = Array<ChirTypeId>(fieldsTypes.size, { i => cgMod.ArenaTypeId(fieldsTypes[i]) })
        let layoutType = if (cgEnumType.IsOptionLikeStructNiche()) { cgEnumType.GetLayoutType() }
            else { GetLLVMStructType(cgMod, fieldsTypes, GetClassObjLayoutName(className)) }
        let typeInfoVec = ArrayList<LLVMValueRef>(Array<LLVMValueRef>(TypeInfoLayout.FieldCount, { _: Int64 => LLVMNullValue() }))
        typeInfoVec[TypeInfoLayout.typeInfoNameIndex] = cgMod.GenerateTypeNameConstantString(className, false)
        typeInfoVec[TypeInfoLayout.typeIndex] = unsafe { LLVMConstInt(i8Ty, UG_COMMON_ENUM_KIND, 0) }
        typeInfoVec[TypeInfoLayout.flagIndex] = unsafe { LLVMConstInt(i8Ty, 0u64, 0) }
        typeInfoVec[TypeInfoLayout.fieldNumIndex] = unsafe { LLVMConstInt(i16Ty, UInt64(fieldsTypes.size), 0) }
        typeInfoVec[TypeInfoLayout.instanceSizeIndex] = unsafe { LLVMConstInt(i32Ty, UInt64(layout.size), 0) }
        typeInfoVec[TypeInfoLayout.gctibIndex] = unsafe { LLVMConstNull(LLVMPointerType(ArenaCGType.GetBitMapType(llvmCtx), 0u32)) }
        typeInfoVec[TypeInfoLayout.uuidIndex] = unsafe { LLVMConstNull(i32Ty) }
        typeInfoVec[TypeInfoLayout.alignIndex] = unsafe { LLVMConstInt(i8Ty, UInt64(layout.align), 0) }
        typeInfoVec[TypeInfoLayout.typeArgsNumIndex] = GenTypeArgsNumOfTypeInfo()
        typeInfoVec[TypeInfoLayout.validInheritNumIndex] = unsafe { LLVMConstInt(i16Ty, INHERITED_CLASS_NUM_FE_FLAG, 0) }
        typeInfoVec[TypeInfoLayout.fieldOffsetsIndex] = layout.offsets
        typeInfoVec[TypeInfoLayout.sourceGenericIndex] = GenSourceGenericOfTypeInfo()
        typeInfoVec[TypeInfoLayout.typeArgsIndex] = GenTypeArgsOfTypeInfo()
        typeInfoVec[TypeInfoLayout.fieldsIndex] = cgMod.GetArenaLLVMDeclarations().TypeInfos.EnumCtorFieldInfos(tiName, fields)
        typeInfoVec[TypeInfoLayout.superTypeInfoIndex] = cgMod.GetArenaCGType(chirEnumType).GetTypeInfo()
        typeInfoVec[TypeInfoLayout.vExtensionDataStartIndex] = unsafe { LLVMConstNull(LLVMPointerType(ArenaCGType.GetOrCreateExtensionDefPtrType(llvmCtx), 0u32)) }
        typeInfoVec[TypeInfoLayout.mTableDescIndex] = i8PtrNull
        typeInfoVec[TypeInfoLayout.reflectInfoIndex] = i8PtrNull

        unsafe {
            LLVMSetInitializer(ti, TypeInfoConstStruct(ArenaCGType.GetOrCreateTypeInfoType(llvmCtx), typeInfoVec))
        }
        addAttribute(ti, GC_KLASS_ATTR)
        LLVMSetGlobalLayoutMetadata(llvmCtx, ti, GC_TYPE_META_NAME, layoutType)
        if (!cgCtx.GetCompileOptions().disableReflection) {
            let mangledName = cgMod.EnumConstructorFactory(chirEnumType, ctorIndex)
            LLVMSetGlobalMetadata(llvmCtx, ti, "Reflection", CreateReflectionMetadata(llvmCtx, mangledName))
        }
        cgCtx.RegisterStaticGIName(tiName)
    }

    private func GenTypeArgsNumOfTypeInfo(): LLVMValueRef {
        return unsafe {
            LLVMConstInt(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), UInt64(chirEnumType.GetGenericArgs().size),
                0)
        }
    }

    private func GenTypeArgsOfTypeInfo(): LLVMValueRef {
        let llvmCtx = cgMod.GetLLVMContext()
        let i8Ty = unsafe { LLVMInt8TypeInContext(llvmCtx.raw) }
        let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
        let typeArgsNum = chirEnumType.GetGenericArgs().size
        if (typeArgsNum == 0) {
            return unsafe { LLVMConstNull(i8PtrTy) }
        }
        let typeInfoPtrTy = ArenaCGType.GetOrCreateTypeInfoPtrType(llvmCtx)
        let typeOfGenericArgsGV = unsafe { LLVMArrayType(typeInfoPtrTy, UInt32(typeArgsNum)) }
        let typeInfoOfGenericArgs = GetOrInsertCodeGenGlobal(cgMod,
            ArenaCGType.GetNameOfTypeInfoGV(chirEnumType) + ".typeArgs", typeOfGenericArgsGV)
        addAttribute(typeInfoOfGenericArgs, CJTI_TYPE_ARGS_ATTR)
        unsafe {
            LLVMSetGlobalConstant(typeInfoOfGenericArgs, 1)
            LLVMSetUnnamedAddress(typeInfoOfGenericArgs, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
        }
        AddLinkageTypeMetadata(typeInfoOfGenericArgs, LLVMLinkage.Private, false)
        return unsafe { LLVMConstBitCast(typeInfoOfGenericArgs, i8PtrTy) }
    }

    private func GenSourceGenericOfTypeInfo(): LLVMValueRef {
        let p0i8 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
        if (chirEnumType.GetCustomTypeDef().IsGenericDef()) {
            let genericDecl = chirEnumType.GetCustomTypeDef()
            let genericEnumType = (genericDecl.GetType().getOrThrow().AsEnumType()) ??
                throw IllegalStateException("generic enum decl requires EnumType")
            return unsafe { LLVMConstBitCast(cgMod.GetOrCreateEnumCtorTIOrTT(genericEnumType, ctorIndex), p0i8) }
        }
        return unsafe { LLVMConstNull(p0i8) }
    }

    private func GenerateGenericEnumCtorTypeTemplate(tt: LLVMValueRef): Unit {
        let llvmCtx = cgMod.GetLLVMContext()
        let i8Ty = unsafe { LLVMInt8TypeInContext(llvmCtx.raw) }
        let i8PtrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
        let i16Ty = unsafe { LLVMInt16TypeInContext(llvmCtx.raw) }
        let i8PtrNull = unsafe { LLVMConstNull(i8PtrTy) }

        let className = cgMod.GetEnumCaseClassName(chirEnumType, ctorIndex)
        let ttName = className + ".tt"
        let paramTypes = cgMod.EnumConstructorParams(chirEnumType, ctorIndex)
        let cgEnumType = cgMod.GetArenaCGType(chirEnumType)
        var layout = EnumCtorLayout()
        if (cgEnumType.IsOptionLikeRef() || cgEnumType.IsOptionLikeT()) {
            layout = GenLayoutForReferenceType(ttName, className)
        } else if (cgEnumType.IsZeroSizeEnum()) {
            layout = GenLayoutForZeroSize(paramTypes, ttName, className)
        } else if (cgEnumType.IsTrivial()) {
            layout = GenLayoutForTrivial(ttName)
        } else {
            layout = GenLayoutForStructure(cgEnumType, paramTypes, ttName, className)
        }

        let infos = cgMod.GetArenaLLVMDeclarations().TypeInfos
        let enumId = cgMod.ArenaTypeId(chirEnumType)
        let fieldTypes = layout.fieldTypes
        let fields = Array<ChirTypeId>(fieldTypes.size, { i => cgMod.ArenaTypeId(fieldTypes[i]) })
        let fieldsFns = infos.GenEnumCtorFields(enumId, ttName, fields)

        let typeTemplateVec = ArrayList<LLVMValueRef>()
        typeTemplateVec.add(cgMod.GenerateTypeNameConstantString(className, false))
        typeTemplateVec.add(unsafe { LLVMConstInt(i8Ty, UG_COMMON_ENUM_KIND, 0) })
        typeTemplateVec.add(unsafe { LLVMConstInt(i8Ty, 0u64, 0) })
        typeTemplateVec.add(unsafe { LLVMConstInt(i16Ty, UInt64(layout.fieldTypes.size), 0) })
        typeTemplateVec.add(GenTypeArgsNumOfTypeTemplate())
        typeTemplateVec.add(fieldsFns)
        typeTemplateVec.add(infos.GenEnumCtorSuper(enumId, ttName))
        typeTemplateVec.add(i8PtrNull)
        typeTemplateVec.add(unsafe { LLVMConstNull(i8PtrTy) })
        typeTemplateVec.add(unsafe { LLVMConstNull(LLVMPointerType(ArenaCGType.GetOrCreateExtensionDefPtrType(llvmCtx), 0u32)) })
        typeTemplateVec.add(unsafe { LLVMConstInt(i16Ty, 0u64, 0) })
        if (!cgCtx.GetCompileOptions().disableReflection) {
            let mangledName = cgMod.EnumConstructorFactory(chirEnumType, ctorIndex)
            LLVMSetGlobalMetadata(llvmCtx, tt, "Reflection", CreateReflectionMetadata(llvmCtx, mangledName))
        }
        unsafe {
            LLVMSetInitializer(tt, TypeInfoConstStruct(ArenaCGType.GetOrCreateTypeTemplateType(llvmCtx), typeTemplateVec))
        }
        addAttribute(tt, TYPE_TEMPLATE_ATTR)
    }

    private func GenTypeArgsNumOfTypeTemplate(): LLVMValueRef {
        return unsafe {
            LLVMConstInt(LLVMInt16TypeInContext(cgMod.GetLLVMContext().raw),
                UInt64(chirEnumType.GetGenericArgs().size), 0)
        }
    }

    private func ComputeLLVMLayout(fields: ArrayList<ArenaTypeRef>, tiName: String, className: String): EnumCtorLayout {
        let layout = EnumCtorLayout()
        for (field in fields) {
            layout.fieldTypes.add(field)
        }
        let layoutType = GetLLVMStructType(cgMod, layout.fieldTypes, GetClassObjLayoutName(className))
        layout.size = UInt32(cgMod.GetTypeSize(layoutType))
        layout.align = UInt32(cgMod.GetABITypeAlignment(layoutType))
        layout.offsets = cgMod.GetArenaLLVMDeclarations().TypeInfos.EnumCtorOffsets(tiName, layoutType)
        return layout
    }

    private func GenLayoutForReferenceType(tiName: String, className: String): EnumCtorLayout {
        let layout = EnumCtorLayout()
        layout.size = 8u32
        layout.align = 8u32
        let cgEnumType = cgMod.GetArenaCGType(chirEnumType)
        layout.fieldTypes.add(ArenaCGType.GetZeroSizedCGType(cgMod).GetOriginal())
        if (cgEnumType.IsOptionLikeT()) {
            layout.fieldTypes.add(ArenaCGType.GetRefTypeOfCHIRInt8(cgCtx.declarations))
        } else {
            layout.fieldTypes.add(cgEnumType.GetAssociatedValueTypeOfOptionLike().getOrThrow())
        }
        let layoutType = GetLLVMStructType(cgMod, layout.fieldTypes, GetClassObjLayoutName(className))
        layout.offsets = cgMod.GetArenaLLVMDeclarations().TypeInfos.EnumCtorOffsets(tiName, layoutType)
        return layout
    }

    private func GenLayoutForZeroSize(paramTypes: ArrayList<ArenaTypeRef>, tiName: String,
        className: String): EnumCtorLayout {
        let layout = EnumCtorLayout()
        layout.size = 0u32
        layout.align = 1u32
        layout.fieldTypes = paramTypes
        let layoutType = GetLLVMStructType(cgMod, layout.fieldTypes, GetClassObjLayoutName(className))
        layout.offsets = cgMod.GetArenaLLVMDeclarations().TypeInfos.EnumCtorOffsets(tiName, layoutType)
        return layout
    }

    private func GenLayoutForTrivial(tiName: String): EnumCtorLayout {
        let layout = EnumCtorLayout()
        let llvmCtx = cgMod.GetLLVMContext()
        let i32Ty = unsafe { LLVMInt32TypeInContext(llvmCtx.raw) }
        let i32ArrType = unsafe { LLVMArrayType(i32Ty, 1u32) }
        layout.size = 4u32
        layout.align = 4u32
        let typeInfoOfFields = GetOrInsertCodeGenGlobal(cgMod, tiName + ".offsets", i32ArrType)
        let offsetValues = ArrayList<LLVMValueRef>()
        offsetValues.add(unsafe { LLVMConstInt(i32Ty, 0u64, 0) })
        unsafe {
            LLVMSetInitializer(typeInfoOfFields, TypeInfoConstArray(i32Ty, offsetValues))
            LLVMSetLinkage(typeInfoOfFields, LLVMLinkageValue(LLVMLinkage.Private))
            LLVMSetUnnamedAddress(typeInfoOfFields, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
            LLVMSetGlobalConstant(typeInfoOfFields, 1)
        }
        addAttribute(typeInfoOfFields, CJTI_OFFSETS_ATTR)
        layout.fieldTypes.add(cgCtx.declarations.GetInt32Ty())
        layout.offsets = unsafe { LLVMConstBitCast(typeInfoOfFields, LLVMPointerType(i32Ty, 0u32)) }
        return layout
    }

    private func GenLayoutForStructure(cgEnumType: ArenaCGType, paramTypes: ArrayList<ArenaTypeRef>, tiName: String,
        className: String): EnumCtorLayout {
        let layout = EnumCtorLayout()
        let i32Ty = unsafe { LLVMInt32TypeInContext(cgMod.GetLLVMContext().raw) }
        let fields = ArrayList<ArenaTypeRef>()
        if (cgEnumType.IsOptionLikeNonRef()) {
            fields.add(cgCtx.declarations.GetBoolTy())
            fields.add(cgEnumType.GetAssociatedValueTypeOfOptionLike().getOrThrow())
        } else {
            if (cgEnumType.IsOptionLike()) {
                fields.add(cgCtx.declarations.GetBoolTy())
            } else {
                fields.add(cgCtx.declarations.GetInt32Ty())
            }
            for (paramType in paramTypes) {
                fields.add(paramType)
            }
        }
        if (!cgEnumType.IsAllAssociatedValuesAreNonRef()) {
            return ComputeLLVMLayout(fields, tiName, className)
        }
        for (field in fields) {
            layout.fieldTypes.add(field)
        }
        let nonRefLayout = ArenaCGType.ComputeAssociatedNonRefLayout(cgMod, layout.fieldTypes)
        if (ArenaCGType.NeedAndroidArm32AlignedEnumLayout(cgCtx.GetCompileOptions().target)) {
            layout.size = nonRefLayout.size
        }
        layout.align = nonRefLayout.align
        let offsets = ArrayList<LLVMValueRef>()
        var idx: Int64 = 0
        while (idx < layout.fieldTypes.size) {
            offsets.add(unsafe { LLVMConstInt(i32Ty, UInt64(nonRefLayout.offsets[idx]), 0) })
            idx++
        }
        let layoutType = GetLLVMStructType(cgMod, layout.fieldTypes, GetClassObjLayoutName(className))
        if (unsafe { LLVMCountStructElementTypes(layoutType) } == 0u32) {
            layout.offsets = unsafe { LLVMConstNull(LLVMPointerType(i32Ty, 0u32)) }
        } else {
            let i32ArrType = unsafe { LLVMArrayType(i32Ty, UInt32(layout.fieldTypes.size)) }
            let typeInfoOfFields = GetOrInsertCodeGenGlobal(cgMod, tiName + ".offsets", i32ArrType)
            unsafe {
                LLVMSetInitializer(typeInfoOfFields, TypeInfoConstArray(i32Ty, offsets))
                LLVMSetLinkage(typeInfoOfFields, LLVMLinkageValue(LLVMLinkage.Private))
                LLVMSetUnnamedAddress(typeInfoOfFields, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
                LLVMSetGlobalConstant(typeInfoOfFields, 1)
            }
            addAttribute(typeInfoOfFields, CJTI_OFFSETS_ATTR)
            layout.offsets = unsafe { LLVMConstBitCast(typeInfoOfFields, LLVMPointerType(i32Ty, 0u32)) }
        }
        return layout
    }
}

private func CreateReflectionMetadata(context: LLVMContextHandle, mangledName: String): LLVMMetadataRef {
    let inner = ArrayList<LLVMMetadataRef>()
    inner.add(LLVMCreateMDString(context, "enumCtor"))
    inner.add(LLVMCreateMDString(context, mangledName))
    let outer = ArrayList<LLVMMetadataRef>()
    outer.add(LLVMCreateMDTuple(context, inner))
    return LLVMCreateMDTuple(context, outer)
}

private func LinkageOfCustomTypeDef(def: ArenaDefinition): LLVMLinkage {
    return CHIRLinkage2LLVMLinkage(def.decls.pkg.DefinitionLinkTypeInfo(def.id))
}
