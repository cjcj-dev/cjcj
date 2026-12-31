package cjcj::chir.translate

import cjcj::chir.*
import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageIndex}
import std.collection.*
import cjcj::ast.ASTKindName
import cjcj::ast.ClassLikeDecl as AstClassLikeDecl
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.Expr as AstExpr
import cjcj::ast.File as AstFile
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.StructDecl as AstStructDecl
import cjcj::ast.Ty as AstTy
import cjcj::ast.VarDecl as AstVarDecl

extend ArenaAST2CHIR {
    func RequireAstTy(node: AstDecl): AstTy {
        return node.GetTy() ??
            throw IllegalStateException("faithful AST2CHIR requires Sema type for decl: ${node.identifier.Val()}")
    }

    func RequireAstTy(node: AstExpr): AstTy {
        return node.GetTy() ??
            throw IllegalStateException("faithful AST2CHIR requires Sema type for expr: ${ASTKindName(node.astKind)}")
    }

    func RequireFile(decl: AstDecl): AstFile {
        decl.curFile ?? throw IllegalStateException("missing source file for ${decl.identifier.Val()}")
    }

    func RequirePattern(pattern: Option<AstPattern>, context: String): AstPattern {
        return pattern ?? throw IllegalStateException("faithful AST2CHIR requires ${context}")
    }

    func RequireFuncType(ty: ChirTypeId): ChirTypeId { TranslatorAST.RequireFuncType(types, ty) }

    func RequireGlobalVar(value: ArenaDeclRef): GlobalId {
        value.GlobalIdOf() ?? throw IllegalStateException("expected a CHIR global variable")
    }

    func RequireFuncDecl(decl: AstDecl): AstFuncDecl {
        return (decl as AstFuncDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected func_decl, got ${ASTKindName(decl.astKind)}")
    }

    func RequireVarDecl(decl: AstDecl): AstVarDecl {
        return (decl as AstVarDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected var_decl, got ${ASTKindName(decl.astKind)}")
    }

    func RequireStructDecl(decl: AstDecl): AstStructDecl {
        return (decl as AstStructDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected struct_decl, got ${ASTKindName(decl.astKind)}")
    }

    func RequireClassLikeDecl(decl: AstDecl): AstClassLikeDecl {
        return (decl as AstClassLikeDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected class_like_decl, got ${ASTKindName(decl.astKind)}")
    }

    func RequireEnumDecl(decl: AstDecl): AstEnumDecl {
        return (decl as AstEnumDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected enum_decl, got ${ASTKindName(decl.astKind)}")
    }

    func RequireExtendDecl(decl: AstDecl): AstExtendDecl {
        return (decl as AstExtendDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected extend_decl, got ${ASTKindName(decl.astKind)}")
    }

    func DeclareFunction(signature: ChirTypeId, identifier: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = "", imported!: Bool = false): FuncId {
        var row = FuncSlot()
        row.signature = signature
        row.name = types.InternString(GLOBAL_VALUE_PREFIX + identifier)
        row.sourceName = types.InternString(srcCodeIdentifier)
        row.linkageName = types.InternString(rawMangledName)
        row.packageName = types.InternString(packageName)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.EXTERNAL))
        row.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
        // An import can precede its definition. Both cache entries must refer
        // to the defining row, while two definitions keep distinct IDs.
        let symbol = if (rawMangledName.isEmpty()) { row.name } else { row.linkageName }
        let key = (UInt64(row.packageName) << 32) | UInt64(symbol)
        let aliases = importedSignatures.get(key)
        if (let Some(id) <- aliases.flatMap({ bySig => bySig.get(signature) })) {
            if (!imported && !types.ReadFunction(id).defined) {
                types.SetFunction(id, row)
                functionNames[GLOBAL_VALUE_PREFIX + identifier] = id
                return id
            }
        }
        let id = types.AddFunction(row)
        if (imported) {
            let bySig = aliases ?? HashMap<ChirTypeId, FuncId>()
            bySig[signature] = id
            importedSignatures[key] = bySig
        }
        functionNames[GLOBAL_VALUE_PREFIX + identifier] = id
        arena.wireMetadata.declarationParams[id] = []
        return id
    }

    func DeclareGlobal(ty: ChirTypeId, identifier: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = ""): GlobalId {
        var row = GlobalSlot()
        row.typeId = ty
        row.name = types.InternString(GLOBAL_VALUE_PREFIX + identifier)
        row.sourceName = types.InternString(srcCodeIdentifier)
        row.linkageName = types.InternString(rawMangledName)
        row.packageName = types.InternString(packageName)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.EXTERNAL))
        let id = types.AddGlobal(row)
        arena.globals.add(id)
        globalNames[GLOBAL_VALUE_PREFIX + identifier] = id
        return id
    }

    func SetGlobalInit(id: GlobalId, value: UInt32, constant!: Bool = false): Unit {
        var row = types.ReadGlobal(id)
        row.initializer = value
        row.initializerKind = if (constant) { 1u8 } else { 2u8 }
        types.SetGlobal(id, row)
        if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.IMPORTED) &&
            !arena.srcCodeImportedVars.contains(id)) { arena.srcCodeImportedVars.add(id) }
    }

    func SetParameters(id: FuncId, params: Array<WireParameter>): Unit {
        var row = types.ReadFunction(id)
        row.defaultHelpers = types.StoreDeclarationIds(Array<FuncId>(params.size, repeat: ARENA_INVALID_ID))
        types.SetFunction(id, row)
        arena.wireMetadata.declarationParams[id] = params
        var extra = arena.wireMetadata.funcs.get(id) ?? WireDeclExtra()
        extra.localCounter = UInt64(params.size)
        arena.wireMetadata.funcs[id] = extra
    }

    func SetFunctionFeatures(id: FuncId, features: ArrayList<String>): Unit {
        var extra = arena.wireMetadata.funcs.get(id) ?? WireDeclExtra()
        extra.features = types.StoreDeclarationIds(features.toArray().map(types.InternString))
        arena.wireMetadata.funcs[id] = extra
    }

    func SetFunctionLocation(id: FuncId, loc: DebugLocation): Unit {
        var extra = arena.wireMetadata.funcs.get(id) ?? WireDeclExtra()
        extra.loc = types.EncodeFunctionLocation(loc)
        arena.wireMetadata.funcs[id] = extra
    }

    func AddMethod(owner: DefId, id: FuncId): Unit {
        var method = types.ReadFunction(id)
        if (method.owner == owner) { return }
        method.owner = owner
        types.SetFunction(id, method)
        types.AddDefMethod(owner, id)
    }

    func SaveParamAnnotations(id: FuncId, ordinal: UInt32, info: AnnoInfo): Unit {
        if (info.IsAvailable()) { paramAnnotations.add((id, ordinal, info)) }
    }

    func FinishParameters(): Unit {
        for ((id, ordinal, info) in paramAnnotations) {
            let key = (UInt64(id) << 32) | UInt64(ParameterValue(arena, id, ordinal))
            SaveAnnotations(arena, arena.wireMetadata.params, key, info)
        }
        paramAnnotations.clear()
    }
}
