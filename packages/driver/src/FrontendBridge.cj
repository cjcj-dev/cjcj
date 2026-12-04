package cjcj::driver

import std.collection.*
import cjcj::utils.ConcurrencyBudget
import cjcj::basic.DiagFormat as BasicDiagFormat
import cjcj::frontend.{CompilerInvocation, DumpAction, GlobalOptions}
import cjcj::frontend_tool.{DefaultCompilerInstance, Driver as FrontendToolDriver,
    DriverOptions as FrontendToolDriverOptions, ExecuteFrontendByDriver, IncrementalCompilerInstance,
    NeedCreateIncrementalCompilerInstance}
import cjcj::option.DiagFormat as OptionDiagFormat

public func ExecuteFrontendPhase(driver: Driver): Bool {
    if (!PrepareFrontendOutputs(driver.driverOptions)) {
        return false
    }
    let compilerInvocation = CompilerInvocation()
    compilerInvocation.globalOptions = GlobalOptions(driver.driverOptions)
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
    // A streamed module is released before its write or opt+llc start is known to have
    // succeeded; the stream has already reported the error.
    if (compilerInvocation.globalOptions.FinalizedStreamFailed()) {
        return false
    }
    if (driver.driverOptions.enableVerbose) {
        PrintFrontendCommand(driver.cangjieHome, driver.driverOptions.GenerateFrontendOptions())
    }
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

private func PrepareFrontendOutputs(opts: DriverOptions): Bool {
    if (!HasFrontendSourceInput(opts) || opts.IsEmitCHIREnable() ||
        !opts.frontendOutputFiles.isEmpty()) {
        return true
    }
    return true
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
    // Publish each source package's serialized .cjo into the output directory under its
    // package-qualified name. The frontend registers these outputs (RegisterCjoOutputs) with fileName
    // set to ToCjoFileName(pkg); the on-disk path is a hashed cached file, so it is renamed on publish
    // for the importer to resolve it. When -o names a directory (e.g. --compile-macro), that
    // directory is the output location; otherwise the .cjo sits next to the -o file.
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
