package cjcj::driver

import std.collection.*
import std.convert.*
import std.env.getVariable
import cjcj::utils.ConcurrencyBudget
import cjcj::basic.DiagFormat as BasicDiagFormat
import cjcj::frontend.{CompilerInvocation, DumpAction, GlobalOptions, InProcessBackendConfig, InitInProcessLLVMBackend}
import cjcj::frontend_tool.{DefaultCompilerInstance, Driver as FrontendToolDriver,
    DriverOptions as FrontendToolDriverOptions, ExecuteFrontendByDriver, IncrementalCompilerInstance,
    NeedCreateIncrementalCompilerInstance}
import cjcj::option.DiagFormat as OptionDiagFormat

func ShouldUseInProcessBackend(opts: DriverOptions, moduleCount: Int64): Bool {
    let arch = opts.target.arch
    let supported = arch == ArchType.X86_64 || arch == ArchType.AARCH64 || arch == ArchType.ARM64 ||
        arch == ArchType.ARM32
    if (!supported || opts.backend != BackendType.CJNATIVE || opts.IsLTOEnabled() || opts.saveTemps ||
        opts.NeedDumpIRToScreen() || opts.target.IsWasm() || opts.enIncrementalCompilation ||
        !opts.optArg.isEmpty() || !opts.llcArg.isEmpty() || !opts.optPassOptions.isEmpty() ||
        opts.enablePgoInstrGen || opts.enablePgoInstrUse || opts.IsObfuscationEnabled() ||
        opts.outputMode == OutputMode.CJO || opts.outputMode == OutputMode.CHIR || opts.IsEmitCHIREnable()) {
        return false
    }
    if (let Some(value) <- getVariable("CJCJ_INPROCESS_BACKEND")) { return value == "1" }
    // Keep package builds on their existing backend even when one package emits a single module.
    return moduleCount == 1 && opts.srcFiles.size == 1 && !opts.compilePackage && !opts.compileCjd && !opts.compileMacroPackage &&
        !opts.IsCompilingCJMPSpecific() && opts.bcInputFiles.isEmpty() && !opts.IsCrossCompiling() &&
        !opts.enableCoverage && !opts.enableCompileDebug && !opts.EnableSanitizer()
}

func BackendPassPipeline(opts: DriverOptions): String {
    let items = ArrayList<String>()
    OPTSetOptimizationLevelOptions({ option => items.add(option) }, opts)
    OPTSetNewPassManagerOptions({ option =>
        items.add(if (option.startsWith("-")) { option[1..] } else { option })
    }, opts)
    return String.join(items.toArray(), delimiter: ",")
}

func BuildInProcessBackendConfig(opts: DriverOptions): InProcessBackendConfig {
    let cfg = InProcessBackendConfig()
    cfg.passes = BackendPassPipeline(opts)
    LLCSetTripleOptions({ option => cfg.triple = option["--mtriple=".size..] }, opts)
    LLCSetOptimizationLevelOptions({ option => cfg.cgOptLevel = Int32.parse(option[2..]) }, opts)
    let args = ArrayList<String>(["cjc"])
    let features = ArrayList<String>()
    // The shim takes TargetMachine settings per module. All remaining switches are
    // registered LLVM command-line options shared by opt and llc in this process.
    let collect = { option: String =>
        if (option == "-function-sections") {
            cfg.functionSections = true
        } else if (option == "-data-sections") {
            cfg.dataSections = true
            cfg.useDefaultDataSections = false
        } else if (option.startsWith("-mcpu=")) {
            cfg.cpu = option["-mcpu=".size..]
        } else if (option.startsWith("-mattr=")) {
            features.add(option["-mattr=".size..])
        } else if (option.startsWith("--frame-pointer=")) {
            cfg.framePointer = option["--frame-pointer=".size..]
        } else if (option == "--relocation-model=pic") {
            cfg.relocMode = 2
        } else if (option == "--relocation-model=static") {
            cfg.relocMode = 1
        } else if (option == "--code-model=large") {
            cfg.codeModel = 1
        } else if (option == "-fp-contract=fast") {
            cfg.fastMathContract = true
        } else if (!args.contains(option)) {
            args.add(option)
        }
    }
    OPTSetOptions(collect, opts)
    LLCSetOptions(collect, opts)
    cfg.clArgs = args.toArray()
    cfg.features = String.join(features.toArray(), delimiter: ",")
    return cfg
}

class DriverFrontendOptions <: GlobalOptions {
    private let opts: DriverOptions
    private let initBackend: (Array<String>) -> (Bool, String)

    init(driver: Driver, initBackend!: (Array<String>) -> (Bool, String) = InitInProcessLLVMBackend) {
        super(driver.driverOptions)
        opts = driver.driverOptions
        this.initBackend = initBackend
        objectReady = Some({ file: TempFileInfo =>
            driver.streamObjects[file.filePath] = file
            true
        })
    }

    public func PrepareFinalizedBitcode(total: Int64): Unit {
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
    if (opts.adaptiveOptimizedAPC && opts.GetJobs() > 1 && !opts.saveTemps &&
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
        frontendInstance.core.GetAllCHIRPackages().size <= 1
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
