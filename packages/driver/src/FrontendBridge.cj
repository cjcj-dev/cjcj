package cjcj::driver

import std.collection.*
import std.env.getVariable
import cjcj::basic.DiagFormat as BasicDiagFormat
import cjcj::frontend.{CompilerInvocation, DumpAction, GetCodeGenBackend, GlobalOptions, TryGetCodeGenBackend}
import cjcj::incremental_compilation.CGUPendingEntry
import cjcj::option.InProcessBackendConfig
import cjcj::frontend_tool.{ConfigureIncrementalCompilation, DefaultCompilerInstance, ExecuteFrontendByDriver, FrontendExecutionResult,
    FrontendOutputs, IncrementalCompilerInstance, NeedCreateIncrementalCompilerInstance}
import cjcj::option.DiagFormat as OptionDiagFormat

private func DefaultHasInProcessTarget(triple: String): Bool {
    if (let Some(backend) <- TryGetCodeGenBackend()) {
        return backend.HasTargetForTriple(triple)
    }
    return !triple.startsWith("wasm")
}

func ShouldUseInProcessBackend(opts: DriverOptions, moduleCount: Int64,
    hasTarget!: (String) -> Bool = DefaultHasInProcessTarget): Bool {
    let arch = opts.target.arch
    let supported = arch == ArchType.X86_64 || arch == ArchType.AARCH64 || arch == ArchType.ARM64 ||
        arch == ArchType.ARM32 || arch == ArchType.WASM32
    if (moduleCount <= 0 || !supported || opts.backend != BackendType.CJNATIVE || opts.IsLTOEnabled() || opts.saveTemps ||
        opts.NeedDumpIRToScreen() || opts.NeedDumpIRToFile() ||
        // The in-process shim supports instrumentation PGO only. Use opt's sample loader.
        !opts.sampleProfileFile.isEmpty() || opts.enableBasicBlockAddressMap ||
        opts.IsSancovOptionEnabled() ||
        !opts.optArg.isEmpty() || !opts.llcArg.isEmpty() || !opts.optPassOptions.isEmpty() ||
        opts.IsObfuscationEnabled() ||
        opts.outputMode == OutputMode.CJO || opts.outputMode == OutputMode.CHIR || opts.IsEmitCHIREnable()) {
        return false
    }
    if (!hasTarget(opts.target.GetEffectiveTripleString())) {
        return false
    }
    if (let Some(value) <- getVariable("CJCJ_INPROCESS_BACKEND")) {
        if (value == "0") { return false }
        if (value == "1") { return true }
    }
    return (opts.compilePackage || !opts.srcFiles.isEmpty()) && !opts.compileCjd &&
        !opts.IsCompilingCJMPSpecific() && opts.bcInputFiles.isEmpty()
}

func BuildInProcessBackendConfig(opts: DriverOptions): InProcessBackendConfig {
    let cfg = InProcessBackendConfig(opts, opts.targetCPU ?? "")
    // LLVM parses these process-wide flags once. Each module gets its target settings from cfg.
    let args = ArrayList<String>(["cjc"])
    OPTSetOptions({ option => args.add(option) }, opts)
    if (opts.target.IsWasiComponent()) { args.add("--wasm-use-legacy-eh=false") }
    // BackendOptions selects the complete sanitizer IR pass pipeline.
    args.add(opts.GetStackTraceFormat())
    if (opts.target.os == OSType.DARWIN || opts.target.os == OSType.IOS ||
        opts.target.env == EnvironmentType.OHOS || opts.target.env == EnvironmentType.ANDROID) {
        args.add("--cj-stack-grow=false")
    }
    cfg.clArgs = args.toArray()
    return cfg
}

private func AppendOptionalBool(out: ArrayList<String>, key: String, value: Option<Bool>): Unit {
    out.add(match (value) {
        case Some(true) => key + "=true"
        case Some(false) => key + "=false"
        case None => key + "=none"
    })
}

private func AppendOptionalString(out: ArrayList<String>, key: String, value: Option<String>): Unit {
    out.add(match (value) {
        case Some(s) => key + "=" + s
        case None => key + "=none"
    })
}

internal func PopulateBackendCacheOptions(opts: DriverOptions, extraArgs: ArrayList<String>,
    inputFiles: ArrayList<String>): Unit {
    extraArgs.clear()
    inputFiles.clear()
    if (!opts.sampleProfileFile.isEmpty()) { inputFiles.add(opts.sampleProfileFile) }
    extraArgs.add("basicBlockAddressMap=" + if (opts.enableBasicBlockAddressMap) { "true" } else { "false" })
    extraArgs.add("obfAll=" + if (opts.enableObfAll) { "true" } else { "false" })
    AppendOptionalBool(extraArgs, "obfString", opts.enableStringObfuscation)
    AppendOptionalBool(extraArgs, "obfConst", opts.enableConstObfuscation)
    AppendOptionalBool(extraArgs, "obfLayout", opts.enableLayoutObfuscation)
    AppendOptionalBool(extraArgs, "obfCFFlatten", opts.enableCFflattenObfuscation)
    AppendOptionalBool(extraArgs, "obfCFBogus", opts.enableCFBogusObfuscation)
    AppendOptionalBool(extraArgs, "obfExportSyms", opts.enableObfExportSyms)
    AppendOptionalBool(extraArgs, "obfLineNumber", opts.enableObfLineNumber)
    AppendOptionalBool(extraArgs, "obfSourcePath", opts.enableObfSourcePath)
    AppendOptionalString(extraArgs, "obfSymPrefix", opts.layoutObfSymPrefix)
    AppendOptionalString(extraArgs, "obfInputMap", opts.layoutObfInputSymMappingFiles)
    AppendOptionalString(extraArgs, "obfOutputMap", opts.layoutObfOutputSymMappingFile)
    AppendOptionalString(extraArgs, "obfUserMap", opts.layoutObfUserMappingFile)
    AppendOptionalString(extraArgs, "obfConfigFile", opts.obfuscationConfigFile)
    extraArgs.add("obfLevel=" + opts.obfuscationLevel.toString())
    extraArgs.add(match (opts.obfuscationSeed) {
        case Some(seed) => "obfSeed=" + seed.toString()
        case None => "obfSeed=none"
    })
    OPTSetCodeObfuscationOptions({ arg => extraArgs.add("obfArg:" + arg) }, opts)
    if (opts.IsObfuscationEnabled()) {
        if (let Some(cfgPath) <- opts.obfuscationConfigFile && !cfgPath.isEmpty()) {
            inputFiles.add(cfgPath)
        }
        if (let Some(mapPath) <- opts.layoutObfUserMappingFile && !mapPath.isEmpty()) {
            inputFiles.add(mapPath)
        }
        if (let Some(inMaps) <- opts.layoutObfInputSymMappingFiles && !inMaps.isEmpty()) {
            for (part in SplitString(inMaps, ",")) {
                if (!part.isEmpty()) { inputFiles.add(part) }
            }
        }
    }
}

public open class DriverFrontendOptions <: GlobalOptions {
    private let opts: DriverOptions
    private let initBackend: (Array<String>) -> (Bool, String)

    public init(driver: Driver, initBackend!: (Array<String>) -> (Bool, String) =
        { args => GetCodeGenBackend().InitInProcessLLVMBackend(args) }) {
        super(driver.driverOptions)
        opts = driver.driverOptions
        if (objCacheDir.isEmpty()) {
            objCacheDir = opts.environment.allVariables.get("CJCJ_OBJ_CACHE_DIR") ?? ""
        }
        this.initBackend = initBackend
        PopulateBackendCacheOptions(opts, backendCacheExtraArgs, backendCacheInputFiles)
        objectReady = Some({ file: TempFileInfo =>
            driver.streamObjects[file.filePath] = file
            true
        })
        pendingCGUReady = Some({ entry: CGUPendingEntry =>
            driver.pendingCGUObjects.add(entry)
        })
    }

    public override func IsObfuscationEnabled(): Bool {
        return opts.IsObfuscationEnabled()
    }

    public open func PrepareFinalizedBitcode(total: Int64): Unit {
        if (inProcessBackendConfig.isSome() || FinalizedStreamFailed() || !ShouldUseInProcessBackend(opts, total)) {
            return
        }
        let cfg = BuildInProcessBackendConfig(opts)
        let (ok, message) = initBackend(cfg.clArgs)
        if (!ok) {
            eprintln("error: failed to initialize in-process LLVM backend: " + message)
            MarkFinalizedStreamFailed()
            return
        }
        inProcessBackendConfig = Some(cfg)
    }
}

public func ExecuteFrontendPhase(driver: Driver): Bool {
    let compilerInvocation = CompilerInvocation()
    ConfigureIncrementalCompilation(driver.driverOptions)
    let frontendGlobalOptions = DriverFrontendOptions(driver)
    compilerInvocation.globalOptions = frontendGlobalOptions
    let opts = driver.driverOptions
    compilerInvocation.globalOptions.executablePath = driver.executableName
    if (compilerInvocation.globalOptions.scanDepPkg) {
        compilerInvocation.frontendOptions.dumpAction = DumpAction.DUMP_DEP_PKG
    }
    // C++: src/Driver/Driver.cpp:220-226, reuse Driver::diag for the frontend instance.
    let diag = driver.diag
    let errorCountLimit: Option<UInt64> = if (compilerInvocation.globalOptions.errorCountLimit.hasValue) {
        Some(compilerInvocation.globalOptions.errorCountLimit.value)
    } else {
        None
    }
    diag.SetErrorCountLimit(errorCountLimit)
    diag.RegisterHandler(match (compilerInvocation.globalOptions.diagFormat) {
        case OptionDiagFormat.JSON => BasicDiagFormat.JSON
        case OptionDiagFormat.NO_COLOR => BasicDiagFormat.NO_COLOR
        case OptionDiagFormat.DEFAULT => BasicDiagFormat.DEFAULT
    })
    let frontendInstance: DefaultCompilerInstance = if (
        NeedCreateIncrementalCompilerInstance(compilerInvocation.globalOptions)) {
        IncrementalCompilerInstance(compilerInvocation, diag)
    } else {
        DefaultCompilerInstance(compilerInvocation, diag)
    }
    var failed = false
    try {
    let frontendOptions = FrontendOutputs()
    let frontendDriver = FrontendExecutionResult(driverOptions: frontendOptions)
    // C++ Driver.cpp:228-246 DeleteInstance joins ~CompilerInstance (destroyFut.get).
    if (!ExecuteFrontendByDriver(frontendInstance, frontendDriver)) {
        return false
    }
    if (frontendGlobalOptions.FinalizedStreamFailed()) {
        return false
    }
    if (driver.driverOptions.enableVerbose) {
        PrintFrontendCommand(driver.cangjieHome, driver.driverOptions.GenerateFrontendOptions())
    }
    if (opts.target.os == OSType.JS) { opts.wasmJsInterop = compilerInvocation.globalOptions.wasmJsInterop }
    ApplyFrontendOutputs(driver.driverOptions, frontendOptions)
    driver.pendingCachedAstStagePath = frontendOptions.pendingCachedAstStagePath
    driver.pendingCachedAstFinalPath = frontendOptions.pendingCachedAstFinalPath
    let published = PublishFrontendCjoOutputs(driver.driverOptions)
    if (!published) {
        driver.DiscardPendingCachedAst()
    }
    return published
    } catch (e: Exception) {
        failed = true
        throw e
    } finally {
        try {
            frontendInstance.close()
        } catch (e: Exception) {
            if (!failed) { throw e }
        }
    }
}

private func GetFrontendExecutablePath(cangjieHome: String): String {
    let exeExtension = if (HostOS() == OSType.WINDOWS) { ".exe" } else { "" }
    return FileUtil.JoinPath(FileUtil.JoinPath(cangjieHome, "bin"), "cjc-frontend" + exeExtension)
}

private func ApplyFrontendOutputs(opts: DriverOptions, frontendOpts: FrontendOutputs): Unit {
    opts.pluginFingerprint = frontendOpts.pluginFingerprint
    opts.frontendOutputFiles.clear()
    for (output in frontendOpts.frontendOutputFiles) {
        opts.frontendOutputFiles.add(TempFileInfo(
            fileName: output.fileName,
            filePath: output.filePath,
            rawPath: output.rawPath,
            isFrontendOutput: output.isFrontendOutput,
            isForeignInput: output.isForeignInput,
            isPartitionOutput: output.isPartitionOutput))
    }
    opts.cjoOutputFiles.clear()
    for (output in frontendOpts.cjoOutputFiles) {
        opts.cjoOutputFiles.add(TempFileInfo(
            fileName: output.fileName,
            filePath: output.filePath,
            rawPath: output.rawPath,
            isFrontendOutput: output.isFrontendOutput,
            isForeignInput: output.isForeignInput,
            isPartitionOutput: output.isPartitionOutput))
    }
    opts.inputCjoFile = frontendOpts.inputCjoFile
    opts.compilationCachedPath = frontendOpts.compilationCachedPath
    opts.compilationCachedDir = frontendOpts.compilationCachedDir
    opts.compilationCachedFileName = frontendOpts.compilationCachedFileName
    opts.incrementalCompileNoChange = frontendOpts.incrementalCompileNoChange
    opts.inputLibraryOrder.clear()
    for (input in frontendOpts.inputLibraryOrder) {
        opts.inputLibraryOrder.add(OrderedInput(input.value, input.index))
    }
    CopyStringList(opts.symbolsNeedLocalized, frontendOpts.symbolsNeedLocalized)
    CopyStringArrayMap(opts.symbolsNeedLocalizedPerPkg, frontendOpts.symbolsNeedLocalizedPerPkg)
    opts.directBuiltinDependencies.clear()
    for (dep in frontendOpts.directBuiltinDependencies) {
        opts.directBuiltinDependencies.add(dep)
    }
    opts.indirectBuiltinDependencies.clear()
    for (dep in frontendOpts.indirectBuiltinDependencies) {
        opts.indirectBuiltinDependencies.add(dep)
    }
}

private func CopyStringList(target: ArrayList<String>, source: ArrayList<String>): Unit {
    target.clear()
    for (value in source) {
        target.add(value)
    }
}

private func CopyStringArrayMap(
    target: HashMap<String, ArrayList<String>>,
    source: HashMap<String, ArrayList<String>>
): Unit {
    target.clear()
    for ((key, values) in source) {
        let copiedValues = ArrayList<String>()
        for (value in values) {
            copiedValues.add(value)
        }
        target.add(key, copiedValues)
    }
}

private func PrintFrontendCommand(cangjieHome: String, args: Array<String>): Unit {
    let builder = StringBuilder()
    builder.append(GetCommandLineArgumentQuoted(GetFrontendExecutablePath(cangjieHome)))
    for (arg in args) {
        builder.append(" ")
        builder.append(GetCommandLineArgumentQuoted(arg))
    }
    println(FileUtil.Normalize(builder.toString()))
}

private func PublishFrontendCjoOutputs(opts: DriverOptions): Bool {
    // C++: Option/Option.h:1199-1202 and FrontendTool/FrontendTool.cpp:108,152-155.
    if (!HasFrontendSourceInput(opts) || (opts.IsEmitCHIREnable() && opts.outputMode != OutputMode.CHIR) ||
        opts.cjoOutputFiles.isEmpty()) {
        return true
    }
    // Only the incremental frontend registers cached interfaces for publication.
    // SaveCjo already writes the regular interface under its package-qualified name.
    var copied = true
    for (info in opts.cjoOutputFiles) {
        let target = TempFileManager.Instance().CreateNewFileInfo(info, TempFileKind.O_CJO).filePath
        if (info.filePath != target && !CopyFile(info.filePath, target)) {
            eprintln("error: failed to publish CJO output: " + target)
            copied = false
        }
    }
    return copied
}

private func HasFrontendSourceInput(opts: DriverOptions): Bool {
    return !opts.srcFiles.isEmpty() || opts.compilePackage || opts.scanDepPkg || opts.IsCompilingCJMPSpecific()
}
