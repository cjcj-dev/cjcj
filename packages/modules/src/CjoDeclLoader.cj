package cjcj::modules

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::utils.{CJC_ASSERT, CORE_PACKAGE_NAME}
import cjcj::ast.AnnotationKind as AstAnnotationKind
import std.collection.*

// Wire data only. AST object ids, imported file ids, annotations and type
// references must still be allocated or resolved in the original order.
class DecodedDeclHeader {
    let name: String
    let exportId: String
    let mangled: String
    let raw: String
    let packageName: String
    let attributes = ArrayList<Attribute>(4)

    init(loader: CjoSignatureMaterializer, reader: CjoFlatBuffer, table: Int64) {
        name = reader.StringField(table, 18)
        exportId = reader.StringField(table, 30)
        mangled = reader.StringField(table, 28)
        raw = reader.StringField(table, 32)
        packageName = reader.StringField(table, 8)
        let attrs = reader.VectorField(table, 22)
        if (attrs >= 0) {
            for (i in 0..reader.VectorLength(attrs)) {
                let word = reader.VectorU64(attrs, i)
                if (word == 0u64) { continue }
                ForEachCjoWireAttrBit(word, i * 64, { bit =>
                    if (let Some(attr) <- loader.FlatAttributeByIndex(bit)) { attributes.add(attr) }
                })
            }
        }
    }
}

extend CjoSignatureMaterializer {
    private func CreateFlatDeclShell(reader: CjoFlatBuffer, record: CjoFlatDecl): Decl {
        if (record.kind == 0u16) {
            return InvalidDecl(INVALID_POSITION)
        }
        if (record.kind == 1u16) {
            let classDecl = ClassDecl()
            classDecl.body = Some(ClassBody())
            return classDecl
        }
        if (record.kind == 2u16) {
            let interfaceDecl = InterfaceDecl()
            interfaceDecl.body = Some(InterfaceBody())
            return interfaceDecl
        }
        if (record.kind == 3u16) {
            return FuncDecl()
        }
        if (record.kind == 4u16) {
            return PropDecl()
        }
        if (record.kind == 5u16) {
            return VarDecl()
        }
        if (record.kind == 6u16) {
            return VarWithPatternDecl()
        }
        if (record.kind == 14u16) { return ThisParam() }
        if (record.kind == 7u16) {
            return FuncParam()
        }
        if (record.kind == 8u16) {
            let structDecl = StructDecl()
            structDecl.body = Some(StructBody())
            return structDecl
        }
        if (record.kind == 9u16) {
            let enumDecl = EnumDecl()
            enumDecl.bodyScope = Some(DummyBody())
            return enumDecl
        }
        if (record.kind == 10u16) {
            let extendDecl = ExtendDecl()
            extendDecl.bodyScope = Some(DummyBody())
            return extendDecl
        }
        if (record.kind == 11u16) {
            mayContainAliases = true
            return TypeAliasDecl()
        }
        if (record.kind == 12u16) {
            return GenericParamDecl()
        }
        if (record.kind == 13u16) {
            return BuiltInDecl(FlatBuiltInType(reader, record))
        }
        throw IllegalArgumentException("unsupported FlatBuffer DeclKind ${record.kind}")
    }

    func FlatMode(reader: CjoFlatBuffer, table: Int64, slot: Int64): ASTMode {
        let mode = reader.OffsetField(table, slot)
        if (mode < 0) { return ASTMode.NOT }
        return ASTMode.FromWire(reader.U8Field(mode, 4, 0u8))
    }

    private func ApplyFlatDeclBasicInfo(reader: CjoFlatBuffer, record: CjoFlatDecl, decl: Decl): Unit {
        decl.begin = LoadFlatPosition(reader, reader.TableField(record.table, 14))
        decl.end = LoadFlatPosition(reader, reader.TableField(record.table, 16))
        // Read strings only when this indexed record is actually materialized.
        let header: Option<DecodedDeclHeader> = if (decodedHeaders.isEmpty()) { None } else { decodedHeaders[Int64(record.index) - 1] }
        let identifier = header?.name ?? reader.StringField(record.table, 18)
        let identifierPos = LoadFlatPosition(reader, reader.TableField(record.table, 20))
        let identifierEnd = if (identifierPos == INVALID_POSITION || identifierPos == DEFAULT_POSITION) {
            identifierPos
        } else {
            identifierPos + identifier.size
        }
        let isRaw = reader.U8Field(record.table, Int64(MF_DECL_VT_ISRAWIDENTIFIER), 0u8) != 0u8
        decl.identifier = SrcIdentifier(identifier, identifierPos, identifierEnd, isRaw)
        decl.exportId = header?.exportId ?? reader.StringField(record.table, 30)
        decl.mangledName = header?.mangled ?? reader.StringField(record.table, 28)
        decl.rawMangleName = header?.raw ?? reader.StringField(record.table, 32)
        let entries = reader.VectorField(record.table, Int64(MF_DECL_VT_PLUGINMETA))
        if (entries >= 0) {
            let meta = HashMap<String, String>()
            for (i in 0..reader.VectorLength(entries)) {
                let entry = reader.VectorOffsetElement(entries, i)
                meta[reader.StringField(entry, 4)] = reader.StringField(entry, 6)
            }
            decl.pluginMeta = Some(meta)
        }
        decl.resolvedMode = FlatMode(reader, record.table, 42)
        let serializedPackage = header?.packageName ?? reader.StringField(record.table, 8)
        decl.fullPackageName = if (serializedPackage.isEmpty()) { packageName } else { serializedPackage }
        decl.moduleName = RootPackageName(decl.fullPackageName)
        decl.toBeCompiled = false
        if (let Some(decoded) <- header) {
            for (attr in decoded.attributes) { decl.EnableAttr(attr) }
        } else {
            ApplyFlatAttributes(reader, record, decl)
        }
        ApplyFlatAnnotations(reader, record, decl)
        MarkFlatImportedDecl(decl)
        ApplyFlatDeclHash(reader, record, decl)
    }

    // Loads the Decl.annotations vector (Decl field 10 -> vtable slot 24) onto the decl.
    // Mirrors ASTLoader::ASTLoaderImpl::LoadDeclBasicInfo annotation loop (ASTLoader.cpp:628-638)
    // and LoadAnnotation/LoadAnnotationArgs (ASTLoader.cpp:641-708). Bounded faithful slice:
    // built-in annotation kinds plus literal (LitConstExpr) args, matching the writer slice.
    private func ApplyFlatAnnotations(reader: CjoFlatBuffer, record: CjoFlatDecl, decl: Decl): Unit {
        decl.DisableAttr(Attribute.ARKTS)
        let annos = reader.VectorField(record.table, 24)
        if (annos < 0) {
            return
        }
        var idx: Int64 = 0
        let count = reader.VectorLength(annos)
        while (idx < count) {
            let annoTable = reader.VectorOffsetElement(annos, idx)
            if (annoTable >= 0) {
                if (let Some(annotation) <- LoadFlatAnnotation(reader, annoTable)) {
                    if (annotation.kind == AstAnnotationKind.C) { decl.EnableAttr(Attribute.C) }
                    if (annotation.kind == AstAnnotationKind.ARKTS) { decl.EnableAttr(Attribute.ARKTS) }
                    if (annotation.kind == AstAnnotationKind.ARKTS_HAS_THIS) { decl.EnableAttr(Attribute.ARKTS_HAS_THIS) }
                    if (annotation.kind != AstAnnotationKind.ARKTS || !annotation.args.isEmpty()) {
                        decl.annotations.add(annotation)
                    }
                }
            }
            idx++
        }
    }

    // Mirrors ASTLoader::ASTLoaderImpl::LoadAnnotation (ASTLoader.cpp:641-692). Anno record
    // (schema/ModuleFormat.fbs:321-326): field 0 kind (slot 4), 1 identifier (slot 6),
    // 2 args (slot 8). The target FullId (slot 10) is not consumed in this bounded slice.
    private func LoadFlatAnnotation(reader: CjoFlatBuffer, annoTable: Int64): Option<Annotation> {
        let kindValue = reader.U16Field(annoTable, 4, 0u16)
        let annotation = Annotation()
        match (kindValue) {
            case 0u16 => annotation.kind = AstAnnotationKind.DEPRECATED
            case 1u16 =>
                // AnnoKind_TestRegistration -> @Attribute[TEST_REGISTER] (ASTLoader.cpp:649-652).
                annotation.kind = AstAnnotationKind.ATTRIBUTE
                annotation.attrs.add(Token(TokenKind.IDENTIFIER, "TEST_REGISTER"))
            case 2u16 => annotation.kind = AstAnnotationKind.FROZEN
            case 3u16 =>
                annotation.kind = AstAnnotationKind.CUSTOM
                annotation.isCompileTimeVisible = true
            case 4u16 => annotation.kind = AstAnnotationKind.JAVA_MIRROR
            case 5u16 => annotation.kind = AstAnnotationKind.JAVA_IMPL
            case 6u16 => annotation.kind = AstAnnotationKind.OBJ_C_MIRROR
            case 7u16 => annotation.kind = AstAnnotationKind.OBJ_C_IMPL
            case 8u16 => annotation.kind = AstAnnotationKind.FOREIGN_NAME
            case 9u16 => annotation.kind = AstAnnotationKind.JAVA_HAS_DEFAULT
            case 10u16 => annotation.kind = AstAnnotationKind.ANNOTATION
            case 11u16 => annotation.kind = AstAnnotationKind.JAVA
            case kind where kind == MF_ANNO_KIND_ARKTS => annotation.kind = AstAnnotationKind.ARKTS
            case kind where kind == MF_ANNO_KIND_RAW_VALUE => annotation.kind = AstAnnotationKind.ARKTS_RAW_VALUE
            case kind where kind == MF_ANNO_KIND_HAS_THIS => annotation.kind = AstAnnotationKind.ARKTS_HAS_THIS
            case kind where kind == MF_ANNO_KIND_C => annotation.kind = AstAnnotationKind.C
            case 12u16 => annotation.kind = AstAnnotationKind.OBJ_C
            case kind where kind == MF_ANNO_KIND_JS => annotation.kind = AstAnnotationKind.JS
            case kind where kind == MF_ANNO_KIND_JS_EXPORT => annotation.kind = AstAnnotationKind.JS_EXPORT
            case _ => return UnreadableAnnotation()
        }
        if (reader.OffsetField(annoTable, 6) < 0) { return UnreadableAnnotation() }
        annotation.identifier = Identifier(reader.StringField(annoTable, 6))
        if (!LoadFlatAnnotationArgs(reader, annoTable, annotation)) { return UnreadableAnnotation() }
        if (annotation.kind == AstAnnotationKind.JS || annotation.kind == AstAnnotationKind.JS_EXPORT) {
            annotation.wasmJsInfo = LoadWasmJsOptions(annotation)
        }
        return annotation
    }

    // The parser normalizes bare options to named Boolean literals. Keep the existing
    // AnnoArg vector as the single wire representation of the checked options.
    private func LoadWasmJsOptions(annotation: Annotation): WasmJsAnnotationInfo {
        var info = WasmJsAnnotationInfo()
        for (arg in annotation.args) {
            let literal = (arg.expr.getOrThrow() as LitConstExpr).getOrThrow()
            let value = literal.stringValue
            let flag = value == "true"
            match (arg.name.Val()) {
                case "" | "name" => info.name = Some(value)
                case "module" => info.moduleName = Some(value)
                case "global" =>
                    if (literal.kind == LitConstKind.STRING) {
                        info.globalObject = Some(WasmJsGlobal.OBJECT(value))
                    } else if (flag) {
                        info.globalObject = Some(WasmJsGlobal.ROOT)
                    }
                case "property" => info.property = flag
                case "getter" => info.getter = flag
                case "setter" => info.setter = flag
                case "ignore" | "Invisible" => info.ignore = flag
                case "async" => info.isAsync = flag
                case _ => ()
            }
        }
        return info
    }

    // Mirrors ASTLoader::ASTLoaderImpl::LoadAnnotationArgs (ASTLoader.cpp:694-708). AnnoArg
    // (schema/ModuleFormat.fbs:328-331): field 0 name (slot 4), 1 expr index (slot 6).
    // Reuses LoadFlatExpr (LitConstExpr-only) for the arg expr.
    private func LoadFlatAnnotationArgs(reader: CjoFlatBuffer, annoTable: Int64, annotation: Annotation): Bool {
        let args = reader.VectorField(annoTable, 8)
        if (args < 0) {
            return annotation.kind == AstAnnotationKind.ARKTS || annotation.kind == AstAnnotationKind.C
        }
        for (idx in 0..reader.VectorLength(args)) {
            let argTable = reader.VectorOffsetElement(args, idx)
            if (argTable < 0 || reader.OffsetField(argTable, 4) < 0) { return false }
            let expr = LoadFlatExpr(reader, reader.U32Field(argTable, 6, 0u32)) ?? return false
            if (annotation.kind != AstAnnotationKind.ANNOTATION &&
                !(annotation.kind == AstAnnotationKind.C && expr is RefExpr) &&
                !(expr is LitConstExpr)) { return false }
            let arg = FuncArg()
            arg.name = SrcIdentifier(reader.StringField(argTable, 4))
            arg.expr = expr
            annotation.args.add(arg)
        }
        return true
    }

    private func UnreadableAnnotation(): Option<Annotation> {
        diag.DiagnoseRefactor(DiagKindRefactor.package_unsupported_load, DEFAULT_POSITION, arguments: ["annotation"])
        return None
    }

    private func ApplyFlatDeclHash(reader: CjoFlatBuffer, record: CjoFlatDecl, decl: Decl): Unit {
        let hashPos = reader.TableField(record.table, 34)
        if (hashPos < 0) {
            return
        }
        decl.hash.instVar = reader.U64At(hashPos)
        decl.hash.virt = reader.U64At(hashPos + 8)
        decl.hash.sig = reader.U64At(hashPos + 16)
        decl.hash.srcUse = reader.U64At(hashPos + 24)
        decl.hash.bodyHash = reader.U64At(hashPos + 32)
    }

    private func ApplyFlatAttributes(reader: CjoFlatBuffer, record: CjoFlatDecl, decl: Decl): Unit {
        let attrs = reader.VectorField(record.table, 22)
        if (attrs < 0) {
            return
        }
        var wordIdx: Int64 = 0
        let wordCount = reader.VectorLength(attrs)
        while (wordIdx < wordCount) {
            let word = reader.VectorU64(attrs, wordIdx)
            var bit: Int64 = 0
            while (bit < 64) {
                if ((word & (1u64 << UInt64(bit))) != 0u64) {
                    EnableFlatAttribute(decl, wordIdx * 64 + bit)
                }
                bit++
            }
            wordIdx++
        }
    }

    private func EnableFlatAttribute(decl: Decl, idx: Int64): Unit {
        if (let Some(attr) <- FlatAttributeByIndex(idx)) {
            decl.EnableAttr(attr)
        }
    }

    func FlatAttributeByIndex(idx: Int64): Option<Attribute> {
        return match (idx) {
            case 0 => Some(Attribute.IN_REFERENCE_CYCLE)
            case 1 => Some(Attribute.UNREACHABLE)
            case 2 => Some(Attribute.IMPLICIT_USED)
            case 3 => Some(Attribute.IMPORTED)
            case 4 => Some(Attribute.GLOBAL)
            case 5 => Some(Attribute.INITIALIZED)
            case 6 => Some(Attribute.COMPILER_ADD)
            case 7 => Some(Attribute.GENERIC)
            case 8 => Some(Attribute.DEFAULT)
            case 9 => Some(Attribute.STATIC)
            case 10 => Some(Attribute.PUBLIC)
            case 11 => Some(Attribute.PRIVATE)
            case 12 => Some(Attribute.PROTECTED)
            case 13 => Some(Attribute.EXTERNAL)
            case 14 => Some(Attribute.INTERNAL)
            case 15 => Some(Attribute.OVERRIDE)
            case 16 => Some(Attribute.REDEF)
            case 17 => Some(Attribute.ABSTRACT)
            case 18 => Some(Attribute.SEALED)
            case 19 => Some(Attribute.OPEN)
            case 20 => Some(Attribute.OPERATOR)
            case 21 => Some(Attribute.FOREIGN)
            case 22 => Some(Attribute.UNSAFE)
            case 23 => Some(Attribute.MUT)
            case 24 => Some(Attribute.HAS_BROKEN)
            case 25 => Some(Attribute.IN_STRUCT)
            case 26 => Some(Attribute.IN_EXTEND)
            case 27 => Some(Attribute.IN_ENUM)
            case 28 => Some(Attribute.IN_CLASSLIKE)
            case 29 => Some(Attribute.IN_MACRO)
            case 30 => Some(Attribute.PRIMARY_CONSTRUCTOR)
            case 31 => Some(Attribute.CONSTRUCTOR)
            case 32 => Some(Attribute.ENUM_CONSTRUCTOR)
            case 33 => Some(Attribute.FINALIZER)
            case 34 => Some(Attribute.IS_CLONED_SOURCE_CODE)
            case 35 => Some(Attribute.IS_CAPTURE)
            case 36 => Some(Attribute.IN_CORE)
            case 37 => Some(Attribute.NEED_AUTO_BOX)
            case 38 => Some(Attribute.MACRO_EXPANDED_NODE)
            case 39 => Some(Attribute.MACRO_FUNC)
            case 40 => Some(Attribute.MACRO_INVOKE_FUNC)
            case 41 => Some(Attribute.MACRO_INVOKE_BODY)
            case 42 => Some(Attribute.LEFT_VALUE)
            case 43 => Some(Attribute.C)
            case 44 => Some(Attribute.SRC_IMPORTED)
            case 45 => Some(Attribute.JAVA_APP)
            case 46 => Some(Attribute.JAVA_EXT)
            case 47 => Some(Attribute.STD_CALL)
            case 48 => Some(Attribute.NO_MANGLE)
            case 49 => Some(Attribute.INITIALIZATION_CHECKED)
            case 50 => Some(Attribute.IS_BROKEN)
            case 51 => Some(Attribute.GENERIC_INSTANTIATED)
            case 52 => Some(Attribute.HAS_INITIAL)
            case 53 => Some(Attribute.IS_VOLATILE)
            case 54 => Some(Attribute.NUMERIC_OVERFLOW)
            case 55 => Some(Attribute.INTRINSIC)
            case 56 => Some(Attribute.TOOL_ADD)
            case 57 => Some(Attribute.IS_CHECK_VISITED)
            case 58 => Some(Attribute.INCRE_COMPILE)
            case 59 => Some(Attribute.SIDE_EFFECT)
            case 60 => Some(Attribute.IMPLICIT_ADD)
            case 61 => Some(Attribute.MAIN_ENTRY)
            case 62 => Some(Attribute.GENERATED_TO_MOCK)
            case 63 => Some(Attribute.IS_OUTERMOST)
            case 64 => Some(Attribute.IS_ANNOTATION)
            case 65 => Some(Attribute.NO_REFLECT_INFO)
            case 66 => Some(Attribute.MOCK_SUPPORTED)
            case 67 => Some(Attribute.OPEN_TO_MOCK)
            case 68 => Some(Attribute.INTERFACE_IMPL)
            case 69 => Some(Attribute.FOR_TEST)
            case 70 => Some(Attribute.CONTAINS_MOCK_CREATION_CALL)
            case 71 => Some(Attribute.COMMON)
            case 72 => Some(Attribute.FROM_COMMON_PART)
            case 73 => Some(Attribute.COMMON_NON_EXHAUSTIVE)
            case 74 => Some(Attribute.SPECIFIC)
            case 75 => Some(Attribute.COMMON_WITH_DEFAULT)
            case 76 => Some(Attribute.JAVA_FOREIGN)
            case 77 => Some(Attribute.JAVA_EXPORT)
            case 78 => Some(Attribute.JAVA_HAS_DEFAULT)
            case 79 => Some(Attribute.JAVA_FOREIGN_SYNTHETIC_WRAPPER)
            case 80 => Some(Attribute.OBJ_C_FOREIGN)
            case 81 => Some(Attribute.OBJ_C_EXPORT)
            case 82 => Some(Attribute.OBJ_C_INIT)
            case 83 => Some(Attribute.OBJ_C_OPTIONAL)
            case 84 => Some(Attribute.JAVA_CJ_MAPPING)
            case 85 => Some(Attribute.OBJ_C_CJ_MAPPING)
            case 86 => Some(Attribute.CJ_MIRROR_JAVA_INTERFACE_FWD)
            case 87 => Some(Attribute.DESUGARED_FOREIGN_FIELD)
            case 88 => Some(Attribute.HAS_INITED_FIELD)
            case 89 => Some(Attribute.OBJ_C_FOREIGN_INTERFACE_HANDLE_WRAPPER)
            case 90 => Some(Attribute.CJ_MIRROR_JAVA_INTERFACE_DEFAULT)
            case 91 => Some(Attribute.CJ_MIRROR_OBJC_INTERFACE_FWD)
            case 92 => Some(Attribute.ALREADY_LOADED)
            case 93 => Some(Attribute.JAVA_EXPORT_REGISTRY_COMPANION)
            case 94 => Some(Attribute.DOES_NOT_THROW)
            case 95 => Some(Attribute.OBJ_C_EXPORT_REGISTRY_COMPANION)
            case 96 => Some(Attribute.OBJ_C_EXPORT_MOVED_MEMBER_PROXY)
            case 99 => Some(Attribute.ARKTS_FUNCTION_WRAPPER)
            case 100 => Some(Attribute.ARKTS_CLASS_WRAPPER)
            case 101 => Some(Attribute.ARKTS_WRITE_ONLY_PROP)
            case 102 => Some(Attribute.ARKTS_INTERFACE_WRAPPER)
            case 103 => Some(Attribute.ARKTS_LOWERED)
            case 104 => Some(Attribute.ARKTS_HAS_THIS)
            case 105 => Some(Attribute.JS_IMPORT)
            case 106 => Some(Attribute.JS_EXPORT)
            case 107 => Some(Attribute.JS_EXPORT_IGNORE)
            case 108 => Some(Attribute.JS_ASYNC)
            case _ => None
        }
    }

    private func MarkFlatImportedDecl(decl: Decl): Unit {
        if (!decl.TestAttr(Attribute.FROM_COMMON_PART) || !deserializingCommon) {
            decl.EnableAttr(Attribute.IMPORTED)
        }
    }

    func FileByFlatIndex(index: UInt32): File {
        return filesByIndex.get(index) ??
            throw IllegalStateException("FlatBuffer file index ${index} is not registered for package '${packageName}'")
    }

    func LoadFlatPosition(reader: CjoFlatBuffer, posTable: Int64): Position {
        if (posTable < 0) {
            throw IllegalStateException("FlatBuffer Position is null")
        }
        let fileIndex = reader.U32At(posTable)
        let pkgIndex = reader.U32At(posTable + 4)
        let line = reader.I32At(posTable + 8)
        let column = reader.I32At(posTable + 12)
        let fileID = if (pkgIndex == 0u32) {
            if (fileIndex == 0u32) {
                0u64
            } else {
                let idx = Int64(fileIndex) - 1
                if (idx >= allFileIds.size) {
                    throw IllegalStateException(
                        "FlatBuffer file index ${fileIndex} is out of range for package '${packageName}'")
                }
                allFileIds[idx]
            }
        } else {
            let importOffset = Int64(pkgIndex) - 1
            let selfFileId: Option<UInt64> = if (deserializingCommon && flatImports >= 0 && importOffset >= 0 &&
                importOffset < reader.VectorLength(flatImports)) {
                CommonPartSelfPackageFileId(reader.StringAt(reader.VectorOffsetElement(flatImports, importOffset)),
                    fileIndex)
            } else {
                Option<UInt64>.None
            }
            if (let Some(selfId) <- selfFileId) {
                selfId
            } else if (let Some(importedFile) <- ImportedFileByFlatPosition(reader, pkgIndex, fileIndex)) {
                let importedFileID = importedFile.begin.fileID
                if (!idToFileMap.contains(importedFileID)) {
                    idToFileMap[importedFileID] = importedFile
                }
                importedFileID
            } else {
                0u64
            }
        }
        return Position(fileID, line, column)
    }

    // Macro-expanded declarations can refer to their own package by name (ASTWriter SaveDecl). While the
    // common part is deserialized that name resolves to the specific package, whose file list differs, so
    // such positions use this package's own file ids (ASTLoader.cpp LoadPos, upstream !2300).
    func CommonPartSelfPackageFileId(fullPackageName: String, fileIndex: UInt32): Option<UInt64> {
        if (!deserializingCommon || fullPackageName != packageName) {
            return None
        }
        if (Int64(fileIndex) >= allFileIds.size) {
            throw IllegalStateException(
                "FlatBuffer file index ${fileIndex} is out of range for package '${packageName}'")
        }
        return allFileIds[Int64(fileIndex)]
    }

    private func ImportedFileByFlatPosition(reader: CjoFlatBuffer, pkgIndex: UInt32, fileIndex: UInt32): Option<File> {
        let importOffset = Int64(pkgIndex) - 1
        if (flatImports < 0 || importOffset < 0 || importOffset >= reader.VectorLength(flatImports)) {
            throw IllegalStateException("FlatBuffer package index ${pkgIndex} is not registered for package '${packageName}'")
        }
        let fullPackageName = reader.StringAt(reader.VectorOffsetElement(flatImports, importOffset))
        let importedPackage = FindImportedPackage(fullPackageName)
        if (let None <- importedPackage) {
            return None
        }
        let imported = importedPackage.getOrThrow()
        if (Int64(fileIndex) >= imported.files.size) {
            throw IllegalStateException("FlatBuffer file index ${fileIndex} is out of range for package '${fullPackageName}'")
        }
        return Some(imported.files[Int64(fileIndex)])
    }

    private func FindImportedPackage(fullPackageName: String): Option<Package> {
        for (importedPackage in importedPackages) {
            if (importedPackage.fullPackageName == fullPackageName) {
                return Some(importedPackage)
            }
        }
        return None
    }

    private func FlatBuiltInType(reader: CjoFlatBuffer, record: CjoFlatDecl): BuiltInType {
        let infoTable = reader.OffsetField(record.table, 38)
        if (infoTable < 0) {
            throw IllegalStateException("FlatBuffer BuiltInDecl '${reader.StringField(record.table, 18)}' has no BuiltInInfo")
        }
        let kind = reader.U8Field(infoTable, 4, 0u8)
        if (kind == 0u8) { return BuiltInType.ARRAY }
        if (kind == 1u8) { return BuiltInType.VARRAY }
        if (kind == 2u8) { return BuiltInType.POINTER }
        if (kind == 3u8) { return BuiltInType.CSTRING }
        if (kind == 4u8) { return BuiltInType.CFUNC }
        throw IllegalArgumentException("unsupported FlatBuffer BuiltInType ${kind}")
    }

    private func SetFlatGeneric(reader: CjoFlatBuffer, record: CjoFlatDecl, decl: Decl): Unit {
        if (let Some(existing) <- ExistingFlatGeneric(decl)) {
            MapFlatGenericParameters(reader, record, existing)
            return
        }
        let genericTable = reader.OffsetField(record.table, 12)
        if (genericTable < 0) {
            return
        }
        let typeParams = reader.VectorField(genericTable, 4)
        if (typeParams < 0) {
            return
        }
        let generic = Generic()
        var idx: Int64 = 0
        let count = reader.VectorLength(typeParams)
        while (idx < count) {
            let paramIndex = reader.VectorU32(typeParams, idx)
            if (let Some(paramRecord) <- GetFormatDeclByIndexImpl(paramIndex)) {
                if (let Some(paramDecl) <- EnsureFlatDecl(paramRecord)) {
                    if (let Some(gpd) <- (paramDecl as GenericParamDecl)) {
                        gpd.outerDecl = Some(decl)
                        EnsureFlatGenericParamMangle(gpd, decl, idx)
                        flatGenericParamDecls[paramIndex] = gpd
                        generic.typeParameters.add(gpd)
                    }
                }
            }
            idx++
        }
        if (!generic.typeParameters.isEmpty()) {
            decl.EnableAttr(Attribute.GENERIC)
            if (let Some(funcDecl) <- (decl as FuncDecl)) {
                if (let Some(body) <- funcDecl.funcBody) {
                    body.generic = Some(generic)
                    return
                }
            }
            decl.generic = Some(generic)
        }
    }

    private func EnsureFlatGenericParamMangle(param: GenericParamDecl, owner: Decl, ordinal: Int64): Unit {
        if (!param.mangledName.isEmpty()) {
            return
        }
        let ownerMangle = if (!owner.mangledName.isEmpty()) {
            owner.mangledName
        } else if (!owner.exportId.isEmpty()) {
            owner.exportId
        } else if (!owner.rawMangleName.isEmpty()) {
            owner.rawMangleName
        } else {
            owner.fullPackageName + "." + owner.identifier.Val()
        }
        let paramMangle = ownerMangle + ".G${ordinal}." + param.identifier.Val()
        param.mangledName = paramMangle
        param.rawMangleName = paramMangle
    }

    private func ExistingFlatGeneric(decl: Decl): Option<Generic> {
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (let Some(body) <- funcDecl.funcBody) {
                if (let Some(generic) <- body.generic) {
                    return Some(generic)
                }
            }
        }
        return decl.generic
    }

    private func MapFlatGenericParameters(reader: CjoFlatBuffer, record: CjoFlatDecl, generic: Generic): Unit {
        let genericTable = reader.OffsetField(record.table, 12)
        if (genericTable < 0) {
            return
        }
        let typeParams = reader.VectorField(genericTable, 4)
        if (typeParams < 0) {
            return
        }
        var idx: Int64 = 0
        let limit = if (reader.VectorLength(typeParams) < generic.typeParameters.size) {
            reader.VectorLength(typeParams)
        } else {
            generic.typeParameters.size
        }
        while (idx < limit) {
            flatGenericParamDecls[reader.VectorU32(typeParams, idx)] = generic.typeParameters[idx]
            idx++
        }
    }

    private func IsFlatInheritableDeclKind(kind: UInt16): Bool {
        return kind == 1u16 || kind == 2u16 || kind == 8u16 || kind == 9u16 || kind == 10u16
    }


    func EnsureFlatDecl(record: CjoFlatDecl): Option<Decl> {
        let index = packageIndex.getOrThrow()
        let slot = Int64(index.SlotForWire(record.index))
        if (index.state[slot] == 3 || decodeFailed) { return None }
        if (let Some(existing) <- allLoadedDecls.get(record.index)) {
            if (let Some(fn) <- (existing as FuncDecl)) {
                BackfillFlatFuncBody(fn)
            }
            return Some(existing)
        }
        let reader = flat.getOrThrow()
        index.state[slot] = 1
        pendingDecls.add(record.index)
        let decl = CreateFlatDeclShell(reader, record)
        allLoadedDecls.add(record.index, decl)
        ApplyFlatDeclBasicInfo(reader, record, decl)
        if (let Some(gpd) <- (decl as GenericParamDecl)) {
            gpd.SetTy(typeManager.GetGenericsTy(gpd))
            flatGenericParamDecls[record.index] = gpd
            if (!gpd.exportId.isEmpty()) {
                AddDeclToImportedPackage(gpd)
            }
            return Some(gpd)
        }
        if (ShouldAddFlatDeclToImportedPackage(record.kind)) {
            AddDeclToImportedPackage(decl)
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            LoadFlatFuncDeclAdvancedInfo(reader, record, funcDecl)
            return Some(funcDecl)
        }
        if (IsFlatInheritableDeclKind(record.kind) || record.kind == 11u16 || record.kind == 13u16) {
            SetFlatGeneric(reader, record, decl)
        }
        if (record.kind == 5u16) {
            if (let Some(varDecl) <- (decl as VarDecl)) {
                LoadFlatVarInfo(reader, record, varDecl)
            }
        }
        if (record.kind == 6u16) {
            if (let Some(varWithPattern) <- (decl as VarWithPatternDecl)) {
                LoadFlatVarWithPatternInfo(reader, record, varWithPattern)
            }
        }
        if (record.kind == 14u16) { return Some(decl) }
        if (let Some(param) <- (decl as FuncParam)) {
            LoadFlatParamInfo(reader, record, param)
        }
        if (let Some(propDecl) <- (decl as PropDecl)) {
            LoadFlatPropInfo(reader, record, propDecl)
        }
        if (let Some(enumDecl) <- (decl as EnumDecl)) {
            LoadFlatEnumInfo(reader, record, enumDecl)
        }
        if (let Some(inheritable) <- (decl as InheritableDecl)) {
            LoadInheritableDeclAdvancedInfo(reader, record, inheritable)
        }
        return Some(decl)
    }

    private func LoadFlatFuncDeclAdvancedInfo(reader: CjoFlatBuffer, record: CjoFlatDecl, funcDecl: FuncDecl): Unit {
        let infoTable = reader.OffsetField(record.table, 38)
        if (infoTable < 0) {
            throw IllegalStateException("FlatBuffer FuncDecl '${reader.StringField(record.table, 18)}' has no FuncInfo")
        }
        funcDecl.overflowStrategy = FlatOverflowStrategy(reader.U8Field(infoTable, 6, 0u8))
        funcDecl.op = FlatOperatorKind(reader.U8Field(infoTable, 8, 0u8))
        funcDecl.isConst = reader.U8Field(infoTable, 12, 0u8) != 0u8
        funcDecl.isInline = (reader.U8Field(infoTable, 14, 0u8) != 0u8) && canInline
        funcDecl.isFastNative = reader.U8Field(infoTable, 16, 0u8) != 0u8
        if (reader.U8Field(infoTable, 18, 0u8) != 0u8) {
            funcDecl.modifiers.add(Modifier(TokenKind.EXCLAVE, funcDecl.begin))
        }
        let runtimeAnnoBits = reader.U8Field(infoTable, 20, 0u8)
        if (runtimeAnnoBits != 0u8) {
            ApplyFlatFuncRuntimeAnnos(funcDecl, runtimeAnnoBits)
        }
        // Mirror ASTLoader.cpp:810-811: derive isFrozen from the loaded @Frozen annotation
        // (annotations are loaded in ApplyFlatDeclBasicInfo, which runs before this).
        funcDecl.isFrozen = funcDecl.HasAnno(AstAnnotationKind.FROZEN)
        let bodyTable = reader.OffsetField(infoTable, 4)
        if (bodyTable < 0) {
            throw IllegalStateException("FlatBuffer FuncDecl '${reader.StringField(record.table, 18)}' has no FuncBody")
        }
        let shouldImportBody = ShouldImportFlatFuncBody(reader, bodyTable, funcDecl)
        let body = LoadFlatFuncBody(reader, bodyTable, Some(funcDecl), funcDecl.isInline, shouldImportBody)
        body.funcDecl = Some(funcDecl)
        funcDecl.funcBody = Some(body)
        SetFlatGeneric(reader, record, funcDecl)
        if (importSrcCode && !shouldImportBody && body.hasSerializedBody) {
            skippedFuncBodies[funcDecl] = (record.index, bodyTable)
        }
        FinishFlatFuncBody(funcDecl, body)
    }

    private func ApplyFlatFuncRuntimeAnnos(funcDecl: FuncDecl, bits: UInt8): Unit {
        let entries: Array<(UInt8, AstAnnotationKind, String)> = [
            (0x01u8, AstAnnotationKind.NO_HEAP_ALLOC, "NoHeapAlloc"),
            (0x02u8, AstAnnotationKind.NO_WRITE_BARRIER, "NoWriteBarrier"),
            (0x04u8, AstAnnotationKind.NO_WRITE_BARRIER_REC, "NoWriteBarrierRec"),
            (0x08u8, AstAnnotationKind.NO_STACK_GROW, "NoStackGrow"),
            (0x10u8, AstAnnotationKind.SYSTEM_STACK, "SystemStack")
        ]
        for ((mask, kind, name) in entries) {
            if ((bits & mask) != 0u8 && !funcDecl.HasAnno(kind)) {
                let anno = Annotation()
                anno.kind = kind
                anno.identifier = Identifier(name)
                funcDecl.annotations.add(anno)
            }
        }
    }

    private func BackfillFlatFuncBody(funcDecl: FuncDecl): Unit {
        let (wire, bodyTable) = skippedFuncBodies.get(funcDecl) ?? return
        let reader = flat.getOrThrow()
        if (!ShouldImportFlatFuncBody(reader, bodyTable, funcDecl)) { return }

        // Remove before decoding: a recursive reference must reuse the same signature.
        pendingBodyBackfills.add((wire, funcDecl, funcDecl.TestAttr(Attribute.SRC_IMPORTED), bodyTable))
        skippedFuncBodies.remove(funcDecl)
        let body = funcDecl.funcBody.getOrThrow()
        for (list in body.paramLists) {
            for (param in list.params) {
                if (let Some(helper) <- param.desugarDecl) {
                    let prevForced = ownerForcedBodyImport
                    ownerForcedBodyImport = true
                    try {
                        BackfillFlatFuncBody(helper)
                    } finally {
                        ownerForcedBodyImport = prevForced
                    }
                }
            }
        }
        LoadFlatFuncBodyContent(reader, bodyTable, true, body)
        FinishFlatFuncBody(funcDecl, body)
    }

    private func FinishFlatFuncBody(funcDecl: FuncDecl, body: FuncBody): Unit {
        if (importSrcCode && body.body.isSome()) {
            if (body.generic.isNone() && IsGlobalOrMember(funcDecl)) {
                importNonGenericSrcFuncDecls.add(funcDecl)
            }
            funcDecl.EnableAttr(Attribute.SRC_IMPORTED)
        }
        SetOuterFunctionDecl(funcDecl)
        // Update param functions' references: set ownerFunc on each param's desugar (default-param)
        // function, for top-level AND member funcs. Mirrors C++ ASTLoader.cpp:829-833 — without this
        // a top-level imported generic func's default-param desugar (e.g. y.1 <T$0,P$1>) has no
        // ownerFunc, so MangleFunctionDecl skips MangleDeclName and never declares <T$0> on the
        // generics stack, throwing "Using undeclared generic type" at mangle time.
        if (!body.paramLists.isEmpty()) {
            for (param in body.paramLists[0].params) {
                if (let Some(desugar) <- param.desugarDecl) {
                    desugar.ownerFunc = Some(funcDecl)
                    desugar.isFrozen = funcDecl.isFrozen
                    if (importSrcCode && !funcDecl.TestAttr(Attribute.GENERIC) && IsGlobalOrMember(funcDecl)) {
                        if (let Some(desugarBody) <- desugar.funcBody) {
                            if (desugarBody.body.isSome()) {
                                importNonGenericSrcFuncDecls.add(desugar)
                            }
                        }
                    }
                }
            }
        }
    }

    private func ShouldImportFlatFuncBody(reader: CjoFlatBuffer, bodyTable: Int64, funcDecl: FuncDecl): Bool {
        if (!importSrcCode) { return false }
        let always = reader.U8Field(bodyTable, 10, 0u8) != 0u8
        if (always || funcDecl.isInline || funcDecl.isConst) { return true }
        if (loadingExprBodyDepth > 0 || ownerForcedBodyImport) { return true }
        if (funcDecl.TestAttr(Attribute.DEFAULT)) { return true }
        if (deserializingCommon || funcDecl.TestAttr(Attribute.FROM_COMMON_PART)) { return true }
        if (funcDecl.isFrozen && (canLoadFrozen || inCPointerExtend ||
            funcDecl.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL))) {
            return true
        }
        // Compatibility with legacy .cjo files (e.g. v0.0.6 seed) where FuncBody.always was never set:
        // a default-param helper referenced directly outside its owner's param list belongs to an
        // actively deserialized expression and must keep its body.
        if (!inParamDesugarLoad && funcDecl.TestAttr(Attribute.HAS_INITIAL)) { return true }
        return false
    }

    private func IsFlatCPointerExtend(reader: CjoFlatBuffer, record: CjoFlatDecl): Bool {
        if (flatAllTypes < 0) { return false }
        let tyIdx = reader.U32Field(record.table, 26, 0u32)
        if (tyIdx == 0u32) { return false }
        let elem = Int64(tyIdx) - 1
        if (elem < 0 || elem >= reader.VectorLength(flatAllTypes)) { return false }
        let typeTable = reader.VectorOffsetElement(flatAllTypes, elem)
        return typeTable >= 0 && reader.U16Field(typeTable, 4, 0u16) == MF_TYPE_KIND_C_POINTER
    }

    // Loads FuncBody.body (fbs FuncBody field 2 / slot 8 = body expr index), gated by the current
    // selfhost shouldImportBody path. On import, the loaded Block is the un-wrapped funcBody.body
    // (LoadExpr<Block>, no dummy-RefExpr wrap), and every nested ReturnExpr's refFuncBody is set to
    // this funcBody (ExprLoader.cpp:500-509).
    func LoadFlatFuncBody(reader: CjoFlatBuffer, bodyTable: Int64, funcDecl: Option<FuncDecl>,
        isInline: Bool, isConst: Bool): FuncBody {
        let body = FuncBody()
        let always = reader.U8Field(bodyTable, 10, 0u8) != 0u8
        let shouldImportBody = importSrcCode && (always || isInline || isConst)
        LoadFlatFuncParamLists(reader, bodyTable, body, shouldImportBody)
        body.captureKind = FlatCaptureKind(reader.U8Field(bodyTable, 12, 0u8))
        if (let Some(fd) <- funcDecl) {
            body.funcDecl = Some(fd)
        }
        LoadFlatFuncBodyContent(reader, bodyTable, shouldImportBody, body)
        body.EnableAttr(Attribute.IMPORTED)
        return body
    }

    private func LoadFlatFuncBodyContent(reader: CjoFlatBuffer, bodyTable: Int64, shouldImportBody: Bool,
        body: FuncBody): Unit {
        // FuncBody field 2 (slot 8) = body expr index.
        let bodyIndex = reader.U32Field(bodyTable, 8, 0u32)
        body.hasSerializedBody = bodyIndex != 0u32
        if (!shouldImportBody || !body.hasSerializedBody) { return }
        let prevForced = ownerForcedBodyImport
        let prevInDesugar = inParamDesugarLoad
        ownerForcedBodyImport = false
        inParamDesugarLoad = false
        loadingExprBodyDepth++
        try {
            if (let Some(loaded) <- LoadFlatExprRaw(reader, bodyIndex)) {
                if (let Some(block) <- (loaded as Block)) {
                    body.body = Some(block)
                    let setRefFuncBody = { node: Node =>
                        if (node.astKind == ASTKind.FUNC_BODY) {
                            return VisitAction.SKIP_CHILDREN
                        }
                        if (let Some(re) <- (node as ReturnExpr)) {
                            re.refFuncBody = Some(body)
                        }
                        return VisitAction.WALK_CHILDREN
                    }
                    Walker(block, visitPre: setRefFuncBody).Walk()
                }
            }
        } finally {
            loadingExprBodyDepth--
            ownerForcedBodyImport = prevForced
            inParamDesugarLoad = prevInDesugar
        }
    }

    private func LoadFlatFuncParamLists(reader: CjoFlatBuffer, bodyTable: Int64, body: FuncBody,
        ownerShouldImportBody: Bool): Unit {
        let lists = reader.VectorField(bodyTable, 4)
        if (lists < 0) {
            return
        }
        var idx: Int64 = 0
        let count = reader.VectorLength(lists)
        while (idx < count) {
            body.paramLists.add(LoadFlatFuncParamList(reader, reader.VectorOffsetElement(lists, idx),
                ownerShouldImportBody))
            idx++
        }
    }

    private func LoadFlatFuncParamList(reader: CjoFlatBuffer, listTable: Int64,
        ownerShouldImportBody: Bool): FuncParamList {
        let list = FuncParamList()
        let receiverIndex = reader.U32Field(listTable, 8, 0u32)
        if (receiverIndex != 0u32) {
            let record = GetFormatDeclByIndexImpl(receiverIndex).getOrThrow()
            if (record.kind != 14u16) { throw IllegalStateException("invalid CJO receiver declaration") }
            list.thisParam = EnsureFlatDecl(record).getOrThrow() as ThisParam
            if (list.thisParam.getOrThrow().resolvedMode == ASTMode.NOT) {
                throw IllegalStateException("missing CJO receiver mode")
            }
        }
        let params = reader.VectorField(listTable, 4)
        let desugars = reader.VectorField(listTable, 6)
        if (params < 0) {
            return list
        }
        var idx: Int64 = 0
        let count = reader.VectorLength(params)
        while (idx < count) {
            let paramIndex = reader.VectorU32(params, idx)
            if (let Some(paramRecord) <- GetFormatDeclByIndexImpl(paramIndex)) {
                if (let Some(paramDecl) <- EnsureFlatDecl(paramRecord)) {
                    if (let Some(param) <- (paramDecl as FuncParam)) {
                        if (desugars >= 0 && idx < reader.VectorLength(desugars)) {
                            let desugarIndex = reader.VectorU32(desugars, idx)
                            if (desugarIndex != 0u32) {
                                if (let Some(desugarRecord) <- GetFormatDeclByIndexImpl(desugarIndex)) {
                                    let prevForced = ownerForcedBodyImport
                                    let prevInDesugar = inParamDesugarLoad
                                    ownerForcedBodyImport = ownerShouldImportBody
                                    inParamDesugarLoad = true
                                    try {
                                        if (let Some(desugarDecl) <- EnsureFlatDecl(desugarRecord)) {
                                            if (let Some(desugarFunc) <- (desugarDecl as FuncDecl)) {
                                                param.desugarDecl = Some(desugarFunc)
                                            }
                                        }
                                    } finally {
                                        ownerForcedBodyImport = prevForced
                                        inParamDesugarLoad = prevInDesugar
                                    }
                                }
                            }
                        }
                        list.params.add(param)
                    }
                }
            }
            idx++
        }
        return list
    }

    private func LoadFlatVarInfo(reader: CjoFlatBuffer, record: CjoFlatDecl, varDecl: VarDecl): Unit {
        let infoTable = reader.OffsetField(record.table, 38)
        if (infoTable < 0) {
            return
        }
        varDecl.isVar = reader.U8Field(infoTable, 4, 0u8) != 0u8
        varDecl.isConst = reader.U8Field(infoTable, 6, 0u8) != 0u8
        varDecl.isMemberParam = reader.U8Field(infoTable, 8, 0u8) != 0u8
        if (reader.U8Field(infoTable, 16, 0u8) != 0u8) {
            varDecl.modifiers.add(Modifier(TokenKind.DEMODE, varDecl.begin))
        }
        // VarInfo field 3 (vtable slot 10) = initializer expr index. Mirrors ASTLoader.cpp:719-720.
        let initIndex = reader.U32Field(infoTable, 10, 0u32)
        if ((importSrcCode && !varDecl.TestAttr(Attribute.COMMON)) || deserializingCommon) {
            let prevForced = ownerForcedBodyImport
            let prevInDesugar = inParamDesugarLoad
            ownerForcedBodyImport = false
            inParamDesugarLoad = false
            loadingExprBodyDepth++
            try {
                if (let Some(initializer) <- LoadFlatExpr(reader, initIndex)) {
                    varDecl.initializer = Some(initializer)
                }
            } finally {
                loadingExprBodyDepth--
                ownerForcedBodyImport = prevForced
                inParamDesugarLoad = prevInDesugar
            }
        }
        if (varDecl.initializer.isSome() && IsGlobalOrMember(varDecl)) {
            importNonGenericSrcFuncDecls.add(varDecl)
            varDecl.EnableAttr(Attribute.SRC_IMPORTED)
        }
        if (IsGlobalOrMember(varDecl)) {
            AddDeclToImportedPackage(varDecl)
        }
    }

    private func LoadFlatParamInfo(reader: CjoFlatBuffer, record: CjoFlatDecl, param: FuncParam): Unit {
        let infoTable = reader.OffsetField(record.table, 38)
        if (infoTable < 0) {
            return
        }
        param.isNamedParam = reader.U8Field(infoTable, 4, 0u8) != 0u8
        param.isMemberParam = reader.U8Field(infoTable, 6, 0u8) != 0u8
        param.assignment = LoadFlatExpr(reader, reader.U32Field(infoTable, 8, 0u32))
    }

    private func LoadFlatPropInfo(reader: CjoFlatBuffer, record: CjoFlatDecl, propDecl: PropDecl): Unit {
        let infoTable = reader.OffsetField(record.table, 38)
        if (infoTable < 0) {
            return
        }
        propDecl.isConst = reader.U8Field(infoTable, 4, 0u8) != 0u8
        propDecl.isVar = reader.U8Field(infoTable, 6, 0u8) != 0u8
        let prevForced = ownerForcedBodyImport
        let prevInDesugar = inParamDesugarLoad
        ownerForcedBodyImport = propDecl.isConst
        inParamDesugarLoad = false
        try {
            LoadFlatPropAccessors(reader, propDecl, reader.VectorField(infoTable, 8), true)
            LoadFlatPropAccessors(reader, propDecl, reader.VectorField(infoTable, 10), false)
        } finally {
            ownerForcedBodyImport = prevForced
            inParamDesugarLoad = prevInDesugar
        }
    }

    private func LoadFlatPropAccessors(reader: CjoFlatBuffer, propDecl: PropDecl, accessors: Int64,
        isSetter: Bool): Unit {
        if (accessors < 0) {
            return
        }
        var idx: Int64 = 0
        let count = reader.VectorLength(accessors)
        while (idx < count) {
            let accessorIndex = reader.VectorU32(accessors, idx)
            if (let Some(accessorRecord) <- GetFormatDeclByIndexImpl(accessorIndex)) {
                if (let Some(accessorDecl) <- EnsureFlatDecl(accessorRecord)) {
                    if (let Some(funcDecl) <- (accessorDecl as FuncDecl)) {
                        funcDecl.propDecl = Some(propDecl)
                        funcDecl.outerDecl = propDecl.outerDecl
                        if (isSetter) {
                            funcDecl.isSetter = true
                            propDecl.setters.add(funcDecl)
                        } else {
                            funcDecl.isGetter = true
                            propDecl.getters.add(funcDecl)
                        }
                    }
                }
            }
            idx++
        }
    }

    private func LoadFlatEnumInfo(reader: CjoFlatBuffer, record: CjoFlatDecl, enumDecl: EnumDecl): Unit {
        let infoTable = reader.OffsetField(record.table, 38)
        if (infoTable < 0) {
            return
        }
        enumDecl.hasArguments = reader.U8Field(infoTable, 10, 0u8) != 0u8
        enumDecl.hasEllipsis = reader.U8Field(infoTable, 12, 0u8) != 0u8
    }

    // C++: Modules/ASTSerialization/ASTLoader.cpp:867-879.
    private func LoadAnnoTargets(reader: CjoFlatBuffer, infoTable: Int64, annotation: Annotation): Unit {
        let anno1 = reader.U8Field(infoTable, 12, 0u8)
        if (anno1 == 0xffu8) {
            annotation.target = 0xffffu16
            return
        }
        let anno2 = reader.U8Field(infoTable, 16, 0u8)
        annotation.target = (UInt16(anno2) << 7) | UInt16(anno1)
    }

    // C++: Modules/ASTSerialization/ASTLoader.cpp:881-910.
    private func LoadInheritableDeclAdvancedInfo(reader: CjoFlatBuffer, record: CjoFlatDecl,
        parent: InheritableDecl): Unit {
        let infoTable = reader.OffsetField(record.table, 38)
        CJC_ASSERT(infoTable >= 0)
        if (parent.TestAttr(Attribute.IS_ANNOTATION)) {
            let anno1 = reader.U8Field(infoTable, 12, 0u8)
            let anno2 = reader.U8Field(infoTable, 16, 0u8)
            if (anno1 != 0u8 || anno2 != 0u8) {
                var existing: Option<Annotation> = None
                for (anno in parent.annotations) {
                    if (anno.kind == AstAnnotationKind.ANNOTATION) {
                        existing = Some(anno)
                        break
                    }
                }
                let annotation = if (let Some(found) <- existing) {
                    found
                } else {
                    let created = Annotation()
                    created.kind = AstAnnotationKind.ANNOTATION
                    parent.annotations.add(created)
                    created
                }
                LoadAnnoTargets(reader, infoTable, annotation)
                annotation.runtimeVisible = reader.U8Field(infoTable, 14, 0u8) != 0u8
            }
        }
        let body = reader.VectorField(infoTable, 6)
        CJC_ASSERT(body >= 0)
        let prevCPointerExtend = inCPointerExtend
        inCPointerExtend = packageName == CORE_PACKAGE_NAME && record.kind == 10u16 &&
            IsFlatCPointerExtend(reader, record)
        try {
            var idx: Int64 = 0
            let count = reader.VectorLength(body)
            while (idx < count) {
                let memberIndex = reader.VectorU32(body, idx)
                let memberRecord = GetFormatDeclByIndexImpl(memberIndex).getOrThrow()
                let member = EnsureFlatDecl(memberRecord).getOrThrow()
                AddFlatMember(parent, member)
                idx++
            }
        } finally {
            inCPointerExtend = prevCPointerExtend
        }
    }

    private func AddFlatMember(parent: InheritableDecl, member: Decl): Unit {
        SetFlatOuterDeclForMember(member, parent)
        if (let Some(enumDecl) <- (parent as EnumDecl)) {
            if (member.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                enumDecl.constructors.add(member)
            } else {
                enumDecl.members.add(member)
            }
            return
        }
        AddMember(parent, member)
    }

    private func SetFlatOuterDeclForMember(member: Decl, parent: Decl): Unit {
        member.outerDecl = Some(parent)
        member.scopeLevel = 2u32
        if (let Some(propDecl) <- (member as PropDecl)) {
            for (getter in propDecl.getters) {
                getter.propDecl = Some(propDecl)
                getter.outerDecl = Some(parent)
                getter.scopeLevel = member.scopeLevel
                getter.isGetter = true
                SetFlatFuncParentReference(getter, parent)
            }
            for (setter in propDecl.setters) {
                setter.propDecl = Some(propDecl)
                setter.outerDecl = Some(parent)
                setter.scopeLevel = member.scopeLevel
                setter.isSetter = true
                SetFlatFuncParentReference(setter, parent)
            }
        } else if (let Some(funcDecl) <- (member as FuncDecl)) {
            SetFlatFuncParentReference(funcDecl, parent)
            if (let Some(body) <- funcDecl.funcBody) {
                if (!body.paramLists.isEmpty()) {
                    for (param in body.paramLists[0].params) {
                        if (let Some(desugar) <- param.desugarDecl) {
                            desugar.ownerFunc = Some(funcDecl)
                            desugar.outerDecl = Some(parent)
                            SetFlatFuncParentReference(desugar, parent)
                        }
                    }
                }
            }
        }
    }

    private func SetFlatFuncParentReference(funcDecl: FuncDecl, parent: Decl): Unit {
        if (let None <- funcDecl.funcBody) {
            return
        }
        let body = funcDecl.funcBody.getOrThrow()
        var parentDecl = parent
        if (let Some(extendDecl) <- (parent as ExtendDecl)) {
            if (let Some(extendedDecl) <- Ty.GetDeclPtrOfTy(extendDecl.GetTy())) {
                parentDecl = extendedDecl
            }
        }
        if (parentDecl.IsClassLikeDecl()) {
            if (let Some(classLike) <- (parentDecl as ClassLikeDecl)) {
                body.parentClassLike = Some(classLike)
            }
        } else if (let Some(structDecl) <- (parentDecl as StructDecl)) {
            body.parentStruct = Some(structDecl)
        } else if (let Some(enumDecl) <- (parentDecl as EnumDecl)) {
            body.parentEnum = Some(enumDecl)
        }
    }

    func LoadFlatLocalDeclFromFullId(reader: CjoFlatBuffer, fullIdTable: Int64): Option<Decl> {
        if (fullIdTable < 0) {
            return None
        }
        let pkgId = reader.I32Field(fullIdTable, 4, 0)
        let index = reader.U32Field(fullIdTable, 8, 0u32)
        if (pkgId != -2 || index == 0u32) {
            return None
        }
        if (let Some(loaded) <- allLoadedDecls.get(index)) {
            return Some(loaded)
        }
        if (let Some(record) <- GetFormatDeclByIndexImpl(index)) {
            return EnsureFlatDecl(record)
        }
        return None
    }

    // Every imported reference names its package by import slot; decode each slot's UTF-8 once
    // per flat buffer instead of once per reference. Reset wherever `flatImports` is reassigned.
    func FlatImportName(reader: CjoFlatBuffer, importIdx: Int64): String {
        let count = reader.VectorLength(flatImports)
        if (flatImportNames.size != count) {
            flatImportNames = Array<Option<String>>(count, repeat: None)
        }
        if (let Some(cached) <- flatImportNames[importIdx]) {
            return cached
        }
        let name = reader.StringAt(reader.VectorOffsetElement(flatImports, importIdx))
        flatImportNames[importIdx] = Some(name)
        return name
    }

    // A package's export map is created once and afterwards only gains or loses entries, so an
    // imported reference reuses the map found for its import slot instead of hashing the package
    // name again. A missing map is not remembered; reset together with `flatImportNames`.
    func FlatImportExportMap(reader: CjoFlatBuffer, importIdx: Int64,
        packageName: String): Option<HashMap<String, Decl>> {
        let count = reader.VectorLength(flatImports)
        let epoch = CJO_EXPORT_EPOCH.load()
        if (flatImportExportMaps.size != count || flatImportExportMapsEpoch != epoch) {
            flatImportExportMaps = Array<Option<HashMap<String, Decl>>>(count, repeat: None)
            flatImportExportMapsEpoch = epoch
        }
        let cached = flatImportExportMaps[importIdx]
        if (cached.isSome()) {
            return cached
        }
        let found = exportIdDeclMaps.get(packageName)
        flatImportExportMaps[importIdx] = found
        return found
    }

    func ReservePeerExport(name: String, exportId: String): Option<Decl> {
        let loader = findPeer(name) ?? return None
        if (loader.decodeFailed) { throw IllegalStateException("failed CJO dependency '${name}'") }
        if (!loader.selective) { return None }
        let index = loader.packageIndex ?? return None
        var wire = index.LookupByExportId(exportId)
        if (wire == 0) {
            // The writer uses the identifier for a declaration without an explicit export ID.
            for (candidate in index.LookupByName(exportId)) {
                if (index.Row(index.SlotForWire(candidate)).exportIdLen == 0) { wire = candidate; break }
            }
        }
        if (wire == 0) { return None }
        loader.ReserveDecls(ArrayList<UInt32>([wire]))
        return loader.allLoadedDecls.get(wire)
    }

    func FlatPrimitiveTypeKind(kind: UInt16): Option<TypeKind> {
        if (kind == 1u16) { return Some(TypeKind.TYPE_UNIT) }
        if (kind == 2u16) { return Some(TypeKind.TYPE_INT8) }
        if (kind == 3u16) { return Some(TypeKind.TYPE_INT16) }
        if (kind == 4u16) { return Some(TypeKind.TYPE_INT32) }
        if (kind == 5u16) { return Some(TypeKind.TYPE_INT64) }
        if (kind == 6u16) { return Some(TypeKind.TYPE_INT_NATIVE) }
        if (kind == 7u16) { return Some(TypeKind.TYPE_UINT8) }
        if (kind == 8u16) { return Some(TypeKind.TYPE_UINT16) }
        if (kind == 9u16) { return Some(TypeKind.TYPE_UINT32) }
        if (kind == 10u16) { return Some(TypeKind.TYPE_UINT64) }
        if (kind == 11u16) { return Some(TypeKind.TYPE_UINT_NATIVE) }
        if (kind == 12u16) { return Some(TypeKind.TYPE_FLOAT16) }
        if (kind == 13u16) { return Some(TypeKind.TYPE_FLOAT32) }
        if (kind == 14u16) { return Some(TypeKind.TYPE_FLOAT64) }
        if (kind == 15u16) { return Some(TypeKind.TYPE_RUNE) }
        if (kind == 16u16) { return Some(TypeKind.TYPE_NOTHING) }
        if (kind == 17u16) { return Some(TypeKind.TYPE_BOOLEAN) }
        return None
    }

    private func ShouldAddFlatDeclToImportedPackage(kind: UInt16): Bool {
        return kind == 1u16 || kind == 2u16 || kind == 3u16 || kind == 8u16 || kind == 9u16 ||
            kind == 10u16 || kind == 11u16 || kind == 13u16
    }

    func AddDeclToImportedPackage(decl: Decl): Unit {
        if (decl.astKind == ASTKind.EXTEND_DECL) {
            return
        }
        let exportIdDeclMap = GetCurrentExportIdDeclMap()
        let key = if (decl.exportId.isEmpty()) { decl.identifier.Val() } else { decl.exportId }
        if (let None <- exportIdDeclMap.get(key)) {
            if (isLoadCache) { pendingCacheExports.add(key) }
            exportIdDeclMap[key] = decl
            return
        }
        if (decl.exportId.isEmpty()) { return }
        let existingDecl = exportIdDeclMap.get(key).getOrThrow()
        var reportError = existingDecl != decl && importSrcCode
        reportError = reportError && !isChirNow
        if (decl.TestAttr(Attribute.FROM_COMMON_PART)) {
            reportError = false
            if (DeclaredInDifferentFiles(decl, existingDecl)) {
                return
            }
            decl.EnableAttr(Attribute.ALREADY_LOADED)
        }
        if (reportError) {
            throw IllegalStateException("Found same exportID when import a package.")
        }
    }

    func GetCurrentExportIdDeclMap(): HashMap<String, Decl> {
        if (let Some(existingMap) <- exportIdDeclMaps.get(packageName)) {
            return existingMap
        }
        let createdMap = HashMap<String, Decl>()
        exportIdDeclMaps[packageName] = createdMap
        return createdMap
    }

    private func DeclaredInDifferentFiles(left: Decl, right: Decl): Bool {
        if (let Some(leftFile) <- left.curFile) {
            if (let Some(rightFile) <- right.curFile) {
                return leftFile != rightFile
            }
        }
        return false
    }

    private func AddMember(parent: Decl, member: Decl, prepend!: Bool = false): Unit {
        if (let Some(structDecl) <- (parent as StructDecl)) {
            if (let Some(body) <- structDecl.body) { AddDeclToMembers(body.decls, member, prepend: prepend) }
        } else if (let Some(classDecl) <- (parent as ClassDecl)) {
            if (let Some(body2) <- classDecl.body) { AddDeclToMembers(body2.decls, member, prepend: prepend) }
        } else if (let Some(interfaceDecl) <- (parent as InterfaceDecl)) {
            if (let Some(body3) <- interfaceDecl.body) { AddDeclToMembers(body3.decls, member, prepend: prepend) }
        } else if (let Some(enumDecl) <- (parent as EnumDecl)) {
            enumDecl.members.add(member)
        } else if (let Some(extendDecl) <- (parent as ExtendDecl)) {
            extendDecl.members.add(member)
        }
    }

    private func AddDeclToMembers(members: ArrayList<Decl>, member: Decl, prepend!: Bool): Unit {
        if (!prepend) {
            members.add(member)
            return
        }
        let existing = ArrayList<Decl>()
        for (decl in members) {
            existing.add(decl)
        }
        members.clear()
        members.add(member)
        for (decl in existing) {
            members.add(decl)
        }
    }


    private func RootPackageName(fullPackageName: String): String {
        var idx: Int64 = 0
        while (idx < fullPackageName.size) {
            if (fullPackageName[idx] == UInt8(46)) {
                return fullPackageName[0..idx]
            }
            idx++
        }
        return fullPackageName
    }
}
