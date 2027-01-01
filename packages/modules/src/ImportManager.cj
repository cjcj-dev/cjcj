package cjcj::modules

import cjcj::ast.*
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticBuilder, SourceManager}
import cjcj::option.{OutputMode, GlobalOptions}
import cjcj::utils.{AST_PACKAGE_NAME, CORE_PACKAGE_NAME, DynamicCast, SERIALIZED_FILE_EXTENSION, SYNC_PACKAGE_NAME,
    CJC_ASSERT, InternalError, FileUtil, STANDARD_LIBS}
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.Range as BasicRange
import std.collection.*
import std.sort.sort

public class ImportedDeclGroup {
    public var name: String = ""
    public let decls: ArrayList<Decl> = ArrayList<Decl>()

    public init() {}

    public init(name: String, decls: ArrayList<Decl>) {
        this.name = name
        for (decl in decls) {
            this.decls.add(decl)
        }
    }
}

// A member may implement several interfaces, including inherited ones. Keep a
// hidden match for diagnostics only if no accessible match exists.
public func FindImplementingInterface(extendDecl: ExtendDecl, matches: (Decl) -> Bool,
    accessible: (Type) -> Bool): (Bool, Option<Type>) {
    let pending = ArrayList<Type>(extendDecl.inheritedTypes)
    let visited = HashSet<Decl>()
    var hidden: Option<Type> = None
    var index = 0
    while (index < pending.size) {
        let iface = pending[index]
        index++
        let target = Ty.GetInheritableDeclPtrOfTy(iface.GetTy()) ?? continue
        if (!visited.add(target)) { continue }
        for (candidate in target.GetMemberDecls()) {
            if (!matches(candidate)) { continue }
            if (accessible(iface)) { return (true, None) }
            if (hidden.isNone()) { hidden = Some(iface) }
            break
        }
        for (parent in target.inheritedTypes) { pending.add(parent) }
    }
    return (false, hidden)
}

let STD_MACRO_PACKAGES: Array<String> = [
    "std.unittest.testmacro",
    "std.unittest.mock.mockmacro",
    "std.deriving"
]

func IsStdMacroPackage(fullPackageName: String): Bool {
    for (packageName in STD_MACRO_PACKAGES) {
        if (packageName == fullPackageName) {
            return true
        }
    }
    return false
}

public open class ImportManager <: SemaCjoManager & MacroHostImportManager {
    let diag: CjoDiagnostics
    let typeManager: CjoTypeManager
    let globalOptions: GlobalOptions
    let searchPath: ArrayList<String> = ArrayList<String>()
    // Resolved .cjo paths; "" records a miss. Only the resolving thread uses it.
    private let cjoPathCache = HashMap<String, String>()
    private var cjoPathCacheSearchPath: Array<String> = Array<String>()
    // Host-tuple modules directory for cross-compilation macro .cjo fallback.
    // Kept separate from searchPath so ordinary target imports never resolve host stdlibs.
    private var hostModulesPath: String = ""
    private let hostCjoPathCache = HashMap<String, String>()
    let importedPackages: ArrayList<Package> = ArrayList<Package>()
    let packageDecls: HashMap<String, PackageDecl> = HashMap<String, PackageDecl>()
    let exportIdDeclMaps: HashMap<String, HashMap<String, Decl>> =
        HashMap<String, HashMap<String, Decl>>()
    let indexedLoaders = HashMap<String, CjoSignatureMaterializer>()
    let cjoFilePaths: HashMap<String, String> = HashMap<String, String>()
    // Only the import owner mutates this map. Workers return independent immutable file buffers.
    let prefetchedCjoData = HashMap<String, Array<UInt8>>()
    // Same lifetime and keys as prefetchedCjoData; filled in path order on the owner thread.
    let prebuiltCjoArtifacts = HashMap<String, PrebuiltCjoArtifacts>()
    var prefetchedCjoBytes: Int64 = 0
    let depPkgCjdPaths: HashMap<String, String> = HashMap<String, String>()
    let stdDepsMap: HashMap<String, StdDepEntry> = HashMap<String, StdDepEntry>()
    let packageNameMap = TreeMap<String, CjoPackageInfo>()
    private let dependencyGraph = DependencyGraph()
    let loadingPackages: HashSet<String> = HashSet<String>()
    let loadedPackages: HashSet<String> = HashSet<String>()
    let sourcePackagesForMembers: ArrayList<Package> = ArrayList<Package>()
    let packageMembers = HashMap<String, PackageMemberViews>()
    let importedPackageNameMap: HashMap<Node, (String, Bool)> =
        HashMap<Node, (String, Bool)>()
    let visitedPkgs: HashSet<String> = HashSet<String>()
    let typeAliasCache: HashMap<Int64, Ty> = HashMap<Int64, Ty>()
    let commonPartLoaders: ArrayList<CjoSignatureMaterializer> = ArrayList<CjoSignatureMaterializer>()
    let importedDeclsMap: TreeMap<String, ArrayList<Decl>> = TreeMap<String, ArrayList<Decl>>()
    let fileImportedDeclsMap: HashMap<UInt64, TreeMap<String, ArrayList<Decl>>> =
        HashMap<UInt64, TreeMap<String, ArrayList<Decl>>>()
    let declsImportedByNodeMap: HashMap<String, HashMap<Decl, ArrayList<ImportSpec>>> =
        HashMap<String, HashMap<Decl, ArrayList<ImportSpec>>>()
    // ImportManager.h:401-402: imported alias declarations and alias-imports by target Decl identity.
    let declToTypeAlias: HashMap<Decl, HashSet<String>> = HashMap<Decl, HashSet<String>>()
    // ImportManager.h:392 astWriters. Package inherits Node, preserving Package* identity.
    private let astWriters: HashMap<Node, ASTWriter> = HashMap<Node, ASTWriter>()
    private let fileUsedMacroDeclsMap: HashMap<UInt64, TreeMap<String, ArrayList<Decl>>> =
        HashMap<UInt64, TreeMap<String, ArrayList<Decl>>>()
    // Macro packages directly imported by a source package (keyed by full package name to dedupe).
    // Populated per source package during import resolution (UpdateMacroPackageUsage); exposed via
    // GetImportedPkgsForMacro for the macro-expansion pipeline.
    private let directMacroDeps: HashMap<String, Package> = HashMap<String, Package>()
    var canInlineImportedSource: Bool = false
    var canLoadFrozenImportedSource: Bool = false
    var importSrcCode: Bool = true
    private var hasBuildIndex: Bool = false
    var curPackage: Option<Package> = None

    public init(diag: CjoDiagnostics, typeManager: CjoTypeManager, globalOptions: GlobalOptions) {
        this.diag = diag
        this.typeManager = typeManager
        this.globalOptions = globalOptions
    }

    public func HasIndexedLoader(name: String): Bool { return indexedLoaders.contains(name) }

    // Import resolution asks for the same names once per import spec, and each
    // lookup probes every search directory.
    private func CjoPathCacheMatchesSearchPath(): Bool {
        if (cjoPathCacheSearchPath.size != searchPath.size) {
            return false
        }
        for (i in 0..searchPath.size) {
            if (cjoPathCacheSearchPath[i] != searchPath[i]) {
                return false
            }
        }
        return true
    }

    func FindCjoPath(fullPackageName: String): String {
        if (!CjoPathCacheMatchesSearchPath()) {
            ClearCjoPathCache()
            cjoPathCacheSearchPath = searchPath.toArray()
        }
        if (let Some(path) <- cjoPathCache.get(fullPackageName)) { return path }
        let path = FileUtil.FindSerializationFile(fullPackageName, ".cjo", cjoPathCacheSearchPath)
        cjoPathCache[fullPackageName] = path
        return path
    }

    func FindHostCjoPath(fullPackageName: String): String {
        if (hostModulesPath.isEmpty()) {
            return ""
        }
        if (let Some(path) <- hostCjoPathCache.get(fullPackageName)) { return path }
        let path = FileUtil.FindSerializationFile(fullPackageName, ".cjo", [hostModulesPath])
        hostCjoPathCache[fullPackageName] = path
        return path
    }

    func ClearCjoPathCache(): Unit {
        cjoPathCache.clear()
        cjoPathCacheSearchPath = Array<String>()
        hostCjoPathCache.clear()
    }

    public func UpdateSearchPath(cangjieModules: String): Unit {
        ClearCjoPathCache()
        searchPath.clear()
        hostModulesPath = ""
        for (path in globalOptions.importPaths) {
            searchPath.add(path)
        }
        searchPath.add(".")
        for (path in globalOptions.environment.cangjiePaths) {
            searchPath.add(path)
        }
        if (globalOptions.freestanding) {
            return
        }
        searchPath.add(cangjieModules)
        // CjoManagerImpl.h: options/env home also serves callers whose modules
        // directory is a test/build tree; otherwise derive home from modules/<tuple>.
        var home = globalOptions.cangjieHome
        if (home.isEmpty() && globalOptions.environment.cangjieHome.hasValue) {
            home = globalOptions.environment.cangjieHome.value
        }
        if (home.isEmpty()) {
            home = FileUtil.GetDirPath(FileUtil.GetDirPath(cangjieModules))
        }
        if (!home.isEmpty()) {
            searchPath.add(FileUtil.JoinPath(home, "third_party/flatbuffers/modules"))
            if (globalOptions.IsCrossCompiling()) {
                let hostDirName = globalOptions.GetCangjieLibHostPathName()
                let targetDirName = globalOptions.GetCangjieLibTargetPathName()
                if (!hostDirName.isEmpty() && hostDirName != targetDirName) {
                    let candidate = FileUtil.JoinPath(FileUtil.JoinPath(home, "modules"), hostDirName)
                    if (FileUtil.FileExist(candidate)) {
                        hostModulesPath = candidate
                    }
                }
            }
        }
    }

    public func AddArkTSSupportImports(pkgs: ArrayList<Package>, sources!: Option<SourceManager> = None): Unit {
        typeManager.AddArkTSImports(pkgs, globalOptions, diag.AsBasicDiagnosticEngine(),
            sources, { name => cjoFilePaths.contains(name) ||
                !FileUtil.FindSerializationFile(name, SERIALIZED_FILE_EXTENSION, searchPath.toArray()).isEmpty() })
    }

    public func GetSearchPath(): ArrayList<String> {
        return searchPath
    }

    // Bind a concrete receiver when calling the import extensions from class methods.
    public func BuildIndex(cangjieModules: String, opts: GlobalOptions, pkgs: ArrayList<Package>): Bool {
        let manager = this
        let incrBuildIndex = HasBuildIndex()
        if (!incrBuildIndex) {
            UpdateSearchPath(cangjieModules)
        } else {
            ClearCachesForRebuild()
        }
        AddArkTSSupportImports(pkgs)
        canInlineImportedSource = manager.CanInlineImportedSource(opts)
        canLoadFrozenImportedSource = manager.CanLoadFrozenImportedSource(opts)
        importedPackages.clear()
        packageDecls.clear()
        indexedLoaders.clear()
        exportIdDeclMaps.clear()
        let _ = CJO_EXPORT_EPOCH.fetchAdd(1)
        cjoFilePaths.clear()
        manager.ClearPrefetchedCjoBytes()
        depPkgCjdPaths.clear()
        stdDepsMap.clear()
        packageNameMap.clear()
        dependencyGraph.Clear()
        loadingPackages.clear()
        loadedPackages.clear()
        sourcePackagesForMembers.clear()
        packageMembers.clear()
        importedPackageNameMap.clear()
        visitedPkgs.clear()
        commonPartLoaders.clear()
        importedDeclsMap.clear()
        fileImportedDeclsMap.clear()
        declsImportedByNodeMap.clear()
        declToTypeAlias.clear()
        fileUsedMacroDeclsMap.clear()
        directMacroDeps.clear()
        manager.PrepareFreestandingCorePackage(opts, pkgs)
        for (pkg in pkgs) {
            if (pkg.fullPackageName.isEmpty()) {
                diag.Diagnose(DiagCategory.IMPORT_PACKAGE, DEFAULT_POSITION, "empty package name")
                return false
            }
            if (pkg.HasFtrDirective()) {
                manager.CheckPackageFeatureSpec(pkg)
            }
            manager.CheckPackageSpecsIdentical(pkg)
            if (opts.compileTestsOnly) {
                pkg.fullPackageName = pkg.fullPackageName + SourceManager.testPkgSuffix
            }
            manager.AddImplicitImports(pkg, opts)
            sourcePackagesForMembers.add(pkg)
            AddSourcePackage(pkg)
        }
        if (!manager.ResolveImportedPackages(pkgs)) { return false }
        manager.SupplementFreestandingCorePackageIfNeeded(opts)
        for (pkg in pkgs) {
            dependencyGraph.AddDependenciesForPackage(this, pkg)
        }
        for (pkg in pkgs) {
            manager.RebuildPackageMembers(pkg.fullPackageName)
        }
        for (pkg in pkgs) {
            manager.AddImportedDeclsForSourcePackage(pkg)
        }
        // Record each source package's directly-imported macro packages after the dependency graph is
        // built. Only direct (not transitive) imports count.
        for (pkg in pkgs) {
            UpdateMacroPackageUsage(pkg)
        }
        manager.CheckImports(pkgs)
        for (pd in GetAllPackageDecls()) {
            if (pd.srcPackage.hasSourceImportedDecl) {
                pkgs.add(pd.srcPackage)
            }
        }
        if (!pkgs.isEmpty()) {
            curPackage = Some(pkgs[0])
        }
        SetHasBuildIndex(true)
        return true
    }

    public func ReindexSourcePackagesAfterMacroExpand(pkgs: ArrayList<Package>): Unit {
        let manager = this
        if (pkgs.size <= 1) {
            return
        }
        for (pkg in pkgs) {
            manager.RebuildSourcePackageDeclMap(pkg.fullPackageName)
        }
        importedDeclsMap.clear()
        fileImportedDeclsMap.clear()
        declsImportedByNodeMap.clear()
        declToTypeAlias.clear()
        for (pkg in pkgs) {
            manager.AddImportedDeclsForSourcePackage(pkg)
        }
    }

    public func DeleteASTLoaders(): Unit {
        indexedLoaders.clear()
        commonPartLoaders.clear()
        for ((_, info) in packageNameMap) {
            info.loader = None
        }
    }
    public func ClearPackageBCHIRCache(): Unit {}
    public func ClearForReBuildIndex(): Unit {
        ClearCjoPathCache()
        indexedLoaders.clear()
        commonPartLoaders.clear()
        for ((_, info) in packageNameMap) {
            info.loader = None
        }
        packageNameMap.clear()
        importedPackageNameMap.clear()
        visitedPkgs.clear()
        loadingPackages.clear()
        loadedPackages.clear()
        importedPackages.clear()
        hasBuildIndex = false
    }
    public func HasBuildIndex(): Bool {
        return hasBuildIndex
    }
    public func SetHasBuildIndex(value: Bool): Unit {
        hasBuildIndex = value
    }
    private func ClearCachesForRebuild(): Unit {
        let manager = this
        ClearForReBuildIndex()
        ClearCjoPathCache()
        typeManager.Clear()
        typeManager.ClearMapCache()
        cjoFilePaths.clear()
        manager.ClearPrefetchedCjoBytes()
        depPkgCjdPaths.clear()
        stdDepsMap.clear()
        dependencyGraph.Clear()
        importedDeclsMap.clear()
        fileImportedDeclsMap.clear()
        declsImportedByNodeMap.clear()
        declToTypeAlias.clear()
        fileUsedMacroDeclsMap.clear()
    }
    public func SetSourceCodeImportStatus(shouldImport: Bool): Unit {
        importSrcCode = shouldImport
    }
    public func IsSourceCodeImported(): Bool { return importSrcCode }

    public func GetAllImportedPackages(): ArrayList<Package> {
        let out = ArrayList<Package>()
        for (pkgDecl in GetAllPackageDecls()) {
            out.add(pkgDecl.srcPackage)
        }
        return out
    }

    // ImportManager.h:364: the live manager owns the diagnostic engine.
    public func GetDiagnosticEngine(): BasicDiagnosticEngine {
        return diag.AsBasicDiagnosticEngine()
    }

    public func GetPackageCjoVersion(fullPackageName: String): (UInt8, UInt8) {
        let info = GetPackageInfo(fullPackageName) ?? return (0u8, 0u8)
        let loader = info.loader ?? return (0u8, 0u8)
        let version = loader.GetCjoVersion()
        return (version.major, version.minor)
    }

    public func GetCjoManager(): SemaCjoManager {
        return this
    }

    private func PrepareWriter(saveFileWithAbsPath: Bool, pkg: Package): ASTWriter {
        let manager = this
        let writer = ASTWriter(manager.GeneratePkgDepInfo(pkg), GetCjoManager(),
            globalOptions.enableCompileDebug, globalOptions.optimizationLevel,
            saveFileWithAbsPath: saveFileWithAbsPath, diag: diag,
            typeManager: typeManager.NewWriterTypes(),
            serializingCommon: globalOptions.outputMode == OutputMode.CHIR,
            exportContent: importSrcCode, exportForIncr: false,
            exportForTest: globalOptions.exportForTest, exportFuncBody: true,
            compileCjd: globalOptions.compileCjd, mangleJobs: Int64(globalOptions.GetJobs()))
        try {
            writer.PreSaveFullExportDecls(pkg)
            return writer
        } catch (error: Exception) {
            writer.close()
            throw error
        }
    }

    // A declarative lowering can change the ABI or the implementation of
    // an inline candidate. Its export must be built from the final metadata.
    public var deferPluginExport = false

    public func ExportDeclsWithContent(saveFileWithAbsPath: Bool, pkg: Package): Unit {
        if (!deferPluginExport) { astWriters[pkg] = PrepareWriter(saveFileWithAbsPath, pkg) }
    }

    public func ExportAST(saveFileWithAbsPath: Bool, pkg: Package): Array<UInt8> {
        let preparedHere = !astWriters.contains(pkg)
        let writer = astWriters.get(pkg) ?? PrepareWriter(saveFileWithAbsPath, pkg)
        try {
            writer.ExportAST(pkg, reusePreparedExportIds: preparedHere)
            return writer.AST2FB(pkg)
        } finally {
            // A closed writer is unusable; dropping it here releases its serialization tables
            // immediately instead of pinning them until DeleteASTWriters at pipeline end.
            astWriters.remove(pkg)
            writer.close()
        }
    }

    public func DeleteASTWriters(): Unit {
        for ((_, writer) in astWriters) {
            writer.close()
        }
        astWriters.clear()
    }

    public func GetAllImportedPackages(includeMacroPkg: Bool): ArrayList<PackageDecl> {
        return GetAllPackageDecls(includeMacroPkg: includeMacroPkg)
    }

    private func GetAllPackageDecls(includeMacroPkg!: Bool = false): ArrayList<PackageDecl> {
        let out = ArrayList<PackageDecl>()
        for (packageName in packageNameMap.keys()) {
            if (let Some(info) <- packageNameMap.get(packageName)) {
                if (!info.pkg.TestAttr(Attribute.IMPORTED) || includeMacroPkg ||
                    (!info.onlyUsedByMacro && !info.pkg.isMacroPackage)) {
                    out.add(info.pkgDecl)
                }
            }
        }
        return out
    }

    func GetPackageInfo(fullPackageName: String): Option<CjoPackageInfo> {
        return packageNameMap.get(fullPackageName)
    }

    private func IsVisitedPackage(fullPackageName: String): Bool {
        return visitedPkgs.contains(fullPackageName)
    }

    private func AddSourcePackage(pkg: Package): Unit {
        let info = CjoPackageInfo(pkg)
        packageNameMap.add(pkg.fullPackageName, info)
        packageDecls[pkg.fullPackageName] = info.pkgDecl
    }

    public func IsOnlyUsedByMacro(fullPackageName: String): Bool {
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            return info.onlyUsedByMacro
        }
        return false
    }

    public func SetOnlyUsedByMacro(fullPackageName: String, onlyUsedByMacro: Bool): Unit {
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            info.onlyUsedByMacro = onlyUsedByMacro
        }
    }

    public func IsLoadedFromHostModules(fullPackageName: String): Bool {
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            return info.loadedFromHostModules
        }
        return false
    }

    public func SetLoadedFromHostModules(fullPackageName: String, loadedFromHostModules: Bool): Unit {
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            info.loadedFromHostModules = loadedFromHostModules
        }
    }

    public func IsMacroRelatedPackageName(fullPackageName: String): Bool {
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            return info.onlyUsedByMacro
        }
        return false
    }

    public func GetPackageDecl(fullPackageName: String): Option<PackageDecl> {
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            return Some(info.pkgDecl)
        }
        return None
    }

    public func GetCurImportedPackages(fullPackageName: String): ArrayList<Package> {
        let out = ArrayList<Package>()
        for (pkgDecl in dependencyGraph.GetDirectDependencyPackageDecls(this, fullPackageName)) {
            out.add(pkgDecl.srcPackage)
        }
        return out
    }

    // Record the macro packages that pkg imports directly (GetCurImportedPackages returns direct
    // dependencies only), skipping compiler/tool-injected packages. Transitively-imported macro
    // packages are intentionally excluded.
    private func UpdateMacroPackageUsage(pkg: Package): Unit {
        for (importedPkg in GetCurImportedPackages(pkg.fullPackageName)) {
            if (!importedPkg.TestAttr(Attribute.TOOL_ADD) && importedPkg.isMacroPackage) {
                directMacroDeps[importedPkg.fullPackageName] = importedPkg
            }
        }
    }

    // Faithful port of C++ ImportManager::GetImportedPkgsForMacro (include/cangjie/Modules/ImportManager.h:246-249):
    // the set of macro packages directly imported by the compiled source packages.
    public func GetImportedPkgsForMacro(): ArrayList<Package> {
        let out = ArrayList<Package>()
        for (name in directMacroDeps.keys()) {
            if (let Some(pkg) <- directMacroDeps.get(name)) {
                out.add(pkg)
            }
        }
        return out
    }

    public func GetAllDependentPackageDecls(fullPackageName: String, includeMacroPkg: Bool): ArrayList<PackageDecl> {
        return dependencyGraph.GetAllDependencyPackageDecls(this, fullPackageName, includeMacroPkg)
    }

    public func GetAllDependentPackageNames(fullPackageName: String): ArrayList<String> {
        return dependencyGraph.GetAllDependencyPackageNames(this, fullPackageName, false)
    }

    public func AddImportedPackage(pkg: Package): Unit {
        let manager = this
        manager.AddImportedPackageIfMissing(pkg)
    }

    public func GetDepPkgCjdPaths(): HashMap<String, String> {
        return depPkgCjdPaths
    }

    public func GetDepPkgCjoPaths(): HashMap<String, String> {
        let out = HashMap<String, String>()
        for (fullPackageName in cjoFilePaths.keys()) {
            if (let Some(cjoPath) <- cjoFilePaths.get(fullPackageName)) {
                out[fullPackageName] = cjoPath
            }
        }
        return out
    }

    public func GetUsedSTDLibFiles(depType: DepType): HashSet<String> {
        let result = HashSet<String>()
        for (cjoPath in stdDepsMap.keys()) {
            if (let Some(entry) <- stdDepsMap.get(cjoPath)) {
                if (entry.depType == depType || entry.depType == DepType.BOTH) {
                    result.add(cjoPath)
                }
            }
        }
        return result
    }

    // Load through the package header loader
    // before consuming dependencies, including its verification diagnostics.
    public func AnalyzeDepStdPkgsOfBC(fullPackageName: String): Bool {
        let manager = this
        if ((let Some(_) <- GetPackage(fullPackageName)) || cjoFilePaths.contains(fullPackageName)) {
            return true
        }
        let cjoPath = FileUtil.FindSerializationFile(fullPackageName, ".cjo", searchPath.toArray())
        if (cjoPath.isEmpty() || !manager.LoadImportedPackageFromCjo(fullPackageName, cjoPath)) {
            diag.DiagnoseRefactor(DiagKindRefactor.bc_cjo_error, DEFAULT_POSITION, arguments: [fullPackageName])
            return false
        }
        let pkg = GetPackage(fullPackageName).getOrThrow()
        for (depStdPkg in pkg.GetAllDependentStdPkgs()) {
            CJC_ASSERT(STANDARD_LIBS.contains(depStdPkg))
            if (!cjoFilePaths.contains(depStdPkg)) {
                let depCjoPath = FileUtil.FindSerializationFile(depStdPkg, ".cjo", searchPath.toArray())
                manager.HandleStdPackage(depStdPkg, depCjoPath, isRecursive: true)
            }
        }
        return true
    }

    public func GetImportedDecls(file: File): ArrayList<ImportedDeclGroup> {
        let out = ArrayList<ImportedDeclGroup>()
        for ((name, decls) in importedDeclsMap) {
            out.add(ImportedDeclGroup(name, decls))
        }
        if (let Some(fileMap) <- fileImportedDeclsMap.get(file.fileHash)) {
            for ((name, decls) in fileMap) {
                out.add(ImportedDeclGroup(name, decls))
            }
        }
        return out
    }

    public func GetAllImportedDecls(file: File): ArrayList<Decl> {
        let out = ArrayList<Decl>()
        let seenIds = HashSet<Int64>()
        for ((_, decls) in importedDeclsMap) {
            for (decl in decls) {
                if (seenIds.add(decl.objectId)) {
                    out.add(decl)
                }
            }
        }
        if (let Some(fileMap) <- fileImportedDeclsMap.get(file.fileHash)) {
            for ((_, decls) in fileMap) {
                for (decl in decls) {
                    if (seenIds.add(decl.objectId)) {
                        out.add(decl)
                    }
                }
            }
        }
        if (out.size > 1) {
            sort(out, by: CompareDeclByPos)
        }
        return out
    }

    public func CollectUnseenImportedDecls(file: File, seen: HashSet<Decl>, includeGlobal: Bool): ArrayList<Decl> {
        let out = ArrayList<Decl>()
        var localIds: Option<HashSet<Int64>> = None
        if (includeGlobal) {
            for ((_, decls) in importedDeclsMap) {
                for (decl in decls) {
                    if (!seen.contains(decl)) {
                        let ids = localIds ?? HashSet<Int64>()
                        localIds = Some(ids)
                        if (ids.add(decl.objectId)) {
                            out.add(decl)
                        }
                    }
                }
            }
        }
        if (let Some(fileMap) <- fileImportedDeclsMap.get(file.fileHash)) {
            for ((_, decls) in fileMap) {
                for (decl in decls) {
                    if (!seen.contains(decl)) {
                        let ids = localIds ?? HashSet<Int64>()
                        localIds = Some(ids)
                        if (ids.add(decl.objectId)) {
                            out.add(decl)
                        }
                    }
                }
            }
        }
        if (out.size > 1) {
            sort(out, by: CompareDeclByPos)
        }
        return out
    }

    public func GetImportsOfDecl(fullPackageName: String): HashMap<Decl, ArrayList<ImportSpec>> {
        if (let Some(declImports) <- declsImportedByNodeMap.get(fullPackageName)) {
            return declImports
        }
        return HashMap<Decl, ArrayList<ImportSpec>>()
    }

    public func AddUsedMacroDecls(file: File, decl: Decl): Unit {
        if (!fileUsedMacroDeclsMap.contains(file.indexOfPackage)) {
            fileUsedMacroDeclsMap[file.indexOfPackage] = TreeMap<String, ArrayList<Decl>>()
        }
        if (let Some(usedDeclMap) <- fileUsedMacroDeclsMap.get(file.indexOfPackage)) {
            PutImportedDecl(usedDeclMap, decl.fullPackageName, decl)
        }
    }

    public func GetImportedStdMacroPackages(): ArrayList<String> {
        let out = ArrayList<String>()
        for (packageName in STD_MACRO_PACKAGES) {
            if (GetPackageDecl(packageName).isSome()) {
                out.add(packageName)
            }
        }
        return out
    }

    public func ForEachGlobalImportedDecl(visit: (String, ArrayList<Decl>) -> Unit): Unit {
        for ((name, decls) in importedDeclsMap) {
            visit(name, decls)
        }
    }

    public func ForEachFileImportedDecl(file: File, visit: (String, ArrayList<Decl>) -> Unit): Unit {
        if (let Some(fileMap) <- fileImportedDeclsMap.get(file.fileHash)) {
            for ((name, decls) in fileMap) {
                visit(name, decls)
            }
        }
    }

    public func ForEachUsedMacroDecls(file: File, visit: (String, ArrayList<Decl>) -> Unit): Unit {
        if (let Some(usedDeclMap) <- fileUsedMacroDeclsMap.get(file.indexOfPackage)) {
            for ((packageName, decls) in usedDeclMap) {
                visit(packageName, decls)
            }
        }
    }

    public func ForEachPackageMember(fullPackageName: String, visit: (String, ArrayList<Decl>) -> Unit): Unit {
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            for ((name, decls) in info.declMap.VisibleFrom(curPackage?.fullPackageName ?? fullPackageName, fullPackageName)) {
                visit(name, decls)
            }
        }
    }

    public func GetUsedMacroDecls(file: File): HashMap<String, ArrayList<Decl>> {
        let out = HashMap<String, ArrayList<Decl>>()
        if (let Some(usedDeclMap) <- fileUsedMacroDeclsMap.get(file.indexOfPackage)) {
            for ((packageName, decls) in usedDeclMap) {
                out[packageName] = ArrayList<Decl>(decls)
            }
        }
        return out
    }

    public func GetPackageMembers(fullPackageName: String): HashMap<String, ArrayList<Decl>> {
        let out = HashMap<String, ArrayList<Decl>>()
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            for ((name, decls) in info.declMap.VisibleFrom(curPackage?.fullPackageName ?? fullPackageName, fullPackageName)) {
                out[name] = ArrayList<Decl>(decls)
            }
        }
        return out
    }

    public func GetPackageNameByImport(importSpec: ImportSpec): String {
        if (let Some(packageNamePair) <- importedPackageNameMap.get(importSpec)) {
            return packageNamePair[0]
        }
        return ""
    }

    public func GetPossibleCjoNames(importSpec: ImportSpec): ArrayList<String> {
        CJC_ASSERT(importSpec.content.kind != ImportKind.IMPORT_MULTI)
        let mapped = GetPackageNameByImport(importSpec)
        let out = ArrayList<String>()
        if (!mapped.isEmpty()) {
            out.add(FileUtil.ToCjoFileName(mapped))
            return out
        }
        for (name in importSpec.content.GetPossiblePackageNames()) {
            out.add(FileUtil.ToCjoFileName(name))
        }
        return out
    }

    public func IsImportPackage(importSpec: ImportSpec): Bool {
        if (let Some(packageNamePair) <- importedPackageNameMap.get(importSpec)) {
            return packageNamePair[1]
        }
        return false
    }

    public func GetPackageMembers(srcFullPackageName: String, targetFullPackageName: String): HashMap<String, ArrayList<Decl>> {
        let out = HashMap<String, ArrayList<Decl>>()
        if (srcFullPackageName == targetFullPackageName) {
            return out
        }
        let relation = GetPackageRelation(srcFullPackageName, targetFullPackageName)
        if (let Some(info) <- GetPackageInfo(targetFullPackageName)) {
            for ((name, decls) in info.declMap.VisibleFrom(relation)) {
                let visibleDecls = ArrayList<Decl>()
                for (decl in decls) {
                    if (IsVisibleFromPackage(decl, relation)) {
                        visibleDecls.add(decl)
                    }
                }
                if (!visibleDecls.isEmpty()) {
                    out[name] = visibleDecls
                }
            }
        }
        return out
    }

    public func GetSyncDecl(name: String): Option<Decl> {
        return GetImportedDecl<Decl>(SYNC_PACKAGE_NAME, name)
    }

    public func GetImportedDecl<T>(packageName: String, name: String): Option<T> where T <: Decl {
        let decls = GetPackageMembersByName(packageName, name)
        if (decls.isEmpty()) {
            if (let Some(decl) <- GetImplicitPackageMembersByName(packageName, name)) {
                return DynamicCast<T>(decl)
            }
            return None
        }
        return DynamicCast<T>(decls[0])
    }

    public func GetCoreDecl<T>(name: String): Option<T> where T <: Decl {
        return GetImportedDecl<T>(CORE_PACKAGE_NAME, name)
    }

    public func GetAstDecl<T>(name: String): Option<T> where T <: Decl {
        return GetImportedDecl<T>(AST_PACKAGE_NAME, name)
    }

    public func GetImportedPackageDecl(node: Node, packageName: String): (Option<PackageDecl>, Bool) {
        if (let Some(file) <- node.curFile) {
            let decls = GetImportedDeclsByName(file, packageName)
            var ret: Option<PackageDecl> = None
            for (decl in decls) {
                if (let Some(packageDecl) <- (decl as PackageDecl)) {
                    if (let None <- ret) {
                        ret = Some(packageDecl)
                    } else {
                        return (ret, true)
                    }
                }
            }
            return (ret, false)
        }
        return (None, false)
    }

    // Declaration generators run after the import pass. Index new files
    // against the same prelude and already resolved package interfaces.
    public func IndexGeneratedFile(pkg: Package, file: File): Unit {
        if (!HasBuildIndex()) { return }
        let manager = this
        manager.AddImplicitImports(pkg, globalOptions)
        for (spec in file.imports where !spec.IsImportMulti()) {
            let (name, _, _) = manager.GetPackageCjo(spec, allowStdMacroHostFallback: !pkg.isMacroPackage)
            if (GetPackage(name).isNone()) {
                throw IllegalArgumentException("generated import is not loaded: " + name)
            }
        }
        manager.AddImportedDeclsForFile(pkg, file)
    }

    public func UpdateFileNodeImportInfo(pkg: Package, file: File, newFile: File): Unit {
        let manager = this
        CJC_ASSERT(file.fileHash != newFile.fileHash)
        newFile.curPackage = Some(pkg)
        for (importSpec in file.imports) {
            if (importSpec.TestAttr(Attribute.IMPLICIT_ADD)) {
                let cloned = (ASTCloner.Clone(importSpec) as ImportSpec) ?? throw NoneValueException("Expected import")
                newFile.imports.add(cloned)
            }
        }
        manager.RemoveImportedPackageNames(file.imports)
        for (importSpec in newFile.imports) {
            if (importSpec.IsImportMulti()) {
                continue
            }
            let cjoPath = manager.GetPackageCjo(importSpec, allowStdMacroHostFallback: !pkg.isMacroPackage)[1]
            if (cjoPath.isEmpty()) {
                InternalError("Failed to resolve imports for macro file")
            }
            if (!importSpec.IsImportAll() && !IsImportPackage(importSpec)) {
                importSpec.content.isDecl = true
            }
        }
        if (let Some(found) <- fileImportedDeclsMap.get(file.fileHash)) {
            fileImportedDeclsMap[newFile.fileHash] = found
            fileImportedDeclsMap.remove(file.fileHash)
        }
        let index = file.indexOfPackage
        newFile.indexOfPackage = index
        manager.RemoveDeclsImportedByImports(pkg.fullPackageName, file.imports)
        pkg.files[Int64(index)] = newFile
        manager.AddImportedDeclsForFile(pkg, pkg.files[Int64(index)])
    }

    func GetPackageMembersByName(fullPackageName: String, name: String): ArrayList<Decl> {
        return GetPackageMembersByName(fullPackageName, name, curPackage?.fullPackageName ?? fullPackageName)
    }

    func GetPackageMembersByName(fullPackageName: String, name: String, importer: String): ArrayList<Decl> {
        let out = ArrayList<Decl>()
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            if (let Some(decls) <- info.declMap.VisibleFrom(importer, fullPackageName).get(name)) {
                for (decl in decls) {
                    AddDeclIfMissing(out, decl)
                }
            }
        }
        return out
    }

    public func GetPackageMembersByName(pkg: Package, name: String): ArrayList<Decl> {
        return GetPackageMembersByName(pkg.fullPackageName, name)
    }

    public func GetImportedDeclsByName(file: File, name: String): ArrayList<Decl> {
        let out = ArrayList<Decl>()
        if (let Some(decls) <- importedDeclsMap.get(name)) {
            for (decl in decls) {
                AddDeclIfMissing(out, decl)
            }
        }
        if (let Some(fileMap) <- fileImportedDeclsMap.get(file.fileHash)) {
            if (let Some(decls2) <- fileMap.get(name)) {
                for (decl2 in decls2) {
                    AddDeclIfMissing(out, decl2)
                }
            }
        }
        return out
    }

    private func GetImplicitPackageMembersByName(fullPackageName: String, name: String): Option<Decl> {
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            return info.implicitDeclMap.get(name)
        }
        return None
    }

    public func ClearVisitedPkgs(): Unit {
        visitedPkgs.clear()
    }

    public func AddGeneratedDeclToDeclMap(decl: Decl): Unit {
        CJC_ASSERT(decl.TestAttr(Attribute.COMPILER_ADD))
        CJC_ASSERT(!decl.fullPackageName.isEmpty())
        CJC_ASSERT(decl.outerDecl.isNone())

        if (let Some(info) <- GetPackageInfo(decl.fullPackageName) && IsVisitedPackage(decl.fullPackageName)) {
            info.declMap.AddDecl(decl)
        }
    }

    public func GetPackage(name: String): Option<Package> {
        if (let Some(info) <- GetPackageInfo(name)) {
            return Some(info.pkg)
        }
        for (pkg in importedPackages) {
            if (pkg.fullPackageName == name) {
                return Some(pkg)
            }
        }
        return None
    }

    private func AddNoteForExtendExportDiag(builder: Option<DiagnosticBuilder>, note: String): Unit {
        if (let Some(b) <- builder) {
            b.AddNote(note)
        }
    }

    private func AddNoteForExtendExportDiag(builder: Option<DiagnosticBuilder>, range: BasicRange, note: String): Unit {
        if (let Some(b) <- builder) {
            b.AddNote(range, "to use the following extension, import '" + note + "'")
        }
    }

    private func GetExtendTypeAliasRealTarget(decl: Decl): Decl {
        if (let Some(tad) <- (decl as TypeAliasDecl)) {
            if (let Some(typeNode) <- tad.typeNode) {
                if (!tad.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
                    if (let Some(realTarget) <- typeNode.GetTarget()) {
                        return GetExtendTypeAliasRealTarget(realTarget)
                    }
                }
            }
        }
        return decl
    }

    public func IsDeclAccessible(file: File, decl: Decl): Bool {
        let filePackage = file.curPackage.getOrThrow()
        var accessible = decl.fullPackageName == filePackage.fullPackageName
        let relation = GetPackageRelation(filePackage.fullPackageName, decl.fullPackageName)
        var importedDirectly = false
        for (importedDecl in GetImportedDeclsByName(file, decl.identifier.Val())) {
            if (importedDecl == decl) {
                importedDirectly = true
                break
            }
        }
        if (importedDirectly) {
            return true
        }
        let packageNames = SplitQualifiedName(decl.fullPackageName)
        var idx = packageNames.size - 1
        while (idx >= 0) {
            if (!GetImportedDeclsByName(file, packageNames[idx]).isEmpty() && IsVisibleFromPackage(decl, relation)) {
                accessible = true
            }
            idx--
        }
        if (let Some(aliases) <- declToTypeAlias.get(decl)) {
            for (aliasName in aliases) {
                if (!GetImportedDeclsByName(file, aliasName).isEmpty()) {
                    accessible = true
                }
            }
        }
        return accessible
    }

    public func IsTypeAccessible(file: File, typeNode: Type): Bool {
        // NOTE: For compatibility reason, extension declaration's visibility does not depend on alias declarations.
        if (let Some(target) <- typeNode.GetTarget()) {
            let decl = GetExtendTypeAliasRealTarget(target)
            return IsDeclAccessible(file, decl)
        }
        // Builtin type and primitive type is always accessible.
        return true
    }

    public func IsExtendAllUpperBoundsImported(ed: ExtendDecl, file: File, builder: Option<DiagnosticBuilder>): Bool {
        let generic = ed.generic ?? return true
        let upperboundsNotImported = TreeSet<String>()
        var areAllUpperBoundsImported = true
        for (gc in generic.genericConstraints) {
            for (ub in gc.upperBounds) {
                if (!IsTypeAccessible(file, ub)) {
                    areAllUpperBoundsImported = false
                    upperboundsNotImported.add(ub.GetTy().getOrThrow().String())
                    break
                }
            }
        }
        for (up in upperboundsNotImported) {
            AddNoteForExtendExportDiag(builder, MakeRange(ed.begin, ed.end), up)
        }
        return areAllUpperBoundsImported
    }

    public func IsExtendAccessible(file: File, ed: ExtendDecl, builder: Option<DiagnosticBuilder>): Bool {
        let filePackage = file.curPackage ?? return true
        if (ed.fullPackageName == filePackage.fullPackageName) {
            return true
        }
        let curPkgName = filePackage.fullPackageName

        if (globalOptions.compileTestsOnly && ed.TestAttr(Attribute.FOR_TEST) && IsTestPackage(curPkgName) &&
            GetMainPartPkgNameForTestPkg(curPkgName) == ed.fullPackageName) {
            return true
        }
        let areAllUpperBoundsImported = IsExtendAllUpperBoundsImported(ed, file, builder)
        var hasAnyInterfacesImported = false
        var isExtendedTypeAccessible = false
        let extendedDecl = Ty.GetInheritableDeclPtrOfTy(ed.GetTy())
        let isInSamePkg = if (let Some(realExtendedDecl) <- extendedDecl) {
            ed.fullPackageName == realExtendedDecl.fullPackageName
        } else {
            ed.fullPackageName == "std.core"
        }
        if (!isInSamePkg) {
            for (inhert in ed.inheritedTypes) {
                if (IsTypeAccessible(file, inhert)) {
                    hasAnyInterfacesImported = true
                }
            }
            isExtendedTypeAccessible = IsTypeAccessible(file, ed.extendedType.getOrThrow())
        } else {
            hasAnyInterfacesImported = true
            if (let Some(realExtendedDecl) <- extendedDecl) {
                let relation = GetPackageRelation(filePackage.fullPackageName, realExtendedDecl.fullPackageName)
                isExtendedTypeAccessible = IsVisibleFromPackage(realExtendedDecl, relation)
            } else {
                isExtendedTypeAccessible = true
            }
        }
        if (!hasAnyInterfacesImported) {
            if (let Some(b) <- builder) {
                b.AddNote(MakeRange(ed.begin, ed.end),
                    "to use the following extension, you must import at least one of its inherited interfaces")
            }
        }
        // For direct extension, all upperbound (if any) need to be imported.
        // For interface extension, all upperbound (if any) and at lest one interface need to be imported.
        if (!isExtendedTypeAccessible) {
            AddNoteForExtendExportDiag(builder, MakeRange(ed.begin, ed.end),
                ed.extendedType.getOrThrow().GetTy().getOrThrow().String())
        }
        let isExtendImported = areAllUpperBoundsImported && hasAnyInterfacesImported && isExtendedTypeAccessible
        return ed.IsExportedDecl() && isExtendImported
    }

    public func IsExtendMemberImported(extendDecl: ExtendDecl, file: File, member: Decl,
        builder: Option<DiagnosticBuilder>): Bool {
        if (extendDecl.inheritedTypes.isEmpty()) {
            return true
        }
        let extendedDecl = Ty.GetInheritableDeclPtrOfTy(extendDecl.GetTy())
        let isInSamePkg = if (let Some(realExtendedDecl) <- extendedDecl) {
            extendDecl.fullPackageName == realExtendedDecl.fullPackageName
        } else {
            extendDecl.fullPackageName == "std.core"
        }
        if (isInSamePkg) {
            if (!IsTypeAccessible(file, extendDecl.extendedType.getOrThrow())) {
                AddNoteForExtendExportDiag(builder, MakeRange(extendDecl.begin, extendDecl.end),
                    extendDecl.GetTy().getOrThrow().String())
                return false
            }
            return true
        }
        let (found, hidden) = FindImplementingInterface(extendDecl,
            { candidate => typeManager.PairIsOverrideOrImpl(member, candidate) },
            { iface => IsTypeAccessible(file, iface) })
        if (let Some(iface) <- hidden) {
            AddNoteForExtendExportDiag(builder, MakeRange(extendDecl.begin, extendDecl.end),
                iface.GetTy().getOrThrow().String())
        }
        return found
    }

    public func IsExtendMemberAccessible(file: File, member: Decl, baseTy: Ty,
        builder: Option<DiagnosticBuilder>): Bool {
        let extendDecl = typeManager.GetExtendDeclByMember(member, baseTy) ?? return true
        let curPkgName = file.curPackage?.fullPackageName ?? return true
        if (globalOptions.compileTestsOnly && !member.TestAttr(Attribute.PRIVATE) &&
            extendDecl.TestAttr(Attribute.FOR_TEST) && IsTestPackage(curPkgName) &&
            GetMainPartPkgNameForTestPkg(curPkgName) == member.fullPackageName) {
            return true
        }
        // Access to extended members must meet the following four requirements:
        // 1. extension is exported.
        // 2. extension is imported. `IsExtendAccessible` checks 1 and 2.
        // 3. extension member is exported. `IsExportedDecl` checks 3.
        // 4. extension member is imported.
        if (extendDecl.fullPackageName == curPkgName) {
            return true
        }
        if (!IsExtendAccessible(file, extendDecl, builder)) {
            return false
        }
        if (!member.IsExportedDecl()) {
            AddNoteForExtendExportDiag(builder,
                "cannot access this member because it is not declared in any interface implemented by the extension")
            return false
        }

        return IsExtendMemberImported(extendDecl, file, member, builder)
    }
}
