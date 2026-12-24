package cjcj::sema

import std.collection.*
import std.sort.sort
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::incremental_compilation.IncreKind
import cjcj::incremental_compilation.SemanticInfo
import cjcj::mangle.BaseMangler
import cjcj::modules.SemaImportManager
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::utils.CORE_PACKAGE_NAME as UTILS_CORE_PACKAGE_NAME

// C++ include/cangjie/Frontend/CompileStrategy.h:28-32.
public enum StrategyType {
    | DEFAULT
    | FULL_COMPILE
    | INCREMENTAL_COMPILE
}

private func StrategyTypeIndex(kind: StrategyType): Int64 {
    return match (kind) {
        case StrategyType.DEFAULT => 0
        case StrategyType.FULL_COMPILE => 1
        case StrategyType.INCREMENTAL_COMPILE => 2
    }
}

extend StrategyType <: Equatable<StrategyType> {
    public operator func ==(rhs: StrategyType): Bool {
        return StrategyTypeIndex(this) == StrategyTypeIndex(rhs)
    }

    public operator func !=(rhs: StrategyType): Bool {
        return !(this == rhs)
    }
}

public class CompilerInstance {
    public var typeManager: TypeManager = TypeManager()
    public var globalOptions: OptionGlobalOptions = OptionGlobalOptions()
    public var kind: IncreKind = IncreKind.INVALID
    public var compileStrategy: StrategyType = StrategyType.DEFAULT
    public var buildTrie: Bool = true
    public var frontendDumpActionIsTypeCheck: Bool = false
    public var diag: Option<BasicDiagnosticEngine> = None
    public var importManager: Option<SemaImportManager> = None
    public var mangler: BaseMangler = BaseMangler()
    // CompilerInstance.h:573-574: merged source and imported packages.
    public let packages: ArrayList<Package> = ArrayList<Package>()
    public let sourcePackages: ArrayList<Package> = ArrayList<Package>()
    public let packageDecls: ArrayList<PackageDecl> = ArrayList<PackageDecl>()
    public let importedPackageDecls: ArrayList<PackageDecl> = ArrayList<PackageDecl>()
    public let resolvedImportedDeclsMap: HashMap<UInt64, HashMap<String, ArrayList<Decl>>> =
        HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
    public let resolvedPackageMemberDeclsMap: HashMap<String, HashMap<String, ArrayList<Decl>>> =
        HashMap<String, HashMap<String, ArrayList<Decl>>>()
    public let resolvedImplicitPackageMemberDeclsMap: HashMap<String, HashMap<String, Decl>> =
        HashMap<String, HashMap<String, Decl>>()
    public let resolvedImportPackageNameMap: HashMap<Node, (String, Bool)> =
        HashMap<Node, (String, Bool)>()
    public let resolvedPackageDeclMap: HashMap<String, PackageDecl> = HashMap<String, PackageDecl>()
    public let resolvedCjoPackageMemberDeclsMap: HashMap<String, HashMap<String, ArrayList<Decl>>> =
        HashMap<String, HashMap<String, ArrayList<Decl>>>()
    public let resolvedUsedMacroDeclsMap: HashMap<UInt64, HashMap<String, ArrayList<Decl>>> =
        HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
    private var resolvedImportsShared: Bool = false
    public let pkgCtxMap: HashMap<Node, ASTContext> = HashMap<Node, ASTContext>()
    public var cacheSemaUsage: Option<(SemanticInfo) -> Unit> = None
    public init() {}

    // CompilerInstance.h:260-268 CompilerInstance::GetPackages.
    public func GetPackages(): ArrayList<Package> {
        let result = ArrayList<Package>()
        for (pkg in packages) {
            result.add(pkg)
        }
        return result
    }

    // CompilerInstance.cpp:1095-1102 CompilerInstance::GetSourcePackages.
    public func GetSourcePackages(): ArrayList<Package> {
        let result = ArrayList<Package>()
        for (pkg in sourcePackages) {
            result.add(pkg)
        }
        return result
    }

    // C++ CompilerInstance.h:563. The closure preserves the frontend-owned cache across the package boundary.
    public func CacheSemaUsage(info: SemanticInfo): Unit {
        cacheSemaUsage.getOrThrow()(info)
    }

    public func IsBuildTrie(): Bool {
        return buildTrie
    }

    public func SetBuildTrie(flag: Bool): Unit {
        buildTrie = flag
    }

    public func GetASTContextByPackage(pkg: Option<Package>): Option<ASTContext> {
        if (let None <- pkg) {
            return None
        }
        return pkgCtxMap.get(pkg.getOrThrow())
    }

    public func MarkResolvedImportsShared(): Unit {
        resolvedImportsShared = true
    }

    public func RegisterSharedImportedTypeAliases(sharedGlobals: HashMap<String, ArrayList<Decl>>): Unit {
        for ((name, decls) in sharedGlobals) {
            typeManager.RecordResolvedImportedTypeAliases(name, decls)
        }
    }

    public func SeedSharedImportedDeclMap(fileHash: UInt64, sharedGlobals: HashMap<String, ArrayList<Decl>>): Unit {
        if (sharedGlobals.isEmpty()) { return }
        if (!resolvedImportedDeclsMap.contains(fileHash)) {
            let fileMap = HashMap<String, ArrayList<Decl>>()
            for ((name, decls) in sharedGlobals) {
                fileMap[name] = decls
            }
            resolvedImportedDeclsMap[fileHash] = fileMap
            typeManager.BindResolvedImportedFileMap(fileHash, fileMap)
            return
        }
        let fileMap = EnsureOwnedNamedMap(resolvedImportedDeclsMap, fileHash)
        for ((name, decls) in sharedGlobals) {
            if (!fileMap.contains(name)) {
                fileMap[name] = decls
            } else {
                AddDeclsToNamedMap(fileMap, name, decls)
            }
        }
        typeManager.BindResolvedImportedFileMap(fileHash, fileMap)
    }

    public func SeedResolvedPackageMemberMap(packageName: String, members: HashMap<String, ArrayList<Decl>>): Unit {
        if (!resolvedPackageMemberDeclsMap.contains(packageName)) {
            resolvedPackageMemberDeclsMap[packageName] = members
            return
        }
        let packageMap = EnsureOwnedNamedMap(resolvedPackageMemberDeclsMap, packageName)
        for ((name, decls) in members) {
            AddDeclsToNamedMap(packageMap, name, decls)
        }
    }

    public func AddResolvedImportedDecls(fileHash: UInt64, name: String, decls: ArrayList<Decl>): Unit {
        let fileMap = EnsureOwnedNamedMap(resolvedImportedDeclsMap, fileHash)
        AddDeclsToNamedMap(fileMap, name, decls)
        typeManager.BindResolvedImportedFileMap(fileHash, fileMap, delta: Some((name, decls)))
        typeManager.RecordResolvedImportedTypeAliases(name, decls)
    }

    public func AddResolvedPackageMemberDecls(packageName: String, name: String, decls: ArrayList<Decl>): Unit {
        let packageMap = EnsureOwnedNamedMap(resolvedPackageMemberDeclsMap, packageName)
        AddDeclsToNamedMap(packageMap, name, decls)
    }

    public func AddResolvedImplicitPackageMemberDecl(packageName: String, name: String, decl: Decl): Unit {
        let packageMap = EnsureOwnedDeclMap(resolvedImplicitPackageMemberDeclsMap, packageName)
        packageMap[name] = decl
    }

    public func AddResolvedImportPackageName(importSpec: ImportSpec, packageName: String, isImportPackage: Bool): Unit {
        resolvedImportPackageNameMap[importSpec] = (packageName, isImportPackage)
    }

    public func AddResolvedPackageDecl(packageName: String, packageDecl: PackageDecl): Unit {
        resolvedPackageDeclMap[packageName] = packageDecl
    }

    public func AddResolvedCjoPackageMemberDecls(packageName: String, name: String, decls: ArrayList<Decl>): Unit {
        let packageMap = EnsureOwnedNamedMap(resolvedCjoPackageMemberDeclsMap, packageName)
        AddDeclsToNamedMap(packageMap, name, decls)
    }

    public func AddResolvedUsedMacroDecls(fileIndex: UInt64, packageName: String, decls: ArrayList<Decl>): Unit {
        let fileMap = EnsureOwnedNamedMap(resolvedUsedMacroDeclsMap, fileIndex)
        AddDeclsToNamedMap(fileMap, packageName, decls)
    }

    private func EnsureOwnedNamedMap<K>(outer: HashMap<K, HashMap<String, ArrayList<Decl>>>,
        key: K): HashMap<String, ArrayList<Decl>> where K <: Hashable & Equatable<K> {
        if (let Some(existing) <- outer.get(key)) {
            if (!resolvedImportsShared) { return existing }
            let detached = HashMap<String, ArrayList<Decl>>()
            for ((k, v) in existing) { detached[k] = v }
            outer[key] = detached
            return detached
        }
        let created = HashMap<String, ArrayList<Decl>>()
        outer[key] = created
        return created
    }

    private func EnsureOwnedDeclMap(outer: HashMap<String, HashMap<String, Decl>>,
        key: String): HashMap<String, Decl> {
        if (let Some(existing) <- outer.get(key)) {
            if (!resolvedImportsShared) { return existing }
            let detached = HashMap<String, Decl>()
            for ((k, v) in existing) { detached[k] = v }
            outer[key] = detached
            return detached
        }
        let created = HashMap<String, Decl>()
        outer[key] = created
        return created
    }

    private static func IsStrictlySortedByPos(decls: ArrayList<Decl>): Bool {
        var i: Int64 = 1
        while (i < decls.size) {
            if (!CompNodeByPos(decls[i - 1], decls[i])) {
                return false
            }
            i++
        }
        return true
    }

    // Both import writers can own their map while still sharing individual overload lists.
    internal static func AddDeclsToNamedMap(map: HashMap<String, ArrayList<Decl>>, name: String,
        decls: ArrayList<Decl>): Unit {
        if (let Some(existing) <- map.get(name)) {
            if (decls.isEmpty()) { return }
            let seen = HashSet<Decl>(existing)
            var merged: Option<ArrayList<Decl>> = None
            for (decl in decls) {
                if (seen.add(decl)) {
                    let target = merged ?? ArrayList<Decl>(existing)
                    target.add(decl)
                    merged = Some(target)
                }
            }
            if (let Some(updated) <- merged) {
                sort(updated, by: { left: Decl, right: Decl =>
                    if (CompNodeByPos(left, right)) { Ordering.LT }
                    else if (CompNodeByPos(right, left)) { Ordering.GT }
                    else { Ordering.EQ }
                })
                map[name] = updated
            }
            return
        }
        if (decls.isEmpty()) {
            map[name] = ArrayList<Decl>()
            return
        }
        if (IsStrictlySortedByPos(decls)) {
            map[name] = ArrayList<Decl>(decls)
            return
        }
        let unique = ArrayList<Decl>()
        let seen = HashSet<Decl>()
        for (decl in decls) {
            if (seen.add(decl)) { unique.add(decl) }
        }
        sort(unique, by: { left: Decl, right: Decl =>
            if (CompNodeByPos(left, right)) { Ordering.LT }
            else if (CompNodeByPos(right, left)) { Ordering.GT }
            else { Ordering.EQ }
        })
        map[name] = unique
    }

    private static func CompNodeByPos(left: Decl, right: Decl): Bool {
        return left.begin.fileID < right.begin.fileID ||
            (left.begin.fileID == right.begin.fileID && left.begin < right.begin) ||
            (left.begin.fileID == right.begin.fileID && left.begin == right.begin && left.objectId < right.objectId)
    }

}

public func GetImportedDecl(ctx: ASTContext, fullPackageName: String, name: String): Option<Decl> {
    if (let Some(packageMap) <- ctx.resolvedCjoPackageMemberDeclsMap.get(fullPackageName)) {
        if (let Some(decls) <- packageMap.get(name)) {
            if (!decls.isEmpty()) {
                return Some(decls[0])
            }
        }
    }
    if (let Some(implicitPackageMap) <- ctx.resolvedImplicitPackageMemberDeclsMap.get(fullPackageName)) {
        return implicitPackageMap.get(name)
    }
    return None
}

public func GetCoreDecl(ctx: ASTContext, name: String): Option<Decl> {
    return GetImportedDecl(ctx, UTILS_CORE_PACKAGE_NAME, name)
}
