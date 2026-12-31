package cjcj::chir.translate

import cjcj::chir.*
import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageIndex}
import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.ASTKindName
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.Expr as AstExpr
import cjcj::ast.File as AstFile
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.LitConstKind as AstLitConstKind
import cjcj::ast.TuplePattern as AstTuplePattern
import cjcj::ast.TypeKind as AstTypeKind
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VarWithPatternDecl as AstVarWithPatternDecl
import cjcj::ast.WildcardPattern as AstWildcardPattern
import cjcj::incremental_compilation.IncreKind
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, STATIC_INIT_VAR}

extend ArenaAST2CHIR {
    func TranslateInitOfGlobalVars(initOrder: ArrayList<ArenaInitFileVars>): Unit {
        CreatePackageInit(nodeInitOrder: initOrder, suffix: "")
        CreatePackageInit(nodeInitOrder: initOrder, suffix: "_literal")
        SetInitFuncForStaticVar()
    }

    private func SetInitFuncForStaticVar(): Unit {
        for (skippedStaticVar in globalAndStaticVars) {
            if (!varsInitedByStaticInitFunc.contains(skippedStaticVar)) {
                continue
            }
            let skippedStaticVarValue = globalCache.TryGet(skippedStaticVar) ?? continue
            if (let Some(_) <- skippedStaticVar.specificImplementation) { continue }
            CJC_ASSERT(skippedStaticVar.astKind == ASTKind.VAR_DECL)
            let skippedStaticVarInCHIR = RequireGlobalVar(skippedStaticVarValue)
            let outerDecl = skippedStaticVar.outerDecl ?? throw IllegalStateException("static variable has no owner")
            let staticInitInfo = staticInitFuncInfoMap[outerDecl]
            let staticInitFuncInCHIR = globalCache.Get(staticInitInfo.staticInitFunc).FunctionId() ??
                throw IllegalStateException("missing static initializer function")
            this.SetGlobalInit(skippedStaticVarInCHIR, staticInitFuncInCHIR)
        }
    }

    private func CreatePackageInit(nodeInitOrder!: ArrayList<ArenaInitFileVars>, suffix!: String): Unit {
        let literal = suffix == "_literal"
        let existing = if (literal) { arena.literalInit } else { arena.initFunc }
        let packageInit = if (existing == ARENA_INVALID_ID) { GeneratePackageInitBase(suffix) } else { existing }
        var row = types.ReadFunction(packageInit)
        row.attrBits |= ArenaAttr(Attribute.PUBLIC)
        types.SetFunction(packageInit, row)
        if (literal) { types.SetPackageInitFuncIds(arena.initFunc, packageInit) }
        else { types.SetPackageInitFuncIds(packageInit, arena.literalInit) }
        let imports = if (existing != ARENA_INVALID_ID) {
            let fn = GetImportsInitFunc(suffix)
            fn
        } else {
            let fn = CreateImportsInitFunc(suffix)
            AddInitStep(packageInit, { trans => trans.CallInitializer(fn) })
            fn
        }
        UpdateImportsInit(imports, suffix)
        if (!literal) {
            if (existing == ARENA_INVALID_ID) { AddInitStep(packageInit, { trans => trans.Preinitialize() }) }
            AddInitStep(packageInit, { trans => trans.InsertAnnotationInitializers(initFuncsForAnnoFactory) })
        }
        for (fileVars in nodeInitOrder) {
            if (suffix == "_literal") {
                if (fileVars.vars.isEmpty()) {
                    continue
                }
                if (IsImportedInitEntry(fileVars)) {
                    TranslateImportedFileLiteralInitializer(fileVars, packageInit)
                    continue
                }
                if (IsSymbolImportedDecl(fileVars.vars[0])) {
                    continue
                }
                if (let Some(fileLiteralInit) <- TranslateFileLiteralInitializer(fileVars)) {
                    AddInitStep(packageInit, { trans => trans.CallInitializer(fileLiteralInit) })
                }
            } else if (!fileVars.vars.isEmpty() || kind == IncreKind.INCR) {
                if (IsImportedInitEntry(fileVars) || FileOwnerPackageName(fileVars.file) != arena.name) {
                    // The imported package runs its file initializers through importsInit.
                    TranslateImportedFileConstInitializers(fileVars, packageInit)
                    continue
                }
                if (let Some(fileInit) <- TranslateFileInitializer(fileVars)) {
                    AddInitStep(packageInit, { trans => trans.CallInitializer(fileInit) })
                }
            }
        }
    }

    func AddInitStep(fn: FuncId, step: (Translator) -> Unit): Unit {
        if (!initializerSteps.contains(fn)) {
            initializerSteps[fn] = ArrayList<(Translator) -> Unit>()
            initializerOrder.add(fn)
        }
        initializerSteps[fn].add(step)
    }

    private func GeneratePackageInitBase(suffix: String): FuncId {
        let name = PackageInitFuncName(arena.name, suffix)
        let fn = CreateInitShell(name, name, "", arena.name, BasicLinkage.EXTERNAL, INVALID_LOCATION, false)
        let flag = CreatePackageInitOnceFlag(if (suffix.isEmpty()) { "$has_applied_pkg_init_func" }
            else { "has_invoked_pkg_init_literal" })
        AddInitStep(fn, { trans => trans.GuardPackageInitializer(flag) })
        return fn
    }

    private func CreatePackageInitOnceFlag(name: String): GlobalId {
        if (let Some(existing) <- globalNames.get(GLOBAL_VALUE_PREFIX + name)) {
            return existing
        }
        let boolTy = types.GetBoolTy()
        let initFlag = this.DeclareGlobal(types.GetRefTy(boolTy), name,
            srcCodeIdentifier: name, rawMangledName: "", packageName: arena.name)
        var row = types.ReadGlobal(initFlag)
        row.attrBits = ArenaAttr(Attribute.NO_REFLECT_INFO) | ArenaAttr(Attribute.COMPILER_ADD) |
            ArenaAttr(Attribute.INITIALIZER) | ArenaAttr(Attribute.NO_DEBUG_INFO)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        row.initializerKind = 1
        row.initializer = types.InternBoolConstant(boolTy, false)
        types.SetGlobal(initFlag, row)
        return initFlag
    }

    private func CreateImportsInitFunc(suffix: String): FuncId {
        let name = PackageInitFuncName(arena.name, suffix + "_importsInit")
        let importsInit = CreateInitShell(name, name, "", arena.name, BasicLinkage.INTERNAL, INVALID_LOCATION, false)
        AddInitStep(importsInit, { trans => trans.MarkInitializerBlock() })
        if (suffix == "_literal") {
            arena.literalImportsInitFunc = importsInit
        } else {
            arena.importsInitFunc = importsInit
        }
        return importsInit
    }

    private func GetImportsInitFunc(suffix: String): FuncId {
        let initializerName = PackageInitFuncName(arena.name, suffix + "_importsInit")
        let fn = functionNames.get(GLOBAL_VALUE_PREFIX + initializerName) ??
            throw IllegalStateException("faithful AST2CHIR missing imports init func: " + initializerName)
        if (suffix == "_literal") {
            arena.literalImportsInitFunc = fn
        } else {
            arena.importsInitFunc = fn
        }
        return fn
    }

    private func UpdateImportsInit(importsInitFunc: FuncId, suffix: String): Unit {
        for (importedPackage in DirectImportedPackages()) {
            if (importedPackage.isMacroPackage) {
                continue
            }
            let pkgName = importedPackage.fullPackageName
            let initFuncName = PackageInitFuncName(pkgName, suffix)
            if (let Some(existing) <- functionNames.get(GLOBAL_VALUE_PREFIX + initFuncName)) {
                if (HasFunctionAttr(types.ReadFunction(existing), Attribute.DESERIALIZED) ||
                    HasFunctionAttr(types.ReadFunction(existing), Attribute.PREVIOUSLY_DESERIALIZED)) {
                    if (suffix != "_literal" && !arena.dependentInitPackages.any({ e => e[0] == pkgName })) {
                        arena.dependentInitPackages.add((pkgName, existing))
                    }
                    continue
                }
            }
            let initFuncTy = types.GetFuncTy([], types.GetUnitTy())
            let fn = this.DeclareFunction(initFuncTy, initFuncName,
                srcCodeIdentifier: initFuncName, rawMangledName: "", packageName: pkgName)
            var row = types.ReadFunction(fn)
            row.attrBits = ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.INITIALIZER) | ArenaAttr(Attribute.PUBLIC)
            row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
            types.SetFunction(fn, row)
            if (suffix != "_literal" && !arena.dependentInitPackages.any({ e => e[0] == pkgName })) {
                arena.dependentInitPackages.add((pkgName, fn))
            }
            AddInitStep(importsInitFunc, { trans => trans.CallInitializer(fn) })
        }
    }

    private func TryGetFileInitializer(file: AstFile, suffix: String): Option<FuncId> {
        let initializerName = GetFileInitFuncName(file, suffix)
        return functionNames.get(GLOBAL_VALUE_PREFIX + initializerName)
    }

    private func RemoveInitializerForVarDecl(varDecl: AstVarDecl, fileInit: FuncId): Unit {
        let declInitName = GLOBAL_VALUE_PREFIX + GlobalVarInitFuncName(varDecl)
        if (let Some(fn) <- functionNames.get(declInitName)) {
            AddInitStep(fileInit, { trans => trans.RemoveInitializerCall(fn) })
        }
    }

    private func RemoveCommonInitializersReplacedWithSpecific(fileInit: FuncId,
        decls: ArrayList<AstDecl>): Unit {
        for (decl in decls) {
            if (decl.IsCommonMatchedWithSpecific()) {
                RemoveInitializerForVarDecl(RequireVarDecl(decl), fileInit)
            }
        }
    }

    private func TranslateFileInitializer(fileVars: ArenaInitFileVars): Option<FuncId> {
        if (IsImportedInitEntry(fileVars) || FileOwnerPackageName(fileVars.file) != arena.name) {
            return None
        }
        if (let Some(fileInit) <- TryGetFileInitializer(fileVars.file, "")) {
            CJC_ASSERT(HasFunctionAttr(types.ReadFunction(fileInit), Attribute.INITIALIZER))
            RemoveCommonInitializersReplacedWithSpecific(fileInit, fileVars.vars)
            return fileInit
        }
        let initFuncs = ArrayList<FuncId>()
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                if (let Some(initFunc) <- TranslateSingleInitializer(varDecl)) {
                    this.SetFunctionFeatures(initFunc, fileVars.file.GetFeatures())
                    initFuncs.add(initFunc)
                }
            } else if (let Some(varWithPattern) <- (decl as AstVarWithPatternDecl)) {
                if (let Some(initFunc) <- TranslateVarWithPatternInitializer(varWithPattern)) {
                    this.SetFunctionFeatures(initFunc, fileVars.file.GetFeatures())
                    initFuncs.add(initFunc)
                }
            }
        }
        let trans = CreateNominalTranslator()
        let fileInit = CreateInitShell(GetFileInitFuncName(fileVars.file, ""),
            GetFileInitFuncName(fileVars.file, ""), "", FileOwnerPackageName(fileVars.file), BasicLinkage.INTERNAL,
            trans.TranslateFileLocation(fileVars.file.begin.fileID), false)
        AddInitStep(fileInit, { body => for (fn in initFuncs) { body.CallInitializer(fn) } })
        if (initFuncs.isEmpty()) {
            var row = types.ReadFunction(fileInit)
            row.attrBits &= UInt64.Max ^ ArenaAttr(Attribute.NO_INLINE)
            types.SetFunction(fileInit, row)
        }
        return fileInit
    }

    private func IsImportedInitEntry(fileVars: ArenaInitFileVars): Bool {
        if (fileVars.vars.isEmpty()) {
            return false
        }
        return fileVars.vars[0].TestAttr(AstAttribute.IMPORTED)
    }

    private func TranslateImportedFileConstInitializers(fileVars: ArenaInitFileVars, packageInit: FuncId): Unit {
        // Dependency sorting can place a consumer's local consts in an imported file entry.
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl) && varDecl.IsConst() && NeedInitGlobalVarByInitFunc(varDecl)) {
                if (let Some(initFunc) <- TranslateSingleInitializer(varDecl)) {
                    this.SetFunctionFeatures(initFunc, (varDecl.curFile ?? fileVars.file).GetFeatures())
                    if (!varDecl.TestAttr(AstAttribute.IMPORTED)) {
                        AddInitStep(packageInit, { trans => trans.CallInitializer(initFunc) })
                    }
                }
            }
        }
    }

    private func TranslateImportedFileLiteralInitializer(fileVars: ArenaInitFileVars, fn: FuncId): Unit {
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                if (varDecl.IsCommonOrSpecific()) {
                    continue
                }
                if (NeedVarLiteralInitFunc(varDecl)) {
                    StoreLiteralInitializer(varDecl, fn)
                }
            }
        }
    }

    private func StoreLiteralInitializer(varDecl: AstVarDecl, fn: FuncId): Unit {
        let litExpr = (TranslatorAST.RequireExpr(varDecl.initializer, "literal global initializer") as AstLitConstExpr) ??
            throw IllegalStateException("faithful AST2CHIR literal global initializer expected LitConstExpr")
        let globalVar = RequireGlobalVar(globalCache.Get(varDecl))
        let ty = chirType.TranslateType(varDecl)
        let literal = TranslateLiteralValue(litExpr, ty)
        AddInitStep(fn, { trans => trans.StoreLiteral(globalVar, ty, literal) })
    }

    private func TranslateFileLiteralInitializer(fileVars: ArenaInitFileVars): Option<FuncId> {
        let varsToGenInit = ArrayList<AstVarDecl>()
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                if (NeedVarLiteralInitFunc(varDecl)) {
                    varsToGenInit.add(varDecl)
                }
            }
        }
        if (varsToGenInit.isEmpty()) {
            return None
        }
        let trans = CreateNominalTranslator()
        let fileInit = CreateInitShell(GetFileInitFuncName(fileVars.file, "_literal"),
            GetFileInitFuncName(fileVars.file, "_literal"), "", FileOwnerPackageName(fileVars.file),
            BasicLinkage.INTERNAL, trans.TranslateFileLocation(fileVars.file.begin.fileID), false)
        var row = types.ReadFunction(fileInit)
        row.attrBits &= UInt64.Max ^ ArenaAttr(Attribute.NO_INLINE)
        types.SetFunction(fileInit, row)
        this.SetFunctionLocation(fileInit, INVALID_LOCATION)
        for (varDecl in varsToGenInit) { StoreLiteralInitializer(varDecl, fileInit) }
        return fileInit
    }

    private func TranslateSingleInitializer(varDecl: AstVarDecl): Option<FuncId> {
        if (let None <- varDecl.initializer) { return None }
        if (let Some(_) <- varDecl.specificImplementation) { return None }
        if (let Some(initFunc) <- functionNames.get(GLOBAL_VALUE_PREFIX + GlobalVarInitFuncName(varDecl))) {
            if (!varDecl.TestAttr(AstAttribute.SPECIFIC)) {
                return initFunc
            }
        }
        if (!NeedInitGlobalVarByInitFunc(varDecl)) {
            SetLiteralInitializer(varDecl)
            return None
        }
        if (IsIncrementalNoChange(varDecl) && !IsSrcCodeImportedGlobalDecl(varDecl)) {
            if (varDecl.identifier.Val() == STATIC_INIT_VAR) {
                return TranslateInitializerToFunction(varDecl, suffix: "")
            }
            return TranslateIncrementalNoChangeVar(varDecl)
        }
        return TranslateInitializerToFunction(varDecl, suffix: "")
    }

    private func IsIncrementalNoChange(varDecl: AstVarDecl): Bool {
        return kind == IncreKind.INCR && !WillCompile(varDecl)
    }

    private func TranslateIncrementalNoChangeVar(varDecl: AstVarDecl): FuncId {
        let funcTy = types.GetFuncTy([], types.GetUnitTy())
        let initFn = this.DeclareFunction(funcTy, GlobalVarInitFuncName(varDecl),
            srcCodeIdentifier: "gv$_" + varDecl.identifier.Val(), rawMangledName: declarations.EffectiveRawMangledName(varDecl),
            packageName: declarations.EffectivePackageName(varDecl))
        var row = types.ReadFunction(initFn)
        row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        row.attrBits = ArenaAttr(Attribute.IMPORTED)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        if (varDecl.IsConst()) { row.attrBits |= ArenaAttr(Attribute.CONST) }
        types.SetFunction(initFn, row)
        return initFn
    }

    private func SetLiteralInitializer(varDecl: AstVarDecl): Unit {
        let _ = NeedVarLiteralInitFunc(varDecl)
    }

    private func NeedVarLiteralInitFunc(varDecl: AstVarDecl): Bool {
        let initializer = varDecl.initializer ?? return false
        if (NeedInitGlobalVarByInitFunc(varDecl)) { return false }
        if (varDecl.TestAttr(AstAttribute.COMMON) && (let Some(_) <- varDecl.specificImplementation)) {
            return false
        }
        if (IsIncrementalNoChange(varDecl)) {
            return false
        }
        let litExpr = (initializer as AstLitConstExpr) ??
            throw IllegalStateException("faithful AST2CHIR literal global initializer expected LitConstExpr")
        let globalVar = RequireGlobalVar(globalCache.Get(varDecl))
        this.SetGlobalInit(globalVar, TranslateLiteralValue(litExpr, chirType.TranslateType(RequireAstTy(litExpr))), constant: true)
        return varDecl.isVar
    }

    private func TranslateVarWithPatternInitializer(decl: AstVarWithPatternDecl): Option<FuncId> {
        if (let None <- decl.initializer) {
            return None
        }
        let pattern = RequirePattern(decl.irrefutablePattern, "global var-with-pattern pattern")
        if (pattern is AstTuplePattern || pattern is AstEnumPattern || pattern is AstWildcardPattern) {
            return Some(CreateGlobalVarWithPatternInitFunc(decl))
        }
        throw IllegalArgumentException(
            "faithful AST2CHIR unsupported global var-with-pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func TranslateInitializerToFunction(varDecl: AstVarDecl, suffix!: String): FuncId {
        let trans = CreateNominalTranslator()
        let loc = trans.TranslateLocation(varDecl)
        let name = GlobalVarInitFuncName(varDecl)
        let sourceName = "gv$_" + varDecl.identifier.Val() + suffix
        let rawName = declarations.EffectiveRawMangledName(varDecl)
        let pkgName = declarations.EffectivePackageName(varDecl)
        let initFn = CreateInitShell(name, sourceName, rawName, pkgName, BasicLinkage.INTERNAL, loc, varDecl.IsConst())
        if (varDecl.IsConst()) {
            if (suffix != "$literal") {
                initFuncsForConstVar.add(initFn)
            }
        }
        let globalVar = RequireGlobalVar(globalCache.Get(varDecl))
        if (suffix != "$literal") {
            this.SetGlobalInit(globalVar, initFn)
        }
        initializerBodies.add((varDecl, initFn))
        return initFn
    }

    private func CreateInitShell(name: String, sourceName: String, rawName: String, pkgName: String,
        linkage: BasicLinkage, loc: DebugLocation, isConst: Bool): FuncId {
        let cached = deserializedFuncs.get(GLOBAL_VALUE_PREFIX + name)
        let fn = cached ?? this.DeclareFunction(types.GetFuncTy([], types.GetUnitTy()), name,
            srcCodeIdentifier: sourceName, rawMangledName: rawName, packageName: pkgName)
        var row = types.ReadFunction(fn)
        if (let Some(_) <- cached) {
            DiscardCommonBody(fn)
        } else {
            row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
            row.attrBits = ArenaAttr(Attribute.NO_REFLECT_INFO) | ArenaAttr(Attribute.NO_INLINE) |
                ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.INITIALIZER)
            if (isConst) { row.attrBits |= ArenaAttr(Attribute.CONST) }
        }
        row.defined = true
        row.linkage = UInt8(BasicLinkageIndex(linkage))
        types.SetFunction(fn, row)
        this.SetFunctionLocation(fn, loc)
        return fn
    }

    private func CreateGlobalVarWithPatternInitFunc(decl: AstVarWithPatternDecl): FuncId {
        let trans = CreateNominalTranslator()
        let initFn = CreateInitShell(GlobalVarWithPatternInitFuncName(decl),
            GlobalVarWithPatternInitSrcName(decl), declarations.EffectiveRawMangledName(decl), declarations.EffectivePackageName(decl),
            BasicLinkage.INTERNAL, trans.TranslateLocation(decl), decl.IsConst())
        if (decl.IsConst()) {
            initFuncsForConstVar.add(initFn)
        }
        let varDecls = ArrayList<AstVarDecl>()
        declarations.FlattenGlobalVarWithPatternDecl(RequirePattern(decl.irrefutablePattern, "global var-with-pattern pattern"),
            varDecls)
        for (varDecl in varDecls) {
            this.SetGlobalInit(RequireGlobalVar(globalCache.Get(varDecl)), initFn)
        }
        initializerBodies.add((decl, initFn))
        return initFn
    }

    private func NeedInitGlobalVarByInitFunc(varDecl: AstVarDecl): Bool {
        let initExpr = varDecl.initializer ?? return false
        if (varDecl.IsCommonOrSpecific()) {
            return true
        }
        if (IsSimpleLiteralValue(initExpr)) {
            if (let Some(litExpr) <- (Translator.GetDesugaredExpr(initExpr) as AstLitConstExpr)) {
                let declTy = chirType.TranslateType(varDecl)
                let initTy = chirType.TranslateType(initExpr)
                return !ArenaOptSameType(types, declTy, initTy)
            }
        }
        return true
    }

    private func IsSimpleLiteralValue(node: AstExpr): Bool {
        let realNode = Translator.GetDesugaredExpr(node)
        if (realNode.astKind != ASTKind.LIT_CONST_EXPR) {
            return false
        }
        let realExpr = (realNode as AstExpr) ??
            throw IllegalStateException("faithful AST2CHIR simple literal expected expr")
        let realTy = RequireAstTy(realExpr)
        return match (realTy.kind) {
            case AstTypeKind.TYPE_FLOAT16 | AstTypeKind.TYPE_FLOAT64 | AstTypeKind.TYPE_IDEAL_FLOAT |
                AstTypeKind.TYPE_FLOAT32 | AstTypeKind.TYPE_UINT8 | AstTypeKind.TYPE_UINT16 |
                AstTypeKind.TYPE_UINT32 | AstTypeKind.TYPE_UINT64 | AstTypeKind.TYPE_UINT_NATIVE |
                AstTypeKind.TYPE_INT8 | AstTypeKind.TYPE_INT16 | AstTypeKind.TYPE_INT32 |
                AstTypeKind.TYPE_INT64 | AstTypeKind.TYPE_INT_NATIVE | AstTypeKind.TYPE_IDEAL_INT |
                AstTypeKind.TYPE_RUNE | AstTypeKind.TYPE_BOOLEAN => true
            case AstTypeKind.TYPE_STRUCT => RequireAstTy(node).IsString()
            case _ => false
        }
    }

    private func TranslateLiteralValue(expr: AstLitConstExpr, ty: ChirTypeId): ConstId {
        let kind = RequireAstTy(expr).kind
        return match (kind) {
            case AstTypeKind.TYPE_FLOAT16 | AstTypeKind.TYPE_FLOAT64 | AstTypeKind.TYPE_IDEAL_FLOAT =>
                types.InternFloatConstant(ty, expr.constNumValue.asFloat.value)
            case AstTypeKind.TYPE_FLOAT32 =>
                let stringVal = expr.stringValue.replace("_", "")
                var value = 0.0
                try (cStringVal = unsafe { LibC.mallocCString(stringVal) }.asResource()) {
                    value = unsafe { CJSelfhostStrtoldToFloat32(cStringVal.value) }
                }
                types.InternFloatConstant(ty, value)
            case AstTypeKind.TYPE_UINT8 | AstTypeKind.TYPE_UINT16 | AstTypeKind.TYPE_UINT32 |
                AstTypeKind.TYPE_UINT64 | AstTypeKind.TYPE_UINT_NATIVE =>
                types.InternUIntConstant(ty, expr.constNumValue.asInt.Uint64())
            case AstTypeKind.TYPE_INT8 | AstTypeKind.TYPE_INT16 | AstTypeKind.TYPE_INT32 |
                AstTypeKind.TYPE_INT64 | AstTypeKind.TYPE_INT_NATIVE | AstTypeKind.TYPE_IDEAL_INT =>
                types.InternIntConstant(ty, expr.constNumValue.asInt.`Int64`())
            case AstTypeKind.TYPE_RUNE => types.InternRuneConstant(ty, Rune(expr.codepoint[0]))
            case AstTypeKind.TYPE_BOOLEAN => types.InternBoolConstant(ty, expr.stringValue == "true")
            case AstTypeKind.TYPE_STRUCT =>
                CJC_ASSERT(expr.kind == AstLitConstKind.STRING)
                types.InternStringConstant(ty, expr.stringValue)
            case AstTypeKind.TYPE_UNIT =>
                CJC_ABORT()
                types.InternUnitConstant(ty)
            case _ =>
                CJC_ABORT()
                types.InternUnitConstant(ty)
        }
    }
}
