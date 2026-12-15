package cjcj::driver

import std.collection.*
import cjcj::incremental_compilation.{CGUObjectCachePath, CGUObjectManifestPath, CGUPendingBatch,
    CGUPendingBatchPath, CGUPendingEntry}
import cjcj::utils.{CJC_ASSERT_WITH_MSG, ConcurrencyBudget, ProfileRecorder}

private func BackendPassPipeline(opts: DriverOptions): String {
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
        return true
    }

    // Plan on the frontend thread: only immutable tool arguments are shared
    // with a worker. No worker allocates paths in the temporary file manager.
    func StartBitcode(file: TempFileInfo): Bool {
        if (optPath.isEmpty() && !ResolveCompilerTools()) { return false }
        let inputs = ArrayList<TempFileInfo>()
        inputs.add(file)
        let objects = PlanObjects(inputs)
        let commands = backendCmds.remove(at: backendCmds.size - 1)
        let verbose = driverOptions.enableVerbose
        if (driver.streamTimer.isNone()) {
            driver.streamTimer = Some(ProfileRecorder("Main Stage", "Stream opt+llc"))
        }
        driver.streamWorkers.add(ConcurrencyBudget.Get().SpawnUnbudgeted({ =>
            ownerJob.ExecuteBatch(commands, verbose)
        }))
        driver.streamObjects[file.filePath] = objects[0]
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
                return true
            }
            if (let Some(toolChain) <- TC) {
                return toolChain.ProcessGeneration(preprocessedFiles)
            }
            return false
        }
        let objFiles = ArrayList<TempFileInfo>()
        if (driver.streamObjects.isEmpty()) {
            objFiles.add(all: PlanObjects(bitCodeFiles))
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
                    next++
                }
            }
        }
        if (driverOptions.enIncrementalCompilation) { GenerateObjectCacheCopies(objFiles) }
        if (let Some(toolChain) <- TC) {
            return toolChain.ProcessGeneration(objFiles)
        }
        return false
    }

    private func GenerateObjectCacheCopies(objFiles: ArrayList<TempFileInfo>): Unit {
        var nonForeignObjCount: Int64 = 0
        for (objFile in objFiles) {
            if (!objFile.isForeignInput) {
                nonForeignObjCount++
            }
        }
        let hasParallelModules = (driverOptions.aggressiveParallelCompile.hasValue &&
            driverOptions.aggressiveParallelCompile.value > 1u64) ||
            (driverOptions.adaptiveOptimizedAPC && nonForeignObjCount > 1)
        let batch = ArrayList<Tool>()
        for (objFile in objFiles) {
            let srcFile = objFile.filePath
            let destFile = driverOptions.GetHashedObjFileName(FileUtil.GetFileNameWithoutExtension(srcFile)) + ".o"
            if (hasParallelModules) {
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
        AppendPendingCGUObjectCacheCopies(objFiles, batch)
        if (!batch.isEmpty()) {
            backendCmds.add(batch)
        }
    }

    private func AppendPendingCGUObjectCacheCopies(objFiles: ArrayList<TempFileInfo>,
        batch: ArrayList<Tool>): Unit {
        let pendingPath = CGUPendingBatchPath(driverOptions)
        if (!FileUtil.FileExist(pendingPath)) { return }
        let pending = match (CGUPendingBatch.Read(pendingPath)) {
            case Some(p) => p
            case None => return
        }
        if (pending.entries.isEmpty()) { return }
        let byStem = HashMap<String, CGUPendingEntry>(pending.entries.size)
        for (entry in pending.entries) { byStem[entry.stem] = entry }
        let copiedEntries = ArrayList<CGUPendingEntry>()
        for (objFile in objFiles) {
            if (objFile.isForeignInput || driver.streamObjects.contains(objFile.filePath)) {
                continue
            }
            let stem = FileUtil.GetFileNameWithoutExtension(objFile.filePath)
            if (let Some(entry) <- byStem.get(stem)) {
                let cachePath = CGUObjectCachePath(driverOptions, entry.pkgName, entry.cguIdx, entry.hash)
                let copyTool = Tool("CGUCacheStore", ToolType.INTERNAL_IMPLEMENTED,
                    driverOptions.environment.allVariables)
                copyTool.AppendArg(objFile.filePath)
                copyTool.AppendArg(cachePath)
                batch.add(copyTool)
                copiedEntries.add(entry)
            }
        }
        if (!copiedEntries.isEmpty()) {
            let commitBatch = ArrayList<Tool>()
            let commitTool = Tool("CommitCGUCache", ToolType.INTERNAL_IMPLEMENTED,
                driverOptions.environment.allVariables)
            commitTool.AppendArg(pendingPath)
            let manifestByPkg = HashMap<String, String>()
            for (entry in copiedEntries) {
                if (!manifestByPkg.contains(entry.pkgName)) {
                    manifestByPkg[entry.pkgName] = CGUObjectManifestPath(driverOptions, entry.pkgName)
                    commitTool.AppendArg(entry.pkgName)
                    commitTool.AppendArg(manifestByPkg[entry.pkgName])
                }
                if (let Some(oldHash) <- entry.oldHash && oldHash != entry.hash) {
                    commitTool.AppendArg("--remove-old")
                    commitTool.AppendArg(CGUObjectCachePath(driverOptions, entry.pkgName, entry.cguIdx, oldHash))
                }
            }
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
                isFrontendOutput: file.isFrontendOutput, isForeignInput: file.isForeignInput))
        }
        if (driverOptions.IsLTOEnabled()) {
            let inputs = ArrayList<TempFileInfo>()
            for (file in tempBitCodeFiles) {
                var tempFile = file
                if (!file.isForeignInput) {
                    let cachedFile = driverOptions.GetHashedObjFileName(FileUtil.GetFileNameWithoutExtension(file.fileName)) + ".bc"
                    tempFile.filePath = cachedFile
                    tempFile.rawPath = cachedFile
                }
                inputs.add(tempFile)
            }
            let preprocessedFiles = GeneratePreprocessTools(inputs)
            // C++: src/Driver/Backend/CJNATIVEBackend.cpp:228-231
            if (driverOptions.outputMode == OutputMode.STATIC_LIB &&
                !(driverOptions.ShouldEmitStaticLibInLTO() && driverOptions.target.os == OSType.IOS)) {
                return true
            }
            if (let Some(toolChain) <- TC) {
                return toolChain.ProcessGeneration(preprocessedFiles)
            }
            return false
        }
        var fileIdx: Int64 = 0
        while (fileIdx < tempBitCodeFiles.size) {
            var file = tempBitCodeFiles[fileIdx]
            let objFile = driverOptions.GetHashedObjFileName(file.fileName) + ".o"
            if (!FileUtil.FileExist(objFile)) {
                eprintln("error: The cache directory is incomplete.")
                return false
            }
            file.filePath = objFile
            tempBitCodeFiles[fileIdx] = file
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
            tool.AppendArg(bitCodeFile.filePath)
            tool.AppendArg("-passes=" + BackendPassPipeline(driverOptions))
            OPTSetOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetVerifyOptions({ option: String => tool.AppendArg(option) }, driverOptions)
            OPTSetTripleOptions({ option: String => tool.AppendArg(option) }, driverOptions)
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
            let optBcFileInfo = TempFileManager.Instance().CreateNewFileInfo(bitCodeFile, kind)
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
            LLCSetOptimizationLevelOptions({ option: String => tool.AppendArg(option) }, driverOptions)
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
