package cjcj::modules

import cjcj::ast.*
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagHelp}
import cjcj::option.{GlobalOptions, OptimizationLevel, enumIndex}
import cjcj::utils.{AST_PACKAGE_NAME, CORE_PACKAGE_NAME, EraseIf, CJ_D_FILE_EXTENSION, SERIALIZED_FILE_EXTENSION,
    SYNC_PACKAGE_NAME, FileUtil, STANDARD_LIBS}
import cjcj::basic.Range as BasicRange
import std.collection.*
import cjcj::utils.{TaskQueue, TaskResult}

private const NO_CJO_HELP_INFO: String =
    "check if the .cjo file of the package exists in CANGJIE_PATH or CANGJIE_HOME, or use " +
    "'--import-path' to specify the .cjo file path"

// Parsing registers a package before its imports have been resolved. Keep the
// recursion stack and finished results local to this resolution pass.
private class HeaderResolution {
    let active = HashSet<String>()
    let completed = HashMap<String, Bool>()
}

extend ImportManager {
    private func SaveDepPkgCjoPath(fullPackageName: String, cjoPath: String): Unit {
        if (!cjoFilePaths.contains(fullPackageName)) {
            cjoFilePaths[fullPackageName] = cjoPath
        }
        let end = cjoPath.lastIndexOf(SERIALIZED_FILE_EXTENSION) ?? cjoPath.size
        depPkgCjdPaths[fullPackageName] = cjoPath[0..end] + CJ_D_FILE_EXTENSION
    }

    func GetPackageCjo(
        importSpec: ImportSpec,
        allowHostFallback!: Bool = false,
        allowStdMacroHostFallback!: Bool = false
    ): (String, String, Bool) {
        let mapped = GetPackageNameByImport(importSpec)
        if (!mapped.isEmpty()) {
            let targetPath = FindCjoPath(mapped)
            if (!targetPath.isEmpty()) {
                return (mapped, targetPath, false)
            }
            if (allowHostFallback || (allowStdMacroHostFallback && IsStdMacroPackage(mapped))) {
                let hostPath = FindHostCjoPath(mapped)
                if (!hostPath.isEmpty()) {
                    return (mapped, hostPath, true)
                }
            }
            return (mapped, "", false)
        }
        var cjoPath = ""
        var cjoPackageName = ""
        var inGroupPackageName = ""
        var fromHost = false
        for (candidate in importSpec.content.GetPossiblePackageNames()) {
            cjoPackageName = candidate
            if (inGroupPackageName.isEmpty() && GetPackageInfo(cjoPackageName).isSome()) {
                inGroupPackageName = cjoPackageName
            }
            cjoPath = FindCjoPath(cjoPackageName)
            if (!cjoPath.isEmpty()) {
                break
            }
            if (allowHostFallback || (allowStdMacroHostFallback && IsStdMacroPackage(cjoPackageName))) {
                let hostPath = FindHostCjoPath(cjoPackageName)
                if (!hostPath.isEmpty()) {
                    cjoPath = hostPath
                    fromHost = true
                    break
                }
            }
        }
        if (!inGroupPackageName.isEmpty() && inGroupPackageName != cjoPackageName) {
            cjoPackageName = inGroupPackageName
            cjoPath = ""
            fromHost = false
        }
        if (cjoPackageName.isEmpty()) {
            cjoPackageName = importSpec.content.GetImportedPackageName()
        }
        AddImportedPackageName(importSpec, cjoPackageName)
        return (cjoPackageName, cjoPath, fromHost)
    }

    func ResolveImportedPackages(packages: ArrayList<Package>): Bool {
        // Files may have appeared or gone since the previous resolution.
        ClearCjoPathCache()
        let headers = HeaderResolution()
        var success = true
        for (pkg in packages) {
            curPackage = Some(pkg)
            if (!LoadFilesOfCommonPart(pkg)) {
                return false
            }
            success = ResolveImportedPackageHeaders(pkg, headers, isRecursive: false) && success
            pkg.ClearAllDependentStdPkgs()
            for (cjoPath in stdDepsMap.keys()) {
                if (let Some(entry) <- stdDepsMap.get(cjoPath)) {
                    pkg.AddDependentStdPkg(entry.fullPackageName)
                }
            }
        }
        ClearPrefetchedCjoBytes()
        if (!success || !CheckExplicitImportCycles(packages)) { return false }
        LoadPackageDeclsOnDemand(packages)
        for (pkg2 in packages) {
            AddPackageDeclMap(pkg2.fullPackageName)
        }
        return true
    }

    private func AddLoadedPackages(pkgName: String): Bool {
        if (loadedPackages.contains(pkgName)) {
            return false
        }
        loadedPackages.add(pkgName)
        return true
    }

    private func AlreadyLoaded(pkgName: String): Bool {
        return loadedPackages.contains(pkgName)
    }

    private func IsReExportBy(srcPackage: String, reExportPackage: String): Bool {
        if (let Some(info) <- GetPackageInfo(srcPackage)) {
            for (file in info.pkg.files) {
                for (importSpec in file.imports) {
                    if (!importSpec.IsReExport()) {
                        continue
                    }
                    if (GetPackageNameByImport(importSpec) == reExportPackage) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func NeedCollectDependency(curName: String, isCurMacro: Bool, depName: String): Bool {
        if (depName == curName || AlreadyLoaded(depName)) {
            return false
        }
        if (let Some(depPd) <- GetPackageDecl(depName)) {
            let isDepMacro = depPd.srcPackage.isMacroPackage
            if (!isCurMacro || isDepMacro || depName == AST_PACKAGE_NAME || IsReExportBy(curName, depName)) {
                return true
            }
        }
        return false
    }

    private func LoadFilesOfCommonPart(pkg: Package): Bool {
        if (!globalOptions.IsCompilingCJMPSpecific() && globalOptions.commonPartCjos.isEmpty()) {
            return true
        }
        EraseIf<File>(pkg.files, { file: File => file.TestAttr(Attribute.FROM_COMMON_PART) })
        for (commonLoader in GetCommonPartCjos(pkg.fullPackageName)) {
            if (!commonLoader.PreloadCommonPartOfPackage(pkg, globalOptions)) {
                return false
            }
        }
        return true
    }

    func LoadPackageDeclsOnDemand(packages: ArrayList<Package>, fromLsp!: Bool = false): Unit {
        let queue = ArrayList<CjoPackageInfo>()
        let loaders = ArrayList<CjoSignatureMaterializer>()
        let names = HashMap<String, HashSet<String>>()
        let enumerate = HashSet<String>()
        for (pkg in packages) {
            if (fromLsp) {
                if (let Some(info) <- GetPackageInfo(pkg.fullPackageName)) {
                    queue.add(info)
                }
            }
            for (file in pkg.files) {
                for (importSpec in file.imports) {
                    let pkgName = GetPackageNameByImport(importSpec)
                    if (!pkgName.isEmpty()) {
                        if (let Some(info) <- GetPackageInfo(pkgName)) {
                            queue.add(info)
                            if (fromLsp || importSpec.IsImportAll() || IsImportPackage(importSpec) ||
                                info.pkg.isMacroPackage || globalOptions.IsCompilingCJMPSpecific() ||
                                !globalOptions.commonPartCjos.isEmpty() || pkgName == CORE_PACKAGE_NAME ||
                                pkgName == SYNC_PACKAGE_NAME || pkgName == AST_PACKAGE_NAME) {
                                enumerate.add(pkgName)
                            } else {
                                if (!names.contains(pkgName)) { names[pkgName] = HashSet<String>() }
                                names[pkgName].add(importSpec.content.identifier.Val())
                            }
                        }
                    }
                }
            }
        }
        for (pkg in packages) {
            if (globalOptions.IsCompilingCJMPSpecific() || !globalOptions.commonPartCjos.isEmpty()) {
                for (commonLoader in GetCommonPartCjos(pkg.fullPackageName)) {
                    commonLoader.LoadPackageDecls()
                    loaders.add(commonLoader)
                }
            }
        }
        let commonCount = loaders.size
        var head: Int64 = 0
        while (head < queue.size) {
            let cur = queue[head]
            head++
            let loader = cur.loader ?? continue
            let pkgName = loader.GetImportedPackageName()
            if (!AddLoadedPackages(pkgName)) {
                continue
            }
            loaders.add(loader)
            let isCurMacro = cur.pkg.isMacroPackage
            for (depPkg in loader.GetDependentPackageNames()) {
                if (depPkg != pkgName) { enumerate.add(depPkg) }
                if (NeedCollectDependency(pkgName, isCurMacro, depPkg)) {
                    if (let Some(depInfo) <- GetPackageInfo(depPkg)) {
                        queue.add(depInfo)
                    }
                }
            }
        }
        let jobs = Int64(globalOptions.GetJobs())
        let decode = jobs > 1 && !fromLsp && commonCount == 0 && loaders.size > 1
        try {
            if (decode) {
                let tasks = TaskQueue(jobs)
                let results = ArrayList<TaskResult<Unit>>()
                for (loader in loaders) {
                    let name = loader.GetImportedPackageName()
                    if (enumerate.contains(name) && (loader.packageIndex?.state.size ?? 0) >= 128) {
                        results.add(tasks.AddTask<Unit>({ => loader.DecodeHeaders() }))
                    }
                }
                tasks.RunAndWaitForAllTasksCompleted()
                for (result in results) { result.get() }
            }
            for (i in commonCount..loaders.size) {
                let loader = loaders[i]
                let name = loader.GetImportedPackageName()
                if (!enumerate.contains(name) && let Some(imports) <- names.get(name)) {
                    loader.ReserveNamedImports(imports)
                } else {
                    loader.LoadPackageDecls()
                }
            }
            CjoSignatureMaterializer.CompleteImports(loaders)
        } finally {
            if (decode) {
                for (loader in loaders) { loader.decodedHeaders = Array<Option<DecodedDeclHeader>>() }
            }
        }
        if (!fromLsp) {
            SubstituteImportedTypeAliasTy(packages, globalOptions)
        }
    }

    private func GetCommonPartCjos(expectedName: String): ArrayList<CjoSignatureMaterializer> {
        if (!commonPartLoaders.isEmpty()) {
            return commonPartLoaders
        }
        if (globalOptions.commonPartCjos.isEmpty()) {
            diag.DiagnoseRefactor(DiagKindRefactor.module_common_part_path_is_required, DEFAULT_POSITION, arguments: [])
        }
        for (commonPartCjo in globalOptions.commonPartCjos) {
            if (let Some(loader) <- ReadCjo(expectedName, commonPartCjo)) {
                commonPartLoaders.add(loader)
            }
        }
        return commonPartLoaders
    }

    func ReadCjo(fullPackageName: String, cjoPath: String, printErr!: Bool = true,
        sourcePackage!: Option<Package> = None): Option<CjoSignatureMaterializer> {
        let (ok, data, reason) = FileUtil.ReadBinaryFileToBuffer(cjoPath)
        if (!ok) {
            if (printErr) {
                diag.DiagnoseRefactor(DiagKindRefactor.module_read_file_to_buffer_failed, DEFAULT_POSITION,
                    arguments: [cjoPath, reason])
            }
            return None
        }
        let pkg = sourcePackage ?? CreatePackage(fullPackageName)
        let filesByIndex = HashMap<UInt32, File>()
        let idToFileMap = HashMap<UInt64, File>()
        if (sourcePackage.isSome()) {
            for (fileIndex in 0..pkg.files.size) {
                let file = pkg.files[fileIndex]
                filesByIndex.add(UInt32(fileIndex + 1), file)
                idToFileMap.add(file.begin.fileID, file)
            }
        }
        let materializer = CjoSignatureMaterializer(fullPackageName, pkg, filesByIndex, idToFileMap, importedPackages,
            packageDecls, exportIdDeclMaps, diag, typeManager, importSrcCode: importSrcCode,
            deserializingCommon: sourcePackage.isNone(), canInline: canInlineImportedSource,
            canLoadFrozen: canLoadFrozenImportedSource,
            recordDecodeJobs: Int64(globalOptions.GetJobs()))
        materializer.SetOwnedData(data)
        materializer.SetCjoPath(cjoPath)
        return Some(materializer)
    }

    public func LoadCachedPackage(pkg: Package, cjoPath: String,
        mangledName2DeclMap: HashMap<String, Decl>): HashSet<String> {
        let loader = ReadCjo(pkg.fullPackageName, cjoPath, printErr: false, sourcePackage: Some(pkg)) ??
            return HashSet<String>()
        let result = loader.LoadCachedTypeForPackage(pkg, mangledName2DeclMap)
        for (file in pkg.files) {
            let _ = ReplaceTypeAliasInNode(file)
        }
        return result
    }

    public func LoadCachedTypeForPackage(pkg: Package,
        mangledName2DeclMap: HashMap<String, Decl>): HashSet<String> {
        let cachedCjo = globalOptions.GenerateCachedPathName(
            pkg.fullPackageName, SERIALIZED_FILE_EXTENSION)
        return LoadCachedPackage(pkg, cachedCjo, mangledName2DeclMap)
    }

    public func ExportASTSignature(pkg: Package): Array<UInt8> {
        return SerializePackageToCjoFlatBuffer(pkg, "", GetCjoManager(),
            globalOptions.enableCompileDebug, globalOptions.optimizationLevel, diag: diag,
            typeManager: typeManager.NewWriterTypes(),
            exportContent: true, exportForIncr: true, exportFuncBody: true,
            compileCjd: globalOptions.compileCjd)
    }

    private func ExplicitImports(name: String): ArrayList<String> {
        let result = ArrayList<String>()
        if (let Some(pkg) <- GetPackage(name)) {
            for (file in pkg.files) {
                for (spec in file.imports) {
                    if (spec.IsImportMulti() || spec.TestAttr(Attribute.IMPLICIT_ADD)) { continue }
                    let content = spec.content
                    result.add(if (!pkg.TestAttr(Attribute.IMPORTED)) { GetPackageNameByImport(spec) }
                        else if (content.isDecl) { content.GetPrefixPath() } else { content.GetImportedPackageName() })
                }
            }
        } else {
            let path = FindCjoPath(name)
            if (!path.isEmpty() && (let Some(loader) <- ReadCjo(name, path, printErr: false))) {
                return loader.ReadExplicitImports()
            }
        }
        return result
    }

    private func CheckExplicitImportCycles(packages: ArrayList<Package>): Bool {
        let visited = HashSet<String>()
        let active = HashMap<String, Int64>()
        let path = ArrayList<String>()
        let stack = ArrayList<Iterator<String>>()
        let enter = { name: String =>
            active[name] = path.size
            path.add(name)
            stack.add(ExplicitImports(name).iterator())
        }
        for (pkg in packages) {
            if (pkg.TestAttr(Attribute.IMPORTED) || !visited.add(pkg.fullPackageName)) { continue }
            enter(pkg.fullPackageName)
            while (!stack.isEmpty()) {
                let top = stack.size - 1
                let next = stack[top].next()
                if (next.isNone()) {
                    active.remove(path[top])
                    path.remove(at: top)
                    stack.remove(at: top)
                    continue
                }
                let name = next.getOrThrow()
                if (name.isEmpty() || name == path[top] || STANDARD_LIBS.contains(name) ||
                    name.contains("/") || name.contains("\\") || name.contains("..")) { continue }
                if (let Some(start) <- active.get(name)) {
                    DiagnosePackageCycle(path, start)
                    return false
                }
                if (visited.add(name)) { enter(name) }
            }
        }
        return true
    }

    private func ResolveImportedPackageHeaders(pkg: Package, headers: HeaderResolution,
        isRecursive!: Bool = false): Bool {
        let window = DiscoverImportedCjoPaths(pkg)
        headers.active.add(pkg.fullPackageName)
        try {
            var success = true
            for (file in pkg.files) {
                if (!ResolveImportedPackageForFile(file, window, headers, isRecursive: isRecursive)) {
                    success = false
                }
            }
            headers.completed[pkg.fullPackageName] = success
            return success
        } finally {
            headers.active.remove(pkg.fullPackageName)
            // Paths bypassed by name binding/re-exports must not retain speculative bytes.
            for (path in window.paths) { RemovePrefetchedCjoBytes(path) }
        }
    }

    private func ResolveImportedPackageForFile(file: File, window: ImportedCjoPrefetchWindow,
        headers: HeaderResolution, isRecursive!: Bool = false): Bool {
        var success = true
        let curPkg = file.curPackage ??
            throw IllegalStateException("ResolveImportedPackageForFile requires file.curPackage")
        let isMacroRelated = curPkg.isMacroPackage || IsMacroRelatedPackageName(curPkg.fullPackageName)
        let rootPkg = curPackage ?? throw IllegalStateException("ResolveImportedPackageForFile requires curPackage")
        let relation = GetPackageRelation(rootPkg.fullPackageName, curPkg.fullPackageName)
        for (importSpec in file.imports) {
            if (importSpec.IsImportMulti() || !importSpec.withImplicitExport) {
                continue
            }
            let isVisibleImport = importSpec.IsReExport() && IsVisibleFromPackage(importSpec, relation)
            let allowStdMacroHostFallback = !rootPkg.isMacroPackage
            let allowHostFallback = !rootPkg.isMacroPackage && isMacroRelated && !isVisibleImport
            let (fullPackageName, cjoPath, fromHost) = GetPackageCjo(
                importSpec,
                allowHostFallback: allowHostFallback,
                allowStdMacroHostFallback: allowStdMacroHostFallback
            )
            if (!cjoPath.isEmpty()) {
                SaveDepPkgCjoPath(fullPackageName, cjoPath)
            }
            let isMainPartPkgForTestPkg = globalOptions.compileTestsOnly && IsTestPackage(curPkg.fullPackageName) &&
                GetMainPartPkgNameForTestPkg(curPkg.fullPackageName) == fullPackageName
            if (let Some(importPkg) <- GetPackage(fullPackageName)) {
                if (importPkg.TestAttr(Attribute.IMPORTED) && !importPkg.TestAttr(Attribute.TOOL_ADD) &&
                    cjoPath.isEmpty()) {
                    if (IsLoadedFromHostModules(fullPackageName)) {
                        let _ = CheckCjoPathLegality(importSpec, "", fullPackageName, isRecursive,
                            isMainPartPkgForTestPkg)
                        success = false
                        continue
                    }
                    throw IllegalStateException("already-parsed imported package has empty cjo path")
                }
                if (!importPkg.TestAttr(Attribute.IMPORTED) && curPkg.TestAttr(Attribute.IMPORTED)) {
                    success = false
                    diag.DiagnoseRefactor(DiagKindRefactor.module_same_name_with_indirect_dependent_pkg,
                        DEFAULT_POSITION, arguments: [fullPackageName, curPkg.fullPackageName])
                } else if (importPkg.TestAttr(Attribute.IMPORTED) && headers.active.contains(fullPackageName)) {
                    success = false
                    diag.DiagnoseRefactor(DiagKindRefactor.module_unsupport_circular_dependencies,
                        importSpec.begin, arguments: [curPkg.fullPackageName + " -> " + fullPackageName])
                } else {
                    success = HandleParsedPackage(importPkg, cjoPath, !isMacroRelated || isVisibleImport,
                        isRecursive, headers) && success
                }
                continue
            }
            if (!CheckCjoPathLegality(importSpec, cjoPath, fullPackageName, isRecursive, isMainPartPkgForTestPkg) ||
                !LoadImportedPackageFromCjo(fullPackageName, cjoPath, window)) {
                success = false
                continue
            }
            if (let Some(importPkg) <- GetPackage(fullPackageName)) {
                if (fromHost) {
                    SetLoadedFromHostModules(fullPackageName, true)
                }
                if (importPkg.isMacroPackage && isRecursive && !isVisibleImport && isMacroRelated) {
                    RemovePackage(fullPackageName, importPkg)
                    continue
                }
                let macroReExportCommonPackage = isVisibleImport && isMacroRelated && !importPkg.isMacroPackage
                if (!fromHost && ((!IsMacroRelatedPackageName(curPkg.fullPackageName) && !importPkg.isMacroPackage) ||
                    rootPkg.isMacroPackage || macroReExportCommonPackage)) {
                    HandleStdPackage(fullPackageName, cjoPath, isRecursive: isRecursive)
                    for (depStdPkg in importPkg.GetAllDependentStdPkgs()) {
                        HandleStdPackage(depStdPkg, FindAndSaveDepStdCjoPath(depStdPkg), isRecursive: true)
                    }
                } else {
                    SetOnlyUsedByMacro(fullPackageName, true)
                }
                success = ResolveImportedPackageHeaders(importPkg, headers, isRecursive: true) && success
            }
        }
        return success
    }

    private func HandleParsedPackage(pkg: Package, filePath: String, isUsedAsCommon: Bool, isRecursive: Bool,
        headers: HeaderResolution): Bool {
        var shouldPromoteMacroUse = false
        if (let Some(root) <- curPackage) {
            shouldPromoteMacroUse = root.isMacroPackage || (isUsedAsCommon && !pkg.isMacroPackage)
        }
        if (IsOnlyUsedByMacro(pkg.fullPackageName) && shouldPromoteMacroUse &&
            !IsLoadedFromHostModules(pkg.fullPackageName)) {
            SetOnlyUsedByMacro(pkg.fullPackageName, false)
            HandleStdPackage(pkg.fullPackageName, filePath, isRecursive: isRecursive)
            for (depStdPkg in pkg.GetAllDependentStdPkgs()) {
                HandleStdPackage(depStdPkg, FindAndSaveDepStdCjoPath(depStdPkg), isRecursive: true)
            }
            return ResolveImportedPackageHeaders(pkg, headers, isRecursive: true)
        }
        if (!pkg.TestAttr(Attribute.IMPORTED)) { return true }
        if (let Some(result) <- headers.completed.get(pkg.fullPackageName)) { return result }
        return ResolveImportedPackageHeaders(pkg, headers, isRecursive: true)
    }

    public func RemovePackage(fullPkgName: String, pkg: Package): Unit {
        indexedLoaders.remove(fullPkgName)
        packageNameMap.remove(fullPkgName)
        packageDecls.remove(fullPkgName)
        for (idx in 0..importedPackages.size) {
            if (importedPackages[idx].fullPackageName == pkg.fullPackageName) {
                importedPackages.remove(at: idx)
                return
            }
        }
    }

    func LoadImportedPackageFromCjo(fullPackageName: String, cjoPath: String): Bool {
        return LoadImportedPackageFromCjo(fullPackageName, cjoPath, ImportedCjoPrefetchWindow())
    }

    func LoadImportedPackageFromCjo(fullPackageName: String, cjoPath: String,
        window: ImportedCjoPrefetchWindow): Bool {
        if ((let Some(_) <- GetPackage(fullPackageName)) || loadingPackages.contains(fullPackageName)) {
            return true
        }
        loadingPackages.add(fullPackageName)
        let (ok, data, reason, prebuilt) = ConsumeImportedCjoBytes(cjoPath, window)
        if (!ok) {
            loadingPackages.remove(fullPackageName)
            diag.Diagnose(DiagCategory.IMPORT_PACKAGE, DEFAULT_POSITION,
                "failed to load imported package '${fullPackageName}' from '${cjoPath}': ${reason}")
            return false
        }
        let pkg = CreatePackage(fullPackageName)
        pkg.EnableAttr(Attribute.IMPORTED)
        let filesByIndex = HashMap<UInt32, File>()
        let idToFileMap = HashMap<UInt64, File>()
        let materializer = CjoSignatureMaterializer(fullPackageName, pkg, filesByIndex, idToFileMap, importedPackages,
            packageDecls, exportIdDeclMaps, diag, typeManager, importSrcCode: importSrcCode,
            canInline: canInlineImportedSource, canLoadFrozen: canLoadFrozenImportedSource,
            recordDecodeJobs: Int64(globalOptions.GetJobs()))
        materializer.SetCjoPath(cjoPath)
        if (!materializer.LoadOwnedPackageDependencies(data, prebuilt)) {
            loadingPackages.remove(fullPackageName)
            return false
        }
        indexedLoaders[fullPackageName] = materializer
        materializer.SetPeerLoaders(indexedLoaders)
        let info = CjoPackageInfo(pkg, materializer)
        packageNameMap.add(fullPackageName, info)
        packageDecls[fullPackageName] = info.pkgDecl
        importedPackages.add(pkg)
        loadingPackages.remove(fullPackageName)
        return true
    }

    func CanInlineImportedSource(opts: GlobalOptions): Bool {
        return opts.chirLLVM && enumIndex(opts.optimizationLevel) > enumIndex(OptimizationLevel.O1) &&
            !opts.enableCompileTest && !opts.enableHotReload
    }

    func CanLoadFrozenImportedSource(opts: GlobalOptions): Bool {
        return opts.IsCHIROptimizationLevelOverO2()
    }

    private func FindAndSaveDepStdCjoPath(fullPackageName: String): String {
        if (IsLoadedFromHostModules(fullPackageName)) {
            return ""
        }
        if (let Some(cachedPath) <- cjoFilePaths.get(fullPackageName)) {
            return cachedPath
        }
        let cjoPath = FindCjoPath(fullPackageName)
        if (!cjoPath.isEmpty()) {
            cjoFilePaths[fullPackageName] = cjoPath
        }
        return cjoPath
    }

    func HandleStdPackage(fullPackageName: String, cjoPath: String, isRecursive!: Bool = false): Unit {
        if (IsLoadedFromHostModules(fullPackageName)) {
            return
        }
        let depType = if (isRecursive) { DepType.INDIRECT } else { DepType.DIRECT }
        if (let Some(entry) <- stdDepsMap.get(cjoPath)) {
            if (entry.depType != depType) {
                entry.depType = DepType.BOTH
            }
            return
        }
        if (STANDARD_LIBS.contains(fullPackageName) && !cjoPath.isEmpty() && FileUtil.FileExist(cjoPath)) {
            stdDepsMap[cjoPath] = StdDepEntry(depType, fullPackageName)
        }
    }

    private func CheckCjoPathLegality(
        importSpec: ImportSpec,
        cjoPath: String,
        fullPackageName: String,
        isRecursive: Bool,
        isMainPartPkgForTestPkg: Bool
    ): Bool {
        if (!cjoPath.isEmpty()) {
            return true
        }
        let kind = if (isMainPartPkgForTestPkg) {
            DiagKindRefactor.package_missed_cjo_main_pkg_part_for_test_pkg
        } else {
            DiagKindRefactor.package_search_error
        }
        let range = if (isRecursive) {
            MakeRange(importSpec.begin, importSpec.begin + 1)
        } else {
            GetPackageNameRange(importSpec)
        }
        let builder = diag.AsBasicDiagnosticEngine().DiagnoseRefactor(kind, range, arguments: [fullPackageName])
        builder.AddHelp(DiagHelp(NO_CJO_HELP_INFO))
        builder.Emit()
        return false
    }

    func GetImportNameRange(importSpec: ImportSpec): BasicRange {
        if (importSpec.TestAttr(Attribute.IMPORTED)) {
            // The flat CJO has an exact spec range but no per-token positions.
            // Do not manufacture a prefix/identifier position from its spelling.
            return MakeRange(importSpec.begin, importSpec.end)
        }
        let im = importSpec.content
        let begin = if (im.prefixPoses.isEmpty()) { im.identifier.Begin() } else { im.prefixPoses[0] }
        return MakeRange(begin, im.identifier.End())
    }

    func GetPackageNameRange(importSpec: ImportSpec): BasicRange {
        let im = importSpec.content
        if (importSpec.TestAttr(Attribute.IMPLICIT_ADD)) {
            return MakeRange(DEFAULT_POSITION, im.identifier.Val())
        }
        if (importSpec.TestAttr(Attribute.IMPORTED) ||
            IsPackageImportForCheck(importSpec, im.GetImportedPackageNameWithIsDecl(), sourcePackagesForMembers)) {
            return GetImportNameRange(importSpec)
        }
        if (im.prefixPoses.isEmpty() || im.prefixPaths.isEmpty()) {
            return MakeRange(im.identifier.Begin(), im.identifier.End())
        }
        return MakeRange(im.prefixPoses[0],
            im.prefixPoses[im.prefixPoses.size - 1] + im.prefixPaths[im.prefixPaths.size - 1].size)
    }
}
