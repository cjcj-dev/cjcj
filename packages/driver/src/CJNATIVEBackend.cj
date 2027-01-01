package cjcj::driver

import std.collection.*
import cjcj::incremental_compilation.{AtomicCopyFileToCache, CGUObjectCachePath, CGUPendingEntry,
    CommitPendingCGUEntries, ShouldUseCGUObjectCache}
import cjcj::option.{ResolveTieredLlcOptFlag, ResolveTieredPassPipeline}
import cjcj::utils.CJC_ASSERT_WITH_MSG

private func BackendPassPipeline(opts: DriverOptions): String {
    if (opts.IsLTOEnabled()) {
        return if (opts.IsFullLTOEnabled()) { "cangjie-lto-prelink" } else { "cangjie-thinlto-prelink" }
    }
    let items = ArrayList<String>()
    OPTSetOptimizationLevelOptions({ option => items.add(option) }, opts)
    OPTSetNewPassManagerOptions({ option =>
        items.add(if (option.startsWith("-")) { option[1..] } else { option })
    }, opts)
    return String.join(items.toArray(), delimiter: ",")
}

public class CJNATIVEBackend <: Backend {
    private var optPath: String = ""
    private var llcPath: String = ""
    private var passPluginPath: String = ""

    public init(job: Job, driverOptions: DriverOptions, driver: Driver) {
        super(job, driverOptions, driver)
    }

    protected override func GenerateToolChain(): Bool {
        if (driverOptions.target.IsWasm()) {
            TC = Wasm_CJNATIVE(driver, driverOptions, backendCmds)
            return true
        }
        if (driverOptions.target.os == OSType.LINUX) {
            if (driverOptions.target.env == EnvironmentType.OHOS) {
                TC = Ohos_CJNATIVE(driver, driverOptions, backendCmds)
                return true
            }
            if (driverOptions.target.env == EnvironmentType.ANDROID) {
                TC = Android_CJNATIVE(driver, driverOptions, backendCmds)
                return true
            }
            if (driverOptions.target.env == EnvironmentType.GNU ||
                driverOptions.target.env == EnvironmentType.NOT_AVAILABLE) {
                TC = Linux_CJNATIVE(driver, driverOptions, backendCmds)
                return true
            }
            eprintln("error: Unsupported Environment Type: ${driverOptions.target.EnvironmentToString()}")
            return false
        }
        if (driverOptions.target.os == OSType.WINDOWS) {
            if (driverOptions.target.env == EnvironmentType.GNU) {
                TC = MinGW_CJNATIVE(driver, driverOptions, backendCmds)
                return true
            }
            eprintln("error: Unsupported Environment Type: ${driverOptions.target.EnvironmentToString()}")
            return false
        }
        if (driverOptions.target.os == OSType.DARWIN) {
            TC = Darwin_CJNATIVE(driver, driverOptions, backendCmds)
            return true
        }
        if (driverOptions.target.os == OSType.IOS) {
            TC = IOS_CJNATIVE(driver, driverOptions, backendCmds)
            return true
        }
        eprintln("error: Unsupported OS Type: ${driverOptions.target.OSTypeToString()}")
        return false
    }

    protected override func PrepareDependencyPath(): Bool {
        let needsCompilerTools = !driverOptions.bcInputFiles.isEmpty() ||
            driverOptions.frontendOutputFiles.any({ file => !driver.streamObjects.contains(file.filePath) })
        if (needsCompilerTools && !ResolveCompilerTools()) { return false }
        if (let Some(toolChain) <- TC) {
            return toolChain.PrepareDependencyPath()
        }
        return false
    }

    private func ResolveCompilerTools(): Bool {
        let cjnativeBinSearchPaths = ArrayList<String>()
        if (driverOptions.environment.cangjieHome.hasValue) {
            cjnativeBinSearchPaths.add(FileUtil.JoinPath(driverOptions.environment.cangjieHome.value,
                "third_party/llvm/bin"))
        }
        cjnativeBinSearchPaths.add(FileUtil.JoinPath(driver.cangjieHome, "third_party/llvm/bin"))
        optPath = FileUtil.FindProgramByName(ToolName(ToolID.OPT), cjnativeBinSearchPaths.toArray())
        if (optPath.isEmpty()) {
            eprintln("error: not found `opt` in the Cangjie installation, CANGJIE_HOME")
            return false
        }
        llcPath = FileUtil.FindProgramByName(ToolName(ToolID.LLC), cjnativeBinSearchPaths.toArray())
        if (llcPath.isEmpty()) {
            eprintln("error: not found `llc` in the Cangjie installation, CANGJIE_HOME")
            return false
        }
        let llvmHome = if (driverOptions.environment.cangjieHome.hasValue) {
            driverOptions.environment.cangjieHome.value
        } else {
            driver.cangjieHome
        }
        passPluginPath = FileUtil.JoinPath(llvmHome, "third_party/llvm/lib/" + GetPassPluginFileName(HostOS()))
        if (!FileUtil.FileExist(passPluginPath)) {
            eprintln("error: not found Cangjie LLVM pass plugin: ${passPluginPath}")
            return false
        }
        return true
    }

    protected override func ProcessGeneration(): Bool {
        CJC_ASSERT_WITH_MSG(!(driverOptions.frontendOutputFiles.isEmpty() && driverOptions.inputObjs.isEmpty()),
            "non-compiled file found!")
        let bitCodeFiles = GetFrontendOutputs()
        if (driverOptions.incrementalCompileNoChange) {
            return ProcessGenerationOfIncrementalNoChangeCompile(bitCodeFiles)
        }
        return ProcessGenerationOfNormalCompile(bitCodeFiles)
    }

    private func GenerateCJNativeBaseTool(toolPath: String): Tool {
        let tool = Tool(toolPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(toolPath), "../lib"))
        return tool
    }

    private func GetFrontendOutputs(): ArrayList<TempFileInfo> {
        let bitCodeFiles = ArrayList<TempFileInfo>()
        for (frontendOutput in driverOptions.frontendOutputFiles) {
            bitCodeFiles.add(frontendOutput)
        }
        for (bcFile in driverOptions.bcInputFiles) {
            let filename = FileUtil.GetFileNameWithoutExtension(bcFile)
            bitCodeFiles.add(TempFileInfo(fileName: filename, filePath: bcFile, rawPath: bcFile, isForeignInput: true))
        }
        return bitCodeFiles
    }

    private func GenerateCacheCopyTool(files: ArrayList<TempFileInfo>, extension: String): Unit {
        let batch = ArrayList<Tool>()
        for (file in files) {
            if (file.isForeignInput) {
                continue
            }
            let srcFile = file.filePath
            let destFile = driverOptions.GetHashedObjFileName(FileUtil.GetFileNameWithoutExtension(srcFile)) + extension
            let tool = Tool("CacheCopy", ToolType.INTERNAL_IMPLEMENTED, driverOptions.environment.allVariables)
            tool.AppendArg(srcFile)
            tool.AppendArg(destFile)
            batch.add(tool)
        }
        backendCmds.add(batch)
    }

    private func ProcessGenerationOfNormalCompile(bitCodeFiles: ArrayList<TempFileInfo>): Bool {
        if (driverOptions.IsLTOEnabled() && driverOptions.enIncrementalCompilation) {
            GenerateCacheCopyTool(bitCodeFiles, ".bc")
        }
        if (driverOptions.IsLTOEnabled()) {
            let frontendOutputFiles = ArrayList<TempFileInfo>()
            let preprocessedFiles = ArrayList<TempFileInfo>()
            for (fileInfo in bitCodeFiles) {
                if (fileInfo.isFrontendOutput) {
                    frontendOutputFiles.add(fileInfo)
                } else {
                    preprocessedFiles.add(fileInfo)
                }
            }
            let processedFrontendFiles = GeneratePreprocessTools(frontendOutputFiles)
            for (fileInfo in processedFrontendFiles) {
                preprocessedFiles.add(fileInfo)
            }
            // C++: src/Driver/Backend/CJNATIVEBackend.cpp:164-168
            // Default LTO staticlib stops after opt, except iOS --lto-staticlib-format=native.
            if (driverOptions.outputMode == OutputMode.STATIC_LIB &&
                !(driverOptions.ShouldEmitStaticLibInLTO() && driverOptions.target.os == OSType.IOS)) {
                TC?.WarnUnusedLinkerInputs()
                return true
            }
            if (let Some(toolChain) <- TC) {
                return toolChain.ProcessGeneration(preprocessedFiles)
            }
            return false
        }
        let objFiles = ArrayList<TempFileInfo>()
        let bcPathToObjPath = HashMap<String, String>(bitCodeFiles.size)
        if (driver.streamObjects.isEmpty()) {
            let planned = PlanObjects(bitCodeFiles)
            for (i in 0..bitCodeFiles.size) {
                objFiles.add(planned[i])
                bcPathToObjPath[bitCodeFiles[i].filePath] = planned[i].filePath
            }
        } else {
            // Foreign bitcode and any unstreamed frontend output still need opt and llc.
            // Preserve input order when merging those objects with the finalized ones.
            let unstreamed = ArrayList<TempFileInfo>()
            for (file in bitCodeFiles) {
                if (!driver.streamObjects.contains(file.filePath)) {
                    unstreamed.add(file)
                }
            }
            let planned = if (unstreamed.isEmpty()) { unstreamed } else { PlanObjects(unstreamed) }
            var next = 0
            for (file in bitCodeFiles) {
                if (let Some(streamedObject) <- driver.streamObjects.get(file.filePath)) {
                    objFiles.add(streamedObject)
                } else {
                    objFiles.add(planned[next])
                    bcPathToObjPath[file.filePath] = planned[next].filePath
                    next++
                }
            }
        }
        if (driverOptions.enIncrementalCompilation) { GenerateObjectCacheCopies(objFiles, bcPathToObjPath) }
        if (let Some(toolChain) <- TC) {
            return toolChain.ProcessGeneration(objFiles)
        }
        return false
    }

    private func GenerateObjectCacheCopies(objFiles: ArrayList<TempFileInfo>,
        bcPathToObjPath: HashMap<String, String>): Unit {
        var nonForeignObjCount: Int64 = 0
        for (objFile in objFiles) {
            if (!objFile.isForeignInput) {
                nonForeignObjCount++
            }
        }
        // Only `--output-type=obj` merges partitions into one cached pkg.o; multi-object
        // builds (`staticlib`, `exe`, `dylib`) cache each partition object directly.
        let mergesPartitions = driverOptions.outputMode == OutputMode.OBJ &&
            ((driverOptions.aggressiveParallelCompile.hasValue &&
                driverOptions.aggressiveParallelCompile.value > 1u64) ||
                (driverOptions.adaptiveOptimizedAPC && nonForeignObjCount > 1))
        let batch = ArrayList<Tool>()
        for (objFile in objFiles) {
            let srcFile = objFile.filePath
            let destFile = driverOptions.GetHashedObjFileName(FileUtil.GetFileNameWithoutExtension(srcFile)) + ".o"
            if (mergesPartitions) {
                let isParallelCompileObjFile = { =>
                    let fileName = FileUtil.GetFileNameWithoutExtension(srcFile)
                    let extension = FileUtil.GetFileExtension(srcFile)
                    if (let Some(posOfHyphen) <- fileName.indexOf("-")) {
                        let parallelId = fileName[0..posOfHyphen]
                        var hasNonDigit = false
                        for (byte in parallelId.toArray()) {
                            if (byte < b'0' || byte > b'9') {
                                hasNonDigit = true
                            }
                        }
                        extension == "o" && !hasNonDigit
                    } else {
                        false
                    }
                }
                if (isParallelCompileObjFile()) {
                    continue
                }
            }
            let tool = Tool("CacheCopy", ToolType.INTERNAL_IMPLEMENTED, driverOptions.environment.allVariables)
            tool.AppendArg(srcFile)
            tool.AppendArg(destFile)
            batch.add(tool)
        }
        AppendPendingCGUObjectCacheCopies(bcPathToObjPath, batch)
        if (!batch.isEmpty()) {
            backendCmds.add(batch)
        }
    }

    internal func AppendPendingCGUObjectCacheCopies(bcPathToObjPath: HashMap<String, String>,
        batch: ArrayList<Tool>): Unit {
        if (!ShouldUseCGUObjectCache(driverOptions) || driver.pendingCGUObjects.isEmpty()) {
            return
        }
        let matchedEntries = ArrayList<CGUPendingEntry>()
        for (entry in driver.pendingCGUObjects) {
            let objPath = bcPathToObjPath.get(entry.bcFilePath) ?? continue
            if (let Some(hash) <- entry.hash) {
                let cachePath = CGUObjectCachePath(driverOptions, entry.pkgName, entry.cguIdx, hash)
                let srcPath = objPath
                let copyTool = Tool("CGUCacheStore", driverOptions.environment.allVariables,
                    { => AtomicCopyFileToCache(srcPath, cachePath) })
                batch.add(copyTool)
            }
            matchedEntries.add(entry)
        }
        if (!matchedEntries.isEmpty()) {
            let opts = driverOptions
            let commitBatch = ArrayList<Tool>()
            let commitTool = Tool("CommitCGUCache", driverOptions.environment.allVariables,
                { => CommitPendingCGUEntries(opts, matchedEntries) })
            commitBatch.add(commitTool)
            if (!batch.isEmpty()) {
                backendCmds.add(batch.clone())
                batch.clear()
            }
            backendCmds.add(commitBatch)
        }
    }

    private func PlanObjects(bitCodeFiles: ArrayList<TempFileInfo>): ArrayList<TempFileInfo> {
        let preprocessedFiles = GeneratePreprocessTools(bitCodeFiles)
        if (driverOptions.saveTemps) {
            let _ = GenerateCompileTool(preprocessedFiles, emitAssembly: true)
        }
        let objFiles = GenerateCompileTool(preprocessedFiles)
        ChainCompileAfterPreprocess(driverOptions.saveTemps)
        return objFiles
    }

    private func ProcessGenerationOfIncrementalNoChangeCompile(bitCodeFiles: ArrayList<TempFileInfo>): Bool {
        let tempBitCodeFiles = ArrayList<TempFileInfo>()
        for (file in bitCodeFiles) {
            tempBitCodeFiles.add(TempFileInfo(fileName: file.fileName, filePath: file.filePath, rawPath: file.rawPath,
                isFrontendOutput: file.isFrontendOutput, isForeignInput: file.isForeignInput,
                isPartitionOutput: file.isPartitionOutput))
        }
        if (driverOptions.IsLTOEnabled()) {
            let frontendInputs = ArrayList<TempFileInfo>()
            let preprocessedFiles = ArrayList<TempFileInfo>()
            for (file in tempBitCodeFiles) {
                if (file.isForeignInput) {
                    preprocessedFiles.add(file)
                } else {
                    var tempFile = file
                    let cachedFile = driverOptions.GetHashedObjFileName(FileUtil.GetFileNameWithoutExtension(file.fileName)) + ".bc"
                    tempFile.filePath = cachedFile
                    tempFile.rawPath = cachedFile
                    frontendInputs.add(tempFile)
                }
            }
            let processedFrontendFiles = GeneratePreprocessTools(frontendInputs)
            for (file in processedFrontendFiles) {
                preprocessedFiles.add(file)
            }
            // C++: src/Driver/Backend/CJNATIVEBackend.cpp:228-231
            if (driverOptions.outputMode == OutputMode.STATIC_LIB &&
                !(driverOptions.ShouldEmitStaticLibInLTO() && driverOptions.target.os == OSType.IOS)) {
                TC?.WarnUnusedLinkerInputs()
                return true
            }
            if (let Some(toolChain) <- TC) {
                return toolChain.ProcessGeneration(preprocessedFiles)
            }
            return false
        }
        let foreignBitCodeFiles = ArrayList<TempFileInfo>()
        for (file in tempBitCodeFiles) {
            if (file.isForeignInput) {
                foreignBitCodeFiles.add(file)
            }
        }
        let foreignObjects = if (foreignBitCodeFiles.isEmpty()) {
            foreignBitCodeFiles
        } else {
            PlanObjects(foreignBitCodeFiles)
        }
        var foreignIdx: Int64 = 0
        var fileIdx: Int64 = 0
        while (fileIdx < tempBitCodeFiles.size) {
            var file = tempBitCodeFiles[fileIdx]
            if (file.isForeignInput) {
                tempBitCodeFiles[fileIdx] = foreignObjects[foreignIdx]
                foreignIdx++
            } else {
                let objFile = driverOptions.GetHashedObjFileName(file.fileName) + ".o"
                if (!FileUtil.FileExist(objFile)) {
                    eprintln("error: The cache directory is incomplete.")
                    return false
                }
                file.filePath = objFile
                tempBitCodeFiles[fileIdx] = file
            }
            fileIdx++
        }
        if (let Some(toolChain) <- TC) {
            return toolChain.ProcessGeneration(tempBitCodeFiles)
        }
        return false
    }

    // llc_i only reads opt_i's output, so a partition's llc can start without waiting for the other opts.
    private func ChainCompileAfterPreprocess(saveAssembly: Bool): Unit {
        let compileBatch = backendCmds.remove(at: backendCmds.size - 1)
        let assemblyBatch = if (saveAssembly) {
            backendCmds.remove(at: backendCmds.size - 1)
        } else {
            ToolBatch()
        }
        let preprocessBatch = backendCmds[backendCmds.size - 1]
        for (idx in 0..preprocessBatch.size) {
            preprocessBatch[idx].successors.add(compileBatch[idx])
            // Both consumers read the immutable opt output and own different output files.
            if (saveAssembly) {
                preprocessBatch[idx].successors.add(assemblyBatch[idx])
            }
        }
    }

    private func GeneratePreprocessTools(bitCodeFiles: ArrayList<TempFileInfo>): ArrayList<TempFileInfo> {
        let outputFiles = ArrayList<TempFileInfo>()
        let batch = ArrayList<Tool>()
        for (bitCodeFile in bitCodeFiles) {
            let tool = GenerateCJNativeBaseTool(optPath)
            tool.AppendArg("-load-pass-plugin=" + passPluginPath)
            tool.AppendArg(bitCodeFile.filePath)
            let basePipeline = BackendPassPipeline(driverOptions)
            let passPipeline = ResolveTieredPassPipeline(driverOptions, bitCodeFile.cguOptTier, basePipeline)
            let prepare = if (driverOptions.sampleProfileFile.isEmpty()) { "" } else { "cj-prepare-sample-profile," }
            tool.AppendArg("-passes=" + prepare + passPipeline)
            // The in-process backend derives this from the same pipeline name.
            if (passPipeline.startsWith("cangjie-os") || passPipeline.startsWith("cangjie-oz")) {
                tool.AppendArg("-enable-merge-functions")
            }
            OPTSetOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetVerifyOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetTripleOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetTargetCPUOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetTargetFeaturesOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetCodeObfuscationOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetLTOOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetPgoOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetTransparentOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            // Native LTO archives are produced downstream by lld + ar; opt output is temporary.
            let kind = if (driverOptions.IsLTOEnabled() && driverOptions.outputMode == OutputMode.STATIC_LIB &&
                !driverOptions.ShouldEmitStaticLibInLTO()) {
                TempFileKind.O_OPT_BC
            } else {
                TempFileKind.T_OPT_BC
            }
            var optBcFileInfo = TempFileManager.Instance().CreateNewFileInfo(bitCodeFile, kind)
            optBcFileInfo.cguOptTier = bitCodeFile.cguOptTier
            tool.AppendArg("-o")
            tool.AppendArg(optBcFileInfo.filePath)
            outputFiles.add(optBcFileInfo)
            batch.add(tool)
        }
        backendCmds.add(batch)
        return outputFiles
    }

    private func GenerateCompileTool(bitCodeFiles: ArrayList<TempFileInfo>, emitAssembly!: Bool = false): ArrayList<TempFileInfo> {
        let outputFiles = ArrayList<TempFileInfo>()
        let batch = ArrayList<Tool>()
        for (bitCodeFile in bitCodeFiles) {
            let tool = GenerateCJNativeBaseTool(llcPath)
            tool.AppendArg(bitCodeFile.filePath)
            LLCSetOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            LLCSetTripleOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            LLCSetOptimizationLevelOptions({ option: String =>
                tool.AppendArg(ResolveTieredLlcOptFlag(driverOptions, bitCodeFile.cguOptTier, option))
            }, driverOptions)
            LLCSetTransparentOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            tool.AppendArg(if (emitAssembly) { "--filetype=asm" } else { "--filetype=obj" })
            let fileKind = if (emitAssembly) { TempFileKind.T_ASM } else { TempFileKind.T_OBJ }
            var fileInfo = TempFileManager.Instance().CreateNewFileInfo(bitCodeFile, fileKind)
            if (bitCodeFile.isForeignInput && driver.streamObjects.contains(fileInfo.filePath)) {
                // A foreign .bc may have the same basename as a finalized frontend object.
                fileInfo.filePath = TempFileManager.Instance().CreateUniqueTempFileInfo(fileKind,
                    stem: fileInfo.fileName).filePath
            }
            tool.AppendArg("-o")
            tool.AppendArg(fileInfo.filePath)
            outputFiles.add(fileInfo)
            batch.add(tool)
        }
        backendCmds.add(batch)
        return outputFiles
    }
}
