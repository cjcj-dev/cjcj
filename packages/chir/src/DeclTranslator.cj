package cjcj::chir

import cjcj::basic.Linkage as BasicLinkage
import cjcj::ast.{GetReceiverMode, HasLocalModifier, MonoItem}
import cjcj::ast.TokenKind as SourceTokenKind
import cjcj::option.GlobalOptions
import cjcj::option.OSType
import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.ASTKindName
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.AttributePack as AstAttributePack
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
import cjcj::utils.{CFFI_FUNC_SUFFIX, CJC_ABORT, CJC_ASSERT, STATIC_INIT_FUNC}

private let ARENA_USER_MAIN_MANGLED_NAME: String = "user.main"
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
private func ArenaBuildAttr(attrs: AstAttributePack): AttributeInfo {
    let attrInfo = AttributeInfo()
    if (attrs.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) { attrInfo.Enable(Attribute.GENERIC_INSTANTIATED) }
    if (attrs.TestAttr(AstAttribute.STATIC)) { attrInfo.Enable(Attribute.STATIC) }
    if (attrs.TestAttr(AstAttribute.FOREIGN)) { attrInfo.Enable(Attribute.FOREIGN) }
    if (attrs.TestAttr(AstAttribute.MUT)) { attrInfo.Enable(Attribute.MUT) }
    if (attrs.TestAttr(AstAttribute.INTERNAL)) { attrInfo.Enable(Attribute.INTERNAL) }
    if (attrs.TestAttr(AstAttribute.PUBLIC)) { attrInfo.Enable(Attribute.PUBLIC) }
    if (attrs.TestAttr(AstAttribute.PRIVATE)) { attrInfo.Enable(Attribute.PRIVATE) }
    if (attrs.TestAttr(AstAttribute.PROTECTED)) { attrInfo.Enable(Attribute.PROTECTED) }
    if (attrs.TestAttr(AstAttribute.ABSTRACT)) { attrInfo.Enable(Attribute.ABSTRACT) }
    if (attrs.TestAttr(AstAttribute.OPEN)) { attrInfo.Enable(Attribute.VIRTUAL) }
    if (attrs.TestAttr(AstAttribute.OVERRIDE)) { attrInfo.Enable(Attribute.OVERRIDE) }
    if (attrs.TestAttr(AstAttribute.REDEF)) { attrInfo.Enable(Attribute.REDEF) }
    if (attrs.TestAttr(AstAttribute.SEALED)) { attrInfo.Enable(Attribute.SEALED) }
    if (attrs.TestAttr(AstAttribute.OPERATOR)) { attrInfo.Enable(Attribute.OPERATOR) }
    if (attrs.TestAttr(AstAttribute.COMPILER_ADD)) { attrInfo.Enable(Attribute.COMPILER_ADD) }
    if (attrs.TestAttr(AstAttribute.IMPLICIT_ADD)) { attrInfo.Enable(Attribute.NO_DEBUG_INFO) }
    if (attrs.TestAttr(AstAttribute.GENERIC)) { attrInfo.Enable(Attribute.GENERIC) }
    if (attrs.TestAttr(AstAttribute.IMPORTED)) { attrInfo.Enable(Attribute.IMPORTED) }
    if (attrs.TestAttr(AstAttribute.NO_REFLECT_INFO)) { attrInfo.Enable(Attribute.NO_REFLECT_INFO) }
    if (attrs.TestAttr(AstAttribute.COMMON)) { attrInfo.Enable(Attribute.COMMON) }
    if (attrs.TestAttr(AstAttribute.SPECIFIC)) { attrInfo.Enable(Attribute.SPECIFIC) }
    if (attrs.TestAttr(AstAttribute.JAVA_FOREIGN)) { attrInfo.Enable(Attribute.JAVA_FOREIGN) }
    if (attrs.TestAttr(AstAttribute.OBJ_C_FOREIGN)) { attrInfo.Enable(Attribute.OBJ_C_FOREIGN) }
    if (attrs.TestAttr(AstAttribute.UNSAFE)) { attrInfo.Enable(Attribute.UNSAFE) }
    if (attrs.TestAttr(AstAttribute.DOES_NOT_THROW)) { attrInfo.Enable(Attribute.DOES_NOT_THROW) }
    if (attrs.TestAttr(AstAttribute.OBJ_C_EXPORT)) { attrInfo.Enable(Attribute.OBJ_C_EXPORT) }
    return attrInfo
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
private func ArenaSetGlobalVarLinkageType(value: GlobalValue, decl: AstVarDecl, isLiftedLocalConst: Bool, isWin: Bool): Unit {
    if (isLiftedLocalConst) {
        value.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        return
    }
    if (decl.isConst && !isWin) {
        value.SetLinkTypeInfo(BasicLinkage.WEAK_ODR)
        return
    }
    value.SetLinkTypeInfo(decl.linkage)
}

struct DeclTranslator {
    private let driver: ArenaAST2CHIR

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
        for ((param, decl) in driver.pendingDefaultArgs) {
            driver.globalCache.Get(decl).AsFunction().getOrThrow().SetParamDftValHostParam(param)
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
        let loc = TranslateLocationWithoutScope(driver.builder.context, decl.begin, decl.end)
        let packageName = if (let Some(genericDecl) <- decl.genericDecl) {
            genericDecl.fullPackageName
        } else {
            decl.fullPackageName
        }
        let identifier = decl.mangledName
        let srcIdentifier = decl.identifier.Val()
        var uniqueDecl: Option<AstDecl> = None
        var customTypeDef = driver.TryGetDeserialized<CustomTypeDef>(decl)
        if (let Some(def) <- customTypeDef) {
            def.SetDebugLocation(loc)
        }
        match (decl.astKind) {
            case ASTKind.STRUCT_DECL =>
                if (customTypeDef.isNone()) {
                    customTypeDef = driver.builder.CreateStruct(loc, srcIdentifier, identifier, packageName, isImported)
                }
                if (let Some(unique) <- (driver.RequireAstTy(decl) as AstStructTy).getOrThrow().decl) {
                    uniqueDecl = unique as AstDecl
                }
            case ASTKind.CLASS_DECL | ASTKind.INTERFACE_DECL =>
                if (customTypeDef.isNone()) {
                    customTypeDef = driver.builder.CreateClass(loc, srcIdentifier, identifier, packageName,
                        decl.astKind == ASTKind.CLASS_DECL, isImported)
                }
                if (let Some(unique) <- (driver.RequireAstTy(decl) as AstClassLikeTy).getOrThrow().commonDecl) {
                    uniqueDecl = unique as AstDecl
                }
            case ASTKind.ENUM_DECL =>
                if (customTypeDef.isNone()) {
                    let enumDecl = (decl as AstEnumDecl).getOrThrow()
                    customTypeDef = driver.builder.CreateEnum(loc, srcIdentifier, identifier, packageName, isImported,
                        enumDecl.hasEllipsis)
                }
                if (let Some(unique) <- (driver.RequireAstTy(decl) as AstEnumTy).getOrThrow().decl) {
                    uniqueDecl = unique as AstDecl
                }
            case ASTKind.EXTEND_DECL =>
                if (customTypeDef.isNone()) {
                    customTypeDef = driver.builder.CreateExtend(loc, identifier, packageName, isImported,
                        GetGenericParamType(decl))
                }
            case _ =>
                throw IllegalArgumentException(
                    "faithful AST2CHIR CreateCustomTypeDef expected nominal decl, got ${ASTKindName(decl.astKind)}")
        }
        let def = customTypeDef.getOrThrow()
        if (driver.kind == IncreKind.INCR && decl.TestAttr(AstAttribute.GENERIC_INSTANTIATED) &&
            !decl.toBeCompiled) {
            def.EnableAttr(Attribute.NON_RECOMPILE)
        }
        if (!def.TestAttr(Attribute.DESERIALIZED)) {
            ApplyDeclAttrs(def, decl)
            if (decl.TestAttr(AstAttribute.IS_ANNOTATION)) {
                driver.classDeclWithAnnotation.add(((decl as AstClassDecl).getOrThrow(),
                    (def as ClassDef).getOrThrow()))
            }
        }
        driver.MaybeSetCoreBuiltinClassTy(def)
        driver.chirType.SetGlobalNominalCache(decl, def)
        if (let Some(unique) <- uniqueDecl) {
            if (unique != decl) {
                driver.chirType.SetGlobalNominalCache(unique, def)
            }
        }
        if (decl.TestAttr(AstAttribute.COMMON) && !decl.TestAttr(AstAttribute.FROM_COMMON_PART)) {
            // CJO encodes platform specifics as COMMON + COMMON_WITH_DEFAULT.
            // Only imported extends recover SPECIFIC; class dispatch must retain COMMON.
            if (isImported && decl.astKind == ASTKind.EXTEND_DECL &&
                decl.TestAttr(AstAttribute.COMMON_WITH_DEFAULT)) {
                def.EnableAttr(Attribute.SPECIFIC)
                def.DisableAttr(Attribute.COMMON)
            } else {
                def.EnableAttr(Attribute.COMMON)
            }
        }
        if (decl.TestAttr(AstAttribute.SPECIFIC)) {
            def.EnableAttr(Attribute.SPECIFIC)
            def.DisableAttr(Attribute.COMMON)
        }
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

    private func SetFuncAttributeAndLinkageType(funcDecl: AstFuncDecl, fn: Function): Unit {
        fn.AppendAttributeInfo(ArenaBuildAttr(funcDecl.GetAttrs()))
        if (HasLocalModifier(funcDecl, SourceTokenKind.EXCLAVE)) { fn.EnableAttr(Attribute.EXCLAVE) }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_HEAP_ALLOC)) { fn.EnableAttr(Attribute.NO_HEAP_ALLOC) }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_WRITE_BARRIER)) { fn.EnableAttr(Attribute.NO_WRITE_BARRIER) }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_WRITE_BARRIER_REC)) {
            fn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_STACK_GROW)) { fn.EnableAttr(Attribute.NO_STACK_GROW) }
        if (funcDecl.HasAnno(AstAnnotationKind.SYSTEM_STACK)) { fn.EnableAttr(Attribute.SYSTEM_STACK) }
        if (funcDecl.isConst) {
            fn.EnableAttr(Attribute.CONST)
        }
        if (IsLocalConstFuncInStaticMember(funcDecl)) {
            fn.DisableAttr(Attribute.STATIC)
        }
        if (ArenaIsStaticInit(funcDecl)) {
            fn.DisableAttr(Attribute.STATIC)
            fn.DisableAttr(Attribute.PRIVATE)
            fn.EnableAttr(Attribute.INTERNAL)
        }
        if (driver.kind == IncreKind.INCR && !funcDecl.toBeCompiled) {
            fn.EnableAttr(Attribute.NON_RECOMPILE)
            fn.EnableAttr(Attribute.IMPORTED)
        }
        if (funcDecl.TestAttr(AstAttribute.IN_EXTEND) || funcDecl.TestAttr(AstAttribute.UNSAFE) ||
            funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED) || !funcDecl.TestAttr(AstAttribute.PUBLIC)) {
            fn.EnableAttr(Attribute.NO_REFLECT_INFO)
        }
        if (funcDecl.TestAttr(AstAttribute.MAIN_ENTRY) || funcDecl.mangledName == ARENA_USER_MAIN_MANGLED_NAME ||
            ArenaStartsWith(funcDecl.mangledName, "rt$")) {
            fn.EnableAttr(Attribute.NO_INLINE)
        }
        if (funcDecl.TestAttr(AstAttribute.FOREIGN)) {
            fn.EnableAttr(Attribute.IMPORTED)
        }
        fn.SetLinkTypeInfo(ArenaGetFuncLinkage(driver.opts, funcDecl))
        fn.SetFuncKind(GetFuncKindFromAST(funcDecl))
        fn.SetFastNative(funcDecl.isFastNative)
    }

    func CreateMonoFunction(item: MonoItem): Function {
        let decl = driver.RequireFuncDecl(item.genericDecl)
        let receiver = item.ownerMono.map({ owner => driver.chirType.TranslateType(owner.instTy) })
        let sig = AdjustFuncType(decl, driver.RequireFuncType(driver.chirType.TranslateType(item.instTy)), receiver: receiver)
        let fn = driver.builder.CreateFunction(sig, item.mangledName, srcCodeIdentifier: EffectiveFunctionSrcIdentifier(decl),
            rawMangledName: item.mangledName, packageName: GetNameOfDefinedPackage(decl))
        fn.SetDebugLocation(MonoLocation(TranslateLocationWithoutScope(driver.builder.context, decl.begin, decl.end)))
        SetFuncAttributeAndLinkageType(decl, fn)
        if (item.isConst) { fn.EnableAttr(Attribute.CONST) }
        fn.DisableAttr(Attribute.GENERIC)
        fn.DisableAttr(Attribute.IMPORTED)
        fn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        fn.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        fn.EnableAttr(Attribute.NO_REFLECT_INFO)
        if (let Some(source) <- driver.ChIRFunction(decl)) {
            fn.SetGenericDecl(source)
            if (let Some(parent) <- source.GetParentCustomTypeDef()) { parent.AddMethod(fn) }
        }
        if (!decl.TestAttr(AstAttribute.ABSTRACT)) { fn.InitBody(driver.builder.CreateBlockGroup(fn)) }
        TranslateFuncParams(decl, fn, cacheSourceParams: false)
        return fn
    }

    private func CreateFuncSignatureAndSetGlobalCache(funcDecl: AstFuncDecl): Unit {
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            TranslateFunctionGenericUpperBounds(funcDecl)
        }
        if (driver.kind == IncreKind.INCR && !funcDecl.toBeCompiled && !driver.IsSrcCodeImportedGlobalDecl(funcDecl)) {
            CreatePseudoImportedFuncSignatureAndSetGlobalCache(funcDecl)
            return
        }
        if (let Some(fn) <- driver.TryGetDeserialized<Function>(funcDecl)) {
            if (funcDecl.TestAttr(AstAttribute.SPECIFIC)) {
                ResetSpecificFunc(funcDecl, fn)
            }
            driver.globalCache.Set(funcDecl, fn)
            if (let Some(file) <- funcDecl.curFile) {
                fn.SetFeatures(file.GetFeatures())
            }
            return
        }
        let funcTy = AdjustFuncType(funcDecl, driver.RequireFuncType(driver.chirType.TranslateType(funcDecl)))
        var mangledName = EffectiveFunctionIdentifier(funcDecl)
        if (funcDecl.TestAttr(AstAttribute.NO_MANGLE) && funcTy.IsCFunc()) {
            mangledName += CFFI_FUNC_SUFFIX
        }
        let fn = driver.builder.CreateFunction(funcTy, mangledName,
            srcCodeIdentifier: EffectiveFunctionSrcIdentifier(funcDecl), rawMangledName: EffectiveFunctionRawName(funcDecl),
            packageName: GetNameOfDefinedPackage(funcDecl))
        fn.SetDebugLocation(TranslateLocationWithoutScope(driver.builder.context, funcDecl.begin, funcDecl.end))
        driver.AttachFunctionGenericParams(funcDecl, fn)
        if (funcDecl.TestAttr(AstAttribute.COMMON)) {
            fn.EnableAttr(Attribute.COMMON)
            if (driver.OutputCHIR() && !funcDecl.TestAttr(AstAttribute.COMMON_WITH_DEFAULT)) {
                fn.EnableAttr(Attribute.SKIP_ANALYSIS)
            }
        }
        if (!funcDecl.TestAttr(AstAttribute.ABSTRACT)) {
            let body = driver.builder.CreateBlockGroup(fn)
            fn.InitBody(body)
        }
        SetFuncAttributeAndLinkageType(funcDecl, fn)
        TranslateFuncParams(funcDecl, fn)
        driver.globalCache.Set(funcDecl, fn)
        if (funcDecl.TestAttr(AstAttribute.GLOBAL) &&
            !funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            let translator = driver.CreateNominalTranslator()
            translator.CreateAnnoFactoryFuncsForFuncDecl(funcDecl, None)
        }
    }

    private func CreatePseudoImportedFuncSignatureAndSetGlobalCache(funcDecl: AstFuncDecl): Unit {
        let funcTy = AdjustFuncType(funcDecl, driver.RequireFuncType(driver.chirType.TranslateType(funcDecl)))
        let fn = driver.builder.CreateFunction(funcTy, funcDecl.mangledName, srcCodeIdentifier: funcDecl.identifier.Val(),
            rawMangledName: funcDecl.rawMangleName, packageName: funcDecl.fullPackageName)
        driver.AttachFunctionGenericParams(funcDecl, fn)
        fn.EnableAttr(Attribute.IMPORTED)
        SetFuncAttributeAndLinkageType(funcDecl, fn)
        if (HasImplicitThisParam(funcDecl)) {
            let thisParam = driver.builder.CreateParameter(funcTy.GetParamType(0), INVALID_LOCATION, fn)
            thisParam.SetSrcCodeIdentifier("this")
        }
        let body = funcDecl.funcBody ??
            throw IllegalStateException("faithful pseudo imported function has no body")
        CJC_ASSERT(body.paramLists.size == 1)
        let params = body.paramLists[0].params
        let offset = if (HasImplicitThisParam(funcDecl)) { 1 } else { 0 }
        for (i in 0..params.size) {
            let param = params[i]
            let paramTy = funcTy.GetParamType(i + offset)
            let paramLoc = TranslateLocationWithoutScope(driver.builder.context, param.begin, param.end)
            let chirParam = driver.builder.CreateParameter(paramTy, paramLoc, fn)
            if (let Some(decl) <- param.desugarDecl) { driver.pendingDefaultArgs.add((chirParam, decl)) }
            chirParam.SetSrcCodeIdentifier(param.identifier.GetRawText())
        }
        driver.globalCache.Set(funcDecl, fn)
    }

    private func CreateImportedFuncSignatureAndSetGlobalCache(funcDecl: AstFuncDecl): Unit {
        if (let Some(fn) <- driver.TryGetDeserialized<Function>(funcDecl)) {
            ConvertImportedFunctionType(fn, funcDecl)
            driver.globalCache.Set(funcDecl, fn)
            fn.SetDebugLocation(GetDeclLoc(driver.builder.context, funcDecl))
            return
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            TranslateFunctionGenericUpperBounds(funcDecl)
        }
        let funcTy = AdjustFuncType(funcDecl, driver.RequireFuncType(driver.chirType.TranslateType(funcDecl)))
        let fn = driver.builder.CreateFunction(funcTy, EffectiveMangledName(funcDecl),
            srcCodeIdentifier: funcDecl.identifier.Val(), rawMangledName: EffectiveRawMangledName(funcDecl),
            packageName: EffectivePackageName(funcDecl))
        fn.SetDebugLocation(TranslateLocationWithoutScope(driver.builder.context, funcDecl.begin, funcDecl.end))
        driver.AttachFunctionGenericParams(funcDecl, fn)
        fn.EnableAttr(Attribute.IMPORTED)
        SetFuncAttributeAndLinkageType(funcDecl, fn)
        if (HasImplicitThisParam(funcDecl)) {
            let thisParam = driver.builder.CreateParameter(funcTy.GetParamType(0), INVALID_LOCATION, fn)
            thisParam.SetSrcCodeIdentifier("this")
        }
        let body = funcDecl.funcBody ??
            throw IllegalStateException("faithful imported function has no body")
        CJC_ASSERT(!body.paramLists.isEmpty())
        let params = body.paramLists[0].params
        let offset = if (HasImplicitThisParam(funcDecl)) { 1 } else { 0 }
        for (i in 0..params.size) {
            let param = params[i]
            let paramTy = funcTy.GetParamType(i + offset)
            let paramLoc = TranslateLocationWithoutScope(driver.builder.context, param.begin, param.end)
            let chirParam = driver.builder.CreateParameter(paramTy, paramLoc, fn)
            if (let Some(decl) <- param.desugarDecl) { driver.pendingDefaultArgs.add((chirParam, decl)) }
            chirParam.SetSrcCodeIdentifier(param.identifier.GetRawText())
        }
        driver.globalCache.Set(funcDecl, fn)
    }

    private func ConvertImportedFunctionType(fn: Function, funcDecl: AstFuncDecl): Unit {
        let funcTy = AdjustFuncType(funcDecl, driver.RequireFuncType(driver.chirType.TranslateType(funcDecl)))
        if (fn.GetFuncType().getOrThrow() == funcTy) {
            return
        }
        let replaceTable = fn.GetFuncType().getOrThrow().CalculateGenericTyMapping(funcTy)[1]
        driver.ConvertImportedCommonTypes(fn, replaceTable)
        SubstituteFunctionDeclarationTypes(fn, replaceTable, driver.builder)
    }

    private func ResetSpecificFunc(funcDecl: AstFuncDecl, fn: Function): Unit {
        driver.DiscardCommonBody(fn)
        fn.DestroyFuncBody()
        if (!funcDecl.TestAttr(AstAttribute.ABSTRACT)) {
            let body = driver.builder.CreateBlockGroup(fn)
            fn.InitBody(body)
            fn.DisableAttr(Attribute.ABSTRACT)
        }
        fn.SetDebugLocation(TranslateLocationWithoutScope(driver.builder.context, funcDecl.begin, funcDecl.end))
        SetFuncAttributeAndLinkageType(funcDecl, fn)
        fn.EnableAttr(Attribute.SPECIFIC)
        fn.DisableAttr(Attribute.COMMON)
        fn.DisableAttr(Attribute.SKIP_ANALYSIS)

        let newGenericParamTys = GetGenericParamType(funcDecl)
        let oldGenericParamTys = fn.GetGenericTypeParams()
        if (oldGenericParamTys.isEmpty()) {
            return
        }
        CJC_ASSERT(newGenericParamTys.size == oldGenericParamTys.size)
        let replaceTable = HashMap<GenericType, Type>()
        var idx: Int64 = 0
        while (idx < oldGenericParamTys.size) {
            if (oldGenericParamTys[idx] != newGenericParamTys[idx]) {
                replaceTable[oldGenericParamTys[idx]] = newGenericParamTys[idx]
            }
            idx++
        }
        if (replaceTable.isEmpty()) {
            return
        }
        SubstituteFunctionDeclarationTypes(fn, replaceTable, driver.builder)
    }

    private func GetGenericParamType(funcDecl: AstFuncDecl): ArrayList<GenericType> {
        let genericParamTys = ArrayList<GenericType>()
        if (!funcDecl.TestAttr(AstAttribute.GENERIC)) {
            return genericParamTys
        }
        let funcBody = funcDecl.funcBody ??
            throw IllegalStateException("faithful generic function has no body")
        let generic = funcBody.generic ??
            throw IllegalStateException("faithful generic function has no generic parameters")
        for (genericTy in generic.typeParameters) {
            genericParamTys.add((driver.chirType.TranslateType(genericTy) as GenericType).getOrThrow())
        }
        return genericParamTys
    }

    private func GetGenericParamType(decl: AstDecl): ArrayList<GenericType> {
        let genericParamTys = ArrayList<GenericType>()
        if (!decl.TestAttr(AstAttribute.GENERIC)) {
            return genericParamTys
        }
        let generic = decl.GetGeneric().getOrThrow()
        for (genericTy in generic.typeParameters) {
            genericParamTys.add((driver.chirType.TranslateType(genericTy) as GenericType).getOrThrow())
        }
        return genericParamTys
    }

    private func CreateImportedValueSignatureAndSetGlobalCache(varDecl: AstVarDecl): Unit {
        if (let Some(globalVar) <- driver.TryGetDeserialized<GlobalVar>(varDecl)) {
            driver.globalCache.Set(varDecl, globalVar)
            return
        }
        let varTy = driver.chirType.TranslateType(varDecl)
        let globalVar = driver.builder.CreateGlobalVar(driver.builder.context.GetRefTy(varTy), EffectiveMangledName(varDecl),
            srcCodeIdentifier: varDecl.identifier.Val(), rawMangledName: EffectiveRawMangledName(varDecl),
            packageName: EffectivePackageName(varDecl))
        globalVar.EnableAttr(Attribute.IMPORTED)
        ApplyDeclAttrs(globalVar, varDecl)
        if (varDecl.IsConst()) {
            globalVar.EnableAttr(Attribute.CONST)
        }
        driver.globalCache.Set(varDecl, globalVar)
    }

    private func CreateGlobalVarSignature(decls: ArrayList<AstDecl>, isLocalConst!: Bool = false): Unit {
        let translator = driver.CreateNominalTranslator()
        for (decl in decls) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                let globalVar = CreateAndCacheGlobalVar(varDecl, isLocalConst: isLocalConst)
                if (globalVar.TestAttr(Attribute.STATIC)) {
                    continue
                }
                let annoInfo = translator.CreateAnnoFactoryFuncSig(decl, None)
                if (annoInfo.IsAvailable()) {
                    globalVar.SetAnnoInfo(annoInfo)
                }
            } else if (let Some(varWithPattern) <- (decl as AstVarWithPatternDecl)) {
                let varDecls = ArrayList<AstVarDecl>()
                FlattenGlobalVarWithPatternDecl(driver.RequirePattern(varWithPattern.irrefutablePattern,
                    "global var-with-pattern pattern"), varDecls)
                for (varDecl in varDecls) {
                    let globalVar = CreateAndCacheGlobalVar(varDecl, isLocalConst: isLocalConst)
                    let annoInfo = translator.CreateAnnoFactoryFuncSig(decl, None)
                    if (annoInfo.IsAvailable()) {
                        CJC_ASSERT(!globalVar.TestAttr(Attribute.STATIC))
                        globalVar.SetAnnoInfo(annoInfo)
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

    private func CreateAndCacheGlobalVar(decl: AstVarDecl, isLocalConst!: Bool = false): GlobalVar {
        if (let Some(globalVar) <- driver.TryGetDeserialized<GlobalVar>(decl)) {
            driver.globalCache.Set(decl, globalVar)
            globalVar.SetDebugLocation(GetDeclLoc(driver.builder.context, decl))
            return globalVar
        }
        let loc = TranslateLocationWithoutScope(driver.builder.context, decl.begin, decl.end)
        let varTy = driver.chirType.TranslateType(decl)
        let globalVar = driver.builder.CreateGlobalVar(driver.builder.context.GetRefTy(varTy), EffectiveMangledName(decl),
            srcCodeIdentifier: decl.identifier.Val(), rawMangledName: EffectiveRawMangledName(decl),
            packageName: EffectivePackageName(decl))
        if (driver.kind == IncreKind.INCR && !driver.WillCompile(decl) && !driver.IsSrcCodeImportedGlobalDecl(decl)) {
            globalVar.EnableAttr(Attribute.IMPORTED)
        } else {
            globalVar.SetDebugLocation(loc)
            if (isLocalConst) {
                globalVar.EnableAttr(Attribute.COMPILER_ADD)
            }
        }
        if (driver.kind == IncreKind.INCR && !driver.WillCompile(decl)) {
            globalVar.EnableAttr(Attribute.NON_RECOMPILE)
        }
        globalVar.SetDebugLocationInfoForWarning(GetDeclLoc(driver.builder.context, decl))
        globalVar.AppendAttributeInfo(BuildVarDeclAttr(decl))
        ArenaSetGlobalVarLinkageType(globalVar, decl, isLocalConst, driver.opts.target.os == OSType.WINDOWS)
        if (decl.IsConst()) {
            globalVar.EnableAttr(Attribute.CONST)
        }
        if (decl.TestAttr(AstAttribute.COMMON)) {
            globalVar.EnableAttr(Attribute.COMMON)
        }
        driver.globalCache.Set(decl, globalVar)
        return globalVar
    }

    private func MonoLocation(loc: DebugLocation): DebugLocation {
        return if (driver.opts.enableCoverage) {
            DebugLocation(loc.GetAbsPath(), loc.GetFileID(), Position(), Position())
        } else { loc }
    }

    private func TranslateFuncParams(funcDecl: AstFuncDecl, fn: Function, cacheSourceParams!: Bool = true): Unit {
        let funcTy = fn.GetFuncType() ??
            throw IllegalStateException("faithful AST2CHIR function has no FuncType: ${fn.GetIdentifier()}")
        let paramTys = funcTy.GetParamTypes()
        let paramLoc = ArrayList<DebugLocation>()
        let paramSrcCodeIdentifiers = ArrayList<String>()
        if (HasImplicitThisParam(funcDecl)) {
            paramLoc.add(INVALID_LOCATION)
            paramSrcCodeIdentifiers.add("this")
        }
        let body = funcDecl.funcBody ??
            throw IllegalStateException("faithful AST2CHIR function has no body: ${fn.GetIdentifier()}")
        if (body.paramLists.isEmpty()) {
            throw IllegalStateException("faithful AST2CHIR function has no parameter list: ${fn.GetIdentifier()}")
        }
        for (param in body.paramLists[0].params) {
            let loc = TranslateLocationWithoutScope(driver.builder.context, param.begin, param.end)
            paramLoc.add(if (cacheSourceParams) { loc } else { MonoLocation(loc) })
            paramSrcCodeIdentifiers.add(param.identifier.GetRawText())
        }
        if (paramTys.size != paramLoc.size || paramTys.size != paramSrcCodeIdentifiers.size) {
            throw IllegalStateException("faithful AST2CHIR function parameter count mismatch: ${fn.GetIdentifier()}")
        }
        var paramIndex: Int64 = 0
        while (paramIndex < paramTys.size) {
            let parameter = driver.builder.CreateParameter(paramTys[paramIndex], paramLoc[paramIndex], fn)
            parameter.SetSrcCodeIdentifier(paramSrcCodeIdentifiers[paramIndex])
            let astIndex = paramIndex - (paramTys.size - body.paramLists[0].params.size)
            if (cacheSourceParams && astIndex >= 0 && (let Some(decl) <- body.paramLists[0].params[astIndex].desugarDecl)) {
                driver.pendingDefaultArgs.add((parameter, decl))
            }
            paramIndex++
        }
        if (!cacheSourceParams) { return }
        let offset: Int64 = if (HasImplicitThisParam(funcDecl)) { 1 } else { 0 }
        var explicitIndex: Int64 = 0
        for (param in body.paramLists[0].params) {
            driver.globalCache.Set(param, fn.GetParam(explicitIndex + offset))
            explicitIndex++
        }
    }

    private func AdjustFuncType(funcDecl: AstFuncDecl, funcTy: FuncType, receiver!: Option<Type> = None): FuncType {
        if (!HasImplicitThisParam(funcDecl)) {
            return funcTy
        }
        let outerDecl = funcDecl.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR instance member function has no owner decl")
        let baseParams = funcTy.GetParamTypes()
        let explicitParamCount = GetExplicitParamCount(funcDecl)
        let astTypeAlreadyHasThis = baseParams.size > explicitParamCount
        let params = ArrayList<Type>()
        let ownerTy = receiver ?? driver.chirType.TranslateType(outerDecl)
        // Keep the declared receiver mode without --enable-local-mode too (see Translator.GetThisTypeWithModal):
        // otherwise imported mode overloads collapse into one vtable slot key.
        let receiverTy = driver.builder.WithModal(ownerTy, ASTModal2CHIRModal(GetReceiverMode(funcDecl)))
        params.add(AddRefIfFuncIsMutOrClass(receiverTy, funcDecl))
        var paramIndex: Int64 = if (astTypeAlreadyHasThis) { 1 } else { 0 }
        while (paramIndex < baseParams.size) {
            params.add(baseParams[paramIndex])
            paramIndex++
        }
        let retTy = if (ConstructorReturnsReceiver(funcDecl)) {
            params[0]
        } else if (funcDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
            driver.builder.context.GetUnitTy()
        } else {
            funcTy.GetReturnType()
        }
        return driver.builder.context.GetFuncTy(params, retTy)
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

    private func AddRefIfFuncIsMutOrClass(thisTy: Type, funcDecl: AstFuncDecl): Type {
        if (thisTy.IsRef()) {
            return thisTy
        }
        if (thisTy.IsClassOrArray() || funcDecl.TestAnyAttr(AstAttribute.MUT, AstAttribute.CONSTRUCTOR)) {
            return driver.builder.context.GetRefTy(thisTy)
        }
        return thisTy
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

    private func ApplyDeclAttrs(target: Base, decl: AstDecl): Unit {
        target.AppendAttributeInfo(ArenaBuildAttr(decl.GetAttrs()))
        if (decl.TestAttr(AstAttribute.C)) {
            if (let Some(structDef) <- (target as StructDef)) {
                structDef.SetCStruct(true)
                ApplyCStructLayoutAttrs(structDef, decl)
            }
        }
        if (let Some(customTypeDef) <- (target as CustomTypeDef)) {
            if (AstIsImpl(decl)) {
                customTypeDef.EnableAttr(Attribute.JAVA_EXPORT)
            } else if (AstIsMirror(decl)) {
                customTypeDef.EnableAttr(Attribute.JAVA_FOREIGN)
            }
        }
    }

    private func ApplyCStructLayoutAttrs(structDef: StructDef, decl: AstDecl): Unit {
        for (annotation in decl.GetAnnotationsOrNone() ?? return) {
            if (annotation.kind != AstAnnotationKind.C) { continue }
            for (arg in annotation.args) {
                let expr = arg.expr ?? continue
                let name = arg.name.Val()
                if (name == "align" || name == "packed") {
                    let literal = (expr as AstLitConstExpr) ?? continue
                    let value = AstIntLiteral(literal.stringValue, AstTypeKind.TYPE_INT64).`Int64`()
                    if (let Some(current) <- structDef.GetAlignment()) {
                        structDef.SetAlignment(Some(if (value > current) { value } else { current }))
                    } else {
                        structDef.SetAlignment(Some(value))
                    }
                    if (name == "packed") { structDef.SetPacked(true) }
                } else if (name.isEmpty()) {
                    if (let Some(refExpr) <- (expr as AstRefExpr)) {
                        if (refExpr.ref.identifier.Val() == "packed") { structDef.SetPacked(true) }
                    }
                }
            }
            return
        }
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

    private func FaithfulCustomTypeIdentifier(def: CustomTypeDef): String {
        let identifier = def.GetIdentifier()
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

    private func FaithfulMangleGenericType(genericTy: GenericType, genericsTypeStack: ArrayList<String>): String {
        var idx = genericsTypeStack.size - 1
        while (idx >= 0) {
            if (genericsTypeStack[idx] == genericTy.GetSrcCodeIdentifier()) {
                return ARENA_MANGLE_GENERIC_TYPE_PREFIX + FaithfulDecimalToManglingNumber(idx.toString())
            }
            idx--
        }
        throw IllegalArgumentException("Using undeclared generic type: " + genericTy.GetSrcCodeIdentifier())
    }

    private func FaithfulMangleType(ty: Type, genericsTypeStack: ArrayList<String>): String {
        let primitive = FaithfulPrimitiveTypeMangle(ty.GetTypeKind())
        if (!primitive.isEmpty()) {
            return primitive
        }
        if (let Some(tupleTy) <- (ty as TupleType)) {
            let items = tupleTy.GetTypeArgs()
            var out = ARENA_MANGLE_TUPLE_PREFIX + FaithfulDecimalToManglingNumber(items.size.toString())
            for (item in items) {
                out += FaithfulMangleType(item, genericsTypeStack)
            }
            return out + ARENA_MANGLE_SUFFIX
        }
        if (let Some(structTy) <- (ty as StructType)) {
            var out = ARENA_MANGLE_TYPE_STRUCT_PREFIX + FaithfulCustomTypeIdentifier(structTy.GetCustomTypeDef())
            for (arg in structTy.GetGenericArgs()) {
                out += FaithfulMangleType(arg, genericsTypeStack)
            }
            return out
        }
        if (let Some(enumTy) <- (ty as EnumType)) {
            var out = ARENA_MANGLE_TYPE_ENUM_PREFIX + FaithfulCustomTypeIdentifier(enumTy.GetCustomTypeDef())
            for (arg in enumTy.GetGenericArgs()) {
                out += FaithfulMangleType(arg, genericsTypeStack)
            }
            return out
        }
        if (let Some(classTy) <- (ty as ClassType)) {
            var out = ARENA_MANGLE_TYPE_CLASS_PREFIX + FaithfulCustomTypeIdentifier(classTy.GetCustomTypeDef())
            for (arg in classTy.GetGenericArgs()) {
                out += FaithfulMangleType(arg, genericsTypeStack)
            }
            return out
        }
        if (let Some(funcTy) <- (ty as FuncType)) {
            var out = if (funcTy.IsCFunc()) { ARENA_MANGLE_CFUNC_PREFIX } else {
                ARENA_MANGLE_GENERAL_FUNC_PREFIX
            }
            out += FaithfulMangleType(funcTy.GetReturnType(), genericsTypeStack)
            let params = funcTy.GetParamTypes()
            if (params.isEmpty()) {
                return out + ARENA_MANGLE_VOID_TY_SUFFIX + ARENA_MANGLE_SUFFIX
            }
            for (param in params) {
                out += FaithfulMangleType(param, genericsTypeStack)
            }
            return out + ARENA_MANGLE_SUFFIX
        }
        if (let Some(rawArrayTy) <- (ty as RawArrayType)) {
            return ARENA_MANGLE_TYPE_ARRAY_PREFIX + FaithfulDecimalToManglingNumber(rawArrayTy.GetDims().toString()) +
                FaithfulMangleType(rawArrayTy.GetElementType(), genericsTypeStack)
        }
        if (let Some(refTy) <- (ty as RefType)) {
            return FaithfulMangleType(refTy.GetBaseType(), genericsTypeStack)
        }
        if (let Some(varrayTy) <- (ty as VArrayType)) {
            return ARENA_MANGLE_VARRAY_PREFIX + FaithfulDecimalToManglingNumber(varrayTy.size.toString()) +
                FaithfulMangleType(varrayTy.GetElementType(), genericsTypeStack)
        }
        if (let Some(pointerTy) <- (ty as CPointerType)) {
            return ARENA_MANGLE_POINTER_PREFIX + FaithfulMangleType(pointerTy.GetElementType(), genericsTypeStack)
        }
        if (let Some(genericTy) <- (ty as GenericType)) {
            return FaithfulMangleGenericType(genericTy, genericsTypeStack)
        }
        if (let Some(boxTy) <- (ty as BoxType)) {
            return ARENA_MANGLE_TYPE_CLASS_PREFIX + FaithfulMangleName("Box") +
                FaithfulMangleType(boxTy.GetBaseType(), genericsTypeStack)
        }
        if (let Some(thisTy) <- (ty as ThisType)) {
            return ARENA_MANGLE_TYPE_CLASS_PREFIX + FaithfulMangleName(thisTy.ToString())
        }
        return FaithfulMangleName(ty.ToString())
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
        return driver.CurrentPackage().GetName()
    }
}

// Specific and imported declarations are still exposed through cold function shells.
func SubstituteFunctionDeclarationTypes(fn: Function, mapping: HashMap<GenericType, Type>, builder: CHIRBuilder): Unit {
    let convert = { ty: Type => ReplaceRawGenericArgType(ty, mapping, builder) }
    fn.SetType(convert(fn.GetFuncType().getOrThrow()))
    if (let Some(source) <- fn.GetOverrideSrcFuncType()) {
        fn.SetOverrideSrcFuncType((convert(source) as FuncType).getOrThrow())
    }
    if (let Some(original) <- fn.originalLambdaInfo) {
        let signature = (convert(original.funcType) as FuncType).getOrThrow()
        let params = ArrayList<GenericType>(original.genericTypeParams.size,
            { i => (convert(original.genericTypeParams[i]) as GenericType).getOrThrow() })
        fn.originalLambdaInfo = FuncSigInfo(signature, funcName: original.funcName, genericTypeParams: params)
    }
    let generics = fn.GetGenericTypeParamsRef()
    for (i in 0..generics.size) {
        generics[i] = (convert(generics[i]) as GenericType).getOrThrow()
    }
    for (param in fn.GetParams()) { param.SetType(convert(param.GetType().getOrThrow())) }
}
