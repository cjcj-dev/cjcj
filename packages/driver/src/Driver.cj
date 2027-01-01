package cjcj::driver

import std.collection.*
import cjcj::basic.{DEFAULT_POSITION, DiagKindRefactor, PrintVersion, TimeTrace}
import cjcj::frontend.DiagnosticEngine
import cjcj::incremental_compilation.{AtomicCopyFileToCache, CGUPendingEntry}
import cjcj::option.{ArgInstanceType, ArgList, ArgListEntry, CreateOptionTable, Group}
import cjcj::utils.{ConcurrencyBudget, ProfileRecorder, ProfileRecorderType}

private func IsWarningArg(arg: String): Bool {
    return arg.startsWith("-Woff") || arg.startsWith("--warn-off") || arg.startsWith("-Won") ||
        arg.startsWith("--warn-on")
}

public class Driver {
    public let args: Array<String>
    public let diag: DiagnosticEngine
    public let driverOptions: DriverOptions = DriverOptions()
    public let argList: ArgList = ArgList()
    public let executableName: String
    public var cangjieHome: String

    // Keep the main diagnostic engine for the lifetime of the driver.
    public init(args: Array<String>, diag: DiagnosticEngine, executableName!: String = "cjc") {
        this.args = args
        this.diag = diag
        this.executableName = executableName
        driverOptions.executablePath = executableName
        let exeDir = FileUtil.GetDirPath(FileUtil.GetAbsPath(executableName) ?? executableName)
        cangjieHome = FileUtil.GetDirPath(exeDir)
    }

    public func ParseArgs(): Bool {
        if (!CreateOptionTable(frontendMode: false).ParseArgs(args, argList)) {
            return false
        }
        let warningArgs = ArrayList<ArgListEntry>()
        let otherArgs = ArrayList<ArgListEntry>()
        for (entry in argList.entries) {
            if (entry.argInstanceType == ArgInstanceType.Option &&
                IsWarningArg(argList.optionArgs[entry.index].str)) {
                warningArgs.add(entry)
            } else {
                otherArgs.add(entry)
            }
        }
        argList.entries.clear()
        for (entry in warningArgs) { argList.entries.add(entry) }
        for (entry in otherArgs) { argList.entries.add(entry) }
        if (!driverOptions.ParseFromArgs(argList)) {
            return false
        }
        ConcurrencyBudget.Get().Configure(Int64(driverOptions.GetJobs()))
        if (!driverOptions.cangjieHome.isEmpty()) {
            cangjieHome = driverOptions.cangjieHome
        } else {
            driverOptions.cangjieHome = cangjieHome
        }
        driverOptions.SetCompilationCachedPath()
        return ExtractBCPackageNames()
    }

    public func ExtractBCPackageNames(): Bool {
        for (bcPath in driverOptions.bcInputFiles) {
            let (ok, packageName, error, message) = ReadBitcodeInputInfo(bcPath)
            if (!ok) {
                if (error == DiagKindRefactor.bc_file_open_failed) {
                    diag.DiagnoseRefactor(
                        DiagKindRefactor.bc_file_open_failed,
                        DEFAULT_POSITION,
                        arguments: [bcPath, message]
                    )
                } else if (error == DiagKindRefactor.bc_parse_failed) {
                    diag.DiagnoseRefactor(DiagKindRefactor.bc_parse_failed, DEFAULT_POSITION, arguments: [bcPath])
                } else {
                    diag.DiagnoseRefactor(
                        DiagKindRefactor.bc_invalid_package_name,
                        DEFAULT_POSITION,
                        arguments: [bcPath]
                    )
                }
                return false
            }
            driverOptions.bcPackageNames.add(packageName)
        }
        return true
    }

    public func EnvironmentSetup(environmentVars: HashMap<String, String>): Unit {
        driverOptions.ReadPathsFromEnvironmentVars(environmentVars)
        driverOptions.cangjieHome = if (driverOptions.environment.cangjieHome.hasValue) {
            driverOptions.environment.cangjieHome.value
        } else {
            cangjieHome
        }
    }

    let streamObjects = HashMap<String, TempFileInfo>()
    let pendingCGUObjects = ArrayList<CGUPendingEntry>()
    var pendingCachedAstStagePath: String = ""
    var pendingCachedAstFinalPath: String = ""

    internal func CommitPendingCachedAst(): Bool {
        if (pendingCachedAstStagePath.isEmpty() || pendingCachedAstFinalPath.isEmpty()) {
            return true
        }
        let staged = pendingCachedAstStagePath
        let target = pendingCachedAstFinalPath
        pendingCachedAstStagePath = ""
        pendingCachedAstFinalPath = ""
        let ok = AtomicCopyFileToCache(staged, target)
        let _ = FileUtil.Remove(staged)
        return ok
    }

    internal func DiscardPendingCachedAst(): Unit {
        if (!pendingCachedAstStagePath.isEmpty()) {
            let _ = FileUtil.Remove(pendingCachedAstStagePath)
            pendingCachedAstStagePath = ""
        }
        pendingCachedAstFinalPath = ""
    }

    public func ExecuteCompilation(): Bool {
        if (driverOptions.showUsage) {
            PrintUsage(driverOptions)
            if (!argList.GetInputs().isEmpty()) {
                eprintln("warning: cjc doesn't do compilation job in show usage mode.")
            }
            return true
        }
        if (driverOptions.enableVerbose || driverOptions.printVersionOnly) {
            PrintVersion()
        }
        if (driverOptions.printVersionOnly) {
            if (!argList.GetInputs().isEmpty()) {
                eprintln("warning: cjc doesn't do compilation job in version check mode.")
            }
            return true
        }
        if (driverOptions.enableTimer) {
            ProfileRecorder.Enable(true, `type`: ProfileRecorderType.TIMER)
        }
        if (driverOptions.enableMemoryCollect) {
            ProfileRecorder.Enable(true, `type`: ProfileRecorderType.MEMORY)
        }
        if (driverOptions.enableTimeTrace) {
            TimeTrace.Enable(driverOptions.timeTracePath)
        }
        // Every child process and frontend task has been joined when the session closes.
        let session = TempFileManager.Open(driverOptions, false) ?? return false
        var succeeded = false
        try (scope = session) {
            succeeded = CompileAndLink()
        }
        return succeeded
    }

    private func CompileAndLink(): Bool {
        if (!ExecuteFrontendPhase(this)) {
            DiscardPendingCachedAst()
            return false
        }
        try {
            if (driverOptions.outputMode == OutputMode.CJO) { return CommitPendingCachedAst() }
            if (driverOptions.frontendOutputFiles.isEmpty() && driverOptions.inputObjs.isEmpty()) {
                return CommitPendingCachedAst()
            }
            if (driverOptions.IsEmitCHIREnable() || driverOptions.outputMode == OutputMode.CHIR) {
                return CommitPendingCachedAst()
            }
            if (!TimeTrace.Scope<Bool>("llvm-opt+link", "compile toolchain", { => InvokeCompileToolchain() })) {
                return false
            }
            return CommitPendingCachedAst()
        } finally {
            DiscardPendingCachedAst()
        }
    }

    public func InvokeCompileToolchain(): Bool {
        let job = Job()
        if (!job.Assemble(driverOptions, this)) {
            return false
        }
        return job.Execute()
    }
}

public func PrintUsage(driverOptions: DriverOptions): Unit {
    let groups = [Group.GLOBAL, Group.DRIVER]
    CreateOptionTable().Usage(
        driverOptions.GetOptionsBackend(),
        groups,
        showExperimental: driverOptions.experimentalMode
    )
}
