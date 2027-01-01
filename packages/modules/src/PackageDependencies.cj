package cjcj::modules

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::utils.{CORE_PACKAGE_NAME, JoinStrings, FileUtil, STANDARD_LIBS}
import cjcj::ast.AnnotationKind as AstAnnotationKind
import std.collection.*
import std.sort.*

public enum DepType {
    | DIRECT
    | INDIRECT
    | BOTH
}

private func DepTypeIndex(depType: DepType): Int64 {
    return match (depType) {
        case DepType.DIRECT => 0
        case DepType.INDIRECT => 1
        case DepType.BOTH => 2
    }
}

extend DepType <: Equatable<DepType> {
    public operator func ==(right: DepType): Bool {
        return DepTypeIndex(this) == DepTypeIndex(right)
    }

    public operator func !=(right: DepType): Bool {
        return !(this == right)
    }
}

class StdDepEntry {
    public var depType: DepType
    public var fullPackageName: String

    public init(depType: DepType, fullPackageName: String) {
        this.depType = depType
        this.fullPackageName = fullPackageName
    }
}

class CjoPackageInfo {
    public var loader: Option<CjoSignatureMaterializer> = None
    public var pkg: Package
    public var pkgDecl: PackageDecl
    var declMap = PackageMemberViews()
    public let implicitDeclMap: HashMap<String, Decl> = HashMap<String, Decl>()
    public var onlyUsedByMacro: Bool = false
    public var loadedFromHostModules: Bool = false

    public init(pkg: Package) {
        this.pkg = pkg
        this.pkgDecl = PackageDecl(pkg)
    }

    public init(pkg: Package, loader: CjoSignatureMaterializer) {
        this.pkg = pkg
        this.pkgDecl = PackageDecl(pkg)
        this.loader = Some(loader)
    }
}

class DependencyGraph {
    private let dependencyMap: HashMap<String, HashMap<String, ArrayList<ImportSpec>>> =
        HashMap<String, HashMap<String, ArrayList<ImportSpec>>>()
    private let pkgReExportMap: HashMap<String, HashSet<String>> = HashMap<String, HashSet<String>>()
    private let cacheDirectDependencyPackageDecls: HashMap<String, ArrayList<PackageDecl>> =
        HashMap<String, ArrayList<PackageDecl>>()
    private let cacheDependencyPackageDecls: HashMap<String, ArrayList<PackageDecl>> =
        HashMap<String, ArrayList<PackageDecl>>()
    private let cacheDependencyPackageNames: HashMap<String, ArrayList<String>> = HashMap<String, ArrayList<String>>()

    public func GetDirectDependencyPackageDecls(importManager: ImportManager, fullPackageName: String): ArrayList<PackageDecl> {
        if (let Some(cached) <- cacheDirectDependencyPackageDecls.get(fullPackageName)) {
            return cached
        }
        let packageDecls = ArrayList<PackageDecl>()
        let collected = HashSet<Node>()
        let tmpQueue = ArrayList<PackageDecl>()
        let edgeNames = ArrayList<String>()
        for (edgeName in GetEdges(fullPackageName).keys()) {
            edgeNames.add(edgeName)
        }
        sort(edgeNames, by: { left: String, right: String =>
            if (left < right) {
                Ordering.LT
            } else if (left > right) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        })
        for (edgeName in edgeNames) {
            if (let Some(pkgDecl) <- importManager.GetPackageDecl(edgeName)) {
                collected.add(pkgDecl)
                packageDecls.add(pkgDecl)
                if (pkgDecl.srcPackage.isMacroPackage) {
                    tmpQueue.add(pkgDecl)
                }
            }
        }
        var head: Int64 = 0
        while (head < tmpQueue.size) {
            let pkgDecl = tmpQueue[head]
            head++
            if (let Some(reExports) <- pkgReExportMap.get(pkgDecl.srcPackage.fullPackageName)) {
                let names = reExports.toArray()
                sort(names)
                for (reExportPackageName in names) {
                    if (let Some(reExportPkgDecl) <- importManager.GetPackageDecl(reExportPackageName)) {
                        // Mark before enqueueing, including transitive macro packages.
                        if (!collected.add(reExportPkgDecl)) {
                            continue
                        }
                        if (reExportPkgDecl.srcPackage.isMacroPackage) {
                            tmpQueue.add(reExportPkgDecl)
                        } else {
                            packageDecls.add(reExportPkgDecl)
                        }
                    }
                }
            }
        }
        cacheDirectDependencyPackageDecls[fullPackageName] = packageDecls
        return packageDecls
    }

    func GetAllDependencyPackageDecls(importManager: ImportManager, fullPackageName: String,
        includeMacroPkg: Bool): ArrayList<PackageDecl> {
        let keyPair = fullPackageName + "|" + if (includeMacroPkg) { "true" } else { "false" }
        if (let Some(cached) <- cacheDependencyPackageDecls.get(keyPair)) {
            return cached
        }
        let packageDecls = ArrayList<PackageDecl>()
        for (pkgName in GetAllDependencyPackageNames(importManager, fullPackageName, includeMacroPkg)) {
            if (let Some(pkgDecl) <- importManager.GetPackageDecl(pkgName)) {
                packageDecls.add(pkgDecl)
            }
        }
        cacheDependencyPackageDecls[keyPair] = packageDecls
        return packageDecls
    }

    func GetAllDependencyPackageNames(importManager: ImportManager, fullPackageName: String,
        includeMacroPkg: Bool): ArrayList<String> {
        let keyPair = fullPackageName + "|" + if (includeMacroPkg) { "true" } else { "false" }
        if (let Some(cached) <- cacheDependencyPackageNames.get(keyPair)) {
            return cached
        }
        let packageNames = HashSet<String>()
        let stack = ArrayList<String>()
        let edgeNames = ArrayList<String>()
        for (edgeName in GetEdges(fullPackageName).keys()) {
            edgeNames.add(edgeName)
        }
        sort(edgeNames, by: { left: String, right: String =>
            if (left < right) {
                Ordering.LT
            } else if (left > right) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        })
        for (edgeName in edgeNames) {
            stack.add(edgeName)
        }
        while (!stack.isEmpty()) {
            let pkgName = stack[stack.size - 1]
            stack.remove(at: stack.size - 1)
            if (packageNames.contains(pkgName)) {
                continue
            }
            let nestedEdgeNames = ArrayList<String>()
            for (edgeName in GetEdges(pkgName).keys()) {
                nestedEdgeNames.add(edgeName)
            }
            sort(nestedEdgeNames, by: { left: String, right: String =>
                if (left < right) {
                    Ordering.LT
                } else if (left > right) {
                    Ordering.GT
                } else {
                    Ordering.EQ
                }
            })
            for (edgeName in nestedEdgeNames) {
                stack.add(edgeName)
            }
            packageNames.add(pkgName)
        }
        let out = ArrayList<String>()
        for (pkgName in packageNames) {
            if (includeMacroPkg || !importManager.IsMacroRelatedPackageName(pkgName)) {
                out.add(pkgName)
            }
        }
        sort(out, by: { left: String, right: String =>
            if (left < right) {
                Ordering.LT
            } else if (left > right) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        })
        cacheDependencyPackageNames[keyPair] = out
        return out
    }

    public func AddDependenciesForPackage(importManager: ImportManager, pkg: Package): Unit {
        if (dependencyMap.contains(pkg.fullPackageName)) {
            return
        }
        for (file in pkg.files) {
            for (importSpec in file.imports) {
                AddDependenciesForImport(importManager, pkg, importSpec)
            }
        }
    }

    public func Clear(): Unit {
        dependencyMap.clear()
        pkgReExportMap.clear()
        cacheDirectDependencyPackageDecls.clear()
        cacheDependencyPackageDecls.clear()
        cacheDependencyPackageNames.clear()
    }

    private func GetEdges(fullPackageName: String): HashMap<String, ArrayList<ImportSpec>> {
        if (let Some(edges) <- dependencyMap.get(fullPackageName)) {
            return edges
        }
        return HashMap<String, ArrayList<ImportSpec>>()
    }

    private func AddDependenciesForImport(importManager: ImportManager, pkg: Package, importSpec: ImportSpec): Unit {
        let fullPackageName = importManager.GetPackageNameByImport(importSpec)
        let packageValue = importManager.GetPackage(fullPackageName) ?? return ()
        if (packageValue.fullPackageName == pkg.fullPackageName) {
            return
        }
        AddDependency(pkg.fullPackageName, packageValue.fullPackageName, importSpec)
        AddDependenciesForPackage(importManager, packageValue)
        let relation = GetPackageRelation(pkg.fullPackageName, fullPackageName)
        if (importSpec.IsReExport() && IsVisibleFromPackage(importSpec, relation)) {
            if (!pkgReExportMap.contains(pkg.fullPackageName)) {
                pkgReExportMap[pkg.fullPackageName] = HashSet<String>()
            }
            if (let Some(reExports) <- pkgReExportMap.get(pkg.fullPackageName)) {
                reExports.add(fullPackageName)
            }
        }
    }

    private func AddDependency(u: String, v: String, importSpec: ImportSpec): Unit {
        if (!dependencyMap.contains(u)) {
            dependencyMap[u] = HashMap<String, ArrayList<ImportSpec>>()
        }
        if (let Some(edges) <- dependencyMap.get(u)) {
            if (!edges.contains(v)) {
                edges[v] = ArrayList<ImportSpec>()
            }
            if (let Some(imports) <- edges.get(v)) {
                imports.add(importSpec)
            }
        }
    }
}

public func EscapeJson(text: String): String {
    return text.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n").replace("\r", "\\r")
}

// One entry of the "dependencies" array in the package dependency descriptor (see
// GeneratePkgDepInfo).
private class DependencyInfoItem {
    public var packageName: String = ""
    public var orPackage: String = ""
    public var isStd: Bool = false
    public let imports: ArrayList<ImportSpec> = ArrayList<ImportSpec>()

    public init() {}
}

extend ImportManager {
    public func GeneratePkgDepInfo(pkgs: ArrayList<Package>): ArrayList<String> {
        let out = ArrayList<String>()
        for (pkg in pkgs) {
            out.add(GeneratePkgDepInfo(pkg, exportCJO: false))
        }
        return out
    }

    // Emit the full package dependency descriptor JSON (package / isMacro / accessLevel / structured
    // dependencies with import positions / transitive std-dependencies / feature set / product flag),
    // as consumed by --scan-dependency. exportCJO=true (the .cjo-write default) records import file
    // names rather than absolute paths and derives std-dependencies from the package's collected
    // dependent std packages.
    public func GeneratePkgDepInfo(pkg: Package, exportCJO!: Bool = true): String {
        let dependencies = HashMap<String, DependencyInfoItem>()
        let features = HashSet<String>()
        var isProduct = true
        for (file in pkg.files) {
            for (importSpec in file.imports) {
                if (importSpec.IsImportMulti() || (importSpec.TestAttr(Attribute.IMPLICIT_ADD) &&
                    importSpec.implicitDependencyPackage.isEmpty())) { continue }
                let names = if (importSpec.implicitDependencyPackage.isEmpty()) { GetPossibleCjoNames(importSpec) } else {
                    ArrayList<String>([importSpec.implicitDependencyPackage])
                }
                if (names.isEmpty()) {
                    continue
                }
                let longName = FileUtil.ToPackageName(names[0])
                let shortName = FileUtil.ToPackageName(names[names.size - 1])
                if (!dependencies.contains(longName)) {
                    dependencies[longName] = CreateDepInfoItem(longName, shortName)
                }
                if (let Some(item) <- dependencies.get(longName)) {
                    item.imports.add(importSpec)
                }
            }
            if (let Some(featureDirective) <- file.feature) {
                if (let Some(set) <- featureDirective.featuresSet) {
                    for (featureId in set.content) {
                        features.add(featureId.ToString())
                    }
                }
                for (anno in featureDirective.annotations) {
                    if (anno.kind == AstAnnotationKind.NON_PRODUCT) {
                        isProduct = false
                    }
                }
            }
        }
        return "{\"package\":\"" + EscapeJson(pkg.fullPackageName) + "\"," +
            "\"isMacro\":" + DepInfoBool(pkg.isMacroPackage) + "," +
            "\"accessLevel\":\"" + DepInfoAccessLevel(pkg.accessible) + "\"," +
            "\"dependencies\":" + DependenciesToJson(dependencies, exportCJO) + "," +
            "\"std-dependencies\":" + StdDependenciesToJson(dependencies, pkg, exportCJO) + "," +
            "\"features\":" + FeatureSetToJson(features) + "," +
            "\"product\":" + DepInfoBool(isProduct) + "}"
    }

    private func CreateDepInfoItem(longName: String, shortName: String): DependencyInfoItem {
        let item = DependencyInfoItem()
        if (STANDARD_LIBS.contains(longName)) {
            item.packageName = longName
            item.isStd = true
        } else if (STANDARD_LIBS.contains(shortName)) {
            item.packageName = shortName
            item.isStd = true
        } else {
            item.packageName = shortName
            if (longName != shortName) {
                item.orPackage = longName
            }
            item.isStd = false
        }
        return item
    }

    private func DependenciesToJson(dependencies: HashMap<String, DependencyInfoItem>, exportCJO: Bool): String {
        let keys = ArrayList<String>()
        for (key in dependencies.keys()) {
            keys.add(key)
        }
        sort(keys)
        let items = ArrayList<String>()
        for (name in keys) {
            if (let Some(item) <- dependencies.get(name)) {
                items.add(DependencyItemToJson(item, exportCJO))
            }
        }
        return "[" + JoinStrings(items, ",") + "]"
    }

    private func DependencyItemToJson(item: DependencyInfoItem, exportCJO: Bool): String {
        var value = "{\"package\":\"" + EscapeJson(item.packageName) + "\","
        if (!item.orPackage.isEmpty()) {
            value += "\"orPackage\":\"" + EscapeJson(item.orPackage) + "\","
        }
        value += "\"isStd\":" + DepInfoBool(item.isStd) + ","
        value += "\"imports\":" + ImportSpecsToJson(item.imports, exportCJO) + "}"
        return value
    }

    private func ImportSpecsToJson(imports: ArrayList<ImportSpec>, exportCJO: Bool): String {
        let items = ArrayList<String>()
        for (importSpec in imports) {
            items.add(ImportSpecToJson(importSpec, exportCJO))
        }
        // Canonicalize the emitted content, independent of file IDs and tied positions.
        // Keep an array so identical import fragments are preserved.
        sort(items)
        return "[" + JoinStrings(items, ",") + "]"
    }

    private func ImportSpecToJson(importSpec: ImportSpec, exportCJO: Bool): String {
        var fileName = ""
        if (let Some(curFileValue) <- importSpec.curFile) {
            fileName = if (exportCJO) { curFileValue.fileName } else { curFileValue.filePath }
        }
        return "{\"file\":\"" + EscapeJson(fileName) + "\"," +
            "\"begin\":" + DepInfoPosition(importSpec.begin) + "," +
            "\"end\":" + DepInfoPosition(importSpec.end) + "}"
    }

    private func DepInfoPosition(pos: Position): String {
        return "{\"line\":" + pos.line.toString() + ",\"column\":" + pos.column.toString() + "}"
    }

    private func StdDependenciesToJson(
        dependencies: HashMap<String, DependencyInfoItem>,
        pkg: Package,
        exportCJO: Bool
    ): String {
        let stdDependencies = HashMap<String, HashSet<String>>()
        stdDependencies[CORE_PACKAGE_NAME] = HashSet<String>()
        let path = ArrayList<String>([pkg.fullPackageName])
        if (exportCJO) {
            for (stdName in pkg.GetAllDependentStdPkgs()) {
                CollectStdDependency(stdDependencies, stdName, path)
            }
        } else {
            for (depName in dependencies.keys()) {
                if (let Some(item) <- dependencies.get(depName)) {
                    if (item.isStd) {
                        CollectStdDependency(stdDependencies, item.packageName, path,
                            allowStdMacroHostFallback: !pkg.isMacroPackage)
                    }
                }
            }
        }
        let keys = ArrayList<String>()
        for (key in stdDependencies.keys()) {
            keys.add(key)
        }
        sort(keys)
        let items = ArrayList<String>()
        for (stdName in keys) {
            let imports = if (let Some(importSet) <- stdDependencies.get(stdName)) {
                FeatureSetToJson(importSet)
            } else {
                "[]"
            }
            items.add("{\"" + EscapeJson(stdName) + "\":" + imports + "}")
        }
        return "[" + JoinStrings(items, ",") + "]"
    }

    internal func DiagnosePackageCycle(path: ArrayList<String>, start: Int64): Unit {
        let cycle = ArrayList<String>()
        for (idx in start..path.size) { cycle.add(path[idx]) }
        cycle.add(path[start])
        diag.DiagnoseRefactor(DiagKindRefactor.module_unsupport_circular_dependencies, DEFAULT_POSITION,
            arguments: [JoinStrings(cycle, " -> ")])
    }

    private func CollectStdDependency(
        stdDependencies: HashMap<String, HashSet<String>>,
        stdPkg: String,
        path: ArrayList<String>,
        allowHostFallback!: Bool = false,
        allowStdMacroHostFallback!: Bool = false
    ): Unit {
        if (!STANDARD_LIBS.contains(stdPkg)) { return }
        for (idx in 0..path.size) {
            if (path[idx] == stdPkg) {
                DiagnosePackageCycle(path, idx)
                return
            }
        }
        let canUseHostFallback = allowHostFallback || (allowStdMacroHostFallback && IsStdMacroPackage(stdPkg))
        if (IsLoadedFromHostModules(stdPkg) && !canUseHostFallback) {
            diag.DiagnoseRefactor(DiagKindRefactor.package_search_error, DEFAULT_POSITION, arguments: [stdPkg])
            return
        }
        if (stdDependencies.contains(stdPkg)) {
            return
        }
        let importInfo = HashSet<String>()
        stdDependencies[stdPkg] = importInfo
        var pkgOpt = GetPackage(stdPkg)
        var fromHost = IsLoadedFromHostModules(stdPkg)
        if (let None <- pkgOpt) {
            var cjoPath = FindCjoPath(stdPkg)
            if (cjoPath.isEmpty() && canUseHostFallback) {
                cjoPath = FindHostCjoPath(stdPkg)
                fromHost = !cjoPath.isEmpty()
            }
            if (cjoPath.isEmpty()) {
                diag.DiagnoseRefactor(DiagKindRefactor.package_search_error, DEFAULT_POSITION, arguments: [stdPkg])
                return
            }
            if (!LoadImportedPackageFromCjo(stdPkg, cjoPath)) {
                return
            }
            if (fromHost) {
                SetLoadedFromHostModules(stdPkg, true)
            }
            pkgOpt = GetPackage(stdPkg)
        }
        if (let Some(stdPkgInfo) <- pkgOpt) {
            for (file in stdPkgInfo.files) {
                for (importSpec in file.imports) {
                    let importedPackage = importSpec.content.GetImportedPackageNameWithIsDecl()
                    // std.ast's private flatbuffers support is linked into std.ast,
                    // not installed as a separate libcangjie-std-flatbuffers library.
                    // Keep non-std imports in dependencies, not this std link graph.
                    if (STANDARD_LIBS.contains(importedPackage)) {
                        importInfo.add(importedPackage)
                    }
                }
            }
        }
        let childAllowHostFallback = allowHostFallback || fromHost ||
            (allowStdMacroHostFallback && (pkgOpt?.isMacroPackage ?? false))
        let importNames = ArrayList<String>()
        for (importName in importInfo) {
            importNames.add(importName)
        }
        path.add(stdPkg)
        for (importName in importNames) {
            CollectStdDependency(stdDependencies, importName, path,
                allowHostFallback: childAllowHostFallback,
                allowStdMacroHostFallback: allowStdMacroHostFallback)
        }
        path.remove(at: path.size - 1)
    }

    private func FeatureSetToJson(features: HashSet<String>): String {
        let ordered = ArrayList<String>()
        for (feature in features) {
            ordered.add(feature)
        }
        sort(ordered)
        let items = ArrayList<String>()
        for (feature in ordered) {
            items.add("\"" + EscapeJson(feature) + "\"")
        }
        return "[" + JoinStrings(items, ",") + "]"
    }

    private func DepInfoBool(value: Bool): String {
        return if (value) { "true" } else { "false" }
    }

    private func DepInfoAccessLevel(level: AccessLevel): String {
        return match (level) {
            case AccessLevel.PUBLIC => "public"
            case AccessLevel.PROTECTED => "protected"
            case _ => "internal"
        }
    }

    public func GeneratePkgDepInfoByCjo(path: String): ArrayList<String> {
        let out = ArrayList<String>()
        let loader = ReadCjo("", path) ?? return out
        let depInfo = loader.LoadPackageDepInfo()
        if (!depInfo.isEmpty()) {
            out.add(depInfo)
        }
        return out
    }
}
