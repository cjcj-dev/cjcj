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
    private let fileImports = HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
    public prop resolvedImportedDeclsMap: HashMap<UInt64, HashMap<String, ArrayList<Decl>>> {
        get() {
            typeManager.boundImportMerges.Finish()
            return fileImports
        }
    }
    private let packageMerges = NamedDeclMerges<String>()
    private let packageMembers = HashMap<String, HashMap<String, ArrayList<Decl>>>()
    public prop resolvedPackageMemberDeclsMap: HashMap<String, HashMap<String, ArrayList<Decl>>> {
        get() {
            packageMerges.Finish()
            return packageMembers
        }
    }
    public let resolvedImplicitPackageMemberDeclsMap: HashMap<String, HashMap<String, Decl>> =
        HashMap<String, HashMap<String, Decl>>()
    public let resolvedImportPackageNameMap: HashMap<Node, (String, Bool)> =
        HashMap<Node, (String, Bool)>()
    public let resolvedPackageDeclMap: HashMap<String, PackageDecl> = HashMap<String, PackageDecl>()
    private let cjoMerges = NamedDeclMerges<String>()
    private let cjoMembers = HashMap<String, HashMap<String, ArrayList<Decl>>>()
    public prop resolvedCjoPackageMemberDeclsMap: HashMap<String, HashMap<String, ArrayList<Decl>>> {
        get() {
            cjoMerges.Finish()
            return cjoMembers
        }
    }
    private let macroMerges = NamedDeclMerges<UInt64>()
    private let usedMacros = HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
    public prop resolvedUsedMacroDeclsMap: HashMap<UInt64, HashMap<String, ArrayList<Decl>>> {
        get() {
            macroMerges.Finish()
            return usedMacros
        }
    }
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
        typeManager.FinishImportMerges()
        packageMerges.Finish()
        cjoMerges.Finish()
        macroMerges.Finish()
        resolvedImportsShared = true
    }

    public func RegisterSharedImportedTypeAliases(sharedGlobals: HashMap<String, ArrayList<Decl>>): Unit {
        for ((name, decls) in sharedGlobals) {
            typeManager.RecordResolvedImportedTypeAliases(name, decls)
        }
    }

    public func SeedSharedImportedDeclMap(fileHash: UInt64, sharedGlobals: HashMap<String, ArrayList<Decl>>): Unit {
        if (sharedGlobals.isEmpty()) { return }
        if (!fileImports.contains(fileHash)) {
            let fileMap = HashMap<String, ArrayList<Decl>>()
            for ((name, decls) in sharedGlobals) {
                fileMap[name] = decls
            }
            fileImports[fileHash] = fileMap
            typeManager.BindResolvedImportedFileMap(fileHash, fileMap)
            return
        }
        let fileMap = EnsureOwnedNamedMap(fileImports, fileHash)
        for ((name, decls) in sharedGlobals) {
            if (!fileMap.contains(name)) {
                fileMap[name] = decls
            } else {
                typeManager.boundImportMerges.Add(fileHash, fileMap, name, decls)
            }
        }
        typeManager.BindResolvedImportedFileMap(fileHash, fileMap)
    }

    public func SeedResolvedPackageMemberMap(packageName: String, members: HashMap<String, ArrayList<Decl>>): Unit {
        if (!packageMembers.contains(packageName)) {
            packageMembers[packageName] = members
            return
        }
        let packageMap = EnsureOwnedNamedMap(packageMembers, packageName)
        for ((name, decls) in members) {
            packageMerges.Add(packageName, packageMap, name, decls)
        }
    }

    public func AddResolvedImportedDecls(fileHash: UInt64, name: String, decls: ArrayList<Decl>): Unit {
        let fileMap = EnsureOwnedNamedMap(fileImports, fileHash)
        typeManager.boundImportMerges.Add(fileHash, fileMap, name, decls)
        typeManager.BindResolvedImportedFileMap(fileHash, fileMap, delta: Some((name, decls)))
        typeManager.RecordResolvedImportedTypeAliases(name, decls)
    }

    public func AddResolvedPackageMemberDecls(packageName: String, name: String, decls: ArrayList<Decl>): Unit {
        let packageMap = EnsureOwnedNamedMap(packageMembers, packageName)
        packageMerges.Add(packageName, packageMap, name, decls)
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
        let packageMap = EnsureOwnedNamedMap(cjoMembers, packageName)
        cjoMerges.Add(packageName, packageMap, name, decls)
    }

    public func AddResolvedUsedMacroDecls(fileIndex: UInt64, packageName: String, decls: ArrayList<Decl>): Unit {
        let fileMap = EnsureOwnedNamedMap(usedMacros, fileIndex)
        macroMerges.Add(fileIndex, fileMap, packageName, decls)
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

}

// Seeded lists may belong to another file, the import manager or an ASTContext.
// Detach only on the first new identity in a batch of writes to this name.
private class OverloadMerge {
    let seen: HashSet<Decl>
    var owned: Option<ArrayList<Decl>> = None
    var needsSort = false

    init(existing: ArrayList<Decl>) {
        seen = HashSet<Decl>(existing)
    }
}

internal class NamedDeclMerges<K> where K <: Hashable & Equatable<K> {
    private let pending = HashMap<K, HashMap<String, OverloadMerge>>()

    internal func Add(key: K, map: HashMap<String, ArrayList<Decl>>, name: String, decls: ArrayList<Decl>): Unit {
        // Most names arrive in a single sorted batch. Keep those off the pending list.
        if (!map.contains(name) && IsStrictlySortedByPos(decls)) {
            map[name] = ArrayList<Decl>(decls)
            return
        }
        if (decls.isEmpty()) { return }
        if (!pending.contains(key)) { pending[key] = HashMap<String, OverloadMerge>() }
        let names = pending[key]
        let existing = map.get(name) ?? ArrayList<Decl>()
        if (!names.contains(name)) { names[name] = OverloadMerge(existing) }
        let merge = names[name]
        for (decl in decls) {
            if (!merge.seen.add(decl)) { continue }
            if (merge.owned.isNone()) {
                let copy = ArrayList<Decl>(existing)
                merge.needsSort = !IsStrictlySortedByPos(existing)
                merge.owned = Some(copy)
                map[name] = copy
            }
            let values = merge.owned.getOrThrow()
            if (!values.isEmpty() && !CompNodeByPos(values[values.size - 1], decl)) {
                merge.needsSort = true
            }
            values.add(decl)
        }
    }

    // Publish sorted lists before readers or workers can borrow them. Subsequent
    // writes start a fresh copy-on-write batch, leaving the snapshot untouched.
    internal func Finish(): Unit {
        if (pending.isEmpty()) { return }
        for (names in pending.values()) {
            for (merge in names.values()) {
                if (!merge.needsSort) { continue }
                sort(merge.owned.getOrThrow(), by: { left: Decl, right: Decl =>
                    if (CompNodeByPos(left, right)) { Ordering.LT }
                    else if (CompNodeByPos(right, left)) { Ordering.GT }
                    else { Ordering.EQ }
                })
            }
        }
        pending.clear()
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

    private static func CompNodeByPos(left: Decl, right: Decl): Bool {
        let cmp = left.begin.CompareFileLineCol(right.begin)
        if (cmp != 0) { return cmp < 0 }
        return left.objectId < right.objectId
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
