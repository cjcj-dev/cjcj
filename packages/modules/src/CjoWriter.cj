package cjcj::modules

import cjcj::ast.*
import cjcj::basic.CANGJIE_VERSION
import cjcj::flatbuffers.{FlatBufferBuilder, FlatBufferOffset}
import cjcj::option.OptimizationLevel
import cjcj::utils.{MAIN_INVOKE, CJC_ASSERT, InternalError, FileUtil}
import cjcj::mangle.BaseMangler as RealBaseMangler
import std.collection.*
import std.sort.*

private let CJO_FILE_IDENTIFIER: String = "CJOF"
let INVALID_WRITER_PACKAGE_INDEX: Int64 = -1
let LOCAL_PACKAGE_INDEX: Int64 = -2
let POSITION_STRUCT_BYTES: Int64 = 20
let POSITION_MEMO_SLOTS: Int64 = 4
let DECL_HASH_STRUCT_BYTES: Int64 = 40

// ASTWriter.cpp:372-380 CanSkip4CJMP.
private func CanSkip4CJMP(decl: Decl, serializingCommon: Bool): Bool {
    if (serializingCommon && !decl.IsNominalDecl() && decl.TestAttr(Attribute.GLOBAL)) {
        return false
    }
    return true
}

// ASTWriter.cpp:382-405 GetImportPackageNameByImportSpec.
private func GetImportPackageNameByImportSpec(importSpec: ImportSpec): String {
    if (importSpec.IsImportMulti()) {
        return ""
    }
    let builder = StringBuilder()
    for (index in 0..importSpec.content.prefixPaths.size) {
        builder.append(importSpec.content.prefixPaths[index])
        if (index == 0 && importSpec.content.hasDoubleColon) {
            builder.append("::")
        } else if (index + 1 != importSpec.content.prefixPaths.size) {
            builder.append(".")
        }
    }
    if (!importSpec.IsImportAll() && !importSpec.content.isDecl) {
        builder.append(".")
        builder.append(importSpec.content.identifier.Val())
    }
    return builder.toString()
}

// ASTWriter.cpp:122-149 CheckForConflictExportId.
private func CheckForConflictExportId(decls: ArrayList<Decl>): Unit {
    let exportIdDeclMap = HashMap<String, Decl>()
    for (decl in decls) {
        if (!decl.TestAttr(Attribute.GLOBAL) || decl.astKind == ASTKind.EXTEND_DECL) {
            continue
        }
        if (let Some(previous) <- exportIdDeclMap.get(decl.exportId)) {
            InternalError("Found same exportID when export the package: " + decl.exportId +
                " (" + previous.identifier.Val() + ":" + previous.begin.line.toString() + ", " +
                decl.identifier.Val() + ":" + decl.begin.line.toString() + ")")
            return
        }
        exportIdDeclMap[decl.exportId] = decl
        for (member in decl.GetMemberDeclPtrs()) {
            if (member.doNotExport) {
                continue
            }
            if (let Some(previous) <- exportIdDeclMap.get(member.exportId)) {
                InternalError("Found same exportID when export the package: " + member.exportId +
                    " (" + previous.identifier.Val() + ":" + previous.begin.line.toString() + ", " +
                    member.identifier.Val() + ":" + member.begin.line.toString() + ")")
                return
            }
            exportIdDeclMap[member.exportId] = member
        }
    }
}

// ASTWriterImpl.h:44-50 NodeInfo.
class NodeInfo {
    let begin: ArrayList<UInt8>
    let end: ArrayList<UInt8>
    let ty: UInt32
    var mode: FlatBufferOffset = 0u32
    var mapExpr: UInt32 = 0u32
    var ov: UInt8 = 0u8

    init(begin: ArrayList<UInt8>, end: ArrayList<UInt8>, ty: UInt32) {
        this.begin = begin
        this.end = end
        this.ty = ty
    }
}

public func SerializePackageToCjoFlatBuffer(
    pkg: Package,
    packageDepInfo: String,
    cjoManager: SemaCjoManager,
    debug: Bool,
    optimizationLevel: OptimizationLevel,
    saveFileWithAbsPath!: Bool = false,
    diag!: CjoDiagnostics,
    typeManager!: CjoTypeManager,
    serializingCommon!: Bool = false,
    exportContent!: Bool = true,
    exportForIncr!: Bool = false,
    exportForTest!: Bool = false,
    exportFuncBody!: Bool = true,
    compileCjd!: Bool = false,
    mangleJobs!: Int64 = 1
): Array<UInt8> {
    let writer = ASTWriter(packageDepInfo, cjoManager, debug, optimizationLevel,
        saveFileWithAbsPath: saveFileWithAbsPath, diag: diag, serializingCommon: serializingCommon,
        typeManager: typeManager, exportContent: exportContent, exportForIncr: exportForIncr, exportForTest: exportForTest,
        exportFuncBody: exportFuncBody,
        compileCjd: compileCjd, mangleJobs: mangleJobs)
    try {
        writer.PreSaveFullExportDecls(pkg)
        writer.ExportAST(pkg, reusePreparedExportIds: true)
        return writer.AST2FB(pkg)
    } finally {
        writer.close()
    }
}

public open class ASTWriter <: Resource {
    public func isClosed(): Bool { return builder.isClosed() }
    public func close(): Unit {
        builder.close()
        ReleaseTransientTables()
    }
    let builder: FlatBufferBuilder = FlatBufferBuilder()
    let packageDepInfo: String
    let cjoManager: SemaCjoManager
    let debugOption: Bool
    let optimizationLevel: OptimizationLevel
    let saveFileWithAbsPath: Bool
    let diag: CjoDiagnostics
    var serializingCommon: Bool
    let exportContent: Bool
    let exportForIncr: Bool
    let exportForTest: Bool
    var exportFuncBody: Bool
    let mangleJobs: Int64
    let compileCjd: Bool
    let mangler: RealBaseMangler = RealBaseMangler()
    let typeManager: CjoTypeManager

    var currentPackageName: String = ""
    var exportIdsPreparedFor: Option<Package> = None
    let preparedExportDecls = HashMap<Decl, String>()
    let packageFileIndexes = HashMap<Node, HashMap<Node, UInt32>>()
    let packageNameToIndex: HashMap<String, UInt32> = HashMap<String, UInt32>()
    let packageNameOffsets: ArrayList<FlatBufferOffset> = ArrayList<FlatBufferOffset>()
    let fileIdToIndex: HashMap<UInt64, (UInt32, UInt32)> = HashMap<UInt64, (UInt32, UInt32)>()
    var syntheticFileIndex: Option<(UInt32, UInt32)> = None
    // One-entry memo over fileIdToIndex hits: consecutive positions almost always share a file.
    // Only hits are memoized and fileIdToIndex never rebinds an existing key, so the memo cannot go stale.
    var hasLastFileIdHit: Bool = false
    var lastFileId: UInt64 = 0u64
    var lastFileIndex: (UInt32, UInt32) = (0u32, 0u32)
    // The most recently encoded Position structs, keyed by the five values that are written. A node
    // very often begins or ends where its parent or a neighbour does, so the read-only bytes are
    // handed out again instead of being rebuilt; equal keys always encode to equal bytes.
    let positionMemoBytes = Array<Option<ArrayList<UInt8>>>(POSITION_MEMO_SLOTS, repeat: None)
    let positionMemoFile = Array<UInt32>(POSITION_MEMO_SLOTS, repeat: 0u32)
    let positionMemoPackage = Array<UInt32>(POSITION_MEMO_SLOTS, repeat: 0u32)
    let positionMemoLine = Array<Int64>(POSITION_MEMO_SLOTS, repeat: 0)
    let positionMemoColumn = Array<Int64>(POSITION_MEMO_SLOTS, repeat: 0)
    let positionMemoIgnored = Array<Bool>(POSITION_MEMO_SLOTS, repeat: false)
    var positionMemoNext: Int64 = 0
    let allFiles: ArrayList<FlatBufferOffset> = ArrayList<FlatBufferOffset>()
    let allFileImports: ArrayList<FlatBufferOffset> = ArrayList<FlatBufferOffset>()
    let allFileInfo: ArrayList<FlatBufferOffset> = ArrayList<FlatBufferOffset>()
    let savedTypeMap: HashMap<Ptr<Ty>, UInt32> = HashMap<Ptr<Ty>, UInt32>()
    let allTypes: ArrayList<FlatBufferOffset> = ArrayList<FlatBufferOffset>()
    let declKeyToIndex: HashMap<Node, UInt32> = HashMap<Node, UInt32>()
    let preSavedDecls = HashSet<Decl>()
    let allDecls: ArrayList<FlatBufferOffset> = ArrayList<FlatBufferOffset>()
    let allExprs: ArrayList<FlatBufferOffset> = ArrayList<FlatBufferOffset>()
    let exportSignatures = ArrayList<UInt64>()
    let exportBodies = ArrayList<UInt64>()
    let topLevelDecls: HashSet<Decl> = HashSet<Decl>()
    let importedDeclPkgNames: HashSet<String> = HashSet<String>()
    // ASTWriterImpl.h:120 savedExprMap. Node Hashable/Equatable preserves AST object identity.
    let savedExprMap: HashMap<Node, UInt32> = HashMap<Node, UInt32>()

    public init(
        packageDepInfo: String,
        cjoManager: SemaCjoManager,
        debug: Bool,
        optimizationLevel: OptimizationLevel,
        saveFileWithAbsPath!: Bool,
        diag!: CjoDiagnostics,
        typeManager!: CjoTypeManager,
        serializingCommon!: Bool,
        exportContent!: Bool,
        exportForIncr!: Bool,
        exportForTest!: Bool = false,
        exportFuncBody!: Bool,
        compileCjd!: Bool = false,
        mangleJobs!: Int64 = 1
    ) {
        this.packageDepInfo = packageDepInfo
        this.cjoManager = cjoManager
        this.debugOption = debug
        this.optimizationLevel = optimizationLevel
        this.saveFileWithAbsPath = saveFileWithAbsPath
        this.diag = diag
        this.typeManager = typeManager
        this.serializingCommon = serializingCommon
        this.exportContent = exportContent
        this.exportForIncr = exportForIncr
        this.exportForTest = exportForTest
        this.exportFuncBody = exportFuncBody
        this.compileCjd = compileCjd
        this.mangleJobs = mangleJobs
    }

    // Drop every per-package serialization table once the builder is closed. The CJO bytes are
    // already copied out by AST2FB, and a closed writer may stay reachable (e.g. via an owner map)
    // until the end of the pipeline, so retaining these maps only inflates peak RSS.
    private func ReleaseTransientTables(): Unit {
        exportIdsPreparedFor = None
        preparedExportDecls.clear()
        hasLastFileIdHit = false
        packageFileIndexes.clear()
        packageNameToIndex.clear()
        packageNameOffsets.clear()
        fileIdToIndex.clear()
        allFiles.clear()
        allFileImports.clear()
        allFileInfo.clear()
        savedTypeMap.clear()
        allTypes.clear()
        declKeyToIndex.clear()
        preSavedDecls.clear()
        allDecls.clear()
        allExprs.clear()
        exportSignatures.clear()
        exportBodies.clear()
        topLevelDecls.clear()
        importedDeclPkgNames.clear()
        savedExprMap.clear()
        for (slot in 0..POSITION_MEMO_SLOTS) {
            positionMemoBytes[slot] = None
        }
    }
}

extend ASTWriter {
    // ASTWriter.cpp:559-627 ASTWriterImpl::PreSaveFullExportDecls.
    public func PreSaveFullExportDecls(pkg: Package): Unit {
        exportIdsPreparedFor = None
        preparedExportDecls.clear()
        currentPackageName = pkg.fullPackageName
        for (file in pkg.files) {
            if (let Some(packageSpec) <- file.packageSpec) {
                if (packageSpec.hasCommon) {
                    serializingCommon = true
                    break
                }
            }
        }
        for (file in pkg.files) {
            SaveFileInfo(file)
        }
        if (!exportContent || pkg.isMacroPackage) {
            return
        }

        let fullExportDecls = ArrayList<Decl>()
        let fullExportExprs = ArrayList<Expr>()
        let searchingQueue = ArrayList<Decl>()
        let searched = HashSet<Decl>()
        IterateToplevelDecls(pkg, { decl: Decl =>
            if (ShouldAlwaysExport(decl)) {
                searchingQueue.add(decl)
            }
        })
        var searchingIndex: Int64 = 0
        while (searchingIndex < searchingQueue.size) {
            let decl = searchingQueue[searchingIndex]
            searchingIndex++
            if (searched.contains(decl)) {
                continue
            }
            searched.add(decl)
            if (let Some(fd) <- (decl as FuncDecl)) {
                CollectFullExportParamDecl(fullExportDecls, fd, searchingQueue)
            } else if (let Some(pd) <- (decl as PropDecl)) {
                for (getter in pd.getters) {
                    searchingQueue.add(getter)
                }
                for (setter in pd.setters) {
                    searchingQueue.add(setter)
                }
            } else if (let Some(vd) <- (decl as VarDecl)) {
                if (ShouldExportSource(vd)) {
                    CollectBodyToQueue(decl, searchingQueue)
                    fullExportDecls.add(decl)
                }
            }
            if (decl.TestAttr(Attribute.GLOBAL)) {
                topLevelDecls.add(decl)
            }
            if (!IsExternalNorminalDecl(decl)) {
                continue
            }
            CollectAnnotations(decl, fullExportExprs)
            CollectMembers(decl, searchingQueue)
        }

        if (fullExportDecls.isEmpty()) {
            return
        }
        mangler.MangleExportIds(pkg, threadNum: mangleJobs, prepared: Some(preparedExportDecls))
        exportIdsPreparedFor = Some(pkg)
        // GetDeclIndex can recursively save another export before the file DFS runs.
        for (decl in fullExportDecls) {
            AddCurFile(decl, file: decl.curFile)
        }
        for (decl in fullExportDecls) {
            let _ = GetDeclIndex(decl)
        }
        for (expr in fullExportExprs) {
            let _ = SaveExpr(expr)
        }
    }

    // ASTWriter.cpp:646-689 ASTWriterImpl::DFSCollectFilesDeclarations.
    private func DFSCollectFilesDeclarations(file: File, alreadyVisitedFiles: HashSet<Node>,
        topLevelDeclsOrdered: ArrayList<Decl>): Unit {
        if (alreadyVisitedFiles.contains(file)) {
            return
        }
        alreadyVisitedFiles.add(file)

        let topLevelDeclsOfFile = ArrayList<Decl>()
        for (decl in file.decls) {
            if (!NeedToExportDecl(decl)) {
                continue
            }
            AppendDecl(decl, topLevelDeclsOfFile)

            // Most decls have no dependencies; skip the per-decl set allocation and walk for them.
            if (!decl.dependencies.isEmpty()) {
                let dependentFiles = HashSet<Node>()
                for (dependency in decl.dependencies) {
                    dependentFiles.add(dependency.getOrThrow().curFile.getOrThrow())
                }
                for (dependentFileNode in dependentFiles) {
                    let dependentFile = (dependentFileNode as File).getOrThrow()
                    if (alreadyVisitedFiles.contains(dependentFile)) {
                        continue
                    }
                    if (dependentFile.curPackage.getOrThrow() != file.curPackage.getOrThrow()) {
                        continue
                    }
                    DFSCollectFilesDeclarations(dependentFile, alreadyVisitedFiles, topLevelDeclsOrdered)
                }
            }

            AddCurFile(decl, file: Some(file))
        }

        for (decl in topLevelDeclsOfFile) {
            topLevelDeclsOrdered.add(decl)
        }
    }

    // ASTWriter.cpp:691-717 ASTWriterImpl::MarkImplicitExportOfImportSpec.
    private func MarkImplicitExportOfImportSpec(pkg: Package): Unit {
        for (file in pkg.files) {
            for (importSpec in file.imports) {
                if (importSpec.IsImportMulti()) {
                    continue
                }
                let importPkgName = GetImportPackageNameByImportSpec(importSpec)
                if (!importedDeclPkgNames.contains(importPkgName) &&
                    !importSpec.IsReExport(noSubPkg: pkg.noSubPkg) &&
                    !serializingCommon) {
                    importSpec.withImplicitExport = false
                } else {
                    importedDeclPkgNames.remove(importPkgName)
                }
            }
        }
        for (implicitAddedPkgName in importedDeclPkgNames) {
            pkg.files[0].imports.add(CreateImportSpec(implicitAddedPkgName))
        }
        importedDeclPkgNames.clear()
        for (file in pkg.files) {
            allFileImports.add(SaveFileImports(file))
        }
    }

    // ASTWriter.cpp:719-752 ASTWriterImpl::ExportAST.
    public func ExportAST(pkg: Package, reusePreparedExportIds!: Bool = false): Unit {
        exportFuncBody = false
        let prepared = exportIdsPreparedFor.map({ previous => refEq(pkg, previous) }).getOrDefault({ => false })
        if (!prepared || !reusePreparedExportIds) {
            packageFileIndexes.clear()
            if (prepared) {
                mangler.RefreshExportIds(pkg, preparedExportDecls, threadNum: mangleJobs)
            } else {
                mangler.MangleExportIds(pkg, threadNum: mangleJobs)
            }
        }
        exportIdsPreparedFor = None
        preparedExportDecls.clear()
        let topLevelDeclsOrdered = ArrayList<Decl>()
        let alreadyVisitedFiles = HashSet<Node>()
        // ASTWriter.cpp:731-739 also gathers usedTys and runs CollectInstantiationRecursively, but the
        // set is never read afterwards; the walk is pure (getters only), so it is skipped here.
        for (file in pkg.files) {
            DFSCollectFilesDeclarations(file, alreadyVisitedFiles, topLevelDeclsOrdered)
        }
        if (diag.GetErrorCount() == 0u64) {
            CheckForConflictExportId(topLevelDeclsOrdered)
        }
        for (decl in topLevelDeclsOrdered) {
            topLevelDecls.add(decl)
        }
        for (decl in topLevelDeclsOrdered) {
            let _ = GetDeclIndex(decl)
        }
        // An exported body can reference a private static member omitted from the
        // nominal body. Complete its reserved slot before finalizing imports, since
        // saving it can discover both further declarations and imported packages.
        while (!preSavedDecls.isEmpty()) {
            let pending = preSavedDecls.toArray()
            sort(pending, by: { a: Decl, b: Decl => declKeyToIndex[a].compare(declKeyToIndex[b]) })
            for (decl in pending) {
                let _ = GetDeclIndex(decl)
            }
        }
        MarkImplicitExportOfImportSpec(pkg)
    }

    public func AST2FB(pkg: Package): Array<UInt8> {

        let importsVec = builder.CreateVectorOffsets(packageNameOffsets)
        let filesVec = builder.CreateVectorOffsets(allFiles)
        let fileImportsVec = builder.CreateVectorOffsets(allFileImports)
        let typesVec = builder.CreateVectorOffsets(allTypes)
        let declsVec = builder.CreateVectorOffsets(allDecls)
        let exprsVec = builder.CreateVectorOffsets(allExprs)
        let fileInfoVec = builder.CreateVectorOffsets(allFileInfo)
        // Canonicalize at the serialization boundary so discovery-map keys cannot affect CJO bytes.
        let orderedDependentStdPkgs = ArrayList<String>()
        for (dependentStdPkg in pkg.GetAllDependentStdPkgs()) {
            orderedDependentStdPkgs.add(dependentStdPkg)
        }
        sort(orderedDependentStdPkgs)
        let dependentStdPkgs = CreateStringVector(orderedDependentStdPkgs)
        let options = CreateCompilationOptions()
        let version = builder.CreateString(CANGJIE_VERSION)
        let fullPkgName = builder.CreateString(pkg.fullPackageName)
        let pkgDepInfo = builder.CreateString(packageDepInfo)
        let hasModuleName = pkg.TestAttr(Attribute.TOOL_ADD) && !pkg.files.isEmpty() &&
            !pkg.files[0].decls.isEmpty()
        let moduleName = builder.CreateString(if (hasModuleName) { pkg.files[0].decls[0].moduleName } else { "" })
        let packageKind = if (pkg.isMacroPackage) {
            1u8
        } else if (pkg.TestAttr(Attribute.TOOL_ADD)) {
            2u8
        } else if (pkg.TestAttr(Attribute.MOCK_SUPPORTED)) {
            3u8
        } else {
            0u8
        }
        let cjoVersion = CjoVersionBytes()

        // The incremental driver also publishes its cached signature CJO.
        let hashes = ExportHashes(pkg, packageKind)
        let bytes = ArrayList<UInt8>(16)
        AppendU64(bytes, hashes.signatureHash)
        AppendU64(bytes, hashes.exportBodyHash)
        builder.StartTable(18)
        builder.AddStruct(17, bytes, 8)
        builder.AddOffset(16, options)
        builder.AddOffset(15, dependentStdPkgs)
        builder.AddOffset(14, fileInfoVec)
        builder.AddOffset(13, moduleName)
        builder.AddU8(12, PackageAccess(pkg.accessible))
        builder.AddU8(11, packageKind)
        builder.AddOffset(9, exprsVec)
        builder.AddOffset(8, declsVec)
        builder.AddOffset(7, typesVec)
        builder.AddOffset(6, fileImportsVec)
        builder.AddOffset(5, filesVec)
        builder.AddOffset(4, importsVec)
        builder.AddOffset(3, pkgDepInfo)
        builder.AddOffset(2, fullPkgName)
        builder.AddStruct(1, cjoVersion, 1)
        builder.AddOffset(0, version)
        let root = builder.EndTable()
        builder.Finish(root, CJO_FILE_IDENTIFIER)
        return builder.GetBufferArray()
    }

    // ASTWriter.cpp:907-930 ASTWriterImpl::SaveFileInfo.
    private func SaveFileInfo(file: File): Unit {
        if (fileIdToIndex.contains(file.begin.fileID)) {
            return
        }
        let fileIndex = UInt32(allFiles.size + 1)
        let filePath = if (saveFileWithAbsPath || serializingCommon) {
            file.filePath
        } else {
            FileUtil.JoinPath(file.curPackage.getOrThrow().fullPackageName, FileUtil.GetFileName(file.filePath))
        }
        allFiles.add(builder.CreateString(filePath))
        fileIdToIndex[file.begin.fileID] = (0u32, fileIndex)
        let begin = PositionBytes(file.begin)
        let end = PositionBytes(file.end)
        let feature = if (let Some(fd) <- file.feature) { SaveFeaturesDirective(fd) } else { 0u32 }
        allFileInfo.add(CreateFileInfo(builder, UInt32(file.begin.fileID), begin, end, feature))
    }

    // ASTWriter.cpp:911-919 CreateFeatureId.
    private func SaveFeatureId(featureId: FeatureId): FlatBufferOffset {
        let identifiers = ArrayList<String>()
        for (identifier in featureId.identifiers) {
            identifiers.add(identifier.Val())
        }
        return CreateFeatureId(builder, builder.CreateVectorOfStrings(identifiers))
    }

    // ASTWriter.cpp:921-930 SaveFeaturesDirective.
    private func SaveFeaturesDirective(fd: FeaturesDirective): FlatBufferOffset {
        let features = ArrayList<FlatBufferOffset>()
        for (featureId in fd.featuresSet.getOrThrow().content) {
            features.add(SaveFeatureId(featureId))
        }
        let featuresSet = CreateFeaturesSet(builder, builder.CreateVectorOffsets(features))
        return CreateFeaturesDirective(builder, featuresSet)
    }

    private func SaveFileImports(file: File): FlatBufferOffset {
        let specs = ArrayList<FlatBufferOffset>()
        for (importSpec in file.imports) {
            if (importSpec.IsImportMulti()) {
                continue
            }
            specs.add(SaveImportSpec(importSpec, importSpec.content))
            if (importSpec.IsReExport()) {
                let _ = SavePackageName(cjoManager.GetPackageNameByImport(importSpec))
            }
        }
        let specsVec = builder.CreateVectorOffsets(specs)
        builder.StartTable(1)
        builder.AddOffset(0, specsVec)
        return builder.EndTable()
    }

    // ASTWriter.cpp:961-965 GetFileIndex.
    func GetFileIndex(fileId: UInt64): (UInt32, UInt32) {
        if (fileId == 0u64) {
            if (let Some(index) <- syntheticFileIndex) { return index }
        }
        if (hasLastFileIdHit && lastFileId == fileId) {
            return lastFileIndex
        }
        if (let Some(index) <- fileIdToIndex.get(fileId)) {
            hasLastFileIdHit = true
            lastFileId = fileId
            lastFileIndex = index
            return index
        }
        // Misses are never memoized: SaveDecl may bind this fileId later.
        return (0u32, 0u32)
    }

    func SaveImportSpec(importSpec: ImportSpec, content: ImportContent): FlatBufferOffset {
        let prefixes = CreateStringVector(content.prefixPaths)
        let identifier = builder.CreateString(content.identifier.Val())
        let alias = builder.CreateString(content.aliasName.Val())
        let begin = PositionBytes(importSpec.begin)
        let end = PositionBytes(importSpec.end)
        let dependency = if (importSpec.implicitDependencyPackage.isEmpty()) { 0u32 } else {
            builder.CreateString(importSpec.implicitDependencyPackage)
        }
        builder.StartTable(13)
        builder.AddOffset(12, dependency)
        builder.AddBool(11, importSpec.hidesFromNameLookup)
        builder.AddBool(10, importSpec.isCompilerInjectedImport)
        builder.AddBool(9, importSpec.TestAttr(Attribute.IMPLICIT_ADD), defaultValue: false)
        builder.AddBool(8, importSpec.withImplicitExport, defaultValue: true)
        builder.AddBool(7, content.hasDoubleColon)
        builder.AddBool(6, content.isDecl)
        builder.AddU8(5, ImportAccessModifier(importSpec))
        builder.AddOffset(4, alias)
        builder.AddOffset(3, identifier)
        builder.AddOffset(2, prefixes)
        builder.AddStruct(1, end, 4)
        builder.AddStruct(0, begin, 4)
        return builder.EndTable()
    }

    // ASTWriter.cpp:157-160 IsExternalNorminalDecl.
    private func IsExternalNorminalDecl(decl: Decl): Bool {
        return decl.IsNominalDecl() && decl.linkage != Linkage.INTERNAL
    }

    // ASTWriter.cpp:162-175 ShouldAlwaysExport.
    private func ShouldAlwaysExport(decl: Decl): Bool {
        if (decl.IsCommonMatchedWithSpecific()) {
            return false
        }
        return decl.IsExportedDecl() || decl.TestAttr(Attribute.IMPLICIT_USED) ||
            (decl.TestAttr(Attribute.GLOBAL) && decl.linkage != Linkage.INTERNAL) ||
            (serializingCommon && decl.astKind == ASTKind.EXTEND_DECL)
    }

    // ASTWriter.cpp:183-199 CollectBodyToQueue.
    private func CollectBodyToQueue(decl: Decl, searchingQueue: ArrayList<Decl>): Unit {
        var nodeToBeWalk: Option<Node> = None
        if (let Some(vd) <- (decl as VarDecl)) {
            if (let Some(initializer) <- vd.initializer) {
                nodeToBeWalk = Some(initializer)
            }
        } else if (let Some(fd) <- (decl as FuncDecl)) {
            if (let Some(body) <- fd.funcBody.getOrThrow().body) {
                nodeToBeWalk = Some(body)
            }
        }
        if (let Some(root) <- nodeToBeWalk) {
            let walker = Walker(root, visitPre: { node: Node =>
                if (let Some(target) <- node.GetTarget()) {
                    if (!target.TestAttr(Attribute.IMPORTED) && target.TestAttr(Attribute.GLOBAL)) {
                        searchingQueue.add(target)
                    }
                }
                return VisitAction.WALK_CHILDREN
            })
            let _ = walker.Walk()
        }
    }

    // ASTWriter.cpp:213-238 CollectFullExportParamDecl.
    private func CollectFullExportParamDecl(
        fullExportDecls: ArrayList<Decl>, fd: FuncDecl, searchingQueue: ArrayList<Decl>
    ): Unit {
        if (!Ty.IsTyCorrect(fd.GetTy())) {
            return
        }
        let funcBody = fd.funcBody.getOrThrow()
        CJC_ASSERT(!funcBody.paramLists.isEmpty())
        let fullExport = !fd.IsCommonMatchedWithSpecific() && ShouldSaveFunctionBody(funcBody, Some(fd))
        if (fullExport) {
            fullExportDecls.add(fd)
            CollectBodyToQueue(fd, searchingQueue)
        }
        for (param in funcBody.paramLists[0].params) {
            if (let Some(desugarDecl) <- param.desugarDecl) {
                if (let Some(defaultBody) <- desugarDecl.funcBody) {
                    if (!ShouldSaveFunctionBody(defaultBody, Some(desugarDecl))) { continue }
                    fullExportDecls.add(desugarDecl)
                    CollectBodyToQueue(desugarDecl, searchingQueue)
                }
            }
        }
    }

    // ASTWriter.cpp:408-417 CollectAnnotations.
    private func CollectAnnotations(decl: Decl, fullExportExprs: ArrayList<Expr>): Unit {
        if (let Some(classDecl) <- (decl as ClassDecl)) {
            for (annotation in classDecl.annotations) {
                if (annotation.astKind == ASTKind.ANNOTATION && !annotation.args.isEmpty()) {
                    fullExportExprs.add(annotation.args[0].expr.getOrThrow())
                }
            }
        }
    }

    // ASTWriter.cpp:419-427 CollectMembers.
    private func CollectMembers(decl: Decl, searchingQueue: ArrayList<Decl>): Unit {
        for (member in decl.GetMemberDecls()) {
            if (member.linkage != Linkage.INTERNAL || IsGenericInCommonSerialization(member)) {
                searchingQueue.add(member)
            }
        }
    }

    // Mirror C++ ASTWriter AppendDecl (Modules/ASTSerialization/ASTWriter.cpp:99-120): a MainDecl/MacroDecl is exported
    // through its desugared FuncDecl; a VarWithPatternDecl is exported as the VarDecls of its pattern; the synthesized
    // `$mainInvoke` function is not exported; everything else is exported as-is.
    private func AppendDecl(decl: Decl, out: ArrayList<Decl>): Unit {
        if (let Some(mainDecl) <- (decl as MainDecl)) {
            if (let Some(desugar) <- mainDecl.desugarDecl) {
                out.add(desugar)
                return
            }
        } else if (let Some(macroDecl) <- (decl as MacroDecl)) {
            if (let Some(desugar) <- macroDecl.desugarDecl) {
                out.add(desugar)
                return
            }
        } else if (let Some(vpd) <- (decl as VarWithPatternDecl)) {
            if (let Some(pattern) <- vpd.irrefutablePattern) {
                let walker = Walker(pattern, visitPre: { node: Node =>
                    if (node.astKind == ASTKind.VAR_DECL) {
                        if (let Some(varDecl) <- (node as VarDecl)) {
                            out.add(varDecl)
                        }
                    }
                    return VisitAction.WALK_CHILDREN
                })
                let _ = walker.Walk()
            }
            return
        } else if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (funcDecl.identifier.Val() != MAIN_INVOKE) {
                out.add(decl)
            }
            return
        }
        out.add(decl)
    }

    // ASTWriter.cpp:629-644 ASTWriterImpl::NeedToExportDecl.
    private func NeedToExportDecl(decl: Decl): Bool {
        if (decl.doNotExport || decl.astKind == ASTKind.GLOBAL_ASM_DECL) {
            return false
        }
        let canSkip = !exportForIncr && !ShouldAlwaysExport(decl) &&
            (!topLevelDecls.contains(decl) || decl.linkage == Linkage.INTERNAL) &&
            CanSkip4CJMP(decl, serializingCommon)
        if (canSkip) {
            return false
        }
        return true
    }

    func GetDeclIndex(decl: Decl): UInt32 {
        if (decl.fullPackageName.isEmpty()) {
            decl.fullPackageName = currentPackageName
            exportIdsPreparedFor = None
        }
        let key: Node = decl
        if (let Some(existing) <- declKeyToIndex.get(key)) {
            // Hot hit path (every reference to an already-saved decl): no attribute/set probes.
            if (preSavedDecls.contains(decl)) {
                SaveDecl(decl, existing, IsTopLevelForSave(decl))
            }
            return existing
        }
        let next = UInt32(allDecls.size + 1)
        declKeyToIndex[key] = next
        allDecls.add(0u32)
        SaveDecl(decl, next, IsTopLevelForSave(decl))
        return next
    }

    private func IsTopLevelForSave(decl: Decl): Bool {
        let isGlobal = decl.TestAttr(Attribute.GLOBAL) && !decl.TestAttr(Attribute.HAS_INITIAL)
        return isGlobal || topLevelDecls.contains(decl)
    }

    func PreSaveDecl(decl: Decl): UInt32 {
        let key: Node = decl
        if (let Some(existing) <- declKeyToIndex.get(key)) {
            return existing
        }
        let next = UInt32(allDecls.size + 1)
        declKeyToIndex[key] = next
        allDecls.add(0u32)
        preSavedDecls.add(decl)
        return next
    }

    // ASTWriter.cpp:1610-1613 PlannedToBeSerialized.
    private func PlannedToBeSerialized(decl: Decl): Bool {
        return declKeyToIndex.contains(decl)
    }

    // ASTWriter.cpp:1592-1618 (6e306d76) CollectInitializationDependencies.
    func CollectInitializationDependencies(decl: Decl, visited: HashSet<Decl>): ArrayList<FlatBufferOffset> {
        if (visited.contains(decl)) {
            return ArrayList<FlatBufferOffset>()
        }
        visited.add(decl)

        let dependencies = ArrayList<FlatBufferOffset>()
        for (dependencyOpt in decl.dependencies) {
            let dependency = dependencyOpt.getOrThrow()
            if (visited.contains(dependency)) {
                continue
            }
            if (PlannedToBeSerialized(dependency)) {
                visited.add(dependency)
                dependencies.add(CreateFullIdForDecl(dependency))
            } else {
                for (transitiveFullId in CollectInitializationDependencies(dependency, visited)) {
                    dependencies.add(transitiveFullId)
                }
            }
        }
        return dependencies
    }

    func GetFileIndexInPkg(file: File, pkg: Package): UInt32 {
        if (let Some(indexes) <- packageFileIndexes.get(pkg)) {
            return indexes.get(file) ?? 0u32
        }
        let indexes = HashMap<Node, UInt32>()
        for (index in 0..pkg.files.size) {
            let member = pkg.files[index]
            if (!indexes.contains(member)) { indexes[member] = UInt32(index) }
        }
        packageFileIndexes[pkg] = indexes
        return indexes.get(file) ?? 0u32
    }
}
