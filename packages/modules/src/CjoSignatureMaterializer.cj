package cjcj::modules

import cjcj::ast.*
import cjcj::basic.{CANGJIE_VERSION, DiagCategory, DiagKindRefactor}
import cjcj::option.{GlobalOptions, OptimizationLevel}
import cjcj::utils.{EraseIf, JoinStrings, CJC_ASSERT, FileUtil}
import std.collection.*
import std.sort.*

public open class CjoSignatureMaterializer {
    var cjoPath: String = ""
    let packageName: String
    var pkg: Package
    var filesByIndex: HashMap<UInt32, File>
    var allFileIds: Array<UInt64> = Array<UInt64>()
    var idToFileMap: HashMap<UInt64, File>
    let importedPackages: ArrayList<Package>
    let packageDecls: HashMap<String, PackageDecl>
    let exportIdDeclMaps: HashMap<String, HashMap<String, Decl>>
    var findPeer: (String) -> Option<CjoSignatureMaterializer> = { _ => None }
    var trackPeerType: ((Array<Option<Ty>>, Int64)) -> Unit = { _ => () }
    let diag: CjoDiagnostics
    var flat: Option<CjoFlatBuffer> = None
    var flatAllDecls: Int64 = -1
    var flatAllTypes: Int64 = -1
    var flatAllExprs: Int64 = -1
    var flatImports: Int64 = -1
    var legacyDefaultBodies = false
    var flatImportNames: Array<Option<String>> = Array<Option<String>>()
    var flatImportExportMaps: Array<Option<HashMap<String, Decl>>> = Array<Option<HashMap<String, Decl>>>()
    var flatImportExportMapsEpoch: Int64 = -1
    var data: Option<Array<UInt8>> = None
    var typeCache: Array<Option<Ty>> = []
    var loadingNonGenericTypeEpoch: HashMap<UInt32, UInt64> = HashMap<UInt32, UInt64>()
    var genericTypeCacheEpoch: UInt64 = 0u64
    let typeManager: CjoTypeManager
    var packageIndex: Option<CjoPackageIndex> = None
    // Worker-side verify/index result for the buffer being loaded; consumed at most once.
    var prebuiltArtifacts: Option<PrebuiltCjoArtifacts> = None
    var decodedHeaders = Array<Option<DecodedDeclHeader>>()

    func DecodeHeaders(): Unit {
        let index = packageIndex ?? return
        let reader = flat ?? return
        let rows = Array<Option<DecodedDeclHeader>>(index.state.size, repeat: None)
        for (i in 0..rows.size) {
            try {
                rows[i] = DecodedDeclHeader(this, reader, Int64(index.Row(UInt32(i)).tableOffset))
            } catch (_: Exception) {
                // The ordered reader diagnoses invalid fields only if requested.
                return
            }
        }
        decodedHeaders = rows
    }

    let pendingDecls = ArrayList<UInt32>()
    let pendingExprs = ArrayList<UInt32>()
    let pendingBodyBackfills = ArrayList<(UInt32, FuncDecl, Bool, Int64)>(0)
    let pendingTypes = ArrayList<(Array<Option<Ty>>, Int64)>()
    let pendingCacheExports = ArrayList<String>()
    let pendingAnnotationBases = ArrayList<RefExpr>()
    let pendingDummies = ArrayList<Expr>()
    let publishedWire = HashMap<Decl, UInt32>()
    var nextDeclRef: Int64 = 0
    var nextExprRef: Int64 = 0
    var selective = false
    var decodeFailed = false
    let flatGenericParamDecls: HashMap<UInt32, GenericParamDecl> = HashMap<UInt32, GenericParamDecl>()
    let allLoadedDecls: HashMap<UInt32, Decl> = HashMap<UInt32, Decl>()
    // A cached signature may later be reached as part of a required legacy body.
    let skippedFuncBodies = HashMap<FuncDecl, (UInt32, Int64)>(0)
    let allLoadedExprs: HashMap<UInt32, Expr> = HashMap<UInt32, Expr>()
    let allDummyExprs: HashSet<Node> = HashSet<Node>()
    let importNonGenericSrcFuncDecls: ArrayList<Decl> = ArrayList<Decl>()
    let importSrcCode: Bool
    let deserializingCommon: Bool
    let canInline: Bool
    let canLoadFrozen: Bool
    var loadingExprBodyDepth: Int64 = 0
    var ownerForcedBodyImport: Bool = false
    var inParamDesugarLoad: Bool = false
    var inCPointerExtend: Bool = false
    var isLoadCache: Bool
    var isChirNow: Bool = false
    let recordDecodeJobs: Int64
    // Local composite types load their components through this loader. Resolved external
    // annotation constructors are tracked when their types are attached to the local AST.
    var mayContainAliases: Bool = false

    public func GetPackageIndex(): Option<CjoPackageIndex> { return packageIndex }

    // Keep a live view of the map as imports are added, including frontend loader subclasses.
    public func SetPeerLoaders<T>(loaders: HashMap<String, T>): Unit where T <: CjoSignatureMaterializer {
        findPeer = { name =>
            if (let Some(peer) <- loaders.get(name)) { Some<CjoSignatureMaterializer>(peer) } else { None }
        }
        trackPeerType = { slot =>
            for ((_, peer) in loaders where !peer.pendingDecls.isEmpty()) { peer.pendingTypes.add(slot) }
        }
    }

    func CanSkipAliasSubstitution(packageToNormalize: Package): Bool {
        return refEq(pkg, packageToNormalize) && !mayContainAliases
    }

    public init(packageName: String, pkg: Package, filesByIndex: HashMap<UInt32, File>,
        idToFileMap: HashMap<UInt64, File>, importedPackages: ArrayList<Package>,
        packageDecls: HashMap<String, PackageDecl>, exportIdDeclMaps: HashMap<String, HashMap<String, Decl>>,
        diag: CjoDiagnostics, typeManager: CjoTypeManager,
        importSrcCode!: Bool = true, deserializingCommon!: Bool = false, canInline!: Bool = false,
        canLoadFrozen!: Bool = true, isLoadCache!: Bool = false, data!: Option<Array<UInt8>> = None,
        recordDecodeJobs!: Int64 = 1) {
        this.packageName = packageName
        this.pkg = pkg
        this.filesByIndex = filesByIndex
        this.idToFileMap = idToFileMap
        this.importedPackages = importedPackages
        this.packageDecls = packageDecls
        this.exportIdDeclMaps = exportIdDeclMaps
        this.diag = diag
        this.typeManager = typeManager
        this.importSrcCode = importSrcCode
        this.deserializingCommon = deserializingCommon
        this.canInline = canInline
        this.canLoadFrozen = canLoadFrozen
        this.isLoadCache = isLoadCache
        this.data = if (let Some(bytes) <- data) { Some(bytes.clone()) } else { None }
        this.recordDecodeJobs = recordDecodeJobs
        if (!this.exportIdDeclMaps.contains(packageName)) {
            this.exportIdDeclMaps[packageName] = HashMap<String, Decl>()
        }
    }
}

extend CjoSignatureMaterializer {
    func SetOwnedData(bytes: Array<UInt8>): Unit {
        data = Some(bytes)
    }

    public func Materialize(data: Array<UInt8>): Unit {
        if (!LoadPackageDependencies(data)) { return }
        LoadPackageDecls()
        LoadRefs()
    }

    public func LoadPackageDependencies(newData: Array<UInt8>): Bool {
        return LoadOwnedPackageDependencies(newData.clone())
    }

    // ImportManager hands off a freshly read buffer with no external writer.
    func LoadOwnedPackageDependencies(newData: Array<UInt8>): Bool {
        return LoadOwnedPackageDependencies(newData, None)
    }

    // A prefetch worker may already have verified the buffer and built its decl index.
    // Only matching, successful results are adopted; anything else reruns the serial path,
    // so diagnostics and the resulting index are identical for every job count.
    func LoadOwnedPackageDependencies(newData: Array<UInt8>, prebuilt: Option<PrebuiltCjoArtifacts>): Bool {
        prebuiltArtifacts = prebuilt
        try {
            return LoadOwnedPackageDependenciesImpl(newData)
        } finally {
            prebuiltArtifacts = None
        }
    }

    private func PrebuiltVerified(size: Int64): Bool {
        if (let Some(prebuilt) <- prebuiltArtifacts) {
            return prebuilt.verified && prebuilt.dataSize == size
        }
        return false
    }

    private func TakePrebuiltIndex(reader: CjoFlatBuffer): Option<CjoPackageIndex> {
        let prebuilt = prebuiltArtifacts ?? return None
        prebuiltArtifacts = None
        if (!prebuilt.verified || prebuilt.dataSize != reader.data.size || prebuilt.vector != flatAllDecls ||
            prebuilt.source != importSrcCode || prebuilt.macroPkg != pkg.isMacroPackage ||
            prebuilt.packageName != packageName) {
            return None
        }
        return prebuilt.index
    }

    private func LoadOwnedPackageDependenciesImpl(newData: Array<UInt8>): Bool {
        let reader = CjoFlatBuffer(newData)
        if (!PrebuiltVerified(newData.size) && !VerifyForData(reader, "ast")) { return false }
        if (!CheckCjoVersion(reader)) { return false }
        data = Some(newData)
        let (newFilesByIndex, newIdToFileMap) = MaterializeCjoFiles(reader, pkg)
        filesByIndex = newFilesByIndex
        idToFileMap = newIdToFileMap
        PreLoadImportedPackageNode(reader)
        return BuildDeclIndex() && flatAllTypes >= 0 && flatAllDecls >= 0
    }

    public func LoadPackageDecls(): Unit {
        if (let Some(index) <- packageIndex) { ReserveDecls(index.EnumerateTopLevel()) }
    }

    public func LoadRefs(): Unit {
        if (!isLoadCache) {
            CompletePendingDecls()
            return
        }
        for ((index, decl) in allLoadedDecls) {
            let declObj = GetFormatDeclByIndex(index)
            LoadDeclRefs(declObj, decl)
            LoadDeclDependencies(declObj, decl)
        }
        for ((index, expr) in allLoadedExprs) {
            LoadExprRefs(GetFormatExprByIndex(index), expr)
        }
        RefreshAnnotationBases()
        for (dummy in allDummyExprs) {
            let dummyExpr = (dummy as Expr).getOrThrow()
            dummyExpr.SetTy(dummyExpr.desugarExpr.getOrThrow().GetTy().getOrThrow())
        }
        for ((_, expr) in allLoadedExprs) { PostLoadReference(expr) }
        PublishPendingDecls()
    }

    // ASTLoader.cpp:286-332,392-408. A tuple carries the C++ out-bool result.
    public func GetCjoVersion(): CjoVersionTriplet {
        let (version, _) = ReadCjoVersion()
        return version
    }

    public func HasCjoVersion(): Bool {
        let (_, hasVersion) = ReadCjoVersion()
        return hasVersion
    }

    public func IsCjoVersionAtLeast(requiredMajor: UInt8, requiredMinor: UInt8): Bool {
        let (version, hasVersion) = ReadCjoVersion()
        if (!hasVersion) { return false }
        return VersionAtLeast(version.major, version.minor, requiredMajor, requiredMinor)
    }

    public func IsCjoVersionAtMost(requiredMajor: UInt8, requiredMinor: UInt8): Bool {
        let (version, hasVersion) = ReadCjoVersion()
        if (!hasVersion) { return false }
        return VersionAtMost(version.major, version.minor, requiredMajor, requiredMinor)
    }

    public func IsCjoVersionExactly(requiredMajor: UInt8, requiredMinor: UInt8): Bool {
        let (version, hasVersion) = ReadCjoVersion()
        if (!hasVersion) { return false }
        return VersionExactly(version.major, version.minor, requiredMajor, requiredMinor)
    }

    private func ReadCjoVersion(): (CjoVersionTriplet, Bool) {
        let reader = flat ?? return (CjoVersionTriplet(), false)
        return ReadCjoVersion(reader)
    }

    private func ReadCjoVersion(reader: CjoFlatBuffer): (CjoVersionTriplet, Bool) {
        var result = CjoVersionTriplet()
        let version = reader.TableField(reader.RootTable(), 6)
        if (version < 0 || version > reader.data.size - 3) { return (result, false) }
        result.major = reader.data[version]
        result.minor = reader.data[version + 1]
        result.patch = reader.data[version + 2]
        return (result, true)
    }

    public func SetCjoPath(path: String): Unit {
        cjoPath = path
    }

    // ASTLoader.cpp:352-390, called after verification.
    func CheckCjoVersion(reader: CjoFlatBuffer, diagnose!: Bool = true): Bool {
        let (version, present) = ReadCjoVersion(reader)
        if (present && (let CjoVersionCompat.COMPATIBLE <- CheckCjoVersionCompat(version.major, version.minor))) {
            return true
        }
        if (diagnose) {
            let root = reader.RootTable()
            let producerVer = if (reader.TableField(root, 4) >= 0) { reader.StringField(root, 4) } else { "unknown" }
            let fullPackageName = if (reader.TableField(root, 8) >= 0) {
                reader.StringField(root, 8)
            } else { "unknown package name" }
            diag.DiagnoseRefactor(DiagKindRefactor.module_version_not_identical, DEFAULT_POSITION,
                arguments: [cjoPath, fullPackageName, producerVer, CANGJIE_VERSION])
        }
        return false
    }

    // ASTLoader.cpp:416-426: dep-info is a header-only loader entry.
    public func LoadPackageDepInfo(): String {
        let reader = CjoFlatBuffer(data ?? [])
        if (!VerifyForData(reader, "ast")) { return "" }
        flat = Some(reader)
        if (!CheckCjoVersion(reader)) { return "" }
        return reader.StringField(reader.RootTable(), 10)
    }

    // ASTLoader.cpp:367-389 (ed8c7bc5) VerifyForData.
    func VerifyForData(reader: CjoFlatBuffer, id: String): Bool {
        if (!reader.VerifyPackageBuffer()) {
            var diagnosticPackageName = if (packageName.isEmpty()) { cjoPath } else { packageName }
            if (diagnosticPackageName.isEmpty()) { diagnosticPackageName = "unknown package" }
            let producerVersion = ReadPackageVersionForDiagnostic(reader.data)
            if (producerVersion.isEmpty() || producerVersion == CANGJIE_VERSION) {
                diag.DiagnoseRefactor(DiagKindRefactor.module_loaded_ast_failed, DEFAULT_POSITION,
                    arguments: [id, diagnosticPackageName, CANGJIE_VERSION])
            } else {
                diag.DiagnoseRefactor(DiagKindRefactor.module_loaded_ast_failed_with_version, DEFAULT_POSITION,
                    arguments: [id, diagnosticPackageName, producerVersion, CANGJIE_VERSION])
            }
            return false
        }
        return true
    }

    // ASTLoaderImpl.h:173-180 GetAttributes.
    func GetAttributes(decl: PackageFormat_Decl): AttributePack {
        let attrs = AttributePack()
        let rawAttrs = decl.GetAttributes().getOrThrow()
        var wordIndex: UInt32 = 0u32
        while (wordIndex < rawAttrs.size()) {
            let word = rawAttrs.GetUInt64(wordIndex)
            if (word != 0u64) {
                ForEachCjoWireAttrBit(word, Int64(wordIndex) * 64, { idx: Int64 =>
                    if (let Some(attr) <- FlatAttributeByIndex(idx)) {
                        attrs.SetAttr(attr, true)
                    }
                })
            }
            wordIndex++
        }
        return attrs
    }

    // ASTLoaderImpl.h:228 LoadDecl.
    func LoadDecl(declIndex: UInt32): Option<Decl> {
        if (let Some(loaded) <- allLoadedDecls.get(declIndex)) {
            return Some(loaded)
        }
        if (let Some(record) <- GetFormatDeclByIndexImpl(declIndex)) {
            return EnsureFlatDecl(record)
        }
        return None
    }

    // ReferenceLoader.cpp:210-214 ASTLoader::SetIsChirNow.
    public func SetIsChirNow(value!: Bool = false): Unit { isChirNow = value }

    // ASTLoaderImpl.h:184-189: serialized declIndex is vector offset plus 1.
    func GetFormatDeclByIndexImpl(declIndex: UInt32): Option<CjoFlatDecl> {
        let index = packageIndex ?? return None
        let slot = index.SlotForWire(declIndex)
        if (slot == ABSENT_CJO_SLOT) { return None }
        return Some(CjoFlatDecl(index.Row(slot)))
    }

    // ASTLoaderImpl.h:184-189 GetFormatDeclByIndex.
    func GetFormatDeclByIndex(declIndex: UInt32): PackageFormat_Decl {
        CJC_ASSERT(declIndex != 0u32)
        let row = GetFormatDeclByIndexImpl(declIndex).getOrThrow()
        return PackageFormat_Decl(data.getOrThrow(), row.table)
    }

    // ASTLoaderImpl.h:191-196 GetFormatExprByIndex.
    func GetFormatExprByIndex(exprIndex: UInt32): PackageFormat_Expr {
        let reader = flat.getOrThrow()
        let exprCount = if (flatAllExprs < 0) { 0 } else { reader.VectorLength(flatAllExprs) }
        if (exprIndex == 0u32 || Int64(exprIndex) > exprCount) {
            throw IllegalStateException(
                "FlatBuffer expr index ${exprIndex} is out of range for package '${packageName}'")
        }
        return PackageFormat_Expr(reader.data, reader.VectorOffsetElement(flatAllExprs, Int64(exprIndex) - 1))
    }

    // ASTLoaderImpl.h:347-351 GetExprByIndex.
    func GetExprByIndex(index: UInt32): Option<Expr> { return allLoadedExprs.get(index) }

    // ASTLoader.cpp:432-457 LoadPos.
    func LoadPos(posObj: PackageFormat_Position): Position {
        let fileIndex = posObj.GetFile()
        let pkgIndex = posObj.GetPkgId()
        let line = posObj.GetLine()
        let column = posObj.GetColumn()
        var fileId: UInt64 = 0u64
        if (pkgIndex == 0u32) {
            if (fileIndex != 0u32) {
                let idx = Int64(fileIndex - 1u32)
                if (idx >= allFileIds.size) {
                    throw IllegalStateException(
                        "FlatBuffer file index ${fileIndex} is out of range for package '${packageName}'")
                }
                fileId = allFileIds[idx]
            }
        } else {
            let reader = flat.getOrThrow()
            let importIdx = Int64(pkgIndex) - 1
            if (flatImports < 0 || importIdx < 0 || importIdx >= reader.VectorLength(flatImports)) {
                throw IllegalStateException(
                    "FlatBuffer package index ${pkgIndex} is not registered for package '${packageName}'")
            }
            let fullPackageName = FlatImportName(reader, importIdx)
            if (let Some(selfFileId) <- CommonPartSelfPackageFileId(fullPackageName, fileIndex)) {
                return Position(selfFileId, Int64(line), Int64(column))
            }
            if (let Some(packageDecl) <- packageDecls.get(fullPackageName)) {
                if (Int64(fileIndex) >= packageDecl.srcPackage.files.size) {
                    throw IllegalStateException(
                        "FlatBuffer file index ${fileIndex} is out of range for package '${fullPackageName}'")
                }
                let file = packageDecl.srcPackage.files[Int64(fileIndex)]
                fileId = file.begin.fileID
                idToFileMap[fileId] = file
            }
        }
        return Position(fileId, Int64(line), Int64(column))
    }

    // ASTLoader.cpp:543-578 GetDeclFromIndex.
    func GetDeclFromIndex(fullId: Option<PackageFormat_FullId>): Option<Decl> {
        let id = fullId ?? return None
        let pkgIndex = id.GetPkgId()
        if (pkgIndex == INVALID_PACKAGE_INDEX) { return None }
        if (pkgIndex == PKG_REFERENCE_INDEX) {
            if (let Some(packageDecl) <- packageDecls.get(id.GetDecl().getOrThrow().str())) {
                return packageDecl
            }
            return None
        } else if (pkgIndex == CURRENT_PKG_INDEX) {
            return if (selective && !isLoadCache) { LoadDecl(id.GetIndex()) } else { allLoadedDecls.get(id.GetIndex()) }
        }
        let reader = flat.getOrThrow()
        let slot = Int64(pkgIndex)
        let fullPackageName = FlatImportName(reader, slot)
        let exportId = id.GetDecl().getOrThrow().str()
        if (let Some(exportIdDeclMap) <- FlatImportExportMap(reader, slot, fullPackageName)) {
            if (let Some(decl) <- exportIdDeclMap.get(exportId)) { return Some(decl) }
        }
        if (let Some(found) <- ReservePeerExport(fullPackageName, exportId)) { return Some(found) }
        if (!packageDecls.contains(fullPackageName) && !isLoadCache) {
            diag.DiagnoseRefactor(DiagKindRefactor.package_invalid_cjo_dependency, DEFAULT_POSITION,
                arguments: [packageName, fullPackageName])
        }
        return None
    }

    public func GetImportedPackageName(): String {
        return packageName
    }

    public func GetDependentPackageNames(): ArrayList<String> {
        let dep = ArrayList<String>()
        if ((let None <- flat) || flatImports < 0) {
            return dep
        }
        let reader = flat.getOrThrow()
        var idx: Int64 = 0
        while (idx < reader.VectorLength(flatImports)) {
            let importItem = reader.StringAt(reader.VectorOffsetElement(flatImports, idx))
            if (importItem != packageName) {
                dep.add(importItem)
            }
            idx++
        }
        return dep
    }

    public func PreloadCommonPartOfPackage(targetPkg: Package, opts: GlobalOptions): Bool {
        let reader = CjoFlatBuffer(data ?? [])
        if (!VerifyForData(reader, "ast") || !CheckCjoVersion(reader)) { return false }
        ResetImportedPackage(reader)
        let root = reader.RootTable()
        let deserializedPackageName = reader.StringField(root, 8)
        if (targetPkg.fullPackageName != deserializedPackageName) {
            ReportPackageMismatch(targetPkg, targetPkg.fullPackageName, deserializedPackageName)
            return false
        }
        pkg = targetPkg
        filesByIndex = HashMap<UInt32, File>()
        idToFileMap = HashMap<UInt64, File>()
        let specificFeatures = CollectFeaturesFromPackage(targetPkg)
        let filesVec = reader.VectorField(root, 14)
        let fileSize = reader.VectorLength(filesVec)
        allFileIds = Array<UInt64>(fileSize, repeat: 0u64)
        var idx: Int64 = 0
        while (idx < fileSize) {
            let commonFile = PreloadCommonFile(reader, UInt32(idx))
            ValidateCommonSpecificFeatureSetsRelations(commonFile, specificFeatures, targetPkg)
            targetPkg.files.add(commonFile)
            idx++
        }
        if (!ValidateOptions(reader, opts)) {
            return false
        }
        AddCurFile(targetPkg)
        return BuildDeclIndex()
    }

    private func PreloadCommonFile(reader: CjoFlatBuffer, indexOfFile: UInt32): File {
        let root = reader.RootTable()
        let fileIndex = Int64(indexOfFile)
        let allFiles = reader.VectorField(root, 14)
        let allFileImports = reader.VectorField(root, 16)
        let allFileInfo = reader.VectorField(root, 32)
        let fileInfo = reader.VectorOffsetElement(allFileInfo, fileIndex)
        let tmpFilePath = reader.StringAt(reader.VectorOffsetElement(allFiles, fileIndex))
        let fileID = diag.GetSourceManager().AddSource(tmpFilePath, "", packageName: Some(pkg.fullPackageName),
            isCjmpFile: true)
        if (UInt32(fileID) != reader.U32Field(fileInfo, 4, 0u32)) {
            throw IllegalStateException("FlatBuffer common part file ID mismatch")
        }
        // Import positions resolve through allFileIds while they are materialized.
        allFileIds[fileIndex] = fileID
        let source = diag.GetSourceManager().GetSource(fileID)
        let file = CreateFile(source.path)
        file.fileName = FileUtil.GetFileName(source.path)
        file.filePath = source.path
        file.fileHash = source.fileHash
        file.begin.fileID = fileID
        file.curFile = Some(file)
        file.curPackage = Some(pkg)
        let importsTable = reader.VectorOffsetElement(allFileImports, fileIndex)
        if (importsTable >= 0) {
            MaterializeFlatImports(reader, importsTable, file)
            for (importSpec in file.imports) {
                importSpec.EnableAttr(Attribute.FROM_COMMON_PART)
            }
        }
        let featureTable = reader.OffsetField(fileInfo, 10)
        if (featureTable >= 0) {
            file.feature = LoadFeaturesDirective(reader, featureTable)
        }
        file.EnableAttr(Attribute.FROM_COMMON_PART)
        file.EnableAttr(Attribute.COMMON)
        file.isCommon = true
        file.begin = LoadFlatPosition(reader, reader.TableField(fileInfo, 6))
        file.end = LoadFlatPosition(reader, reader.TableField(fileInfo, 8))
        filesByIndex[UInt32(fileIndex + 1)] = file
        if (!idToFileMap.contains(fileID)) {
            idToFileMap[fileID] = file
        }
        return file
    }

    private func LoadFeaturesDirective(reader: CjoFlatBuffer, raw: Int64): Option<FeaturesDirective> {
        let ftrDirective = FeaturesDirective()
        let featuresSet = FeaturesSet()
        let rawFeaturesSet = reader.OffsetField(raw, 4)
        let rawFeatures = reader.VectorField(rawFeaturesSet, 4)
        var idx: Int64 = 0
        while (idx < reader.VectorLength(rawFeatures)) {
            let rawFeature = reader.VectorOffsetElement(rawFeatures, idx)
            let feature = FeatureId()
            let identifiers = reader.VectorField(rawFeature, 4)
            var identifierIdx: Int64 = 0
            while (identifierIdx < reader.VectorLength(identifiers)) {
                feature.identifiers.add(Identifier(reader.StringAt(reader.VectorOffsetElement(identifiers, identifierIdx))))
                identifierIdx++
            }
            featuresSet.content.add(feature)
            idx++
        }
        ftrDirective.featuresSet = Some(featuresSet)
        return Some(ftrDirective)
    }

    private func ReportPackageMismatch(node: Package, expectedPackageName: String, actualPackageName: String): Unit {
        var range = MakeRange(node.begin, node.end)
        if (range.HasZero()) {
            if (node.files.isEmpty()) {
                throw IllegalStateException("There are no files in the current package")
            }
            let file = node.files[0]
            range = MakeRange(file.begin, file.end)
        }
        diag.AsBasicDiagnosticEngine().DiagnoseRefactor(DiagKindRefactor.module_common_cjo_wrong_package, range,
            arguments: [actualPackageName, expectedPackageName]).Emit()
    }

    private func CollectFeaturesFromPackage(sourcePkg: Package): TreeSet<String> {
        let features = TreeSet<String>()
        for (feature in sourcePkg.files[0].GetFeatures()) {
            features.add(feature)
        }
        return features
    }

    private func ValidateCommonSpecificFeatureSetsRelations(
        commonFile: File,
        specificFeatures: TreeSet<String>,
        sourcePkg: Package
    ): Unit {
        let parentFeatures = TreeSet<String>()
        for (feature in commonFile.GetFeatures()) {
            parentFeatures.add(feature)
        }
        let difference = ArrayList<String>()
        for (feature in parentFeatures) {
            if (!specificFeatures.contains(feature)) {
                difference.add("'" + feature + "'")
            }
        }
        if (!difference.isEmpty()) {
            let diagBuilder = diag.AsBasicDiagnosticEngine().DiagnoseRefactor(
                DiagKindRefactor.feature_is_not_subset_of_child_set,
                commonFile.begin,
                arguments: [commonFile.GetFullPackageName(), commonFile.filePath])
            diagBuilder.AddNote("Extra feature from common part file: " + JoinStrings(difference.toArray(), " ") + " ")
            let childFile = sourcePkg.files[0]
            if (let Some(featureDirective) <- childFile.feature) {
                diagBuilder.AddNote(MakeRange(featureDirective.begin, featureDirective.end),
                    "Conflicting specific feature set:")
            }
            diagBuilder.Emit()
        }
    }

    private func ValidateOptions(reader: CjoFlatBuffer, opts: GlobalOptions): Bool {
        let root = reader.RootTable()
        let optionsTable = reader.OffsetField(root, 36)
        if (optionsTable < 0) {
            diag.DiagnoseRefactor(DiagKindRefactor.module_common_cjo_no_options, DEFAULT_POSITION, arguments: [])
            return true
        }
        var failed = false
        let loadedDebugOption = reader.U8Field(optionsTable, 6, 0u8) != 0u8
        if (loadedDebugOption != opts.enableCompileDebug) {
            let before = if (loadedDebugOption) { "enabled" } else { "disabled" }
            let after = if (opts.enableCompileDebug) { "enabled" } else { "disabled" }
            diag.DiagnoseRefactor(DiagKindRefactor.module_common_cjo_debug_mismatch, DEFAULT_POSITION,
                arguments: [before, after])
            failed = true
        }
        let cjoOptLevel = match (reader.U8Field(optionsTable, 4, 0u8)) {
            case 0u8 => OptimizationLevel.O0
            case 1u8 => OptimizationLevel.O1
            case 2u8 => OptimizationLevel.O2
            case 3u8 => OptimizationLevel.O3
            case 4u8 => OptimizationLevel.Os
            case 5u8 => OptimizationLevel.Oz
            case _ => throw IllegalStateException("Unexpected optimization level")
        }
        if (cjoOptLevel != opts.optimizationLevel) {
            diag.DiagnoseRefactor(DiagKindRefactor.module_common_cjo_opt_mismatch, DEFAULT_POSITION,
                arguments: [OptimizationLevelToString(cjoOptLevel), OptimizationLevelToString(opts.optimizationLevel)])
            failed = true
        }
        return !failed
    }

    private func OptimizationLevelToString(level: OptimizationLevel): String {
        return match (level) {
            case OptimizationLevel.O0 => "O0"
            case OptimizationLevel.O1 => "O1"
            case OptimizationLevel.O2 => "O2"
            case OptimizationLevel.O3 => "O3"
            case OptimizationLevel.Os => "Os"
            case OptimizationLevel.Oz => "Oz"
        }
    }

    private func MaterializeCjoFiles(reader: CjoFlatBuffer, pkg: Package): (HashMap<UInt32, File>, HashMap<UInt64, File>) {
        let root = reader.RootTable()
        let filesVec = if (root >= 0) { reader.VectorField(root, 14) } else { -1 }
        let count = reader.VectorLength(filesVec)
        let filesByIndex = HashMap<UInt32, File>(count)
        let idToFileMap = HashMap<UInt64, File>(count)
        for (idx in 0..count) {
            let storedPath = reader.StringAt(reader.VectorOffsetElement(filesVec, idx))
            let fileID = diag.GetSourceManager().AddSource(storedPath, "", packageName: Some(pkg.fullPackageName))
            let file = CreateImportedCjoFile(pkg, fileID)
            filesByIndex[UInt32(idx + 1)] = file
            if (!idToFileMap.contains(fileID)) {
                idToFileMap[fileID] = file
            }
        }
        return (filesByIndex, idToFileMap)
    }

    private func CreateImportedCjoFile(pkg: Package, fileID: UInt64): File {
        let source = diag.GetSourceManager().GetSource(fileID)
        let file = CreateFile(source.path)
        file.fileName = FileUtil.GetFileName(source.path)
        file.filePath = source.path
        file.fileHash = source.fileHash
        file.begin.fileID = fileID
        file.curFile = Some(file)
        file.curPackage = Some(pkg)
        pkg.files.add(file)
        return file
    }

    func SetFlatPackage(reader: CjoFlatBuffer): Unit {
        flat = Some(reader)
        let root = reader.RootTable()
        // Only the seed producer omitted FuncBody.always. The ABI triplet does not identify it.
        let producer = reader.StringField(root, Int64(MF_PACKAGE_VT_VERSION))
        legacyDefaultBodies = producer == "0.0.6" || producer == "v0.0.6"
        flatAllTypes = reader.VectorField(root, 18)
        flatAllDecls = reader.VectorField(root, 20)
        flatAllExprs = reader.VectorField(root, 22)
        flatImports = reader.VectorField(root, 12)
        typeCache = Array<Option<Ty>>(reader.VectorLength(flatAllTypes), repeat: None)
        loadingNonGenericTypeEpoch.clear()
        genericTypeCacheEpoch = 0u64
        flatImportNames = []
        flatImportExportMaps = []
    }

    private func ResetImportedPackage(reader: CjoFlatBuffer): Unit {
        SetFlatPackage(reader)
        packageIndex = None
        publishedWire.clear()
        ClearPending()
        selective = false
        decodeFailed = false
        flatGenericParamDecls.clear()
        allLoadedDecls.clear()
        skippedFuncBodies.clear()
        allLoadedExprs.clear()
        allDummyExprs.clear()
        importNonGenericSrcFuncDecls.clear()
        allFileIds = []
    }

    private func PreLoadImportedPackageNode(reader: CjoFlatBuffer): Unit {
        ResetImportedPackage(reader)
        let root = reader.RootTable()
        pkg.fullPackageName = reader.StringField(root, 8)
        pkg.cjoExportHashes = GetPackage(reader.data).GetExportHashes()
        pkg.EnableAttr(Attribute.IMPORTED)
        pkg.isMacroPackage = reader.U8Field(root, 26, 0u8) != 0u8
        let packageAccess = reader.U8Field(root, 28, 0u8)
        pkg.accessible = if (packageAccess == 0u8) {
            AccessLevel.PUBLIC
        } else if (packageAccess == 1u8) {
            AccessLevel.PROTECTED
        } else {
            AccessLevel.INTERNAL
        }
        let filesVec = reader.VectorField(root, 14)
        let fileSize = reader.VectorLength(filesVec)
        allFileIds = Array<UInt64>(fileSize, repeat: 0u64)
        var fileIdx: Int64 = 0
        while (fileIdx < fileSize) {
            allFileIds[fileIdx] = FileByFlatIndex(UInt32(fileIdx + 1)).begin.fileID
            fileIdx++
        }
        MaterializeSerializedImports()
        let dependentStdPkgs = reader.VectorField(root, 34)
        if (dependentStdPkgs >= 0) {
            var depIdx: Int64 = 0
            while (depIdx < reader.VectorLength(dependentStdPkgs)) {
                let depStdPkg = reader.StringAt(reader.VectorOffsetElement(dependentStdPkgs, depIdx))
                if (!depStdPkg.isEmpty()) {
                    pkg.AddDependentStdPkg(depStdPkg)
                }
                depIdx++
            }
        }
    }

    func BuildDeclIndex(): Bool {
        let reader = flat.getOrThrow()
        if (flatAllDecls >= 0 && flatAllTypes >= 0 && reader.StringField(reader.RootTable(), 8) == packageName) {
            try {
                packageIndex = Some(TakePrebuiltIndex(reader) ?? CjoPackageIndex(reader, flatAllDecls, importSrcCode,
                    pkg.isMacroPackage, recordDecodeJobs))
            } catch (error: Exception) {
                ReportDecodeFailure(error)
                return false
            }
        }
        return true
    }

    private func MaterializeSerializedImports(): Unit {
        if (let None <- flat) {
            return
        }
        let reader = flat.getOrThrow()
        let root = reader.RootTable()
        if (root < 0) {
            return
        }
        let allFileImports = reader.VectorField(root, 16)
        if (allFileImports < 0) {
            return
        }
        let allFiles = reader.VectorField(root, 14)
        var fileIdx: Int64 = 0
        while (fileIdx < reader.VectorLength(allFiles)) {
            let importsTable = reader.VectorOffsetElement(allFileImports, fileIdx)
            if (importsTable >= 0) {
                MaterializeFlatImports(reader, importsTable, FileByFlatIndex(UInt32(fileIdx + 1)))
            }
            fileIdx++
        }
    }

    private func MaterializeFlatImports(reader: CjoFlatBuffer, importsTable: Int64, targetFile: File): Unit {
        let importSpecs = reader.VectorField(importsTable, 4)
        if (importSpecs < 0) {
            return
        }
        var idx: Int64 = 0
        while (idx < reader.VectorLength(importSpecs)) {
            let importTable = reader.VectorOffsetElement(importSpecs, idx)
            if (importTable >= 0) {
                targetFile.imports.add(CreateFlatImportSpec(reader, importTable, targetFile))
            }
            idx++
        }
    }

    // Cycle checking must not publish symbols or require a library's private dependencies.
    func ReadExplicitImports(): ArrayList<String> {
        let result = ArrayList<String>()
        let reader = CjoFlatBuffer(data ?? [])
        if (!reader.VerifyPackageBuffer() || reader.StringField(reader.RootTable(), 8) != packageName ||
            !CheckCjoVersion(reader, diagnose: false)) { return result }
        let files = reader.VectorField(reader.RootTable(), 16)
        if (files < 0) { return result }
        for (i in 0..reader.VectorLength(files)) {
            let table = reader.VectorOffsetElement(files, i)
            if (table < 0) { continue }
            let specs = reader.VectorField(table, 4)
            if (specs < 0) { continue }
            for (j in 0..reader.VectorLength(specs)) {
                let spec = reader.VectorOffsetElement(specs, j)
                if (spec < 0 || reader.U8Field(spec, 22, 0u8) != 0u8) { continue }
                let content = ReadFlatImportContent(reader, spec).content
                result.add(if (content.isDecl) { content.GetPrefixPath() } else { content.GetImportedPackageName() })
            }
        }
        return result
    }

    private func ReadFlatImportContent(reader: CjoFlatBuffer, importTable: Int64): ImportSpec {
        let importSpec = ImportSpec()
        let identifier = reader.StringField(importTable, 10)
        let aliasName = reader.StringField(importTable, 12)
        if (!aliasName.isEmpty()) {
            importSpec.content.kind = ImportKind.IMPORT_ALIAS
        } else if (identifier == "*") {
            importSpec.content.kind = ImportKind.IMPORT_ALL
        } else {
            importSpec.content.kind = ImportKind.IMPORT_SINGLE
        }
        let prefixPaths = reader.VectorField(importTable, 8)
        if (prefixPaths >= 0) {
            var idx: Int64 = 0
            while (idx < reader.VectorLength(prefixPaths)) {
                importSpec.content.prefixPaths.add(reader.StringAt(reader.VectorOffsetElement(prefixPaths, idx)))
                idx++
            }
        }
        // SaveImportSpec serializes only the complete spec range, not token
        // positions. Keep those positions unknown: whitespace, aliases and
        // desugared multi-imports prevent reconstructing them from the names.
        // Import diagnostics use the serialized range for IMPORTED specs.
        importSpec.content.identifier = Identifier(identifier, DEFAULT_POSITION, DEFAULT_POSITION)
        importSpec.content.aliasName = Identifier(aliasName, DEFAULT_POSITION, DEFAULT_POSITION)
        importSpec.content.isDecl = reader.U8Field(importTable, 16, 0u8) != 0u8
        importSpec.content.hasDoubleColon = reader.U8Field(importTable, 18, 0u8) != 0u8
        return importSpec
    }

    private func CreateFlatImportSpec(reader: CjoFlatBuffer, importTable: Int64, targetFile: File): ImportSpec {
        let importSpec = ReadFlatImportContent(reader, importTable)
        importSpec.begin = LoadFlatPosition(reader, reader.TableField(importTable, 4))
        importSpec.end = LoadFlatPosition(reader, reader.TableField(importTable, 6))
        importSpec.withImplicitExport = reader.U8Field(importTable, 20, 1u8) != 0u8
        // VerifyPackageBuffer checked a present slot; absent old fields read false.
        if (reader.U8Field(importTable, 22, 0u8) != 0u8) {
            importSpec.EnableAttr(Attribute.IMPLICIT_ADD)
        }
        importSpec.isCompilerInjectedImport = reader.U8Field(importTable, 24, 0u8) != 0u8
        importSpec.hidesFromNameLookup = reader.U8Field(importTable, 26, 0u8) != 0u8
        importSpec.implicitDependencyPackage = reader.StringField(importTable, 28)
        SetFlatImportAccessLevel(importSpec, FlatImportAccessLevel(reader.U8Field(importTable, 14, 0u8)))
        importSpec.EnableAttr(Attribute.IMPORTED)
        importSpec.curFile = Some(targetFile)
        importSpec.content.curFile = Some(targetFile)
        return importSpec
    }

    private func SetFlatImportAccessLevel(importSpec: ImportSpec, level: AccessLevel): Unit {
        let tokenKind = match (level) {
            case AccessLevel.PUBLIC => TokenKind.PUBLIC
            case AccessLevel.PROTECTED => TokenKind.PROTECTED
            case AccessLevel.INTERNAL => TokenKind.INTERNAL
            case AccessLevel.PRIVATE => TokenKind.PRIVATE
        }
        importSpec.modifier = Some(Modifier(tokenKind, DEFAULT_POSITION))
        importSpec.DisableAttr(Attribute.PUBLIC)
        importSpec.DisableAttr(Attribute.PRIVATE)
        importSpec.DisableAttr(Attribute.PROTECTED)
        importSpec.DisableAttr(Attribute.INTERNAL)
        match (level) {
            case AccessLevel.PUBLIC => importSpec.EnableAttr(Attribute.PUBLIC)
            case AccessLevel.PRIVATE => importSpec.EnableAttr(Attribute.PRIVATE)
            case AccessLevel.PROTECTED => importSpec.EnableAttr(Attribute.PROTECTED)
            case AccessLevel.INTERNAL => importSpec.EnableAttr(Attribute.INTERNAL)
        }
    }

    private func FlatImportAccessLevel(value: UInt8): AccessLevel {
        if (value == 3u8) {
            return AccessLevel.PUBLIC
        }
        if (value == 2u8) {
            return AccessLevel.PROTECTED
        }
        if (value == 1u8) {
            return AccessLevel.INTERNAL
        }
        return AccessLevel.PRIVATE
    }

    func ReserveDecls(indices: ArrayList<UInt32>): Unit {
        if (decodeFailed) { return }
        pkg.importedAliasesNormalized = false
        try {
            for (wire in indices) { LoadDecl(wire) }
        } catch (e: Exception) {
            FailPendingDecls(e)
        }
    }

    public func MaterializeDeclByWireIndex(wire: UInt32): Option<Decl> {
        selective = true
        ReserveDecls(ArrayList<UInt32>([wire]))
        CompletePendingDecls()
        return allLoadedDecls.get(wire)
    }

    public func MaterializeByName(name: String): ArrayList<Decl> {
        let result = ArrayList<Decl>()
        let index = packageIndex ?? return result
        let wires = index.LookupByName(name)
        selective = true
        ReserveDecls(wires)
        CompletePendingDecls()
        for (wire in wires) {
            if (let Some(decl) <- allLoadedDecls.get(wire)) { result.add(decl) }
        }
        return result
    }

    public func MaterializeTopLevelDecls(): Unit {
        LoadPackageDecls()
        LoadRefs()
    }

    // Named imports also bring extension methods and implicit declarations into scope.
    public func ReserveNamedImports(names: HashSet<String>): Unit {
        if (packageIndex.isNone()) { return }
        let index = packageIndex.getOrThrow()
        selective = true
        let selected = HashSet<UInt32>()
        for (name in names) {
            for (wire in index.LookupByName(name)) { selected.add(wire) }
        }
        for (wire in index.implicitAndExtend) { selected.add(wire) }
        let ordered = selected.toArray()
        sort(ordered)
        ReserveDecls(ArrayList<UInt32>(ordered))
    }

    private func CompletePendingDecls(): Unit {
        if (decodeFailed || pendingDecls.isEmpty()) { return }
        CompleteImports(ArrayList<CjoSignatureMaterializer>([this]))
    }

    // All AST mutations run on the import owner. Resolve the entire load group before
    // publishing state 2: an expression in a later package can still reserve a peer.
    static func CompleteImports(loaders: ArrayList<CjoSignatureMaterializer>): Unit {
        if (loaders.isEmpty()) { return }
        var active = loaders[0]
        try {
            var more = true
            while (more) {
                more = false
                for (loader in loaders) {
                    if (loader.decodeFailed) {
                        for (peer in loaders) { peer.DiscardPendingDecls() }
                        return
                    }
                    if (loader.nextDeclRef < loader.pendingDecls.size) {
                        active = loader
                        loader.ResolvePendingRefs()
                        more = true
                    }
                }
            }
            for (loader in loaders) {
                active = loader
                loader.AttachPendingDecls()
            }
            for (loader in loaders) { loader.PublishPendingDecls() }
        } catch (error: Exception) {
            for (loader in loaders) { loader.DiscardPendingDecls() }
            active.ReportDecodeFailure(error)
        }
    }

    private func ResolvePendingRefs(): Unit {
        // Resolving a signature or expression can reserve another local declaration.
        while (nextDeclRef < pendingDecls.size || nextExprRef < pendingExprs.size) {
            while (nextDeclRef < pendingDecls.size) {
                let wire = pendingDecls[nextDeclRef]
                nextDeclRef++
                let obj = GetFormatDeclByIndex(wire)
                if (obj.GetKind() == 0) { continue }
                let decl = allLoadedDecls.get(wire).getOrThrow()
                LoadDeclRefs(obj, decl)
                LoadDeclDependencies(obj, decl)
            }
            while (nextExprRef < pendingExprs.size) {
                let wire = pendingExprs[nextExprRef]
                nextExprRef++
                LoadExprRefs(GetFormatExprByIndex(wire), allLoadedExprs.get(wire).getOrThrow())
            }
        }
    }

    private func RefreshAnnotationBases(): Unit {
        for (base in pendingAnnotationBases) {
            let ty = base.ref.target.getOrThrow().GetTy().getOrThrow()
            if (ty.HasAliasTy()) { mayContainAliases = true }
            base.SetTy(ty)
        }
    }

    private func AttachPendingDecls(): Unit {
        RefreshAnnotationBases()
        if (pendingDecls.isEmpty()) { return }
        let index = packageIndex.getOrThrow()
        for (expr in pendingDummies) {
            if (allDummyExprs.contains(expr)) { expr.SetTy(expr.desugarExpr.getOrThrow().GetTy().getOrThrow()) }
        }
        for (wire in pendingExprs) { PostLoadReference(allLoadedExprs.get(wire).getOrThrow()) }
        let ordered = pendingDecls.toArray()
        sort(ordered)
        for (wire in ordered) {
            let slot = index.SlotForWire(wire)
            if ((index.Row(slot).flags & CJO_ELIGIBLE) != 0) {
                let decl = allLoadedDecls.get(wire).getOrThrow()
                if (decl.TestAttr(Attribute.ALREADY_LOADED)) { decl.doNotExport = true }
                publishedWire[decl] = wire
                AddFlatTopLevelDecl(decl)
            }
        }
        FinalizeSourceImportedDecls()
    }

    private func PublishPendingDecls(): Unit {
        if (pendingDecls.isEmpty()) { ClearPending(); return }
        let index = packageIndex.getOrThrow()
        for (wire in pendingDecls) { index.state[Int64(index.SlotForWire(wire))] = 2 }
        ClearPending()
    }

    private func ClearPending(): Unit {
        pendingDecls.clear()
        pendingExprs.clear()
        pendingBodyBackfills.clear()
        pendingDummies.clear()
        pendingTypes.clear()
        pendingCacheExports.clear()
        pendingAnnotationBases.clear()
        nextDeclRef = 0
        nextExprRef = 0
    }

    private func FailPendingDecls(error: Exception): Unit {
        DiscardPendingDecls()
        ReportDecodeFailure(error)
    }

    private func ReportDecodeFailure(error: Exception): Unit {
        diag.DiagnoseWithoutLocation(DiagCategory.IMPORT_PACKAGE,
            "failed to decode imported package '${packageName}': ${error.message}")
    }

    func DiscardPendingDecls(): Unit {
        // Backfills can mutate signatures published by an earlier batch.
        for ((wire, fn, priorSrcImported, bodyTable) in pendingBodyBackfills) {
            fn.funcBody.getOrThrow().body = None
            if (priorSrcImported) {
                fn.EnableAttr(Attribute.SRC_IMPORTED)
            } else {
                fn.DisableAttr(Attribute.SRC_IMPORTED)
            }
            skippedFuncBodies[fn] = (wire, bodyTable)
        }
        for ((types, index) in pendingTypes) { types[index] = None }
        let exports = GetCurrentExportIdDeclMap()
        // Export entries may be removed below: drop every loader's remembered imported references.
        if (!pendingCacheExports.isEmpty() || !pendingDecls.isEmpty()) { let _ = CJO_EXPORT_EPOCH.fetchAdd(1) }
        for (key in pendingCacheExports) { exports.remove(key) }
        if (pendingDecls.isEmpty()) { ClearPending(); return }
        let index = packageIndex.getOrThrow()
        let failed = HashSet<Decl>()
        for (wire in pendingDecls) {
            index.state[Int64(index.SlotForWire(wire))] = 3
            if (let Some(decl) <- allLoadedDecls.get(wire)) {
                failed.add(decl)
                let key = if (decl.exportId.isEmpty()) { decl.identifier.Val() } else { decl.exportId }
                if (let Some(existing) <- exports.get(key)) {
                    if (existing == decl) { exports.remove(key) }
                }
                publishedWire.remove(decl)
            }
            allLoadedDecls.remove(wire)
            flatGenericParamDecls.remove(wire)
        }
        for (file in pkg.files) {
            EraseIf<Decl>(file.decls, { decl => failed.contains(decl) })
            EraseIf<Decl>(file.exportedInternalDecls, { decl => failed.contains(decl) })
        }
        EraseIf<Decl>(pkg.genericInstantiatedDecls, { decl => failed.contains(decl) })
        // Keep previously published declarations, but drop their reverted source bodies.
        for ((_, fn, _, _) in pendingBodyBackfills) { failed.add(fn) }
        EraseIf<Decl>(importNonGenericSrcFuncDecls, { decl => failed.contains(decl) })
        for (wire in pendingExprs) { allLoadedExprs.remove(wire) }
        for (dummy in pendingDummies) { allDummyExprs.remove(dummy) }
        EraseIf<Decl>(pkg.srcImportedNonGenericDecls, { decl => failed.contains(decl) })
        ClearPending()
        decodeFailed = true
    }

    private func InsertInWireOrder(target: ArrayList<Decl>, decl: Decl): Unit {
        let wire = publishedWire.get(decl).getOrThrow()
        var i = target.size
        while (i > 0 && (publishedWire.get(target[i - 1]) ?? 0u32) > wire) { i-- }
        target.add(decl, at: i)
    }

    private func AddFlatTopLevelDecl(decl: Decl): Unit {
        if (let Some(file) <- idToFileMap.get(decl.begin.fileID)) {
            decl.curFile = Some(file)
        }
        let targetFile = decl.curFile ??
            throw IllegalStateException("imported decl '${decl.identifier.Val()}' has no current file")
        AddCurFile(decl, file: Some(targetFile))
        if (decl.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            InsertInWireOrder(pkg.genericInstantiatedDecls, decl)
            return
        }
        if (decl.IsExportedDecl() || decl.TestAttr(Attribute.FROM_COMMON_PART)) {
            InsertInWireOrder(targetFile.decls, decl)
            return
        }
        InsertInWireOrder(targetFile.exportedInternalDecls, decl)
    }

    private func FinalizeSourceImportedDecls(): Unit {
        pkg.srcImportedNonGenericDecls.clear()
        for (decl in importNonGenericSrcFuncDecls) {
            if (!IsInDeclWithAttribute(decl, Attribute.GENERIC)) {
                pkg.srcImportedNonGenericDecls.add(decl)
            }
        }
        if (!deserializingCommon) {
            pkg.hasSourceImportedDecl = !allLoadedExprs.isEmpty() || pkg.TestAttr(Attribute.TOOL_ADD)
        }
        AddCurFile(pkg)
    }
}
