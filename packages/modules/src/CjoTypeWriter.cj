package cjcj::modules

import cjcj::ast.*
import cjcj::flatbuffers.FlatBufferOffset
import cjcj::parse.ASTHasher
import std.collection.*

func nextCjoTypeId(count: Int64): UInt32 {
    if (count >= Int64(UInt32.Max)) {
        throw IllegalStateException("CJO type ID space exhausted")
    }
    return UInt32(count + 1)
}

extend ASTWriter {
    func IsFullInstantiatedDecl(decl: Decl): Bool {
        return decl.TestAttr(Attribute.GENERIC_INSTANTIATED) && !decl.TestAttr(Attribute.GENERIC)
    }

    private func TryGetSpecificImplementationTy(ty: Ty): Option<Ty> {
        if (ty.kind != TypeKind.TYPE_CLASS && ty.kind != TypeKind.TYPE_STRUCT && ty.kind != TypeKind.TYPE_ENUM) {
            return None
        }
        if (let Some(decl) <- Ty.GetDeclOfTy(Some(ty))) {
            if (let Some(declTy) <- decl.GetTy()) {
                if (ty == declTy) {
                    if (let Some(specificImplementation) <- decl.specificImplementation) {
                        return specificImplementation.GetTy()
                    }
                }
            }
        }
        return None
    }

    func SaveType(ty: Ty): UInt32 {
        if (Ty.IsInitialTy(Some(ty))) {
            return 0u32
        }
        let tyKey = Ptr<Ty>(ty)
        if (let Some(existing) <- savedTypeMap.get(tyKey)) {
            return existing
        }
        let specificImplementationTy = TryGetSpecificImplementationTy(ty)
        if (let Some(specificTy) <- specificImplementationTy) {
            if (let Some(existingSpecific) <- savedTypeMap.get(Ptr<Ty>(specificTy))) {
                savedTypeMap[tyKey] = existingSpecific
                return existingSpecific
            }
        }
        let index = nextCjoTypeId(allTypes.size)
        savedTypeMap[tyKey] = index
        if (let Some(specificTy2) <- specificImplementationTy) {
            savedTypeMap[Ptr<Ty>(specificTy2)] = index
        }
        allTypes.add(0u32)
        allTypes[Int64(index) - 1] = match (ty.kind) {
            case TypeKind.TYPE => SaveNominalTy(ty)
            case TypeKind.TYPE_ENUM => SaveNominalTy(ty)
            case TypeKind.TYPE_STRUCT => SaveNominalTy(ty)
            case TypeKind.TYPE_CLASS => SaveNominalTy(ty)
            case TypeKind.TYPE_INTERFACE => SaveNominalTy(ty)
            case TypeKind.TYPE_POINTER => SavePointerTy((ty as PointerTy).getOrThrow())
            case TypeKind.TYPE_ARRAY => SaveArrayTy((ty as ArrayTy).getOrThrow())
            case TypeKind.TYPE_VARRAY => SaveVArrayTy((ty as VArrayTy).getOrThrow())
            case TypeKind.TYPE_TUPLE => SaveTupleTy((ty as TupleTy).getOrThrow())
            case TypeKind.TYPE_FUNC => SaveFuncTy((ty as FuncTy).getOrThrow())
            case TypeKind.TYPE_GENERICS => SaveGenericsTy((ty as GenericsTy).getOrThrow())
            case _ => SaveSimpleTy(ty)
        }
        return index
    }

    // ASTWriter.cpp:1067-1103 SaveNominalTy/SaveGenericsTy.
    private func SaveNominalTy(ty: Ty): FlatBufferOffset {
        let fullId = CompositeTyFullId(ty)
        let typeArgs = ArrayList<UInt32>()
        for (arg in ty.typeArgs) {
            typeArgs.add(SaveType(arg))
        }
        let argsVec = builder.CreateVectorU32(typeArgs)
        let info = SaveCompositeTyInfo(ty, fullId)
        return CreateSemaTy(builder, TypeKindToFlat(ty.kind), argsVec,
            MF_SEMA_TY_INFO_COMPOSITE_TY_INFO, info)
    }

    private func SaveGenericsTy(genericTy: GenericsTy): FlatBufferOffset {
        let info = SaveGenericTyInfo(genericTy)
        return CreateSemaTy(builder, TypeKindToFlat(genericTy.kind), 0u32,
            MF_SEMA_TY_INFO_GENERIC_TY_INFO, info)
    }

    // ASTWriter.cpp:1105-1123 SaveFuncTy.
    private func SaveFuncTy(funcTy: FuncTy): FlatBufferOffset {
        let paramTypes = ArrayList<UInt32>()
        for (paramTy in funcTy.paramTys) {
            paramTypes.add(SaveType(paramTy))
        }
        let paramsVec = builder.CreateVectorU32(paramTypes)
        let info = SaveFuncTyInfo(funcTy)
        return CreateSemaTy(builder, TypeKindToFlat(funcTy.kind), paramsVec,
            MF_SEMA_TY_INFO_FUNC_TY_INFO, info)
    }

    // ASTWriter.cpp:1125-1137 SaveTupleTy.
    private func SaveTupleTy(tupleTy: TupleTy): FlatBufferOffset {
        let typeArgs = ArrayList<UInt32>()
        for (arg in tupleTy.typeArgs) {
            typeArgs.add(SaveType(arg))
        }
        let argsVec = builder.CreateVectorU32(typeArgs)
        return CreateSemaTy(builder, TypeKindToFlat(tupleTy.kind), argsVec, MF_SEMA_TY_INFO_NONE, 0u32)
    }

    // ASTWriter.cpp:1139-1165 SaveArrayTy/SaveVArrayTy.
    private func SaveArrayTy(arrayTy: ArrayTy): FlatBufferOffset {
        let elemTy = SaveType(arrayTy.typeArgs[0])
        let typeArgs = ArrayList<UInt32>()
        typeArgs.add(elemTy)
        let argsVec = builder.CreateVectorU32(typeArgs)
        let info = SaveArrayTyInfo(Int64(arrayTy.dims))
        return CreateSemaTy(builder, TypeKindToFlat(arrayTy.kind), argsVec,
            MF_SEMA_TY_INFO_ARRAY_TY_INFO, info)
    }

    private func SaveVArrayTy(varrayTy: VArrayTy): FlatBufferOffset {
        let elemTy = SaveType(varrayTy.typeArgs[0])
        let typeArgs = ArrayList<UInt32>()
        typeArgs.add(elemTy)
        let argsVec = builder.CreateVectorU32(typeArgs)
        let info = SaveArrayTyInfo(varrayTy.size)
        return CreateSemaTy(builder, TypeKindToFlat(varrayTy.kind), argsVec,
            MF_SEMA_TY_INFO_ARRAY_TY_INFO, info)
    }

    // ASTWriter.cpp:1167-1175 SavePointerTy.
    private func SavePointerTy(pointerTy: PointerTy): FlatBufferOffset {
        let elemTy = SaveType(pointerTy.typeArgs[0])
        let typeArgs = ArrayList<UInt32>()
        typeArgs.add(elemTy)
        let argsVec = builder.CreateVectorU32(typeArgs)
        return CreateSemaTy(builder, TypeKindToFlat(pointerTy.kind), argsVec, MF_SEMA_TY_INFO_NONE, 0u32)
    }

    private func SaveSimpleTy(ty: Ty): FlatBufferOffset {
        return CreateSemaTy(builder, TypeKindToFlat(ty.kind), 0u32, MF_SEMA_TY_INFO_NONE, 0u32)
    }

    func OptionalMode(mode: ASTMode): FlatBufferOffset {
        return if (mode == ASTMode.NOT) { 0u32 } else { SaveMode(mode) }
    }

    func SaveMode(mode: ASTMode): FlatBufferOffset {
        builder.StartTable(1)
        builder.AddU8(0, mode.WireValue())
        return builder.EndTable()
    }

    private func SaveFuncTyInfo(funcTy: FuncTy): FlatBufferOffset {
        let ret = SaveType(funcTy.retTy)
        var params = 0u32
        for (i in 0..funcTy.paramTys.size) {
            if (funcTy.ParamMode(i) != ASTMode.NOT) {
                let slots = ArrayList<FlatBufferOffset>()
                for (j in 0..funcTy.paramTys.size) { slots.add(SaveMode(funcTy.ParamMode(j))) }
                params = builder.CreateVectorOffsets(slots)
                break
            }
        }
        let result = if (funcTy.retMode == ASTMode.NOT) { 0u32 } else { SaveMode(funcTy.retMode) }
        return CreateFuncTyInfo(builder, ret, funcTy.isC, funcTy.hasVariableLenArg, paramModes: params, retMode: result)
    }

    private func SaveGenericTyInfo(genericTy: GenericsTy): FlatBufferOffset {
        if (let None <- genericTy.decl) {
            throw IllegalArgumentException("not yet serialized in faithful .cjo writer: generic type without declaration " +
                genericTy.String())
        }
        let uppers = SaveSortedUpperBounds(genericTy)
        let upperVec = builder.CreateVectorU32(uppers)
        let decl = CreateFullIdForDecl(genericTy.decl.getOrThrow())
        // ModuleFormat.fbs GenericTyInfo fields: 0 declPtr, 1 upperBounds.
        builder.StartTable(2)
        builder.AddOffset(1, upperVec)
        builder.AddOffset(0, decl)
        return builder.EndTable()
    }

    private func SaveSortedUpperBounds(genericTy: GenericsTy): ArrayList<UInt32> {
        let sorted = ArrayList<Ty>()
        for (upper in genericTy.upperBounds) {
            InsertTypeByString(sorted, upper)
        }
        let out = ArrayList<UInt32>()
        for (upper2 in sorted) {
            out.add(SaveType(upper2))
        }
        return out
    }

    private func InsertTypeByString(values: ArrayList<Ty>, value: Ty): Unit {
        // A single upper bound (the common case) needs no ordering key at all; otherwise render
        // the inserted type once instead of once per comparison.
        if (values.isEmpty()) {
            values.add(value)
            return
        }
        let valueText = value.String()
        var index: Int64 = 0
        while (index < values.size && values[index].String() <= valueText) {
            index++
        }
        values.add(value, at: index)
    }

    private func CompositeTyFullId(ty: Ty): FlatBufferOffset {
        if (let None <- Ty.GetDeclPtrOfTy(Some(ty))) {
            throw IllegalArgumentException("not yet serialized in faithful .cjo writer: composite type without declaration " +
                ty.String())
        }
        let decl = Ty.GetDeclPtrOfTy(Some(ty)).getOrThrow()
        return CreateFullIdForDecl(decl)
    }

    private func SaveCompositeTyInfo(ty: Ty, fullId: FlatBufferOffset): FlatBufferOffset {
        // ModuleFormat.fbs CompositeTyInfo fields: 0 declPtr, 1 isThisTy.
        builder.StartTable(2)
        builder.AddBool(1, (ty as ClassThisTy).isSome())
        builder.AddOffset(0, fullId)
        return builder.EndTable()
    }

    private func SaveArrayTyInfo(dimsOrSize: Int64): FlatBufferOffset {
        builder.StartTable(1)
        builder.AddI64(0, dimsOrSize, defaultValue: 0)
        return builder.EndTable()
    }

    func CreateFullIdForDecl(decl: Decl): FlatBufferOffset {
        if (decl.doNotExport) {
            return CreateInvalidFullId()
        }
        let pkgName = if (decl.fullPackageName.isEmpty()) { currentPackageName } else { decl.fullPackageName }
        if (pkgName == currentPackageName) {
            if (!IsSupportedSerializedDecl(decl)) {
                throw IllegalArgumentException("not yet serialized in faithful .cjo writer: local type reference " +
                    ASTKindName(decl.astKind))
            }
            return SaveFullId(LOCAL_PACKAGE_INDEX, "", PreSaveDecl(decl))
        }
        let packageIndex = SavePackageName(pkgName)
        if (decl.TestAttr(Attribute.IMPORTED)) {
            importedDeclPkgNames.add(pkgName)
        }
        let id = if (decl.exportId.isEmpty()) { decl.identifier.Val() } else { decl.exportId }
        return SaveFullId(Int64(packageIndex), id, 0u32)
    }

    func CreateInvalidFullId(): FlatBufferOffset {
        return SaveFullId(INVALID_WRITER_PACKAGE_INDEX, "", 0u32)
    }

    func SaveFullId(pkgId: Int64, decl: String, index: UInt32): FlatBufferOffset {
        let declOffset = if (decl.isEmpty()) { 0u32 } else { builder.CreateString(decl) }
        return CreateFullId(builder, pkgId, declOffset, index)
    }

    func SavePackageName(name: String): UInt32 {
        if (let Some(existing) <- packageNameToIndex.get(name)) {
            return existing
        }
        let index = UInt32(packageNameOffsets.size)
        packageNameToIndex[name] = index
        packageNameOffsets.add(builder.CreateString(name))
        return index
    }

    func CreateCompilationOptions(): FlatBufferOffset {
        builder.StartTable(2)
        builder.AddBool(1, debugOption)
        builder.AddU8(0, OptimizationLevelToFlat(optimizationLevel))
        return builder.EndTable()
    }

    func CreateStringVector(values: ArrayList<String>): FlatBufferOffset {
        let offsets = ArrayList<FlatBufferOffset>()
        for (value in values) {
            offsets.add(builder.CreateString(value))
        }
        return builder.CreateVectorOffsets(offsets)
    }

    func SaveAttributes(attrs: AttributePack): ArrayList<UInt64> {
        let words = ArrayList<UInt64>()
        let attrIndices = attrs.GetAllIdxOfAttr()
        for (attrIndex in attrIndices) {
            let wordIndex = Int64(attrIndex / 64u64)
            let bitIndex = attrIndex % 64u64
            while (wordIndex >= words.size) {
                words.add(0u64)
            }
            words[wordIndex] = words[wordIndex] | (1u64 << bitIndex)
        }
        return words
    }

    private func IsSupportedSerializedDecl(decl: Decl): Bool {
        if ((decl as FuncParam).isSome()) {
            return true
        }
        if ((decl as FuncDecl).isSome()) {
            return true
        }
        if ((decl as PropDecl).isSome()) {
            return true
        }
        if ((decl as VarDecl).isSome()) {
            return true
        }
        if ((decl as ClassDecl).isSome()) {
            return true
        }
        if ((decl as InterfaceDecl).isSome()) {
            return true
        }
        if ((decl as EnumDecl).isSome()) {
            return true
        }
        if ((decl as StructDecl).isSome()) {
            return true
        }
        if ((decl as TypeAliasDecl).isSome()) {
            return true
        }
        if ((decl as ExtendDecl).isSome()) {
            return true
        }
        return (decl as GenericParamDecl).isSome()
    }

    func SerializedMangledName(decl: Decl): String {
        if (ShouldOmitMangledName(decl)) {
            // ASTWriter.cpp:1635-1639: test export preserves public members of source extensions.
            if (exportForTest && !decl.TestAttr(Attribute.PRIVATE)) {
                if (let Some(outer) <- decl.outerDecl) {
                    if ((outer as ExtendDecl).isSome() && !outer.TestAttr(Attribute.IMPORTED) &&
                        !outer.TestAttr(Attribute.COMPILER_ADD)) {
                        return decl.mangledName
                    }
                }
            }
            return ""
        }
        return decl.mangledName
    }

    private func ShouldOmitMangledName(decl: Decl): Bool {
        let ignoreMangledName = IsInDeclWithAttribute(decl, Attribute.GENERIC) ||
            (decl as GenericParamDecl).isSome() || (decl as PropDecl).isSome() ||
            (decl as TypeAliasDecl).isSome() || (decl as ExtendDecl).isSome() ||
            ((decl as VarDecl).isSome() && !decl.TestAnyAttr(Attribute.STATIC, Attribute.GLOBAL))
        if (!ignoreMangledName) {
            return false
        }
        let isInExtendToExportForTest = if (let Some(outerDecl) <- decl.outerDecl) {
            (outerDecl as ExtendDecl).isSome() && !outerDecl.TestAttr(Attribute.IMPORTED) &&
                !outerDecl.TestAttr(Attribute.COMPILER_ADD) && !decl.TestAttr(Attribute.PRIVATE)
        } else {
            false
        }
        return !exportForTest || !isInExtendToExportForTest
    }

    func IsInDeclWithAttribute(decl: Decl, attr: Attribute): Bool {
        var current: Option<Decl> = Some(decl)
        while (let Some(value) <- current) {
            if (value.TestAttr(attr)) {
                return true
            }
            if (let Some(funcDecl) <- (value as FuncDecl)) {
                if (let Some(ownerFunc) <- funcDecl.ownerFunc) {
                    if (ownerFunc.TestAttr(attr)) {
                        return true
                    }
                }
            }
            current = value.outerDecl
        }
        return false
    }

    func PositionBytes(pos: Position): ArrayList<UInt8> {
        let (packageIndex, fileIndex) = GetFileIndex(pos.fileID)
        let line = pos.line
        let column = pos.column
        if (line < Int64(Int32.Min) || line > Int64(Int32.Max) ||
            column < Int64(Int32.Min) || column > Int64(Int32.Max)) {
            throw IllegalArgumentException("CJO position exceeds signed 32-bit coordinates")
        }
        let ignored = IsIgnoredPosition(pos)
        var slot: Int64 = 0
        while (slot < POSITION_MEMO_SLOTS) {
            if (positionMemoColumn[slot] == column && positionMemoLine[slot] == line &&
                positionMemoFile[slot] == fileIndex && positionMemoPackage[slot] == packageIndex &&
                positionMemoIgnored[slot] == ignored) {
                if (let Some(cached) <- positionMemoBytes[slot]) {
                    return cached
                }
            }
            slot++
        }
        // Position struct is exactly 20 bytes (4 x u32 + 4 x u8); presize to avoid growth copies.
        let out = ArrayList<UInt8>(POSITION_STRUCT_BYTES)
        AppendU32(out, fileIndex)
        AppendU32(out, packageIndex)
        AppendI32(out, line)
        AppendI32(out, column)
        AppendU8(out, if (ignored) { 1u8 } else { 0u8 })
        AppendU8(out, 0u8)
        AppendU8(out, 0u8)
        AppendU8(out, 0u8)
        let target = positionMemoNext
        positionMemoNext = (target + 1) % POSITION_MEMO_SLOTS
        positionMemoBytes[target] = Some(out)
        positionMemoFile[target] = fileIndex
        positionMemoPackage[target] = packageIndex
        positionMemoLine[target] = line
        positionMemoColumn[target] = column
        positionMemoIgnored[target] = ignored
        return out
    }

    func DeclHashBytes(decl: Decl, isTopLevel: Bool): ArrayList<UInt8> {
        let hash = decl.GetHashOrNone()
        let sig = ASTHasher.ExportedSignatureHash(decl, hash?.sig ?? ASTHasher.SigHash(decl))
        var virt = hash?.virt ?? 0u64
        var bodyHash = hash?.bodyHash ?? 0u64
        var savesBody = false
        if (let Some(fd) <- (decl as FuncDecl)) {
            savesBody = fd.funcBody.map({ body => ShouldSaveFunctionBody(body, Some(fd)) }) ?? false
            bodyHash = if (savesBody) { hash.flatMap({ value => value.exportBodyHash }) ?? bodyHash } else { 0u64 }
        } else if (decl is InheritableDecl) {
            if (decl.astKind == ASTKind.CLASS_DECL || decl.astKind == ASTKind.INTERFACE_DECL) {
                virt = ASTHasher.VirtualHash(decl, forExport: true)
            }
            // Local nominal body hashes can contain untyped member implementations.
            bodyHash = 0u64
        }
        RecordExport(decl, isTopLevel, sig, virt, savesBody)
        // Preserve parse-time hashes for rebuilding the producer.
        // DeclHash struct is exactly 5 x u64 = 40 bytes; presize to avoid growth copies.
        let out = ArrayList<UInt8>(DECL_HASH_STRUCT_BYTES)
        AppendU64(out, hash?.instVar ?? 0u64)
        AppendU64(out, if (exportForIncr) { hash?.virt ?? 0u64 } else { virt })
        AppendU64(out, if (exportForIncr) { hash?.sig ?? 0u64 } else { sig })
        AppendU64(out, hash?.srcUse ?? 0u64)
        AppendU64(out, if (exportForIncr) { hash?.bodyHash ?? 0u64 } else { bodyHash })
        return out
    }
}

private func IsIgnoredPosition(pos: Position): Bool {
    return match (pos.GetStatus()) {
        case PositionStatus.IGNORE => true
        case PositionStatus.KEEP => false
    }
}

private func AppendU8(out: ArrayList<UInt8>, value: UInt8): Unit {
    out.add(value)
}

private func AppendU32(out: ArrayList<UInt8>, value: UInt32): Unit {
    out.add(UInt8(value & 0xffu32))
    out.add(UInt8((value >> 8) & 0xffu32))
    out.add(UInt8((value >> 16) & 0xffu32))
    out.add(UInt8((value >> 24) & 0xffu32))
}

@OverflowWrapping
private func AppendI32(out: ArrayList<UInt8>, value: Int64): Unit {
    AppendU32(out, UInt32(Int32(value)))
}

func AppendU64(out: ArrayList<UInt8>, value: UInt64): Unit {
    out.add(UInt8(value & 0xffu64))
    out.add(UInt8((value >> 8) & 0xffu64))
    out.add(UInt8((value >> 16) & 0xffu64))
    out.add(UInt8((value >> 24) & 0xffu64))
    out.add(UInt8((value >> 32) & 0xffu64))
    out.add(UInt8((value >> 40) & 0xffu64))
    out.add(UInt8((value >> 48) & 0xffu64))
    out.add(UInt8((value >> 56) & 0xffu64))
}
