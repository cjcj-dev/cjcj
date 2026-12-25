package cjcj::option

@When[os != "Windows" && os != "JS"]
import std.runtime.*

@When[os != "Windows"]
foreign {
    func _exit(status: Int32): Unit
}

@When[os == "Windows"]
foreign {
    func SetConsoleCtrlHandler(handler: WindowsConsoleHandler, add: Int32): Int32
    func CJCJ_RegisterWindowsExceptionHandler(): Unit
}

// These handlers share the manager's package to avoid utils -> option -> utils.
// C++ fc3fb2b4 src/Utils/SignalUnix.cpp:76-92; SignalWin.cpp:19-29,62-75.
// On Windows, the unhandled-exception filter is installed in pure C
// (runtime_shim/cjc_runtime_config.c) so fatal faults never allocate on the
// managed heap or return a negative NTSTATUS to SEH.
@When[os == "Windows"]
private let TRUE: Int32 = 1

@When[os == "Windows"]
private type WindowsConsoleHandler = CFunc<(UInt32) -> Bool>

@When[os == "Windows"]
private func windowsConsoleCtrlHandler(ctrlType: UInt32): Bool {
    let _ = ctrlType
    TempFileManager.Instance().DeleteTempFilesSignalSafe()
    return false
}

@When[os == "Windows"]
private let windowsConsoleCtrlHandlerC: WindowsConsoleHandler = { ctrlType: UInt32 =>
    windowsConsoleCtrlHandler(ctrlType)
}

@When[os == "Windows"]
public func RegisterCrashExceptionHandler(): Unit {
    unsafe {
        CJCJ_RegisterWindowsExceptionHandler()
    }
}

@When[os != "Windows" && os != "JS"]
private func ctrlCSignalHandler(signum: Int32): Bool {
    TempFileManager.Instance().DeleteTempFilesSignalSafe()
    unsafe {
        _exit(signum + 128)
    }
    return true
}

@When[os != "Windows" && os != "JS"]
public func RegisterCrtlCSignalHandler(): Unit {
    try {
        registerSignalHandler(Signal.SIGINT, ctrlCSignalHandler)
    } catch (e: Exception) {
        ()
    }
}

@When[os == "JS"]
public func RegisterCrtlCSignalHandler(): Unit {
    ()
}

@When[os == "Windows"]
public func RegisterCrtlCSignalHandler(): Unit {
    unsafe {
        let _ = SetConsoleCtrlHandler(windowsConsoleCtrlHandlerC, TRUE)
    }
}

