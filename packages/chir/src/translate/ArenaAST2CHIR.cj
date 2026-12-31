package cjcj::chir.translate

import cjcj::chir.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::ast.{MonoItem, TypeSubst}
import cjcj::sema.TypeManager
import cjcj::option.GlobalOptions
import std.collection.*
import std.sort.*
import cjcj::ast.ASTKind
import cjcj::ast.AccessLevel as AstAccessLevel
import cjcj::ast.ClassDecl as AstClassDecl
import cjcj::ast.Decl as AstDecl
import cjcj::ast.Expr as AstExpr
import cjcj::ast.File as AstFile
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.Package as AstPackage
import cjcj::incremental_compilation.{CompilationCache, IncreKind}
import cjcj::utils.{CORE_PACKAGE_NAME, FileUtil, ProfileRecorder}

private func ArenaBuildPackageAccessLevel(level: AstAccessLevel): AccessLevel {
    return match (level) {
        case AstAccessLevel.INTERNAL => AccessLevel.INTERNAL
        case AstAccessLevel.PROTECTED => AccessLevel.PROTECTED
        case AstAccessLevel.PUBLIC => AccessLevel.PUBLIC
        case AstAccessLevel.PRIVATE => throw IllegalArgumentException("invalid package access level")
    }
}

public struct ArenaAST2CHIRBuildResult {
    public let arena: ChirArenaPackage
    // Counts every AST and synthesized body emitted into the arena.
    public let directTranslatedCount: Int64

    init(arena: ChirArenaPackage, directTranslatedCount: Int64) {
        this.arena = arena
        this.directTranslatedCount = directTranslatedCount
    }
}

protected func VerifyArenaASTTerminators(body: ChirFuncArena): Unit {
    for (i in 0..body.BlockCount()) {
        let block = body.ReadBlock(i)
        ArenaRequire(block.exprCount == 0 || body.IsTerminator(block.lastExpr),
            "non-empty arena AST block ends without a terminator")
    }
}

// Declaration ordering, global initialization and incremental inputs follow
// FaithfulAST2CHIR. Body publication is independent of the declaration graph.
public class ArenaAST2CHIR {
    private let localSlots: Bool
    private var published = false
    private var output: Option<ChirArenaPackage> = None
    private var typeCache: Option<ArenaCHIRType> = None
    prop arena: ChirArenaPackage { get() { output ?? throw IllegalStateException("CHIR package not initialized") } }
    prop types: ChirTypeArena { get() { arena.typeArena } }
    prop chirType: ArenaCHIRType { get() { typeCache ?? throw IllegalStateException("CHIR type cache not initialized") } }
    let importedSignatures = HashMap<UInt64, HashMap<ChirTypeId, FuncId>>()
    let functionNames = HashMap<String, FuncId>()
    let globalNames = HashMap<String, GlobalId>()
    let paramAnnotations = ArrayList<(FuncId, UInt32, AnnoInfo)>()
    private let sourceManager: BasicSourceManager
    let importedPackages: ArrayList<AstPackage>
    let directImportedPackages: ArrayList<AstPackage>
    let inlinePackages = HashSet<String>([CORE_PACKAGE_NAME])
    let inlineBodyCache = HashMap<Int64, Bool>()
    var currentPackageName = ""
    private let clonedDecls: ArrayList<AstDecl>
    let clonesOf: Option<(AstDecl) -> ArrayList<AstDecl>>
    let overrideSrcFuncResolver: Option<(AstFuncDecl) -> Option<AstFuncDecl>>
    let opts: GlobalOptions
    let kind: IncreKind
    private let cachedInfo: CompilationCache
    let chirWFC: Bool
    let chirOptOverO2: Bool
    let diag: BasicDiagnosticEngine
    prop declarations: DeclTranslator { get() { DeclTranslator(this) } }
    private var buildStarted = false
    private var failure: Bool = false
    private var failureReason: String = ""
    var directTranslatedCount: Int64 = 0
    prop usesMono: Bool {
        get() {
            match (mono) {
                case Some(_) => true
                case None => false
            }
        }
    }
    let monoTypeManager: Option<TypeManager>
    var mono: Option<ArenaMonoFunctions> = None

    let globalCache = FaithfulAST2CHIRNodeMap()
    let deserializedDefs = HashMap<String, DefId>()
    let deserializedFuncs = HashMap<String, FuncId>()
    let deserializedGlobals = HashMap<String, GlobalId>()
    let noNeedToTranslateDecls = HashSet<AstDecl>()
    let allTopLevelNodes = ArrayList<AstDecl>()
    let allTopLevelNodeSet = HashSet<AstDecl>()
    let pkgFiles = ArrayList<AstFile>()

    let importedGlobalAndStaticVars = ArrayList<AstDecl>()
    let importedGlobalAndStaticVarSet = HashSet<AstDecl>()
    let importedGlobalAndMemberFuncs = ArrayList<AstDecl>()
    let importedGlobalAndMemberFuncSet = HashSet<AstDecl>()
    let importedNominalDecls = ArrayList<AstDecl>()
    let importedNominalDeclSet = HashSet<AstDecl>()
    let importedGenericInstantiatedNominalDecls = ArrayList<AstDecl>()
    let importedGenericInstantiatedNominalDeclSet = HashSet<AstDecl>()

    let globalAndStaticVars = ArrayList<AstDecl>()
    let globalAndStaticVarSet = HashSet<AstDecl>()
    let globalAndMemberFuncs = ArrayList<AstDecl>()
    let globalAndMemberFuncSet = HashSet<AstDecl>()
    let varsInitedByStaticInitFunc = HashSet<AstDecl>()
    let staticInitFuncInfoMap = HashMap<AstDecl, ArenaStaticInitInfo>()
    let nominalDecls = ArrayList<AstDecl>()
    let nominalDeclSet = HashSet<AstDecl>()
    let genericNominalDecls = ArrayList<AstDecl>()
    let genericNominalDeclSet = HashSet<AstDecl>()
    let foreignFuncs = ArrayList<AstDecl>()
    let foreignFuncSet = HashSet<AstDecl>()
    var localConstVars = ElementList()
    let localConstFuncs = ElementList()
    var funcsAndVarsDepMap = ArenaDeclDepMap()
    var localConstVarsDepMap = ArenaDeclDepMap()
    let initializerSteps = HashMap<FuncId, ArrayList<(Translator) -> Unit>>()
    let initializerOrder = ArrayList<FuncId>()
    let memberInitializers = ArrayList<(AstDecl, FuncId)>()
    var commonInput: Option<ChirArenaPackage> = None
    let initializerBodies = ArrayList<(AstDecl, FuncId)>()
    let initFuncsForConstVar = ArrayList<FuncId>()
    let initFuncsForAnnoFactory = ArrayList<FuncId>()
    let annoFactoryFuncs = ArrayList<(AstDecl, FuncId)>()
    let annotationTargets = ArrayList<(GlobalId, AstExpr)>()
    let classDeclWithAnnotation = ArrayList<(AstClassDecl, DefId)>()
    let isComputingAnnos: Bool
    private let captureWire: Bool

    let pendingDefaultArgs = ArrayList<(FuncId, UInt32, AstFuncDecl)>()

    // (skipped instantiated decl, kept instantiated decl with the same mangled name), see CollectImportedDecls.
    let duplicateInstantiatedDecls = ArrayList<(AstDecl, AstDecl)>()

    public init(sourceManager: BasicSourceManager, localSlots!: Bool = false,
        importedPkgs!: ArrayList<AstPackage> = ArrayList<AstPackage>(),
        directImportedPkgs!: ArrayList<AstPackage> = ArrayList<AstPackage>(),
        clonedDecls!: ArrayList<AstDecl> = ArrayList<AstDecl>(),
        clonesOf!: Option<(AstDecl) -> ArrayList<AstDecl>> = None,
        overrideSrcFuncResolver!: Option<(AstFuncDecl) -> Option<AstFuncDecl>> = None,
        opts!: GlobalOptions = GlobalOptions(), kind!: IncreKind = IncreKind.INVALID,
        cachedInfo!: CompilationCache = CompilationCache(),
        chirWFC!: Bool = false, chirOptOverO2!: Bool = false,
        diag!: Option<BasicDiagnosticEngine> = None, isComputingAnnos!: Bool = false,
        captureWire!: Bool = true, monoTypeManager!: Option<TypeManager> = None) {
        this.captureWire = captureWire
        this.monoTypeManager = monoTypeManager
        this.localSlots = localSlots
        this.sourceManager = sourceManager
        this.importedPackages = importedPkgs
        this.directImportedPackages = directImportedPkgs
        for (pkg in directImportedPkgs) { inlinePackages.add(pkg.fullPackageName) }
        this.clonesOf = clonesOf
        this.clonedDecls = clonedDecls
        this.overrideSrcFuncResolver = overrideSrcFuncResolver
        this.opts = opts
        this.kind = kind
        this.cachedInfo = cachedInfo
        this.chirWFC = chirWFC
        this.chirOptOverO2 = chirOptOverO2
        this.diag = diag ?? BasicDiagnosticEngine()
        this.isComputingAnnos = isComputingAnnos
    }

    public func BuildArenaPackage(node: AstPackage, workers!: Int64 = 1): ChirArenaPackage {
        return BuildArenaPackageWithStats(node, workers: workers).arena
    }

    public func BuildArenaPackageWithStats(node: AstPackage, workers!: Int64 = 1): ArenaAST2CHIRBuildResult {
        let lowering = this
        ArenaRequire(workers >= 1, "arena AST lowering needs at least one worker")
        ArenaRequire(!buildStarted, "arena AST lowering already started")
        buildStarted = true
        if (opts.IsCompilingCJMPSpecific() && !lowering.TryToDeserializeCHIR()) {
            failure = true
            failureReason = "arena AST lowering could not load the common CHIR package"
            throw IllegalStateException(failureReason)
        }
        // A specific package shares the decoded type arena and metadata. Its
        // directory also includes declarations introduced by the specific AST.
        output = Some(ChirArenaPackage(commonInput?.typeArena ?? ChirTypeArena(),
            name: commonInput?.name ?? node.fullPackageName,
            access: UInt8(AccessLevelIndex(ArenaBuildPackageAccessLevel(node.accessible)))))
        typeCache = Some(ArenaCHIRType(types, localSlots: localSlots))
        if (let Some(common) <- commonInput) { lowering.BuildDeserializedTable(common) }
        arena.wireMetadata.captureWire = captureWire
        arena.nativeTypeGuards = !opts.interpFullBchir && !opts.target.IsWasm()
        let lowerWorkers = if (opts.disableLoweringConcurrency || opts.codegenDebugMode) { 1 } else { workers }
        if (let Some(catalog) <- node.monoCatalog) {
            mono = Some(ArenaMonoFunctions(arena, catalog, monoTypeManager ?? TypeManager(), options: opts,
                deferAliases: lowerWorkers > 1))
        }
        // Sema may discover imported instances in worker-dependent order. Their
        // declarations reserve wire IDs before any function bodies are emitted.
        if (!opts.freestanding && !node.fullPackageName.startsWith("std.") && !node.fullPackageName.startsWith("stdx.")) {
            let publicStdPkgs = HashSet<String>()
            for (pkg in importedPackages) {
                match (pkg.accessible) {
                    case AstAccessLevel.PUBLIC => publicStdPkgs.add(pkg.fullPackageName)
                    case _ => ()
                }
            }
            for (stdPkg in node.GetAllDependentStdPkgs()) {
                if (publicStdPkgs.contains(stdPkg)) {
                    inlinePackages.add(stdPkg)
                }
            }
        }
        let instances = ArrayList<AstDecl>(clonedDecls)
        sort(instances, by: { a: AstDecl, b: AstDecl =>
            if (a.begin.fileID != b.begin.fileID) { return a.begin.fileID.compare(b.begin.fileID) }
            if (a.begin != b.begin) { return if (a.begin < b.begin) { Ordering.LT } else { Ordering.GT } }
            return a.mangledName.compare(b.mangledName)
        }, stable: true)
        // Main-thread phase timers: every scope below is one step of the lowering driver, so the
        // profile shows where the translation stage spends its time without changing any order.
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C CollectDecls")) {
            RegisterAllSources()
            let genericImports = ArrayList<MonoItem>()
            if (lowerWorkers > 1 && (let Some(registry) <- mono)) {
                registry.BuildAliasesDuring({ => lowering.CollectImportedDecls(node, instances, genericImports) })
            } else {
                lowering.CollectImportedDecls(node, instances, genericImports)
            }
            if (let Some(registry) <- mono) {
                for (item in genericImports) { registry.useGenericSymbol.add(item.mangledName) }
            }
            lowering.CollectDeclsInCurPkg(node)
        }
        let analysisTimer = ProfileRecorder("AST to CHIR Translation", "A2C GlobalDeclAnalysis")
        let initOrder = try { lowering.GlobalDeclAnalysis(instances, lowerWorkers) } finally { analysisTimer.close() }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C NominalDecls")) {
            declarations.CacheTopLevelDeclToGlobalSymbolTable()
            lowering.AliasDuplicateInstantiatedDecls()
            lowering.TranslateNominalDecls(instances)
        }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C GlobalVarInits")) {
            lowering.TranslateInitOfGlobalVars(initOrder)
            for ((decl, def) in classDeclWithAnnotation) { lowering.SetAnnotationTargets(def, decl) }
        }

        // Keep the selected shells in catalog order. Default helpers can
        // refer to later shells, so link them only after registration.
        let registered = ArrayList<(MonoItem, FuncId)>()
        if (let Some(registry) <- mono) {
            for (item in registry.catalog.funcItems) {
                if (registry.IsLoweredFunction(item)) {
                    let constEvalOnly = item.isConst && registry.useGenericSymbol.contains(item.mangledName)
                    let fn = declarations.CreateMonoFunction(item, constEvalOnly, registry.manager)
                    registry.Register(item, fn)
                    registered.add((item, fn))
                }
            }
            registry.LinkDefaultParameters(registered)
        }
        lowering.PreserveCommonInput(arena)
        let imported = HashSet<FuncId>(arena.srcCodeImportedFuncs)
        for (fn in GetSrcCodeImportedFuncs() where imported.add(fn)) { arena.srcCodeImportedFuncs.add(fn) }
        arena.initFuncsForConstVar.add(all: GetInitFuncsForConstVar())
        let bodies = ArrayList<(AstDecl, FuncId, Option<TypeSubst>)>()
        let scheduled = HashSet<FuncId>()
        let schedule = { decl: AstDecl =>
            if (kind == IncreKind.INCR && decl.astKind == ASTKind.FUNC_DECL && !decl.toBeCompiled &&
                !lowering.NeedsImportedFunctionBody(decl)) { return }
            let fn = ChIRFunction(decl) ?? throw IllegalStateException("unregistered function ${decl.identifier.Val()}")
            if (scheduled.add(fn)) { bodies.add((decl, fn, None)) }
        }
        for (decl in globalAndMemberFuncs where lowering.NeedTranslate(decl)) { schedule(decl) }
        for (decl in localConstFuncs.stableOrderValue) { schedule(decl) }
        for ((item, fn) in registered) {
            if (types.ReadFunction(fn).defined) { bodies.add((item.genericDecl, fn, Some(item.subst))) }
        }
        for ((decl, fn) in memberInitializers) {
            lowering.EmitInitializer(arena, fn, { trans => trans.LowerMemberInitializer(decl) })
        }
        for ((decl, fn) in initializerBodies) {
            lowering.EmitInitializer(arena, fn, { trans => trans.LowerVariableInitializer(decl) })
        }
        initializerBodies.clear()
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C FunctionBodies")) {
            lowering.TranslateFunctionBodies(arena, bodies, workers)
            if (chirOptOverO2) {
                for ((decl, fn, _) in bodies) {
                    if (let Some(funcDecl) <- (decl as AstFuncDecl) && funcDecl.isFrozen &&
                        !HasFunctionAttr(types.ReadFunction(fn), Attribute.IMPORTED)) {
                        arena.localFrozenFuncs.add(fn)
                    }
                }
            }
        }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C Finish")) {
            lowering.TranslateAnnotationRelatedDecls(arena)
            for (fn in initializerOrder) {
                let steps = initializerSteps[fn]
                lowering.EmitInitializer(arena, fn, { trans => for (step in steps) { step(trans) } },
                    existing: arena.GetBody(fn))
            }
            initializerSteps.clear()
            initializerOrder.clear()
            lowering.FinishParameters()
            for (id in 0..arena.FunctionCount()) {
                let row = types.ReadFunction(id)
                if (row.defined && !arena.HasBody(id)) {
                    throw IllegalStateException("missing directly translated body: " + types.ReadString(row.name))
                }
                // Body parameters now have their final value IDs. Resolve the
                // host again after all helpers and root groups are present.
                RefreshDefaultHosts(arena, id, row.defaultHelpers)
            }
        }
        if (opts.enableTimer) {
            ProfileRecorder.RecordCodeInfo("AST2CHIR direct bodies", directTranslatedCount)
        }
        published = true
        return ArenaAST2CHIRBuildResult(arena, directTranslatedCount)
    }

    func ChIRFunction(decl: AstDecl): Option<FuncId> {
        globalCache.TryGet(decl).flatMap({ value => value.FunctionId() })
    }

    private func RegisterAllSources(): Unit {
        let sources = sourceManager.GetSources()
        for ((_, source) in sources) {
            var filePath = source.path
            if (let Some(absPath) <- FileUtil.GetAbsPath(source.path)) {
                filePath = absPath
            } else {
                filePath = FileUtil.Normalize(filePath)
            }
            types.RegisterSourceFileName(UInt32(source.fileID), filePath)
        }
    }

    public func HasFailed(): Bool {
        return failure
    }

    public func GetFailureReason(): String {
        return failureReason
    }

    public func GetPackage(): Option<ChirArenaPackage> {
        if (published) { output } else { None }
    }

    public func GetGlobalCache(): FaithfulAST2CHIRNodeMap {
        return globalCache
    }

    public func GetInitFuncsForConstVar(): ArrayList<FuncId> {
        let result = ArrayList<FuncId>(initFuncsForConstVar)
        result.add(all: initFuncsForAnnoFactory)
        return result
    }

    public func GetSrcCodeImportedFuncs(): ArrayList<FuncId> {
        let lowering = this
        let funcs = ArrayList<FuncId>()
        let seen = HashSet<FuncId>()
        for (decl in globalAndMemberFuncs where lowering.IsSrcCodeImportedGlobalDecl(decl)) {
            if (let Some(fn) <- globalCache.Get(decl).FunctionId() && seen.add(fn)) { funcs.add(fn) }
        }
        return funcs
    }
}
