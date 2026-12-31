package cjcj::frontend_tool

import cjcj::basic.Linkage
import cjcj::ast.{Attribute, Decl, IsGlobalOrStaticVar, IterateAllExportableDecls, Package, StructTy}
import std.collection.*
import std.fs.{File, FileInfo, OpenMode}
import cjcj::basic.Errorln
import cjcj::frontend.*
import cjcj::incremental_compilation.{CachedMangleMap, CompilationCache, IncreKind, IncreResult,
    IncrementalScopeAnalysis, IncrementalScopeAnalysisArgs, MergeCHIROptEffectMap, ReadCodeGenSplitCounts}
import cjcj::sema.{CollectChangedStructTypes, CollectCompilerAddedDeclUsage, CollectRemovedMangles,
    CollectRemovedManglesForReCompile}
import cjcj::utils.IncrementalCompilationLogger
import cjcj::utils.{CJC_ABORT, CJC_ASSERT}
import cjcj::option.OutputMode
import cjcj::option.{TempFileInfo, TempFileKind, TempFileManager}
import cjcj::utils.FileUtil
import cjcj::utils.ProfileRecorder

public class IncrementalCompilerInstance <: DefaultCompilerInstance {
    public let cacheMangles: CachedMangleMap = CachedMangleMap()
    public let changedTypes: HashSet<StructTy> = HashSet<StructTy>()
    public mut prop kind: IncreKind {
        get() { return core.kind }
        set(value) { core.kind = value }
    }
    private let declsToBeReCompiled: HashSet<Decl> = HashSet<Decl>()
    private let rawIncrRemovedDecls: ArrayList<String> = ArrayList<String>()

    public init(invocation: CompilerInvocation, diag: DiagnosticEngine) {
        super(invocation, diag)
    }

    public override func InitCompilerInstance(): Bool {
        return core.InitCompilerInstance()
    }

    public override func PerformIncrementalScopeAnalysis(): Bool {
        let recorder = ProfileRecorder("Main Stage", "AST Diff")
        try {
            let sourcePackages = core.GetSourcePackages()
            CJC_ASSERT(sourcePackages.size == 1)
            let packageValue = sourcePackages[0]
            if (!core.CalculateASTCache()) {
                return true
            }
            let options = invocation.globalOptions
            if (!core.pluginsSupportIncremental) {
                kind = IncreKind.ROLLBACK
                core.CacheCompileArgs()
                IncrementalCompilationLogger.GetInstance().LogLn("plugin requested full compilation")
                return true
            }
            if (!core.declsWithDuplicatedRawMangleName.isEmpty()) {
                kind = IncreKind.ROLLBACK
                IncrementalCompilationLogger.GetInstance().LogLn(
                    "illegal source code leads to duplicated raw mangle name, roll back to full compilation")
                return true
            }
            let increRes = IncrementalScopeAnalysis(IncrementalScopeAnalysisArgs(core.rawMangleName2DeclMap,
                core.astCacheInfo, packageValue, options, core.importManager.getOrThrow(), core.cachedInfo, core.fileMap,
                core.directExtends))
            if (increRes.kind == IncreKind.INCR) {
                if (!CheckCachedSplitInfo(packageValue.fullPackageName, options)) {
                    increRes.kind = IncreKind.ROLLBACK
                } else {
                    for (mangle in increRes.deletedMangleNames) { cacheMangles.incrRemovedDecls.add(mangle) }
                }
            }
            if (increRes.kind == IncreKind.NO_CHANGE) {
                for (srcPkg in sourcePackages) { options.UpdateCachedDirName(srcPkg.fullPackageName) }
                if (ShouldSaveCjoForOutputMode() && !PublishedCjoMatchesCache(options, packageValue.fullPackageName)) {
                    IncrementalCompilationLogger.GetInstance().LogLn(
                        "missing or mismatched CJO output, roll back to full compilation")
                    increRes.kind = IncreKind.ROLLBACK
                }
                if (options.aggressiveParallelCompileSplitNum.hasValue &&
                    !CheckCachedSplitInfo(packageValue.fullPackageName, options)) {
                    increRes.kind = IncreKind.ROLLBACK
                }
                if (increRes.kind == IncreKind.NO_CHANGE && !options.IsLTOEnabled() &&
                    !CheckCachedObjFile(options, increRes.cacheInfo)) {
                    increRes.kind = IncreKind.ROLLBACK
                }
                if (increRes.kind == IncreKind.NO_CHANGE && options.IsLTOEnabled() &&
                    !CheckCachedBitcodeInfoForLTO(options, increRes.cacheInfo)) {
                    increRes.kind = IncreKind.ROLLBACK
                }
            }
            increRes.Dump()
            SaveCompilationResult(increRes)
            return true
        } finally {
            recorder.close()
        }
    }

    private func SaveCompilationResult(result: IncreResult): Unit {
        kind = result.kind
        core.rawMangleName2DeclMap = result.mangle2decl
        if (kind == IncreKind.ROLLBACK) { declsToBeReCompiled.clear() }
        if (kind == IncreKind.ROLLBACK || kind == IncreKind.INCR) {
            core.cachedInfo = result.cacheInfo
            core.CacheCompileArgs()
            declsToBeReCompiled.clear()
            for (decl in result.declsToRecompile) { declsToBeReCompiled.add(decl) }
            rawIncrRemovedDecls.clear()
            for (removed in result.deleted) { rawIncrRemovedDecls.add(removed) }
            for ((mangle, decl) in result.mangle2decl) {
                if (!decl.TestAttr(Attribute.IMPORTED) && !core.mangledName2DeclMap.contains(mangle)) {
                    core.mangledName2DeclMap[mangle] = decl
                }
            }
            for (changed in declsToBeReCompiled) {
                if (changed.TestAttr(Attribute.IMPORTED) && (changed.IsFunc() || IsGlobalOrStaticVar(changed))) {
                    cacheMangles.EmplaceImportedInlineDeclPtr(changed)
                } else {
                    CollectRemovedManglesForReCompile(changed, core.cachedInfo.semaInfo,
                        cacheMangles.incrRemovedDecls)
                }
            }
            for (removed in rawIncrRemovedDecls) {
                CollectRemovedMangles(removed, core.cachedInfo.semaInfo, cacheMangles.incrRemovedDecls)
            }
            for (typeMangle in result.reBoxedTypes) {
                CollectRemovedMangles(typeMangle, core.cachedInfo.semaInfo, cacheMangles.incrRemovedDecls)
            }
        } else if (kind == IncreKind.NO_CHANGE) {
            core.cachedInfo.bitcodeFilesName.clear()
            for (fileName in result.cacheInfo.bitcodeFilesName) {
                core.cachedInfo.bitcodeFilesName.add(fileName)
            }
        } else if (kind == IncreKind.INVALID) {
            CJC_ABORT()
        }
    }

    public override func PerformSema(): Bool {
        let recorder = ProfileRecorder("Main Stage", "Semantic")
        try {
            let logger = IncrementalCompilationLogger.GetInstance()
            if (logger.IsEnable()) {
                let message = if (kind == IncreKind.NO_CHANGE) { "no change, skip sema" } else if (
                    kind == IncreKind.ROLLBACK) { "full sema" } else { "incremental sema" }
                logger.LogLn(message)
            }
            if (kind == IncreKind.NO_CHANGE || kind == IncreKind.EMPTY_PKG) {
                return true
            }
            if (kind == IncreKind.ROLLBACK) {
                let ret = super.PerformSema()
                return ret
            }
            // Content-hashed CGU .o reuse emits each CGU cleanly from current CHIR without
            // legacy LLVM bitcode IR surgery. Keep all live AST bodies intact during Sema so
            // dirty CGUs emit complete definitions and deleted decls disappear automatically.
            core.cachedInfo.semaInfo.usages.clear()
            let savedKind = core.kind
            core.kind = IncreKind.ROLLBACK
            try {
                return super.PerformSema()
            } finally {
                core.kind = savedKind
            }
        } finally {
            recorder.close()
        }
    }

    public override func PerformOverflowStrategy(): Bool {
        let recorder = ProfileRecorder("Main Stage", "Overflow Strategy")
        try {
            if (kind == IncreKind.NO_CHANGE || kind == IncreKind.EMPTY_PKG) {
                return true
            }
            let ret = super.PerformOverflowStrategy()
            return ret
        } finally {
            recorder.close()
        }
    }

    public override func PerformDesugarAfterSema(): Bool {
        let recorder = ProfileRecorder("Main Stage", "Desugar after Sema")
        try {
            if (kind == IncreKind.NO_CHANGE || kind == IncreKind.EMPTY_PKG) {
                return true
            }
            let ret = super.PerformDesugarAfterSema()
            return ret
        } finally {
            recorder.close()
        }
    }

    public override func PerformGenericInstantiation(): Bool {
        if (kind == IncreKind.NO_CHANGE || kind == IncreKind.EMPTY_PKG) {
            return true
        }
        let savedKind = core.kind
        if (savedKind == IncreKind.INCR) {
            core.kind = IncreKind.ROLLBACK
        }
        let ret = try {
            super.PerformGenericInstantiation()
        } finally {
            core.kind = savedKind
        }
        if (ret) {
            for (srcPkg in core.GetSourcePackages()) {
                for (ty in CollectChangedStructTypes(srcPkg, declsToBeReCompiled)) { changedTypes.add(ty) }
                IterateAllExportableDecls(srcPkg, { decl =>
                    if (!decl.IsExportedDecl() && decl.linkage == Linkage.EXTERNAL && !decl.mangledName.isEmpty()) {
                        cacheMangles.newExternalDecls.add(decl.mangledName)
                    }
                })
            }
        }
        return ret
    }

    public override func PerformMangling(): Bool {
        if (kind == IncreKind.NO_CHANGE || kind == IncreKind.EMPTY_PKG) {
            return true
        }
        let success = super.PerformMangling()
        if (success) { cacheMangles.UpdateImportedInlineDeclsMangle() }
        return success
    }

    public override func UpdateCachedInfo(): Unit {
        core.UpdateMangleNameForCachedInfo()
        if (kind == IncreKind.ROLLBACK || kind == IncreKind.INCR) {
            core.cachedInfo.chirOptInfo.clear()
            MergeCHIROptEffectMap(core.chirInfo.optEffectMap, core.cachedInfo.chirOptInfo,
                core.rawMangleName2DeclMap)
            core.cachedInfo.virtualFuncDep.clear()
            for ((raw, wrap) in core.chirInfo.curVirtFuncWrapDep) { core.cachedInfo.virtualFuncDep[raw] = wrap }
            core.cachedInfo.ccOutFuncs.clear()
            for (raw in core.chirInfo.ccOutFuncsRawMangle) { core.cachedInfo.ccOutFuncs.add(raw) }
            core.cachedInfo.varInitDepMap.clear()
            for ((raw, wrap) in core.chirInfo.varInitDepMap) { core.cachedInfo.varInitDepMap[raw] = wrap }
        }
        for (pkg in core.GetSourcePackages()) { CollectCompilerAddedDeclUsage(pkg, core.cachedInfo.semaInfo) }
    }

    public override func PerformCHIRCompilation(): Bool {
        let recorder = ProfileRecorder("Main Stage", "CHIR")
        try {
            if (kind == IncreKind.NO_CHANGE || kind == IncreKind.EMPTY_PKG) {
                return true
            }
            let savedKind = core.kind
            if (savedKind == IncreKind.INCR) {
                core.kind = IncreKind.ROLLBACK
            }
            let ret = try {
                super.PerformCHIRCompilation()
            } finally {
                core.kind = savedKind
            }
            for (ty in core.chirInfo.ccTys) { changedTypes.add(ty) }
            return ret
        } finally {
            recorder.close()
        }
    }

    public override func PerformCodeGen(): Bool {
        let recorder = ProfileRecorder("Main Stage", "CodeGen")
        try {
            if (kind == IncreKind.NO_CHANGE) {
                // C++ src/FrontendTool/IncrementalCompilerInstance.cpp:481-488 (7a1666e7).
                LoadCachedCodegenResult()
                for (srcPkg in core.GetSourcePackages()) {
                    invocation.globalOptions.UpdateCachedDirName(srcPkg.fullPackageName)
                }
                return true
            }
            // Invalidate any previous .cachedast before overwriting .bc/.o/.cjo cache
            // artifacts so an aborted codegen or backend run cannot leave stale artifacts
            // paired with old or premature digests.
            if (!core.InvalidateCachedInfoOnDisk()) {
                return false
            }
            // C++ src/FrontendTool/IncrementalCompilerInstance.cpp:490-495 (7a1666e7).
            let ret = CodegenAllPackages(kind == IncreKind.INCR, cachedMangleMap: cacheMangles)
            if (ret && ShouldSaveCjoForOutputMode()) {
                RegisterCjoOutputs(core.GetSourcePackages())
            }
            return ret
        } finally {
            recorder.close()
        }
    }

    private func RegisterCjoOutputs(pkgs: ArrayList<Package>): Unit {
        for (pkg in pkgs) {
            if (pkg.IsEmpty()) {
                continue
            }
            let cjoPath = invocation.globalOptions.GenerateCachedPathName(
                pkg.fullPackageName, SERIALIZED_FILE_EXTENSION)
            invocation.globalOptions.cjoOutputFiles.add(TempFileInfo(
                fileName: FileUtil.ToCjoFileName(pkg.fullPackageName),
                filePath: cjoPath,
                rawPath: cjoPath,
                isFrontendOutput: true))
        }
    }

    public override func PerformCjoSaving(): Bool {
        let logger = IncrementalCompilationLogger.GetInstance()
        if (logger.IsEnable()) {
            let message = if (kind == IncreKind.NO_CHANGE) {
                "no change, skip cjo saving"
            } else if (kind == IncreKind.EMPTY_PKG) {
                "empty pkg, skip cjo saving"
            } else if (invocation.globalOptions.outputMode == OutputMode.CHIR) {
                " chir output mode, skip cjo saving"
            } else {
                "incremental cjo saving"
            }
            logger.LogLn(message)
        }
        if (kind == IncreKind.NO_CHANGE || kind == IncreKind.EMPTY_PKG) {
            return true
        }
        return super.PerformCjoSaving()
    }

    public override func PerformResultsSaving(): Bool {
        let recorder = ProfileRecorder("Main Stage", "Save results")
        try {
            if (kind == IncreKind.NO_CHANGE || kind == IncreKind.EMPTY_PKG) {
                return true
            }
            var ret = true
            for (pkg in core.GetSourcePackages()) {
                if (invocation.globalOptions.outputMode == OutputMode.CHIR) { ret = ret && SaveCjo(pkg) }
                if (ret && !pkg.IsEmpty()) {
                    let cachedCjo = invocation.globalOptions.GenerateCachedPathName(
                        pkg.fullPackageName, SERIALIZED_FILE_EXTENSION)
                    ret = ret && FileUtil.WriteBufferToASTFile(cachedCjo,
                        core.importManager.getOrThrow().ExportASTSignature(pkg))
                }
            }
            return ret
        } finally {
            recorder.close()
        }
    }

    private func LoadCachedCodegenResult(): Unit {
        let files = core.cachedInfo.bitcodeFilesName
        let isPartitionSet = invocation.globalOptions.outputMode != OutputMode.OBJ && files.size > 1
        for (idx in 0..files.size) {
            let fileName = files[idx]
            let cachePath = invocation.globalOptions.GenerateCachedPathNameForCodeGen(fileName, ".bc")
            let bcFileInfo = TempFileInfo(fileName: fileName, filePath: cachePath, isFrontendOutput: true,
                isPartitionOutput: isPartitionSet && fileName.startsWith("${idx}-"))
            invocation.globalOptions.frontendOutputFiles.add(bcFileInfo)
        }
    }

}

// A missing or stale public interface and a damaged cached interface are
// indistinguishable here. Regenerate both instead of publishing unchecked data.
func PublishedCjoMatchesCache(options: GlobalOptions, packageName: String): Bool {
    let cached = options.GenerateCachedPathName(packageName, SERIALIZED_FILE_EXTENSION)
    let published = TempFileManager.Instance().CreateNewFileInfo(
        TempFileInfo(fileName: FileUtil.ToCjoFileName(packageName)), TempFileKind.O_CJO).filePath
    let (ok, bytes, _) = FileUtil.ReadBinaryFileToBuffer(cached)
    if (!ok || bytes.isEmpty()) { return false }
    let (exists, output, _) = FileUtil.ReadBinaryFileToBuffer(published)
    return exists && bytes == output
}

private func GetCachedSplitNum(cachedCodeGenPath: String): (Option<UInt64>, Option<UInt64>) {
    let (splitNum, apcSplitNum) = ReadCodeGenSplitCounts(cachedCodeGenPath)
    if (splitNum.isNone()) {
        Errorln("Illegal cached codegen info detected during incremental compilation.")
    }
    return (splitNum, apcSplitNum)
}

// Validates the CGU split-partition cache (.cgCache). Per-CGU object reuse is
// verified lazily by content hash during CodeGen/backend emission without legacy _cache.bc files.
private func CheckCachedSplitInfo(packageName: String, options: GlobalOptions): Bool {
    let cgCachePath = options.GenerateCachedPathNameForCodeGen(packageName, ".cgCache")
    if (!FileUtil.FileExist(cgCachePath)) {
        IncrementalCompilationLogger.GetInstance().LogLn(
            "load cached codegen info failed, roll back to full compilation")
        return false
    }
    let (splitNum, cachedAPCSplitNum) = GetCachedSplitNum(cgCachePath)
    if (splitNum.isNone() || splitNum.getOrThrow() == 0u64) {
        IncrementalCompilationLogger.GetInstance().LogLn(
            "get cached split num failed, roll back to full compilation")
        return false
    }
    if (options.aggressiveParallelCompileSplitNum.hasValue &&
        (cachedAPCSplitNum.isNone() || cachedAPCSplitNum.getOrThrow() !=
        options.aggressiveParallelCompileSplitNum.value)) {
        IncrementalCompilationLogger.GetInstance().LogLn(
            "cached APC split num changed, roll back to full compilation")
        return false
    }
    return true
}

private func IsReadableCachedObject(path: String): Bool {
    var readable = false
    try {
        if (!FileInfo(path).isRegular()) { return false }
        // Probe a single byte so preflight does not load every object into memory.
        try (file = File(path, OpenMode.Read)) {
            readable = file.read([0u8]) > 0
        }
    } catch (_: Exception) {
        return false
    }
    return readable
}

func CheckCachedObjFile(options: GlobalOptions, cachedInfo: CompilationCache): Bool {
    let logger = IncrementalCompilationLogger.GetInstance()
    for (fileName in cachedInfo.bitcodeFilesName) {
        let objFile = options.GetHashedObjFileName(fileName) + ".o"
        if (!IsReadableCachedObject(objFile)) {
            logger.LogLn("cached object missing, unreadable or empty, roll back to full compilation")
            return false
        }
    }
    return true
}

private func CheckCachedBitcodeInfoForLTO(options: GlobalOptions, cachedInfo: CompilationCache): Bool {
    let logger = IncrementalCompilationLogger.GetInstance()
    for (fileName in cachedInfo.bitcodeFilesName) {
        let objFile = options.GetHashedObjFileName(FileUtil.GetFileNameWithoutExtension(fileName)) + ".bc"
        if (!FileUtil.FileExist(objFile)) {
            logger.LogLn("load cached bitcode file for opt failed, roll back to full compilation")
            return false
        }
    }
    return true
}
