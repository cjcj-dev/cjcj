package cjcj::chir.translate

import cjcj::chir.*
import cjcj::ast.{IsExternalForeign, Node as AstNode, FuncTy as AstFuncTy}
import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageIndex}
import cjcj::ast.{ASTMode, GetReceiverMode, HasLocalModifier, MonoItem}
import cjcj::sema.TypeManager
import cjcj::ast.TokenKind as SourceTokenKind
import cjcj::option.GlobalOptions
import cjcj::option.OSType
import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.ASTKindName
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.ClassDecl as AstClassDecl
import cjcj::ast.ClassLikeTy as AstClassLikeTy
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.EnumTy as AstEnumTy
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncParam as AstFuncParam
import cjcj::ast.GenericsTy as AstGenericsTy
import cjcj::ast.IntLiteral as AstIntLiteral
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.StructTy as AstStructTy
import cjcj::ast.TuplePattern as AstTuplePattern
import cjcj::ast.TypeKind as AstTypeKind
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VarPattern as AstVarPattern
import cjcj::ast.VarWithPatternDecl as AstVarWithPatternDecl
import cjcj::ast.WildcardPattern as AstWildcardPattern
import cjcj::ast.IsImpl as AstIsImpl
import cjcj::ast.IsMirror as AstIsMirror
import cjcj::incremental_compilation.{IncreKind}
import cjcj::utils.{CFFI_FUNC_SUFFIX, CJC_ABORT, CJC_ASSERT, CORE_PACKAGE_NAME, STATIC_INIT_FUNC}

private let ARENA_MANGLE_FUNC_PARA_INIT_PREFIX: String = "PI"
private let ARENA_MANGLE_TYPE_STRUCT_PREFIX: String = "R"
private let ARENA_MANGLE_TYPE_CLASS_PREFIX: String = "C"
private let ARENA_MANGLE_TYPE_ENUM_PREFIX: String = "N"
private let ARENA_MANGLE_TYPE_ARRAY_PREFIX: String = "A"
private let ARENA_MANGLE_POINTER_PREFIX: String = "P"
private let ARENA_MANGLE_VARRAY_PREFIX: String = "V"
private let ARENA_MANGLE_TUPLE_PREFIX: String = "T"
private let ARENA_MANGLE_GENERIC_TYPE_PREFIX: String = "G"
private let ARENA_MANGLE_GENERAL_FUNC_PREFIX: String = "F0"
private let ARENA_MANGLE_CFUNC_PREFIX: String = "FC"
private let ARENA_MANGLE_DOT_PREFIX: String = "."
private let ARENA_MANGLE_AT_PREFIX: String = "@"
private let ARENA_MANGLE_WILDCARD_PREFIX: String = "_"
// Sema may use the declaration type for HasThis name lookup. The checked
// body carries the wrapper's callable signature and its locality mode.
func FunctionSignatureNode(decl: AstFuncDecl): AstNode {
    if (decl.TestAttr(AstAttribute.ARKTS_HAS_THIS) && let Some(body) <- decl.funcBody &&
        let Some(ty) <- body.GetTy() && (ty as AstFuncTy).isSome() && !ty.HasInvalidTy()) {
        return body
    }
    return decl
}

private func ArenaGetFuncLinkage(opts: GlobalOptions, funcDecl: AstFuncDecl): BasicLinkage {
    if (funcDecl.TestAttr(AstAttribute.IMPORTED)) {
        return funcDecl.linkage
    }
    if (funcDecl.linkage == BasicLinkage.EXTERNAL || funcDecl.linkage == BasicLinkage.WEAK_ODR) {
        if (funcDecl.TestAttr(AstAttribute.IMPORTED)) {
            return BasicLinkage.INTERNAL
        } else if (opts.target.IsMinGW()) {
            return BasicLinkage.EXTERNAL
        }
    }
    return funcDecl.linkage
}
private func ArenaIsStaticInit(funcDecl: AstFuncDecl): Bool {
    return funcDecl.TestAttr(AstAttribute.STATIC) && funcDecl.TestAttr(AstAttribute.CONSTRUCTOR) &&
        funcDecl.identifier.Val() == STATIC_INIT_FUNC
}
struct DeclTranslator {
    private let driver: ArenaAST2CHIR

    private prop types: ChirTypeArena { get() { driver.types } }
    private prop arena: ChirArenaPackage { get() { driver.arena } }

    init(driver: ArenaAST2CHIR) { this.driver = driver }

    func CacheTopLevelDeclToGlobalSymbolTable(): Unit {
        CacheCustomTypeDefToGlobalSymbolTable()
        driver.TranslateAllCustomTypeTy()
        for (decl in driver.foreignFuncs) {
            CreateImportedFuncSignatureAndSetGlobalCache(driver.RequireFuncDecl(decl))
        }
        for (decl in driver.importedGlobalAndMemberFuncs) {
            CreateImportedFuncSignatureAndSetGlobalCache(driver.RequireFuncDecl(decl))
        }
        for (decl in driver.importedGlobalAndStaticVars) {
            CreateImportedValueSignatureAndSetGlobalCache(driver.RequireVarDecl(decl))
        }
        for (decl in driver.globalAndMemberFuncs) {
            if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
                CreateFuncSignatureAndSetGlobalCache(funcDecl)
            } else {
                throw IllegalArgumentException(
                    "faithful AST2CHIR expected function-like decl, got ${ASTKindName(decl.astKind)}")
            }
        }
        CreateGlobalVarSignature(driver.globalAndStaticVars)
        CreateGlobalVarSignature(driver.localConstVars.stableOrderValue, isLocalConst: true)
        for (decl in driver.localConstFuncs.stableOrderValue) {
            CreateFuncSignatureAndSetGlobalCache(driver.RequireFuncDecl(decl))
        }
        for ((fn, ordinal, decl) in driver.pendingDefaultArgs) {
            LinkDefaultHelper(arena, fn, ordinal, driver.globalCache.Get(decl).FunctionId().getOrThrow())
        }
        driver.pendingDefaultArgs.clear()
    }

    private func CacheCustomTypeDefToGlobalSymbolTable(): Unit {
        for (decl in driver.nominalDecls) {
            CreateCustomTypeDef(decl, isImported: false)
        }
        for (decl in driver.genericNominalDecls) {
            CreateCustomTypeDef(decl, isImported: false)
        }
        for (decl in driver.importedNominalDecls) {
            CreateCustomTypeDef(decl, isImported: true)
        }
        for (decl in driver.importedGenericInstantiatedNominalDecls) {
            CreateCustomTypeDef(decl, isImported: false)
        }
    }

    private func CreateCustomTypeDef(decl: AstDecl, isImported!: Bool): Unit {
        let loc = TranslateLocationWithoutScope(types, decl.begin, decl.end)
        let packageName = if (let Some(genericDecl) <- decl.genericDecl) {
            genericDecl.fullPackageName
        } else {
            decl.fullPackageName
        }
        let existing = driver.DeserializedId(decl, driver.deserializedDefs)
        var row = existing.map(types.ReadDefinition) ?? DefSlot()
        var uniqueDecl: Option<AstDecl> = None
        let kind = match (decl.astKind) {
            case ASTKind.STRUCT_DECL =>
                if (let Some(d) <- (driver.RequireAstTy(decl) as AstStructTy).getOrThrow().decl) { uniqueDecl = d as AstDecl }
                CustomDefKind.TYPE_STRUCT
            case ASTKind.CLASS_DECL | ASTKind.INTERFACE_DECL =>
                if (let Some(d) <- (driver.RequireAstTy(decl) as AstClassLikeTy).getOrThrow().commonDecl) {
                    uniqueDecl = d as AstDecl
                }
                row.isInterface = decl.astKind == ASTKind.INTERFACE_DECL
                CustomDefKind.TYPE_CLASS
            case ASTKind.ENUM_DECL =>
                if (let Some(d) <- (driver.RequireAstTy(decl) as AstEnumTy).getOrThrow().decl) { uniqueDecl = d as AstDecl }
                row.isExhaustive = !(decl as AstEnumDecl).getOrThrow().hasEllipsis
                CustomDefKind.TYPE_ENUM
            case ASTKind.EXTEND_DECL => CustomDefKind.TYPE_EXTEND
            case _ => throw IllegalArgumentException("expected nominal declaration")
        }
        var attrs = AttributeInfoBits(row.attrBits, hi: row.attrHigh)
        if (existing.isNone()) {
            row.kind = UInt8(CustomDefKindIndex(kind))
            row.name = types.InternString(GLOBAL_VALUE_PREFIX + decl.mangledName)
            row.sourceName = types.InternString(if (decl.astKind == ASTKind.EXTEND_DECL) { "" } else { decl.identifier.Val() })
            row.packageName = types.InternString(packageName)
            if (isImported) { attrs.Enable(Attribute.IMPORTED) }
            if (decl.astKind == ASTKind.EXTEND_DECL) {
                row.genericParams = types.StoreDeclarationIds(GetGenericParamType(decl).toArray())
            }
            attrs.Append(BuildAttr(decl).GetBits())
            if (AstIsImpl(decl)) { attrs.Enable(Attribute.JAVA_EXPORT) }
            else if (AstIsMirror(decl)) { attrs.Enable(Attribute.JAVA_FOREIGN) }
            if (decl.TestAttr(AstAttribute.C) && decl.astKind == ASTKind.STRUCT_DECL) {
                row = ApplyCStructLayoutAttrs(row, decl)
            }
        }
        if (driver.kind == IncreKind.INCR && decl.TestAttr(AstAttribute.GENERIC_INSTANTIATED) &&
            !decl.toBeCompiled) { attrs.Enable(Attribute.NON_RECOMPILE) }
        if (decl.TestAttr(AstAttribute.SPECIFIC) || (isImported && decl.astKind == ASTKind.EXTEND_DECL &&
            decl.TestAttr(AstAttribute.COMMON) && !decl.TestAttr(AstAttribute.FROM_COMMON_PART) &&
            decl.TestAttr(AstAttribute.COMMON_WITH_DEFAULT))) {
            attrs.Enable(Attribute.SPECIFIC)
            attrs.Disable(Attribute.COMMON)
        }
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        let def = existing ?? types.ReserveDefinition(row)
        if (existing.isSome()) { types.SetDefinition(def, row) } else { arena.definitions.add(def) }
        var extra = arena.wireMetadata.defs.get(def) ?? WireDeclExtra()
        extra.loc = types.EncodeFunctionLocation(loc)
        arena.wireMetadata.defs[def] = extra
        if (decl.TestAttr(AstAttribute.IS_ANNOTATION) && existing.isNone()) {
            driver.classDeclWithAnnotation.add(((decl as AstClassDecl).getOrThrow(), def))
        }
        if (packageName == CORE_PACKAGE_NAME &&
            (decl.astKind == ASTKind.CLASS_DECL || decl.astKind == ASTKind.INTERFACE_DECL)) {
            if (decl.identifier.Val() == "Object") { types.SetObjectDef(def) }
            if (decl.identifier.Val() == "Any") { types.SetAnyDef(def) }
        }
        driver.chirType.SetGlobalNominalCache(decl, def)
        if (let Some(unique) <- uniqueDecl && unique != decl) { driver.chirType.SetGlobalNominalCache(unique, def) }
    }

    private func IsLocalConstFuncInStaticMember(funcDecl: AstFuncDecl): Bool {
        if (!funcDecl.isConst || !driver.IsLocalFunc(funcDecl)) {
            return false
        }
        let outerDecl = driver.GetOuterDecl(funcDecl) ??
            throw IllegalStateException("faithful local const function has no outer declaration")
        return outerDecl.TestAttr(AstAttribute.STATIC)
    }

    private func TranslateFunctionGenericUpperBounds(funcDecl: AstFuncDecl): Unit {
        let funcBody = funcDecl.funcBody ??
            throw IllegalStateException("faithful generic function has no body")
        if (let Some(generic) <- funcBody.generic) {
            for (typeParam in generic.typeParameters) {
                let _ = driver.chirType.TranslateType(typeParam)
            }
            for (typeParam in generic.typeParameters) {
                driver.chirType.FillGenericArgType((driver.RequireAstTy(typeParam) as AstGenericsTy).getOrThrow())
            }
        }
    }

    private func FunctionAttrs(funcDecl: AstFuncDecl): AttributeInfoBits {
        var attrs = BuildAttr(funcDecl).GetBits()
        if (HasLocalModifier(funcDecl, SourceTokenKind.EXCLAVE) ||
            (funcDecl.TestAttr(AstAttribute.CONSTRUCTOR) && !funcDecl.TestAttr(AstAttribute.STATIC) &&
             GetReceiverMode(funcDecl) != ASTMode.NOT)) {
            attrs.Enable(Attribute.EXCLAVE)
        }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_HEAP_ALLOC)) { attrs.Enable(Attribute.NO_HEAP_ALLOC) }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_WRITE_BARRIER)) { attrs.Enable(Attribute.NO_WRITE_BARRIER) }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_WRITE_BARRIER_REC)) {
            attrs.Enable(Attribute.NO_WRITE_BARRIER_REC)
        }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_STACK_GROW)) { attrs.Enable(Attribute.NO_STACK_GROW) }
        if (funcDecl.HasAnno(AstAnnotationKind.SYSTEM_STACK)) { attrs.Enable(Attribute.SYSTEM_STACK) }
        if (funcDecl.HasAnno(AstAnnotationKind.RUNTIME_FN)) { attrs.Enable(Attribute.RUNTIME_FN) }
        if (funcDecl.isConst) {
            attrs.Enable(Attribute.CONST)
            if (funcDecl.TestAttr(AstAttribute.IMPORTED) && !driver.IsSrcCodeImportedGlobalDecl(funcDecl)) {
                attrs.Enable(Attribute.NO_INLINE)
            }
        }
        if (IsLocalConstFuncInStaticMember(funcDecl)) {
            attrs.Disable(Attribute.STATIC)
        }
        if (ArenaIsStaticInit(funcDecl)) {
            attrs.Disable(Attribute.STATIC)
            attrs.Disable(Attribute.PRIVATE)
            attrs.Enable(Attribute.INTERNAL)
        }
        if (driver.kind == IncreKind.INCR && !funcDecl.toBeCompiled) {
            attrs.Enable(Attribute.NON_RECOMPILE)
            attrs.Enable(Attribute.IMPORTED)
        }
        if (funcDecl.TestAttr(AstAttribute.IN_EXTEND) || funcDecl.TestAttr(AstAttribute.UNSAFE) ||
            funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED) || !funcDecl.TestAttr(AstAttribute.PUBLIC)) {
            attrs.Enable(Attribute.NO_REFLECT_INFO)
        }
        if (funcDecl.TestAttr(AstAttribute.MAIN_ENTRY) || IsNativeEntry(funcDecl) ||
            ArenaStartsWith(funcDecl.mangledName, "rt$")) {
            attrs.Enable(Attribute.NO_INLINE)
        }
        if (IsExternalForeign(funcDecl)) {
            attrs.Enable(Attribute.IMPORTED)
        }
        if (funcDecl.isFastNative) { attrs.Enable(Attribute.FAST_NATIVE) }
        return attrs
    }

    private func SetFunctionInfo(fn: FuncId, decl: AstFuncDecl, attrs: AttributeInfoBits, defined: Bool,
        linkage!: Option<BasicLinkage> = None): Unit {
        var row = types.ReadFunction(fn)
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        row.defined = defined
        row.kind = UInt8(FuncKindIndex(GetFuncKindFromAST(decl)))
        row.isStaticInit = ArenaIsStaticInit(decl)
        row.linkage = UInt8(BasicLinkageIndex(linkage ?? ArenaGetFuncLinkage(driver.opts, decl)))
        types.SetFunction(fn, row)
        let extra = arena.wireMetadata.funcs.get(fn) ?? WireDeclExtra()
        let annos = ArrayList<ArenaAnnotationSlot>([
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(row.linkage))
        ])
        if (decl.outerDecl.map({ outer => outer.isMockedDecl }) ?? false) {
            annos.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(SkipKind.SKIP_VIC))))
        }
        arena.wireMetadata.funcs[fn] = WithAnnotations(arena, extra, annos.toArray())
    }

    func CreateMonoFunction(item: MonoItem, constEvalOnly: Bool, typeManager: TypeManager): FuncId {
        let decl = driver.RequireFuncDecl(item.genericDecl)
        let receiver: Option<ChirTypeId> = if (let Some(owner) <- item.ownerMono) {
            Some(driver.chirType.TranslateType(owner.instTy))
        } else if ((let Some(outer) <- decl.outerDecl) && outer.astKind == ASTKind.INTERFACE_DECL &&
            outer.GetGeneric().isSome() && (let Some(outerTy) <- outer.GetTy())) {
            let instOuter = typeManager.GetInstantiatedTy(outerTy, item.subst)
            Some(driver.chirType.TranslateType(instOuter))
        } else {
            None
        }
        let sig = AdjustFuncType(decl, driver.RequireFuncType(driver.chirType.TranslateType(item.instTy)), receiver: receiver)
        let fn = driver.DeclareFunction(sig, item.mangledName, srcCodeIdentifier: EffectiveFunctionSrcIdentifier(decl),
            rawMangledName: item.mangledName, packageName: GetNameOfDefinedPackage(decl))
        driver.SetFunctionLocation(fn, MonoLocation(TranslateLocationWithoutScope(types, decl.begin, decl.end)))
        var attrs = FunctionAttrs(decl)
        if (item.isConst) { attrs.Enable(Attribute.CONST) }
        attrs.Disable(Attribute.GENERIC)
        if (decl.outerDecl.map({ outer => outer.astKind == ASTKind.INTERFACE_DECL }) ?? false) {
            attrs.Disable(Attribute.VIRTUAL)
            attrs.Disable(Attribute.ABSTRACT)
        }
        if (constEvalOnly) {
            // Detach the evaluation body with other imports after ConstEval, including at O0.
            attrs.Enable(Attribute.IMPORTED)
            attrs.Enable(Attribute.NO_INLINE)
        } else {
            attrs.Disable(Attribute.IMPORTED)
        }
        attrs.Enable(Attribute.GENERIC_INSTANTIATED)
        attrs.Enable(Attribute.NO_REFLECT_INFO)
        SetFunctionInfo(fn, decl, attrs, !decl.TestAttr(AstAttribute.ABSTRACT), linkage: BasicLinkage.INTERNAL)
        if (let Some(source) <- driver.ChIRFunction(decl)) {
            var row = types.ReadFunction(fn)
            row.genericDecl = source
            types.SetFunction(fn, row)
            let parent = types.ReadFunction(source).owner
            if (parent != ARENA_INVALID_ID) { driver.AddMethod(parent, fn) }
        }
        TranslateFuncParams(decl, fn, cacheSourceParams: false)
        return fn
    }

    private func CreateFuncSignatureAndSetGlobalCache(funcDecl: AstFuncDecl): Unit {
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            TranslateFunctionGenericUpperBounds(funcDecl)
        }
        if (driver.kind == IncreKind.INCR && !funcDecl.toBeCompiled && !driver.NeedsImportedFunctionBody(funcDecl)) {
            CreatePseudoImportedFuncSignatureAndSetGlobalCache(funcDecl)
            return
        }
        if (let Some(fn) <- driver.DeserializedId(funcDecl, driver.deserializedFuncs)) {
            if (funcDecl.TestAttr(AstAttribute.SPECIFIC)) {
                ResetSpecificFunc(funcDecl, fn)
            }
            driver.globalCache.Set(funcDecl, ArenaDeclRef.Func(fn))
            if (let Some(file) <- funcDecl.curFile) {
                driver.SetFunctionFeatures(fn, file.GetFeatures())
            }
            return
        }
        let funcTy = TranslateFuncSignature(funcDecl)
        let srcIdent = EffectiveFunctionSrcIdentifier(funcDecl)
        var mangledName = EffectiveFunctionIdentifier(funcDecl)
        var rawMangledName = EffectiveFunctionRawName(funcDecl)
        if (driver.opts.freestanding && IsCFunc(types, funcTy) && funcDecl.TestAttr(AstAttribute.GLOBAL) &&
            !srcIdent.isEmpty()) {
            mangledName = srcIdent
            rawMangledName = srcIdent
        } else if (!driver.opts.freestanding && funcDecl.TestAttr(AstAttribute.NO_MANGLE) && IsCFunc(types, funcTy)) {
            mangledName += CFFI_FUNC_SUFFIX
        }
        let fn = driver.DeclareFunction(funcTy, mangledName,
            srcCodeIdentifier: srcIdent, rawMangledName: rawMangledName,
            packageName: GetNameOfDefinedPackage(funcDecl))
        driver.SetFunctionLocation(fn, TranslateLocationWithoutScope(types, funcDecl.begin, funcDecl.end))
        driver.AttachFunctionGenericParams(funcDecl, fn)
        var attrs = FunctionAttrs(funcDecl)
        if (funcDecl.TestAttr(AstAttribute.COMMON)) {
            attrs.Enable(Attribute.COMMON)
            if (driver.OutputCHIR() && !funcDecl.TestAttr(AstAttribute.COMMON_WITH_DEFAULT)) {
                attrs.Enable(Attribute.SKIP_ANALYSIS)
            }
        }
        SetFunctionInfo(fn, funcDecl, attrs, !funcDecl.TestAttr(AstAttribute.ABSTRACT))
        TranslateFuncParams(funcDecl, fn)
        driver.globalCache.Set(funcDecl, ArenaDeclRef.Func(fn))
        if (funcDecl.TestAttr(AstAttribute.GLOBAL) &&
            !funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            let translator = driver.CreateNominalTranslator()
            translator.CreateAnnoFactoryFuncsForFuncDecl(funcDecl, None)
        }
    }

    private func CreatePseudoImportedFuncSignatureAndSetGlobalCache(funcDecl: AstFuncDecl): Unit {
        let funcTy = TranslateFuncSignature(funcDecl)
        let fn = driver.DeclareFunction(funcTy, funcDecl.mangledName, srcCodeIdentifier: funcDecl.identifier.Val(),
            rawMangledName: funcDecl.rawMangleName, packageName: funcDecl.fullPackageName, imported: true)
        driver.AttachFunctionGenericParams(funcDecl, fn)
        var attrs = FunctionAttrs(funcDecl)
        attrs.Enable(Attribute.IMPORTED)
        SetFunctionInfo(fn, funcDecl, attrs, false)
        TranslateFuncParams(funcDecl, fn, imported: true)
        driver.globalCache.Set(funcDecl, ArenaDeclRef.Func(fn))
    }

    private func CreateImportedFuncSignatureAndSetGlobalCache(funcDecl: AstFuncDecl): Unit {
        if (let Some(fn) <- driver.DeserializedId(funcDecl, driver.deserializedFuncs)) {
            ConvertImportedFunctionType(fn, funcDecl)
            driver.globalCache.Set(funcDecl, ArenaDeclRef.Func(fn))
            driver.SetFunctionLocation(fn, GetDeclLoc(types, funcDecl))
            return
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            TranslateFunctionGenericUpperBounds(funcDecl)
        }
        let funcTy = TranslateFuncSignature(funcDecl)
        let fn = driver.DeclareFunction(funcTy, EffectiveMangledName(funcDecl),
            srcCodeIdentifier: funcDecl.identifier.Val(), rawMangledName: EffectiveRawMangledName(funcDecl),
            packageName: EffectivePackageName(funcDecl), imported: true)
        driver.SetFunctionLocation(fn, TranslateLocationWithoutScope(types, funcDecl.begin, funcDecl.end))
        driver.AttachFunctionGenericParams(funcDecl, fn)
        var attrs = FunctionAttrs(funcDecl)
        attrs.Enable(Attribute.IMPORTED)
        SetFunctionInfo(fn, funcDecl, attrs, false)
        TranslateFuncParams(funcDecl, fn, imported: true)
        driver.globalCache.Set(funcDecl, ArenaDeclRef.Func(fn))
    }

    private func ConvertImportedFunctionType(fn: FuncId, funcDecl: AstFuncDecl): Unit {
        let funcTy = TranslateFuncSignature(funcDecl)
        let previous = types.ReadFunction(fn).signature
        if (previous == funcTy) { return }
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        ArenaOptBind(types, previous, funcTy, bindings)
        driver.ConvertImportedCommonTypes(fn, bindings)
    }

    private func ResetSpecificFunc(funcDecl: AstFuncDecl, fn: FuncId): Unit {
        let wasDeserialized = HasFunctionAttr(types.ReadFunction(fn), Attribute.DESERIALIZED)
        driver.DiscardCommonBody(fn)
        var attrs = FunctionAttrs(funcDecl)
        if (wasDeserialized) { attrs.Enable(Attribute.DESERIALIZED) }
        attrs.Enable(Attribute.SPECIFIC)
        attrs.Disable(Attribute.COMMON)
        attrs.Disable(Attribute.SKIP_ANALYSIS)
        SetFunctionInfo(fn, funcDecl, attrs, !funcDecl.TestAttr(AstAttribute.ABSTRACT))
        driver.SetFunctionLocation(fn, TranslateLocationWithoutScope(types, funcDecl.begin, funcDecl.end))
        let before = DeclarationIds(types, types.ReadFunction(fn).genericParams)
        let after = GetGenericParamType(funcDecl)
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        if (!before.isEmpty()) {
            CJC_ASSERT(before.size == after.size)
            for (i in 0..before.size where before[i] != after[i]) { bindings[before[i]] = after[i] }
            driver.ConvertImportedCommonTypes(fn, bindings)
        }
        TranslateFuncParams(funcDecl, fn)
    }

    private func GetGenericParamType(decl: AstDecl): ArrayList<ChirTypeId> {
        let genericParamTys = ArrayList<ChirTypeId>()
        if (!decl.TestAttr(AstAttribute.GENERIC)) {
            return genericParamTys
        }
        let generic = decl.GetGeneric().getOrThrow()
        for (genericTy in generic.typeParameters) {
            genericParamTys.add(driver.chirType.TranslateType(genericTy))
        }
        return genericParamTys
    }

    private func CreateImportedValueSignatureAndSetGlobalCache(varDecl: AstVarDecl): Unit {
        if (let Some(globalVar) <- driver.DeserializedId(varDecl, driver.deserializedGlobals)) {
            driver.globalCache.Set(varDecl, ArenaDeclRef.Global(globalVar))
            return
        }
        let varTy = driver.chirType.TranslateType(varDecl)
        let globalVar = driver.DeclareGlobal(types.GetRefTy(varTy), EffectiveMangledName(varDecl),
            srcCodeIdentifier: varDecl.identifier.Val(), rawMangledName: EffectiveRawMangledName(varDecl),
            packageName: EffectivePackageName(varDecl))
        var attrs = BuildAttr(varDecl).GetBits()
        attrs.Enable(Attribute.IMPORTED)
        if (varDecl.IsConst()) {
            attrs.Enable(Attribute.CONST)
        }
        var row = types.ReadGlobal(globalVar)
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        types.SetGlobal(globalVar, row)
        driver.globalCache.Set(varDecl, ArenaDeclRef.Global(globalVar))
    }

    private func CreateGlobalVarSignature(decls: ArrayList<AstDecl>, isLocalConst!: Bool = false): Unit {
        let translator = driver.CreateNominalTranslator()
        for (decl in decls) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                let globalVar = CreateAndCacheGlobalVar(varDecl, isLocalConst: isLocalConst)
                if (varDecl.TestAttr(AstAttribute.STATIC)) {
                    continue
                }
                let annoInfo = translator.CreateAnnoFactoryFuncSig(decl, None)
                if (annoInfo.IsAvailable()) {
                    SaveAnnotations(arena, arena.wireMetadata.globals, globalVar, annoInfo)
                }
            } else if (let Some(varWithPattern) <- (decl as AstVarWithPatternDecl)) {
                let varDecls = ArrayList<AstVarDecl>()
                FlattenGlobalVarWithPatternDecl(driver.RequirePattern(varWithPattern.irrefutablePattern,
                    "global var-with-pattern pattern"), varDecls)
                for (varDecl in varDecls) {
                    let globalVar = CreateAndCacheGlobalVar(varDecl, isLocalConst: isLocalConst)
                    let annoInfo = translator.CreateAnnoFactoryFuncSig(decl, None)
                    if (annoInfo.IsAvailable()) {
                        CJC_ASSERT(!varDecl.TestAttr(AstAttribute.STATIC))
                        SaveAnnotations(arena, arena.wireMetadata.globals, globalVar, annoInfo)
                    }
                }
            }
        }
    }

    func FlattenGlobalVarWithPatternDecl(pattern: AstPattern, varDecls: ArrayList<AstVarDecl>): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            let varDecl = varPattern.varDecl ??
                throw IllegalStateException("faithful AST2CHIR var pattern has no VarDecl")
            varDecls.add(varDecl)
            return
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            for (subPattern in tuplePattern.patterns) {
                FlattenGlobalVarWithPatternDecl(subPattern, varDecls)
            }
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            for (subPattern in enumPattern.patterns) {
                FlattenGlobalVarWithPatternDecl(subPattern, varDecls)
            }
            return
        }
        if ((pattern as AstWildcardPattern).isSome()) {
            return
        }
        throw IllegalArgumentException(
            "faithful AST2CHIR unsupported global var-with-pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func CreateAndCacheGlobalVar(decl: AstVarDecl, isLocalConst!: Bool = false): GlobalId {
        if (let Some(globalVar) <- driver.DeserializedId(decl, driver.deserializedGlobals)) {
            driver.globalCache.Set(decl, ArenaDeclRef.Global(globalVar))
            var extra = arena.wireMetadata.globals.get(globalVar) ?? WireDeclExtra()
            extra.loc = types.EncodeFunctionLocation(GetDeclLoc(types, decl))
            arena.wireMetadata.globals[globalVar] = extra
            return globalVar
        }
        let loc = TranslateLocationWithoutScope(types, decl.begin, decl.end)
        let varTy = driver.chirType.TranslateType(decl)
        let globalVar = driver.DeclareGlobal(types.GetRefTy(varTy), EffectiveMangledName(decl),
            srcCodeIdentifier: decl.identifier.Val(), rawMangledName: EffectiveRawMangledName(decl),
            packageName: EffectivePackageName(decl))
        var attrs = BuildVarDeclAttr(decl).GetBits()
        var extra = WireDeclExtra()
        if (driver.kind == IncreKind.INCR && !driver.WillCompile(decl) && !driver.IsSrcCodeImportedGlobalDecl(decl)) {
            attrs.Enable(Attribute.IMPORTED)
        } else {
            extra.loc = types.EncodeFunctionLocation(loc)
            if (isLocalConst) {
                attrs.Enable(Attribute.COMPILER_ADD)
            }
        }
        if (driver.kind == IncreKind.INCR && !driver.WillCompile(decl)) {
            attrs.Enable(Attribute.NON_RECOMPILE)
        }
        let link = if (isLocalConst) { BasicLinkage.INTERNAL }
            else if (decl.isConst && driver.opts.target.os != OSType.WINDOWS) { BasicLinkage.WEAK_ODR }
            else { decl.linkage }
        var row = types.ReadGlobal(globalVar)
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        row.linkage = UInt8(BasicLinkageIndex(link))
        types.SetGlobal(globalVar, row)
        arena.wireMetadata.globals[globalVar] = WithAnnotations(arena, extra, [
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING,
                types.EncodeFunctionLocation(GetDeclLoc(types, decl))),
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(row.linkage))])
        driver.globalCache.Set(decl, ArenaDeclRef.Global(globalVar))
        return globalVar
    }

    private func MonoLocation(loc: DebugLocation): DebugLocation {
        return if (driver.opts.enableCoverage) {
            DebugLocation(loc.GetAbsPath(), loc.GetFileID(), Position(), Position())
        } else { loc }
    }

    private func TranslateFuncParams(funcDecl: AstFuncDecl, fn: FuncId, cacheSourceParams!: Bool = true,
        imported!: Bool = false): Unit {
        let signature = types.ReadFunction(fn).signature
        let paramTys = ParamTypesOf(types, signature)
        let body = funcDecl.funcBody.getOrThrow()
        let params = body.paramLists[0].params
        let offset = if (HasImplicitThisParam(funcDecl)) { 1 } else { 0 }
        ArenaRequire(paramTys.size == params.size + offset, "parameter count mismatch: " + funcDecl.mangledName)
        driver.SetParameters(fn, Array<WireParameter>(paramTys.size, { i =>
            let name = types.InternString("%" + i.toString())
            if (i < offset) { return WireParameter(paramTys[i], name, types.InternString("this"), 0) }
            let param = params[i - offset]
            let loc = TranslateLocationWithoutScope(types, param.begin, param.end)
            if (cacheSourceParams) {
                if (let Some(decl) <- param.desugarDecl) { driver.pendingDefaultArgs.add((fn, UInt32(i), decl)) }
                if (!imported) { driver.globalCache.Set(param, ArenaDeclRef.Param(fn, UInt32(i))) }
            }
            WireParameter(paramTys[i], name, types.InternString(param.identifier.GetRawText()),
                types.EncodeFunctionLocation(if (cacheSourceParams) { loc } else { MonoLocation(loc) }))
        }))
    }

    private func TranslateFuncSignature(decl: AstFuncDecl): ChirTypeId {
        let ty = driver.chirType.TranslateType(FunctionSignatureNode(decl))
        return AdjustFuncType(decl, driver.RequireFuncType(ty))
    }

    private func AdjustFuncType(funcDecl: AstFuncDecl, funcTy: ChirTypeId, receiver!: Option<ChirTypeId> = None): ChirTypeId {
        if (!HasImplicitThisParam(funcDecl)) {
            return funcTy
        }
        let outerDecl = funcDecl.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR instance member function has no owner decl")
        let baseParams = ParamTypesOf(types, funcTy)
        let explicitParamCount = GetExplicitParamCount(funcDecl)
        let astTypeAlreadyHasThis = baseParams.size > explicitParamCount
        let params = ArrayList<ChirTypeId>()
        let ownerTy = receiver ?? driver.chirType.TranslateType(outerDecl)
        // Keep the declared receiver mode without --enable-local-mode too (see Translator.GetThisTypeWithModal):
        // otherwise imported mode overloads collapse into one vtable slot key.
        let receiverTy = types.WithModal(ownerTy, UInt8(ASTModal2CHIRModal(GetReceiverMode(funcDecl)).HashIndex()))
        params.add(AddRefIfFuncIsMutOrClass(receiverTy, funcDecl))
        var paramIndex: Int64 = if (astTypeAlreadyHasThis) { 1 } else { 0 }
        while (paramIndex < baseParams.size) {
            params.add(baseParams[paramIndex])
            paramIndex++
        }
        let retTy = if (ConstructorReturnsReceiver(funcDecl)) {
            params[0]
        } else if (funcDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
            types.GetUnitTy()
        } else {
            ReturnTypeOf(types, funcTy)
        }
        return types.WithModal(types.GetFuncTy(params.toArray(), retTy), types.ReadType(funcTy).modal)
    }

    private func HasImplicitThisParam(funcDecl: AstFuncDecl): Bool {
        return funcDecl.IsMemberDecl() && !funcDecl.TestAttr(AstAttribute.STATIC)
    }

    private func GetExplicitParamCount(funcDecl: AstFuncDecl): Int64 {
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                return body.paramLists[0].params.size
            }
        }
        return 0
    }

    private func AddRefIfFuncIsMutOrClass(thisTy: ChirTypeId, funcDecl: AstFuncDecl): ChirTypeId {
        if (IsRef(types, thisTy)) {
            return thisTy
        }
        if (IsClassOrArray(types, thisTy) || funcDecl.TestAnyAttr(AstAttribute.MUT, AstAttribute.CONSTRUCTOR)) {
            return types.GetRefTy(thisTy)
        }
        return thisTy
    }

    private func IsNativeEntry(funcDecl: AstFuncDecl): Bool {
        return if (driver.opts.enableCompileTest) { funcDecl.isTestEntry } else { funcDecl.isMainInvoke }
    }

    private func GetFuncKindFromAST(funcDecl: AstFuncDecl): FuncKind {
        if (funcDecl.isGetter) {
            return FuncKind.GETTER
        }
        if (funcDecl.isSetter) {
            return FuncKind.SETTER
        }
        if (funcDecl.IsFinalizer()) {
            return FuncKind.FINALIZER
        }
        if (funcDecl.TestAttr(AstAttribute.MAIN_ENTRY)) {
            return FuncKind.MAIN_ENTRY
        }
        // BCHIR uses MAIN_ENTRY to select the source main.
        if (IsNativeEntry(funcDecl)) {
            return FuncKind.NATIVE_ENTRY
        }
        if (funcDecl.TestAttr(AstAttribute.MACRO_FUNC)) {
            return FuncKind.MACRO_FUNC
        }
        if (funcDecl.TestAttr(AstAttribute.PRIMARY_CONSTRUCTOR)) {
            if (funcDecl.TestAttr(AstAttribute.IN_STRUCT)) {
                return FuncKind.PRIMAL_STRUCT_CONSTRUCTOR
            } else if (funcDecl.TestAttr(AstAttribute.IN_CLASSLIKE)) {
                return FuncKind.PRIMAL_CLASS_CONSTRUCTOR
            } else {
                CJC_ABORT()
            }
        } else if (funcDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
            if (funcDecl.TestAttr(AstAttribute.IN_STRUCT)) {
                return FuncKind.STRUCT_CONSTRUCTOR
            } else if (funcDecl.TestAttr(AstAttribute.IN_CLASSLIKE)) {
                return FuncKind.CLASS_CONSTRUCTOR
            } else {
                CJC_ABORT()
            }
        }
        if (funcDecl.TestAttr(AstAttribute.HAS_INITIAL)) {
            return FuncKind.DEFAULT_PARAMETER_FUNC
        }
        return FuncKind.DEFAULT
    }

    private func ApplyCStructLayoutAttrs(original: DefSlot, decl: AstDecl): DefSlot {
        var row = original
        row.isCStruct = true
        for (annotation in decl.GetAnnotationsOrNone() ?? return row) {
            if (annotation.kind != AstAnnotationKind.C) { continue }
            for (arg in annotation.args) {
                let expr = arg.expr ?? continue
                let name = arg.name.Val()
                if (name == "align" || name == "packed") {
                    let literal = (expr as AstLitConstExpr) ?? continue
                    let value = AstIntLiteral(literal.stringValue, AstTypeKind.TYPE_INT64).`Int64`()
                    if (!row.hasAlignment || row.alignment < value) { row.alignment = value }
                    row.hasAlignment = true
                    if (name == "packed") { row.isPacked = true }
                } else if (name.isEmpty()) {
                    if (let Some(refExpr) <- (expr as AstRefExpr)) {
                        if (refExpr.ref.identifier.Val() == "packed") { row.isPacked = true }
                    }
                }
            }
            break
        }
        return row
    }

    private func EffectiveMangledName(decl: AstDecl): String {
        if (let Some(name) <- EffectiveDefaultParamMangledName(decl)) {
            return name
        }
        if (!decl.mangledName.isEmpty()) {
            return decl.mangledName
        }
        if (!decl.rawMangleName.isEmpty()) {
            return decl.rawMangleName
        }
        if (decl.IsMemberDecl() && !decl.TestAttr(AstAttribute.IMPORTED)) {
            return EffectiveMemberMangledName(decl)
        }
        return decl.identifier.Val()
    }

    private func EffectiveMemberMangledName(decl: AstDecl): String {
        let outerDecl = decl.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR member declaration has no owner")
        return EffectiveMangledName(outerDecl) + "." + decl.identifier.Val()
    }

    func EffectiveRawMangledName(decl: AstDecl): String {
        if (let Some(rawName) <- EffectiveDefaultParamRawName(decl)) {
            return rawName
        }
        if (!decl.rawMangleName.isEmpty()) {
            return decl.rawMangleName
        }
        return EffectiveMangledName(decl)
    }

    private func EffectiveDefaultParamMangledName(decl: AstDecl): Option<String> {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            if (funcDecl.TestAttr(AstAttribute.HAS_INITIAL) && funcDecl.ownerFunc.isSome()) {
                if (ArenaStartsWith(funcDecl.mangledName,
                    ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_FUNC_PARA_INIT_PREFIX)) {
                    return Some(funcDecl.mangledName)
                }
                return Some(MangleDefaultParamFunction(funcDecl))
            }
        }
        return None
    }

    private func EffectiveDefaultParamRawName(decl: AstDecl): Option<String> {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            if (funcDecl.TestAttr(AstAttribute.HAS_INITIAL)) {
                if (let Some(owner) <- funcDecl.ownerFunc) {
                    if (!owner.rawMangleName.isEmpty()) {
                        return Some(owner.rawMangleName)
                    }
                    if (!owner.mangledName.isEmpty()) {
                        return Some(owner.mangledName)
                    }
                }
                return EffectiveDefaultParamMangledName(decl)
            }
        }
        return None
    }

    private func MangleDefaultParamFunction(funcDecl: AstFuncDecl): String {
        let owner = funcDecl.ownerFunc ??
            throw IllegalStateException("faithful AST2CHIR default parameter function has no owner")
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_FUNC_PARA_INIT_PREFIX +
            MangleDefaultParamOwner(owner) + ARENA_MANGLE_SUFFIX + MangleDefaultParamName(funcDecl.identifier.Val()) +
            ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + MangleFuncDeclParamTypes(funcDecl)
    }

    private func MangleDefaultParamOwner(owner: AstFuncDecl): String {
        let parts = ArrayList<AstDecl>()
        var outerDecl = owner.outerDecl
        while (let Some(outer) <- outerDecl) {
            parts.add(outer)
            outerDecl = outer.outerDecl
        }
        var idx = parts.size - 1
        var out = FaithfulMangleName(EffectivePackageName(owner))
        while (idx >= 0) {
            out += FaithfulMangleName(parts[idx].identifier.Val())
            idx--
        }
        out += FaithfulMangleName(owner.identifier.Val())
        out += ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + MangleFuncDeclParamTypes(owner)
        return out
    }

    private func MangleDefaultParamName(identifier: String): String {
        var name = identifier
        if (let Some(pos) <- identifier.indexOf(ARENA_MANGLE_DOT_PREFIX)) {
            name = identifier[0..pos]
        }
        return FaithfulMangleName(name)
    }

    private func MangleFuncDeclParamTypes(funcDecl: AstFuncDecl): String {
        let genericsTypeStack = MangleFuncDeclGenericsTypeStack(funcDecl)
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                return MangleFuncParamList(body.paramLists[0].params, genericsTypeStack)
            }
        }
        return ARENA_MANGLE_VOID_TY_SUFFIX
    }

    private func MangleFuncDeclGenericsTypeStack(funcDecl: AstFuncDecl): ArrayList<String> {
        let out = ArrayList<String>()
        if (let Some(generic) <- funcDecl.GetGeneric()) {
            for (param in generic.typeParameters) {
                if (let Some(paramAstTy) <- param.GetTy()) {
                    if (let Some(genericTy) <- (paramAstTy as AstGenericsTy)) {
                        out.add(genericTy.name)
                    }
                }
            }
        }
        return out
    }

    private func MangleFuncParamList(params: ArrayList<AstFuncParam>, genericsTypeStack: ArrayList<String>): String {
        if (params.isEmpty()) {
            return ARENA_MANGLE_VOID_TY_SUFFIX
        }
        var out = ""
        for (param in params) {
            out += FaithfulMangleType(driver.chirType.TranslateType(param), genericsTypeStack)
        }
        return out
    }

    func FaithfulMangleName(value: String): String {
        return value.size.toString() + value
    }

    private func FaithfulStripCangjiePrefix(value: String): String {
        if (ArenaStartsWith(value, ARENA_MANGLE_CANGJIE_PREFIX)) {
            return value[ARENA_MANGLE_CANGJIE_PREFIX.size..]
        }
        return value
    }

    private func FaithfulCustomTypeIdentifier(def: DefId): String {
        let identifier = types.ReadString(types.ReadDefinition(def).name)
        if (ArenaStartsWith(identifier, ARENA_MANGLE_AT_PREFIX)) {
            return identifier[ARENA_MANGLE_AT_PREFIX.size..]
        }
        return FaithfulStripCangjiePrefix(identifier)
    }

    private func FaithfulDecimalToManglingNumber(decimal: String): String {
        let base62Chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        var parsed: Int64 = 0
        var decimalIdx: Int64 = 0
        while (decimalIdx < decimal.size) {
            let byte = decimal[decimalIdx]
            if (byte < b'0' || byte > b'9') {
                return ""
            }
            parsed = parsed * 10 + Int64(byte - b'0')
            decimalIdx++
        }
        var num = parsed - 1
        if (num < 0) {
            return ARENA_MANGLE_WILDCARD_PREFIX
        }
        var out = if (num > 0) { "" } else { "0" }
        while (num > 0) {
            let idx = num % base62Chars.size
            out += base62Chars[idx..idx + 1]
            num /= base62Chars.size
        }
        return out + ARENA_MANGLE_WILDCARD_PREFIX
    }

    private func FaithfulPrimitiveTypeMangle(kind: TypeKind): String {
        return match (kind) {
            case TypeKind.TYPE_INT8 => "a"
            case TypeKind.TYPE_INT16 => "s"
            case TypeKind.TYPE_INT32 => "i"
            case TypeKind.TYPE_INT64 => "l"
            case TypeKind.TYPE_INT_NATIVE => "q"
            case TypeKind.TYPE_UINT8 => "h"
            case TypeKind.TYPE_UINT16 => "t"
            case TypeKind.TYPE_UINT32 => "j"
            case TypeKind.TYPE_UINT64 => "m"
            case TypeKind.TYPE_UINT_NATIVE => "r"
            case TypeKind.TYPE_FLOAT16 => "Dh"
            case TypeKind.TYPE_FLOAT32 => "f"
            case TypeKind.TYPE_FLOAT64 => "d"
            case TypeKind.TYPE_RUNE => "c"
            case TypeKind.TYPE_BOOLEAN => "b"
            case TypeKind.TYPE_UNIT => "u"
            case TypeKind.TYPE_NOTHING => "n"
            case TypeKind.TYPE_CSTRING => "k"
            case TypeKind.TYPE_VOID => "u"
            case _ => ""
        }
    }

    private func FaithfulMangleGenericType(genericTy: ChirTypeId, genericsTypeStack: ArrayList<String>): String {
        var idx = genericsTypeStack.size - 1
        while (idx >= 0) {
            if (genericsTypeStack[idx] == types.ReadString(UInt32(types.ReadType(genericTy).auxBits))) {
                return ARENA_MANGLE_GENERIC_TYPE_PREFIX + FaithfulDecimalToManglingNumber(idx.toString())
            }
            idx--
        }
        throw IllegalArgumentException("Using undeclared generic type: " + types.ReadString(UInt32(types.ReadType(genericTy).auxBits)))
    }

    private func FaithfulMangleType(ty: ChirTypeId, genericsTypeStack: ArrayList<String>): String {
        let primitive = FaithfulPrimitiveTypeMangle(types.ReadType(ty).typeKind)
        if (!primitive.isEmpty()) {
            return primitive
        }
        if (IsTuple(types, ty)) {
            let tupleTy = ty
            let items = TypeArgsOf(types, tupleTy)
            var out = ARENA_MANGLE_TUPLE_PREFIX + FaithfulDecimalToManglingNumber(items.size.toString())
            for (item in items) {
                out += FaithfulMangleType(item, genericsTypeStack)
            }
            return out + ARENA_MANGLE_SUFFIX
        }
        if (IsStruct(types, ty)) {
            let structTy = ty
            var out = ARENA_MANGLE_TYPE_STRUCT_PREFIX + FaithfulCustomTypeIdentifier(DefOf(types, structTy))
            for (arg in TypeArgsOf(types, structTy)) {
                out += FaithfulMangleType(arg, genericsTypeStack)
            }
            return out
        }
        if (IsEnum(types, ty)) {
            let enumTy = ty
            var out = ARENA_MANGLE_TYPE_ENUM_PREFIX + FaithfulCustomTypeIdentifier(DefOf(types, enumTy))
            for (arg in TypeArgsOf(types, enumTy)) {
                out += FaithfulMangleType(arg, genericsTypeStack)
            }
            return out
        }
        if (IsClass(types, ty)) {
            let classTy = ty
            var out = ARENA_MANGLE_TYPE_CLASS_PREFIX + FaithfulCustomTypeIdentifier(DefOf(types, classTy))
            for (arg in TypeArgsOf(types, classTy)) {
                out += FaithfulMangleType(arg, genericsTypeStack)
            }
            return out
        }
        if (IsFunc(types, ty)) {
            let funcTy = ty
            var out = if (IsCFunc(types, funcTy)) { ARENA_MANGLE_CFUNC_PREFIX } else {
                ARENA_MANGLE_GENERAL_FUNC_PREFIX
            }
            out += FaithfulMangleType(ReturnTypeOf(types, funcTy), genericsTypeStack)
            let params = ParamTypesOf(types, funcTy)
            if (params.isEmpty()) {
                return out + ARENA_MANGLE_VOID_TY_SUFFIX + ARENA_MANGLE_SUFFIX
            }
            for (param in params) {
                out += FaithfulMangleType(param, genericsTypeStack)
            }
            return out + ARENA_MANGLE_SUFFIX
        }
        if (IsRawArray(types, ty)) {
            let rawArrayTy = ty
            return ARENA_MANGLE_TYPE_ARRAY_PREFIX + FaithfulDecimalToManglingNumber(types.ReadType(rawArrayTy).auxBits.toString()) +
                FaithfulMangleType(ElementTypeOf(types, rawArrayTy), genericsTypeStack)
        }
        if (IsRef(types, ty)) {
            let refTy = ty
            return FaithfulMangleType(ElementTypeOf(types, refTy), genericsTypeStack)
        }
        if (IsVArray(types, ty)) {
            let varrayTy = ty
            return ARENA_MANGLE_VARRAY_PREFIX + FaithfulDecimalToManglingNumber(types.ReadType(varrayTy).auxBits.toString()) +
                FaithfulMangleType(ElementTypeOf(types, varrayTy), genericsTypeStack)
        }
        if (IsCPointer(types, ty)) {
            let pointerTy = ty
            return ARENA_MANGLE_POINTER_PREFIX + FaithfulMangleType(ElementTypeOf(types, pointerTy), genericsTypeStack)
        }
        if (IsGeneric(types, ty)) {
            let genericTy = ty
            return FaithfulMangleGenericType(genericTy, genericsTypeStack)
        }
        if (IsBox(types, ty)) {
            let boxTy = ty
            return ARENA_MANGLE_TYPE_CLASS_PREFIX + FaithfulMangleName("Box") +
                FaithfulMangleType(ElementTypeOf(types, boxTy), genericsTypeStack)
        }
        if (IsThis(types, ty)) {
            let thisTy = ty
            return ARENA_MANGLE_TYPE_CLASS_PREFIX + FaithfulMangleName(ArenaTypeName(types, thisTy))
        }
        return FaithfulMangleName(ArenaTypeName(types, ty))
    }

    private func EffectiveFunctionIdentifier(funcDecl: AstFuncDecl): String {
        return EffectiveMangledName(funcDecl)
    }

    private func EffectiveFunctionRawName(funcDecl: AstFuncDecl): String {
        return EffectiveRawMangledName(funcDecl)
    }

    private func EffectiveFunctionSrcIdentifier(funcDecl: AstFuncDecl): String {
        let identifier = funcDecl.identifier.Val()
        return if (identifier.isEmpty() && funcDecl.TestAttr(AstAttribute.MAIN_ENTRY)) { "main" } else { identifier }
    }

    func EffectivePackageName(decl: AstDecl): String {
        if (!decl.fullPackageName.isEmpty()) {
            return decl.fullPackageName
        }
        return arena.name
    }
}

// Specific and imported declarations are still exposed through cold function shells.
