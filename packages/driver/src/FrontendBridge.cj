package cjcj::driver

import std.collection.*
import std.env.getVariable
import cjcj::utils.ConcurrencyBudget
import cjcj::basic.DiagFormat as BasicDiagFormat
import cjcj::frontend.{CompilerInvocation, DumpAction, GetCodeGenBackend, GlobalOptions}
import cjcj::option.InProcessBackendConfig
import cjcj::frontend_tool.{DefaultCompilerInstance, Driver as FrontendToolDriver,
    DriverOptions as FrontendToolDriverOptions, ExecuteFrontendByDriver, IncrementalCompilerInstance,
    NeedCreateIncrementalCompilerInstance}
import cjcj::option.DiagFormat as OptionDiagFormat

func ShouldUseInProcessBackend(opts: DriverOptions, moduleCount: Int64): Bool {
    let arch = opts.target.arch
    let supported = arch == ArchType.X86_64 || arch == ArchType.AARCH64 || arch == ArchType.ARM64 ||
        arch == ArchType.ARM32
    // Keep Wasm fail-closed while EmitPackageIR.cj PlanFinalizedModuleStream still
    // declines Wasm streaming and official host SDKs omit the WebAssembly LLVM target.
    if (moduleCount <= 0 || !supported || opts.backend != BackendType.CJNATIVE || opts.IsLTOEnabled() || opts.saveTemps ||
        opts.NeedDumpIRToScreen() || opts.NeedDumpIRToFile() || opts.target.IsWasm() ||
        opts.enIncrementalCompilation || opts.IsSancovOptionEnabled() ||
        !opts.optArg.isEmpty() || !opts.llcArg.isEmpty() || !opts.optPassOptions.isEmpty() ||
        opts.enablePgoInstrGen || opts.enablePgoInstrUse || opts.IsObfuscationEnabled() ||
        opts.outputMode == OutputMode.CJO || opts.outputMode == OutputMode.CHIR || opts.IsEmitCHIREnable()) {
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
    // BackendOptions selects the IR pass. The late atomic instrumentation
    // in LLVM's code generator also needs llc's separate switch.
    if (opts.EnableTsan()) { args.add("-tsan") }
    if (!opts.enableCompileDebug && !opts.enableCoverage && opts.displayLineInfo) {
        args.add("-disable-debug-info-print")
    }
    args.add(opts.GetStackTraceFormat())
    if (opts.target.os == OSType.DARWIN || opts.target.os == OSType.IOS ||
        opts.target.env == EnvironmentType.OHOS || opts.target.env == EnvironmentType.ANDROID) {
        args.add("--cj-stack-grow=false")
    }
    if (GetEffectiveOptimizationLevel(opts) == OptimizationLevel.O2) {
        args.add("--cj-safepoint-outline=false")
    }
    cfg.clArgs = args.toArray()
    return cfg
}

public open class DriverFrontendOptions <: GlobalOptions {
    private let opts: DriverOptions
    private let initBackend: (Array<String>) -> (Bool, String)

    public init(driver: Driver, initBackend!: (Array<String>) -> (Bool, String) =
        { args => GetCodeGenBackend().InitInProcessLLVMBackend(args) }) {
        super(driver.driverOptions)
        opts = driver.driverOptions
        this.initBackend = initBackend
        objectReady = Some({ file: TempFileInfo =>
            driver.streamObjects[file.filePath] = file
            true
        })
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
    let frontendGlobalOptions = DriverFrontendOptions(driver)
    compilerInvocation.globalOptions = frontendGlobalOptions
    let opts = driver.driverOptions
    let inProcess = ShouldUseInProcessBackend(opts, 1)
    let level = GetEffectiveOptimizationLevel(opts)
    if (!inProcess && !opts.target.IsWasm() && !opts.target.Is32BitPointer() &&
        (level == OptimizationLevel.O2 || level == OptimizationLevel.O3)) {
        // Frontend SROA and InstCombine need CJ semantics even with external opt.
        let (ok, message) = GetCodeGenBackend().InitInProcessLLVMBackend(["cjc", "--cangjie-pipeline"])
        if (!ok) {
            eprintln("error: failed to initialize LLVM frontend passes: " + message)
            return false
        }
    }
    // In-process finalizers emit objects directly on the codegen task queue.
    if (!inProcess && opts.adaptiveOptimizedAPC && opts.GetJobs() > 1 && !opts.saveTemps &&
        opts.bcInputFiles.isEmpty() && !ConcurrencyBudget.Get().IsEnabled()) {
        let stream = CJNATIVEBackend(Job(), opts, driver)
        compilerInvocation.globalOptions.bitcodeReady = Some({ file: TempFileInfo => stream.StartBitcode(file) })
        // Same conditions as bitcodeReady: CodeGen hands each split module to the stream as
        // soon as it is finalized instead of keeping all of them until `Save bc file`.
        compilerInvocation.globalOptions.streamFinalizedModules = true
    }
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
    // Decline the finalized-module stream once a splitting package sees more than one CHIR
    // package. Finished packages leave that list, so the last package can still stream.
    compilerInvocation.globalOptions.finalizedStreamSinglePackage = Some({ =>
        frontendInstance.core.GetAllArenaPackages().size <= 1
    })
    var failed = false
    try {
    let frontendOptions = FrontendToolDriverOptions()
    let frontendDriver = FrontendToolDriver(driverOptions: frontendOptions)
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
    let published = PublishFrontendCjoOutputs(driver.driverOptions)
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

private func ApplyFrontendOutputs(opts: DriverOptions, frontendOpts: FrontendToolDriverOptions): Unit {
    opts.frontendOutputFiles.clear()
    for (output in frontendOpts.frontendOutputFiles) {
        opts.frontendOutputFiles.add(TempFileInfo(
            fileName: output.fileName,
            filePath: output.filePath,
            rawPath: output.rawPath,
            isFrontendOutput: output.isFrontendOutput,
            isForeignInput: output.isForeignInput))
    }
    opts.cjoOutputFiles.clear()
    for (output in frontendOpts.cjoOutputFiles) {
        opts.cjoOutputFiles.add(TempFileInfo(
            fileName: output.fileName,
            filePath: output.filePath,
            rawPath: output.rawPath,
            isFrontendOutput: output.isFrontendOutput,
            isForeignInput: output.isForeignInput))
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
