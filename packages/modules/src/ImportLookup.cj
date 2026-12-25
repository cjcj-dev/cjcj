package cjcj::modules

import cjcj::ast.*
import cjcj::option.GlobalOptions
import cjcj::utils.{MAIN_INVOKE, ProfileRecorder}
import std.collection.*

extend ImportManager {
    private func CollectDeclsFromImportToMap(srcFullPackageName: String, importSpec: ImportSpec,
        targetMap: TreeMap<String, ArrayList<Decl>>): Unit {
        if (importSpec.IsImportMulti()) {
            return
        }
        let targetPackageName = GetPackageNameByImport(importSpec)
        if (targetPackageName.isEmpty()) {
            return
        }
        let packageDeclOpt = GetPackageDecl(targetPackageName)
        if (let None <- packageDeclOpt) {
            return
        }
        let relation = GetPackageRelation(srcFullPackageName, targetPackageName)
        let importLevel = GetAccessLevel(importSpec)
        if (!declsImportedByNodeMap.contains(srcFullPackageName)) {
            declsImportedByNodeMap[srcFullPackageName] = HashMap<Decl, ArrayList<ImportSpec>>()
        }
        let declImports = declsImportedByNodeMap.get(srcFullPackageName).getOrThrow()
        if (importSpec.IsImportAll()) {
            if (let Some(info) <- GetPackageInfo(targetPackageName)) {
                for ((name, decls) in info.declMap) {
                    var targetBucket: Option<ArrayList<Decl>> = None
                    var lookedUpBucket = false
                    for (decl in decls) {
                        if (IsVisibleImportedDecl(importLevel, relation, decl)) {
                            if (!lookedUpBucket) {
                                targetBucket = targetMap.get(name)
                                lookedUpBucket = true
                            }
                            if (let Some(bucket) <- targetBucket) {
                                AddDeclIfMissing(bucket, decl)
                            } else {
                                let fresh = ArrayList<Decl>(decls.size)
                                fresh.add(decl)
                                targetMap.add(name, fresh)
                                targetBucket = Some(fresh)
                            }
                            if (let Some(specs) <- declImports.get(decl)) {
                                specs.add(importSpec)
                            } else {
                                let specs = ArrayList<ImportSpec>(2)
                                specs.add(importSpec)
                                declImports[decl] = specs
                            }
                        }
                        let declName = decl.identifier.Val()
                        if (declName != name) {
                            if (let Some(aliases) <- declToTypeAlias.get(decl)) {
                                aliases.add(declName)
                            } else {
                                let aliases = HashSet<String>()
                                aliases.add(declName)
                                declToTypeAlias[decl] = aliases
                            }
                        }
                    }
                }
            }
            return
        }
        if (IsImportPackage(importSpec)) {
            let importedName = if (importSpec.IsImportAlias()) {
                importSpec.content.aliasName.Val()
            } else {
                let names = SplitQualifiedName(targetPackageName, splitDc: true)
                names[names.size - 1]
            }
            let packageDecl = packageDeclOpt.getOrThrow()
            PutImportedDecl(targetMap, importedName, packageDecl)
            if (let Some(specs) <- declImports.get(packageDecl)) {
                specs.add(importSpec)
            } else {
                let specs = ArrayList<ImportSpec>(2)
                specs.add(importSpec)
                declImports[packageDecl] = specs
            }
        } else {
            let importedName = if (importSpec.IsImportAlias()) {
                importSpec.content.aliasName.Val()
            } else {
                importSpec.content.identifier.Val()
            }
            for (decl in GetPackageMembersByName(targetPackageName, importSpec.content.identifier.Val())) {
                if (let Some(typeAliasDecl) <- (decl as TypeAliasDecl)) {
                    if (let Some(typeNode) <- typeAliasDecl.typeNode) {
                        if (let Some(originDecl) <- typeNode.GetTarget()) {
                            if (let Some(aliases) <- declToTypeAlias.get(originDecl)) {
                                aliases.add(importedName)
                            } else {
                                let aliases = HashSet<String>()
                                aliases.add(importedName)
                                declToTypeAlias[originDecl] = aliases
                            }
                        }
                    }
                } else {
                    let declName = decl.identifier.Val()
                    if (declName != importedName) {
                        if (let Some(aliases) <- declToTypeAlias.get(decl)) {
                            aliases.add(importedName)
                            aliases.add(declName)
                        } else {
                            let aliases = HashSet<String>()
                            aliases.add(importedName)
                            aliases.add(declName)
                            declToTypeAlias[decl] = aliases
                        }
                    }
                }
                if (IsVisibleImportedDecl(importLevel, relation, decl)) {
                    PutImportedDecl(targetMap, importedName, decl)
                    if (let Some(specs) <- declImports.get(decl)) {
                        specs.add(importSpec)
                    } else {
                        let specs = ArrayList<ImportSpec>(2)
                        specs.add(importSpec)
                        declImports[decl] = specs
                    }
                }
            }
            importSpec.content.isDecl = true
        }
    }

    func AddImportedDeclsForSourcePackage(pkg: Package): Unit {
        for (file in pkg.files) {
            AddImportedDeclsForFile(pkg, file)
        }
    }

    func AddImportedDeclsForFile(pkg: Package, file: File): Unit {
        for (importSpec in file.imports) {
            if (importSpec.IsImportMulti() || importSpec.hidesFromNameLookup) { continue }
            let declMap = if (importSpec.IsReExport()) { importedDeclsMap } else {
                GetFileImportedDeclMap(file.fileHash)
            }
            CollectDeclsFromImportToMap(pkg.fullPackageName, importSpec, declMap)
        }
    }

    func RemoveImportedPackageNames(imports: ArrayList<ImportSpec>): Unit {
        for (importSpec in imports) {
            importedPackageNameMap.remove(importSpec)
        }
    }

    func RemoveDeclsImportedByImports(fullPackageName: String, imports: ArrayList<ImportSpec>): Unit {
        if (imports.isEmpty()) {
            return
        }
        if (let Some(declImports) <- declsImportedByNodeMap.get(fullPackageName)) {
            let staleImports = HashSet<Node>()
            for (importSpec in imports) {
                staleImports.add(importSpec)
            }
            for (importSpecs in declImports.values()) {
                var idx: Int64 = importSpecs.size - 1
                while (idx >= 0) {
                    if (staleImports.contains(importSpecs[idx])) {
                        importSpecs.remove(at: idx)
                    }
                    idx--
                }
            }
        }
    }

    func AddPackageDeclMap(fullPackageName: String, importedPackage!: String = ""): Unit {
        let infoOpt = GetPackageInfo(fullPackageName)
        if (let None <- infoOpt) {
            return
        }
        if (visitedPkgs.contains(fullPackageName)) {
            return
        }
        let info = infoOpt.getOrThrow()
        visitedPkgs.add(fullPackageName)
        let relation = if (importedPackage.isEmpty()) {
            PackageRelation.CHILD
        } else {
            GetPackageRelation(importedPackage, fullPackageName)
        }
        for (file in info.pkg.files) {
            for (decl in file.decls) {
                if (decl.astKind == ASTKind.MACRO_EXPAND_DECL) {
                    continue
                }
                AddDeclToMap(decl, info.declMap)
            }
            for (decl2 in file.exportedInternalDecls) {
                if (decl2.TestAttr(Attribute.IMPLICIT_USED)) {
                    info.implicitDeclMap[decl2.identifier.Val()] = decl2
                }
            }
        }
        for (file2 in info.pkg.files) {
            for (importSpec in file2.imports) {
                if (importSpec.IsImportMulti()) {
                    continue
                }
                let pkgName = GetPackageNameByImport(importSpec)
                if (pkgName.isEmpty()) {
                    continue
                }
                AddPackageDeclMap(pkgName, importedPackage: fullPackageName)
                if (importSpec.IsReExport() && IsVisibleFromPackage(importSpec, relation)) {
                    AddImportsToMap(importSpec, pkgName, info.declMap)
                }
            }
        }
    }

    func RebuildSourcePackageDeclMap(fullPackageName: String): Unit {
        if (let Some(info) <- GetPackageInfo(fullPackageName)) {
            info.declMap.clear()
            info.implicitDeclMap.clear()
            visitedPkgs.remove(fullPackageName)
            AddPackageDeclMap(fullPackageName)
        }
    }

    private func AddImportsToMap(
        importSpec: ImportSpec,
        importedPackage: String,
        declMap: TreeMap<String, ArrayList<Decl>>
    ): Unit {
        if (let None <- GetPackageInfo(importedPackage)) {
            return
        }
        let importLevel = GetAccessLevel(importSpec)
        if (importSpec.IsImportAll()) {
            if (let Some(info) <- GetPackageInfo(importedPackage)) {
                for ((name, decls) in info.declMap) {
                    if (let Some(targetMap) <- declMap.get(name)) {
                        AddImportedDeclToMap(decls, targetMap, importLevel)
                    } else {
                        let targetMap = ArrayList<Decl>()
                        AddImportedDeclToMap(decls, targetMap, importLevel)
                        declMap.add(name, targetMap)
                    }
                }
            }
            return
        }
        let sourceName = importSpec.content.identifier.Val()
        let decls = GetPackageMembersByName(importedPackage, sourceName)
        if (decls.isEmpty()) {
            return
        }
        let targetName = if (importSpec.IsImportAlias()) {
            importSpec.content.aliasName.Val()
        } else {
            sourceName
        }
        if (!declMap.contains(targetName)) {
            declMap.add(targetName, ArrayList<Decl>())
        }
        if (let Some(targetMap) <- declMap.get(targetName)) {
            AddImportedDeclToMap(decls, targetMap, importLevel)
        }
    }

    private func GetFileImportedDeclMap(fileHash: UInt64): TreeMap<String, ArrayList<Decl>> {
        if (!fileImportedDeclsMap.contains(fileHash)) {
            fileImportedDeclsMap[fileHash] = TreeMap<String, ArrayList<Decl>>()
        }
        return fileImportedDeclsMap.get(fileHash).getOrThrow()
    }

    func ReplaceTypeAliasInNode(node: Node): Bool {
        let remaining = Box<Bool>(false)
        let walker = Walker(node, visitPre: { current: Node =>
            if (current.astKind == ASTKind.TYPE_ALIAS_DECL) {
                return VisitAction.WALK_CHILDREN
            }
            if (!Ty.IsTyCorrect(current.GetTy())) {
                return VisitAction.WALK_CHILDREN
            }
            let key = current.GetTy().getOrThrow()
            if (!key.HasAliasTy()) {
                return VisitAction.WALK_CHILDREN
            }
            if (let Some(cached) <- typeAliasCache.get(key.objectId)) {
                current.SetTy(cached)
            } else {
                current.SetTy(typeManager.SubstituteTypeAliasInTy(key))
                typeAliasCache[key.objectId] = current.GetTy().getOrThrow()
            }
            if (current.GetTy().getOrThrow().HasAliasTy()) { remaining.value = true }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        return !remaining.value
    }

    func SubstituteImportedTypeAliasTy(srcPackages: ArrayList<Package>, opts: GlobalOptions): Unit {
        try (recorder = ProfileRecorder("LoadPackageDeclsOnDemand", "SubstituteImportedTypeAliasTy")) {
            for (pkg in importedPackages) {
                SubstituteImportedTypeAliasTyInPackage(pkg, srcPackages, opts)
            }
            for (pkg2 in sourcePackagesForMembers) {
                SubstituteImportedTypeAliasTyInPackage(pkg2, srcPackages, opts)
            }
            typeAliasCache.clear()
        }
    }

    public func SubstituteImportedTypeAliasTyInPackage(
        pkg: Package,
        srcPackages: ArrayList<Package>,
        opts: GlobalOptions
    ): Unit {
        var isSrcPackage = false
        for (srcPackage in srcPackages) {
            if (srcPackage.fullPackageName == pkg.fullPackageName) {
                isSrcPackage = true
                break
            }
        }
        if (isSrcPackage && opts.commonPartCjos.isEmpty()) {
            return
        }
        if (!isSrcPackage && pkg.TestAttr(Attribute.IMPORTED)) {
            if (let Some(loader) <- indexedLoaders.get(pkg.fullPackageName)) {
                if (loader.CanSkipAliasSubstitution(pkg)) {
                    pkg.importedAliasesNormalized = true
                    return
                }
            }
        }
        var complete = !isSrcPackage
        for (file in pkg.files) {
            if (isSrcPackage && !file.TestAttr(Attribute.FROM_COMMON_PART)) {
                continue
            }
            complete = ReplaceTypeAliasInNode(file) && complete
        }
        pkg.importedAliasesNormalized = complete
    }

    func RebuildPackageMembers(fullPackageName: String): Unit {
        packageMembers.remove(fullPackageName)
        packageMembersVisited.remove(fullPackageName)
        BuildPackageMembers(fullPackageName)
    }

    private func BuildPackageMembers(fullPackageName: String, importedPackage!: String = ""): Unit {
        if (packageMembersVisited.contains(fullPackageName)) {
            return
        }
        packageMembersVisited.add(fullPackageName)
        let pkgOpt = GetPackageForMemberBuild(fullPackageName)
        if (let None <- pkgOpt) {
            return
        }
        let pkg = pkgOpt.getOrThrow()
        if (!packageMembers.contains(fullPackageName)) {
            packageMembers[fullPackageName] = TreeMap<String, ArrayList<Decl>>()
        }
        let members = packageMembers.get(fullPackageName).getOrThrow()
        for (file in pkg.files) {
            for (decl in file.decls) {
                if (!decl.TestAttr(Attribute.MACRO_EXPANDED_NODE)) {
                    PutImportedDecl(members, decl.identifier.Val(), decl)
                }
            }
        }
        let relation = if (importedPackage.isEmpty()) {
            GetPackageRelation(fullPackageName, fullPackageName)
        } else {
            GetPackageRelation(importedPackage, fullPackageName)
        }
        for (file in pkg.files) {
            for (importSpec in file.imports) {
                if (importSpec.IsImportMulti()) {
                    continue
                }
                let importedName = importSpec.content.GetImportedPackageNameWithIsDecl()
                if (importedName.isEmpty()) {
                    continue
                }
                BuildPackageMembers(importedName, importedPackage: fullPackageName)
                if (importSpec.IsReExport() && IsVisibleFromPackage(importSpec, relation)) {
                    AddReExportedMembers(importSpec, importedName, members)
                }
            }
        }
    }

    private func GetPackageForMemberBuild(fullPackageName: String): Option<Package> {
        if (let Some(pkg) <- GetPackage(fullPackageName)) {
            return Some(pkg)
        }
        for (pkg in sourcePackagesForMembers) {
            if (pkg.fullPackageName == fullPackageName) {
                return Some(pkg)
            }
        }
        return None
    }

    private func AddReExportedMembers(
        importSpec: ImportSpec,
        importedPackage: String,
        targetMembers: TreeMap<String, ArrayList<Decl>>
    ): Unit {
        if (let None <- packageMembers.get(importedPackage)) {
            return
        }
        let importedMembers = packageMembers.get(importedPackage).getOrThrow()
        if (importSpec.IsImportAll()) {
            for ((name, decls) in importedMembers) {
                AddImportedDeclsWithAccess(decls, targetMembers, name, GetAccessLevel(importSpec))
            }
            return
        }
        let sourceName = importSpec.content.identifier.Val()
        if (let Some(decls) <- importedMembers.get(sourceName)) {
            let targetName = if (importSpec.IsImportAlias()) {
                importSpec.content.aliasName.Val()
            } else {
                sourceName
            }
            AddImportedDeclsWithAccess(decls, targetMembers, targetName, GetAccessLevel(importSpec))
        }
    }

    private func AddImportedDeclsWithAccess(
        decls: ArrayList<Decl>,
        targetMembers: TreeMap<String, ArrayList<Decl>>,
        targetName: String,
        importLevel: AccessLevel
    ): Unit {
        for (decl in decls) {
            if (IsCompatibleImportAccessLevel(importLevel, GetAccessLevel(decl))) {
                PutImportedDecl(targetMembers, targetName, decl)
            }
        }
    }

    private func AddImportedDeclToMap(
        decls: ArrayList<Decl>,
        targetSet: ArrayList<Decl>,
        importLevel: AccessLevel
    ): Unit {
        for (decl in decls) {
            if (IsCompatibleImportAccessLevel(importLevel, GetAccessLevel(decl))) {
                AddDeclIfMissing(targetSet, decl)
            }
        }
    }

    func AddImportedPackageIfMissing(pkg: Package): Unit {
        let info = CjoPackageInfo(pkg)
        packageNameMap.add(pkg.fullPackageName, info)
        packageDecls[pkg.fullPackageName] = info.pkgDecl
        for (existing in importedPackages) {
            if (existing.fullPackageName == pkg.fullPackageName) {
                return
            }
        }
        importedPackages.add(pkg)
    }

    func AddImplicitImports(pkg: Package, opts: GlobalOptions): Unit {
        for (file in pkg.files) {
            if (opts.implicitPrelude || (opts.freestanding && pkg.fullPackageName != "std.core")) {
                AddImplicitImportAll(file, "std.core")
            }
            if (opts.enableCompileTest) {
                AddImplicitImportAll(file, "std.unittest")
                AddImplicitImportAll(file, "std.unittest.testmacro")
            }
            if (opts.compileTestsOnly && IsTestPackage(pkg.fullPackageName)) {
                AddImplicitImportAll(file, GetMainPartPkgNameForTestPkg(pkg.fullPackageName))
            }
        }
    }

    private func AddImplicitImportAll(file: File, fullPackageName: String): Unit {
        for (importSpec in file.imports) {
            if (importSpec.TestAttr(Attribute.IMPLICIT_ADD) && importSpec.IsImportAll() &&
                importSpec.content.GetPrefixPath() == fullPackageName) {
                return
            }
        }
        let importSpec = CreateImportSpec(fullPackageName, "*", "")
        importSpec.curFile = Some(file)
        importSpec.content.curFile = Some(file)
        file.imports.add(importSpec)
    }

    func AddImportedPackageName(importSpec: ImportSpec, packageName: String): Unit {
        let possibleName = importSpec.content.GetImportedPackageName()
        importedPackageNameMap[importSpec] =
            (packageName, packageName == possibleName && importSpec.content.kind != ImportKind.IMPORT_ALL)
    }
}

private func IsVisibleImportedDecl(importLevel: AccessLevel, relation: PackageRelation, decl: Decl): Bool {
    return IsCompatibleImportAccessLevel(importLevel, GetAccessLevel(decl)) && IsVisibleFromPackage(decl, relation)
}

func IsVisibleFromPackage(node: Node, relation: PackageRelation): Bool {
    return node.TestAttr(Attribute.PUBLIC) || relation == PackageRelation.SAME_PACKAGE ||
        (node.TestAttr(Attribute.PROTECTED) && relation != PackageRelation.NONE) ||
        (node.TestAttr(Attribute.INTERNAL) &&
            (relation == PackageRelation.CHILD || relation == PackageRelation.SAME_PACKAGE))
}

private func IsCompatibleImportAccessLevel(srcLevel: AccessLevel, refLevel: AccessLevel): Bool {
    return ImportAccessLevelIndex(srcLevel) <= ImportAccessLevelIndex(refLevel)
}

func ImportAccessLevelIndex(level: AccessLevel): Int64 {
    return match (level) {
        case AccessLevel.PRIVATE => 0
        case AccessLevel.INTERNAL => 1
        case AccessLevel.PROTECTED => 2
        case AccessLevel.PUBLIC => 3
    }
}

func AddDeclToMap(decl: Decl, declMap: TreeMap<String, ArrayList<Decl>>): Unit {
    if (decl.astKind == ASTKind.EXTEND_DECL) {
        return
    }
    if (let Some(vpd) <- (decl as VarWithPatternDecl)) {
        if (let Some(pattern) <- vpd.irrefutablePattern) {
            let walker = Walker(pattern, visitPre: { node: Node =>
                if (let Some(varDecl) <- (node as VarDecl)) {
                    PutImportedDecl(declMap, varDecl.identifier.Val(), varDecl)
                }
                VisitAction.WALK_CHILDREN
            })
            let _ = walker.Walk()
        }
        return
    }
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (!funcDecl.TestAttr(Attribute.MAIN_ENTRY) && funcDecl.identifier.Val() != MAIN_INVOKE) {
            PutImportedDecl(declMap, decl.identifier.Val(), decl)
        }
        return
    }
    PutImportedDecl(declMap, decl.identifier.Val(), decl)
}

func PutImportedDecl(map: TreeMap<String, ArrayList<Decl>>, name: String, decl: Decl): Unit {
    if (let Some(values) <- map.get(name)) {
        AddDeclIfMissing(values, decl)
    } else {
        let values = ArrayList<Decl>(1)
        values.add(decl)
        map.add(name, values)
    }
}

func AddDeclIfMissing(values: ArrayList<Decl>, decl: Decl): Unit {
    let n = values.size
    if (n == 0) {
        values.add(decl)
        return
    }
    let targetId = decl.objectId
    let last = values[n - 1]
    if (last.objectId == targetId) {
        return
    }
    if (CompNodeByPos(last, decl)) {
        values.add(decl)
        return
    }
    var lo: Int64 = 0
    var hi: Int64 = n - 2
    while (lo <= hi) {
        let mid = (lo + hi) >> 1
        let cur = values[mid]
        if (cur.objectId == targetId) {
            return
        }
        if (CompNodeByPos(cur, decl)) {
            lo = mid + 1
        } else {
            hi = mid - 1
        }
    }
    values.add(decl, at: lo)
}

func CompareDeclByPos(left: Decl, right: Decl): Ordering {
    let cmp = left.begin.CompareFileLineCol(right.begin)
    if (cmp < 0) { return Ordering.LT }
    if (cmp > 0) { return Ordering.GT }
    if (left.objectId < right.objectId) { return Ordering.LT }
    if (left.objectId > right.objectId) { return Ordering.GT }
    return Ordering.EQ
}

private func CompNodeByPos(left: Decl, right: Decl): Bool {
    let cmp = left.begin.CompareFileLineCol(right.begin)
    if (cmp != 0) { return cmp < 0 }
    return left.objectId < right.objectId
}
