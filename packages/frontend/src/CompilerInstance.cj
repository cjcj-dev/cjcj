package cjcj::frontend

import cjcj::ast.PackageDecl as RealASTPackageDecl
import cjcj::ast.StructTy as RealASTStructTy
import cjcj::ast.{ASTCloner, PrintNode}
import cjcj::mangle.BaseMangler as RealBaseMangler
import cjcj::mangle.CHIRMangler as RealCHIRMangler
import cjcj::mangle.ManglerContext as RealManglerContext
import cjcj::sema.CompilerInstance as FaithfulSemaCompilerInstance
import std.env.getVariable
import cjcj::sema.GenericInstantiation.{CollectPackageMonoItems, GenericInstantiationManager, InstantiationPolicy, ValidateAndUnsetBoxStatus}
import cjcj::sema.OverrideFunctionResolver
import cjcj::sema.GenericInstantiation.PartialInstantiation
import cjcj::sema.Desugar.DesugarBeforeTypeCheck as FaithfulDesugarBeforeTypeCheck
import cjcj::sema.TypeCheckExpr.TypeChecker as FaithfulSemaTypeChecker
import cjcj::sema.TypeCheckReferenceRemoveTargetNotMeetExtendConstraint
import cjcj::meta_transformation.MetaTransformPluginBuilder
import cjcj::meta_transformation.NativeMetaTransformPlugin
import cjcj::lex.Lexer as CangjieLexer
import cjcj::lex.TokenKind as CangjieTokenKind
import cjcj::lex.TokenKindValue
import cjcj::incremental_compilation.IncreKind
import cjcj::option.{CandidateEmitCHIRPhase, OutputMode}
import cjcj::incremental_compilation.{ASTCache, ASTCacheCalculator, CompilationCache, FileMap,
    MemberDeclCache, OptEffectStrMap, RawMangled2DeclMap, SemanticInfo, TopLevelDeclCache, VarInitDepMap,
    VirtualWrapperDepMap, WriteCache}
import cjcj::macro_pkg.{GetMethodPointer, MacroExpansion, OpenSymbolTable, OpenSymbolTableSafely, RuntimeInit}
import cjcj::parse.ASTHasher
import cjcj::utils.FreeIdleMemoryToOS
import cjcj::utils.ReleasePhaseFreeHeap
import cjcj::utils.ProfileRecorder
import cjcj::utils.IncrementalCompilationLogger
import cjcj::utils.InternalError
import cjcj::utils.CJC_ABORT
import cjcj::utils.{TaskQueue, TaskResult}
import cjcj::chir.{ChirArenaDeserializer, ChirArenaPrinter}
import std.collection.*
import std.fs.File as FSFile
import std.sync.AtomicInt64

// Faithful port of C++ RegisterMacroCallDiagInfos (Frontend/CompilerInstance.cpp:935-947).
func RegisterMacroCallDiagInfos(diag: DiagnosticEngine, pkg: Package): Unit {
    for (file in pkg.files) {
        for (macroCall in file.originalMacroCallNodes) {
            if (let Some(invocation) <- macroCall.GetInvocation()) {
                diag.AsBasicDiagnosticEngine().RegisterMacroCallDiagInfo(invocation.macroCallDiagInfo)
            }
        }
    }
}

private struct ManglingDeclKey <: Hashable & Equatable<ManglingDeclKey> {
    let packageName: String
    let declaration: Decl

    init(packageName: String, declaration: Decl) {
        this.packageName = packageName
        this.declaration = declaration
    }

    public operator func ==(other: ManglingDeclKey): Bool {
        return packageName == other.packageName && refEq(declaration, other.declaration)
    }

    @OverflowWrapping
    public func hashCode(): Int64 {
        return packageName.hashCode() * 31 + declaration.hashCode()
    }
}

private class PendingMangledDecl {
    public let astDecl: Decl
    public let mangledName: String

    public init(astDecl: Decl, mangledName: String) {
        this.astDecl = astDecl
        this.mangledName = mangledName
    }
}

public enum CompileStage {
    | LOAD_PLUGINS
    | PARSE
    | CONDITION_COMPILE
    | IMPORT_PACKAGE
    | MACRO_EXPAND
    | AST_DIFF
    | SEMA
    | DESUGAR_AFTER_SEMA
    | GENERIC_INSTANTIATION
    | OVERFLOW_STRATEGY
    | MANGLING
    | SAVE_CJO
    | CHIR
    | CODEGEN
    | SAVE_RESULTS
    | COMPILE_STAGE_NUMBER
}

public func CompileStageIndex(stage: CompileStage): Int64 {
    return match (stage) {
        case CompileStage.LOAD_PLUGINS => 0
        case CompileStage.PARSE => 1
        case CompileStage.CONDITION_COMPILE => 2
        case CompileStage.IMPORT_PACKAGE => 3
        case CompileStage.MACRO_EXPAND => 4
        case CompileStage.AST_DIFF => 5
        case CompileStage.SEMA => 6
        case CompileStage.DESUGAR_AFTER_SEMA => 7
        case CompileStage.GENERIC_INSTANTIATION => 8
        case CompileStage.OVERFLOW_STRATEGY => 9
        case CompileStage.MANGLING => 10
        case CompileStage.SAVE_CJO => 11
        case CompileStage.CHIR => 12
        case CompileStage.CODEGEN => 13
        case CompileStage.SAVE_RESULTS => 14
        case CompileStage.COMPILE_STAGE_NUMBER => 15
    }
}

extend CompileStage <: Equatable<CompileStage> {
    public operator func ==(rhs: CompileStage): Bool {
        return CompileStageIndex(this) == CompileStageIndex(rhs)
    }

    public operator func !=(rhs: CompileStage): Bool {
        return !(this == rhs)
    }
}

private func StageFromIndex(idx: Int64): CompileStage {
    if (idx == 0) { return CompileStage.LOAD_PLUGINS }
    if (idx == 1) { return CompileStage.PARSE }
    if (idx == 2) { return CompileStage.CONDITION_COMPILE }
    if (idx == 3) { return CompileStage.IMPORT_PACKAGE }
    if (idx == 4) { return CompileStage.MACRO_EXPAND }
    if (idx == 5) { return CompileStage.AST_DIFF }
    if (idx == 6) { return CompileStage.SEMA }
    if (idx == 7) { return CompileStage.DESUGAR_AFTER_SEMA }
    if (idx == 8) { return CompileStage.GENERIC_INSTANTIATION }
    if (idx == 9) { return CompileStage.OVERFLOW_STRATEGY }
    if (idx == 10) { return CompileStage.MANGLING }
    if (idx == 11) { return CompileStage.SAVE_CJO }
    if (idx == 12) { return CompileStage.CHIR }
    if (idx == 13) { return CompileStage.CODEGEN }
    return CompileStage.SAVE_RESULTS
}

public class CHIRInfo {
    public let optEffectMap: OptEffectStrMap = OptEffectStrMap()
    public let ccTys: HashSet<RealASTStructTy> = HashSet<RealASTStructTy>()
    public let curVirtFuncWrapDep: VirtualWrapperDepMap = VirtualWrapperDepMap()
    public let delVirtFuncWrapForIncr: VirtualWrapperDepMap = VirtualWrapperDepMap()
    public let ccOutFuncsRawMangle: HashSet<String> = HashSet<String>()
    public let varInitDepMap: VarInitDepMap = VarInitDepMap()
    public init() {}
}

// C++: Frontend/CompilerInstance.cpp:567-577.
private func UpdateMemberDeclMangleNameForCachedInfo(rawMangleName2DeclMap: RawMangled2DeclMap,
    memCache: MemberDeclCache): Unit {
    if (let Some(decl) <- rawMangleName2DeclMap.get(memCache.rawMangle)) {
        memCache.cgMangle = decl.mangledName
    } else {
        CJC_ABORT()
    }
    for (member in memCache.members) {
        UpdateMemberDeclMangleNameForCachedInfo(rawMangleName2DeclMap, member)
    }
}

// C++: Frontend/CompilerInstance.cpp:579-590.
private func UpdateTopLevelDeclMangleNameForCachedInfo(rawMangleName2DeclMap: RawMangled2DeclMap,
    rawMangle: String, topCache: TopLevelDeclCache): Unit {
    if (let Some(decl) <- rawMangleName2DeclMap.get(rawMangle)) {
        topCache.cgMangle = decl.mangledName
    } else {
        CJC_ABORT()
    }
    for (member in topCache.members) {
        UpdateMemberDeclMangleNameForCachedInfo(rawMangleName2DeclMap, member)
    }
}

private func PackageDiagnosticPosition(pkg: Package): Position {
    if (!pkg.files.isEmpty()) {
        return pkg.files[0].begin
    }
    return DEFAULT_POSITION
}

public enum ExtendMemberQueryType {
    | ByTy(Ty)
    | ByInheritableDecl(InheritableDecl)
}

// CompilerInstance.cpp:125-137 ToBeDestroyInfo. Cangjie escaping closures
// capture this record by reference; clearing its fields releases the GC roots.
private class ToBeDestroyInfo {
    public var typeChecker: Option<FaithfulSemaTypeChecker> = None
    public var sema: Option<FaithfulSemaCompilerInstance> = None
    public var testManager: Option<TestManager> = None
    public var gim: Option<GenericInstantiationManager> = None
    public var packageManager: Option<PackageManager> = None
    public var importManager: Option<ImportManager> = None
    public var typeManager: Option<TypeManager> = None
    public let srcPkgs: ArrayList<Package> = ArrayList<Package>(0)
    public let pkgCtxMap: ArrayList<ASTContext> = ArrayList<ASTContext>(0)
}

public class CompilerInstance {
    public let invocation: CompilerInvocation
    public var cangjieHome: String = ""
    public var cangjieModules: String = ""
    public let srcFilePaths: ArrayList<String> = ArrayList<String>()
    public let srcDirs: HashSet<String> = HashSet<String>()
    public let diag: DiagnosticEngine
    public var cachedInfo: CompilationCache = CompilationCache()
    public var rawMangleName2DeclMap: RawMangled2DeclMap = RawMangled2DeclMap()
    public var astCacheInfo: ASTCache = ASTCache()
    public var declsWithDuplicatedRawMangleName: HashSet<Decl> = HashSet<Decl>()
    public var directExtends: HashMap<String, ArrayList<(ExtendDecl, Int64)>> =
        HashMap<String, ArrayList<(ExtendDecl, Int64)>>()
    public var fileMap: FileMap = FileMap()
    public var order: ArrayList<Decl> = ArrayList<Decl>()
    public let chirInfo: CHIRInfo = CHIRInfo()
    public let metaTransformPluginBuilder: MetaTransformPluginBuilder = MetaTransformPluginBuilder()
    public let sm: SourceManager = SourceManager()
    // C++ CompilerInstance.h:386-406,546 — raw owning pointers; Option = nullable after DestroyASTResources.
    public var typeManager: Option<TypeManager> = None
    public var importManager: Option<ImportManager> = None
    public var packageManager: Option<PackageManager> = None
    public var testManager: Option<TestManager> = None
    public var gim: Option<GenericInstantiationManager> = None
    public var compileOnePackageFromSrcFiles: Bool = false
    public var loadSrcFilesFromCache: Bool = false
    public let bufferCache: HashMap<String, SrcCodeCacheInfo> = HashMap<String, SrcCodeCacheInfo>()
    public let tokensEvalInMacro: ArrayList<String> = ArrayList<String>()
    public var currentPkg: Option<Package> = None
    public var mangler: RealBaseMangler = RealCHIRMangler(false)
    public let mangledName2DeclMap: HashMap<String, Decl> = HashMap<String, Decl>()
    public var kind: IncreKind = IncreKind.INVALID
    public var releaseCHIRMemory: Bool = true
    public var needToOptString: Bool = false
    public var needToOptGenericDecl: Bool = false
    public var isCJLint: Bool = false
    public var buildTrie: Bool = true
    // Number of getMangleFilteredPrefix calls made by DoNewMangling (one relaxed atomic add per consuming
    // Decl/LambdaExpr node); read by MangleFilteredPrefix_test to pin the lazy filter at the production entry.
    let mangleFilteredPrefixCalls: AtomicInt64 = AtomicInt64(0)
    public let srcPkgs: ArrayList<Package> = ArrayList<Package>()
    public var chirData: Option<CHIRData> = Some(CHIRData())
    public var faithfulSemaInstance: Option<FaithfulSemaCompilerInstance> = None
    private var faithfulTypeChecker: Option<FaithfulSemaTypeChecker> = None
    private let pkgs: ArrayList<Package> = ArrayList<Package>()
    private let pkgCtxMap: HashMap<String, ASTContext> = HashMap<String, ASTContext>()
    private let depPackageInfo: ArrayList<String> = ArrayList<String>()
    private var astResourcesDestroyed: Bool = false
    private var compileStrategy: Option<CompileStrategy> = None
    private var hasTypeCheckerFlag: Bool = false
    private let fileNameMap: HashMap<UInt64, String> = HashMap<UInt64, String>()
    private let loadedPluginPaths: ArrayList<String> = ArrayList<String>()
    private let loadedNativeMetaTransformPlugins: ArrayList<NativeMetaTransformPlugin> =
        ArrayList<NativeMetaTransformPlugin>()

    public init(invocation: CompilerInvocation, diag: DiagnosticEngine) {
        this.invocation = invocation
        this.diag = diag
        // C++ CompilerInstance.cpp:61-64 allocate managers in safe order.
        let tm = TypeManager()
        typeManager = Some(tm)
        let faithfulTypeManager = tm.AsFaithfulSemaTypeManager()
        let im = ImportManager(diag, faithfulTypeManager, invocation.globalOptions)
        importManager = Some(im)
        packageManager = Some(PackageManager(im))
        testManager = Some(TestManager(im, faithfulTypeManager, diag.AsBasicDiagnosticEngine(),
            invocation.globalOptions))
        compileStrategy = Some(FullCompileStrategy(this))
        chirData.getOrThrow().InitData(fileNameMap, Int64(invocation.globalOptions.GetJobs()))
        if (invocation.globalOptions.compilePackage) {
            for (pkgPath in invocation.globalOptions.packagePaths) {
                srcDirs.add(pkgPath)
            }
            compileOnePackageFromSrcFiles = srcDirs.isEmpty()
        } else {
            compileOnePackageFromSrcFiles = true
            for (srcFile in invocation.globalOptions.srcFiles) {
                srcFilePaths.add(srcFile)
            }
        }
        diag.SetSourceManager(sm)
        ASTHasher.Init(invocation.globalOptions)
    }

    // C++ Frontend/CompilerInstance.cpp:110-185 DestroyASTResources.
    // Keep the source manager for diagnostics after lowering.
    public func DestroyASTResources(): Unit {
        if (astResourcesDestroyed || invocation.globalOptions.enIncrementalCompilation || invocation.globalOptions.cjdbMode) {
            return
        }
        astResourcesDestroyed = true
        PartialInstantiation.ResetGlobalMap()
        // GenericInstantiationContext.cpp:35-43 retires the borrowed override cache.
        OverrideFunctionResolver.ClearCache()
        mangler.ClearManglerCtxTable()
        try (recorder = ProfileRecorder("ClearASTResources", "DestroyASTResources")) {
            let info = ToBeDestroyInfo()
            // 2) TypeChecker first (holds AST / TypeManager refs).
            info.typeChecker = faithfulTypeChecker
            faithfulTypeChecker = None
            hasTypeCheckerFlag = false

            // Selfhost extra strong root (C++ TypeChecker holds non-owning CompilerInstance*).
            info.sema = faithfulSemaInstance
            if (let Some(sema) <- info.sema) {
                sema.packages.clear()
                sema.sourcePackages.clear()
                sema.packageDecls.clear()
                sema.importedPackageDecls.clear()
                sema.pkgCtxMap.clear()
                sema.importManager = None
            }
            faithfulSemaInstance = None

            // 3) TestManager
            info.testManager = testManager
            testManager = None

            // 4) GIM
            info.gim = gim
            gim = None

            // 5) PackageManager
            info.packageManager = packageManager
            packageManager = None

            // 5.1) ImportManager after PackageManager
            if (let Some(im) <- importManager) {
                im.DeleteASTLoaders()
                im.DeleteASTWriters()
            }
            info.importManager = importManager
            importManager = None

            // 6) AST packages before ASTContext (symbol detaching order).
            for (pkg in srcPkgs) {
                info.srcPkgs.add(pkg)
            }
            srcPkgs.clear()
            pkgs.clear()

            // 7) ASTContext map
            let toDestroyCtxKeys = ArrayList<String>()
            for (k in pkgCtxMap.keys()) {
                toDestroyCtxKeys.add(k)
            }
            for (k in toDestroyCtxKeys) {
                if (let Some(ctx) <- pkgCtxMap.get(k)) {
                    info.pkgCtxMap.add(ctx)
                }
            }
            pkgCtxMap.clear()

            // 8) TypeManager last among heap managers
            info.typeManager = typeManager
            typeManager = None

            // CompilerInstance.h:484,501-506 stores borrowed AST pointers.
            // Retire the corresponding managed owners at the AST boundary.
            rawMangleName2DeclMap.clear()
            declsWithDuplicatedRawMangleName.clear()
            directExtends.clear()
            fileMap.clear()
            order.clear()
            mangledName2DeclMap.clear()
            currentPkg = None
            chirInfo.ccTys.clear()
            bufferCache.clear()
            astCacheInfo.clear()
            cachedInfo.semaInfo.usages.clear()
            cachedInfo.varAndFuncDep.clear()

            // Drop held roots synchronously so concurrent ZGC reclaims AST objects naturally
            // without forcing synchronous heavy GC or blocking process exit.
            info.typeChecker = None
            info.sema = None
            info.testManager = None
            info.packageManager = None
            info.importManager = None
            info.typeManager = None
            info.gim = None
            info.srcPkgs.clear()
            info.pkgCtxMap.clear()
            FreeIdleMemoryToOS(phase: "post-ast2chir")
        }
    }

    // Roots are already cleared synchronously in DestroyASTResources; never block exit.
    public func JoinDestroyASTResources(): Unit {}

    public func SetCompileStrategy(newCompileStrategy: CompileStrategy): Unit {
        compileStrategy = Some(newCompileStrategy)
    }

    public func InitCompilerInstance(): Bool {
        return true
    }

    public func Compile(stage!: CompileStage = CompileStage.CHIR): Bool {
        if (!InitCompilerInstance()) {
            diag.ReportErrorAndWarningCount()
            return false
        }
        let endStageNum = CompileStageIndex(stage)
        var idx: Int64 = 0
        var success = true
        while (idx <= endStageNum) {
            if (!performStage(StageFromIndex(idx))) {
                success = false
                break
            }
            idx++
        }
        if (invocation.globalOptions.NeedDumpASTToScreen() && idx < CompileStageIndex(CompileStage.MANGLING)) {
            DumpASTToScreen(GetSourcePackages())
        }
        diag.ReportErrorAndWarningCount()
        return success
    }

    private func performStage(stage: CompileStage): Bool {
        if (stage == CompileStage.LOAD_PLUGINS) { return PerformPluginLoad() }
        if (stage == CompileStage.PARSE) { return PerformParse() }
        if (stage == CompileStage.CONDITION_COMPILE) { return PerformConditionCompile() }
        if (stage == CompileStage.IMPORT_PACKAGE) { return PerformImportPackage() }
        if (stage == CompileStage.MACRO_EXPAND) { return PerformMacroExpand() }
        if (stage == CompileStage.AST_DIFF) { return PerformIncrementalScopeAnalysis() }
        if (stage == CompileStage.SEMA) { return PerformSema() }
        if (stage == CompileStage.DESUGAR_AFTER_SEMA) { return PerformDesugarAfterSema() }
        if (stage == CompileStage.GENERIC_INSTANTIATION) { return PerformGenericInstantiation() }
        if (stage == CompileStage.OVERFLOW_STRATEGY) { return PerformOverflowStrategy() }
        if (stage == CompileStage.MANGLING) { return PerformMangling() }
        if (stage == CompileStage.SAVE_CJO) { return PerformCjoSaving() }
        if (stage == CompileStage.CHIR) { return PerformCHIRCompilation() }
        if (stage == CompileStage.CODEGEN) { return PerformCodeGen() }
        if (stage == CompileStage.SAVE_RESULTS) { return PerformResultsSaving() }
        return true
    }

    public func PerformPluginLoad(): Bool {
        if (invocation.globalOptions.pluginPaths.isEmpty()) {
            return true
        }
        loadedPluginPaths.clear()
        CloseLoadedNativeMetaTransformPlugins()
        try {
            if (RegisterCjPlugin()) {
                metaTransformPluginBuilder.SetIsCppPlugin(false)
                return true
            }
        } catch (e: Exception) {
            return false
        }
        for (pluginPath in invocation.globalOptions.pluginPaths) {
            try {
                let metaTransformPlugin = NativeMetaTransformPlugin.Get(pluginPath)
                if (!metaTransformPlugin.IsValid()) {
                    let _ = metaTransformPlugin.Close()
                    CloseLoadedNativeMetaTransformPlugins()
                    DiagnoseInvalidPlugin(pluginPath)
                    return false
                }
                loadedPluginPaths.add(pluginPath)
                loadedNativeMetaTransformPlugins.add(metaTransformPlugin)
            } catch (e: Exception) {
                CloseLoadedNativeMetaTransformPlugins()
                DiagnoseInvalidPlugin(pluginPath)
                return false
            }
        }
        // The managed builder cannot be passed as the opaque C++ builder expected
        // by registerTo. Until that bridge exists, accepting these libraries
        // would report success while executing none of their transformations.
        CloseLoadedNativeMetaTransformPlugins()
        loadedPluginPaths.clear()
        diag.Diagnose(DiagCategory.CHIR, DEFAULT_POSITION,
            "native C++ MetaTransform plugins are not supported by this frontend")
        return false
    }

    private func RegisterCjPlugin(): Bool {
        let firstPlugin = invocation.globalOptions.pluginPaths[0]
        let temporaryHandle = OpenSymbolTable(firstPlugin)
        if (!temporaryHandle.opened) {
            return false
        }
        let execute = GetMethodPointer(temporaryHandle, "executeCHIRPlugins")
        if (execute.isNull()) {
            return false
        }
        let initArgs = ArrayList<(String, String)>()
        for ((name, value) in invocation.globalOptions.environment.allVariables) {
            initArgs.add((name, value))
        }
        let _ = RuntimeInit.GetInstance().InitRuntime(invocation.GetRuntimeLibPath(), initArgs: initArgs)
        let runtimeHandle = OpenSymbolTableSafely(invocation.GetRuntimeLibPath())
        if (!runtimeHandle.opened) {
            return false
        }
        let initLibPointer = GetMethodPointer(runtimeHandle, "InitCJLibrary")
        if (initLibPointer.isNull()) {
            return false
        }
        let initLibFunc = CFunc<(CString) -> Int32>(initLibPointer)
        for (pluginPath in invocation.globalOptions.pluginPaths) {
            let handle = OpenSymbolTableSafely(pluginPath)
            if (!handle.opened) {
                DiagnoseInvalidPlugin(pluginPath)
                return false
            }
            var result: Int32 = 1
            try (path = unsafe { LibC.mallocCString(pluginPath) }.asResource()) {
                result = unsafe { initLibFunc(path.value) }
            }
            if (result != 0) {
                DiagnoseInvalidPlugin(pluginPath)
                return false
            }
        }
        return true
    }

    private func DiagnoseInvalidPlugin(pluginPath: String): Unit {
        diag.DiagnoseRefactor(DiagKindRefactor.not_a_valid_plugin, DEFAULT_POSITION, arguments: [pluginPath])
    }

    private func CloseLoadedNativeMetaTransformPlugins(): Unit {
        for (plugin in loadedNativeMetaTransformPlugins) {
            let _ = plugin.Close()
        }
        loadedNativeMetaTransformPlugins.clear()
    }

    public func PerformParse(): Bool {
        var ret = getCompileStrategy().Parse()
        if (!srcPkgs.isEmpty()) {
            let globalOpts = invocation.globalOptions
            srcPkgs[0].noSubPkg = globalOpts.noSubPkg
            ProfileRecorder.SetPackageName(srcPkgs[0].fullPackageName)
            ProfileRecorder.SetOutputDir(globalOpts.output)
            if (IsNeedSaveIncrCompilationLogFile(globalOpts, invocation.frontendOptions)) {
                let incrLogPath = globalOpts.GenerateCachedPathName(srcPkgs[0].fullPackageName, CACHED_LOG_EXTENSION)
                IncrementalCompilationLogger.GetInstance().InitLogFile(incrLogPath)
                IncrementalCompilationLogger.GetInstance().WriteBuffToFile()
            }
            if (globalOpts.NeedDumpASTToFile()) {
                DumpAST(GetSourcePackages(), globalOpts.output, "parse")
            }
        }
        return ret
    }

    public func PerformConditionCompile(): Bool {
        let ret = getCompileStrategy().ConditionCompile()
        if (!srcPkgs.isEmpty() && invocation.globalOptions.NeedDumpASTToFile()) {
            DumpAST(GetSourcePackages(), invocation.globalOptions.output, "condcomp")
        }
        return ret
    }

    public func PerformImportPackage(): Bool {
        let ret = getCompileStrategy().ImportPackages()
        if (!srcPkgs.isEmpty() && invocation.globalOptions.NeedDumpASTToFile()) {
            DumpAST(GetSourcePackages(), invocation.globalOptions.output, "import")
        }
        return ret
    }

    public func PerformMacroExpand(): Bool {
        let ret = getCompileStrategy().MacroExpand()
        if (ret) {
            importManager.getOrThrow().ReindexSourcePackagesAfterMacroExpand(GetSourcePackages())
        }
        if (!invocation.globalOptions.IsConstEvalEnabled() && !invocation.globalOptions.interpreter) {
            importManager.getOrThrow().DeleteASTLoaders()
        }
        importManager.getOrThrow().ClearPackageBCHIRCache()
        if (invocation.globalOptions.compileTestsOnly && invocation.globalOptions.enableVerbose) {
            PrintTestOnlySourceFiles(srcPkgs)
        }
        if (!srcPkgs.isEmpty() && invocation.globalOptions.NeedDumpASTToFile()) {
            DumpAST(GetSourcePackages(), invocation.globalOptions.output, "macroexp")
        }
        return ret
    }

    public func ExpandDecl(decl: Decl): ArrayList<Decl> {
        let host = MacroHostAdapter(this)
        let expansion = MacroExpansion(host)
        return expansion.ExpandDecl(decl)
    }

    public func PerformIncrementalScopeAnalysis(): Bool {
        if (invocation.globalOptions.compileCjd) {
            return true
        }
        try (recorder = ProfileRecorder("Main Stage", "AST Diff")) {
            CalculateASTCache()
        }
        return true
    }

    public func CalculateASTCache(): Bool {
        if (srcPkgs.isEmpty()) {
            return false
        }
        var terminate = false
        var message = ""
        if (diag.GetErrorCount() != 0) {
            terminate = true
            kind = IncreKind.ROLLBACK
            message = "frontend error detected, roll back to full compilation"
        } else if (srcPkgs[0].IsEmpty()) {
            terminate = true
            kind = IncreKind.EMPTY_PKG
            message = "empty package, skip"
        }
        if (terminate) {
            IncrementalCompilationLogger.GetInstance().LogLn(message)
            return false
        }
        let calculator = ASTCacheCalculator(srcPkgs[0],
            (invocation.globalOptions.enableCompileDebug, invocation.globalOptions.displayLineInfo),
            jobs: Int64(invocation.globalOptions.GetJobs()))
        calculator.Walk()
        rawMangleName2DeclMap = calculator.mangled2Decl
        astCacheInfo = calculator.ret
        declsWithDuplicatedRawMangleName = calculator.duplicatedMangleNames
        directExtends = calculator.directExtends
        fileMap = calculator.fileMap
        order = calculator.order
        return true
    }

    public func PerformSema(): Bool {
        let ret = getCompileStrategy().Sema()
        hasTypeCheckerFlag = true
        let realSemaOk = if (ret) { RunRealSema() } else { false }
        if (!srcPkgs.isEmpty() && invocation.globalOptions.NeedDumpASTToFile()) {
            DumpAST(GetSourcePackages(), invocation.globalOptions.output, "sema")
        }
        if (realSemaOk) {
            FreeIdleMemoryToOS(phase: "sema")
        }
        return ret && realSemaOk
    }

    public func PerformDesugarAfterSema(): Bool {
        testManager.getOrThrow().MarkDeclsForTestIfNeeded(GetSourcePackages())
        getCompileStrategy().DesugarAfterSema()
        if (!invocation.globalOptions.enIncrementalCompilation) {
            testManager.getOrThrow().PrepareToMock(GetSourcePackages())
        }
        if (!srcPkgs.isEmpty() && invocation.globalOptions.NeedDumpASTToFile()) {
            DumpAST(GetSourcePackages(), invocation.globalOptions.output, "desugar")
        }
        return true
    }

    // ImportManager.cpp:291-320 ImportManager::ExportAST.
    public func ExportAST(saveFileWithAbsPath: Bool, pkg: Package): Array<UInt8> {
        return importManager.getOrThrow().ExportAST(saveFileWithAbsPath, pkg)
    }

    public func PerformGenericInstantiation(): Bool {
        if (!importManager.getOrThrow().IsSourceCodeImported()) {
            InternalError("Generic instantiation should not be performed when imported source code is not reparsed.")
            return false
        }
        let semaInstance = faithfulSemaInstance.getOrThrow()
        semaInstance.mangler.ClearManglerCtxTable()
        semaInstance.typeManager.ReleaseSemaQueryCaches()
        let profileGI = invocation.globalOptions.enableTimer
        let beforeClones = if (profileGI) { ASTCloner.GetCloneCount() } else { 0 }
        let beforePartial = if (profileGI) { PartialInstantiation.GetClonedNodeCount() } else { 0 }
        if (!invocation.globalOptions.enIncrementalCompilation) {
            if (getVariable("CJCJ_LEGACY_CLONE_GI") == Some("1")) {
                let genericInstantiationManager = GenericInstantiationManager(semaInstance, testManager.getOrThrow().GetImpl())
                gim = genericInstantiationManager
                genericInstantiationManager.ResetGenericInstantiationStage()
                var resetGlobalState = true
                for (pkg in srcPkgs) {
                    let shadow = genericInstantiationManager.CollectShadowCatalog(pkg, semaInstance)
                    genericInstantiationManager.GenericInstantiatePackage(pkg, resetGlobalState: resetGlobalState)
                    resetGlobalState = false
                    if (diag.GetErrorCount() != 0) {
                        return false
                    }
                    if (let Some(catalog) <- shadow) {
                        genericInstantiationManager.VerifyShadowCatalog(pkg, catalog, semaInstance)
                    }
                }
            } else {
                gim = None
                PartialInstantiation.ResetGlobalMap()
                OverrideFunctionResolver.ClearCache()
                let giMangler = RealCHIRMangler(invocation.globalOptions.enableCompileTest)
                giMangler.DeferContexts(ManglerPackageGroups())
                let policy = InstantiationPolicy(invocation.globalOptions)
                let collectorNodes = [0]
                let record: Option<(Int64) -> Unit> = if (profileGI) { Some({ n: Int64 => collectorNodes[0] += n }) } else { None }
                for (pkg in srcPkgs) {
                    CollectPackageMonoItems(pkg, semaInstance.typeManager, giMangler, policy: policy,
                        testManager: testManager.getOrThrow().GetImpl(), recordAllocations: record)
                    if (diag.GetErrorCount() != 0) { return false }
                    ValidateAndUnsetBoxStatus(pkg, semaInstance)
                    if (diag.GetErrorCount() != 0) { return false }
                }
                if (profileGI) { ProfileRecorder.RecordCodeInfo("GI collector allocated AST nodes", collectorNodes[0]) }
            }
        }
        let typeChecker = FaithfulSemaTypeChecker(Some(semaInstance))
        for (pkg in srcPkgs) {
            let astCtx = semaInstance.GetASTContextByPackage(Some(pkg)).getOrThrow()
            typeChecker.PerformDesugarAfterInstantiation(astCtx, pkg)
        }
        if (profileGI) {
            var clones = 0
            for (pkg in srcPkgs) { clones += pkg.genericInstantiatedDecls.size }
            ProfileRecorder.RecordCodeInfo("GI cloned declarations", clones)
            ProfileRecorder.RecordCodeInfo("GI partial instantiation cloned nodes", PartialInstantiation.GetClonedNodeCount() - beforePartial)
            ProfileRecorder.RecordCodeInfo("GI ASTCloner calls", ASTCloner.GetCloneCount() - beforeClones)
        }
        if (!srcPkgs.isEmpty() && invocation.globalOptions.NeedDumpASTToFile()) {
            DumpAST(GetSourcePackages(), invocation.globalOptions.output, "genericinst")
        }
        return true
    }

    public func PerformOverflowStrategy(): Bool {
        if (invocation.globalOptions.overflowStrategy == OverflowStrategy.NA) {
            return true
        }
        let _ = getCompileStrategy().OverflowStrategy()
        if (!srcPkgs.isEmpty() && invocation.globalOptions.NeedDumpASTToFile()) {
            DumpAST(GetSourcePackages(), invocation.globalOptions.output, "overflow")
        }
        return true
    }

    public func PerformMangling(): Bool {
        mangler = RealCHIRMangler(invocation.globalOptions.enableCompileTest)
        PrepareManglerContexts(mangler)
        for ((_, ctx) in mangler.manglerCtxTable) { ctx.Freeze() }
        mangler.lambdaCounter = Int64(cachedInfo.lambdaCounter)
        ManglingHelpFunction(mangler)
        cachedInfo.lambdaCounter = UInt64(mangler.lambdaCounter)
        mangler.ClearManglerCtxTable()
        if (!srcPkgs.isEmpty() && invocation.globalOptions.NeedDumpAST()) {
            DumpAST(GetSourcePackages(), invocation.globalOptions.output, "mangle", dumpToScreen: invocation.globalOptions.dumpToScreen)
        }
        return true
    }

    private func RunRealSema(): Bool {
        if (srcPkgs.isEmpty()) { return true }
        let compatibleSDKVersion = invocation.globalOptions.passedWhenKeyValue.get("APILevel_level") ?? ""
        for (pkg in srcPkgs) {
            FaithfulDesugarBeforeTypeCheck(pkg,
                desugarMacrocall: invocation.globalOptions.enableMacroInLSP,
                compatibleSDKVersion: compatibleSDKVersion)
        }
        let semaInstance = FaithfulSemaCompilerInstance()
        semaInstance.typeManager = typeManager.getOrThrow().AsFaithfulSemaTypeManager()
        semaInstance.globalOptions = invocation.globalOptions
        semaInstance.kind = kind
        semaInstance.compileStrategy = getCompileStrategy().strategyKind
        semaInstance.buildTrie = buildTrie
        semaInstance.frontendDumpActionIsTypeCheck = invocation.frontendOptions.dumpAction == DumpAction.TYPE_CHECK
        semaInstance.diag = Some(diag.AsBasicDiagnosticEngine())
        semaInstance.mangler = mangler
        for (pkg in this.pkgs) {
            semaInstance.packages.add(pkg)
        }
        for (pkg in srcPkgs) {
            semaInstance.sourcePackages.add(pkg)
        }
        // C++ TypeChecker holds non-owning ImportManager*; re-wrap for Option<SemaImportManager>.
        semaInstance.importManager = Some(importManager.getOrThrow())
        semaInstance.cacheSemaUsage = Some({ info: SemanticInfo => CacheSemaUsage(info) })
        SeedFaithfulSemaResolvedImports(semaInstance)
        let checker = FaithfulSemaTypeChecker(Some(semaInstance))
        checker.TypeCheckForPackages(srcPkgs)
        semaInstance.typeManager.ReleaseSemaQueryCaches()
        for (pkg in srcPkgs) {
            if (let Some(ctx) <- semaInstance.GetASTContextByPackage(Some(pkg))) {
                ctx.ReleaseTypeCheckCache()
            }
        }
        faithfulTypeChecker = Some(checker)
        faithfulSemaInstance = Some(semaInstance)
        return diag.GetErrorCount() == 0
    }

    private func SeedFaithfulSemaResolvedImports(semaInstance: FaithfulSemaCompilerInstance): Unit {
        for (pkg in srcPkgs) {
            if (let Some(packageDecl) <- importManager.getOrThrow().GetPackageDecl(pkg.fullPackageName)) {
                semaInstance.AddResolvedPackageDecl(pkg.fullPackageName, packageDecl)
            }
        }
        for (importedPackage in importManager.getOrThrow().GetAllImportedPackages()) {
            if (!importedPackage.TestAttr(Attribute.IMPORTED)) {
                continue
            }
            if (let Some(packageDecl) <- importManager.getOrThrow().GetPackageDecl(importedPackage.fullPackageName)) {
                semaInstance.packageDecls.add(packageDecl)
                semaInstance.importedPackageDecls.add(packageDecl)
                semaInstance.AddResolvedPackageDecl(importedPackage.fullPackageName, packageDecl)
            } else {
                let packageDecl = RealASTPackageDecl(importedPackage)
                semaInstance.packageDecls.add(packageDecl)
                semaInstance.importedPackageDecls.add(packageDecl)
                semaInstance.AddResolvedPackageDecl(importedPackage.fullPackageName, packageDecl)
            }
        }
        for (pkg in srcPkgs) {
            for (file in pkg.files) {
                for (importSpec in file.imports) {
                    let packageName = importManager.getOrThrow().GetPackageNameByImport(importSpec)
                    if (!packageName.isEmpty()) {
                        semaInstance.AddResolvedImportPackageName(importSpec, packageName,
                            importManager.getOrThrow().IsImportPackage(importSpec))
                    }
                }
                for (group in importManager.getOrThrow().GetImportedDecls(file)) {
                    semaInstance.AddResolvedImportedDecls(file.fileHash, group.name, group.decls)
                }
                let usedMacroDeclsMap = importManager.getOrThrow().GetUsedMacroDecls(file)
                for (macroPackageName in usedMacroDeclsMap.keys()) {
                    if (let Some(decls) <- usedMacroDeclsMap.get(macroPackageName)) {
                        semaInstance.AddResolvedUsedMacroDecls(file.indexOfPackage, macroPackageName, decls)
                    }
                }
            }
        }
        for (srcPkg in srcPkgs) {
            let members = importManager.getOrThrow().GetPackageMembers(srcPkg.fullPackageName)
            for (name in members.keys()) {
                if (let Some(decls) <- members.get(name)) {
                    semaInstance.AddResolvedCjoPackageMemberDecls(srcPkg.fullPackageName, name, decls)
                }
            }
        }
        for (importedPackage in importManager.getOrThrow().GetAllImportedPackages()) {
            let members = importManager.getOrThrow().GetPackageMembers(importedPackage.fullPackageName)
            for (name in members.keys()) {
                if (let Some(decls) <- members.get(name)) {
                    semaInstance.AddResolvedCjoPackageMemberDecls(importedPackage.fullPackageName, name, decls)
                }
            }
        }
        for (srcPkg in srcPkgs) {
            for (importedPackage in importManager.getOrThrow().GetAllImportedPackages()) {
                let members = importManager.getOrThrow().GetPackageMembers(srcPkg.fullPackageName, importedPackage.fullPackageName)
                for (name in members.keys()) {
                    if (let Some(decls) <- members.get(name)) {
                        semaInstance.AddResolvedPackageMemberDecls(importedPackage.fullPackageName, name, decls)
                    }
                }
            }
        }
        for (implicitPackage in importManager.getOrThrow().GetAllImportedPackages()) {
            for (file in implicitPackage.files) {
                for (decl in file.exportedInternalDecls) {
                    if (decl.TestAttr(Attribute.IMPLICIT_USED)) {
                        semaInstance.AddResolvedImplicitPackageMemberDecl(implicitPackage.fullPackageName,
                            decl.identifier.Val(), decl)
                    }
                }
            }
        }
    }

    public func GenerateCHIRForPkg(pkg: Package): Bool {
        if (pkg.files.isEmpty()) {
            return true
        }
        RegisterMacroCallDiagInfos(diag, pkg)
        // CHIR.cpp:1376-1390 releases AST during conversion. Capture frontend
        // result metadata first so neither success nor error handling keeps pkg live.
        let chirPkg = CHIRPackage(pkg.fullPackageName)
        chirPkg.fileCount = pkg.files.size
        for (file in pkg.files) {
            for (decl in file.decls) {
                collectCHIRDeclSummary(chirPkg, decl)
            }
        }
        for (decl in pkg.srcImportedNonGenericDecls) {
            collectCHIRDeclSummary(chirPkg, decl)
        }
        chirPkg.declCount = chirPkg.mangleNames.size
        let packageName = pkg.fullPackageName
        let packagePosition = PackageDiagnosticPosition(pkg)
        if (let Some(realPkg) <- BuildRealCHIRForASTPackage(this, pkg)) {
            chirData.getOrThrow().AppendNewRealPackage(realPkg)
            chirInfo.varInitDepMap.clear()
            for ((rawMangledName, initFuncName) in GetVarInitDepMap(realPkg)) {
                chirInfo.varInitDepMap[rawMangledName] = initFuncName
            }
        } else {
            if (diag.GetErrorCount() != 0) {
                return false
            }
            diag.Diagnose(DiagCategory.CHIR, packagePosition,
                "unsupported construct in package '" + packageName +
                "' (not yet implemented in real pipeline)")
            return false
        }
        chirData.getOrThrow().AppendNewPackage(chirPkg)
        chirData.getOrThrow().SetConstVarInitFuncs(chirPkg, chirPkg.constVarInitFuncs)
        return true
    }

    public func PerformCHIRCompilation(): Bool {
        mangler.ClearManglerCtxTable()
        typeManager.getOrThrow().ReleasePostSemaCaches()
        let options = invocation.globalOptions
        // The ordinary pipeline has completed Sema, instantiation and CJO saving.
        // CHIR may still resolve overrides through TypeManager, which does not use these node caches.
        if (options.outputMode != OutputMode.CHIR && options.emitCHIRPhase != CandidateEmitCHIRPhase.RAW &&
            !isCJLint && !options.enIncrementalCompilation && !options.cjdbMode) {
            for (pkg in srcPkgs) {
                if (let Some(ctx) <- GetASTContextByPackage(pkg)) {
                    ctx.ReleaseTypeCheckCache()
                }
            }
        }
        chirData.getOrThrow().ClearRealPackages()
        FreeIdleMemoryToOS(phase: "post-sema")
        var ret = true
        let sourcePackagesCHIR = GetSourcePackages()
        let pkgsOrderedCHIR = packageManager.getOrThrow().GetBuildOrders()
        for (group in pkgsOrderedCHIR) {
            if (group.isEmpty()) {
                continue
            }
            let wanted = group[0].fullPackageName
            var index: Int64 = 0
            while (index < sourcePackagesCHIR.size) {
                if (sourcePackagesCHIR[index].fullPackageName == wanted) {
                    let pkg = sourcePackagesCHIR.remove(at: index)
                    ret = ret && GenerateCHIRForPkg(pkg)
                    break
                }
                index++
            }
        }
        while (!sourcePackagesCHIR.isEmpty()) {
            let pkg = sourcePackagesCHIR.remove(at: 0)
            ret = ret && GenerateCHIRForPkg(pkg)
        }
        if (ret && srcPkgs.size > 1 && invocation.globalOptions.outputMode != OutputMode.CHIR && !isCJLint) {
            try (recorder = ProfileRecorder("AST to CHIR Translation", "ClearASTResources")) {
                DestroyASTResources()
            }
        }
        diag.EmitCategoryDiagnostics(DiagCategory.CHIR)
        return ret
    }

    public func DumpTokens(): Bool {
        var ret = true
        for (filePath in srcFilePaths) {
            let readResult = ReadFileContent(filePath)
            if (!readResult[0]) {
                diag.Diagnose(DiagCategory.IMPORT_PACKAGE, DEFAULT_POSITION,
                    "failed to read source file '" + filePath + "': " + readResult[2])
                ret = false
                continue
            }
            let fileID = GetSourceManager().AddSource(GetAbsPath(filePath) ?? filePath, readResult[1])
            let lexer = CangjieLexer(fileID, readResult[1], diag.AsBasicDiagnosticEngine(), GetSourceManager())
            while (true) {
                let tok = lexer.Next()
                if (tok.kind == CangjieTokenKind.END) {
                    break
                }
                let position = "<" + filePath + ":" + tok.Begin().line.toString() + ":" +
                    tok.Begin().column.toString() + ">"
                if (tok.kind == CangjieTokenKind.NL) {
                    println((if (tok.equalsValue("\n")) { "\\n" } else { "\\r\\n" }) + " " +
                        TokenKindValue(tok.kind) + " " + position)
                } else if (tok.kind == CangjieTokenKind.COMMENT) {
                    println(TokenKindValue(tok.kind) + " " + position)
                } else {
                    println(tok.Value() + " " + TokenKindValue(tok.kind) + " " + position)
                }
            }
        }
        return ret
    }

    public func DumpSymbols(): Unit {
        PrintSymbolTable(this)
    }

    public func DumpMacro(): Unit {
        println("Dump tokens after macro expansion.")
        println("==== Start Dumping ====\n")
        for (tokens in tokensEvalInMacro) {
            println(tokens)
        }
    }

    public func PerformCodeGen(): Bool {
        return true
    }

    public func PerformCjoSaving(): Bool {
        return true
    }

    public func PerformResultsSaving(): Bool {
        return true
    }

    public func GetPackages(): ArrayList<Package> {
        return pkgs
    }

    public func GetSourcePackages(): ArrayList<Package> {
        let out = ArrayList<Package>()
        for (pkg in srcPkgs) {
            out.add(pkg)
        }
        return out
    }

    public func GetTypeChecker(): FaithfulSemaTypeChecker {
        return faithfulTypeChecker.getOrThrow()
    }

    public func GetSourceManager(): SourceManager {
        return sm
    }

    public func GetASTContextByPackage(pkg: Package): Option<ASTContext> {
        // PreTypeCheck owns the populated symbol/lookup context, including when
        // SEMA reports errors in incomplete source. Do not substitute the empty
        // parse context, or a same-named but different package, after that stage.
        if (let Some(semaInstance) <- faithfulSemaInstance) {
            return semaInstance.GetASTContextByPackage(Some(pkg))
        }
        return pkgCtxMap.get(pkg.fullPackageName)
    }

    public func GetDepPkgInfo(): ArrayList<String> {
        return depPackageInfo
    }

    public func ImportPackages(): Bool {
        if (cangjieHome.isEmpty()) {
            if (!DetectCangjieHome()) {
                return false
            }
        }
        if (cangjieModules.isEmpty()) {
            if (!DetectCangjieModules()) {
                return false
            }
        }
        AddSourceToMember()
        if (invocation.globalOptions.scanDepPkg) {
            importManager.getOrThrow().UpdateSearchPath(cangjieModules)
            importManager.getOrThrow().AddArkTSSupportImports(pkgs, sources: Some(GetSourceManager()))
            depPackageInfo.clear()
            let generated = if (!invocation.globalOptions.inputCjoFile.isEmpty()) {
                importManager.getOrThrow().GeneratePkgDepInfoByCjo(invocation.globalOptions.inputCjoFile)
            } else {
                importManager.getOrThrow().GeneratePkgDepInfo(pkgs)
            }
            for (info in generated) {
                depPackageInfo.add(info)
            }
            return true
        }
        if (!importManager.getOrThrow().BuildIndex(cangjieModules, invocation.globalOptions, pkgs)) {
            return false
        }
        MergePackages()
        ModularizeCompilation()
        return true
    }

    public func GetExtendDecls(queryType: ExtendMemberQueryType): ArrayList<ExtendDecl> {
        let semaTypeManager = typeManager.getOrThrow().AsFaithfulSemaTypeManager()
        match (queryType) {
            case ByTy(ty) => return semaTypeManager.GetAllExtendsByTy(ty)
            case ByInheritableDecl(decl) => return semaTypeManager.GetDeclExtends(decl)
        }
    }

    private func CollectInheritMember(id: InheritableDecl, members: ArrayList<Decl>): Unit {
        for (superType in id.inheritedTypes) {
            if (let Some(target) <- superType.GetTarget()) {
                if (let Some(targetDecl) <- (target as InheritableDecl)) {
                    CollectInheritMember(targetDecl, members)
                }
            }
        }
        if (id.astKind != ASTKind.INTERFACE_DECL) {
            return
        }
        for (m in id.GetMemberDecls()) {
            if (!m.TestAttr(Attribute.ABSTRACT)) {
                members.add(m)
            }
        }
    }

    public func GetAllVisibleExtendMembers(queryType: ExtendMemberQueryType, curFile: File): ArrayList<Decl> {
        let extends = GetExtendDecls(queryType)
        let members = ArrayList<Decl>()
        let exprTy: Option<Ty> = match (queryType) {
            case ByTy(ty) => Some(ty)
            case ByInheritableDecl(decl) => decl.GetTy()
        }
        if (!Ty.IsTyCorrect(exprTy)) {
            return ArrayList<Decl>()
        }
        let realExprTy = exprTy.getOrThrow()
        for (e in extends) {
            if (!importManager.getOrThrow().IsExtendAccessible(curFile, e, None)) {
                continue
            }
            let extendMember = e.GetMemberDecls()
            if (curFile.curPackage.getOrThrow().fullPackageName == e.fullPackageName) {
                for (m in extendMember) {
                    members.add(m)
                }
            } else {
                for (m in extendMember) {
                    if (importManager.getOrThrow().IsExtendMemberAccessible(curFile, m, realExprTy, None)) {
                        members.add(m)
                    }
                }
            }
            CollectInheritMember(e, members)
            TypeCheckReferenceRemoveTargetNotMeetExtendConstraint(
                typeManager.getOrThrow().AsFaithfulSemaTypeManager(), Some(realExprTy), members)
        }
        return members
    }

    public func GetGivenReferenceTarget(ctx: ASTContext, scopeName: String, expr: Expr, hasLocalDecl: Bool): Candidate {
        if (let None <- faithfulTypeChecker) {
            return Candidate()
        }
        return GetTypeChecker().SynReferenceSeparately(ctx, scopeName, expr, hasLocalDecl)
    }

    public func UpdateAndWriteCachedInfoToDisk(updateCachedInfo: () -> Unit): Bool {
        if (!ShouldWriteCacheFile()) {
            return true
        }
        updateCachedInfo()
        return WriteCachedInfo()
    }

    public func UpdateMangleNameForCachedInfo(): Unit {
        for ((rawMangle, topCache) in cachedInfo.curPkgASTCache) {
            UpdateTopLevelDeclMangleNameForCachedInfo(rawMangleName2DeclMap, rawMangle, topCache)
        }
        for ((rawMangle, topCache) in cachedInfo.importedASTCache) {
            UpdateTopLevelDeclMangleNameForCachedInfo(rawMangleName2DeclMap, rawMangle, topCache)
        }
    }

    public func UpdateCachedInfo(): Unit {
        UpdateMangleNameForCachedInfo()
    }

    public func GetCHIRContext(): CHIRContext {
        return chirData.getOrThrow().GetCHIRContext()
    }

    public func GetAllCHIRPackages(): ArrayList<CHIRPackage> {
        return chirData.getOrThrow().GetAllCHIRPackages()
    }

    func ReleaseGeneratedCHIR(packageName: String): Unit {
        let data = chirData.getOrThrow()
        let summaries = data.GetAllCHIRPackages()
        if (summaries.size <= 1) {
            FreeCHIRData()
            return
        }
        // Later packages share the context's type and allocation tables.
        // Drop the completed package roots and keep that context until the last package.
        data.SetCurrentCHIRPackage(None)
        data.SetCurrentRealCHIRPackage(None)
        for (i in 0..summaries.size) {
            if (summaries[i].name == packageName) {
                summaries.remove(at: i)
                break
            }
        }
        let contextPackages = data.GetCHIRContext().packages
        for (i in 0..contextPackages.size) {
            if (contextPackages[i].name == packageName) {
                contextPackages.remove(at: i)
                break
            }
        }
        data.RemoveArenaPackage(packageName)
        let packages = data.GetAllRealCHIRPackages()
        for (i in 0..packages.size) {
            if (packages[i].GetName() == packageName) {
                packages.remove(at: i)
                break
            }
        }
        ReleasePhaseFreeHeap(phase: "post-codegen")
    }

    public func FreeCHIRData(): Unit {
        if (let Some(data) <- chirData) {
            data.SetCurrentCHIRPackage(None)
            data.ClearRealPackages()
            chirData = None
            ReleasePhaseFreeHeap(phase: "post-codegen")
        }
    }

    // C++ CompilerInstance.h:534-536 HasTypeChecker — typeChecker != nullptr.
    public func HasTypeChecker(): Bool {
        return faithfulTypeChecker.isSome()
    }

    public func IsBuildTrie(): Bool {
        return buildTrie
    }

    public func SetBuildTrie(flag: Bool): Unit {
        buildTrie = flag
    }

    public func DeserializeCHIR(): Bool {
        try {
            let pkg = ChirArenaDeserializer.Deserialize(invocation.frontendOptions.chirDeserializePath)
            FSFile.writeTo("deserialized.chir", ChirArenaPrinter.PrintPackage(pkg).toArray())
            return true
        } catch (e: Exception) {
            eprintln("failed to dump CHIR: " + e.message)
            return false
        }
    }

    public func RefreshASTContexts(): Unit {
        MergePackages()
    }

    private func AddSourceToMember(): Unit {
        pkgs.clear()
        for (pkg in GetSourcePackages()) {
            pkgs.add(pkg)
        }
    }

    private func getCompileStrategy(): CompileStrategy {
        if (let Some(strategy) <- compileStrategy) {
            return strategy
        }
        let strategy = FullCompileStrategy(this)
        compileStrategy = Some(strategy)
        return strategy
    }

    private func MergePackages(): Unit {
        pkgCtxMap.clear()
        for (pkg in srcPkgs) {
            if (pkgCtxMap.contains(pkg.fullPackageName)) {
                pkgCtxMap.remove(pkg.fullPackageName)
            }
            pkgCtxMap.add(pkg.fullPackageName, ASTContext(pkg))
        }
    }

    private func DetectCangjieHome(): Bool {
        if (invocation.globalOptions.environment.cangjieHome.hasValue) {
            cangjieHome = invocation.globalOptions.environment.cangjieHome.value
            return true
        }
        if (!invocation.globalOptions.cangjieHome.isEmpty()) {
            cangjieHome = invocation.globalOptions.cangjieHome
            return true
        }
        if (invocation.globalOptions.executablePath.isEmpty()) {
            diag.DiagnoseRefactor(DiagKindRefactor.frontend_failed_to_detect_cangjie_home,
                DEFAULT_POSITION, arguments: ["can not resolve executable path"])
            return false
        }
        let exeAbs = GetAbsPath(invocation.globalOptions.executablePath) ?? invocation.globalOptions.executablePath
        cangjieHome = JoinPath(GetDirPath(exeAbs), "..")
        if (!FileExist(cangjieHome) || !FileExist(JoinPath(cangjieHome, "modules"))) {
            diag.DiagnoseRefactor(DiagKindRefactor.frontend_failed_to_detect_cangjie_home,
                DEFAULT_POSITION, arguments: ["invalid cjc home"])
            return false
        }
        return true
    }

    private func DetectCangjieModules(): Bool {
        if (cangjieHome.isEmpty()) {
            diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                DiagKindRefactor.frontend_failed_to_detect_cangjie_modules,
                MakeRange(DEFAULT_POSITION, DEFAULT_POSITION), arguments: ["cangjie home is empty"]).Emit()
            return false
        }
        let libPathName = invocation.globalOptions.GetCangjieLibTargetPathName()
        if (libPathName.isEmpty()) {
            diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                DiagKindRefactor.frontend_failed_to_detect_cangjie_modules,
                MakeRange(DEFAULT_POSITION, DEFAULT_POSITION), arguments: ["target library path name is empty"]).Emit()
            return false
        }
        cangjieModules = JoinPath(JoinPath(cangjieHome, "modules"), libPathName)
        if (!FileExist(cangjieModules)) {
            diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                DiagKindRefactor.frontend_failed_to_detect_cangjie_modules,
                MakeRange(DEFAULT_POSITION, DEFAULT_POSITION),
                arguments: ["target library path is not exist : " + cangjieModules]).Emit()
            return false
        }
        return true
    }

    private func ModularizeCompilation(): Bool {
        for (bcPkg in invocation.globalOptions.bcPackageNames) {
            if (!importManager.getOrThrow().AnalyzeDepStdPkgsOfBC(bcPkg)) {
                return false
            }
        }
        for (objFile in importManager.getOrThrow().GetUsedSTDLibFiles(DepType.DIRECT)) {
            invocation.globalOptions.directBuiltinDependencies.add(objFile)
        }
        for (objFile in importManager.getOrThrow().GetUsedSTDLibFiles(DepType.INDIRECT)) {
            invocation.globalOptions.indirectBuiltinDependencies.add(objFile)
        }
        return packageManager.getOrThrow().ResolveDependence(pkgs)
    }

    public func CacheCompileArgs(): Unit {
        cachedInfo.compileArgs.clear()
        for (arg in invocation.globalOptions.ToSerialized()) { cachedInfo.compileArgs.add(arg) }
    }

    // C++ src/Frontend/CompilerInstance.cpp:510-529.
    private func CacheSemaUsage(info: SemanticInfo): Unit {
        for ((decl, usage) in cachedInfo.semaInfo.usages) {
            if (decl.toBeCompiled) {
                continue
            }
            var usageDecl = decl
            if (let Some(mainDecl) <- (decl as MainDecl)) {
                if (let Some(desugarDecl) <- mainDecl.desugarDecl) {
                    usageDecl = desugarDecl
                }
            } else if (let Some(macroDecl) <- (decl as MacroDecl)) {
                if (let Some(desugarDecl) <- macroDecl.desugarDecl) {
                    usageDecl = desugarDecl
                }
            }
            if (info.usages.contains(usageDecl)) {
                info.usages[usageDecl] = usage
            }
        }
        cachedInfo.semaInfo = info
    }

    private func WriteCachedInfo(): Bool {
        if (srcPkgs.isEmpty()) {
            return true
        }
        // IncrementalScopeAnalysis.cpp:473-474 updates this cache before the existing writer consumes it.
        cachedInfo.curPkgASTCache.clear()
        for ((mangle, declCache) in astCacheInfo) { cachedInfo.curPkgASTCache[mangle] = declCache }
        let path = invocation.globalOptions.GenerateCachedPathName(srcPkgs[0].fullPackageName, CACHED_AST_EXTENSION)
        return WriteCache(srcPkgs[0], cachedInfo, order, path)
    }

    private func ShouldWriteCacheFile(): Bool {
        if (!invocation.globalOptions.enIncrementalCompilation) {
            return false
        }
        if (invocation.globalOptions.printVersionOnly || invocation.globalOptions.showUsage) {
            InternalError("'printVersionOnly' or 'showUsage' cannot be true.")
        }
        if (invocation.frontendOptions.dumpAction != DumpAction.NO_ACTION) {
            return false
        }
        if (invocation.globalOptions.IsEmitCHIREnable()) {
            return false
        }
        if (invocation.globalOptions.compileCjd) {
            return false
        }
        if (srcPkgs.size != 1) {
            // C++ src/Frontend/CompilerInstance.cpp:513-520 (7a1666e7).
            return false
        }
        if (!invocation.globalOptions.compilePackage && invocation.globalOptions.srcFiles.isEmpty() &&
            !invocation.globalOptions.inputObjs.isEmpty()) {
            return false
        }
        if (srcPkgs[0].IsEmpty() || kind == IncreKind.NO_CHANGE) {
            return false
        }
        return true
    }

    private func ManglerPackageGroups(): HashMap<String, ArrayList<Package>> {
        let groups = HashMap<String, ArrayList<Package>>()
        let packages = ArrayList<Package>(srcPkgs)
        let seen = HashSet<Int64>()
        packages.add(all: importManager.getOrThrow().GetAllImportedPackages())
        for (pkg in packages where seen.add(pkg.objectId)) {
            let name = RealManglerContext.ReduceUnitTestPackageName(pkg.fullPackageName)
            if (let Some(group) <- groups.get(name)) {
                group.add(pkg)
            } else {
                groups[name] = ArrayList<Package>([pkg])
            }
        }
        return groups
    }

    private func PrepareManglerContexts(baseMangler: RealBaseMangler): Unit {
        let jobs = Int64(invocation.globalOptions.GetJobs())
        let parallel = jobs > 1 && !invocation.globalOptions.disableManglingConcurrency
        let groups = ManglerPackageGroups()
        for (group in groups.values()) { baseMangler.PrepareContextForPackage(group[0], localVisits: parallel) }
        if (!parallel || groups.size <= 1) {
            for ((name, group) in groups) {
                let ctx = baseMangler.manglerCtxTable[name]
                for (pkg in group) { baseMangler.CollectLocalDecls(ctx, pkg) }
            }
            return
        }
        let tasks = TaskQueue(jobs)
        let results = ArrayList<TaskResult<Unit>>(groups.size)
        for ((name, group) in groups) {
            let ctx = baseMangler.manglerCtxTable[name]
            results.add(tasks.AddTask<Unit>({ =>
                // A package and its $test counterpart share context ordinals.
                for (pkg in group) { baseMangler.CollectLocalDecls(ctx, pkg) }
            }))
        }
        tasks.RunInBackground()
        tasks.WaitForAllTasksCompleted()
        for (result in results) { result.get() }
    }

    internal func CollectManglingDecls(): ArrayList<(String, Decl)> {
        let topDecls = ArrayList<(String, Decl)>()
        let seen = HashSet<ManglingDeclKey>()
        let deduplicatedEmplace = { decl: Decl, pkgName: String =>
            if (decl.TestAttr(Attribute.IMPORTED) && !decl.isUsedImports) {
                return
            }
            if (seen.add(ManglingDeclKey(pkgName, decl))) {
                topDecls.add((pkgName, decl))
            }
        }

        for (pkg in GetPackages()) {
            for (file in pkg.files) {
                for (decl in file.decls) {
                    deduplicatedEmplace(decl, pkg.fullPackageName)
                }
            }
            for (decl in pkg.genericInstantiatedDecls) {
                deduplicatedEmplace(decl, pkg.fullPackageName)
            }
        }
        for (pkg in importManager.getOrThrow().GetAllImportedPackages()) {
            if (!pkg.TestAttr(Attribute.IMPORTED)) {
                continue
            }
            for (file in pkg.files) {
                for (decl in file.decls) {
                    deduplicatedEmplace(decl, pkg.fullPackageName)
                }
                for (decl in file.exportedInternalDecls) {
                    deduplicatedEmplace(decl, pkg.fullPackageName)
                }
            }
            for (decl in pkg.genericInstantiatedDecls) {
                if (decl.IsNominalDecl()) {
                    deduplicatedEmplace(decl, pkg.fullPackageName)
                }
            }
        }
        return topDecls
    }

    private func ManglingHelpFunction(baseMangler: RealBaseMangler): Unit {
        let parallelNum = if (invocation.globalOptions.disableManglingConcurrency) {
            1
        } else {
            Int64(invocation.globalOptions.GetJobs())
        }
        DoMangling(baseMangler, parallelNum, CollectManglingDecls())
    }

    private func DoNewMangling(
        baseMangler: RealBaseMangler,
        decls: ArrayList<(String, Decl)>,
        start: Int64,
        end: Int64
    ): (ArrayList<PendingMangledDecl>, Int64) {
        let mangledDecls = ArrayList<PendingMangledDecl>()
        let prefix = ArrayList<Node>()
        let prefixCalls = [0i64]
        var idx = start
        while (idx < end) {
            let pkgName = decls[idx][0]
            let decl = decls[idx][1]
            let pre = { node: Node =>
                // Only the Decl (Mangle) and LambdaExpr (MangleLambda) branches below read the filtered
                // prefix, so skip the O(depth) filter + ArrayList allocation for every other visited node.
                // `prefix` is a placeholder in that case and is never read.
                let filteredPrefix = if (MangleNeedsFilteredPrefix(node)) {
                    prefixCalls[0]++
                    getMangleFilteredPrefix(prefix)
                } else {
                    prefix
                }
                let action = if (let Some(curDecl) <- (node as Decl)) {
                    curDecl.fullPackageName = pkgName
                    if (curDecl.astKind == ASTKind.MAIN_DECL) {
                        VisitAction.WALK_CHILDREN
                    } else if (curDecl.astKind == ASTKind.MACRO_DECL) {
                        if (let Some(desugarDecl) <- curDecl.GetDesugarDecl()) {
                            let desugarMangledName = baseMangler.Mangle(desugarDecl)
                            desugarDecl.mangledName = desugarMangledName
                        }
                        VisitAction.WALK_CHILDREN
                    } else if (!Ty.IsTyCorrect(curDecl.GetTy())) {
                        VisitAction.SKIP_CHILDREN
                    } else {
                        let mangledName = baseMangler.Mangle(curDecl, filteredPrefix)
                        curDecl.mangledName = mangledName
                        mangledDecls.add(PendingMangledDecl(curDecl, mangledName))
                        VisitAction.WALK_CHILDREN
                    }
                } else if (let Some(lambda) <- (node as LambdaExpr)) {
                    if (lambda.TestAttr(Attribute.GENERIC) || !Ty.IsTyCorrect(lambda.GetTy())) {
                        VisitAction.SKIP_CHILDREN
                    } else {
                        let mangledName = baseMangler.MangleLambda(lambda, filteredPrefix)
                        lambda.mangledName = mangledName
                        VisitAction.WALK_CHILDREN
                    }
                } else if (let Some(_) <- (node as Annotation)) {
                    VisitAction.SKIP_CHILDREN
                } else {
                    VisitAction.WALK_CHILDREN
                }
                prefix.add(node)
                action
            }
            let post = { _: Node =>
                prefix.remove(at: prefix.size - 1)
                VisitAction.KEEP_DECISION
            }
            Walker(decl, visitPre: pre, visitPost: post).Walk()
            idx++
        }
        return (mangledDecls, prefixCalls[0])
    }

    private func DoMangling(
        baseMangler: RealBaseMangler,
        parallelNum: Int64,
        topDecls: ArrayList<(String, Decl)>
    ): Unit {
        let mergeMangledDecls = { pendingDecls: ArrayList<PendingMangledDecl> =>
            for (pending in pendingDecls) {
                mangledName2DeclMap[pending.mangledName] = pending.astDecl
            }
        }
        if (parallelNum == 1) {
            let (pending, prefixCalls) = DoNewMangling(baseMangler, topDecls, 0, topDecls.size)
            mergeMangledDecls(pending)
            mangleFilteredPrefixCalls.fetchAdd(prefixCalls)
            return
        }

        let batchSize: Int64 = 30
        let tasksNum = (topDecls.size + batchSize - 1) / batchSize
        var start: Int64 = 0
        let taskQueue = TaskQueue(parallelNum)
        let taskResults = ArrayList<TaskResult<(ArrayList<PendingMangledDecl>, Int64)>>()
        for (_ in 0..tasksNum) {
            let taskStart = start
            let batchEnd = start + batchSize
            let taskEnd = if (batchEnd < topDecls.size) { batchEnd } else { topDecls.size }
            taskResults.add(taskQueue.AddTask<(ArrayList<PendingMangledDecl>, Int64)>({ =>
                DoNewMangling(baseMangler, topDecls, taskStart, taskEnd)
            }))
            start += batchSize
        }
        taskQueue.RunInBackground()
        taskQueue.WaitForAllTasksCompleted()
        let completed = ArrayList<ArrayList<PendingMangledDecl>>()
        var firstFailure: Option<Exception> = None
        var prefixCalls: Int64 = 0
        for (result in taskResults) {
            try {
                let (pending, calls) = result.get()
                completed.add(pending)
                prefixCalls += calls
            } catch (e: Exception) {
                if (firstFailure.isNone()) { firstFailure = Some(e) }
            }
        }
        if (let Some(e) <- firstFailure) { throw e }
        for (pending in completed) { mergeMangledDecls(pending) }
        mangleFilteredPrefixCalls.fetchAdd(prefixCalls)
    }

    private func getMangleFilteredPrefix(prefix: ArrayList<Node>): ArrayList<Node> {
        let filteredPrefix = ArrayList<Node>()
        for (node in prefix) {
            if (filteredPrefix.size != 0) {
                if (let Some(expr) <- (filteredPrefix[filteredPrefix.size - 1] as Expr)) {
                    if (let Some(nodeExpr) <- (node as Expr)) {
                        if (let Some(desugarExpr) <- expr.desugarExpr) {
                            if (refEq(desugarExpr, nodeExpr)) {
                                filteredPrefix.remove(at: filteredPrefix.size - 1)
                            }
                        }
                    }
                }
            }
            filteredPrefix.add(node)
        }
        filteredPrefix
    }

    private func collectCHIRDeclSummary(chirPkg: CHIRPackage, decl: Decl): Unit {
        if (decl.TestAttr(Attribute.IMPORTED) && !decl.isUsedImports) {
            return
        }
        let name = if (decl.mangledName.isEmpty()) {
            "_C" + (chirPkg.name + "." + decl.identifier.Val()).replace(".", "_")
        } else {
            decl.mangledName
        }
        chirPkg.mangleNames.add(name)
        if (decl.astKind == ASTKind.VAR_DECL || decl.astKind == ASTKind.PROP_DECL) {
            chirPkg.constVarInitFuncs.add(name + ".init")
        }
        for (member in decl.GetMemberDecls()) {
            collectCHIRDeclSummary(chirPkg, member)
        }
    }
}

private func IsNeedSaveIncrCompilationLogFile(globalOpts: GlobalOptions, frontOpts: FrontendOptions): Bool {
    if (!globalOpts.enIncrementalCompilation) {
        return false
    }
    if (globalOpts.scanDepPkg) {
        return false
    }
    if (frontOpts.dumpAction != DumpAction.NO_ACTION) {
        return false
    }
    if (globalOpts.compileCjd) {
        return false
    }
    return true
}

private func PrintTestOnlySourceFiles(srcPkgs: ArrayList<Package>): Unit {
    print("Source files to compile for the test-only mode: {")
    var emitted = false
    for (pkg in srcPkgs) {
        for (srcFile in pkg.files) {
            if (emitted) {
                print(", ")
            }
            print(pkg.fullPackageName + "::" + srcFile.fileName)
            emitted = true
        }
    }
    println("}")
}

private var astDumpDir: String = ""
private var astDumpDirInitialized: Bool = false
private var astDumpFileNum: Int64 = 0

private func DumpASTToScreen(srcPkgs: ArrayList<Package>): Unit {
    for (pkg in srcPkgs) {
        print(PrintNode(pkg))
    }
}

private func DumpAST(srcPkgs: ArrayList<Package>, outputOfProduct: String, prefix: String, dumpToScreen!: Bool = false): Unit {
    if (srcPkgs.isEmpty()) {
        return
    }
    if (dumpToScreen) {
        DumpASTToScreen(srcPkgs)
        return
    }
    let pkgName = srcPkgs[0].fullPackageName
    if (!astDumpDirInitialized) {
        astDumpDir = if (IsDir(outputOfProduct)) {
            JoinPath(outputOfProduct, pkgName + "_AST")
        } else {
            GetFileBase(outputOfProduct) + "_AST"
        }
        if (FileExist(astDumpDir)) {
            let _ = RemoveDirectoryRecursively(astDumpDir)
        }
        if (!CreateDirs(astDumpDir + DIR_SEPARATOR)) {
            return
        }
        astDumpDirInitialized = true
        astDumpFileNum = 0
    }
    let realDirPath = GetAbsPath(astDumpDir)
    if (let None <- realDirPath) {
        return
    }
    let dumpPath = JoinPath(realDirPath.getOrThrow(), astDumpFileNum.toString() + "_" + prefix + "_ast.txt")
    let rendered = PrintNode(srcPkgs[0])
    if (WriteFileContent(dumpPath, rendered)) {
        astDumpFileNum++
    }
}

// DoNewMangling consumes the filtered walk prefix only for Decl nodes (BaseMangler.Mangle) and LambdaExpr
// nodes (BaseMangler.MangleLambda); every other node kind (exprs, patterns, types, annotations, ...) never
// reads it, so the prefix is filtered lazily for those two kinds only.
func MangleNeedsFilteredPrefix(node: Node): Bool {
    return (node is Decl) || (node is LambdaExpr)
}
