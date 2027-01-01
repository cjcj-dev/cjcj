package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT

private func GetOptionLikeArgTy(enumTy: ArenaTypeRef, cgMod: CGModule): ArenaTypeRef {
    let cgType = cgMod.GetArenaCGType(enumTy)
    let index: Int64 = if (cgType.IsAntiOptionLike()) { 1 } else { 0 }
    let someCtor = enumTy.GetConstructorInfos(cgMod.GetCGContext().declarations)[index]
    return DeRef(someCtor.funcType.getOrThrow().GetParamTypes()[0])
}

private func IsBoxSelf(ty: ArenaTypeRef, cgMod: CGModule): Bool {
    let box = ty.AsBoxType() ?? return false
    let baseTy = box.GetBaseType()
    let cgType = cgMod.GetArenaCGType(baseTy)
    if (baseTy.IsEnum() && cgType.IsOptionLike()) {
        let enumTy = baseTy
        let argTy = DeRef(GetOptionLikeArgTy(enumTy, cgMod))
        return argTy == baseTy || argTy == box
    }
    return false
}

extend DIBuilder {
    func CreateEnumType(enumTy: ArenaTypeRef, boxTy!: Option<ArenaTypeRef> = None): LLVMMetadataRef {
        let enumDef = enumTy.GetEnumDef()
        let enumMembers = ArrayList<LLVMMetadataRef>()
        let identifier = enumTy.ToString()
        let cgType = cgMod.GetArenaCGType(enumTy)
        if (cgMod.GetArenaCGType(enumTy).GetSize().isNone()) {
            let position = enumDef.GetDebugLocation()
            let diFile = GetOrCreateFile(position)
            let defPackage = createNameSpace(compileUnit, enumDef.GetPackageName(), false)
            CJC_ASSERT(cgType.IsOptionLike() || cgType.IsAllAssociatedValuesAreNonRef())
            var prefix = "E3$"
            if (cgType.IsOptionLike()) {
                prefix = if (enumTy.IsOption()) { "" } else { "E2$" }
            }
            let name = prefix + GenerateCustomTypeName(enumTy, needPkgPrefix: false)
            var size = 64u64 + UInt64(enumDef.GetAllInstanceVars().size) * 64u64
            if (cgType.IsOptionLike()) {
                size += 32u64
            }
            var fwdDecl = createForwardStruct(defPackage, name, diFile, position.GetBeginPos().line,
            size, 0u32, FlagZero, identifier)
            typeCache[enumTy.id] = fwdDecl
            CreateInheritedInterface(enumMembers, fwdDecl, enumTy)
            if (cgType.IsOptionLike()) {
                let constructorType = GetOrCreateEnumCtorType(enumTy)
                let ctorSize = if (cgType.IsOptionLike()) { 8u64 } else { 32u64 }
                enumMembers.add(createMemberType(fwdDecl, "constructor", diFile, 0u32, ctorSize, 0u32,
                    64u64, FlagZero, constructorType))
            }
            CreateMethodType(enumDef, enumMembers, fwdDecl)
            CreateGetGenericFunc(enumTy, fwdDecl, enumMembers)
            fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(enumMembers))
            typeCache[enumTy.id] = fwdDecl
            return fwdDecl
        }
        let isOption = enumTy.IsOption() && cgMod.GetArenaCGType(enumTy).IsOptionLike()
        var fwdDecl = if (enumDef.IsAllCtorsTrivial()) {
            CreateTrivial(enumTy, enumMembers)
        } else if (isOption || cgType.IsOptionLike()) {
            CreateEnumOptionType(enumTy, enumMembers, boxTy: boxTy)
        } else if (cgType.IsAllAssociatedValuesAreNonRef()) {
            CreateEnumWithNonRefArgsType(enumTy, enumMembers)
        } else {
            CreateEnumWithArgsType(enumTy, enumMembers, boxTy: boxTy)
        }
        typeCache[enumTy.id] = fwdDecl
        CreateInheritedInterface(enumMembers, fwdDecl, enumTy)
        CreateMethodType(enumDef, enumMembers, fwdDecl)
        fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(enumMembers))
        typeCache[enumTy.id] = fwdDecl
        return fwdDecl
    }

    private func GetOrCreateEnumCtorType(enumTy: ArenaTypeRef): LLVMMetadataRef {
        if (let Some(cached) <- enumCtorCache.get(enumTy.id)) {
            return cached
        }
        let enumDef = enumTy.GetEnumDef()
        var name = GenerateCustomTypeName(enumTy, needPkgPrefix: false)
        let position = enumDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let ctors = ArrayList<LLVMMetadataRef>()
        var fieldIdx: Int64 = 0
        let cgType = cgMod.GetArenaCGType(enumTy)
        let isOption = enumTy.IsOption() && cgMod.GetArenaCGType(enumTy).IsOptionLike()
        let isOptionLike = isOption || cgType.IsOptionLike()
        if (isOptionLike) {
            var index: Int64 = 0
            for (ctor in enumDef.GetCtors()) {
                let nonArgIndex: Int64 = if (cgType.IsAntiOptionLike()) { 0 } else { 1 }
                let ctorName = if (nonArgIndex == index && !enumTy.IsOption()) { "N$_" + ctor.name } else { ctor.name }
                ctors.add(createEnumerator(ctorName, fieldIdx))
                fieldIdx++
                index++
            }
            if (isOption) {
                name = "E2$" + name
            }
        } else {
            for (ctor in enumDef.GetCtors()) {
                ctors.add(createEnumerator(ctor.name, fieldIdx))
                fieldIdx++
            }
        }
        let size = if (isOptionLike) { 8u64 } else { 32u64 }
        let basicType = createBasicType("Int32", size, DW_ATE_signed)
        let enumCtorType = createEnumerationType(namespaceScope, name, diFile, position.GetBeginPos().line,
            size, 0u32, ctors, basicType, enumTy.ToString(), true)
        enumCtorCache[enumTy.id] = enumCtorType
        return enumCtorType
    }

    private func CreateTrivial(enumTy: ArenaTypeRef, enumMembers: ArrayList<LLVMMetadataRef>): LLVMMetadataRef {
        let enumDef = enumTy.GetEnumDef()
        let defPackage = createNameSpace(compileUnit, enumDef.GetPackageName(), false)
        let position = enumDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let typeName = GenerateCustomTypeName(enumTy, needPkgPrefix: false)
        let fwdDecl = createForwardStruct(defPackage, "E0$" + typeName, diFile, position.GetBeginPos().line,
            32u64, 0u32, FlagZero, "$" + enumTy.ToString())
        let constructorType = GetOrCreateEnumCtorType(enumTy)
        enumMembers.add(createMemberType(fwdDecl, "constructor", diFile, 0u32, 32u64, 0u32, 0u64,
            FlagZero, constructorType))
        typeCache[enumTy.id] = fwdDecl
        return fwdDecl
    }

    private func CreateEnumWithNonRefArgsType(enumTy: ArenaTypeRef,
        enumMembers: ArrayList<LLVMMetadataRef>): LLVMMetadataRef {
        let enumDef = enumTy.GetEnumDef()
        let defPackage = createNameSpace(compileUnit, enumDef.GetPackageName(), false)
        let position = enumDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let typeName = GenerateCustomTypeName(enumTy, needPkgPrefix: false)
        let cgType = cgMod.GetArenaCGType(enumTy)
        let fwdDecl = createForwardStruct(defPackage, "E3$" + typeName, diFile, position.GetBeginPos().line,
            UInt64(cgType.GetSize().getOrThrow()) * 8u64, UInt32(cgType.GetAlign().getOrThrow()) * 8u32,
            FlagZero, "$" + enumTy.ToString())
        typeCache[enumTy.id] = fwdDecl
        let constructorType = GetOrCreateEnumCtorType(enumTy)
        var fieldIdx: Int64 = 0
        for (ctor in enumTy.GetConstructorInfos(cgMod.GetCGContext().declarations)) {
            let enumLayer = ArrayList<LLVMMetadataRef>()
            let ctorName = GenerateCustomTypeName(enumTy, needPkgPrefix: false) + "_ctor_" + fieldIdx.toString()
            let paramTypes = ctor.funcType.getOrThrow().GetParamTypes()
            let layout = ArenaCGType.GetOrCreateEnumCtorLayoutType(cgMod, enumTy, fieldIdx, paramTypes)
            var subEnumType = createForwardStruct(defPackage, ctorName, diFile, 0u32,
                GetTypeSize(layout), AlignmentInBits(layout), FlagZero, "")
            let tag = unsafe { LLVMStructGetTypeAtIndex(layout, 0u32) }
            enumLayer.add(createMemberType(subEnumType, "constructor", diFile, 0u32, GetTypeSize(tag),
                MemberAlignmentInBits(layout, tag), 0u64, FlagZero, constructorType))
            for (i in 0..paramTypes.size) {
                let field = unsafe { LLVMStructGetTypeAtIndex(layout, UInt32(i + 1)) }
                let offset = cgMod.GetOffsetOfElement(layout, UInt32(i + 1)) * 8u64
                let arg = paramTypes[i]
                var argTy = GetOrCreateType(arg)
                if (IsReferenceType(arg, cgMod)) { argTy = CreatePointerType(argTy) }
                enumLayer.add(createMemberType(subEnumType, "arg_" + (i + 1).toString(), diFile, 0u32,
                    GetTypeSize(field), MemberAlignmentInBits(layout, field), offset, FlagZero, argTy))
            }
            subEnumType = replaceArrays(subEnumType, getOrCreateArray(enumLayer))
            enumMembers.add(createInheritance(fwdDecl, subEnumType, 0u64, 0u32, FlagZero))
            fieldIdx++
        }
        return fwdDecl
    }

    private func CreateEnumOptionType(enumTy: ArenaTypeRef, enumMembers: ArrayList<LLVMMetadataRef>,
        boxTy!: Option<ArenaTypeRef> = None): LLVMMetadataRef {
        let argTy = GetOptionLikeArgTy(enumTy, cgMod)
        let enumDef = enumTy.GetEnumDef()
        let position = enumDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        if (IsBoxSelf(argTy, cgMod)) {
            return CreateBoxSelfOptionType(enumTy, enumMembers)
        }
        let argTypeIsOption = IsOptionOrOptionLike(argTy)
        let isRefArg = IsReferenceType(argTy, cgMod) && !argTypeIsOption
        if (isRefArg) {
            var argType = GetOrCreateType(argTy)
            let size = if (enumTy.IsOption()) { pointerBits } else { GetSizeInBits(argType) }
            if (enumTy.IsOption()) {
                argType = CreatePointerType(argType)
            }
            if (let Some(cached) <- typeCache.get(enumTy.id)) {
                for (element in getElements(cached)) {
                    enumMembers.add(element)
                }
                return cached
            }
            let boxOffset = if (boxTy.isSome()) { 64u64 } else { 0u64 }
            let defPackage = createNameSpace(compileUnit, enumDef.GetPackageName(), false)
            let name = if (enumTy.IsOption()) { GenerateCustomTypeName(enumTy, needPkgPrefix: false) } else {
                "E2$" + GenerateCustomTypeName(enumTy, needPkgPrefix: false)
            }
            let fwdDecl = createForwardStruct(defPackage, name, diFile, position.GetBeginPos().line,
            size + boxOffset, unsafe { LLVMDITypeGetAlignInBits(argType) }, FlagZero, "$" + boxOffset.toString() + "_" + enumTy.ToString())
            if (let Some(box) <- boxTy) {
                typeCache[box.id] = fwdDecl
            }
            let offsetBits = if (argTy.IsRawArray()) { size } else { 0u64 }
            let valueType = createMemberType(fwdDecl, "val", diFile, 0u32, size, 0u32,
                offsetBits + boxOffset, FlagZero, argType)
            if (!enumTy.IsOption()) {
                enumMembers.add(createMemberType(fwdDecl, "constructor_R", diFile, 0u32, 8u64, 0u32,
                    64u64, FlagZero, GetOrCreateEnumCtorType(enumTy)))
            }
            enumMembers.add(valueType)
            return fwdDecl
        } else if (argTypeIsOption) {
            return CreateNestedOptionType(enumTy, enumMembers, boxTy: boxTy)
        } else {
            return CreateNonRefOptionType(enumTy, enumMembers, boxTy: boxTy)
        }
    }

    private func CreateBoxSelfOptionType(enumTy: ArenaTypeRef,
        enumMembers: ArrayList<LLVMMetadataRef>): LLVMMetadataRef {
        let enumDef = enumTy.GetEnumDef()
        let position = enumDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let defPackage = createNameSpace(compileUnit, enumDef.GetPackageName(), false)
        let name = "E2$" + GenerateCustomTypeName(enumTy, needPkgPrefix: false)
        let fwdDecl = createForwardStruct(defPackage, name, diFile, position.GetBeginPos().line,
            RuntimeLayout.ObjectHeaderSize * 8u64 + pointerBits, 0u32, FlagZero, enumTy.ToString())
        enumMembers.add(createMemberType(fwdDecl, "constructor_R", diFile, 0u32, 8u64, 0u32, 64u64,
            FlagZero, GetOrCreateEnumCtorType(enumTy)))
        enumMembers.add(createMemberType(fwdDecl, "val", diFile, 0u32, pointerBits, 0u32, 64u64,
            FlagZero, CreatePointerType(fwdDecl)))
        return fwdDecl
    }

    private func CreateNestedOptionType(enumTy: ArenaTypeRef, enumMembers: ArrayList<LLVMMetadataRef>,
        boxTy!: Option<ArenaTypeRef> = None): LLVMMetadataRef {
        let enumDef = enumTy.GetEnumDef()
        let position = enumDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let optionTy = (GetOptionLikeArgTy(enumTy, cgMod))
        let argTy = GetOptionLikeArgTy(optionTy, cgMod)
        let constructorType = GetOrCreateEnumCtorType(enumTy)
        let hasCoreOption = argTy.IsEnum() && IsOptionOrOptionLike(argTy)
        if (IsReferenceType(optionTy, cgMod) && !hasCoreOption) {
            let defPackage = createNameSpace(compileUnit, enumDef.GetPackageName(), false)
            let name = if (enumTy.IsOption()) { GenerateCustomTypeName(enumTy, needPkgPrefix: false) } else {
                "E2$" + GenerateCustomTypeName(enumTy, needPkgPrefix: false)
            }
            let boxOffset = if (boxTy.isSome()) { 64u64 } else { 0u64 }
            let fwdDecl = createForwardStruct(defPackage, name, diFile, position.GetBeginPos().line,
            2u64 * pointerBits + boxOffset, 0u32, FlagZero, "$" + boxOffset.toString() + "_" + enumTy.ToString())
            if (let Some(box) <- boxTy) {
                typeCache[box.id] = fwdDecl
            } else {
                typeCache[enumTy.id] = fwdDecl
            }
            var argType = GetOrCreateType(optionTy)
            if (!optionTy.IsOption()) {
                argType = CreatePointerType(argType)
            }
            enumMembers.add(createMemberType(fwdDecl, "constructor", diFile, 0u32, 8u64, 0u32,
                boxOffset, FlagZero, constructorType))
            enumMembers.add(createMemberType(fwdDecl, "val", diFile, 0u32, GetSizeInBits(argType), 0u32,
                pointerBits + boxOffset, FlagZero, argType))
            return fwdDecl
        }
        return CreateNonRefOptionType(enumTy, enumMembers, boxTy: boxTy)
    }

    private func CreateNonRefOptionType(enumTy: ArenaTypeRef, enumMembers: ArrayList<LLVMMetadataRef>,
        boxTy!: Option<ArenaTypeRef> = None): LLVMMetadataRef {
        let enumDef = enumTy.GetEnumDef()
        let position = enumDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let argTy = GetOptionLikeArgTy(enumTy, cgMod)
        let argType = GetOrCreateType(argTy)
        let cgType = cgMod.GetArenaCGType(enumTy).GetLLVMType()
        let totalSize = GetTypeSize(cgType)
        let defPackage = createNameSpace(compileUnit, enumDef.GetPackageName(), false)
        let name = if (enumTy.IsOption()) { GenerateCustomTypeName(enumTy, needPkgPrefix: false) } else {
            "E2$" + GenerateCustomTypeName(enumTy, needPkgPrefix: false)
        }
        let boxOffset = if (boxTy.isSome()) { 64u64 } else { 0u64 }
        let fwdDecl = createForwardStruct(defPackage, name, diFile, position.GetBeginPos().line,
            totalSize + boxOffset, AlignmentInBits(cgType), FlagZero, "$" + boxOffset.toString() + "_" + enumTy.ToString())
        if (cgMod.GetArenaCGType(enumTy).IsOptionLikeStructNiche()) {
            enumMembers.add(createMemberType(fwdDecl, "val", diFile, 0u32, totalSize, AlignmentInBits(cgType), boxOffset, FlagZero, argType))
            return fwdDecl
        }
        let constructorType = GetOrCreateEnumCtorType(enumTy)
        let ctorCodeGenType = unsafe { LLVMStructGetTypeAtIndex(cgType, 0u32) }
        enumMembers.add(createMemberType(fwdDecl, "constructor", diFile, 0u32,
            GetTypeSize(ctorCodeGenType), MemberAlignmentInBits(cgType, ctorCodeGenType), boxOffset, FlagZero, constructorType))
        let valCodeGenType = unsafe { LLVMStructGetTypeAtIndex(cgType, 1u32) }
        let valOffset = cgMod.GetOffsetOfElement(cgType, 1u32) * 8u64 + boxOffset
        enumMembers.add(createMemberType(fwdDecl, "val", diFile, 0u32, GetTypeSize(valCodeGenType),
            MemberAlignmentInBits(cgType, valCodeGenType), valOffset, FlagZero, argType))
        return fwdDecl
    }

    func IsOptionOrOptionLike(ty: ArenaTypeRef): Bool {
        if (!ty.IsEnum()) {
            return false
        }
        return cgMod.GetArenaCGType(ty).IsOptionLike()
    }

    private func CreateEnumWithArgsType(enumTy: ArenaTypeRef, enumMembers: ArrayList<LLVMMetadataRef>,
        boxTy!: Option<ArenaTypeRef> = None): LLVMMetadataRef {
        let enumDef = enumTy.GetEnumDef()
        let defPackage = createNameSpace(compileUnit, enumDef.GetPackageName(), false)
        let position = enumDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let name = GenerateCustomTypeName(enumTy, needPkgPrefix: false)
        let ctorInfos = enumTy.GetConstructorInfos(cgMod.GetCGContext().declarations)
        var maxSize = 0u64
        var ctorIndex: Int64 = 0
        for (ctor in ctorInfos) {
            let layoutType = ArenaCGType.GetOrCreateEnumCtorLayoutType(cgMod, enumTy, ctorIndex,
                ctor.funcType.getOrThrow().GetParamTypes())
            let size = GetTypeSize(layoutType)
            if (size > maxSize) {
                maxSize = size
            }
            ctorIndex++
        }
        maxSize += 64u64
        let fwdDecl = createForwardStruct(defPackage, "E1$" + name, diFile, position.GetBeginPos().line,
            maxSize, 0u32, FlagVirtual, "$" + enumTy.ToString())
        if (let Some(box) <- boxTy) {
            typeCache[box.id] = fwdDecl
        } else {
            typeCache[enumTy.id] = fwdDecl
        }
        ctorIndex = 0
        for (ctor in ctorInfos) {
            let enumClassType = CreateEnumClassType(enumTy, ctor, fwdDecl, ctorIndex)
            enumMembers.add(createInheritance(fwdDecl, enumClassType, 0u64, 0u32, FlagZero))
            ctorIndex++
        }
        return fwdDecl
    }

    private func CreateEnumClassType(enumTy: ArenaTypeRef, constructor: ArenaCtor,
        subEnumType: LLVMMetadataRef, ctorIndex: Int64): LLVMMetadataRef {
        let enumClassElements = ArrayList<LLVMMetadataRef>()
        let paramTypes = constructor.funcType.getOrThrow().GetParamTypes()
        let enumCtorLayoutType = ArenaCGType.GetOrCreateEnumCtorLayoutType(cgMod, enumTy, ctorIndex, paramTypes)
        let headerBits = RuntimeLayout.ObjectHeaderSize * 8u64
        let totalSize = GetTypeSize(enumCtorLayoutType) + headerBits
        let enumDef = enumTy.GetEnumDef()
        let position = enumDef.GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let name = GenerateCustomTypeName(enumTy, needPkgPrefix: false)
        let ctorName = name + "_ctor_" + ctorIndex.toString()
        var enumClassType = createForwardStruct(subEnumType, ctorName, diFile, 0u32,
            totalSize, 0u32, FlagZero, "")
        enumClassElements.add(createMemberType(enumClassType, "constructor", diFile, 0u32, 32u64, 0u32,
            64u64, FlagZero, GetOrCreateEnumCtorType(enumTy)))
        var argIndex: Int64 = 1
        for (argTy in paramTypes) {
            var argType = GetOrCreateType(argTy)
            if (IsReferenceType(argTy, cgMod) && !IsOption(argTy)) {
                argType = CreatePointerType(argType)
            }
            let field = unsafe { LLVMStructGetTypeAtIndex(enumCtorLayoutType, UInt32(argIndex)) }
            let align = MemberAlignmentInBits(enumCtorLayoutType, field)
            let offset = cgMod.GetOffsetOfElement(enumCtorLayoutType, UInt32(argIndex)) * 8u64 + headerBits
            enumClassElements.add(createMemberType(enumClassType, "arg_" + argIndex.toString(), diFile, 0u32,
                GetSizeInBits(argType), align, offset, FlagZero, argType))
            argIndex++
        }
        enumClassType = replaceArrays(enumClassType, getOrCreateArray(enumClassElements))
        return enumClassType
    }

    func IsOption(ty: ArenaTypeRef): Bool {
        if (!ty.IsEnum()) {
            return false
        }
        return ty.IsOption()
    }
}
