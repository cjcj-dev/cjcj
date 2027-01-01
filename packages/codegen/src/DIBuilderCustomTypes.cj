package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.MockMode
import cjcj::utils.CJC_ASSERT

extend DIBuilder {
    private func CreateInterfaceType(interfaceTy: ArenaTypeRef): LLVMMetadataRef {
        let interfaceDef = interfaceTy.GetClassDef()
        let mangledName = interfaceTy.ToString()

        let position = interfaceDef.GetDebugLocation()
        let name = "Interface$" + GenerateCustomTypeName(interfaceTy, needPkgPrefix: false)
        let diFile = GetOrCreateFile(position)
        let classSize = 64u64
        let defPackage = createNameSpace(compileUnit, interfaceDef.GetPackageName(), false)
        let tag = DW_TAG_class_type
        var fwdDecl = createReplaceableCompositeType(tag, name, defPackage, diFile,
            position.GetBeginPos().line, 0u32, classSize, 0u32, FlagTypePassByReference, mangledName)
        fwdDecl = replaceWithDistinct(fwdDecl)
        typeCache[interfaceTy.id] = fwdDecl
        let elements = ArrayList<LLVMMetadataRef>()
        CreateInheritedInterface(elements, fwdDecl, interfaceTy)
        let builder = cgMod.GetCGContext().declarations
        for ((method, instFuncType) in GetInstAbstractMethodTypes(interfaceTy, builder)) {
            let funcIdentifier = GenerateGenericFuncName(method.GetSrcCodeIdentifier(), method.GetGenericTypeParams())
            let funcName = method.GetIdentifierWithoutPrefix()
            let hasThis = !method.TestAttr(Attribute.STATIC)
            let funcType = CreateFuncType(instFuncType, hasThis: hasThis)
            let flags = FlagPrototyped
            let spFlags = if (method.TestAttr(Attribute.ABSTRACT)) { SPFlagPureVirtual } else { 0u32 }
            let funcElement = createFunction(fwdDecl, funcIdentifier, funcName, diFile, 0u32, funcType, 0u32,
                flags, spFlags)
            elements.add(funcElement)
            unsafe { LLVMDIBuilderFinalizeSubprogram(raw, funcElement) }
        }
        CreateGetGenericFunc(interfaceTy, fwdDecl, elements)
        fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(elements))
        return createTypedef(fwdDecl, GenerateCustomTypeName(interfaceTy, needPkgPrefix: false), diFile, 0u32,
            compileUnit)
    }

    private func GetClassSize(classLayout: LLVMTypeRef): UInt64 {
        return GetTypeSize(classLayout)
    }

    private func CreateCapturedVars(classTy: ArenaTypeRef): LLVMMetadataRef {
        let classLayout = cgMod.GetArenaCGType(classTy).GetLayoutType()
        let classSize = GetClassSize(classLayout) + 64u64
        let tag = DW_TAG_class_type
        var fwdDecl = createReplaceableCompositeType(tag, "$CapturedVars", namespaceScope, defaultFile, 0u32,
            0u32, classSize, 0u32, FlagTypePassByReference, classTy.ToString())
        fwdDecl = replaceWithDistinct(fwdDecl)
        let elements = ArrayList<LLVMMetadataRef>()
        let superDiType = GetOrCreateObjectClassType()
        let inheritType = createInheritance(fwdDecl, superDiType, 0u64, 0u32, FlagZero)
        elements.add(inheritType)
        typeCache[classTy.id] = fwdDecl
        CreateClassMemberType(classTy, classLayout, elements, fwdDecl)
        fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(elements))
        return fwdDecl
    }

    private func CreateClassMemberType(classTy: ArenaTypeRef, classLayout: LLVMTypeRef,
        elements: ArrayList<LLVMMetadataRef>, fwdDecl: LLVMMetadataRef): Unit {
        let classDef = classTy.GetClassDef()
        let position = classDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        // the new objLayout of Class does not have object.
        let chirBuilder = cgMod.GetCGContext().declarations
        let superClassTy = classTy.GetSuperClassTy(builder: chirBuilder).getOrThrow()
        var idx = superClassTy.GetInstantiatedMemberTys(chirBuilder).size
        let memberTys = classTy.GetInstantiatedMemberTys(chirBuilder)
        CJC_ASSERT(idx + classDef.GetDirectInstanceVarNum() == memberTys.size)
        for (member in classDef.GetDirectInstanceVars()) {
            if (member.TestAttr(Attribute.NO_DEBUG_INFO) &&
                classDef.decls.pkg.IsAutoEnvClass(classDef.id)) {
                idx++
                continue
            }
            let elementIndex = if (classDef.decls.pkg.IsAutoEnvClass(classDef.id)) { idx + 2 } else { idx }
            let elementTy = memberTys[idx]
            var elemType = GetOrCreateType(elementTy)
            let cgElemType = unsafe { LLVMStructGetTypeAtIndex(classLayout, UInt32(elementIndex)) }
            if (IsReferenceType(elementTy, cgMod) && !IsOption(elementTy)) {
                elemType = CreatePointerType(elemType)
            }
            let bitInSize = GetTypeSize(cgElemType)
            let offset = cgMod.GetOffsetOfElement(classLayout, UInt32(elementIndex)) * 8u64 + 64u64
            let align = MemberAlignmentInBits(classLayout, cgElemType)
            let memberType = createMemberType(fwdDecl, member.name, diFile, member.loc.GetBeginPos().line,
                bitInSize, align, offset, FlagZero, elemType)
            elements.add(memberType)
            idx++
        }
    }

    private func CreateGenericClassType(classTy: ArenaTypeRef): LLVMMetadataRef {
        let classDef = classTy.GetClassDef()
        let identifier = classTy.ToString()
        let position = classDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let defPackage = createNameSpace(compileUnit, classDef.GetPackageName(), false)
        let name = GenerateCustomTypeName(classTy, needPkgPrefix: false)
        let tag = DW_TAG_class_type
        let size = 64u64 + UInt64(classDef.GetDirectInstanceVars().size) * 64u64
        var fwdDecl = createReplaceableCompositeType(tag, name, defPackage, diFile,
            position.GetBeginPos().line, 0u32, size, 0u32, FlagTypePassByReference, identifier)
        fwdDecl = replaceWithDistinct(fwdDecl)
        typeCache[classTy.id] = fwdDecl
        let elements = ArrayList<LLVMMetadataRef>()
        let builder = cgMod.GetCGContext().declarations
        let superDiType = GetOrCreateType(classTy.GetSuperClassTy(builder: builder).getOrThrow())
        let inheritType = createInheritance(fwdDecl, superDiType, 0u64, 0u32, FlagZero)
        elements.add(inheritType)
        CreateInheritedInterface(elements, fwdDecl, classTy)
        CreateCustomTypeMember(classDef.GetDirectInstanceVars(), elements, fwdDecl, diFile)
        CreateMethodType(classDef, elements, fwdDecl)
        CreateGetGenericFunc(classTy, fwdDecl, elements)
        fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(elements))
        return fwdDecl
    }

    func CreateClassType(classTy: ArenaTypeRef): LLVMMetadataRef {
        let classDef = classTy.GetClassDef()
        let identifier = classTy.ToString()
        if (cgMod.GetArenaCGType(classTy).GetSize().isNone()) {
            return CreateGenericClassType(classTy)
        }

        if (ArenaDefinitionMatches(classDef, "std.core", "Object")) {
            return GetOrCreateObjectClassType()
        }
        if (classDef.IsInterface()) {
            return CreateInterfaceType(classTy)
        }
        if (classTy.IsAutoEnvBase()) {
            return CreateClosureType(classTy)
        } else if (classDef.decls.pkg.IsAutoEnvClass(classDef.id)) {
            return CreateCapturedVars(classTy)
        }
        let classLayout = cgMod.GetArenaCGType(classTy).GetLayoutType()
        CJC_ASSERT(unsafe { LLVMIsOpaqueStruct(classLayout) } == 0)
        let position = classDef.GetDebugLocation()
        var name = ""
        if (classDef.decls.pkg.IsCapturedClass(classDef.id)) {
            name = "$Captured_"
            let capturedTy = DeRef(classDef.GetDirectInstanceVar(0).ty)
            if (capturedTy.IsCustomType()) {
                name += GenerateCustomTypeName((capturedTy), needPkgPrefix: false)
            } else {
                name += GenerateTypeName(capturedTy)
            }
        } else {
            name = GenerateCustomTypeName(classTy, needPkgPrefix: false)
        }
        let diFile = GetOrCreateFile(position)
        let classSize = GetClassSize(classLayout) + 64u64
        let builder = cgMod.GetCGContext().declarations
        let superDiType = GetOrCreateType(classTy.GetSuperClassTy(builder: builder).getOrThrow())
        let defPackage = createNameSpace(compileUnit, classDef.GetPackageName(), false)
        let tag = DW_TAG_class_type
        var fwdDecl = createReplaceableCompositeType(tag, name, defPackage, diFile,
            position.GetBeginPos().line, 0u32, classSize, 0u32, FlagTypePassByReference, identifier)
        fwdDecl = replaceWithDistinct(fwdDecl)
        typeCache[classTy.id] = fwdDecl
        let elements = ArrayList<LLVMMetadataRef>()
        let inheritType = createInheritance(fwdDecl, superDiType, 0u64, 0u32, FlagZero)
        elements.add(inheritType)
        CreateInheritedInterface(elements, fwdDecl, classTy)
        CreateClassMemberType(classTy, classLayout, elements, fwdDecl)
        CreateMethodType(classDef, elements, fwdDecl)
        fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(elements))
        return fwdDecl
    }

    func CreateStructType(structTy: ArenaTypeRef, boxTy!: Option<ArenaTypeRef> = None): LLVMMetadataRef {
        let structDef = structTy.GetStructDef()
        let identifier = structTy.ToString()
        let cgStructType = cgMod.GetArenaCGType(structTy)
        let position = structDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let defPackage = createNameSpace(compileUnit, structDef.GetPackageName(), false)
        let name = GenerateCustomTypeName(structTy, needPkgPrefix: false)
        let structSize = if (let Some(bytes) <- cgStructType.GetSize()) {
            UInt64(bytes) * 8u64
        } else {
            let size = 64u64 + UInt64(structDef.GetAllInstanceVars().size) * 64u64
            var fwdDecl = createForwardStruct(defPackage, name, diFile, position.GetBeginPos().line,
                size, 0u32, FlagZero, identifier)
            typeCache[structTy.id] = fwdDecl
            let elements = ArrayList<LLVMMetadataRef>()
            CreateInheritedInterface(elements, fwdDecl, structTy)
            CreateCustomTypeMember(structDef.GetAllInstanceVars(), elements, fwdDecl, diFile)
            CreateMethodType(structDef, elements, fwdDecl)
            CreateGetGenericFunc(structTy, fwdDecl, elements)
            fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(elements))
            typeCache[structTy.id] = fwdDecl
            return fwdDecl
        }
        let structAlign = UInt32(cgStructType.GetAlign().getOrThrow()) * 8u32
        let boxOffset = if (boxTy.isSome()) { 64u64 } else { 0u64 }
        var fwdDecl = createForwardStruct(defPackage, name, diFile, position.GetBeginPos().line,
            structSize + boxOffset, structAlign, FlagZero, "$" + boxOffset.toString() + "_" + identifier)
        typeCache[(boxTy ?? structTy).id] = fwdDecl
        let elements = ArrayList<LLVMMetadataRef>()
        CreateInheritedInterface(elements, fwdDecl, structTy)
        CreateStructMemberType(structTy, cgStructType, elements, fwdDecl, boxTy: boxTy)
        CreateMethodType(structDef, elements, fwdDecl)
        fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(elements))
        typeCache[(boxTy ?? structTy).id] = fwdDecl
        return fwdDecl
    }

    private func CreateStructMemberType(structTy: ArenaTypeRef, cgStructType: ArenaCGType,
        elements: ArrayList<LLVMMetadataRef>, fwdDecl: LLVMMetadataRef,
        boxTy!: Option<ArenaTypeRef> = None): Unit {
        let structDef = structTy.GetStructDef()
        let diFile = GetOrCreateFile(structDef.GetDebugLocation())
        let memberTys = structTy.GetInstantiatedMemberTys(cgMod.GetCGContext().declarations)
        CJC_ASSERT(memberTys.size == structDef.GetAllInstanceVars().size)
        let boxOffset = if (boxTy.isSome()) { 64u64 } else { 0u64 }
        let cgType = cgStructType.GetLLVMType()
        var idx: Int64 = 0
        for (member in structDef.GetAllInstanceVars()) {
            let elementTy = memberTys[idx]
            let elemTy = DeRef(elementTy)
            var elemType = GetOrCreateType(elemTy, isReadOnly: member.TestAttr(Attribute.READONLY))
            if (IsReferenceType(elemTy, cgMod) && !IsOption(elementTy)) {
                elemType = CreatePointerType(elemType)
            }
            let physical = cgStructType.layout.PhysicalFieldIndex(UInt32(idx))
            let cgElemType = unsafe { LLVMStructGetTypeAtIndex(cgType, physical) }
            let align = MemberAlignmentInBits(cgType, cgElemType)
            let bitInSize = GetTypeSize(cgElemType)
            let offset = cgMod.GetOffsetOfElement(cgType, physical) * 8u64 + boxOffset
            elements.add(createMemberType(fwdDecl, member.name, diFile, 1u32, bitInSize, align, offset,
                FlagZero, elemType))
            idx++
        }
    }

    func CreateInheritedInterface(elements: ArrayList<LLVMMetadataRef>, fwdDecl: LLVMMetadataRef,
        customTy: ArenaTypeRef): Unit {
        let builder = cgMod.GetCGContext().declarations
        for (interfaceTy in customTy.GetImplementedInterfaceTysWithoutExtend(builder)) {
            elements.add(createInheritance(fwdDecl, GetOrCreateType(interfaceTy), 0u64, 0u32, FlagZero))
        }
        for (extendDef in customTy.GetCustomTypeDef().GetExtends()) {
            for (interfaceTy in extendDef.GetImplementedInterfaceTys()) {
                elements.add(createInheritance(fwdDecl, GetOrCreateType(interfaceTy), 0u64, 0u32, FlagZero))
            }
        }
    }

    func CreateMethodType(customDef: ArenaDefinition, elements: ArrayList<LLVMMetadataRef>,
        fwdDecl: LLVMMetadataRef): Unit {
        let options = cgMod.GetCGContext().GetCompileOptions()
        let isMockMode = options.mock == MockMode.ON || options.enableCompileTest
        if (customDef.TestAttr(Attribute.IMPORTED) && !isMockMode) {
            return
        }
        let allMethods = customDef.GetType().getOrThrow().GetDeclareAndExtendMethods(
            cgMod.GetCGContext().declarations)
        if (allMethods.isEmpty()) {
            return
        }
        let diFile = GetOrCreateFile(customDef.GetDebugLocation())
        for (method in allMethods) {
            if (method.TestAttr(Attribute.NO_DEBUG_INFO)) {
                continue
            }
            let hasThis = !method.TestAttr(Attribute.STATIC)
            let name = if (IsParaInitFunc(method)) { "" } else {
                GenerateGenericFuncName(method.GetSrcCodeIdentifier(), method.GetOriginalGenericTypeParams())
            }
            let subprogramTy = CreateFuncType((method.GetType().getOrThrow()), hasThis: hasThis)
            var flags = FlagPrototyped
            flags |= if (method.TestAttr(Attribute.PUBLIC)) { FlagPublic } else { FlagZero }
            flags |= if (method.TestAttr(Attribute.STATIC)) { FlagStaticMember } else { FlagZero }
            flags |= if (method.TestAttr(Attribute.PROTECTED)) { FlagProtected } else { FlagZero }
            let spFlags = if (method.TestAttr(Attribute.ABSTRACT)) { SPFlagPureVirtual } else { 0u32 }
            let position = method.GetDebugLocation()
            elements.add(createMethod(fwdDecl, name, method.GetIdentifierWithoutPrefix(), diFile,
                position.GetBeginPos().line, subprogramTy, 0u32, 0, LLVMNullMetadata(), flags, spFlags))
        }
    }

    private func CreateCustomTypeMember(members: ArrayList<ArenaField>,
        elements: ArrayList<LLVMMetadataRef>, fwdDecl: LLVMMetadataRef, diFile: LLVMMetadataRef): Unit {
        var memberType = CreateTypeInfoMember(fwdDecl, diFile)
        elements.add(memberType)
        var offset = 0u64
        for (member in members) {
            let elemType = GetOrCreateType(member.ty)
            let bitInSize = GetSizeInBits(elemType)
            offset += bitInSize
            memberType = createMemberType(fwdDecl, member.name, diFile, member.loc.GetBeginPos().line,
                bitInSize, 0u32, offset, FlagZero, elemType)
            elements.add(memberType)
        }
    }

    func CreateGetGenericFunc(customTy: ArenaTypeRef, fwdDecl: LLVMMetadataRef,
        elements: ArrayList<LLVMMetadataRef>): Unit {
        if (!customTy.IsGenericRelated()) {
            return
        }
        let defType = GetOrCreateType(customTy.GetCustomTypeDef().GetType().getOrThrow())
        let subroutineType = CreateSubroutineType(ArrayList<LLVMMetadataRef>([defType]))
        let funcElement = createFunction(fwdDecl, "$GetGenericDef", "$GetGenericDef", defaultFile, 0u32,
            subroutineType, 0u32, FlagPrototyped, 0u32)
        elements.add(funcElement)
        unsafe { LLVMDIBuilderFinalizeSubprogram(raw, funcElement) }
    }
}
