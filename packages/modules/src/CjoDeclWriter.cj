package cjcj::modules

import cjcj::ast.*
import cjcj::flatbuffers.FlatBufferOffset
import cjcj::utils.{CORE_PACKAGE_NAME, FileUtil, STATIC_INIT_FUNC}
import cjcj::mangle.ASTMangler
import cjcj::ast.AnnotationKind as AstAnnotationKind
import std.collection.*
import std.convert.*
import std.sort.sort

extend ASTWriter {
    func SaveDecl(decl: Decl, index: UInt32, isTopLevel: Bool): Unit {
        // File ID zero is shared by synthetic declarations, even across files.
        let enclosing = syntheticFileIndex
        try {
            if (decl.begin.fileID == 0u64 && decl.curFile.isSome()) {
                syntheticFileIndex = Some(DeclFileIndex(decl))
            } else if (decl.begin.fileID != 0u64) {
                syntheticFileIndex = None
            }
            SaveDeclBody(decl, index, isTopLevel)
        } finally {
            syntheticFileIndex = enclosing
        }
    }

    private func DeclFileIndex(decl: Decl): (UInt32, UInt32) {
        let file = decl.curFile.getOrThrow()
        let pkg = file.curPackage.getOrThrow()
        let fileIndex = GetFileIndexInPkg(file, pkg)
        return (SavePackageName(pkg.fullPackageName) + 1u32, fileIndex)
    }

    private func jsonQuotePath(raw: String): Array<UInt8> {
        let out = ArrayList<UInt8>()
        out.add(b'"')
        for (b in raw.toArray()) {
            match (b) {
                case b'"' => out.add(all: [b'\\', b'"'])
                case b'\\' => out.add(all: [b'\\', b'\\'])
                case b'\n' => out.add(all: [b'\\', b'n'])
                case b'\r' => out.add(all: [b'\\', b'r'])
                case b'\t' => out.add(all: [b'\\', b't'])
                case _ =>
                    if (b < 32) {
                        let hex = "0123456789abcdef"
                        out.add(all: [b'\\', b'u', b'0', b'0', hex[Int64(b) / 16], hex[Int64(b) % 16]])
                    } else {
                        out.add(b)
                    }
            }
        }
        out.add(b'"')
        return out.toArray()
    }

    private func decodeJsonStringSlice(bytes: Array<UInt8>, start: Int64): (String, Int64) {
        let out = ArrayList<UInt8>()
        var i = start + 1
        while (i < bytes.size) {
            let b = bytes[i]
            if (b == b'"') { return (String.fromUtf8(out.toArray()), i + 1) }
            if (b == b'\\' && i + 1 < bytes.size) {
                i++
                match (bytes[i]) {
                    case b'"' => out.add(b'"')
                    case b'\\' => out.add(b'\\')
                    case b'/' => out.add(b'/')
                    case b'n' => out.add(b'\n')
                    case b'r' => out.add(b'\r')
                    case b't' => out.add(b'\t')
                    case b'u' =>
                        // PluginQuote emits all control characters as four hex digits.
                        if (i + 4 < bytes.size) {
                            let digits = String.fromUtf8(bytes[i + 1..i + 5])
                            if (let Some(code) <- UInt32.tryParse(digits, radix: 16)) {
                                if (code < 0xd800 || code > 0xdfff) {
                                    out.add(all: Rune(code).toString().toArray())
                                    i += 5
                                    continue
                                }
                            }
                        }
                        out.add(all: [b'\\', b'u'])
                    case other => out.add(other)
                }
            } else {
                out.add(b)
            }
            i++
        }
        return (String.fromUtf8(out.toArray()), bytes.size)
    }

    // Apply the same file-path policy as CjoWriter.SaveFileInfo to preserved
    // plugin span metadata so .cjo bytes do not embed checkout-specific paths.
    private func normalizePluginSpanPaths(json: String, pkgName: String): String {
        let bytes = json.toArray()
        let out = ArrayList<UInt8>(bytes.size)
        var i = 0
        let keyBytes = "\"file\":\"".toArray()
        let prefixBytes = "\"file\":".toArray()
        while (i < bytes.size) {
            if (i + keyBytes.size <= bytes.size) {
                var matched = true
                for (j in 0..keyBytes.size) {
                    if (bytes[i + j] != keyBytes[j]) { matched = false; break }
                }
                if (matched) {
                    out.add(all: prefixBytes)
                    let (rawPath, nextIdx) = decodeJsonStringSlice(bytes, i + keyBytes.size - 1)
                    let normalized = if (rawPath.isEmpty()) {
                        ""
                    } else {
                        FileUtil.JoinPath(pkgName, FileUtil.GetFileName(rawPath))
                    }
                    out.add(all: jsonQuotePath(normalized))
                    i = nextIdx
                    continue
                }
            }
            out.add(bytes[i])
            i++
        }
        return String.fromUtf8(out.toArray())
    }

    private func SavePluginMeta(decl: Decl): FlatBufferOffset {
        let meta = decl.pluginMeta ?? return 0u32
        let keys = ArrayList<String>(meta.keys())
        sort(keys)
        let pkgName = if (decl.fullPackageName.isEmpty()) { currentPackageName } else { decl.fullPackageName }
        let entries = ArrayList<FlatBufferOffset>()
        for (key in keys) {
            let k = builder.CreateSharedString(key)
            let rawVal = meta[key]
            let val = if (!saveFileWithAbsPath && !serializingCommon &&
                (key == "cjcj.span" || key == "cjcj.annotations")) {
                normalizePluginSpanPaths(rawVal, pkgName)
            } else {
                rawVal
            }
            let v = builder.CreateSharedString(val)
            builder.StartTable(2)
            builder.AddOffset(1, v)
            builder.AddOffset(0, k)
            entries.add(builder.EndTable())
        }
        return builder.CreateVectorOffsets(entries)
    }

    private func SaveDeclBody(decl: Decl, index: UInt32, isTopLevel: Bool): Unit {
        preSavedDecls.remove(decl)
        let fullPkgName = builder.CreateSharedString(if (decl.fullPackageName.isEmpty()) { currentPackageName } else {
            decl.fullPackageName
        })
        let identifier = builder.CreateSharedString(decl.identifier.Val())
        let mangledName = builder.CreateSharedString(SerializedMangledName(decl))
        let exportId = builder.CreateSharedString(decl.exportId)
        let rawMangleName = if (!exportForIncr && decl.TestAttr(Attribute.DEFAULT) && decl.rawMangleName.isEmpty()) {
            ASTMangler(decl.fullPackageName).Mangle(decl)
        } else {
            decl.rawMangleName
        }
        let rawMangle = builder.CreateString(rawMangleName)
        // Generic parameters and annotation arguments can share the owner's file ID
        // without having a curFile of their own (ASTWriter.cpp:1683-1713).
        if (decl.begin.fileID != 0u64 && !fileIdToIndex.contains(decl.begin.fileID)) {
            fileIdToIndex[decl.begin.fileID] = DeclFileIndex(decl)
        }
        let generic = SaveGeneric(decl)
        let genericDecl = if (ShouldEmitGenericDecl(decl)) { SaveGenericDeclIndex(decl) } else { 0u32 }
        let attrs = decl.GetAttrs().Clone()
        if (serializingCommon) {
            attrs.SetAttr(Attribute.FROM_COMMON_PART, true)
        }
        if (decl.TestAttr(Attribute.GENERIC_INSTANTIATED) && decl.TestAttr(Attribute.GENERIC)) {
            attrs.SetAttr(Attribute.UNREACHABLE, true)
        }
        if (decl.TestAttr(Attribute.SPECIFIC)) {
            attrs.SetAttr(Attribute.SPECIFIC, false)
            attrs.SetAttr(Attribute.COMMON, true)
            attrs.SetAttr(Attribute.COMMON_WITH_DEFAULT, true)
        }
        if (let Some(varDecl) <- (decl as VarDecl)) {
            if (let Some(outer) <- varDecl.outerDecl) {
                if (outer.TestAttr(Attribute.COMMON)) {
                    attrs.SetAttr(Attribute.INITIALIZED, varDecl.initializer.isSome())
                    if (varDecl.TestAttr(Attribute.STATIC) && varDecl.TestAttr(Attribute.INITIALIZED)) {
                        attrs.SetAttr(Attribute.INITIALIZED, true)
                    }
                }
            }
            if (varDecl.TestAttr(Attribute.SPECIFIC)) {
                attrs.SetAttr(Attribute.SPECIFIC, false)
            }
        }
        attrs.SetAttr(Attribute.ARKTS, false)
        let attributes = builder.CreateVectorU64(SaveAttributes(attrs))
        let annotations = SaveAnnotations(decl)
        let typeIndex = if (attrs.TestAttr(Attribute.UNREACHABLE)) {
            INVALID_FORMAT_INDEX
        } else {
            SaveDeclType(decl)
        }
        let info = SaveDeclInfo(decl)
        let begin = PositionBytes(decl.begin)
        let end = PositionBytes(decl.end)
        let identifierPos = PositionBytes(decl.GetIdentifierPos())
        let hash = DeclHashBytes(decl, isTopLevel)
        let declKind = DeclKindToFlat(decl)
        let infoType = DeclInfoTypeToFlat(decl)
        let dependencies = if (serializingCommon) {
            let visited = HashSet<Decl>()
            builder.CreateVectorOffsets(CollectInitializationDependencies(decl, visited))
        } else {
            0u32
        }

        let offset = CreateDecl(builder, declKind, isTopLevel, fullPkgName, genericDecl, generic, begin, end,
            identifier, identifierPos, attributes, annotations, typeIndex, mangledName, exportId, rawMangle,
            hash, infoType, info, dependencies, tyMode: OptionalMode(decl.resolvedMode),
            isRawIdentifier: decl.identifier.IsRaw(), pluginMeta: SavePluginMeta(decl))
        allDecls[Int64(index) - 1] = offset
    }

    private func SaveDeclType(decl: Decl): UInt32 {
        if (let Some(aliasTy) <- typeManager.ObtainsAliasType(Some(decl))) {
            return SaveType(aliasTy)
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (let Some(ty) <- FuncDeclTypeForSerialization(funcDecl)) {
                return SaveType(ty)
            }
        }
        if (let Some(param) <- (decl as FuncParam)) {
            if (let Some(typeNode) <- param.typeNode) {
                return SaveType(typeManager.ObtainsAliasType(Some(typeNode)) ?? TypeNodeTyForSerialization(typeNode))
            }
        }
        if (let Some(varDecl) <- (decl as VarDeclAbstract)) {
            if (let Some(typeNode2) <- varDecl.typeNode) {
                return SaveType(typeManager.ObtainsAliasType(Some(typeNode2)) ?? TypeNodeTyForSerialization(typeNode2))
            }
        }
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                return SaveType(typeManager.ObtainsAliasType(Some(extendedType)) ?? TypeNodeTyForSerialization(extendedType))
            }
        }
        if (let Some(ty) <- decl.GetTy()) {
            return SaveType(ty)
        }
        return 0u32
    }

    private func FuncDeclTypeForSerialization(funcDecl: FuncDecl): Option<Ty> {
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                let params = ArrayList<Ty>()
                for (param in body.paramLists[0].params) {
                    if (let Some(typeNode) <- param.typeNode) {
                        params.add(TypeNodeTyForSerialization(typeNode))
                    } else if (let Some(paramTy) <- param.GetTy()) {
                        params.add(paramTy)
                    } else {
                        return None
                    }
                }
                let retTy = if (let Some(retType) <- body.retType) {
                    TypeNodeTyForSerialization(retType)
                } else if (let Some(declTy) <- funcDecl.GetTy()) {
                    if (let Some(funcTy) <- (declTy as FuncTy)) {
                        funcTy.retTy
                    } else {
                        typeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
                    }
                } else {
                    typeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
                }
                let cfg = FuncTyConfig()
                cfg.ReadModes(body)
                if (let Some(declTy2) <- funcDecl.GetTy()) {
                    if (let Some(funcTy2) <- (declTy2 as FuncTy)) {
                        cfg.isC = funcTy2.isC
                        cfg.isClosureTy = funcTy2.isClosureTy
                        cfg.hasVariableLenArg = funcTy2.hasVariableLenArg
                        cfg.noCast = funcTy2.noCast
                    }
                }
                return Some(typeManager.GetFunctionTy(params.toArray(), retTy, cfg: cfg))
            }
        }
        return funcDecl.GetTy()
    }

    private func TypeNodeTyForSerialization(typeNode: Type): Ty {
        if (let Some(aliasTy) <- typeNode.aliasTy) {
            if (!Ty.IsInitialTy(Some(aliasTy))) {
                return aliasTy
            }
        }
        if (let Some(parenType) <- (typeNode as ParenType)) {
            if (let Some(innerType) <- parenType.innerType) {
                return TypeNodeTyForSerialization(innerType)
            }
        }
        if (let Some(funcType) <- (typeNode as FuncType)) {
            let params = ArrayList<Ty>()
            for (paramType in funcType.paramTypes) {
                params.add(TypeNodeTyForSerialization(paramType))
            }
            let retTy = if (let Some(retType) <- funcType.retType) {
                TypeNodeTyForSerialization(retType)
            } else {
                typeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
            }
            let cfg = FuncTyConfig()
            cfg.ReadModes(funcType)
            cfg.isC = funcType.isC
            if (let Some(typeTy) <- funcType.GetTy()) {
                if (let Some(funcTy) <- (typeTy as FuncTy)) {
                    cfg.isClosureTy = funcTy.isClosureTy
                    cfg.hasVariableLenArg = funcTy.hasVariableLenArg
                    cfg.noCast = funcTy.noCast
                }
            }
            return typeManager.GetFunctionTy(params.toArray(), retTy, cfg: cfg)
        }
        if (let Some(tupleType) <- (typeNode as TupleType)) {
            let elems = ArrayList<Ty>()
            for (fieldType in tupleType.fieldTypes) {
                elems.add(TypeNodeTyForSerialization(fieldType))
            }
            if (let Some(typeTy2) <- tupleType.GetTy()) {
                if (let Some(tupleTy) <- (typeTy2 as TupleTy)) {
                    return typeManager.GetTupleTy(elems.toArray(), isClosureTy: tupleTy.isClosureTy)
                }
            }
            return typeManager.GetTupleTy(elems.toArray(), isClosureTy: false)
        }
        if (let Some(varrayType) <- (typeNode as VArrayType)) {
            if (let Some(argType) <- varrayType.typeArgument) {
                if (let Some(typeTy3) <- varrayType.GetTy()) {
                    if (let Some(varrayTy) <- (typeTy3 as VArrayTy)) {
                        return typeManager.GetVArrayTy(TypeNodeTyForSerialization(argType), varrayTy.size)
                    }
                }
            }
        }
        if (let Some(ty) <- typeNode.GetTy()) {
            return ty
        }
        throw IllegalArgumentException("not yet serialized in faithful .cjo writer: type node without semantic type")
    }

    private func SaveDeclInfo(decl: Decl): FlatBufferOffset {
        if (decl is ThisParam) { return 0u32 }
        if (let Some(param) <- (decl as FuncParam)) {
            return SaveParamInfo(param)
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            return SaveFuncInfo(funcDecl)
        }
        if (let Some(propDecl) <- (decl as PropDecl)) {
            return SavePropInfo(propDecl)
        }
        if (let Some(varDecl) <- (decl as VarDecl)) {
            return SaveVarInfo(varDecl)
        }
        if (let Some(varWithPattern) <- (decl as VarWithPatternDecl)) {
            return SaveVarWithPatternInfo(varWithPattern)
        }
        if (let Some(classDecl) <- (decl as ClassDecl)) {
            return SaveClassInfo(classDecl)
        }
        if (let Some(interfaceDecl) <- (decl as InterfaceDecl)) {
            return SaveInterfaceInfo(interfaceDecl)
        }
        if (let Some(enumDecl) <- (decl as EnumDecl)) {
            return SaveEnumInfo(enumDecl)
        }
        if (let Some(structDecl) <- (decl as StructDecl)) {
            return SaveStructInfo(structDecl)
        }
        if (let Some(typeAliasDecl) <- (decl as TypeAliasDecl)) {
            return SaveTypeAliasInfo(typeAliasDecl)
        }
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            return SaveExtendInfo(extendDecl)
        }
        if (let Some(builtInDecl) <- (decl as BuiltInDecl)) {
            return SaveBuiltInInfo(builtInDecl)
        }
        if ((decl as GenericParamDecl).isSome()) {
            return 0u32
        }
        throw IllegalArgumentException("not yet serialized in faithful .cjo writer: " + ASTKindName(decl.astKind))
    }

    private func SaveFuncInfo(funcDecl: FuncDecl): FlatBufferOffset {
        let body = SaveFuncBody(funcDecl)
        let runtimeAnnoBits = FuncRuntimeAnnoBits(funcDecl)
        builder.StartTable(9)
        builder.AddU8(8, runtimeAnnoBits)
        builder.AddBool(7, HasLocalModifier(funcDecl, TokenKind.EXCLAVE))
        builder.AddBool(6, funcDecl.isFastNative)
        builder.AddBool(5, SaveInlineLabel(funcDecl))
        builder.AddBool(4, funcDecl.isConst)
        builder.AddU8(2, OperatorKindToFlat(funcDecl.op))
        builder.AddU8(1, OverflowPolicyToFlat(funcDecl.overflowStrategy))
        builder.AddOffset(0, body)
        return builder.EndTable()
    }

    private func FuncRuntimeAnnoBits(funcDecl: FuncDecl): UInt8 {
        var bits = 0u8
        if (funcDecl.HasAnno(AstAnnotationKind.NO_HEAP_ALLOC)) { bits |= 0x01u8 }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_WRITE_BARRIER)) { bits |= 0x02u8 }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_WRITE_BARRIER_REC)) { bits |= 0x04u8 }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_STACK_GROW)) { bits |= 0x08u8 }
        if (funcDecl.HasAnno(AstAnnotationKind.SYSTEM_STACK)) { bits |= 0x10u8 }
        if ((bits & 0x05u8) != 0x05u8 && IsPureValueStructDefaultInit(funcDecl, HashSet<FuncDecl>())) {
            bits |= 0x05u8
        }
        return bits
    }

    private func IsRefFreeValueTy(ty: Ty, visited: ArrayList<StructDecl>): Bool {
        if (ty.IsPrimitive() || ty.IsPointer() || ty.IsCFunc()) {
            return true
        }
        if (let Some(varr) <- (ty as VArrayTy)) {
            return varr.TypeArgCount() == 1 && IsRefFreeValueTy(varr.TypeArgAt(0), visited)
        }
        if (let Some(st) <- (ty as StructTy)) {
            if (st.HasGeneric()) { return false }
            let sd: StructDecl = match (st.decl) {
                case Some(d) => d
                case None => match (st.declPtr) {
                    case Some(d) => d
                    case None => return false
                }
            }
            if (visited.any({ prev => refEq(prev, sd) })) { return false }
            visited.add(sd)
            try {
                for (member in sd.GetMemberDecls()) {
                    if (let Some(vd) <- (member as VarDecl)) {
                        if (vd.TestAttr(Attribute.STATIC)) { continue }
                        let fieldTy = vd.GetTy() ?? return false
                        if (!IsRefFreeValueTy(fieldTy, visited)) { return false }
                    }
                }
                return true
            } finally {
                let _ = visited.remove(at: visited.size - 1)
            }
        }
        return false
    }

    private func IsPureConstScalarExpr(expr: Option<Expr>): Bool {
        let node = expr ?? return false
        let ty = node.GetTy() ?? return false
        if (!ty.IsPrimitive()) { return false }
        if (node is LitConstExpr) { return true }
        if (let Some(paren) <- (node as ParenExpr)) {
            return IsPureConstScalarExpr(paren.expr)
        }
        if (let Some(ref) <- (node as RefExpr)) {
            if (let Some(vd) <- (ref.ref.target.flatMap({ d => d as VarDecl }))) {
                return vd.isConst
            }
            return false
        }
        if (let Some(conv) <- (node as TypeConvExpr)) {
            return IsPureConstScalarExpr(conv.expr)
        }
        if (let Some(un) <- (node as UnaryExpr)) {
            return IsPureConstScalarExpr(un.expr)
        }
        if (let Some(bin) <- (node as BinaryExpr)) {
            return IsPureConstScalarExpr(bin.leftExpr) && IsPureConstScalarExpr(bin.rightExpr)
        }
        return false
    }

    private func IsPureValueStructDefaultInit(funcDecl: FuncDecl, active: HashSet<FuncDecl>): Bool {
        if (!funcDecl.TestAttr(Attribute.COMPILER_ADD) || !funcDecl.TestAttr(Attribute.CONSTRUCTOR) ||
            funcDecl.TestAttr(Attribute.STATIC)) {
            return false
        }
        let hasParams = funcDecl.funcBody.map({ b => b.paramLists.any({ pl => !pl.params.isEmpty() }) }) ?? true
        if (hasParams) { return false }
        let structDecl = (funcDecl.outerDecl.flatMap({ d => d as StructDecl })) ?? return false
        if (structDecl.TestAttr(Attribute.GENERIC) || !active.add(funcDecl)) { return false }
        try {
            for (member in structDecl.GetMemberDecls()) {
                if (let Some(vd) <- (member as VarDecl)) {
                    if (vd.TestAttr(Attribute.STATIC)) { continue }
                    let fieldTy = vd.GetTy() ?? return false
                    if (!IsRefFreeValueTy(fieldTy, ArrayList<StructDecl>())) { return false }
                    let initExpr = vd.initializer ?? return false
                    if (!IsPureValueStructFieldInitExpr(initExpr, active)) { return false }
                }
            }
            if (let Some(bodyBlock) <- funcDecl.funcBody.flatMap({ b => b.body })) {
                for (node in bodyBlock.body) {
                    if (let Some(assign) <- (node as AssignExpr)) {
                        if (!IsPureValueStructFieldInitExpr(assign.rightExpr, active)) { return false }
                    } else if (let Some(ret) <- (node as ReturnExpr)) {
                        if (let Some(expr) <- ret.expr && !IsPureValueStructFieldInitExpr(expr, active)) { return false }
                    } else if (let Some(expr) <- (node as Expr)) {
                        if (!IsPureValueStructFieldInitExpr(expr, active)) { return false }
                    } else {
                        return false
                    }
                }
            }
            return true
        } finally {
            active.remove(funcDecl)
        }
    }

    private func IsPureValueStructFieldInitExpr(expr: Option<Expr>, active: HashSet<FuncDecl>): Bool {
        let node = expr ?? return false
        return IsPureValueStructFieldInitExpr(node, active)
    }

    private func IsPureValueStructFieldInitExpr(expr: Expr, active: HashSet<FuncDecl>): Bool {
        let exprTy = expr.GetTy() ?? return false
        if (!IsRefFreeValueTy(exprTy, ArrayList<StructDecl>())) { return false }
        if (IsPureConstScalarExpr(Some(expr))) { return true }
        if (let Some(paren) <- (expr as ParenExpr)) {
            return IsPureValueStructFieldInitExpr(paren.expr, active)
        }
        if (let Some(arr) <- (expr as ArrayLit)) {
            for (child in arr.children) {
                if (!IsPureValueStructFieldInitExpr(child, active)) { return false }
            }
            return true
        }
        if (let Some(call) <- (expr as CallExpr)) {
            // Only builtin CPointer/VArray constructors desugar to PointerExpr/ArrayExpr. A call through a
            // function value also has no resolved function, but nothing is known about what it executes.
            if (call.args.isEmpty()) {
                if (let Some(target) <- call.resolvedFunction) {
                    if (target.HasAnno(AstAnnotationKind.NO_HEAP_ALLOC) &&
                        target.HasAnno(AstAnnotationKind.NO_WRITE_BARRIER_REC)) {
                        return true
                    }
                    return IsPureValueStructDefaultInit(target, active)
                }
                return call.desugarExpr.flatMap({ e => e as PointerExpr }).isSome()
            }
            if (call.args.size == 1 && call.desugarExpr.flatMap({ e => e as ArrayExpr }).isSome()) {
                return IsPureValueStructFieldInitExpr(call.args[0].expr, active)
            }
            return false
        }
        return false
    }

    private func SaveInlineLabel(funcDecl: FuncDecl): Bool {
        // Instantiated decl or decl inside instantiated decl should not export inline condition.
        return !IsInDeclWithAttribute(funcDecl, Attribute.GENERIC_INSTANTIATED) && funcDecl.isInline
    }

    func SaveFuncBody(funcDecl: FuncDecl): FlatBufferOffset {
        if (let None <- funcDecl.funcBody) {
            throw IllegalArgumentException("not yet serialized in faithful .cjo writer: function without body signature")
        }
        let body = funcDecl.funcBody.getOrThrow()
        return SaveFuncBody(body, Some(funcDecl))
    }

    func SaveFuncBody(body: FuncBody): FlatBufferOffset {
        return SaveFuncBody(body, body.funcDecl)
    }

    func SaveFuncBody(body: FuncBody, funcDecl: Option<FuncDecl>): FlatBufferOffset {
        if (let Some(fd) <- funcDecl) {
            if (fd.TestAttr(Attribute.GENERIC_INSTANTIATED) && fd.TestAttr(Attribute.GENERIC)) {
                let emptyParamLists = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>())
                builder.StartTable(5)
                builder.AddOffset(0, emptyParamLists)
                return builder.EndTable()
            }
        }
        let paramLists = ArrayList<FlatBufferOffset>()
        for (paramList in body.paramLists) {
            paramLists.add(SaveFuncParamList(funcDecl, paramList))
        }
        let paramListsVec = builder.CreateVectorOffsets(paramLists)
        let retType = SaveFuncReturnType(body)
        // Mirror ASTWriter.cpp:1383-1389 SaveFuncBody body gating. The whole body-expr
        // subtree is serialized before the FuncBody table is opened below.
        var bodyIdx = 0u32
        var captureKind = 0u8
        var always = false
        if (ShouldSaveFunctionBody(body, funcDecl)) {
            bodyIdx = SaveExpr(body.body.getOrThrow())
            captureKind = CaptureKindToFlat(body.captureKind)
            always = ShouldAlwaysLoadFunctionBody(body, funcDecl)
        }
        let retMode = OptionalMode(body.retType.map({ t => t.resolvedMode }) ?? ASTMode.NOT)
        builder.StartTable(6)
        builder.AddOffset(5, retMode)
        builder.AddU8(4, captureKind)
        builder.AddBool(3, always)
        builder.AddU32(2, bodyIdx)
        builder.AddU32(1, retType)
        builder.AddOffset(0, paramListsVec)
        return builder.EndTable()
    }

    func ShouldAlwaysLoadFunctionBody(body: FuncBody, funcDecl: Option<FuncDecl>): Bool {
        let _ = body
        let fd = funcDecl ?? return true
        if (IsGenericInCommonSerialization(fd)) { return true }
        var current: Option<FuncDecl> = Some(fd)
        while (let Some(fn) <- current) {
            if (NeedsAlwaysLoadedBody(fn)) { return true }
            if (let Some(owner) <- fn.ownerFunc) {
                current = Some(owner)
            } else if (fn.outerDecl.flatMap({ decl => decl as FuncDecl }).isSome()) {
                // Nested functions inside a serialized body are only materialized while
                // deserializing their enclosing block, so always materialize once reached.
                return true
            } else {
                current = None
            }
        }
        return false
    }

    private func NeedsAlwaysLoadedBody(fn: FuncDecl): Bool {
        if (fn.isConst || (fn.propDecl.map({ p => p.isConst }) ?? false)) { return true }
        if (fn.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL) && fn.isFrozen) { return true }
        if (IsCPointerFrozenMemberDecl(fn)) { return true }
        let ownerDecl = fn.ownerFunc ?? fn
        if (!IsInDeclWithAttribute(ownerDecl, Attribute.GENERIC_INSTANTIATED) &&
            IsDefaultImplementation(ownerDecl)) {
            return true
        }
        return IsGenericInCommonSerialization(fn)
    }

    private func IsCPointerFrozenMemberDecl(fn: FuncDecl): Bool {
        let pkgName = if (fn.fullPackageName.isEmpty()) { currentPackageName } else { fn.fullPackageName }
        if (pkgName != CORE_PACKAGE_NAME || !fn.isFrozen) { return false }
        if (let Some(ext) <- fn.outerDecl.flatMap({ d => d as ExtendDecl })) {
            if (let Some(ty) <- ext.extendedType.flatMap({ t => t.GetTy() })) {
                return ty.IsPointer()
            }
            if (let Some(ty) <- ext.GetTy()) {
                return ty.IsPointer()
            }
        }
        return false
    }

    private func BodyContainsInlineAsm(root: Node): Bool {
        let found = [false]
        let walker = Walker(root, visitPre: { cur: Node =>
            if (cur.astKind == ASTKind.INLINE_ASM_EXPR) {
                found[0] = true
                return VisitAction.STOP_NOW
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        return found[0]
    }

    func ShouldSaveFunctionBody(body: FuncBody, funcDecl: Option<FuncDecl>): Bool {
        if (!exportContent || !exportFuncBody || body.body.isNone() || !Ty.IsTyCorrect(body.GetTy())) {
            return false
        }
        if (BodyContainsInlineAsm(body.body.getOrThrow())) {
            return false
        }
        if (let Some(fd) <- funcDecl) {
            if (fd.TestAttr(Attribute.GENERIC_INSTANTIATED) && fd.TestAttr(Attribute.GENERIC)) { return false }
            return ExportFunctionBody(fd) || IsGenericInCommonSerialization(fd)
        }
        return true
    }

    private func ExportFunctionBody(fd: FuncDecl): Bool {
        // Nested functions and parameter initializers are executable parts of
        // their enclosing exported body, including helpers without annotations.
        var current: Option<FuncDecl> = fd
        while (let Some(fn) <- current) {
            if (CanBeSrcExported(fn)) { return true }
            current = fn.ownerFunc ?? fn.outerDecl.flatMap({ decl => decl as FuncDecl })
        }
        return false
    }

    func IsGenericInCommonSerialization(decl: Decl): Bool {
        var shouldSerialize = false
        if (serializingCommon) {
            if (let Some(outer) <- decl.outerDecl) {
                shouldSerialize = outer.TestAttr(Attribute.GENERIC)
            }
        }
        if (shouldSerialize) {
            if (let Some(fd) <- (decl as FuncDecl)) {
                if (fd.TestAttr(Attribute.STATIC) && fd.TestAttr(Attribute.CONSTRUCTOR) &&
                    fd.identifier.Val() == STATIC_INIT_FUNC) {
                    shouldSerialize = false
                }
            }
        }
        return shouldSerialize
    }

    private func SaveFuncParamList(funcDecl: Option<FuncDecl>, paramList: FuncParamList): FlatBufferOffset {
        let params = ArrayList<UInt32>()
        let desugars = ArrayList<UInt32>()
        for (param in paramList.params) {
            if (param.fullPackageName.isEmpty()) {
                param.fullPackageName = currentPackageName
                exportIdsPreparedFor = None
            }
            params.add(GetDeclIndex(param))
            if (let Some(desugar) <- param.desugarDecl) {
                if (desugar.fullPackageName.isEmpty()) {
                    desugar.fullPackageName = currentPackageName
                    exportIdsPreparedFor = None
                }
                desugars.add(GetDeclIndex(desugar))
            } else {
                desugars.add(0u32)
            }
        }
        let paramVec = builder.CreateVectorU32(params)
        let desugarVec = builder.CreateVectorU32(desugars)
        let receiver = SaveThisParam(funcDecl, paramList)
        builder.StartTable(3)
        builder.AddU32(2, receiver)
        builder.AddOffset(1, desugarVec)
        builder.AddOffset(0, paramVec)
        return builder.EndTable()
    }

    private func SaveThisParam(fd: Option<FuncDecl>, list: FuncParamList): UInt32 {
        if (let Some(tp) <- list.thisParam) { return GetDeclIndex(tp) }
        let modal = list.receiverModal ?? return 0u32;
        if (modal.local == ASTMode.NOT) { return 0u32 }
        let owner = fd.getOrThrow().outerDecl.getOrThrow()
        let data = if (let Some(ext) <- (owner as ExtendDecl)) {
            ext.extendedType.getOrThrow().GetTy().getOrThrow()
        } else { owner.GetTy().getOrThrow() }
        let tp = ThisParam()
        tp.identifier = SrcIdentifier("this", modal.atPos, modal.end, false)
        tp.begin = modal.atPos
        tp.end = modal.end
        tp.curFile = owner.curFile
        tp.resolvedMode = modal.local
        if ((let Some(ct) <- (data as ClassTy)) && (let Some(cd) <- ct.declPtr)) {
            tp.SetTy(typeManager.GetClassThisTy(cd, data.typeArgs.toArray()))
        } else { tp.SetTy(data) }
        return GetDeclIndex(tp)
    }

    private func SaveFuncReturnType(body: FuncBody): UInt32 {
        if (let Some(retType) <- body.retType) {
            return SaveType(typeManager.ObtainsAliasType(Some(retType)) ?? TypeNodeTyForSerialization(retType))
        }
        return 0u32
    }

    private func SavePropInfo(propDecl: PropDecl): FlatBufferOffset {
        let setters = ArrayList<UInt32>()
        if (!compileCjd) {
            for (setter in propDecl.setters) {
                setters.add(GetDeclIndex(setter))
            }
        }
        let getters = ArrayList<UInt32>()
        if (!compileCjd) {
            for (getter in propDecl.getters) {
                getters.add(GetDeclIndex(getter))
            }
        }
        let setterVec = builder.CreateVectorU32(setters)
        let getterVec = builder.CreateVectorU32(getters)
        builder.StartTable(4)
        builder.AddOffset(3, getterVec)
        builder.AddOffset(2, setterVec)
        builder.AddBool(1, propDecl.isVar)
        builder.AddBool(0, propDecl.isConst)
        return builder.EndTable()
    }

    private func SaveVarInfo(varDecl: VarDecl): FlatBufferOffset {
        // Mirror ASTWriter.cpp:1319-1322 / ModuleFormat.fbs VarInfo:
        //   field 0 isVar, 1 isConst, 2 isMemberParam, 3 initializer (expr index).
        let initializer = SaveVarInitializer(varDecl)
        builder.StartTable(7)
        builder.AddBool(6, HasLocalModifier(varDecl, TokenKind.DEMODE))
        builder.AddU32(3, initializer)
        builder.AddBool(2, varDecl.isMemberParam)
        builder.AddBool(1, varDecl.isConst)
        builder.AddBool(0, varDecl.isVar)
        return builder.EndTable()
    }

    // Returns the 1-based expr index of the serialized initializer, or 0 (INVALID_FORMAT_INDEX)
    // when no faithful expr record is emitted. Mirrors ASTWriter.cpp:1319-1320.
    private func SaveVarInitializer(varDecl: VarDecl): UInt32 {
        if (!ShouldExportSource(varDecl)) {
            return 0u32
        }
        if (let Some(initializer) <- varDecl.initializer) {
            return SaveExpr(initializer)
        }
        return 0u32
    }

    // Mirrors ASTWriter.cpp:1331-1341 SaveVarWithPatternDecl. This decl is only stored as a local
    // child under expression exporting; its initializer and irrefutable pattern are always emitted.
    private func SaveVarWithPatternInfo(vpd: VarWithPatternDecl): FlatBufferOffset {
        if (let None <- vpd.initializer) {
            throw IllegalArgumentException(
                "VarWithPatternDecl without initializer is not supported in faithful .cjo writer")
        }
        if (let None <- vpd.irrefutablePattern) {
            throw IllegalArgumentException(
                "VarWithPatternDecl without irrefutablePattern is not supported in faithful .cjo writer")
        }
        let initializer = SaveExpr(vpd.initializer.getOrThrow())
        let pattern = SavePattern(vpd.irrefutablePattern.getOrThrow())
        builder.StartTable(4)
        builder.AddU32(3, initializer)
        builder.AddOffset(2, pattern)
        builder.AddBool(1, vpd.isConst)
        builder.AddBool(0, vpd.isVar)
        return builder.EndTable()
    }

    // Mirrors ASTWriter.cpp:312-348 ShouldExportSource(VarDecl) for the cases handled by this writer:
    // local non-global variables without outerDecl, plus public global/member const variables.
    func ShouldExportSource(varDecl: VarDecl): Bool {
        if (!Ty.IsTyCorrect(varDecl.GetTy()) || varDecl.initializer.isNone() ||
            varDecl.TestAttr(Attribute.IMPORTED)) {
            return false
        }
        if (varDecl.IsCommonMatchedWithSpecific()) {
            return false
        }
        if (!varDecl.TestAttr(Attribute.GLOBAL) &&
            (varDecl.outerDecl.isNone() || IsInstMemberVarInGenericDecl(varDecl))) {
            return true
        }
        if (let Some(outer) <- varDecl.outerDecl) {
            if (outer.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
                return false
            }
        }
        let isExternal = varDecl.linkage != Linkage.INTERNAL || varDecl.IsExportedDecl()
        let isGlobalVar = varDecl.TestAttr(Attribute.GLOBAL)
        let isMemberVar = varDecl.TestAttr(Attribute.IN_CLASSLIKE) || varDecl.TestAttr(Attribute.IN_STRUCT)
        let isConstGlobalOrMemberVar = varDecl.isConst && (isGlobalVar || isMemberVar)
        if (isExternal && (isConstGlobalOrMemberVar || IsMemberVarShouldBeSrcExported(varDecl))) {
            var callee: Option<Decl> = None
            if (let Some(callExpr) <- (varDecl.initializer.getOrThrow() as CallExpr)) {
                callee = GetCallee(callExpr)
            }
            let isCallInstantiatedFunc = if (let Some(calleeDecl) <- callee) {
                IsInDeclWithAttribute(calleeDecl, Attribute.GENERIC_INSTANTIATED)
            } else {
                false
            }
            if (!isCallInstantiatedFunc) {
                return true
            }
        }
        return false
    }

    // Serialize a decl's annotations into the Decl.annotations vector (Decl field 10).
    // Mirrors ASTWriter::ASTWriterImpl::SaveAnnotations (ASTWriter.cpp:1751-1861) and the
    // Anno/AnnoArg records (schema/ModuleFormat.fbs:305-331). Bounded faithful slice:
    // built-in annotation kinds plus literal (LitConstExpr) args. The custom-annotation
    // target FullId (ASTWriter.cpp:1835-1842) is NOT emitted (left null), matching what C++
    // does for every built-in kind; only AnnoKind_Custom carries a target there.
    private func SaveAnnotations(decl: Decl): FlatBufferOffset {
        let annotations = ArrayList<FlatBufferOffset>()
        var hasArkTSOptions = false
        for (annotation in decl.annotations) {
            match (annotation.kind) {
                case AstAnnotationKind.JS =>
                    annotations.add(SaveAnno(annotation, MF_ANNO_KIND_JS, true))
                case AstAnnotationKind.JS_EXPORT =>
                    annotations.add(SaveAnno(annotation, MF_ANNO_KIND_JS_EXPORT, true))
                case AstAnnotationKind.ARKTS =>
                    if (decl.TestAttr(Attribute.ARKTS) && !annotation.args.isEmpty()) {
                        annotations.add(SaveAnno(annotation, MF_ANNO_KIND_ARKTS, true))
                        hasArkTSOptions = true
                    }
                case AstAnnotationKind.ARKTS_RAW_VALUE =>
                    annotations.add(SaveAnno(annotation, MF_ANNO_KIND_RAW_VALUE, true))
                case AstAnnotationKind.ARKTS_HAS_THIS =>
                    if (!annotation.TestAttr(Attribute.IS_BROKEN)) {
                        annotations.add(SaveAnno(annotation, MF_ANNO_KIND_HAS_THIS, true))
                    }
                case AstAnnotationKind.DEPRECATED =>
                    annotations.add(SaveAnno(annotation, 0u16, true))
                case AstAnnotationKind.C =>
                    if (!annotation.args.isEmpty()) {
                        annotations.add(SaveAnno(annotation, MF_ANNO_KIND_C, true))
                    }
                case AstAnnotationKind.ATTRIBUTE =>
                    // ASTWriter.cpp:1765-1781: only @Attribute[TEST_REGISTER] is serialized,
                    // as AnnoKind_TestRegistration with no args.
                    if (HasTestRegisterAttr(annotation)) {
                        annotations.add(SaveAnno(annotation, 1u16, false))
                    }
                case AstAnnotationKind.FROZEN =>
                    annotations.add(SaveAnno(annotation, 2u16, false))
                case AstAnnotationKind.JAVA =>
                    annotations.add(SaveAnno(annotation, 11u16, true))
                case AstAnnotationKind.OBJ_C =>
                    annotations.add(SaveAnno(annotation, 12u16, true))
                case AstAnnotationKind.JAVA_MIRROR =>
                    annotations.add(SaveAnno(annotation, 4u16, true))
                case AstAnnotationKind.JAVA_IMPL =>
                    annotations.add(SaveAnno(annotation, 5u16, true))
                case AstAnnotationKind.JAVA_HAS_DEFAULT =>
                    annotations.add(SaveAnno(annotation, 9u16, true))
                case AstAnnotationKind.OBJ_C_MIRROR =>
                    annotations.add(SaveAnno(annotation, 6u16, true))
                case AstAnnotationKind.OBJ_C_IMPL =>
                    annotations.add(SaveAnno(annotation, 7u16, true))
                case AstAnnotationKind.FOREIGN_NAME =>
                    annotations.add(SaveAnno(annotation, 8u16, true))
                case AstAnnotationKind.CUSTOM =>
                    // ASTWriter.cpp:1830-1844: save compile-time-visible (@!) or common/specific
                    // custom annotations. Target FullId is omitted in this bounded slice.
                    if (annotation.isCompileTimeVisible ||
                        decl.TestAnyAttr(Attribute.COMMON, Attribute.SPECIFIC)) {
                        annotations.add(SaveAnno(annotation, 3u16, true))
                    }
                case AstAnnotationKind.ANNOTATION =>
                    // ASTWriter.cpp:1846-1855: @Annotation with no args enables all targets locally
                    // and is not serialized; only @Annotation carrying args is emitted.
                    if (annotation.args.isEmpty()) {
                        annotation.EnableAllTargets()
                    } else {
                        annotations.add(SaveAnno(annotation, 10u16, true))
                    }
                case _ => ()
            }
        }
        if (decl.TestAttr(Attribute.ARKTS) && !hasArkTSOptions) {
            let marker = Annotation()
            marker.identifier = Identifier("ArkTS")
            marker.kind = AstAnnotationKind.ARKTS
            annotations.add(SaveAnno(marker, MF_ANNO_KIND_ARKTS, false))
        }
        return builder.CreateVectorOffsets(annotations)
    }

    private func HasTestRegisterAttr(annotation: Annotation): Bool {
        for (attr in annotation.attrs) {
            if (attr.Value() == "TEST_REGISTER") {
                return true
            }
        }
        return false
    }

    // Builds one Anno record (schema/ModuleFormat.fbs:321-326): field 0 kind, 1 identifier,
    // 2 args, 3 target. All child offsets are computed before StartTable (only one table may be
    // open at a time). Mirrors PackageFormat::CreateAnno calls in ASTWriter.cpp:1751-1855.
    private func SaveAnno(annotation: Annotation, annoKind: UInt16, withArgs: Bool): FlatBufferOffset {
        let argsVec = if (withArgs) {
            SaveAnnotationArgs(annotation)
        } else {
            builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>())
        }
        let identifier = builder.CreateString(annotation.identifier.Val())
        var target = 0u32
        if (annotation.kind == AstAnnotationKind.CUSTOM) {
            if (let Some(baseExpr) <- annotation.baseExpr) {
                if (let Some(targetDecl) <- baseExpr.GetTarget()) {
                    target = CreateFullIdForDecl(targetDecl)
                }
            }
        }
        builder.StartTable(4)
        builder.AddOffset(3, target)
        builder.AddOffset(2, argsVec)
        builder.AddOffset(1, identifier)
        builder.AddU16(0, annoKind)
        return builder.EndTable()
    }

    // Builds the AnnoArg vector (schema/ModuleFormat.fbs:328-331): AnnoArg field 0 name,
    // 1 expr (Expr index). Mirrors ASTWriter::ASTWriterImpl::SaveAnnotationArgs
    // (ASTWriter.cpp:1837-1852).
    private func SaveAnnotationArgs(annotation: Annotation): FlatBufferOffset {
        let args = ArrayList<FlatBufferOffset>()
        for (arg in annotation.args) {
            var expr = arg.expr ?? continue
            if (annotation.kind == AstAnnotationKind.ARKTS_HAS_THIS && (expr as LitConstExpr).isNone()) {
                let spelling = CreateLitConstExpr(LitConstKind.STRING, expr.ToString())
                spelling.begin = expr.begin
                spelling.end = expr.end
                spelling.curFile = expr.curFile
                expr = spelling
            }
            if (annotation.kind != AstAnnotationKind.ANNOTATION &&
                !(annotation.kind == AstAnnotationKind.C && expr is RefExpr) &&
                (let None <- (expr as LitConstExpr))) {
                continue
            }
            let exprIndex = SaveExpr(expr)
            let argName = if (annotation.kind == AstAnnotationKind.C || annotation.kind == AstAnnotationKind.JS ||
                annotation.kind == AstAnnotationKind.JS_EXPORT) {
                arg.name.Val()
            } else {
                arg.name.GetRawText()
            }
            let name = builder.CreateString(argName)
            builder.StartTable(2)
            builder.AddU32(1, exprIndex)
            builder.AddOffset(0, name)
            args.add(builder.EndTable())
        }
        return builder.CreateVectorOffsets(args)
    }

    private func SaveParamInfo(param: FuncParam): FlatBufferOffset {
        var defaultVal = 0u32
        if (let Some(assignment) <- param.assignment) {
            if (param.TestAttr(Attribute.TOOL_ADD) || assignment.isConst ||
                (assignment as LitConstExpr).isSome()) {
                defaultVal = SaveExpr(assignment)
            }
        }
        return CreateParamInfo(builder, param.isNamedParam, param.isMemberParam, defaultVal)
    }

    private func SaveClassInfo(classDecl: ClassDecl): FlatBufferOffset {
        let inheritedTypes = SaveInheritedTypes(classDecl)
        let body = GetBody(classDecl)
        // ModuleFormat.fbs ClassInfo fields: 0 inheritedTypes, 1 body, 3 isAnno,
        // 4/6 annotation target bytes, 5 runtimeVisible.
        builder.StartTable(7)
        if (classDecl.TestAttr(Attribute.IS_ANNOTATION)) {
            builder.AddBool(3, true)
            for (annotation in classDecl.annotations) {
                if (annotation.kind == AstAnnotationKind.ANNOTATION) {
                    AddClassAnnotationTargets(annotation.target)
                    builder.AddBool(5, annotation.runtimeVisible)
                }
            }
        }
        builder.AddOffset(1, body)
        builder.AddOffset(0, inheritedTypes)
        return builder.EndTable()
    }

    private func SaveInterfaceInfo(interfaceDecl: InterfaceDecl): FlatBufferOffset {
        let inheritedTypes = SaveInheritedTypes(interfaceDecl)
        let body = GetBody(interfaceDecl)
        // ModuleFormat.fbs InterfaceInfo fields: 0 inheritedTypes, 1 body.
        builder.StartTable(2)
        builder.AddOffset(1, body)
        builder.AddOffset(0, inheritedTypes)
        return builder.EndTable()
    }

    private func SaveEnumInfo(enumDecl: EnumDecl): FlatBufferOffset {
        let inheritedTypes = SaveInheritedTypes(enumDecl)
        let body = GetBody(enumDecl)
        let ellipsisPos = PositionBytes(enumDecl.ellipsisPos)
        // ModuleFormat.fbs EnumInfo fields: 0 inheritedTypes, 1 body,
        // 3 hasArguments, 4 nonExhaustive/hasEllipsis, 5 ellipsisPos.
        builder.StartTable(6)
        builder.AddStruct(5, ellipsisPos, 4)
        builder.AddBool(4, enumDecl.hasEllipsis)
        builder.AddBool(3, enumDecl.hasArguments)
        builder.AddOffset(1, body)
        builder.AddOffset(0, inheritedTypes)
        return builder.EndTable()
    }

    private func SaveStructInfo(structDecl: StructDecl): FlatBufferOffset {
        let inheritedTypes = SaveInheritedTypes(structDecl)
        let body = GetBody(structDecl)
        // ModuleFormat.fbs StructInfo fields: 0 inheritedTypes, 1 body, 2 adInfo.
        builder.StartTable(3)
        builder.AddOffset(1, body)
        builder.AddOffset(0, inheritedTypes)
        return builder.EndTable()
    }

    private func SaveExtendInfo(extendDecl: ExtendDecl): FlatBufferOffset {
        let inheritedTypes = SaveInheritedTypes(extendDecl)
        let body = GetBody(extendDecl)
        // ModuleFormat.fbs ExtendInfo fields: 0 inheritedTypes, 1 body.
        builder.StartTable(2)
        builder.AddOffset(1, body)
        builder.AddOffset(0, inheritedTypes)
        return builder.EndTable()
    }

    private func SaveTypeAliasInfo(typeAliasDecl: TypeAliasDecl): FlatBufferOffset {
        let aliasedTy = if (let Some(typeNode) <- typeAliasDecl.typeNode) {
            SaveType(typeManager.ObtainsAliasType(Some(typeNode)) ?? TypeNodeTyForSerialization(typeNode))
        } else {
            throw IllegalArgumentException("not yet serialized in faithful .cjo writer: type alias without target type")
        }
        // ModuleFormat.fbs AliasInfo fields: 0 aliasedTy.
        builder.StartTable(1)
        builder.AddU32(0, aliasedTy)
        return builder.EndTable()
    }

    // Mirrors ASTWriter.cpp:1562-1574 SaveBuiltInDecl and Mapping.h:20-24 BUILTIN_TYPE.
    private func SaveBuiltInInfo(builtInDecl: BuiltInDecl): FlatBufferOffset {
        builder.StartTable(1)
        builder.AddU8(0, BuiltInTypeToFlat(builtInDecl.builtinType))
        return builder.EndTable()
    }

    private func SaveInheritedTypes(decl: InheritableDecl): FlatBufferOffset {
        let types = ArrayList<UInt32>()
        for (inheritedType in decl.inheritedTypes) {
            types.add(SaveType(typeManager.ObtainsAliasType(Some(inheritedType)) ??
                TypeNodeTyForSerialization(inheritedType)))
        }
        return builder.CreateVectorU32(types)
    }

    func GetBody<T>(decl: T): FlatBufferOffset where T <: InheritableDecl {
        let body = ArrayList<UInt32>()
        let addedPlatformImpls = HashSet<Decl>()
        let onlyVisibleSig = !exportForIncr && !exportContent
        if (onlyVisibleSig && decl.TestAttr(Attribute.PRIVATE)) {
            return builder.CreateVectorU32(body)
        }
        let shouldExportDecl = { member: Decl =>
            let isInstMemberVar = member.astKind == ASTKind.VAR_DECL && !member.TestAttr(Attribute.STATIC)
            if (member.doNotExport || member.astKind == ASTKind.VAR_WITH_PATTERN_DECL ||
                (onlyVisibleSig && !member.IsExportedDecl())) {
                return false
            }
            if (decl.astKind == ASTKind.EXTEND_DECL && serializingCommon) {
                return true
            }
            if (IsGenericInCommonSerialization(member)) {
                return true
            }
            if (!exportForIncr && !decl.TestAttr(Attribute.COMMON) && !isInstMemberVar &&
                member.linkage == Linkage.INTERNAL) {
                return false
            }
            return true
        }
        for (member in decl.GetMemberDeclPtrs()) {
            if (member.TestAttr(Attribute.SPECIFIC) && addedPlatformImpls.contains(member)) {
                continue
            }
            if (let Some(specific) <- member.specificImplementation) {
                addedPlatformImpls.add(specific)
                if (shouldExportDecl(specific)) {
                    body.add(GetDeclIndex(specific))
                }
            }
            if (shouldExportDecl(member)) {
                body.add(GetDeclIndex(member))
            }
        }
        return builder.CreateVectorU32(body)
    }

    private func AddClassAnnotationTargets(targets: UInt16): Unit {
        if (targets == 0xffffu16) {
            builder.AddU8(4, 0xffu8)
            return
        }
        let anno2 = targets & 0xff80u16
        if (anno2 != 0u16) {
            builder.AddU8(6, UInt8((anno2 >> 7) & 0xffu16))
            builder.AddU8(4, UInt8(targets & 0x007fu16))
            return
        }
        builder.AddU8(4, UInt8(targets))
    }

    private func SaveGeneric(decl: Decl): FlatBufferOffset {
        if (ShouldIgnoreGeneric(decl)) {
            return 0u32
        }
        if (let None <- decl.GetGeneric()) {
            return 0u32
        }
        let generic = decl.GetGeneric().getOrThrow()
        let typeParameters = ArrayList<UInt32>()
        for (param in generic.typeParameters) {
            if (param.fullPackageName.isEmpty()) {
                param.fullPackageName = currentPackageName
                exportIdsPreparedFor = None
            }
            var declToSave: Decl = param
            if (let Some(paramTy) <- param.GetTy()) {
                if (let Some(gty) <- (paramTy as GenericsTy)) {
                    if (let Some(outer) <- param.outerDecl) {
                        if (!IsGlobalOrMember(outer)) {
                            if (let Some(gtyDecl) <- gty.decl) {
                                declToSave = gtyDecl
                            }
                        }
                    }
                }
            }
            typeParameters.add(GetDeclIndex(declToSave))
        }
        let constraints = ArrayList<FlatBufferOffset>()
        for (constraint in generic.genericConstraints) {
            constraints.add(SaveGenericConstraint(constraint))
        }
        let typeParamVec = builder.CreateVectorU32(typeParameters)
        let constraintVec = builder.CreateVectorOffsets(constraints)
        // ModuleFormat.fbs Generic fields: 0 typeParameters, 1 genericConstraints.
        builder.StartTable(2)
        builder.AddOffset(1, constraintVec)
        builder.AddOffset(0, typeParamVec)
        return builder.EndTable()
    }

    private func SaveGenericConstraint(constraint: GenericConstraint): FlatBufferOffset {
        let uppers = ArrayList<UInt32>()
        for (upper in constraint.upperBounds) {
            uppers.add(SaveType(typeManager.ObtainsAliasType(Some(upper)) ?? TypeNodeTyForSerialization(upper)))
        }
        let upperVec = builder.CreateVectorU32(uppers)
        let typeIndex = if (let Some(refType) <- constraint.refType) {
            SaveType(TypeNodeTyForSerialization(refType))
        } else {
            throw IllegalArgumentException("not yet serialized in faithful .cjo writer: generic constraint without reference type")
        }
        let begin = PositionBytes(constraint.begin)
        let end = PositionBytes(constraint.end)
        // ModuleFormat.fbs Constraint fields: 0 begin, 1 end, 2 type, 3 uppers, 4 implicit.
        builder.StartTable(5)
        builder.AddBool(4, constraint.isImplicitlyIntroduced)
        builder.AddOffset(3, upperVec)
        builder.AddU32(2, typeIndex)
        builder.AddStruct(1, end, 4)
        builder.AddStruct(0, begin, 4)
        return builder.EndTable()
    }

    private func ShouldIgnoreGeneric(decl: Decl): Bool {
        if (decl.TestAnyAttr(Attribute.ENUM_CONSTRUCTOR, Attribute.CONSTRUCTOR)) {
            return true
        }
        return decl.TestAttr(Attribute.GENERIC_INSTANTIATED) && decl.TestAttr(Attribute.GENERIC)
    }

    private func ShouldEmitGenericDecl(decl: Decl): Bool {
        return (decl as FuncDecl).isSome() || (decl as ClassDecl).isSome() || (decl as InterfaceDecl).isSome() ||
            (decl as StructDecl).isSome() || (decl as EnumDecl).isSome() || (decl as ExtendDecl).isSome()
    }

    private func SaveGenericDeclIndex(decl: Decl): FlatBufferOffset {
        if (IsFullInstantiatedDecl(decl)) {
            if (let Some(genericDecl) <- decl.genericDecl) {
                return CreateFullIdForDecl(genericDecl)
            }
        }
        if (decl.IsMemberDecl()) {
            if (let Some(outer) <- decl.outerDecl) {
                if (IsFullInstantiatedDecl(outer)) {
                    if (let Some(genericDecl2) <- decl.genericDecl) {
                        return CreateFullIdForDecl(genericDecl2)
                    }
                }
            }
        }
        return CreateInvalidFullId()
    }
}
