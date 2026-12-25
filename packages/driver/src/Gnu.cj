package cjcj::driver

import std.collection.*

private func LinkStaticLibrary(tool: Tool, lib: String): Unit {
    tool.AppendArg("--whole-archive")
    tool.AppendArg(lib)
    tool.AppendArg("--no-whole-archive")
}

private func RenderSymbolLocalizationFile(symbols: ArrayList<String>): String {
    let builder = StringBuilder()
    for (symbol in symbols) {
        builder.append(symbol)
        builder.append("\n")
    }
    return builder.toString()
}

public open class Gnu <: ToolChain {
    protected var ldPath: String = ""
    protected var arPath: String = ""
    protected var objcopyPath: String = ""
    // Optional bundled llvm-ar (empty when the installation has none); see UsesBundledArchiver.
    protected var llvmArPath: String = ""
    protected let gccExecCrtFilePair: (String, String) = ("crtbegin.o", "crtend.o")
    protected let gccSharedCrtFilePair: (String, String) = ("crtbeginS.o", "crtendS.o")

    public init(driver: Driver, driverOptions: DriverOptions, backendCmds: ArrayList<ToolBatch>) {
        super(driver, driverOptions, backendCmds)
    }

    public open override func InitializeLibraryPaths(): Unit {
        for (path in driverOptions.toolChainPaths) {
            AddCRuntimeLibraryPath(path)
        }
        AddCRuntimeLibraryPaths()
        AddSystemLibraryPaths()
    }

    protected open func AddCRuntimeLibraryPaths(): Unit {
        let archFolderName = GetArchFolderName(driverOptions.target.arch)
        AddCRuntimeLibraryPath(FileUtil.JoinPath(driverOptions.sysroot, archFolderName))
        AddCRuntimeLibraryPath(FileUtil.JoinPath(FileUtil.JoinPath(driverOptions.sysroot, "usr"), archFolderName))
        AddCRuntimeLibraryPath(FileUtil.JoinPath(driverOptions.sysroot, "lib"))
        AddCRuntimeLibraryPath(FileUtil.JoinPath(FileUtil.JoinPath(driverOptions.sysroot, "usr"), "lib"))
        let libPath = FileUtil.JoinPath(driverOptions.sysroot, "lib")
        for (directory in FileUtil.GetDirectories(libPath)) {
            if (IsPossibleMatchingTripleName(driverOptions.target, directory.name)) {
                AddCRuntimeLibraryPath(directory.path)
            }
        }
        let usrLibPath = FileUtil.JoinPath(FileUtil.JoinPath(driverOptions.sysroot, "usr"), "lib")
        for (directory in FileUtil.GetDirectories(usrLibPath)) {
            if (IsPossibleMatchingTripleName(driverOptions.target, directory.name)) {
                AddCRuntimeLibraryPath(directory.path)
            }
        }
    }

    protected open func AddSystemLibraryPaths(): Unit {
        AddLibraryPaths(driverOptions.environment.libraryPaths)
    }

    public open override func PrepareDependencyPath(): Bool {
        let toolPrefix = if (driverOptions.IsCrossCompiling()) { driverOptions.target.GetEffectiveTripleString() + "-" } else { "" }
        objcopyPath = FindCangjieLLVMToolPath(ToolName(ToolID.LLVM_OBJCOPY))
        if (objcopyPath.isEmpty()) {
            return false
        }
        llvmArPath = FindOptionalCangjieLLVMToolPath(ToolName(ToolID.LLVM_AR))
        let userToolDirAr = FindToolInToolchainDirs(toolPrefix + ToolName(ToolID.AR))
        if (!userToolDirAr.isEmpty()) {
            arPath = userToolDirAr
        } else if (!llvmArPath.isEmpty()) {
            arPath = llvmArPath
        } else {
            arPath = FindUserToolPath(toolPrefix + ToolName(ToolID.AR))
        }
        if (arPath.isEmpty()) {
            return false
        }
        if (driverOptions.IsLTOEnabled() || driverOptions.EnableHwAsan()) {
            ldPath = FindCangjieLLVMToolPath(ToolName(ToolID.LLD))
        } else {
            let userToolDirLd = FindToolInToolchainDirs(toolPrefix + ToolName(ToolID.LD))
            if (!userToolDirLd.isEmpty()) {
                ldPath = userToolDirLd
            } else {
                ldPath = FindOptionalCangjieLLVMToolPath(ToolName(ToolID.LLD))
                if (ldPath.isEmpty()) {
                    ldPath = FindUserToolPath(toolPrefix + ToolName(ToolID.LD))
                }
            }
        }
        if (ldPath.isEmpty()) {
            return false
        }
        return true
    }

    public open override func ProcessGeneration(input: ArrayList<TempFileInfo>): Bool {
        var codegenOutputBCNum: Int64 = 0
        for (obj in input) {
            if (!obj.isForeignInput) {
                codegenOutputBCNum++
            }
        }
        // Only `--output-type=obj` needs a relocatable merge into one `.o`. Archives,
        // executables, and shared libraries consume partition objects directly (hidden
        // cross-partition symbols, WeakODR+COMDAT for cross-package generics, and
        // partition anchor cycles preserve archive extraction equivalence without `ld -r`).
        if (codegenOutputBCNum > 1 && driverOptions.outputMode == OutputMode.OBJ) {
            return PerformPartialLinkAndContinue(input)
        }
        return FinishGeneration(input)
    }

    protected func FinishGeneration(objFiles: ArrayList<TempFileInfo>): Bool {
        if (driverOptions.outputMode == OutputMode.STATIC_LIB) {
            return GenerateArchiveTool(objFiles)
        }
        if (driverOptions.outputMode == OutputMode.OBJ) {
            GenerateObjTool(objFiles)
            return true
        }
        return GenerateLinking(objFiles)
    }

    protected func PerformPartialLinkAndContinue(objFiles: ArrayList<TempFileInfo>): Bool {
        let packageNames = ArrayList<String>()
        let packageModules = ArrayList<ArrayList<TempFileInfo>>()
        let foreignInputs = ArrayList<TempFileInfo>()
        for (objFile in objFiles) {
            if (objFile.isForeignInput) {
                foreignInputs.add(objFile)
                continue
            }
            let fileName = FileUtil.GetFileNameWithoutExtension(objFile.filePath)
            let pkgName = if (objFile.isPartitionOutput) { StripPartitionPrefix(fileName) } else { fileName }
            var groupIndex: Int64 = -1
            var idx: Int64 = 0
            while (idx < packageNames.size) {
                if (packageNames[idx] == pkgName) {
                    groupIndex = idx
                    break
                }
                idx++
            }
            if (groupIndex < 0) {
                packageNames.add(pkgName)
                let group = ArrayList<TempFileInfo>()
                group.add(objFile)
                packageModules.add(group)
            } else {
                packageModules[groupIndex].add(objFile)
            }
        }

        let processedObjFiles = ArrayList<TempFileInfo>()
        let packageRoots = ToolBatch()
        var groupIdx: Int64 = 0
        while (groupIdx < packageNames.size) {
            if (!PartialLinkOnePackage(packageNames[groupIdx], packageModules[groupIdx], processedObjFiles,
                packageRoots)) {
                return false
            }
            groupIdx++
        }
        if (!packageRoots.isEmpty()) { backendCmds.add(packageRoots) }
        for (foreignInput in foreignInputs) {
            processedObjFiles.add(foreignInput)
        }
        return FinishGeneration(processedObjFiles)
    }

    protected func PartialLinkOnePackage(
        pkgName: String,
        modules: ArrayList<TempFileInfo>,
        processedObjFiles: ArrayList<TempFileInfo>,
        packageRoots: ToolBatch
    ): Bool {
        if (modules.isEmpty()) {
            return true
        }
        let chain = ToolBatch()
        let dirPath = FileUtil.GetDirPath(modules[0].filePath)
        let outputFile = FileUtil.JoinPath(dirPath, pkgName + ".o")
        let outputDir = FileUtil.GetAbsPath(FileUtil.GetDirPath(outputFile)) ?? FileUtil.GetDirPath(outputFile)
        let symbolFile = FileUtil.JoinPath(outputDir, pkgName + ".__symbols")
        let symbolsToLocalize = if (let Some(perPkgSymbols) <- driverOptions.symbolsNeedLocalizedPerPkg.get(pkgName)) {
            perPkgSymbols
        } else {
            driverOptions.symbolsNeedLocalized
        }
        if (!FileUtil.WriteToFile(symbolFile, RenderSymbolLocalizationFile(symbolsToLocalize))) {
            eprintln("error: failed to write symbol localization list: " + symbolFile)
            return false
        }
        let needsPartialLink = !(modules.size == 1 && modules[0].filePath == outputFile)
        // llvm-objcopy rejects --localize-symbols for Wasm objects.
        let needsLocalization = !symbolsToLocalize.isEmpty() && !driverOptions.target.IsWasm()
        if (needsLocalization && objcopyPath.isEmpty()) {
            eprintln("error: not found `objcopy` in search paths. You may add search path by `-B` option.")
            return false
        }
        // When both steps run, `ld -r` writes a registered temporary and llvm-objcopy creates the
        // package object from it. Rewriting ld's output in place makes llvm-objcopy rename its
        // result over an existing file, and ext4 (auto_da_alloc) flushes the whole object at
        // such a replacing rename; on a busy disk that blocks the package tail. The package
        // object keeps its path, bytes and the mode objcopy copies from ld's fresh output.
        let linkOutput = if (needsPartialLink && needsLocalization) {
            try {
                TempFileManager.Instance().CreateUniqueTempFileInfo(TempFileKind.T_OBJ).filePath
            } catch (e: Exception) {
                eprintln("error: failed to create partial-link temporary: " + e.message)
                return false
            }
        } else {
            outputFile
        }
        if (needsPartialLink) {
            let tool = Tool(ldPath, ToolType.BACKEND, driverOptions.environment.allVariables)
            if (FileUtil.GetFileName(ldPath).contains("lld")) {
                tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(ldPath), "../lib"))
            }
            tool.AppendArg("-o")
            tool.AppendArg(linkOutput)
            tool.AppendArg("-r")
            for (module in modules) {
                tool.AppendArg(module.filePath)
            }
            chain.add(tool)
        }
        if (needsLocalization) {
            let changeSymVis = Tool(objcopyPath, ToolType.BACKEND, driverOptions.environment.allVariables)
            changeSymVis.AppendArg(linkOutput)
            if (linkOutput != outputFile) {
                changeSymVis.AppendArg(outputFile)
            }
            changeSymVis.AppendArg("--localize-symbols=" + symbolFile)
            chain.add(changeSymVis)
            // Drop the partial link as soon as objcopy has read it: its pages are then discarded
            // instead of being written back while the rest of the tail (CacheCopy, ar) runs.
            if (linkOutput != outputFile && !driverOptions.saveTemps) {
                let dropPartial = Tool("RemoveTemporary", ToolType.INTERNAL_IMPLEMENTED,
                    driverOptions.environment.allVariables)
                dropPartial.AppendArg(linkOutput)
                chain.add(dropPartial)
            }
        }

        processedObjFiles.add(TempFileInfo(fileName: FileUtil.GetFileNameWithoutExtension(outputFile),
            filePath: outputFile, rawPath: outputFile, isFrontendOutput: true))
        if (driverOptions.enIncrementalCompilation &&
            ((driverOptions.aggressiveParallelCompile.hasValue &&
                driverOptions.aggressiveParallelCompile.value > 1u64) ||
                (driverOptions.adaptiveOptimizedAPC && modules.size > 1))) {
            let destFile = driverOptions.GetHashedObjFileNameForPackage(pkgName, pkgName) + ".o"
            let cacheCopyTool = Tool("CacheCopy", ToolType.INTERNAL_IMPLEMENTED, driverOptions.environment.allVariables)
            cacheCopyTool.AppendArg(outputFile)
            cacheCopyTool.AppendArg(destFile)
            chain.add(cacheCopyTool)
        }
        if (!chain.isEmpty()) {
            packageRoots.add(chain[0])
            for (idx in 1..chain.size) { chain[idx - 1].successors.add(chain[idx]) }
        }
        return true
    }

    // GNU ar `c` creates the archive, writes a temporary and then copies it into the truncated archive;
    // ext4 flushes such a truncated file when it is closed, which blocks a busy disk. llvm-ar writes a
    // temporary and renames it to the (removed, see PrepareArchiveOutput) archive path. For ELF objects
    // the compiler produced itself both write identical `crD` archives, so only that case switches:
    // native, non-LTO, no -B tool directory, no foreign or user objects. Everything else keeps `ar`.
    protected func UsesBundledArchiver(objFiles: ArrayList<TempFileInfo>): Bool {
        if (llvmArPath.isEmpty() || objFiles.isEmpty() || driverOptions.IsCrossCompiling() ||
            driverOptions.IsLTOEnabled() || !driverOptions.toolChainPaths.isEmpty() ||
            !driverOptions.inputObjs.isEmpty()) {
            return false
        }
        for (objFile in objFiles) {
            if (objFile.isForeignInput) {
                return false
            }
        }
        return true
    }

    protected open func GenerateArchiveTool(objFiles: ArrayList<TempFileInfo>): Bool {
        let archiver = if (UsesBundledArchiver(objFiles)) { llvmArPath } else { arPath }
        let tool = Tool(archiver, ToolType.BACKEND, driverOptions.environment.allVariables)
        if (FileUtil.GetFileName(archiver).contains("llvm-ar")) {
            tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(archiver), "../lib"))
        }
        tool.AppendArg("crD")
        let outputFile = CreateNewFileInfoWrapper(objFiles, TempFileKind.O_STATICLIB).filePath
        if (!PrepareArchiveOutput(outputFile)) {
            return false
        }
        tool.AppendArg(outputFile)
        for (objFile in objFiles) {
            tool.AppendArg(objFile.filePath)
        }
        // User object/archive inputs bypass codegen and package-local partial linking.
        // They must survive both mixed source+object and object-only archive generation.
        for (inputObj in driverOptions.inputObjs) {
            tool.AppendArg(inputObj)
        }
        backendCmds.add(MakeSingleToolBatch(tool))
        return true
    }

    protected open func GenerateLinking(objFiles: ArrayList<TempFileInfo>): Bool {
        let gccCrtFilePair = GetGccCrtFilePair()
        let gccLibPath = GenerateGCCLibPath(gccCrtFilePair)
        if (driverOptions.enableVerbose) {
            println("selected gcc lib path: " + gccLibPath)
        }
        GenerateLinkingTool(objFiles, gccLibPath, gccCrtFilePair)
        return true
    }

    protected open func GenerateGCCLibPath(gccCrtFilePair: (String, String)): String {
        let files = ArrayList<String>()
        if (!gccCrtFilePair[0].isEmpty()) {
            files.add(gccCrtFilePair[0])
        }
        if (!gccCrtFilePair[1].isEmpty()) {
            files.add(gccCrtFilePair[1])
        }
        if (files.isEmpty()) {
            return ""
        }
        let scanner = GCCPathScanner(driverOptions.target, files, GetCRuntimeLibraryPath())
        if (let Some(gccPath) <- scanner.Scan()) {
            return gccPath.libPath
        }
        return ""
    }

    protected func GetGccLibFile(filename: String, gccLibPath: String): String {
        if (filename.isEmpty()) {
            return ""
        }
        if (let Some(crtFile) <- FileUtil.FindFileByName(filename, GetCRuntimeLibraryPath().toArray())) {
            return crtFile
        }
        if (!gccLibPath.isEmpty()) {
            return FileUtil.JoinPath(gccLibPath, filename)
        }
        return filename
    }

    protected open func GetGccCrtFilePair(): (String, String) {
        if (driverOptions.outputMode == OutputMode.EXECUTABLE) {
            return gccExecCrtFilePair
        }
        if (driverOptions.outputMode == OutputMode.SHARED_LIB) {
            return gccSharedCrtFilePair
        }
        return ("", "")
    }

    protected open func GenerateLinkingTool(
        objFiles: ArrayList<TempFileInfo>,
        gccLibPath: String,
        gccCrtFilePair: (String, String)
    ): Unit {
        let _ = objFiles
        let _ = gccLibPath
        let _ = gccCrtFilePair
    }

    protected open func HandleLibrarySearchPaths(tool: Tool): Unit {
        for (path in driverOptions.librarySearchPaths) {
            tool.AppendArg("-L" + path)
        }
        tool.AppendArg("-L" + FileUtil.JoinPath(driver.cangjieHome, "lib"))
        tool.AppendArg("-L" + FileUtil.JoinPath(driver.cangjieHome, "runtime/lib"))
        for (path in GetLibraryPaths()) {
            tool.AppendArg("-L" + path)
        }
    }

    protected open func HandleLibrarySearchPaths(tool: Tool, cangjieLibPath: String): Unit {
        for (path in driverOptions.librarySearchPaths) {
            tool.AppendArg("-L" + path)
        }
        if (driverOptions.EnableSanitizer()) {
            tool.AppendArg("-L" + FileUtil.JoinPath(cangjieLibPath, driverOptions.SanitizerTypeToShortString()))
        }
        tool.AppendArg("-L" + cangjieLibPath)
        let cangjieRuntimeLibPath = FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "runtime/lib"),
            driverOptions.GetCangjieLibTargetPathName())
        if (driverOptions.EnableSanitizer()) {
            tool.AppendArg("-L" + FileUtil.JoinPath(cangjieRuntimeLibPath, driverOptions.SanitizerTypeToShortString()))
        }
        tool.AppendArg("-L" + cangjieRuntimeLibPath)
        for (path in GetLibraryPaths()) {
            tool.AppendArg("-L" + path)
        }
        if (driverOptions.IsCrossCompiling() && !driverOptions.target.IsMinGW()) {
            tool.AppendArg("-rpath-link")
            tool.AppendArg(cangjieRuntimeLibPath)
        }
    }

    protected func SearchClangLibrary(libName: String, libSuffix: String): Option<String> {
        let searchPaths = ArrayList<String>()
        for (path in driverOptions.librarySearchPaths) {
            searchPaths.add(path)
        }
        for (path in GetLibraryPaths()) {
            searchPaths.add(path)
        }
        for (path in GetCRuntimeLibraryPath()) {
            searchPaths.add(path)
        }
        let prefix = "libclang_rt."
        if (let Some(found) <- FileUtil.FindFileByName(prefix + libName + libSuffix, searchPaths.toArray())) {
            return found
        }
        return FileUtil.FindFileByName(prefix + libName + "-" + driverOptions.target.ArchToString() + libSuffix,
            searchPaths.toArray())
    }

    protected open func HandleSanitizerDependencies(tool: Tool): Unit {
        tool.AppendArg("-lpthread")
        tool.AppendArg("-lrt")
        tool.AppendArg("-lm")
        tool.AppendArg("-ldl")
        tool.AppendArg("-lresolv")
        tool.AppendArg("-lgcc_s")
    }

    private func GenericHandleSanitizerRuntime(
        tool: Tool,
        name: String,
        cangjieLibPath: String,
        finalFallback: () -> Unit
    ): Unit {
        if (driverOptions.outputMode != OutputMode.EXECUTABLE) {
            return
        }
        HandleSanitizerDependencies(tool)
        tool.AppendArg("--export-dynamic")
        let staticName = "libclang_rt-" + name + ".a"
        if (let Some(rtLib) <- FileUtil.FindFileByName(staticName, [cangjieLibPath])) {
            LinkStaticLibrary(tool, rtLib)
            return
        }
        if (let Some(rtLib) <- SearchClangLibrary(name, ".a")) {
            LinkStaticLibrary(tool, rtLib)
            return
        }
        if (let Some(preinitLib) <- SearchClangLibrary(name + "-preinit", ".a")) {
            LinkStaticLibrary(tool, preinitLib)
            tool.AppendArg("-lclang_rt." + name)
            return
        }
        finalFallback()
    }

    private func HandleAsanDependencies(tool: Tool, cangjieLibPath: String, gccLibPath: String): Unit {
        GenericHandleSanitizerRuntime(tool, "asan", cangjieLibPath, { =>
            tool.AppendArg(FileUtil.JoinPath(gccLibPath, "libasan_preinit.o"))
            tool.AppendArg("-lasan")
        })
    }

    private func HandleHwasanDependencies(tool: Tool, cangjieLibPath: String): Unit {
        GenericHandleSanitizerRuntime(tool, "hwasan", cangjieLibPath, { =>
            LinkStaticLibrary(tool, "libclang_rt.hwasan-preinit.a")
            tool.AppendArg("-lclang_rt.hwasan")
        })
    }

    private func HandleTsanDependencies(tool: Tool, sanitizerPath: String): Unit {
        // Cangjie TSan must precede the stock archive because it carries the
        // fiber-aware runtime overlay. Packaging has used both the legacy
        // unsuffixed name and the LLVM compiler-rt-style arch-qualified name.
        let arch = driverOptions.target.ArchToString()
        let candidates = [
            "libclang_rt-tsan.a",
            "libclang_rt.tsan_cangjie-" + arch + ".a",
            "libclang_rt.tsan_cangjie.a",
            "libclang_rt.tsan-" + arch + ".a",
            "libclang_rt.tsan.a"
        ]
        let searchPaths = ArrayList<String>()
        searchPaths.add(sanitizerPath)
        for (path in driverOptions.librarySearchPaths) { searchPaths.add(path) }
        for (path in GetLibraryPaths()) { searchPaths.add(path) }
        for (path in GetCRuntimeLibraryPath()) { searchPaths.add(path) }
        for (candidate in candidates) {
            if (let Some(found) <- FileUtil.FindFileByName(candidate, searchPaths.toArray())) {
                LinkStaticLibrary(tool, found)
                return
            }
        }
        // Keep the normal compiler-rt fallback for installations that expose
        // the archive only through the linker search path.
        tool.AppendArg("-lclang_rt.tsan")
    }

    protected func HandleSanitizer(tool: Tool, cangjieLibPath: String, gccLibPath: String): Unit {
        if (!driverOptions.EnableSanitizer()) {
            return
        }
        let sanitizerPath = FileUtil.JoinPath(cangjieLibPath, driverOptions.SanitizerTypeToShortString())
        if (driverOptions.EnableAsan()) {
            HandleAsanDependencies(tool, sanitizerPath, gccLibPath)
        } else if (driverOptions.EnableTsan()) {
            if (driverOptions.outputMode == OutputMode.EXECUTABLE) {
                tool.AppendArg("--export-dynamic")
                HandleTsanDependencies(tool, sanitizerPath)
                HandleSanitizerDependencies(tool)
            }
        } else if (driverOptions.EnableHwAsan()) {
            HandleHwasanDependencies(tool, sanitizerPath)
        }
        tool.AppendArg("--eh-frame-hdr")
    }

    protected func HandleLLVMLinkOptions(
        objFiles: ArrayList<TempFileInfo>,
        gccLibPath: String,
        tool: Tool
    ): Unit {
        let cangjieLibPath = FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "lib"),
            driverOptions.GetCangjieLibTargetPathName())
        HandleLibrarySearchPaths(tool, cangjieLibPath)
        if (!gccLibPath.isEmpty()) {
            tool.AppendArg("-L" + gccLibPath)
        }
        AppendCRuntimeLibrarySearchPaths(tool)
        if (driverOptions.discardEhFrame && driverOptions.target.os != OSType.WINDOWS) {
            tool.AppendArg("-T")
            tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "discard_eh_frame.lds"))
        }
        if (!driverOptions.freestanding) {
            if (driverOptions.target.os == OSType.WINDOWS) {
                if (driverOptions.outputMode == OutputMode.SHARED_LIB) {
                    // Keep the DLL CRT dependency out of common cjstart.o/exe.
                    tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "cjstartdllentry.o"))
                }
            }
            tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "cjstart.o"))
        }
        if (driverOptions.target.env == EnvironmentType.OHOS && driverOptions.enablePgoInstrGen) {
            tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "cjpgo.o"))
        }
        SortInputlibraryFileAndAppend(tool, objFiles)
        if (driverOptions.enablePgoInstrGen) {
            tool.AppendArg("-u")
            tool.AppendArg("__llvm_profile_runtime")
        }
        if (driverOptions.enablePgoInstrGen || driverOptions.enableCoverage) {
            tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, GetClangRTProfileLibraryName()))
        }
        HandleSanitizer(tool, cangjieLibPath, gccLibPath)
        GenerateLinkOptionsOfBuiltinLibs(tool)
        GenerateLinkOptions(tool)
    }

    protected open func AppendCRuntimeLibrarySearchPaths(tool: Tool): Unit {
        let _ = tool
    }

    protected open func GenerateLinkOptions(tool: Tool): Unit {
        let _ = tool
    }

    protected open func GetEmulation(): String {
        if (driverOptions.target.arch == ArchType.X86_64 && driverOptions.target.os == OSType.LINUX) {
            return "elf_x86_64"
        }
        if (driverOptions.target.arch == ArchType.AARCH64 && driverOptions.target.os == OSType.LINUX) {
            return "aarch64linux"
        }
        if (driverOptions.target.arch == ArchType.ARM32) {
            return "armelf_linux_eabi"
        }
        if (driverOptions.target.os == OSType.WINDOWS) {
            return "i386pep"
        }
        return ""
    }
}
