package cjcj::driver

import std.collection.*
import std.fs.removeIfExists
import cjcj::incremental_compilation.{AtomicCopyFileToCache, CGUContentHash, CGUObjectManifest, CGUPendingBatch}
import std.sort.*
import cjcj::utils.{ConcurrencyBudget, ConcurrencyLease, Semaphore}

public type ToolBatch = ArrayList<Tool>

private enum ArgKind {
    | Literal
    | DeferredDir
}

private class DeferredDirArgs {
    let dir: String
    let extension: String

    init(dir: String, extension: String) {
        this.dir = dir
        this.extension = extension
    }
}

@When[os == "Windows"]
private let FORMAT_MESSAGE_ALLOCATE_BUFFER: UInt32 = 0x00000100u32
@When[os == "Windows"]
private let FORMAT_MESSAGE_IGNORE_INSERTS: UInt32 = 0x00000200u32
@When[os == "Windows"]
private let FORMAT_MESSAGE_FROM_SYSTEM: UInt32 = 0x00001000u32
@When[os == "Windows"]
private let CP_UTF8: UInt32 = 65001u32

@When[os == "Windows"]
@C
struct STARTUPINFOA {
    var cb: UInt32
    var lpReserved: CString
    var lpDesktop: CString
    var lpTitle: CString
    var dwX: UInt32
    var dwY: UInt32
    var dwXSize: UInt32
    var dwYSize: UInt32
    var dwXCountChars: UInt32
    var dwYCountChars: UInt32
    var dwFillAttribute: UInt32
    var dwFlags: UInt32
    var wShowWindow: UInt16
    var cbReserved2: UInt16
    var lpReserved2: CPointer<UInt8>
    var hStdInput: CPointer<Unit>
    var hStdOutput: CPointer<Unit>
    var hStdError: CPointer<Unit>

    init() {
        cb = UInt32(sizeOf<STARTUPINFOA>())
        lpReserved = CString(CPointer<UInt8>())
        lpDesktop = CString(CPointer<UInt8>())
        lpTitle = CString(CPointer<UInt8>())
        dwX = 0u32
        dwY = 0u32
        dwXSize = 0u32
        dwYSize = 0u32
        dwXCountChars = 0u32
        dwYCountChars = 0u32
        dwFillAttribute = 0u32
        dwFlags = 0u32
        wShowWindow = 0u16
        cbReserved2 = 0u16
        lpReserved2 = CPointer<UInt8>()
        hStdInput = CPointer<Unit>()
        hStdOutput = CPointer<Unit>()
        hStdError = CPointer<Unit>()
    }
}

@When[os == "Windows"]
@C
struct PROCESS_INFORMATION {
    var hProcess: CPointer<Unit>
    var hThread: CPointer<Unit>
    var dwProcessId: UInt32
    var dwThreadId: UInt32

    init() {
        hProcess = CPointer<Unit>()
        hThread = CPointer<Unit>()
        dwProcessId = 0u32
        dwThreadId = 0u32
    }
}

@When[os == "Windows"]
foreign {
    func CreateProcessA(applicationName: CString, commandLine: CString, processAttributes: CPointer<Unit>,
        threadAttributes: CPointer<Unit>, inheritHandles: Int32, creationFlags: UInt32, environment: CPointer<Unit>,
        currentDirectory: CString, startupInfo: CPointer<STARTUPINFOA>,
        processInformation: CPointer<PROCESS_INFORMATION>): Int32
    func GetLastError(): UInt32
    func FormatMessageW(flags: UInt32, source: CPointer<Unit>, messageId: UInt32, languageId: UInt32,
        buffer: CPointer<CPointer<UInt16>>, size: UInt32, arguments: CPointer<Unit>): UInt32
    func LocalFree(memory: CPointer<Unit>): CPointer<Unit>
    func WideCharToMultiByte(codePage: UInt32, flags: UInt32, wideChars: CPointer<UInt16>,
        wideCharCount: Int32, multiByteChars: CPointer<UInt8>, multiByteCount: Int32,
        defaultChar: CString, usedDefaultChar: CPointer<Int32>): Int32
}

public func MakeSingleToolBatch(tool: Tool): ToolBatch {
    let result = ArrayList<Tool>()
    result.add(tool)
    return result
}

@When[os == "macOS"]
private let DYNAMIC_LIBRARY_PATH_ENV: String = "DYLD_LIBRARY_PATH"

@When[os != "macOS" && os != "Windows"]
private let DYNAMIC_LIBRARY_PATH_ENV: String = "LD_LIBRARY_PATH"

@When[os == "macOS"]
private let DYNAMIC_PRELOAD_ENV: String = "DYLD_INSERT_LIBRARIES"

@When[os != "macOS" && os != "Windows"]
private let DYNAMIC_PRELOAD_ENV: String = "LD_PRELOAD"

@When[os != "Windows"]
foreign {
    func posix_spawn(
        pid: CPointer<Int32>,
        path: CString,
        fileActions: CPointer<Unit>,
        attrp: CPointer<Unit>,
        argv: CPointer<CString>,
        envp: CPointer<CString>
    ): Int32
    func posix_spawnp(
        pid: CPointer<Int32>,
        file: CString,
        fileActions: CPointer<Unit>,
        attrp: CPointer<Unit>,
        argv: CPointer<CString>,
        envp: CPointer<CString>
    ): Int32
    func strerror(errnum: Int32): CString
    func free(ptr: CString): Unit
}

@When[os != "Windows"]
private func FreeCStringList(values: ArrayList<CString>): Unit {
    for (value in values) {
        if (!value.isNull()) {
            unsafe { free(value) }
        }
    }
}

@When[os != "Windows"]
private func WriteNativeStringArray(
    values: Array<String>,
    target: CPointer<CString>,
    allocatedStrings: ArrayList<CString>
): Bool {
    var idx: Int64 = 0
    while (idx < values.size) {
        let nativeString = unsafe { LibC.mallocCString(values[idx]) }
        if (nativeString.isNull()) {
            return false
        }
        allocatedStrings.add(nativeString)
        unsafe { (target + idx).write(nativeString) }
        idx++
    }
    unsafe { (target + values.size).write(CString(CPointer<UInt8>())) }
    return true
}

@When[os != "Windows"]
private func GetSystemErrorMessage(error: Int32): String {
    let message = unsafe { strerror(error) }
    if (message.isNull()) {
        return "Unknown system error code: ${error}"
    }
    let text = message.toString()
    return if (text.isEmpty()) { "Unknown system error code: ${error}" } else { text }
}

// Mirrors Driver/Tool.cpp:39-70.
@When[os == "Windows"]
private func GetSystemErrorMessage(error: UInt32): String {
    if (error == 0u32) {
        return ""
    }
    var result: String = ""
    try (messagePtr = LibC.malloc<CPointer<UInt16>>().asResource()) {
        if (messagePtr.value.isNull()) {
            return "Unknown system error code: " + error.toString()
        }
        unsafe { messagePtr.value.write(CPointer<UInt16>()) }
        let size = unsafe {
            FormatMessageW(FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM |
                FORMAT_MESSAGE_IGNORE_INSERTS, CPointer<Unit>(), error, 0x00000409u32,
                messagePtr.value, 0u32, CPointer<Unit>())
        }
        let wideMessage = unsafe { messagePtr.value.read() }
        if (size == 0u32 || wideMessage.isNull()) {
            return "Unknown system error code: " + error.toString()
        }
        let utf8Size = unsafe {
            WideCharToMultiByte(CP_UTF8, 0u32, wideMessage, Int32(size), CPointer<UInt8>(), 0,
                CString(CPointer<UInt8>()), CPointer<Int32>())
        }
        if (utf8Size <= 0) {
            let _ = unsafe { LocalFree(CPointer<Unit>(wideMessage)) }
            return "Unknown system error code: " + error.toString()
        }
        try (utf8Buffer = LibC.malloc<UInt8>(count: Int64(utf8Size) + 1).asResource()) {
            if (utf8Buffer.value.isNull()) {
                let _ = unsafe { LocalFree(CPointer<Unit>(wideMessage)) }
                return "Unknown system error code: " + error.toString()
            }
            let converted = unsafe {
                WideCharToMultiByte(CP_UTF8, 0u32, wideMessage, Int32(size), utf8Buffer.value, utf8Size,
                    CString(CPointer<UInt8>()), CPointer<Int32>())
            }
            let _ = unsafe { LocalFree(CPointer<Unit>(wideMessage)) }
            if (converted <= 0) {
                return "Unknown system error code: " + error.toString()
            }
            unsafe { (utf8Buffer.value + Int64(converted)).write(0u8) }
            result = CString(utf8Buffer.value).toString()
        }
    }
    while (result.endsWith("\r") || result.endsWith("\n")) {
        result = result[0..result.size - 1]
    }
    return result
}

public class Tool {
    public let toolType: ToolType
    public let name: String
    public let environmentVars: HashMap<String, String>
    private let args: ArrayList<String> = ArrayList<String>()
    private let argKinds: ArrayList<ArgKind> = ArrayList<ArgKind>()
    private let deferredArgMap: HashMap<Int64, Int64> = HashMap<Int64, Int64>()
    private let deferredDirArgs: ArrayList<DeferredDirArgs> = ArrayList<DeferredDirArgs>()
    private var ldLibraryPath: String = ""
    private var internalAction: Option<() -> Bool> = None
    // Started by Job after this tool succeeds, inside the same command batch.
    public let successors: ArrayList<Tool> = ArrayList<Tool>()

    public init(name: String, toolType: ToolType, environmentVars: HashMap<String, String>) {
        this.name = name
        this.toolType = toolType
        this.environmentVars = HashMap<String, String>()
        for ((key, value) in environmentVars) {
            this.environmentVars[key] = value
        }
    }

    public init(name: String, environment: HashMap<String, String>, action: () -> Bool) {
        this(name, ToolType.INTERNAL_IMPLEMENTED, environment)
        internalAction = Some(action)
    }

    public func GetArgs(): Array<String> {
        return args.toArray()
    }

    public func GetFullArgs(): Array<String> {
        let full = ArrayList<String>()
        full.add(name)
        for (arg in ExpandArgs()) {
            full.add(arg)
        }
        return full.toArray()
    }

    public func AppendArg(arg: String): Unit {
        args.add(arg)
        argKinds.add(ArgKind.Literal)
    }

    public func AppendArg(first: String, second: String): Unit {
        AppendArg(first)
        AppendArg(second)
    }

    public func AppendArgs(values: Array<String>): Unit {
        for (value in values) {
            AppendArg(value)
        }
    }

    public func AppendArgIf(condition: Bool, arg: String): Unit {
        if (condition) {
            AppendArg(arg)
        }
    }

    public func AppendMultiArgs(argStr: String): Unit {
        for (item in SplitString(argStr, " ")) {
            if (!item.isEmpty()) {
                args.add(item)
                argKinds.add(ArgKind.Literal)
            }
        }
    }

    public func AppendArgsFromDirAtExecution(dir: String, extension: String): Unit {
        let deferredIdx = deferredDirArgs.size
        deferredDirArgs.add(DeferredDirArgs(dir, extension))
        deferredArgMap[args.size] = deferredIdx
        args.add("<expand_dir:" + extension + ">")
        argKinds.add(ArgKind.DeferredDir)
    }

    private func ExpandArgs(): Array<String> {
        if (deferredArgMap.isEmpty()) {
            return args.toArray()
        }
        let expandedArgs = ArrayList<String>()
        var pos: Int64 = 0
        while (pos < args.size) {
            if (match (argKinds[pos]) {
                case ArgKind.Literal => true
                case ArgKind.DeferredDir => false
            }) {
                expandedArgs.add(args[pos])
                pos++
                continue
            }
            let deferredArg = deferredDirArgs[deferredArgMap[pos]]
            let files = ArrayList<String>(FileUtil.GetAllFilesUnderCurrentPath(
                deferredArg.dir, FileUtil.GetFileExtension(deferredArg.extension)))
            sort(files)
            for (file in files) {
                expandedArgs.add(FileUtil.JoinPath(deferredArg.dir, file))
            }
            pos++
        }
        return expandedArgs.toArray()
    }

    public func AppendMultiArgs(values: Array<String>): Unit {
        for (value in values) {
            AppendMultiArgs(value)
        }
    }

    public func SetLdLibraryPath(newLdLibraryPath: String): Unit {
        ldLibraryPath = newLdLibraryPath
    }

    public func GetLdLibraryPath(): String {
        return ldLibraryPath
    }

    public func Run(): ToolFuture {
        return RunImpl(None)
    }

    public func RunWithLease(lease: ConcurrencyLease): ToolFuture {
        return RunImpl(Some(lease))
    }

    private func ReleaseLeaseIfPresent(lease: Option<ConcurrencyLease>): Unit {
        if (let Some(activeLease) <- lease) {
            activeLease.Release()
        }
    }

    private func ReleaseFailedAdmission(lease: Option<ConcurrencyLease>): Unit {
        if (let Some(activeLease) <- lease) {
            activeLease.Release()
        } else {
            Semaphore.Get().Release()
        }
    }

    private func WrapProcessFuture(future: ToolFuture, lease: Option<ConcurrencyLease>): ToolFuture {
        if (let Some(activeLease) <- lease) {
            return BudgetedToolFuture(future, activeLease)
        }
        return future
    }

    @When[os == "Windows"]
    private func RunImpl(lease: Option<ConcurrencyLease>, verbose!: Bool = false): ToolFuture {
        if (toolType == ToolType.INTERNAL_IMPLEMENTED) {
            if (verbose) { println(FileUtil.Normalize(GetCommandString())) }
            if (let Some(activeLease) <- lease) {
                return ThreadFuture(ConcurrencyBudget.Get().SpawnWithLease(
                    activeLease, { => InternalImplementedCommandExec() }))
            }
            Semaphore.Get().Acquire()
            return ThreadFuture(ConcurrencyBudget.Get().SpawnUnbudgeted({ => InternalImplementedCommandExec() }))
        }
        // Expand the deferred object lists before measuring and serializing.
        let commandLine = PrepareWindowsToolCommandLine(GetFullArgs())
        if (verbose) { println(commandLine) }
        if (TempFileManager.Instance().IsDeleted()) {
            ReleaseLeaseIfPresent(lease)
            return ErrorFuture("temporary files were deleted before command execution")
        }
        var processInfo = PROCESS_INFORMATION()
        try (startupInfo = LibC.malloc<STARTUPINFOA>().asResource(),
            processInformation = LibC.malloc<PROCESS_INFORMATION>().asResource(),
            nameCString = unsafe { LibC.mallocCString(name) }.asResource(),
            commandLineCString = unsafe { LibC.mallocCString(commandLine) }.asResource()) {
            if (startupInfo.value.isNull() || processInformation.value.isNull() || nameCString.value.isNull() ||
                commandLineCString.value.isNull()) {
                ReleaseLeaseIfPresent(lease)
                return ErrorFuture("failed to allocate process launch buffers")
            }
            unsafe {
                startupInfo.value.write(STARTUPINFOA())
                processInformation.value.write(PROCESS_INFORMATION())
            }
            if (let None <- lease) {
                Semaphore.Get().Acquire()
            }
            if (unsafe {
                CreateProcessA(nameCString.value, commandLineCString.value, CPointer<Unit>(), CPointer<Unit>(),
                    0, 0u32, CPointer<Unit>(), CString(CPointer<UInt8>()), startupInfo.value,
                    processInformation.value)
            } == 0) {
                let error = unsafe { GetLastError() }
                ReleaseFailedAdmission(lease)
                return ErrorFuture(GetSystemErrorMessage(error))
            }
            processInfo = unsafe { processInformation.value.read() }
        }
        return WrapProcessFuture(WindowsProcessFuture(processInfo.hProcess, processInfo.hThread), lease)
    }

    @When[os != "Windows"]
    private func RunImpl(lease: Option<ConcurrencyLease>, verbose!: Bool = false): ToolFuture {
        if (verbose) { println(FileUtil.Normalize(GetCommandString())) }
        if (toolType == ToolType.INTERNAL_IMPLEMENTED) {
            if (let Some(activeLease) <- lease) {
                return ThreadFuture(ConcurrencyBudget.Get().SpawnWithLease(
                    activeLease, { => InternalImplementedCommandExec() }))
            }
            Semaphore.Get().Acquire()
            return ThreadFuture(ConcurrencyBudget.Get().SpawnUnbudgeted({ => InternalImplementedCommandExec() }))
        }
        let argvValues = GetFullArgs()
        let environmentValues = BuildEnvironmentVector()
        let allocatedStrings = ArrayList<CString>()
        var pid: Int32 = 0
        try (pidPtr = LibC.malloc<Int32>().asResource(),
            argvPtr = LibC.malloc<CString>(count: argvValues.size + 1).asResource(),
            envpPtr = LibC.malloc<CString>(count: environmentValues.size + 1).asResource(),
            nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            if (pidPtr.value.isNull() || argvPtr.value.isNull() || envpPtr.value.isNull() || nameCString.value.isNull()) {
                FreeCStringList(allocatedStrings)
                ReleaseLeaseIfPresent(lease)
                return ErrorFuture("failed to allocate process launch buffers")
            }
            if (!WriteNativeStringArray(argvValues, argvPtr.value, allocatedStrings)) {
                FreeCStringList(allocatedStrings)
                ReleaseLeaseIfPresent(lease)
                return ErrorFuture("failed to allocate process arguments")
            }
            if (!WriteNativeStringArray(environmentValues, envpPtr.value, allocatedStrings)) {
                FreeCStringList(allocatedStrings)
                ReleaseLeaseIfPresent(lease)
                return ErrorFuture("failed to allocate process environment")
            }
            if (let None <- lease) {
                Semaphore.Get().Acquire()
            }
            let spawnStatus = unsafe {
                if (name.contains("/")) {
                    posix_spawn(pidPtr.value, nameCString.value, CPointer<Unit>(), CPointer<Unit>(),
                        argvPtr.value, envpPtr.value)
                } else {
                    posix_spawnp(pidPtr.value, nameCString.value, CPointer<Unit>(), CPointer<Unit>(),
                        argvPtr.value, envpPtr.value)
                }
            }
            FreeCStringList(allocatedStrings)
            if (spawnStatus != 0) {
                ReleaseFailedAdmission(lease)
                return ErrorFuture(GetSystemErrorMessage(spawnStatus))
            }
            pid = unsafe { pidPtr.value.read() }
        }
        return WrapProcessFuture(LinuxProcessFuture(pid), lease)
    }

    public func Execute(verbose: Bool): ToolFuture {
        if (TempFileManager.Instance().IsDeleted()) {
            return ErrorFuture("temporary files were deleted before command execution")
        }
        return RunImpl(None, verbose: verbose)
    }

    public func ExecuteWithLease(verbose: Bool, lease: ConcurrencyLease): ToolFuture {
        try {
            if (TempFileManager.Instance().IsDeleted()) {
                lease.Release()
                return ErrorFuture("temporary files were deleted before command execution")
            }
            return RunImpl(Some(lease), verbose: verbose)
        } catch (e: Exception) {
            lease.Release()
            throw e
        }
    }

    public func GetName(): String {
        return name
    }

    public func GetCommandString(): String {
        return GenerateCommand()
    }

    @When[os == "Windows"]
    private func GenerateCommand(): String {
        let argBuilder = StringBuilder()
        for (arg in args) {
            argBuilder.append(FileUtil.GetQuoted(arg))
            argBuilder.append(" ")
        }
        let builder = StringBuilder()
        builder.append(FileUtil.GetQuoted(name))
        builder.append(" ")
        builder.append(argBuilder.toString())
        return "\"" + builder.toString() + "\""
    }

    @When[os != "Windows"]
    private func GenerateCommand(): String {
        let argBuilder = StringBuilder()
        for (arg in args) {
            argBuilder.append(GetSingleQuoted(arg))
            argBuilder.append(" ")
        }
        let builder = StringBuilder()
        if (!ldLibraryPath.isEmpty()) {
            builder.append(DYNAMIC_LIBRARY_PATH_ENV)
            builder.append("=")
            builder.append(GetSingleQuoted(ldLibraryPath))
            builder.append(":$")
            builder.append(DYNAMIC_LIBRARY_PATH_ENV)
            builder.append(" ")
        }
        builder.append(GetSingleQuoted(name))
        builder.append(" ")
        builder.append(argBuilder.toString())
        return builder.toString()
    }

    private func InternalImplementedCommandExec(): Bool {
        if (let Some(action) <- internalAction) { return action() }
        if (toolType == ToolType.INTERNAL_IMPLEMENTED && name == "RemoveFile") {
            let full = GetFullArgs()
            return !FileUtil.FileExist(full[1]) || FileUtil.Remove(full[1])
        }
        // Early, best-effort removal of a registered temporary; like DeleteTempFiles it never fails the job.
        if (toolType == ToolType.INTERNAL_IMPLEMENTED && name == "RemoveTemporary") {
            let full = GetFullArgs()
            if (full.size >= 2 && FileUtil.FileExist(full[1])) {
                let _ = FileUtil.Remove(full[1])
            }
            return true
        }
        if (toolType == ToolType.INTERNAL_IMPLEMENTED && name == "CacheCopy") {
            let full = GetFullArgs()
            if (full.size < 3) {
                return false
            }
            return CopyFile(full[1], full[2])
        }
        if (toolType == ToolType.INTERNAL_IMPLEMENTED && name == "CGUCacheStore") {
            let full = GetFullArgs()
            if (full.size < 3) {
                return false
            }
            return AtomicCopyFileToCache(full[1], full[2])
        }
        if (toolType == ToolType.INTERNAL_IMPLEMENTED && name == "CommitCGUCache") {
            let full = GetFullArgs()
            if (full.size < 2) { return false }
            let pendingPath = full[1]
            let pending = CGUPendingBatch.Read(pendingPath) ?? return true
            let manifestPaths = HashMap<String, String>()
            let staleFiles = ArrayList<String>()
            var idx: Int64 = 2
            while (idx + 1 < full.size) {
                if (full[idx] == "--remove-old") {
                    staleFiles.add(full[idx + 1])
                } else {
                    manifestPaths[full[idx]] = full[idx + 1]
                }
                idx += 2
            }
            let byPkg = HashMap<String, ArrayList<(Int64, Int64, CGUContentHash)>>()
            for (entry in pending.entries) {
                if (!byPkg.contains(entry.pkgName)) {
                    byPkg[entry.pkgName] = ArrayList<(Int64, Int64, CGUContentHash)>()
                }
                byPkg[entry.pkgName].add((entry.cguIdx, entry.splitNum, entry.hash))
            }
            var allOk = true
            for ((pkgName, items) in byPkg) {
                if (items.isEmpty()) { continue }
                let manifestPath = manifestPaths.get(pkgName) ?? continue
                let splitNum = items[0][1]
                let merged = HashMap<Int64, CGUContentHash>()
                if (FileUtil.FileExist(manifestPath)) {
                    if (let Some(existing) <- CGUObjectManifest.Read(manifestPath) && existing.splitNum == splitNum) {
                        for ((k, v) in existing.entries) { merged[k] = v }
                    }
                }
                for ((cguIdx, _, hash) in items) {
                    merged[cguIdx] = hash
                }
                if (!CGUObjectManifest(splitNum, entries: merged).WriteAtomic(manifestPath)) {
                    allOk = false
                }
            }
            if (allOk) {
                for (oldPath in staleFiles) {
                    try { let _ = removeIfExists(oldPath) } catch (_: Exception) {}
                }
                try { let _ = removeIfExists(pendingPath) } catch (_: Exception) {}
            }
            return allOk
        }
        return false
    }

    @When[os != "Windows"]
    public func BuildEnvironmentVector(): Array<String> {
        let variables = GetProcessEnvironment()
        let environment = ArrayList<String>()
        for ((key, value) in variables) { environment.add(key + "=" + value) }
        return environment.toArray()
    }

    @When[os == "Windows"]
    func GetProcessEnvironment(): HashMap<String, String> { environmentVars }

    @When[os != "Windows"]
    func GetProcessEnvironment(): HashMap<String, String> {
        let environment = HashMap<String, String>()
        if (!ldLibraryPath.isEmpty()) {
            let inherited = environmentVars.get(DYNAMIC_LIBRARY_PATH_ENV) ?? ""
            let value = if (inherited.isEmpty()) { ldLibraryPath } else { ldLibraryPath + ":" + inherited }
            environment[DYNAMIC_LIBRARY_PATH_ENV] = value
        } else if (let Some(value) <- environmentVars.get(DYNAMIC_LIBRARY_PATH_ENV)) {
            environment[DYNAMIC_LIBRARY_PATH_ENV] = value
        }
        for ((key, value) in environmentVars) {
            if (IsBlockedEnvironmentVariable(key)) {
                continue
            }
            if (key == DYNAMIC_LIBRARY_PATH_ENV) {
                continue
            }
            environment[key] = value
        }
        return environment
    }

}

@When[os != "Windows"]
private func IsBlockedEnvironmentVariable(key: String): Bool {
    return key == DYNAMIC_LIBRARY_PATH_ENV || key == DYNAMIC_PRELOAD_ENV || key == "LD_AUDIT" ||
        key == "LD_DEBUG" || key == "LD_PROFILE" || key == "LD_TRACE_LOADED_OBJECTS" ||
        key == "DYLD_FRAMEWORK_PATH" || key == "DYLD_FALLBACK_FRAMEWORK_PATH" || key == "DYLD_FALLBACK_LIBRARY_PATH" ||
        key == "DYLD_VERSIONED_FRAMEWORK_PATH" || key == "DYLD_VERSIONED_LIBRARY_PATH" ||
        key == "DYLD_PRINT_LIBRARIES" || key == "DYLD_PRINT_TO_FILE" || key == "RUSTC_WRAPPER" ||
        key.startsWith("LLVM_SYS_") || key.startsWith("MLIR_SYS_") || key.startsWith("TABLEGEN_")
}
