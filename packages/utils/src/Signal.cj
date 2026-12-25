package cjcj::utils

@When[os != "Windows" && os != "JS"]
import std.runtime.*

@When[os != "Windows"]
public let SIGNAL_MSG_PART_ONE: String = "Interrupt signal ("

@When[os == "Windows"]
public let SIGNAL_MSG_PART_ONE: String = "Windows unexpected exception code ("

public let SIGNAL_MSG_PART_TWO: String = ") received."

foreign {
    func _exit(status: Int32): Unit
}

@When[os != "Windows" && os != "JS"]
foreign {
    func CJCJ_EnsureAltSignalStack(): Int32
}

@When[os == "Windows"]
foreign {
    func CJCJ_RegisterWindowsSignalHandler(): Unit
}

@When[os != "Windows" && os != "JS"]
private func crashSignalHandler(signum: Int32): Bool {
    threadDelaySynchronizer()
    writeICEMessage(Int64(signum))
    ICE.RemoveTempFileSignalSafe()
    unsafe {
        _exit(signum + 128)
    }
    return true
}

@When[os == "macOS" || os == "iOS"]
private let SIGBUS_NUM: Int32 = 10

@When[os != "Windows" && os != "macOS" && os != "iOS"]
private let SIGBUS_NUM: Int32 = 7

@When[os != "Windows" && os != "JS"]
public func RegisterCrashSignalHandler(): Unit {
    let signals = [
        Signal(6, "abort"),
        Signal(SIGBUS_NUM, "bus error"),
        Signal(8, "floating point exception"),
        Signal(4, "illegal instruction"),
        Signal(11, "segmentation fault"),
        Signal(5, "trace/breakpoint trap")
    ]
    for (sig in signals) {
        try {
            registerSignalHandler(sig, crashSignalHandler)
        } catch (e: Exception) {
            ()
        }
    }
}

@When[os == "Windows"]
public func RegisterCrashSignalHandler(): Unit {
    // Installed in pure C (runtime_shim/cjc_runtime_config.c) so SIGABRT/SIGSEGV
    // never re-enter managed allocation or GC locks during runtime fatal aborts.
    unsafe {
        CJCJ_RegisterWindowsSignalHandler()
    }
}

@When[os == "JS"]
public func RegisterCrashSignalHandler(): Unit {
    ()
}

@When[os != "Windows" && os != "JS"]
public func CreateAltSignalStack(): Unit {
    // The native helper owns query/install and pthread-exit cleanup in one
    // C2N invocation; Cangjie tasks can migrate between native threads.
    let error = unsafe { CJCJ_EnsureAltSignalStack() }
    if (error != 0) {
        InternalError("Failed to create a backup stack for the thread (native error ${error}).")
    }
}

@When[os == "Windows" || os == "JS"]
public func CreateAltSignalStack(): Unit {
    ()
}
