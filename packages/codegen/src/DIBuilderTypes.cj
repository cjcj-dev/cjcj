package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{CJC_ASSERT, OBJECT_NAME}

func ClosureSignature(ty: ArenaTypeRef): (ArrayList<ArenaTypeRef>, ArenaTypeRef) {
    let args = ty.GetGenericArgs()
    if (!args.isEmpty()) {
        let result = args.remove(at: args.size - 1)
        return (args, result)
    }
    let signature = ty.GetClassDef().GetMethods()[0].GetFuncType().getOrThrow()
    let params = signature.GetParamTypes()
    params.remove(at: 0)
    return (params, signature.GetReturnType())
}

// A boxed value follows the object header, which is padded to eight bytes on every target.
func BoxHeaderBits(boxTy: Option<ArenaTypeRef>): UInt64 {
    if (boxTy.isSome()) { 64u64 } else { 0u64 }
}

extend DIBuilder {
    func CreateFuncType(funcType: ArenaTypeRef, isImported!: Bool = false, hasThis!: Bool = false): LLVMMetadataRef {
        let eltTys = ArrayList<LLVMMetadataRef>()
        let returnType = GetOrCreateType(funcType.GetReturnType())
        let paramsTypes = funcType.GetParamTypes()
        eltTys.add(returnType)
        if (isImported) { eltTys.add(CreateRefType()) }
        for (index in 0..paramsTypes.size) {
            if (isImported && index == 0) { continue }
            var cgType = GetOrCreateType(paramsTypes[index])
            if (hasThis && index == 0) {
                var flag = FlagObjectPointer
                flag |= FlagArtificial
                cgType = CreateMemberPointerType(cgType, cgType, pointerBits, 0u32, flag)
            }
            eltTys.add(cgType)
        }
        return CreateSubroutineType(eltTys)
    }

    func CreateSubroutineType(parameterTypes: ArrayList<LLVMMetadataRef>): LLVMMetadataRef {
        if (parameterTypes.isEmpty()) {
            return unsafe {
                LLVMSelfhostDIBuilderCreateSubroutineType(raw, CPointer<LLVMMetadataRef>(), 0, FlagZero)
            }
        }
        var result = LLVMNullMetadata()
        try (typePtr = LibC.malloc<LLVMMetadataRef>(count: parameterTypes.size).asResource()) {
            for (idx in 0..parameterTypes.size) {
                unsafe { (typePtr.value + idx).write(parameterTypes[idx]) }
            }
            result = unsafe {
                LLVMSelfhostDIBuilderCreateSubroutineType(raw, typePtr.value, UIntNative(parameterTypes.size), FlagZero)
            }
        }
        return result
    }

    func GetOrCreateType(ty: ArenaTypeRef, isReadOnly!: Bool = false): LLVMMetadataRef {
        let derefTy = DeRef(ty)
        // Interface metadata depends on the definition and its type arguments.
        let baseTy = if (derefTy.IsModal() && derefTy.IsClass() && derefTy.GetClassDef().IsInterface()) {
            derefTy.GetDataType(cgMod.GetCGContext().declarations)
        } else { derefTy }
        if (let Some(cached) <- typeCache.get(baseTy.id)) {
            return if (isReadOnly) {
                unsafe { LLVMDIBuilderCreateQualifiedType(raw, DW_TAG_const_type, cached) }
            } else {
                cached
            }
        }
        let diType = CreateDIType(baseTy)
        CJC_ASSERT(!diType.isNull())
        typeCache[baseTy.id] = diType
        return if (isReadOnly) {
            unsafe { LLVMDIBuilderCreateQualifiedType(raw, DW_TAG_const_type, diType) }
        } else {
            diType
        }
    }

    private func CreateDIType(ty: ArenaTypeRef): LLVMMetadataRef {
        if (!enabled) {
            return LLVMNullMetadata()
        }
        var encoding = DW_ATE_unsigned
        let boxTy = ty.AsBoxType()
        let baseTy = if (let Some(box) <- boxTy) { box.GetBaseType() } else { ty }
        match (baseTy.GetTypeKind()) {
            case TypeKind.TYPE_UNIT | TypeKind.TYPE_NOTHING | TypeKind.TYPE_VOID => return CreateUnitType()
            case TypeKind.TYPE_RUNE => encoding = DW_ATE_UTF
            case TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_UINT32 |
                TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE => encoding = DW_ATE_unsigned
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 | TypeKind.TYPE_INT32 |
                TypeKind.TYPE_INT64 | TypeKind.TYPE_INT_NATIVE => encoding = DW_ATE_signed
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 => encoding = DW_ATE_float
            case TypeKind.TYPE_BOOLEAN => encoding = DW_ATE_boolean
            case TypeKind.TYPE_FUNC => return CreateVarFuncType(ty)
            case TypeKind.TYPE_TUPLE =>
                return CreateTupleType((baseTy), boxTy)
            case TypeKind.TYPE_RAWARRAY => return CreateArrayType(ty)
            case TypeKind.TYPE_VARRAY => return CreateVArrayType(ty)
            case TypeKind.TYPE_CPOINTER => return CreateCPointerType(ty)
            case TypeKind.TYPE_CSTRING => return CreateCStringType(ty)
            case TypeKind.TYPE_CLASS => return CreateClassType(ty)
            case TypeKind.TYPE_STRUCT =>
                return CreateStructType((baseTy), boxTy: boxTy)
            case TypeKind.TYPE_ENUM =>
                return CreateEnumType((baseTy), boxTy: boxTy)
            case TypeKind.TYPE_GENERIC => return CreateGenericType(ty)
            case TypeKind.TYPE_INVALID => return createNullPtrType()
            case _ => return createNullPtrType()
        }
        let tyName = baseTy.ToString()
        let size = GetBasicTypeSize(baseTy)
        let diType = createBasicType(tyName, size, encoding)
        let typeDefType = createTypedef(diType, tyName, defaultFile, 0u32, compileUnit)
        if (boxTy.isSome()) {
            var fwdDecl = createForwardStruct(namespaceScope, tyName, defaultFile, 0u32,
            size + 64u64, 0u32, FlagZero, ty.ToString())
            let memberType = createMemberType(fwdDecl, "base", defaultFile, 0u32, size, 0u32, 64u64,
                FlagZero, typeDefType)
            fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(ArrayList<LLVMMetadataRef>([memberType])))
            return fwdDecl
        }
        return typeDefType
    }

    // The W4 object header is padded to eight bytes. Its TypeInfo field and
    // other pointers still occupy one target word.
    prop pointerBits: UInt64 { get() { UInt64(cgMod.GetPointerSize()) * 8u64 } }

    private func GetBasicTypeSize(ty: ArenaTypeRef): UInt64 {
        match (ty.GetTypeKind()) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 => return 8u64
            case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_FLOAT16 => return 16u64
            case TypeKind.TYPE_RUNE | TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 | TypeKind.TYPE_FLOAT32 => return 32u64
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 | TypeKind.TYPE_FLOAT64 => return 64u64
            case TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE =>
                return pointerBits
            case TypeKind.TYPE_BOOLEAN => return 8u64
            case _ => return 0u64
        }
    }

    func AlignmentInBits(ty: LLVMTypeRef): UInt32 {
        cgMod.GetABITypeAlignment(ty) * 8u32
    }

    func MemberAlignmentInBits(record: LLVMTypeRef, field: LLVMTypeRef): UInt32 {
        if (unsafe { LLVMIsPackedStruct(record) } != 0) { return 8u32 }
        return AlignmentInBits(field)
    }

    func GetTypeSize(llvmType: LLVMTypeRef): UInt64 {
        CJC_ASSERT(unsafe { LLVMTypeIsSized(llvmType) } != 0)
        return cgMod.GetTypeSizeInBits(llvmType)
    }

    func GetSizeInBits(diType: LLVMMetadataRef): UInt64 {
        var resolvedType = diType
        if (unsafe { LLVMSelfhostDINodeGetTag(resolvedType) } == DW_TAG_typedef) {
            resolvedType = unsafe { LLVMSelfhostDIDerivedTypeGetBaseType(resolvedType) }
        }
        return unsafe { LLVMDITypeGetSizeInBits(resolvedType) }
    }

    private func CreateUnitType(): LLVMMetadataRef {
        let llvmType = ArenaCGType.GetUnitCGType(cgMod).GetLLVMType()
        let align = AlignmentInBits(llvmType)
        return createStructType(compileUnit, "Unit", defaultFile, 0u32, 8u64, align, FlagZero,
            LLVMNullMetadata(), ArrayList<LLVMMetadataRef>(), 0u32, LLVMNullMetadata(), UNIT_TYPE_STR)
    }

    private func CreateVArrayType(vArrTy: ArenaTypeRef): LLVMMetadataRef {
        let size = vArrTy.GetSize()
        let elementType = GetOrCreateType(vArrTy.GetElementType())
        let name = GenerateTypeName(vArrTy)
        let llvmType = cgMod.GetArenaCGType(vArrTy).GetLLVMType()
        let typeSize = GetTypeSize(llvmType)
        let range = getOrCreateSubrange(0, Int64(size))
        let diType = createArrayType(typeSize, 0u32, elementType,
            getOrCreateArray(ArrayList<LLVMMetadataRef>([range])))
        return createTypedef(diType, name, defaultFile, 0u32, compileUnit)
    }

    private func CreateGenericType(genericTy: ArenaTypeRef): LLVMMetadataRef {
        let name = GenerateTypeName(genericTy)
        let genericSize = 64u64
        var genericType = createForwardStruct(compileUnit, name, defaultFile, 0u32,
            genericSize, 0u32, FlagZero, genericTy.GetIdentifier())
        typeCache[genericTy.id] = genericType
        let ti = CreateTypeInfoMember(genericType, defaultFile)
        let elements = ArrayList<LLVMMetadataRef>([ti])
        for (upperBound in genericTy.GetUpperBounds()) {
            let upperBoundType = GetOrCreateType(upperBound)
            elements.add(createInheritance(genericType, upperBoundType, 0u64, 0u32, FlagZero))
        }
        genericType = replaceArrays(genericType, getOrCreateArray(elements))
        return genericType
    }

    private func CreateCStringType(cStringType: ArenaTypeRef): LLVMMetadataRef {
        let name = GenerateTypeName(cStringType)
        let uniqueName = cStringType.ToString()
        let diFile = defaultFile
        let refSizeInBits = pointerBits
        // Generates the CString struct.
        var fwdDecl = createForwardStruct(compileUnit, name, diFile, 0u32,
            refSizeInBits, 0u32, FlagZero, uniqueName)
        // Generates a member 'chars' of the 'Int8 *' type in CString struct.
        let elemSizeInBits = GetTypeSize(unsafe { LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw) })
        let basicType = createBasicType("char", elemSizeInBits, DW_ATE_unsigned_char)
        let elemType = CreatePointerType(basicType)
        let eleType = createMemberType(fwdDecl, "chars", diFile, 0u32, refSizeInBits, UInt32(refSizeInBits),
            0u64, FlagZero, elemType)
        fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(ArrayList<LLVMMetadataRef>([eleType])))
        return fwdDecl
    }

    private func CreateCPointerType(ptrTy: ArenaTypeRef): LLVMMetadataRef {
        let name = GenerateTypeName(ptrTy)
        let diFile = defaultFile
        let uniqueName = ptrTy.ToString()
        let sizeInBits = pointerBits
        var basicType = createBasicType("Int8", 8u64, DW_ATE_unsigned)
        if (!ptrTy.GetTypeArgs().isEmpty() && !ptrTy.GetTypeArgs()[0].IsCPointer()) {
            basicType = GetOrCreateType(ptrTy.GetTypeArgs()[0])
        }
        var fwdDecl = createForwardStruct(compileUnit, name, diFile, 0u32,
            sizeInBits, 0u32, FlagZero, uniqueName)
        let elemType = CreatePointerType(basicType)
        let eleType = createMemberType(fwdDecl, "ptr", diFile, 0u32, sizeInBits, UInt32(sizeInBits),
            0u64, FlagZero, elemType)
        fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(ArrayList<LLVMMetadataRef>([eleType])))
        return fwdDecl
    }

    private func CreateArrayType(arrTy: ArenaTypeRef): LLVMMetadataRef {
        let identifier = arrTy.ToString()
        let dims = arrTy.GetDims()
        CJC_ASSERT(dims != 0u64)
        let arrayTypeName = GenerateTypeName(arrTy)
        let diFile = defaultFile
        let scope = compileUnit
        let elements = ArrayList<LLVMMetadataRef>() // Array.ArenaTypeRef has 3 elements.
        let elemTy = arrTy.GetElementType()
        let elemType = GetOrCreateType(elemTy)
        let arrayLayout = cgMod.GetArenaCGType(arrTy).GetLayoutType()
        // when arrayLayout is nullptr, means this rawArray is not sized.
        let arrayLayoutSize = if (arrayLayout.isNull()) { 64u64 } else { GetTypeSize(arrayLayout) }
        // %ArrayBase describes the payload after the object header.
        let totalSize = RuntimeLayout.ObjectHeaderSize * 8u64 + arrayLayoutSize + GetSizeInBits(elemType)
        // Array type is a temporary type which do no have fixed definition file nor line.
        // The TypeInfo pointer is artificial. The payload begins with an i64 length.
        var fwdDecl = createForwardStruct(scope, arrayTypeName, diFile, 0u32,
            totalSize, 0u32, FlagZero, identifier)
        if (arrayLayout.isNull()) {
            elements.add(CreateTypeInfoMember(fwdDecl, diFile))
            fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(elements))
            return fwdDecl
        }
        CreateArrayMemberType(arrTy, fwdDecl, elements, arrayLayout)
        return fwdDecl
    }

    // Array.Type has 3 elements.
    private func CreateArrayMemberType(arrTy: ArenaTypeRef, fwdDecl: LLVMMetadataRef,
        elements: ArrayList<LLVMMetadataRef>, arrayLayout: LLVMTypeRef): Unit {
        let typeInfoPointer = CreateRefType()
        let sizeType = createBasicType("Int64", 64u64, DW_ATE_unsigned) // int64 type : size.
        CJC_ASSERT(!sizeType.isNull())
        elements.add(createMemberType(fwdDecl, "$ti", defaultFile, 0u32, GetSizeInBits(typeInfoPointer), 0u32, 0u64,
            FlagArtificial, typeInfoPointer))
        elements.add(createMemberType(fwdDecl, "size", defaultFile, 0u32, GetSizeInBits(sizeType), 0u32,
            RuntimeLayout.ArrayLengthOffset * 8u64, FlagZero, sizeType))
        // Offset for element is size of ArrayBase for chir2llvm.
        let elemTy = arrTy.GetElementType()
        var elemType = GetOrCreateType(elemTy)
        // Multi-dimension array or class/enum is pointer element.
        if (arrTy.GetDims() > 1u64 || IsReferenceType(elemTy, cgMod)) {
            elemType = CreatePointerType(elemType)
        }
        let bitInSize = GetSizeInBits(elemType)
        // layout is %ArrayBase, which is behind an object.
        let offset = (RuntimeLayout.ObjectHeaderSize + cgMod.GetOffsetOfElement(arrayLayout, 1u32)) * 8u64
        let align = MemberAlignmentInBits(arrayLayout, unsafe { LLVMStructGetTypeAtIndex(arrayLayout, 1u32) })
        elements.add(createMemberType(fwdDecl, "elements", defaultFile, 0u32, bitInSize, align, offset,
            FlagZero, elemType))
        let _ = replaceArrays(fwdDecl, getOrCreateArray(elements))
    }

    private func CreateVarFuncType(funcTy: ArenaTypeRef): LLVMMetadataRef {
        let size = pointerBits
        let name = GenerateFuncName(funcTy)
        let tag = DW_TAG_class_type
        var fwdDecl = createReplaceableCompositeType(tag, name, namespaceScope, defaultFile, 0u32, 0u32, size,
            0u32, FlagTypePassByReference, funcTy.ToString())
        fwdDecl = replaceWithDistinct(fwdDecl)
        let funcDIType = CreateFuncType(funcTy)
        let funcPtrType = createMemberType(fwdDecl, "ptr", defaultFile, 0u32, pointerBits, 0u32,
            0u64, FlagZero, CreatePointerType(funcDIType))
        let _ = replaceArrays(fwdDecl, getOrCreateArray(ArrayList<LLVMMetadataRef>([funcPtrType])))
        return fwdDecl
    }

    private func CreateTupleType(tupleTy: ArenaTypeRef, boxTy: Option<ArenaTypeRef>): LLVMMetadataRef {
        let tupleTypeName = GenerateTypeName(tupleTy)
        let scope = compileUnit
        let diFile = defaultFile
        let llvmType = cgMod.GetArenaCGType(tupleTy).GetLLVMType()
        let identifier = tupleTy.ToString()
        let elements = ArrayList<LLVMMetadataRef>() // SmallVector Size: 16.
        if (cgMod.GetArenaCGType(tupleTy).GetSize().isNone()) {
            var fwdDecl = createForwardStruct(scope, tupleTypeName, diFile, 0u32,
            64u64, 0u32, FlagZero, identifier)
            let memberType = CreateTypeInfoMember(fwdDecl, diFile)
            elements.add(memberType)
            fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(elements))
            return fwdDecl
        }
        // Tuple type is a temporary type which do no have fixed definition file & line.
        let boxOffset = BoxHeaderBits(boxTy)
        let totalSize = GetTypeSize(llvmType) + boxOffset
        var fwdDecl = createForwardStruct(scope, tupleTypeName, diFile, 0u32,
            totalSize, AlignmentInBits(llvmType), FlagZero, "$" + boxOffset.toString() + "_" + identifier)
        if (let Some(box) <- boxTy) {
            typeCache[box.id] = fwdDecl
        }
        var idx: Int64 = 0
        for (ty in tupleTy.GetElementTypes()) {
            var elemType = GetOrCreateType(ty)
            let field = unsafe { LLVMStructGetTypeAtIndex(llvmType, UInt32(idx)) }
            let bitInSize = GetTypeSize(field)
            let align = MemberAlignmentInBits(llvmType, field)
            let offset = cgMod.GetOffsetOfElement(llvmType, UInt32(idx)) * 8u64 + boxOffset
            if (IsReferenceType(ty, cgMod)) {
                elemType = CreatePointerType(elemType)
            }
            let memberType = createMemberType(fwdDecl, "_" + idx.toString(), diFile, 0u32, bitInSize, align,
                offset, FlagZero, elemType)
            elements.add(memberType)
            idx++
        }
        fwdDecl = replaceArrays(fwdDecl, getOrCreateArray(elements))
        return fwdDecl
    }

    func GetOrCreateObjectClassType(): LLVMMetadataRef {
        if (objDIType.isNull()) {
            let tag = DW_TAG_class_type
            let fwdDecl = createReplaceableCompositeType(tag, OBJECT_NAME, compileUnit, defaultFile, 0u32, 0u32,
                64u64, 0u32, FlagTypePassByReference, OBJECT_NAME)
            objDIType = replaceWithDistinct(fwdDecl)
        }
        return objDIType
    }

    func CreateClosureType(ty: ArenaTypeRef): LLVMMetadataRef {
        let classTy = ty
        let identifier = ty.ToString()
        let name = GenerateTypeName(classTy)
        let position = classTy.GetClassDef().GetDebugLocation()
        let diFile = GetOrCreateFile(position)
        let tag = DW_TAG_class_type
        var fwdDecl = createReplaceableCompositeType(tag, name, namespaceScope, diFile,
            position.GetBeginPos().line, 0u32, RuntimeLayout.ObjectHeaderSize * 8u64 + pointerBits, 0u32,
            FlagTypePassByReference, identifier)
        fwdDecl = replaceWithDistinct(fwdDecl)

        // SmallVector Size: 8.
        let eltTys = ArrayList<LLVMMetadataRef>()
        let (paramTypes, retType) = ClosureSignature(classTy)
        eltTys.add(GetOrCreateType(retType))
        for (paramType in paramTypes) {
            eltTys.add(GetOrCreateType(paramType))
        }
        let subroutineType = CreateSubroutineType(eltTys)
        let funcType = CreatePointerType(subroutineType)

        let tiType = createMemberType(fwdDecl, "$ti", diFile, 0u32, pointerBits, 0u32, 0u64,
            FlagZero, CreateRefType())
        let classPointerType = createMemberType(fwdDecl, "ptr", diFile, 0u32, pointerBits, 0u32,
            64u64, FlagZero, funcType)
        fwdDecl = replaceArrays(fwdDecl,
            getOrCreateArray(ArrayList<LLVMMetadataRef>([tiType, classPointerType])))
        return fwdDecl
    }

    private func CreateMemberPointerType(pointeeType: LLVMMetadataRef, classType: LLVMMetadataRef, sizeInBits: UInt64,
        alignInBits: UInt32, flags: UInt32): LLVMMetadataRef {
        unsafe {
            LLVMDIBuilderCreateMemberPointerType(raw, pointeeType, classType, sizeInBits, alignInBits, flags)
        }
    }

    func CreateRefType(): LLVMMetadataRef {
        if (refDIType.isNull()) {
            let basicType = createBasicType(if (pointerBits == 32u64) { "Int32" } else { "Int64" }, pointerBits,
                DW_ATE_signed)
            refDIType = CreatePointerType(basicType)
        }
        return refDIType
    }

    func CreatePointerType(diType: LLVMMetadataRef): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString("") }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreatePointerType(raw, diType, pointerBits, 0u32, 0u32, nameCString.value, 0)
            }
        }
        return result
    }

    func CreateTypeInfoMember(fwdDecl: LLVMMetadataRef, diFile: LLVMMetadataRef): LLVMMetadataRef {
        createMemberType(fwdDecl, "$ti", diFile, 0u32, pointerBits, 0u32, 0u64, FlagZero,
            CreateRefType())
    }
}
