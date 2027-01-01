package cjc

import cjcj::basic.Errorln
import cjcj::driver.StringifyEnvironment
import cjcj::frontend.{CompilerInstance, CompilerInvocation, DiagnosticEngine, MacroHostAdapter}
import cjcj::macro_pkg.{MacroCollector, MacroEvaluation, MacroProcMsger, RuntimeInit}
import cjcj::utils.{FileUtil, IsPipeDescriptor}
import std.collection.*
import std.convert.*
import std.sync.*

private let IDX_OF_READ_HANDLE: Int64 = 1
private let IDX_OF_WRITE_HANDLE: Int64 = 2
private let IDX_OF_ENABLE_PARA: Int64 = 3
private let IDX_OF_CJC_FOLDER: Int64 = 4
private let IDX_OF_PPID: Int64 = 5

@When[os == "Windows"]
private let MACRO_SRV_ARGS_NUM: Int64 = 5
@When[os != "Windows"]
private let MACRO_SRV_ARGS_NUM: Int64 = 6

@When[os == "Windows"]
private let IS_WINDOWS_HOST: Bool = true
@When[os != "Windows"]
private let IS_WINDOWS_HOST: Bool = false

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private let PARENT_CHECK_TICKS: Int64 = 20
@When[os == "Linux" || os == "macOS" || os == "iOS"]
private let PARENT_CHECK_STEP_MS: Int64 = 100

@When[os == "Linux" || os == "macOS" || os == "iOS"]
foreign {
    func close(fd: Int32): Int32
    func kill(pid: Int32, sig: Int32): Int32
    func _exit(status: Int32): Unit
}

@When[os == "Linux"]
foreign {
    func __errno_location(): CPointer<Int32>
    func sigaction(sig: Int32, action: CPointer<Unit>, previous: CPointer<Unit>): Int32
}

@When[os == "macOS" || os == "iOS"]
foreign {
    func __error(): CPointer<Int32>
    func fcntl(fd: Int32, cmd: Int32, ...): Int32
}

@When[os == "Windows"]
foreign {
    func GetNamedPipeInfo(hNamedPipe: CPointer<Unit>, lpFlags: CPointer<UInt32>,
        lpOutBufferSize: CPointer<UInt32>, lpInBufferSize: CPointer<UInt32>,
        lpMaxInstanceCount: CPointer<UInt32>): Int32
    func CloseHandle(handle: CPointer<Unit>): Int32
}

@When[os == "Linux"]
private func readErrno(): Int32 {
    return unsafe { __errno_location().read() }
}

@When[os == "macOS" || os == "iOS"]
private func readErrno(): Int32 {
    return unsafe { __error().read() }
}

@When[os == "Linux"]
private func suppressBrokenPipeSignal(_: Int32): Unit {
    try (storage = LibC.malloc<UIntNative>(count: 64).asResource()) {
        unsafe {
            if (storage.value.isNull()) { return }
            let action = CPointer<Unit>(storage.value)
            if (sigaction(13, CPointer<Unit>(), action) != 0) { return }
            if (storage.value.read() != 0) { return }
            storage.value.write(1) // SIG_IGN
            let _ = sigaction(13, action, CPointer<Unit>())
        }
    }
}

@When[os == "macOS" || os == "iOS"]
private func suppressBrokenPipeSignal(writeFd: Int32): Unit {
    // F_SETNOSIGPIPE = 73 on Darwin.
    unsafe { let _ = fcntl(writeFd, 73, 1i32) }
}

private func isDecimalNumber(text: String): Bool {
    if (text.isEmpty()) {
        return false
    }
    for (byte in text.toArray()) {
        if (byte < b'0' || byte > b'9') {
            return false
        }
    }
    return true
}

@When[os == "Windows"]
private func validatePlatformHandleArgs(args: Array<String>): Bool {
    if (UIntNative.tryParse(args[IDX_OF_READ_HANDLE]).isNone() ||
        UIntNative.tryParse(args[IDX_OF_WRITE_HANDLE]).isNone()) {
        Errorln("Macro srv: Arg of pipe handle is out of range")
        return false
    }
    return true
}

@When[os != "Windows"]
private func validatePlatformHandleArgs(args: Array<String>): Bool {
    if (let Some(readFd) <- Int32.tryParse(args[IDX_OF_READ_HANDLE])) {
        if (readFd < 0) {
            Errorln("Macro srv: Arg of read handle is not number")
            return false
        }
    } else {
        Errorln("Macro srv: Arg of read handle is not number")
        return false
    }
    if (let Some(writeFd) <- Int32.tryParse(args[IDX_OF_WRITE_HANDLE])) {
        if (writeFd < 0) {
            Errorln("Macro srv: Arg of write handle is not number")
            return false
        }
    } else {
        Errorln("Macro srv: Arg of write handle is not number")
        return false
    }
    if (let Some(ppid) <- Int32.tryParse(args[IDX_OF_PPID])) {
        if (ppid <= 0) {
            Errorln("Macro srv: Arg of ppid is not number")
            return false
        }
    } else {
        Errorln("Macro srv: Arg of ppid is not number")
        return false
    }
    return true
}

func IsMacroServerArgsValid(args: Array<String>): Bool {
    if (args.size != MACRO_SRV_ARGS_NUM) {
        Errorln("Macro srv: Incorrect number of args, " + args.size.toString() + " : " +
            MACRO_SRV_ARGS_NUM.toString())
        return false
    }
    if (!isDecimalNumber(args[IDX_OF_READ_HANDLE])) {
        Errorln("Macro srv: Arg of read handle is not number")
        return false
    }
    if (!isDecimalNumber(args[IDX_OF_WRITE_HANDLE])) {
        Errorln("Macro srv: Arg of write handle is not number")
        return false
    }
    if (args.size > IDX_OF_PPID && !isDecimalNumber(args[IDX_OF_PPID])) {
        Errorln("Macro srv: Arg of ppid is not number")
        return false
    }
    if (args[IDX_OF_CJC_FOLDER].isEmpty()) {
        Errorln("Macro srv: Arg of cjc folder is empty")
        return false
    }
    return validatePlatformHandleArgs(args)
}

func ResolveMacroServerPaths(rawCjcPath: String, envCangjieHome: Option<String>,
    isWindows!: Bool = IS_WINDOWS_HOST): (String, String) {
    let cjcPath = if (rawCjcPath.endsWith("\"")) {
        rawCjcPath[0..(rawCjcPath.size - 1)] + "\\"
    } else {
        rawCjcPath
    }
    let exeName = if (isWindows) { "cjc.exe" } else { "cjc" }
    let exePath = if (FileUtil.IsDir(cjcPath)) {
        FileUtil.JoinPath(cjcPath, exeName)
    } else {
        cjcPath
    }
    let absExe = FileUtil.GetAbsPath(exePath) ?? exePath
    let detectedHome = FileUtil.GetDirPath(FileUtil.GetDirPath(absExe))
    let cangjieHome = envCangjieHome ?? detectedHome
    return (exePath, cangjieHome)
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func checkServerPipes(hRead: Int32, hWrite: Int32): Bool {
    if (!IsPipeDescriptor(hRead)) {
        Errorln("Macro srv: Read pipe is not available")
        return false
    }
    if (!IsPipeDescriptor(hWrite)) {
        unsafe { let _ = close(hRead) }
        Errorln("Macro srv: Write pipe is not available")
        return false
    }
    return true
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func closeServerPipes(): Unit {
    let msger = MacroProcMsger.GetInstance()
    synchronized(msger.mutex) {
        unsafe {
            let readFd = msger.pipefdP2C.read()
            if (readFd >= 0) {
                let _ = close(readFd)
                msger.pipefdP2C.write(-1)
            }
            let writeFd = (msger.pipefdC2P + 1).read()
            if (writeFd >= 0) {
                let _ = close(writeFd)
                (msger.pipefdC2P + 1).write(-1)
            }
        }
    }
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func monitorParentProcess(ppid: Int32, done: AtomicBool): Unit {
    while (!done.load()) {
        var tick: Int64 = 0
        while (tick < PARENT_CHECK_TICKS) {
            if (done.load()) { return }
            sleep(Duration.millisecond * PARENT_CHECK_STEP_MS)
            tick++
        }
        if (done.load()) { return }
        if (unsafe { kill(ppid, 0) } != 0 && readErrno() != 1i32) {
            Errorln("Macro srv: parent process exited")
            closeServerPipes()
            try {
                RuntimeInit.GetInstance().CloseRuntime()
            } catch (_: Exception) {
                ()
            }
            unsafe { _exit(1i32) }
        }
    }
}

@When[os == "Windows"]
private func rawValueToHandle(value: UIntNative): CPointer<Unit> {
    var handle = CPointer<Unit>()
    try (slot = LibC.malloc<UIntNative>().asResource()) {
        if (!slot.value.isNull()) {
            unsafe {
                slot.value.write(value)
                handle = CPointer<CPointer<Unit>>(slot.value).read()
            }
        }
    }
    return handle
}

@When[os == "Windows"]
private func checkServerPipes(hRead: CPointer<Unit>, hWrite: CPointer<Unit>): Bool {
    let nullU32 = CPointer<UInt32>()
    if (hRead.isNull() || unsafe { GetNamedPipeInfo(hRead, nullU32, nullU32, nullU32, nullU32) } == 0) {
        Errorln("Macro srv: Read handle is not available")
        return false
    }
    if (hWrite.isNull() || unsafe { GetNamedPipeInfo(hWrite, nullU32, nullU32, nullU32, nullU32) } == 0) {
        unsafe { let _ = CloseHandle(hRead) }
        Errorln("Macro srv: Write handle is not available")
        return false
    }
    return true
}

@When[os == "Windows"]
private func closeServerPipes(): Unit {
    let msger = MacroProcMsger.GetInstance()
    synchronized(msger.mutex) {
        if (!msger.hChildRead.isNull()) {
            unsafe { let _ = CloseHandle(msger.hChildRead) }
            msger.hChildRead = CPointer<Unit>()
        }
        if (!msger.hChildWrite.isNull()) {
            unsafe { let _ = CloseHandle(msger.hChildWrite) }
            msger.hChildWrite = CPointer<Unit>()
        }
    }
}

private func buildMacroServerInstance(args: Array<String>, diag: DiagnosticEngine): (CompilerInvocation, CompilerInstance) {
    let invocation = CompilerInvocation()
    let opts = invocation.globalOptions
    opts.ReadPathsFromEnvironmentVars(StringifyEnvironment())
    let envHome = if (opts.environment.cangjieHome.hasValue) {
        Some(opts.environment.cangjieHome.value)
    } else {
        None<String>
    }
    let (exePath, home) = ResolveMacroServerPaths(args[IDX_OF_CJC_FOLDER], envHome)
    opts.executablePath = exePath
    opts.enableParallelMacro = args[IDX_OF_ENABLE_PARA] == "1"
    opts.cangjieHome = home
    return (invocation, CompilerInstance(invocation, diag))
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
func RunMacroServer(args: Array<String>, monitorParent!: Bool = true): Int64 {
    if (!IsMacroServerArgsValid(args)) {
        return 1
    }
    let hRead = Int32.parse(args[IDX_OF_READ_HANDLE])
    let hWrite = Int32.parse(args[IDX_OF_WRITE_HANDLE])
    let ppid = Int32.parse(args[IDX_OF_PPID])
    if (!checkServerPipes(hRead, hWrite)) {
        return 1
    }
    suppressBrokenPipeSignal(hWrite)
    let diag = DiagnosticEngine()
    let done = AtomicBool(false)
    let msger = MacroProcMsger.GetInstance()
    synchronized(msger.mutex) {
        msger.SetSrvPipeHandle(hRead, hWrite)
    }
    var runtimeInitialized = false
    try {
        let (invocation, ci) = buildMacroServerInstance(args, diag)
        if (monitorParent) {
            let _ = spawn { monitorParentProcess(ppid, done) }
        }
        let initArgs = ArrayList<(String, String)>()
        for ((key, value) in invocation.globalOptions.environment.allVariables) {
            initArgs.add((key, value))
        }
        let runtimeLibPath = invocation.GetRuntimeLibPath()
        if (!RuntimeInit.GetInstance().InitRuntime(runtimeLibPath, initArgs: initArgs)) {
            Errorln("Macro srv: Cannot initialize macro runtime: " + runtimeLibPath)
            return 1
        }
        runtimeInitialized = true
        let evaluator = MacroEvaluation(MacroHostAdapter(ci), MacroCollector(), false)
        evaluator.ExecuteEvalSrvTask()
        return 0
    } catch (e: Exception) {
        Errorln("Macro srv: " + e.message)
        return 1
    } finally {
        done.store(true)
        if (runtimeInitialized) {
            try {
                RuntimeInit.GetInstance().CloseRuntime()
            } catch (e: Exception) {
                Errorln("Macro srv: CloseRuntime failed: " + e.message)
            }
        }
        closeServerPipes()
        diag.close()
    }
}

@When[os == "Windows"]
func RunMacroServer(args: Array<String>, monitorParent!: Bool = true): Int64 {
    let _ = monitorParent
    if (!IsMacroServerArgsValid(args)) {
        return 1
    }
    let hRead = rawValueToHandle(UIntNative.parse(args[IDX_OF_READ_HANDLE]))
    let hWrite = rawValueToHandle(UIntNative.parse(args[IDX_OF_WRITE_HANDLE]))
    if (!checkServerPipes(hRead, hWrite)) {
        return 1
    }
    let diag = DiagnosticEngine()
    let msger = MacroProcMsger.GetInstance()
    synchronized(msger.mutex) {
        msger.SetSrvPipeHandle(hRead, hWrite)
    }
    var runtimeInitialized = false
    try {
        let (invocation, ci) = buildMacroServerInstance(args, diag)
        let initArgs = ArrayList<(String, String)>()
        for ((key, value) in invocation.globalOptions.environment.allVariables) {
            initArgs.add((key, value))
        }
        let runtimeLibPath = invocation.GetRuntimeLibPath()
        if (!RuntimeInit.GetInstance().InitRuntime(runtimeLibPath, initArgs: initArgs)) {
            Errorln("Macro srv: Cannot initialize macro runtime: " + runtimeLibPath)
            return 1
        }
        runtimeInitialized = true
        let evaluator = MacroEvaluation(MacroHostAdapter(ci), MacroCollector(), false)
        evaluator.ExecuteEvalSrvTask()
        return 0
    } catch (e: Exception) {
        Errorln("Macro srv: " + e.message)
        return 1
    } finally {
        if (runtimeInitialized) {
            try {
                RuntimeInit.GetInstance().CloseRuntime()
            } catch (e: Exception) {
                Errorln("Macro srv: CloseRuntime failed: " + e.message)
            }
        }
        closeServerPipes()
        diag.close()
    }
}

@When[os == "JS"]
func RunMacroServer(_: Array<String>, monitorParent!: Bool = true): Int64 {
    let _ = monitorParent
    Errorln("Macro srv: unsupported on JS target")
    return 1
}
