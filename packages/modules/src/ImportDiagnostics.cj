package cjcj::modules

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::utils.DEFAULT_PACKAGE_NAME
import cjcj::basic.Range as BasicRange
import std.collection.*
import std.sort.*

private func IsAllFuncDecl(results: ArrayList<Decl>): Bool {
    for (decl in results) {
        if (decl.astKind != ASTKind.FUNC_DECL && decl.astKind != ASTKind.MACRO_DECL) {
            return false
        }
    }
    return true
}

private func WarnUselessImport(diag: CjoDiagnostics, importRange: BasicRange, decl: Decl): Unit {
    let name = decl.identifier.Val()
    let builder = diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
        DiagKindRefactor.package_shadowed_import, importRange, arguments: [name])
    builder.AddNote(MakeRange(decl.identifier.Begin(), name), "'" + name + "' is declared here")
    builder.Emit()
}

private func WarnConflictImport(diag: CjoDiagnostics, name: String, current: BasicRange, previous: BasicRange): Unit {
    let builder = diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
        DiagKindRefactor.package_conflict_import, current, arguments: [name])
    builder.AddNote(previous, "The previous was imported here")
    builder.Emit()
}

private func WarnRepeatedFeatureName(
    diag: CjoDiagnostics,
    name: String,
    current: BasicRange,
    previous: BasicRange
): Unit {
    let builder = diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
        DiagKindRefactor.feature_already_seen_name, current)
    builder.AddNote(previous, "feature '" + name + "' previously used here")
    builder.Emit()
}

private func DiagForNullPackageFeature(
    diag: CjoDiagnostics,
    current: BasicRange,
    refFeature: FeaturesDirective
): Unit {
    let builder = diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
        DiagKindRefactor.feature_null_declaration, current)
    let refFeaturesSet = refFeature.featuresSet.getOrThrow()
    builder.AddNote(
        MakeRange(refFeaturesSet.begin, refFeaturesSet.end),
        "perhaps you meant these features"
    )
    builder.Emit()
}

private func DiagForDifferentPackageFeatureConsistency(
    diag: CjoDiagnostics,
    feature: FeaturesDirective,
    refFeature: FeaturesDirective,
    hasAnno: Bool
): Unit {
    if (feature.annotations.isEmpty() && hasAnno) {
        diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
            DiagKindRefactor.parse_fail_expected_annotation,
            MakeRange(feature.featuresPos, "features"),
            arguments: ["@NonProduct"]
        ).Emit()
    } else {
        let featuresSet = feature.featuresSet.getOrThrow()
        let builder = diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
            DiagKindRefactor.feature_different_consistency,
            MakeRange(featuresSet.begin, featuresSet.end)
        )
        let refFeaturesSet = refFeature.featuresSet.getOrThrow()
        builder.AddNote(
            MakeRange(refFeaturesSet.begin, refFeaturesSet.end),
            "perhaps you meant these features"
        )
        builder.Emit()
    }
}

private func IsSamePosition(pos1: Position, pos2: Position): Bool {
    return pos1 == pos2 && pos1.fileID == pos2.fileID
}

private func DiagForDifferentPackageNames(
    diag: CjoDiagnostics,
    packageNamePosMap: ArrayList<(String, String, Position, Bool)>
): Unit {
    var diagPosition = Position()
    var diagPackageName = ""
    for (item in packageNamePosMap) {
        if (item[3]) {
            diagPosition = item[2]
            diagPackageName = item[0]
            break
        }
    }
    let builder = diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
        DiagKindRefactor.package_multiple_package_declarations, MakeRange(diagPosition, diagPackageName))
    var counter: UInt8 = 0u8
    for (item in packageNamePosMap) {
        if (counter >= 2u8) {
            break
        }
        if (IsSamePosition(diagPosition, item[2])) {
            continue
        }
        if (item[3]) {
            builder.AddNote(MakeRange(item[2], item[0]),
                "another different package declaration '" + item[1] + " package " + item[0] + "'")
        } else {
            builder.AddNote(MakeRange(item[2], ""),
                "another different package declaration 'public package " + DEFAULT_PACKAGE_NAME + "'")
        }
        counter++
    }
    builder.Emit()
}

private func DiagRootPackageModifier(diag: CjoDiagnostics, packageSpec: PackageSpec): Unit {
    let packageRange = MakeRange(packageSpec.packageName.Begin(), packageSpec.packageName.Val())
    let builder = DiagnoseRefactor(diag.AsBasicDiagnosticEngine(),
        DiagKindRefactor.package_root_package_should_be_public, packageSpec, packageRange)
    let packageMsg = "package " + packageSpec.packageName.Val()
    builder.AddNote("default modifier of 'package' is 'public', you can use '" + packageMsg + "' instead")
    builder.Emit()
}

private func IsRootPackage(packageSpec: PackageSpec): Bool {
    if (packageSpec.hasDoubleColon && packageSpec.prefixPaths.size == 1) {
        return true
    }
    return packageSpec.prefixPaths.isEmpty()
}

extend ImportManager {
    private func ValidateFileFeatureSpec(
        pkg: Package,
        refMap: HashMap<String, Bool>
    ): (File, Bool) {
        var refSize: Int64 = 0
        let rangeMap = HashMap<String, BasicRange>()
        var refFile: Option<File> = None
        var anno = false
        for (file in pkg.files) {
            if (let Some(featureDirective) <- file.feature) {
                let featuresSet = featureDirective.featuresSet.getOrThrow()
                for (feature in featuresSet.content) {
                    let featureName = feature.ToString()
                    let current = MakeRange(feature.begin, feature.end)
                    if (let Some(previous) <- rangeMap.get(featureName)) {
                        WarnRepeatedFeatureName(diag, featureName, current, previous)
                    } else {
                        rangeMap[featureName] = current
                    }
                }
                if (!featureDirective.annotations.isEmpty()) {
                    anno = true
                }
                if ((let None <- refFile) || refSize < rangeMap.size) {
                    refSize = rangeMap.size
                    refFile = Some(file)
                }
                rangeMap.clear()
            }
        }
        let referenceFile = refFile.getOrThrow()
        let featureDirective = referenceFile.feature.getOrThrow()
        let featuresSet = featureDirective.featuresSet.getOrThrow()
        for (feature in featuresSet.content) {
            refMap[feature.ToString()] = false
        }
        return (referenceFile, anno)
    }

    private func CollectInvalidFeatureFiles(
        pkg: Package,
        invalidFeatures: ArrayList<File>,
        refMap: HashMap<String, Bool>,
        hasAnno: Bool
    ): Unit {
        for (file in pkg.files) {
            if ((let None <- file.feature) || (hasAnno && file.feature.getOrThrow().annotations.isEmpty())) {
                invalidFeatures.add(file)
                continue
            }
            let featureDirective = file.feature.getOrThrow()
            var hasInvalidName = false
            let featuresSet = featureDirective.featuresSet.getOrThrow()
            for (feature in featuresSet.content) {
                let featureName = feature.ToString()
                if (refMap.contains(featureName)) {
                    refMap[featureName] = true
                } else {
                    hasInvalidName = true
                    invalidFeatures.add(file)
                    break
                }
            }
            if (!hasInvalidName) {
                for (featureName in refMap.keys()) {
                    if (!refMap.get(featureName).getOrThrow()) {
                        invalidFeatures.add(file)
                        break
                    }
                }
            }
            for (featureName in refMap.keys()) {
                refMap[featureName] = false
            }
        }
    }

    func CheckPackageFeatureSpec(pkg: Package): Unit {
        let refMap = HashMap<String, Bool>()
        let invalidFeatures = ArrayList<File>()
        let (refFile, hasAnno) = ValidateFileFeatureSpec(pkg, refMap)
        CollectInvalidFeatureFiles(pkg, invalidFeatures, refMap, hasAnno)
        if (!invalidFeatures.isEmpty()) {
            let refFeature = refFile.feature.getOrThrow()
            var counter: UInt8 = 0
            for (file in invalidFeatures) {
                if (counter > 1) {
                    return
                }
                if (let None <- file.feature) {
                    DiagForNullPackageFeature(diag, MakeRange(file.begin, file.end), refFeature)
                } else {
                    DiagForDifferentPackageFeatureConsistency(
                        diag,
                        file.feature.getOrThrow(),
                        refFeature,
                        hasAnno
                    )
                }
                counter++
            }
        }
    }

    func CheckPackageSpecsIdentical(pkg: Package): Unit {
        let packageNamePosMap = ArrayList<(String, String, Position, Bool)>()
        for (file in pkg.files) {
            if (file.packageSpec.isNone() || file.begin == file.end) {
                var exists = false
                for (item in packageNamePosMap) {
                    if (item[0] == DEFAULT_PACKAGE_NAME && item[1] == "public") {
                        exists = true
                        break
                    }
                }
                if (!exists) {
                    packageNamePosMap.add((DEFAULT_PACKAGE_NAME, "public", file.begin, false))
                }
            } else if (let Some(packageSpec) <- file.packageSpec) {
                if (IsRootPackage(packageSpec) && !packageSpec.TestAttr(Attribute.PUBLIC)) {
                    DiagRootPackageModifier(diag, packageSpec)
                }
                let fullPackageName = packageSpec.GetPackageName()
                let accessLevel = GetAccessLevelStr(packageSpec)
                var exists = false
                for (item in packageNamePosMap) {
                    if (item[0] == fullPackageName && item[1] == accessLevel) {
                        exists = true
                        break
                    }
                }
                if (!exists) {
                    let position = if (packageSpec.prefixPaths.isEmpty()) {
                        packageSpec.packageName.Begin()
                    } else {
                        packageSpec.prefixPoses[0]
                    }
                    packageNamePosMap.add((fullPackageName, accessLevel, position, true))
                }
            }
        }
        sort(packageNamePosMap, by: { left: (String, String, Position, Bool),
            right: (String, String, Position, Bool) =>
            if (left[0] < right[0]) {
                Ordering.LT
            } else if (left[0] > right[0]) {
                Ordering.GT
            } else if (left[1] < right[1]) {
                Ordering.LT
            } else if (left[1] > right[1]) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        }, stable: true)
        if (packageNamePosMap.size > 1) {
            DiagForDifferentPackageNames(diag, packageNamePosMap)
        }
    }

    private func GetPackageForImportCheck(name: String, sourcePackages: ArrayList<Package>): Option<Package> {
        if (let Some(pkg) <- GetPackage(name)) {
            return Some(pkg)
        }
        for (pkg in sourcePackages) {
            if (pkg.fullPackageName == name) {
                return Some(pkg)
            }
        }
        return None
    }

    func CheckImports(sourcePackages: ArrayList<Package>): Unit {
        for (pkg in sourcePackages) {
            for (file in pkg.files) {
                for (importSpec in file.imports) {
                    if (importSpec.IsImportMulti()) {
                        continue
                    }
                    let fullPackageName = GetPackageNameByImport(importSpec)
                    if (fullPackageName.isEmpty()) {
                        continue
                    }
                    let packageOpt = GetPackageForImportCheck(fullPackageName, sourcePackages)
                    if (let None <- packageOpt) {
                        continue
                    }
                    let packageValue = packageOpt.getOrThrow()
                    let packageRange = GetPackageNameRange(importSpec)
                    if (fullPackageName != packageValue.fullPackageName) {
                        diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                            DiagKindRefactor.package_import_inconsistent,
                            packageRange,
                            arguments: [packageValue.fullPackageName, fullPackageName]).Emit()
                        continue
                    } else if (fullPackageName == pkg.fullPackageName) {
                        diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                            DiagKindRefactor.package_import_itself_illegal,
                            packageRange,
                            arguments: [fullPackageName]).Emit()
                        continue
                    }
                    if (importSpec.TestAttr(Attribute.IMPLICIT_ADD)) {
                        continue
                    }
                    let relation = GetPackageRelation(pkg.fullPackageName, fullPackageName)
                    if ((ImportAccessLevelIndex(packageValue.accessible) ==
                            ImportAccessLevelIndex(AccessLevel.PROTECTED) &&
                            relation == PackageRelation.NONE) ||
                        (ImportAccessLevelIndex(packageValue.accessible) ==
                            ImportAccessLevelIndex(AccessLevel.INTERNAL) &&
                            relation != PackageRelation.CHILD &&
                            !IsSuperPackage(pkg.fullPackageName, fullPackageName))) {
                        diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                            DiagKindRefactor.package_accessibility,
                            packageRange,
                            arguments: [fullPackageName, GetAccessLevelStr(packageValue), RelationToString(relation),
                                pkg.fullPackageName]).Emit()
                    } else if (importSpec.IsReExport() && !pkg.isMacroPackage && packageValue.isMacroPackage) {
                        diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                            DiagKindRefactor.package_cannot_export_macro_package,
                            packageRange).Emit()
                        continue
                    } else if (importSpec.IsImportAll()) {
                        continue
                    } else if (IsImportPackage(importSpec)) {
                        if (importSpec.IsReExport()) {
                            diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                                DiagKindRefactor.package_re_export_package_name,
                                packageRange,
                                arguments: [fullPackageName, GetAccessLevelStr(importSpec)]).Emit()
                        }
                        continue
                    } else if (!HasVisibleImportedDecl(pkg.fullPackageName, packageValue, importSpec.content.identifier.Val())) {
                        let im = importSpec.content
                        let nameRange = GetImportNameRange(importSpec)
                        diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                            DiagKindRefactor.package_decl_not_find_in_package,
                            nameRange,
                            arguments: [im.identifier.Val(), fullPackageName]).Emit()
                    }
                }
            }
            CheckRedefinition(pkg)
        }
    }

    private func CheckRedefinition(pkg: Package): Unit {
        let pkgImportNamePos = HashMap<String, BasicRange>()
        let fileImportNamePos = HashMap<File, HashMap<String, BasicRange>>()
        for (file in pkg.files) {
            for (importSpec in file.imports) {
                if (importSpec.IsImportMulti() || importSpec.IsImportAll() || importSpec.isCompilerInjectedImport) {
                    continue
                }
                let im = importSpec.content
                let name = if (importSpec.IsImportSingle()) { im.identifier.Val() } else { im.aliasName.Val() }
                let decls = GetImportedDeclsByName(file, name)
                if (decls.isEmpty()) {
                    continue
                }
                let range = if (importSpec.IsImportSingle()) {
                    MakeRange(im.identifier.Begin(), im.identifier.Val())
                } else {
                    MakeRange(im.aliasName.Begin(), im.aliasName.Val())
                }
                let posMap = if (importSpec.IsReExport()) {
                    pkgImportNamePos
                } else {
                    if (!fileImportNamePos.contains(file)) {
                        fileImportNamePos[file] = HashMap<String, BasicRange>()
                    }
                    fileImportNamePos.get(file).getOrThrow()
                }
                var success = !posMap.contains(name)
                var previous = posMap.get(name)
                if (success) {
                    posMap[name] = range
                }
                if (importSpec.IsReExport() && success) {
                    if (!fileImportNamePos.contains(file)) {
                        fileImportNamePos[file] = HashMap<String, BasicRange>()
                    }
                    let filePosMap = fileImportNamePos.get(file).getOrThrow()
                    success = !filePosMap.contains(name)
                    previous = filePosMap.get(name)
                    if (success) {
                        filePosMap[name] = range
                    }
                }
                let sourceDecls = ArrayList<Decl>()
                for (decl in GetPackageMembersByName(pkg.fullPackageName, name)) {
                    if (let Some(declFile) <- decl.curFile) {
                        if (let Some(declPackage) <- declFile.curPackage) {
                            if (declPackage == pkg) {
                                sourceDecls.add(decl)
                            }
                        }
                    }
                }
                if (!IsAllFuncDecl(sourceDecls)) {
                    WarnUselessImport(diag, range, sourceDecls[0])
                } else if (!success) {
                    WarnConflictImport(diag, name, range, previous.getOrThrow())
                }
            }
        }
    }

    func IsPackageImportForCheck(
        importSpec: ImportSpec,
        targetPackageName: String,
        sourcePackages: ArrayList<Package>
    ): Bool {
        if (importSpec.IsImportAll() || importSpec.content.isDecl) {
            return false
        }
        for (pkg in importedPackages) {
            if (pkg.fullPackageName == targetPackageName) {
                return true
            }
        }
        for (pkg in sourcePackages) {
            if (pkg.fullPackageName == targetPackageName) {
                return true
            }
        }
        return false
    }

    private func HasVisibleImportedDecl(srcFullPackageName: String, pkg: Package, name: String): Bool {
        let relation = GetPackageRelation(srcFullPackageName, pkg.fullPackageName)
        for (decl in GetPackageMembersByName(pkg.fullPackageName, name, srcFullPackageName)) {
            if (IsVisibleFromPackage(decl, relation)) {
                return true
            }
        }
        return false
    }
}
