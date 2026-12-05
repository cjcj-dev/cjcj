package cjcj::frontend_tool

import std.collection.*
import cjcj::basic.Errorln
@When[os == "Windows"]
import cjcj::basic.StringConvertor
import cjcj::codegen.{getZExtValue, LLVMContextHandle, LLVMGetMDNodeOperands,
    LLVMGetNamedMetadataOperandValues, LLVMParseIRFile}
import cjcj::frontend.*
import cjcj::incremental_compilation.{CachedMangleMap, CompilationCache, DeleteRecompiledNodesInCHIROptEffectMap,
    DeleteRemovedNodesInCHIROptEffectMap, IncreKind, IncreResult, IncrementalScopeAnalysis,
    IncrementalScopeAnalysisArgs, MergeCHIROptEffectMap, VarInitDepMap, VirtualWrapperDepMap}
import cjcj::sema.{CollectChangedStructTypes, CollectCompilerAddedDeclUsage, CollectRemovedMangles,
    CollectRemovedManglesForReCompile, MarkIncrementalCheckForCtor}
import cjcj::sema.Desugar.HandleCtorForIncr
import cjcj::utils.IncrementalCompilationLogger
import cjcj::utils.{CJC_ABORT, CJC_ASSERT}
import cjcj::option.OutputMode
import cjcj::option.TempFileInfo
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
            if (!options.pluginPaths.isEmpty()) {
                kind = IncreKind.ROLLBACK
                diag.Warn(DiagCategory.OTHER, DEFAULT_POSITION,
                    "`--incremental-compile` is incompatible with `--plugin` and will be ignored.")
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
                if (!CheckCachedBitcodeInfo(packageValue.fullPackageName, options)) {
                    increRes.kind = IncreKind.ROLLBACK
                } else {
                    for (mangle in increRes.deletedMangleNames) { cacheMangles.incrRemovedDecls.add(mangle) }
                }
            }
            if (increRes.kind == IncreKind.NO_CHANGE) {
                for (srcPkg in sourcePackages) { options.UpdateCachedDirName(srcPkg.fullPackageName) }
                if (options.aggressiveParallelCompileSplitNum.hasValue &&
                    !CheckCachedBitcodeInfo(packageValue.fullPackageName, options)) {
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
            for (srcPkg in core.GetSourcePackages()) {
                srcPkg.EnableAttr(Attribute.INCRE_COMPILE)
                HandleCtorForIncr(srcPkg, core.mangledName2DeclMap, core.cachedInfo.semaInfo)
                for (mangle in core.importManager.getOrThrow().LoadCachedTypeForPackage(srcPkg, core.mangledName2DeclMap)) {
                    cacheMangles.incrRemovedDecls.add(mangle)
                }
            }
            MarkIncrementalCheckForCtor(declsToBeReCompiled)
            let visit = { decl: Decl =>
                if (!decl.IsNominalDecl() && decl.astKind != ASTKind.PROP_DECL) {
                    decl.EnableAttr(Attribute.IS_CHECK_VISITED)
                    decl.EnableAttr(Attribute.INITIALIZED)
                    decl.EnableAttr(Attribute.INITIALIZATION_CHECKED)
                    decl.EnableAttr(Attribute.INCRE_COMPILE)
                }
                if (let Some(funcDecl) <- (decl as FuncDecl)) {
                    if (let Some(funcBody) <- funcDecl.funcBody) {
                        funcBody.body = None
                        return
                    }
                }
                if (let Some(varDecl) <- (decl as VarDecl)) {
                    if (varDecl.initializer.isNone()) { return }
                    varDecl.EnableAttr(Attribute.DEFAULT)
                    if (HasSimpleInitialiser(varDecl)) { varDecl.DisableAttr(Attribute.IS_CHECK_VISITED) }
                }
            }
            for ((_, decl) in core.mangledName2DeclMap) {
                if (!decl.toBeCompiled && !IsInDeclWithAttribute(decl, Attribute.GENERIC) &&
                    Ty.IsTyCorrect(decl.GetTy()) &&
                    (decl.astKind != ASTKind.FUNC_DECL || !decl.TestAttr(Attribute.DEFAULT))) {
                    visit(decl)
                }
            }
            let ret = super.PerformSema()
            return ret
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
        let ret = super.PerformGenericInstantiation()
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
        UpdateCHIROptEffectMap()
        if (kind == IncreKind.ROLLBACK) {
            core.cachedInfo.virtualFuncDep.clear()
            for ((raw, wrap) in core.chirInfo.curVirtFuncWrapDep) { core.cachedInfo.virtualFuncDep[raw] = wrap }
            core.cachedInfo.ccOutFuncs.clear()
            for (raw in core.chirInfo.ccOutFuncsRawMangle) { core.cachedInfo.ccOutFuncs.add(raw) }
            core.cachedInfo.varInitDepMap.clear()
            for ((raw, wrap) in core.chirInfo.varInitDepMap) { core.cachedInfo.varInitDepMap[raw] = wrap }
        } else if (kind == IncreKind.INCR) {
            for ((raw, _) in core.chirInfo.delVirtFuncWrapForIncr) { core.cachedInfo.virtualFuncDep.remove(raw) }
            for ((raw, wrap) in core.chirInfo.curVirtFuncWrapDep) { core.cachedInfo.virtualFuncDep[raw] = wrap }
            for (raw in rawIncrRemovedDecls) { core.cachedInfo.varInitDepMap.remove(raw) }
            for ((raw, wrap) in core.chirInfo.varInitDepMap) { core.cachedInfo.varInitDepMap[raw] = wrap }
            for (raw in core.chirInfo.ccOutFuncsRawMangle) { core.cachedInfo.ccOutFuncs.add(raw) }
        }
        for (pkg in core.GetSourcePackages()) { CollectCompilerAddedDeclUsage(pkg, core.cachedInfo.semaInfo) }
    }

    private func UpdateCHIROptEffectMap(): Unit {
        DeleteRemovedNodesInCHIROptEffectMap(rawIncrRemovedDecls, core.cachedInfo.chirOptInfo)
        DeleteRecompiledNodesInCHIROptEffectMap(declsToBeReCompiled, core.cachedInfo.chirOptInfo)
        MergeCHIROptEffectMap(core.chirInfo.optEffectMap, core.cachedInfo.chirOptInfo,
            core.rawMangleName2DeclMap)
    }

    public override func PerformCHIRCompilation(): Bool {
        let recorder = ProfileRecorder("Main Stage", "CHIR")
        try {
            if (kind == IncreKind.NO_CHANGE || kind == IncreKind.EMPTY_PKG) {
                return true
            }
            let ret = super.PerformCHIRCompilation()
            for (ty in core.chirInfo.ccTys) { changedTypes.add(ty) }
            if (kind == IncreKind.INCR) {
                UpdateIncrRemovedDeclsForVirtualFuncDep(cacheMangles, rawIncrRemovedDecls,
                    core.cachedInfo.virtualFuncDep, core.chirInfo.delVirtFuncWrapForIncr)
                UpdateIncrRemovedDeclsForVarInitDep(cacheMangles, rawIncrRemovedDecls,
                    core.cachedInfo.varInitDepMap)
            }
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
        for (fileName in core.cachedInfo.bitcodeFilesName) {
            let cachePath = invocation.globalOptions.GenerateCachedPathNameForCodeGen(fileName, ".bc")
            let bcFileInfo = TempFileInfo(fileName: fileName, filePath: cachePath, isFrontendOutput: true)
            invocation.globalOptions.frontendOutputFiles.add(bcFileInfo)
        }
    }

}

private func HasSimpleInitialiser(decl: VarDecl): Bool {
    if (let None <- decl.initializer) { return false }
    let initializer = decl.initializer.getOrThrow()
    if (initializer.astKind == ASTKind.LIT_CONST_EXPR) {
        let lit = (initializer as LitConstExpr).getOrThrow()
        return lit.kind != LitConstKind.JSTRING && lit.kind != LitConstKind.UNIT
    }
    return false
}

private func UpdateIncrRemovedDeclsForVirtualFuncDep(cacheMangles: CachedMangleMap,
    rawIncrRemovedDecls: ArrayList<String>, virtualFuncDep: VirtualWrapperDepMap,
    delVirtFuncWrapForIncr: VirtualWrapperDepMap): Unit {
    let logger = IncrementalCompilationLogger.GetInstance()
    for (delRaw in rawIncrRemovedDecls) {
        if (let Some(mangle) <- virtualFuncDep.get(delRaw)) {
            logger.LogLn("[delVirDep][remove] raw: " + delRaw + " mg: " + mangle)
            cacheMangles.incrRemovedDecls.add(mangle)
        }
    }
    for ((delRaw, del) in delVirtFuncWrapForIncr) {
        logger.LogLn("[delVirDep][change] raw: " + delRaw + " mg: " + del)
        cacheMangles.incrRemovedDecls.add(del)
    }
}

private func UpdateIncrRemovedDeclsForVarInitDep(cacheMangles: CachedMangleMap,
    rawIncrRemovedDecls: ArrayList<String>, varInitDepMap: VarInitDepMap): Unit {
    let logger = IncrementalCompilationLogger.GetInstance()
    for (delRaw in rawIncrRemovedDecls) {
        if (let Some(mangle) <- varInitDepMap.get(delRaw)) {
            logger.LogLn("[delVarInitDep][remove] raw: " + delRaw + " mg: " + mangle)
            cacheMangles.incrRemovedDecls.add(mangle)
        }
    }
}

private func GetCachedSplitNum(cachedCodeGenPath: String): (Option<UInt64>, Option<UInt64>) {
    var splitNum: Option<UInt64> = None
    var apcSplitNum: Option<UInt64> = None
    @When[os == "Windows"]
    let tempPath = StringConvertor.NormalizeStringToUTF8(cachedCodeGenPath)
    @When[os == "Windows"]
    let path = if (let Some(value) <- tempPath) {
        value
    } else {
        CJC_ASSERT(false)
        cachedCodeGenPath
    }
    @When[os != "Windows"]
    let path = cachedCodeGenPath
    try (context = LLVMContextHandle.Create()) {
        let parseResult = LLVMParseIRFile(context, path, name: path)
        if (!parseResult.ok) {
            Errorln("Illegal cached codegen info detected during incremental compilation.")
            return (splitNum, apcSplitNum)
        }
        try (module = parseResult.module) {
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "splitNum")) {
                let operands = LLVMGetMDNodeOperands(mdNode)
                splitNum = getZExtValue(operands[0])
            }
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "apcSplitNum")) {
                let operands = LLVMGetMDNodeOperands(mdNode)
                apcSplitNum = getZExtValue(operands[0])
            }
        }
    }
    return (splitNum, apcSplitNum)
}

private func CheckCachedBitcode(packageName: String, splitNum: UInt64, globalOp: GlobalOptions): Bool {
    if (splitNum == 0u64) {
        return false
    }
    var i = 0u64
    while (i < splitNum) {
        let cachedBcPath = globalOp.GenerateCachedPathNameForCodeGen(
            i.toString() + "-" + packageName, "_cache.bc")
        if (!FileUtil.FileExist(cachedBcPath)) {
            IncrementalCompilationLogger.GetInstance().LogLn(
                "the cached bitcode file is lost." + cachedBcPath + " index " + i.toString())
            return false
        }
        i++
    }
    return true
}

private func CheckCachedBitcodeInfo(packageName: String, options: GlobalOptions): Bool {
    let cgCachePath = options.GenerateCachedPathNameForCodeGen(packageName, ".cgCache")
    if (!FileUtil.FileExist(cgCachePath)) {
        IncrementalCompilationLogger.GetInstance().LogLn(
            "load cached codegen info failed, roll back to full compilation")
        return false
    }
    let (splitNum, cachedAPCSplitNum) = GetCachedSplitNum(cgCachePath)
    if (splitNum.isNone()) {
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
    let bcCachedGood = CheckCachedBitcode(packageName, splitNum.getOrThrow(), options)
    if (!bcCachedGood) {
        IncrementalCompilationLogger.GetInstance().LogLn(
            "load cached bitcode file failed, roll back to full compilation")
        return false
    }
    return true
}

private func CheckCachedObjFile(options: GlobalOptions, cachedInfo: CompilationCache): Bool {
    let logger = IncrementalCompilationLogger.GetInstance()
    for (fileName in cachedInfo.bitcodeFilesName) {
        let objFile = options.GetHashedObjFileName(fileName) + ".o"
        if (!FileUtil.FileExist(objFile)) {
            logger.LogLn("cached obj file not exist, roll back to full compilation")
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
