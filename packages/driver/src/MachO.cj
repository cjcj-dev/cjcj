package cjcj::driver

import std.collection.*

private func MachOLibCangjieBaseFormat(pkg: String): Option<String> {
    if (let Some(name) <- StandardLibName(pkg)) {
        if (let Some(pos) <- pkg.indexOf(".")) {
            return "cangjie-" + pkg[0..pos] + "-" + name
        }
        return "cangjie-" + name
    }
    let base = FileUtil.ConvertFilenameToLibCangjieBaseFormat(pkg)
    if (!base.isEmpty()) {
        return base
    }
    return None
}

private func MachOLibCangjieFormat(pkg: String, extension: String): Option<String> {
    if (let Some(base) <- MachOLibCangjieBaseFormat(pkg)) {
        return "lib" + base + extension
    }
    return None
}

private func MachOLTOCStdFFILib(staticLib: String): Option<String> {
    return match (staticLib) {
        case "libcangjie-std-core.a" => "libcangjie-std-coreFFI.a"
        case "libcangjie-std-ast.a" => "libcangjie-std-astFFI.a"
        case "libcangjie-std-convert.a" => "libcangjie-std-convertFFI.a"
        case "libcangjie-std-fs.a" => "libcangjie-std-fsFFI.a"
        case "libcangjie-std-console.a" => "libcangjie-std-envFFI.a"
        case "libcangjie-std-math.a" => "libcangjie-std-mathFFI.a"
        case "libcangjie-std-time.a" => "libcangjie-std-timeFFI.a"
        case "libcangjie-std-posix.a" => "libcangjie-std-posixFFI.a"
        case "libcangjie-std-process.a" => "libcangjie-std-processFFI.a"
        case "libcangjie-std-env.a" => "libcangjie-std-envFFI.a"
        case "libcangjie-std-random.a" => "libcangjie-std-randomFFI.a"
        case "libcangjie-std-net.a" => "libcangjie-std-netFFI.a"
        case "libcangjie-std-objectpool.a" => "libcangjie-std-objectpoolFFI.a"
        case "libcangjie-std-unittest.a" => "libcangjie-std-unittestFFI.a"
        case "libcangjie-std-regex.a" => "libcangjie-std-regexFFI.a"
        case "libcangjie-std-collection.concurrent.a" => "libcangjie-std-collection.concurrentFFI.a"
        case "libcangjie-dynamicLoader-openssl.a" => "libcangjie-dynamicLoader-opensslFFI.a"
        case "libcangjie-std-runtime.a" => "libcangjie-std-runtimeFFI.a"
        case _ => None
    }
}

// Mach-O symbols carry a leading '_' relative to LLVM IR names, except when the IR name
// starts with '\x01' (LLVM's literal/no-mangle marker, llvm/lib/IR/Mangler.cpp:42-60).
func RenderMachOSymbolLocalizationFile(symbols: ArrayList<String>): String {
    let builder = StringBuilder()
    for (symbol in symbols) {
        if (symbol.isEmpty()) { continue }
        if (symbol[0] == 1u8) {
            if (symbol.size == 1) { continue }
            builder.append(symbol[1..])
        } else {
            builder.append("_")
            builder.append(symbol)
        }
        builder.append("\n")
    }
    return builder.toString()
}

// LLVM majors probed, newest first, for distribution-suffixed host tools such as `dsymutil-19`.
private const NEWEST_SUFFIXED_LLVM_MAJOR: Int64 = 30
private const OLDEST_SUFFIXED_LLVM_MAJOR: Int64 = 14

public open class MachO <: ToolChain {
    protected var ldPath: String = ""
    // Apple system `ld` for Mach-O relocatable partial linking (`ld -r`); LLVM 15 `ld64.lld`
    // does not implement `-r` (MH_OBJECT). Empty when cross-compiling from a non-Darwin host.
    protected var partialLdPath: String = ""
    protected var arPath: String = ""
    protected var dsymutilPath: String = ""
    protected var stripPath: String = ""

    public init(driver: Driver, driverOptions: DriverOptions, backendCmds: ArrayList<ToolBatch>) {
        super(driver, driverOptions, backendCmds)
    }

    protected override func GetSharedLibraryExtension(): String { return ".dylib" }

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
        let usrPath = FileUtil.JoinPath(driverOptions.sysroot, "usr")
        AddCRuntimeLibraryPath(FileUtil.JoinPath(usrPath, archFolderName))
        let usrLibPath = FileUtil.JoinPath(usrPath, "lib")
        AddCRuntimeLibraryPath(usrLibPath)
        for (directory in FileUtil.GetDirectories(usrLibPath)) {
            if (IsPossibleMatchingTripleName(driverOptions.target, directory.name)) {
                AddCRuntimeLibraryPath(directory.path)
            }
        }
    }

    protected open func AddSystemLibraryPaths(): Unit {
        AddLibraryPaths(driverOptions.environment.libraryPaths)
    }

    protected func IsBundledLlvmAr(): Bool {
        return FileUtil.GetFileName(arPath).startsWith("llvm-ar")
    }

    protected func IsDarwinHost(): Bool {
        return driverOptions.host.os == OSType.DARWIN
    }

    // Finds an LLVM tool that can process Mach-O on a non-Darwin host: `-B` directories, the SDK, then PATH.
    // The sysroot is never searched because its executables are built for the target.
    private func FindCrossHostLLVMToolPath(names: Array<String>): String {
        let bundledPaths = ArrayList<String>()
        bundledPaths.add(FileUtil.JoinPath(driver.cangjieHome, "third_party/llvm/bin"))
        for (paths in [driverOptions.toolChainPaths, bundledPaths, driverOptions.environment.paths]) {
            for (name in names) {
                let toolPath = FindToolPath(name, paths)
                if (!toolPath.isEmpty()) {
                    return toolPath
                }
            }
        }
        for (major in NEWEST_SUFFIXED_LLVM_MAJOR..=OLDEST_SUFFIXED_LLVM_MAJOR : -1) {
            for (name in names) {
                let toolPath = FindToolPath("${name}-${major}", driverOptions.environment.paths)
                if (!toolPath.isEmpty()) {
                    return toolPath
                }
            }
        }
        return ""
    }

    private func FindDsymutilPath(required: Bool): String {
        let name = ToolName(ToolID.DSYMUTIL)
        if (IsDarwinHost()) {
            return if (required) { FindUserToolPath(name) } else { FindOptionalUserToolPath(name) }
        }
        let toolPath = FindCrossHostLLVMToolPath([name, ToolName(ToolID.LLVM_DSYMUTIL)])
        if (required && toolPath.isEmpty()) {
            ReportMissingUserTool(name)
        }
        return toolPath
    }

    private func FindStripPath(required: Bool): String {
        let name = ToolName(ToolID.STRIP)
        if (IsDarwinHost()) {
            return if (required) { FindUserToolPath(name) } else { FindOptionalUserToolPath(name) }
        }
        // An unprefixed `strip` on PATH is GNU binutils here, which cannot read Mach-O. Only trust it from `-B`.
        let llvmName = ToolName(ToolID.LLVM_STRIP)
        for (candidate in [llvmName, name]) {
            let toolchainStrip = FindToolInToolchainDirs(candidate)
            if (!toolchainStrip.isEmpty()) {
                return toolchainStrip
            }
        }
        let toolPath = FindCrossHostLLVMToolPath([llvmName])
        if (required && toolPath.isEmpty()) {
            ReportMissingUserTool(llvmName)
        }
        return toolPath
    }

    // Apple codesign does not exist on a non-Darwin host, and ld64.lld only signs arm64 macOS
    // and arm64 simulator images by default. Request the ad-hoc signature for every cross-linked image instead.
    protected func AppendCodeSignatureArgs(tool: Tool): Unit {
        tool.AppendArgIf(!IsDarwinHost(), "-adhoc_codesign")
    }

    public open override func PrepareDependencyPath(): Bool {
        let userToolDirAr = FindToolInToolchainDirs(ToolName(ToolID.AR))
        if (!userToolDirAr.isEmpty()) {
            arPath = userToolDirAr
        } else {
            arPath = FindOptionalCangjieLLVMToolPath(ToolName(ToolID.LLVM_AR))
            if (arPath.isEmpty() && !IsDarwinHost()) {
                arPath = FindCrossHostLLVMToolPath([ToolName(ToolID.LLVM_AR)])
            }
            if (arPath.isEmpty()) {
                arPath = FindUserToolPath(ToolName(ToolID.AR))
            }
        }
        ldPath = FindCangjieLLVMToolPath(ToolName(ToolID.LD64_LLD))
        partialLdPath = if (IsDarwinHost()) {
            FindOptionalUserToolPath(ToolName(ToolID.LD))
        } else {
            ""
        }
        let linksBinary = driverOptions.outputMode == OutputMode.EXECUTABLE ||
            driverOptions.outputMode == OutputMode.SHARED_LIB
        let needsDsymutil = driverOptions.enableCompileDebug && linksBinary
        dsymutilPath = FindDsymutilPath(needsDsymutil)
        if (needsDsymutil && dsymutilPath.isEmpty()) {
            return false
        }
        let needsStrip = driverOptions.stripSymbolTable && linksBinary
        stripPath = FindStripPath(needsStrip)
        if (needsStrip && stripPath.isEmpty()) {
            return false
        }
        return !arPath.isEmpty() && !ldPath.isEmpty()
    }

    public open override func ProcessGeneration(input: ArrayList<TempFileInfo>): Bool {
        var codegenOutputBCNum: Int64 = 0
        for (obj in input) {
            if (!obj.isForeignInput) {
                codegenOutputBCNum++
            }
        }
        // Only `--output-type=obj` needs Apple `ld -r` to emit a single relocatable `.o`.
        // Archives, executables, and dylibs consume partition objects directly on both
        // native Darwin and non-Darwin cross-compilation hosts.
        if (codegenOutputBCNum > 1 && driverOptions.outputMode == OutputMode.OBJ && !driverOptions.IsLTOEnabled()) {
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
        let linkedImage = GenerateLinking(objFiles)
        let finalOutput = if (driverOptions.stripSymbolTable) {
            GetOutputFileInfo(objFiles)
        } else {
            linkedImage
        }
        if (driverOptions.enableCompileDebug) {
            GenerateDebugSymbolFile(linkedImage, finalOutput)
        }
        if (driverOptions.stripSymbolTable) {
            GenerateStripSymbolFile(linkedImage, finalOutput)
        }
        if (driverOptions.enableCompileDebug && IsDarwinHost()) {
            GenerateCodeSignTool(finalOutput)
        }
        return true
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
        let renderedSymbols = RenderMachOSymbolLocalizationFile(symbolsToLocalize)
        let needsLocalization = !renderedSymbols.isEmpty()
        let singleAlreadyAtOutput = modules.size == 1 && modules[0].filePath == outputFile
        let needsPartialLink = !singleAlreadyAtOutput || needsLocalization

        if (needsPartialLink) {
            if (partialLdPath.isEmpty()) {
                if (driverOptions.host.os != OSType.DARWIN) {
                    eprintln("error: Mach-O partial linking is only supported on a Darwin host.")
                } else {
                    eprintln("error: not found `" + ToolName(ToolID.LD) +
                        "` in search paths. You may add search path by `-B` option.")
                }
                return false
            }
            let arch = GetTargetArchString()
            if (arch.isEmpty()) {
                eprintln("error: unsupported Mach-O architecture for partial link: " +
                    driverOptions.target.ArchToString())
                return false
            }
            if (needsLocalization && !FileUtil.WriteToFile(symbolFile, renderedSymbols)) {
                eprintln("error: failed to write symbol localization list: " + symbolFile)
                return false
            }
            // Avoid reading and writing the same path when localizing an already-merged single module.
            let linkOutput = if (singleAlreadyAtOutput) {
                try {
                    TempFileManager.Instance().CreateUniqueTempFileInfo(TempFileKind.T_OBJ).filePath
                } catch (e: Exception) {
                    eprintln("error: failed to create partial-link temporary: " + e.message)
                    return false
                }
            } else {
                outputFile
            }
            // Apple ld64/ld-prime with `-r` (and without `-keep_private_externs`) converts symbols
            // matched by `-unexported_symbols_list` from private externs into local symbols.
            let tool = Tool(partialLdPath, ToolType.BACKEND, driverOptions.environment.allVariables)
            tool.AppendArg("-r")
            tool.AppendArg("-arch")
            tool.AppendArg(arch)
            tool.AppendArg("-o")
            tool.AppendArg(linkOutput)
            for (module in modules) {
                tool.AppendArg(module.filePath)
            }
            if (needsLocalization) {
                tool.AppendArg("-unexported_symbols_list")
                tool.AppendArg(symbolFile)
            }
            chain.add(tool)
            if (linkOutput != outputFile) {
                let replaceOutput = Tool("CacheCopy", ToolType.INTERNAL_IMPLEMENTED,
                    driverOptions.environment.allVariables)
                replaceOutput.AppendArg(linkOutput)
                replaceOutput.AppendArg(outputFile)
                chain.add(replaceOutput)
                if (!driverOptions.saveTemps) {
                    let dropPartial = Tool("RemoveTemporary", ToolType.INTERNAL_IMPLEMENTED,
                        driverOptions.environment.allVariables)
                    dropPartial.AppendArg(linkOutput)
                    chain.add(dropPartial)
                }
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

    protected open func GenerateArchiveTool(objFiles: ArrayList<TempFileInfo>): Bool {
        let tool = Tool(arPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        if (IsBundledLlvmAr()) {
            tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(arPath), "../lib"))
            tool.AppendArg("crD")
        } else {
            tool.AppendArg("cr")
        }
        let outputFile = CreateNewFileInfoWrapper(objFiles, TempFileKind.O_STATICLIB).filePath
        if (!PrepareArchiveOutput(outputFile)) {
            return false
        }
        tool.AppendArg(outputFile)
        for (objFile in objFiles) {
            tool.AppendArg(objFile.filePath)
        }
        // User `.o`/`.a` inputs belong in the archive with or without `.cj` sources.
        for (inputObj in driverOptions.inputObjs) {
            tool.AppendArg(inputObj)
        }
        backendCmds.add(MakeSingleToolBatch(tool))
        return true
    }

    protected open func DefaultDarwinSDKVersion(): String {
        return "12"
    }

    // With `--strip-all`, the linker writes an unstripped image in a private temporary
    // subdirectory using the exact basename of the final output. That keeps the temporary
    // out of outputDir (even when `--save-temps` sets tempDir == outputDir) while letting
    // `dsymutil` embed `Contents/Resources/DWARF/<finalBasename>` so LLDB can auto-load it.
    protected func GetLinkOutputFileInfo(objFiles: ArrayList<TempFileInfo>): TempFileInfo {
        let finalOutput = GetOutputFileInfo(objFiles)
        if (!driverOptions.stripSymbolTable) {
            return finalOutput
        }
        let exactName = FileUtil.GetFileName(finalOutput.filePath)
        return TempFileManager.Instance().CreateTempFileWithExactName(exactName,
            logicalName: finalOutput.fileName)
    }

    protected open func GenerateLinking(objFiles: ArrayList<TempFileInfo>): TempFileInfo {
        let sdkVersionOpt = GetDarwinSDKVersion(driverOptions.sysroot)
        if (driverOptions.enableVerbose) {
            let sdkVersionText = sdkVersionOpt ?? "N/A"
            println("selected Darwin SDK path: " + driverOptions.sysroot + " (SDK Version: " + sdkVersionText + ")")
        }
        return GenerateLinkingTool(objFiles, sdkVersionOpt ?? DefaultDarwinSDKVersion())
    }

    protected open func GenerateLinkingTool(objFiles: ArrayList<TempFileInfo>, darwinSDKVersion: String): TempFileInfo {
        let _ = objFiles
        let _ = darwinSDKVersion
        return TempFileInfo()
    }

    protected open func GetTargetArchString(): String {
        if (driverOptions.target.arch == ArchType.AARCH64 || driverOptions.target.arch == ArchType.ARM64) {
            return "arm64"
        }
        if (driverOptions.target.arch == ArchType.X86_64) { return "x86_64" }
        return ""
    }

    protected open func HandleLibrarySearchPaths(tool: Tool, cangjieLibPath: String): Unit {
        for (path in driverOptions.librarySearchPaths) {
            tool.AppendArg("-L" + path)
        }
        let cangjieRuntimeLibPath = FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "runtime/lib"),
            driverOptions.GetCangjieLibTargetPathName())
        tool.AppendArg("-L" + cangjieRuntimeLibPath)
        tool.AppendArg("-L" + cangjieLibPath)
        for (path in GetLibraryPaths()) {
            tool.AppendArg("-L" + path)
        }
        if (driverOptions.IsCrossCompiling()) {
            tool.AppendArg("-L")
            tool.AppendArg(cangjieRuntimeLibPath)
        }
    }

    protected func HandleLLVMLinkOptions(objFiles: ArrayList<TempFileInfo>, tool: Tool): Unit {
        let cangjieLibPath = FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "lib"),
            driverOptions.GetCangjieLibTargetPathName())
        HandleLibrarySearchPaths(tool, cangjieLibPath)
        if (!driverOptions.freestanding) {
            tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "cjstart.o"))
        }
        SortInputlibraryFileAndAppend(tool, objFiles)
        if (driverOptions.enablePgoInstrGen) {
            tool.AppendArg("-u")
            tool.AppendArg("___llvm_profile_runtime")
        }
        if (driverOptions.enablePgoInstrGen || driverOptions.enableCoverage) {
            tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, GetClangRTProfileLibraryName()))
        }
        GenerateLinkOptionsOfBuiltinLibs(tool)
        GenerateLinkOptions(tool)
    }

    // Upstream e392f089, MachO.cpp:141: native LTO archives only collect bitcode.
    protected func AppendLTOBcInputs(objFiles: ArrayList<TempFileInfo>, tool: Tool): Unit {
        SortInputlibraryFileAndAppend(tool, objFiles)
        let skipStd = driverOptions.freestanding || !driverOptions.IsStaticStdLink()
        if (skipStd) {
            return
        }
        let seen = HashSet<String>()
        let appendBcToTool = { cjoFileName: String =>
            let bcFile = FileUtil.ConvertFilenameToLtoLibCangjieFormat(cjoFileName)
            if (seen.add(bcFile)) {
                tool.AppendArg(bcFile)
            }
        }
        ForEachBuiltinDependencies(driverOptions.directBuiltinDependencies, appendBcToTool)
        ForEachBuiltinDependencies(driverOptions.indirectBuiltinDependencies, appendBcToTool)
    }

    protected open func GenerateLinkOptions(tool: Tool): Unit {
        let _ = tool
    }

    protected open func GenerateDebugSymbolFile(binaryFile: TempFileInfo, finalOutput: TempFileInfo): Unit {
        let tool = Tool(dsymutilPath, ToolType.OTHER, driverOptions.environment.allVariables)
        // With `--strip-all`, binaryFile is the unstripped temporary image with the same basename as
        // finalOutput, so dsymutil writes Contents/Resources/DWARF/<finalBasename> into <finalOutput>.dSYM.
        tool.AppendArg(binaryFile.filePath)
        tool.AppendArg("-o")
        tool.AppendArg(finalOutput.filePath + ".dSYM")
        backendCmds.add(MakeSingleToolBatch(tool))
    }

    protected func GenerateCodeSignTool(binaryFile: TempFileInfo): Unit {
        let codesignTool = Tool(ToolName(ToolID.CODESIGN), ToolType.OTHER, driverOptions.environment.allVariables)
        codesignTool.AppendArg("-s")
        codesignTool.AppendArg("-")
        codesignTool.AppendArg("-f")
        codesignTool.AppendArg("--entitlements")
        codesignTool.AppendArg(FileUtil.JoinPath(driver.cangjieHome, "lib/entitlement.plist"))
        codesignTool.AppendArg(binaryFile.filePath)
        backendCmds.add(MakeSingleToolBatch(codesignTool))
    }

    protected func GenerateStripSymbolFile(binaryFile: TempFileInfo, finalOutput: TempFileInfo): Unit {
        let tool = Tool(stripPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        if (driverOptions.outputMode == OutputMode.EXECUTABLE &&
            FileUtil.GetFileName(stripPath).startsWith("llvm-strip")) {
            // llvm-strip has no `-u -r`: it always keeps dynamically referenced symbols. It also rehashes the
            // ad-hoc signature ld64.lld wrote, so the stripped image stays loadable on arm64.
            tool.AppendArg("--strip-all")
            tool.AppendArg("--keep-undefined")
        } else if (driverOptions.outputMode == OutputMode.EXECUTABLE) {
            tool.AppendArg("-u")
            tool.AppendArg("-r")
        } else if (driverOptions.outputMode == OutputMode.SHARED_LIB) {
            tool.AppendArg("-x")
        }
        tool.AppendArg(binaryFile.filePath)
        tool.AppendArg("-o")
        tool.AppendArg(finalOutput.filePath)
        backendCmds.add(MakeSingleToolBatch(tool))
    }

    protected override func GenerateLinkOptionsOfBuiltinLibsForStaticLink(tool: Tool): Unit {
        let dynamicLibraries = ArrayList<String>()
        let staticLibraries = ArrayList<String>()
        let ltoBuiltInDependencies = ArrayList<String>()
        let dyDependencies = HashSet<String>()
        // The Darwin SDK ships std.ast as a dylib for normal links. iOS
        // must honor the static std selection and link the companion archive.
        if (driverOptions.target.os == OSType.DARWIN) {
            GatherMachOAlwaysDynamicStdDependencies(driverOptions.directBuiltinDependencies, dyDependencies)
            GatherMachOAlwaysDynamicStdDependencies(driverOptions.indirectBuiltinDependencies, dyDependencies)
        }
        for (pkg in driverOptions.directBuiltinDependencies) {
            AppendMachOStaticBuiltinLibrary(pkg, dynamicLibraries, staticLibraries, ltoBuiltInDependencies,
                dyDependencies)
        }
        for (pkg in driverOptions.indirectBuiltinDependencies) {
            AppendMachOStaticBuiltinLibrary(pkg, dynamicLibraries, staticLibraries, ltoBuiltInDependencies,
                dyDependencies)
        }
        if (driverOptions.IsLTOEnabled()) {
            AppendSortedLinkOrderedSet(tool, ltoBuiltInDependencies)
        }
        AppendSortedLinkOrderedSet(tool, staticLibraries)
        AppendSortedLinkOrderedSet(tool, dynamicLibraries)
    }

    protected override func GenerateLinkOptionsOfBuiltinLibsForDyLink(tool: Tool): Unit {
        for (pkg in driverOptions.directBuiltinDependencies) {
            if (let Some(base) <- MachOLibCangjieBaseFormat(pkg)) {
                tool.AppendArg("-l" + base)
            }
        }
        for (pkg in driverOptions.indirectBuiltinDependencies) {
            if (let Some(base) <- MachOLibCangjieBaseFormat(pkg)) {
                tool.AppendArg("-l" + base)
            }
        }
    }

    private func GatherMachOAlwaysDynamicStdDependencies(pkgs: HashSet<String>, dyDependencies: HashSet<String>): Unit {
        for (pkg in pkgs) {
            if (let Some(staticLib) <- MachOLibCangjieFormat(pkg, ".a")) {
                if (staticLib == "libcangjie-std-ast.a") {
                    dyDependencies.add(staticLib)
                    dyDependencies.add("libcangjie-std-core.a")
                    dyDependencies.add("libcangjie-std-collection.a")
                    dyDependencies.add("libcangjie-std-sort.a")
                    dyDependencies.add("libcangjie-std-math.a")
                }
            }
        }
    }

    private func AppendMachOStaticBuiltinLibrary(
        pkg: String,
        dynamicLibraries: ArrayList<String>,
        staticLibraries: ArrayList<String>,
        ltoBuiltInDependencies: ArrayList<String>,
        dyDependencies: HashSet<String>
    ): Unit {
        if (let Some(staticLib) <- MachOLibCangjieFormat(pkg, ".a")) {
            if (dyDependencies.contains(staticLib) && !driverOptions.linkStatic) {
                if (let Some(base) <- MachOLibCangjieBaseFormat(pkg)) {
                    AddLinkOrderedSetValue(dynamicLibraries, "-l" + base)
                }
                return
            }
            var cangjieLibPath = FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "lib"),
                driverOptions.GetCangjieLibTargetPathName())
            if (driverOptions.sanitizerType != SanitizerType.NONE) {
                cangjieLibPath = FileUtil.JoinPath(cangjieLibPath, driverOptions.SanitizerTypeToShortString())
            }
            if (driverOptions.IsLTOEnabled()) {
                if (let Some(ffiLib) <- MachOLTOCStdFFILib(staticLib)) {
                    AddLinkOrderedSetValue(staticLibraries, FileUtil.JoinPath(cangjieLibPath, ffiLib))
                }
                AddLinkOrderedSetValue(ltoBuiltInDependencies,
                    FileUtil.ConvertFilenameToLtoLibCangjieFormat(pkg))
            } else {
                AddLinkOrderedSetValue(staticLibraries, FileUtil.JoinPath(cangjieLibPath, staticLib))
            }
            CheckOtherDependenciesOfStaticLib(staticLib, dynamicLibraries, staticLibraries)
        }
    }
}
