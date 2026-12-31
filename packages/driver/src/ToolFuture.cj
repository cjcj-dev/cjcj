package cjcj::driver

import std.collection.*
import std.sync.{Condition, Mutex}
import cjcj::utils.ConcurrencyLease

@When[os != "Windows"]
private let WNOHANG: Int32 = 1
@When[os != "Windows"]
internal let EINTR: Int32 = 4

@When[os == "Linux"]
private let SYS_PIDFD_OPEN: IntNative = 434
@When[os == "Linux"]
private let POLLIN: Int16 = 1
@When[os == "Linux"]
private let ESRCH: Int32 = 3

@When[os == "macOS"]
private let EVFILT_PROC: Int16 = -5
@When[os == "macOS"]
private let EVFILT_USER: Int16 = -10
@When[os == "macOS"]
private let EV_ADD: UInt16 = 0x0001u16
@When[os == "macOS"]
private let EV_ONESHOT: UInt16 = 0x0010u16
@When[os == "macOS"]
private let NOTE_EXIT: UInt32 = 0x80000000u32
@When[os == "macOS"]
private let NOTE_TRIGGER: UInt32 = 0x01000000u32
@When[os == "macOS"]
private let KEVENT_WAKE_IDENT: UIntNative = 1

@When[os == "Windows"]
private let WAIT_OBJECT_0: UInt32 = 0u32
@When[os == "Windows"]
private let WAIT_FAILED: UInt32 = UInt32.Max
@When[os == "Windows"]
private let WAIT_INFINITE: UInt32 = UInt32.Max
@When[os == "Windows"]
private let WAIT_ABANDONED: UInt32 = 0x00000080u32
@When[os == "Windows"]
private let WAIT_TIMEOUT: UInt32 = 0x00000102u32
@When[os == "Windows"]
private let MAXIMUM_WAIT_OBJECTS: Int64 = 64

@When[os == "Linux"]
@C
struct PollFd {
    var fd: Int32
    var events: Int16
    var revents: Int16

    init(fd: Int32, events: Int16) {
        this.fd = fd
        this.events = events
        this.revents = 0
    }
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
@C
struct PipeFds {
    var readFd: Int32
    var writeFd: Int32

    init() {
        readFd = -1
        writeFd = -1
    }
}

@When[os == "macOS"]
@C
struct KEvent {
    var ident: UIntNative
    var filter: Int16
    var flags: UInt16
    var fflags: UInt32
    var data: IntNative
    var udata: CPointer<Unit>

    init(ident: UIntNative, filter: Int16, flags: UInt16, fflags: UInt32) {
        this.ident = ident
        this.filter = filter
        this.flags = flags
        this.fflags = fflags
        this.data = 0
        this.udata = CPointer<Unit>()
    }
}

@When[os == "macOS"]
@C
struct Timespec {
    var tvSec: IntNative
    var tvNsec: IntNative

    init() {
        tvSec = 0
        tvNsec = 0
    }
}

@When[os != "Windows"]
foreign {
    func waitpid(pid: Int32, status: CPointer<Int32>, options: Int32): Int32
    func close(fd: Int32): Int32
    func write(fd: Int32, buf: CPointer<UInt8>, count: UIntNative): IntNative
}

@When[os == "Linux"]
foreign {
    func __errno_location(): CPointer<Int32>
    func syscall(number: IntNative, ...): IntNative
    func poll(fds: CPointer<PollFd>, nfds: UIntNative, timeout: Int32): Int32
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
foreign {
    func pipe(fds: CPointer<PipeFds>): Int32
}

@When[os == "macOS" || os == "iOS"]
foreign {
    func __error(): CPointer<Int32>
}

@When[os == "macOS"]
foreign {
    func kqueue(): Int32
    func kevent(kq: Int32, changelist: CPointer<KEvent>, nchanges: Int32,
        eventlist: CPointer<KEvent>, nevents: Int32, timeout: CPointer<Timespec>): Int32
}

@When[os == "Linux"]
private func WaitErrorNumber(): Int32 { return unsafe { __errno_location().read() } }

@When[os == "macOS" || os == "iOS"]
private func WaitErrorNumber(): Int32 { return unsafe { __error().read() } }

@When[os != "Linux" && os != "macOS" && os != "iOS"]
private func WaitErrorNumber(): Int32 { return 0 }

public func CurrentWaitErrorNumber(): Int32 { return WaitErrorNumber() }

@When[os == "Windows"]
foreign {
    func WaitForSingleObject(handle: CPointer<Unit>, milliseconds: UInt32): UInt32
    func WaitForMultipleObjects(count: UInt32, handles: CPointer<CPointer<Unit>>,
        waitAll: Int32, milliseconds: UInt32): UInt32
    func GetExitCodeProcess(process: CPointer<Unit>, exitCode: CPointer<UInt32>): Int32
    func CloseHandle(handle: CPointer<Unit>): Int32
    func CreateEventA(attributes: CPointer<Unit>, manualReset: Int32,
        initialState: Int32, name: CString): CPointer<Unit>
    func SetEvent(handle: CPointer<Unit>): Int32
}

public abstract class ToolFuture {
    public var spawnErrorMessage: String = ""
    public var exitCode: Int64 = 0

    public init() {}

    public func GetState(): ToolFutureState

    public func TryGetState(): ToolFutureState

    public func Wait(): ToolFutureState
}

public class ErrorFuture <: ToolFuture {
    public init(message: String) {
        super()
        spawnErrorMessage = message
        exitCode = 1
    }

    public override func GetState(): ToolFutureState {
        return ToolFutureState.FAILED
    }

    public override func TryGetState(): ToolFutureState {
        return ToolFutureState.FAILED
    }

    public override func Wait(): ToolFutureState {
        return ToolFutureState.FAILED
    }
}

public class ThreadFuture <: ToolFuture {
    private let future: Future<Bool>
    private let stateMutex = Mutex()
    private var result: Option<Bool> = None
    private var watcherStarted: Bool = false
    private var onComplete: Option<() -> Unit> = None

    public init(future: Future<Bool>) {
        super()
        this.future = future
    }

    private func ResolveResult(): Bool {
        let cached = synchronized(stateMutex) { result }
        if (let Some(value) <- cached) {
            return value
        }
        let computed = try {
            future.get()
        } catch (e: Exception) {
            eprintln("internal backend command failed: ${e.message}")
            false
        }
        return synchronized(stateMutex) {
            if (let None <- result) {
                result = Some(computed)
            }
            result.getOrThrow()
        }
    }

    public override func GetState(): ToolFutureState {
        return Wait()
    }

    public override func Wait(): ToolFutureState {
        let succeeded = ResolveResult()
        exitCode = if (succeeded) { 0 } else { 1 }
        return if (succeeded) { ToolFutureState.SUCCESS } else { ToolFutureState.FAILED }
    }

    public override func TryGetState(): ToolFutureState {
        let cached = synchronized(stateMutex) { result }
        if (let Some(succeeded) <- cached) {
            exitCode = if (succeeded) { 0 } else { 1 }
            return if (succeeded) { ToolFutureState.SUCCESS } else { ToolFutureState.FAILED }
        }
        let polled: Option<Bool> = try {
            future.tryGet()
        } catch (e: Exception) {
            eprintln("internal backend command failed: ${e.message}")
            Some(false)
        }
        if (let Some(computed) <- polled) {
            let succeeded = synchronized(stateMutex) {
                if (let None <- result) {
                    result = Some(computed)
                }
                result.getOrThrow()
            }
            exitCode = if (succeeded) { 0 } else { 1 }
            return if (succeeded) { ToolFutureState.SUCCESS } else { ToolFutureState.FAILED }
        }
        return ToolFutureState.RUNNING
    }

    internal func SetCompletionWakeup(callback: () -> Unit): Unit {
        var alreadyDone = false
        var startWatcher = false
        synchronized(stateMutex) {
            if (result.isSome()) {
                alreadyDone = true
            } else {
                onComplete = Some(callback)
                if (!watcherStarted) {
                    watcherStarted = true
                    startWatcher = true
                }
            }
        }
        if (alreadyDone) {
            callback()
            return
        }
        if (startWatcher) {
            spawn {
                let _ = this.ResolveResult()
                let hook = synchronized(this.stateMutex) {
                    let pending = this.onComplete
                    this.onComplete = None
                    pending
                }
                if (let Some(notify) <- hook) {
                    notify()
                }
            }
        }
    }

    internal func ClearCompletionWakeup(): Unit {
        synchronized(stateMutex) {
            onComplete = None
        }
    }
}

public class BudgetedToolFuture <: ToolFuture {
    private let future: ToolFuture
    private let lease: ConcurrencyLease
    private var released: Bool = false

    public init(future: ToolFuture, lease: ConcurrencyLease) {
        super()
        this.future = future
        this.lease = lease
    }

    private func SyncFromInner(state: ToolFutureState): ToolFutureState {
        spawnErrorMessage = future.spawnErrorMessage
        exitCode = future.exitCode
        if (state != ToolFutureState.RUNNING && !released) {
            released = true
            lease.Release()
        }
        return state
    }

    public override func GetState(): ToolFutureState {
        return SyncFromInner(future.GetState())
    }

    public override func TryGetState(): ToolFutureState {
        return SyncFromInner(future.TryGetState())
    }

    public override func Wait(): ToolFutureState {
        return SyncFromInner(future.Wait())
    }

    internal func GetInnerFuture(): ToolFuture {
        return future
    }
}

private func UnwrapProcessFuture(future: ToolFuture): ToolFuture {
    var current = future
    while (let Some(budgeted) <- (current as BudgetedToolFuture)) {
        current = budgeted.GetInnerFuture()
    }
    return current
}

@When[os == "Windows"]
public class WindowsProcessFuture <: ToolFuture {
    private let process: CPointer<Unit>
    private let thread: CPointer<Unit>
    private var handlesClosed: Bool = false
    private var finishedState: Option<ToolFutureState> = None

    public init(process: CPointer<Unit>, thread: CPointer<Unit>) {
        super()
        this.process = process
        this.thread = thread
    }

    internal func GetProcessHandle(): CPointer<Unit> {
        return process
    }

    private func CloseHandles(): Unit {
        if (!handlesClosed) {
            handlesClosed = true
            let _ = unsafe { CloseHandle(process) }
            let _ = unsafe { CloseHandle(thread) }
        }
    }

    private func WaitWithTimeout(timeoutMs: UInt32): ToolFutureState {
        if (let Some(state) <- finishedState) {
            return state
        }
        let state = unsafe { WaitForSingleObject(process, timeoutMs) }
        if (state == WAIT_TIMEOUT) {
            return ToolFutureState.RUNNING
        }
        if (state == WAIT_FAILED || state == WAIT_ABANDONED) {
            CloseHandles()
            exitCode = -1
            finishedState = Some(ToolFutureState.FAILED)
            return ToolFutureState.FAILED
        }
        var nativeExitCode: UInt32 = 0u32
        let gotCode = unsafe { GetExitCodeProcess(process, inout nativeExitCode) }
        CloseHandles()
        if (gotCode == 0) {
            exitCode = -1
            finishedState = Some(ToolFutureState.FAILED)
            return ToolFutureState.FAILED
        }
        exitCode = Int64(nativeExitCode)
        let finalState = if (exitCode == 0) { ToolFutureState.SUCCESS } else { ToolFutureState.FAILED }
        finishedState = Some(finalState)
        return finalState
    }

    public override func GetState(): ToolFutureState {
        return WaitWithTimeout(0u32)
    }

    public override func TryGetState(): ToolFutureState {
        return WaitWithTimeout(0u32)
    }

    public override func Wait(): ToolFutureState {
        return WaitWithTimeout(WAIT_INFINITE)
    }
}

@When[os != "Windows"]
public class LinuxProcessFuture <: ToolFuture {
    private let pid: Int32
    private var finishedState: Option<ToolFutureState> = None

    public init(pid: Int32) {
        super()
        this.pid = pid
    }

    internal func GetPid(): Int32 {
        return pid
    }

    private func FinalizeWait(waitResult: Int32, status: Int32): ToolFutureState {
        if (waitResult == 0) {
            return ToolFutureState.RUNNING
        }
        if (waitResult < 0) {
            exitCode = -1
            finishedState = Some(ToolFutureState.FAILED)
            return ToolFutureState.FAILED
        }
        let signalBits = status & 0x7f
        if (signalBits == 0) {
            exitCode = Int64((status >> 8) & 0xff)
        } else if (signalBits != 0x7f) {
            exitCode = Int64(128 + signalBits)
        }
        let finalState = if (status == 0) { ToolFutureState.SUCCESS } else { ToolFutureState.FAILED }
        finishedState = Some(finalState)
        return finalState
    }

    public override func GetState(): ToolFutureState {
        if (let Some(state) <- finishedState) {
            return state
        }
        var status: Int32 = 0
        let waitResult = unsafe { waitpid(pid, inout status, WNOHANG) }
        if (waitResult < 0 && WaitErrorNumber() == EINTR) {
            return ToolFutureState.RUNNING
        }
        return FinalizeWait(waitResult, status)
    }

    public override func TryGetState(): ToolFutureState {
        return GetState()
    }

    public override func Wait(): ToolFutureState {
        if (let Some(state) <- finishedState) {
            return state
        }
        var status: Int32 = 0
        var waitResult: Int32 = 0
        while (true) {
            status = 0
            waitResult = unsafe { waitpid(pid, inout status, 0) }
            if (waitResult >= 0 || WaitErrorNumber() != EINTR) {
                break
            }
        }
        return FinalizeWait(waitResult, status)
    }
}

private class ThreadWakeupGate {
    private let mutex = Mutex()
    private let condition: Condition
    private var signaled: Bool = false

    init() {
        condition = synchronized(mutex) { mutex.condition() }
    }

    func Signal(): Unit {
        synchronized(mutex) {
            signaled = true
            condition.notifyAll()
        }
    }

    func Wait(): Unit {
        synchronized(mutex) {
            while (!signaled) {
                condition.wait()
            }
        }
    }
}

private func WaitForAnyThreadFuture(threadFutures: ArrayList<ThreadFuture>): Unit {
    let gate = ThreadWakeupGate()
    try {
        for (tf in threadFutures) {
            tf.SetCompletionWakeup({ => gate.Signal() })
        }
        gate.Wait()
    } finally {
        for (tf in threadFutures) {
            tf.ClearCompletionWakeup()
        }
    }
}

@When[os == "Linux"]
private class PipeWakeup {
    private let mutex = Mutex()
    private var closed: Bool = false
    let readFd: Int32
    private let writeFd: Int32

    init(readFd: Int32, writeFd: Int32) {
        this.readFd = readFd
        this.writeFd = writeFd
    }

    func Notify(): Unit {
        synchronized(mutex) {
            if (closed || writeFd < 0) {
                return
            }
            var byte: UInt8 = 1u8
            let _ = unsafe { write(writeFd, inout byte, 1) }
        }
    }

    func Close(): Unit {
        synchronized(mutex) {
            if (closed) {
                return
            }
            closed = true
            if (readFd >= 0) { let _ = unsafe { close(readFd) } }
            if (writeFd >= 0) { let _ = unsafe { close(writeFd) } }
        }
    }
}

@When[os == "Linux"]
internal func WaitForAnyToolFuture(checklist: TreeMap<Int64, ToolFuture>): Unit {
    let processEntries = ArrayList<(ToolFuture, LinuxProcessFuture)>()
    let threadFutures = ArrayList<ThreadFuture>()
    for ((_, future) in checklist) {
        let inner = UnwrapProcessFuture(future)
        if (let Some(pf) <- (inner as LinuxProcessFuture)) {
            processEntries.add((future, pf))
        } else if (let Some(tf) <- (inner as ThreadFuture)) {
            threadFutures.add(tf)
        } else {
            let _ = future.Wait()
            return
        }
    }
    if (processEntries.isEmpty()) {
        if (!threadFutures.isEmpty()) {
            WaitForAnyThreadFuture(threadFutures)
        }
        return
    }
    if (processEntries.size == 1 && threadFutures.isEmpty()) {
        let _ = processEntries[0][0].Wait()
        return
    }

    let pidfds = ArrayList<Int32>()
    var wakeup: Option<PipeWakeup> = None
    var fallbackNeeded = false
    var readyEntry: Option<ToolFuture> = None
    try {
        if (!threadFutures.isEmpty()) {
            var pipeFds = PipeFds()
            if (unsafe { pipe(inout pipeFds) } == 0) {
                let pipeWakeup = PipeWakeup(pipeFds.readFd, pipeFds.writeFd)
                wakeup = Some(pipeWakeup)
                for (tf in threadFutures) {
                    tf.SetCompletionWakeup({ => pipeWakeup.Notify() })
                }
            } else {
                fallbackNeeded = true
            }
        }
        if (!fallbackNeeded) {
            for ((entry, pf) in processEntries) {
                let pfd = Int32(unsafe { syscall(SYS_PIDFD_OPEN, pf.GetPid(), 0i32) })
                if (pfd < 0) {
                    if (WaitErrorNumber() == ESRCH) {
                        readyEntry = Some(entry)
                    } else {
                        fallbackNeeded = true
                    }
                    break
                }
                pidfds.add(pfd)
            }
        }
        if (!fallbackNeeded && readyEntry.isNone()) {
            let hasWakeup = wakeup.isSome()
            let nfds = pidfds.size + (if (hasWakeup) { 1 } else { 0 })
            try (pollFds = LibC.malloc<PollFd>(count: nfds).asResource()) {
                if (pollFds.value.isNull()) {
                    fallbackNeeded = true
                } else {
                    for (idx in 0..pidfds.size) {
                        unsafe { (pollFds.value + idx).write(PollFd(pidfds[idx], POLLIN)) }
                    }
                    if (let Some(pipeWakeup) <- wakeup) {
                        unsafe { (pollFds.value + pidfds.size).write(PollFd(pipeWakeup.readFd, POLLIN)) }
                    }
                    var readyCount: Int32 = 0
                    while (true) {
                        readyCount = unsafe { poll(pollFds.value, UIntNative(nfds), -1) }
                        if (readyCount >= 0 || WaitErrorNumber() != EINTR) {
                            break
                        }
                    }
                    if (readyCount > 0) {
                        for (idx in 0..pidfds.size) {
                            if (unsafe { (pollFds.value + idx).read().revents } != 0) {
                                readyEntry = Some(processEntries[idx][0])
                                break
                            }
                        }
                    } else {
                        fallbackNeeded = true
                    }
                }
            }
        }
    } finally {
        for (tf in threadFutures) {
            tf.ClearCompletionWakeup()
        }
        if (let Some(pipeWakeup) <- wakeup) {
            pipeWakeup.Close()
        }
        for (pfd in pidfds) {
            if (pfd >= 0) {
                let _ = unsafe { close(pfd) }
            }
        }
    }
    if (let Some(entry) <- readyEntry) {
        let _ = entry.Wait()
    } else if (fallbackNeeded) {
        let _ = processEntries[0][0].Wait()
    }
}

@When[os == "macOS"]
private class KqueueWakeup {
    private let mutex = Mutex()
    private var closed: Bool = false
    let kq: Int32

    init(kq: Int32) {
        this.kq = kq
    }

    func Notify(): Unit {
        synchronized(mutex) {
            if (closed || kq < 0) {
                return
            }
            var trigger = KEvent(KEVENT_WAKE_IDENT, EVFILT_USER, 0u16, NOTE_TRIGGER)
            let _ = unsafe {
                kevent(kq, inout trigger, 1, CPointer<KEvent>(), 0, CPointer<Timespec>())
            }
        }
    }

    func Close(): Unit {
        synchronized(mutex) {
            if (closed) {
                return
            }
            closed = true
            if (kq >= 0) {
                let _ = unsafe { close(kq) }
            }
        }
    }
}

@When[os == "macOS"]
internal func WaitForAnyToolFuture(checklist: TreeMap<Int64, ToolFuture>): Unit {
    let processEntries = ArrayList<(ToolFuture, LinuxProcessFuture)>()
    let threadFutures = ArrayList<ThreadFuture>()
    for ((_, future) in checklist) {
        let inner = UnwrapProcessFuture(future)
        if (let Some(pf) <- (inner as LinuxProcessFuture)) {
            processEntries.add((future, pf))
        } else if (let Some(tf) <- (inner as ThreadFuture)) {
            threadFutures.add(tf)
        } else {
            let _ = future.Wait()
            return
        }
    }
    if (processEntries.isEmpty()) {
        if (!threadFutures.isEmpty()) {
            WaitForAnyThreadFuture(threadFutures)
        }
        return
    }
    if (processEntries.size == 1 && threadFutures.isEmpty()) {
        let _ = processEntries[0][0].Wait()
        return
    }

    let kq = unsafe { kqueue() }
    if (kq < 0) {
        let _ = processEntries[0][0].Wait()
        return
    }
    let kqWakeup = KqueueWakeup(kq)
    let hasThreads = !threadFutures.isEmpty()
    let nchanges = processEntries.size + (if (hasThreads) { 1 } else { 0 })
    var readyEntry: Option<ToolFuture> = None
    var fallbackNeeded = false
    try {
        try (changes = LibC.malloc<KEvent>(count: nchanges).asResource(),
            events = LibC.malloc<KEvent>(count: nchanges).asResource()) {
            if (changes.value.isNull() || events.value.isNull()) {
                fallbackNeeded = true
            } else {
                for (idx in 0..processEntries.size) {
                    let pid = UIntNative(processEntries[idx][1].GetPid())
                    unsafe {
                        (changes.value + idx).write(
                            KEvent(pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT))
                    }
                }
                if (hasThreads) {
                    unsafe {
                        (changes.value + processEntries.size).write(
                            KEvent(KEVENT_WAKE_IDENT, EVFILT_USER, EV_ADD | EV_ONESHOT, 0u32))
                    }
                }
                var zeroTimeout = Timespec()
                var count = unsafe {
                    kevent(kq, changes.value, Int32(nchanges), events.value, Int32(nchanges),
                        inout zeroTimeout)
                }
                if (count < 0) {
                    fallbackNeeded = true
                } else if (count == 0) {
                    for (tf in threadFutures) {
                        tf.SetCompletionWakeup({ => kqWakeup.Notify() })
                    }
                    while (true) {
                        count = unsafe {
                            kevent(kq, CPointer<KEvent>(), 0, events.value, Int32(nchanges),
                                CPointer<Timespec>())
                        }
                        if (count >= 0 || WaitErrorNumber() != EINTR) {
                            break
                        }
                    }
                }
                if (!fallbackNeeded && count > 0) {
                    for (idx in 0..Int64(count)) {
                        let ev = unsafe { (events.value + idx).read() }
                        if (ev.filter == EVFILT_PROC) {
                            let readyPid = Int32(ev.ident)
                            for ((entry, pf) in processEntries) {
                                if (pf.GetPid() == readyPid) {
                                    readyEntry = Some(entry)
                                    break
                                }
                            }
                            if (readyEntry.isSome()) { break }
                        }
                    }
                } else if (count < 0) {
                    fallbackNeeded = true
                }
            }
        }
    } finally {
        for (tf in threadFutures) {
            tf.ClearCompletionWakeup()
        }
        kqWakeup.Close()
    }
    if (let Some(entry) <- readyEntry) {
        let _ = entry.Wait()
    } else if (fallbackNeeded) {
        let _ = processEntries[0][0].Wait()
    }
}

@When[os == "Windows"]
private class EventWakeup {
    private let mutex = Mutex()
    private var closed: Bool = false
    let handle: CPointer<Unit>

    init(handle: CPointer<Unit>) {
        this.handle = handle
    }

    func Notify(): Unit {
        synchronized(mutex) {
            if (closed || handle.isNull()) {
                return
            }
            let _ = unsafe { SetEvent(handle) }
        }
    }

    func Close(): Unit {
        synchronized(mutex) {
            if (closed) {
                return
            }
            closed = true
            if (!handle.isNull()) {
                let _ = unsafe { CloseHandle(handle) }
            }
        }
    }
}

@When[os == "Windows"]
internal func WaitForAnyToolFuture(checklist: TreeMap<Int64, ToolFuture>): Unit {
    let processEntries = ArrayList<(ToolFuture, WindowsProcessFuture)>()
    let threadFutures = ArrayList<ThreadFuture>()
    for ((_, future) in checklist) {
        let inner = UnwrapProcessFuture(future)
        if (let Some(pf) <- (inner as WindowsProcessFuture)) {
            processEntries.add((future, pf))
        } else if (let Some(tf) <- (inner as ThreadFuture)) {
            threadFutures.add(tf)
        } else {
            let _ = future.Wait()
            return
        }
    }
    if (processEntries.isEmpty()) {
        if (!threadFutures.isEmpty()) {
            WaitForAnyThreadFuture(threadFutures)
        }
        return
    }
    if (processEntries.size == 1 && threadFutures.isEmpty()) {
        let _ = processEntries[0][0].Wait()
        return
    }

    let hasThreads = !threadFutures.isEmpty()
    let maxProcesses = if (hasThreads) { MAXIMUM_WAIT_OBJECTS - 1 } else { MAXIMUM_WAIT_OBJECTS }
    let procCount = if (processEntries.size < maxProcesses) { processEntries.size } else { maxProcesses }
    var wakeup: Option<EventWakeup> = None
    var readyEntry: Option<ToolFuture> = None
    var fallbackNeeded = false
    try {
        if (hasThreads) {
            let eventHandle = unsafe { CreateEventA(CPointer<Unit>(), 1, 0, CString(CPointer<UInt8>())) }
            if (eventHandle.isNull()) {
                fallbackNeeded = true
            } else {
                let eventWakeup = EventWakeup(eventHandle)
                wakeup = Some(eventWakeup)
                for (tf in threadFutures) {
                    tf.SetCompletionWakeup({ => eventWakeup.Notify() })
                }
            }
        }
        if (!fallbackNeeded) {
            let totalHandles = procCount + (if (wakeup.isSome()) { 1 } else { 0 })
            try (handles = LibC.malloc<CPointer<Unit>>(count: totalHandles).asResource()) {
                if (handles.value.isNull()) {
                    fallbackNeeded = true
                } else {
                    for (idx in 0..procCount) {
                        unsafe { (handles.value + idx).write(processEntries[idx][1].GetProcessHandle()) }
                    }
                    if (let Some(eventWakeup) <- wakeup) {
                        unsafe { (handles.value + procCount).write(eventWakeup.handle) }
                    }
                    let waitRes = unsafe {
                        WaitForMultipleObjects(UInt32(totalHandles), handles.value, 0, WAIT_INFINITE)
                    }
                    if (waitRes >= WAIT_OBJECT_0 && Int64(waitRes - WAIT_OBJECT_0) < procCount) {
                        readyEntry = Some(processEntries[Int64(waitRes - WAIT_OBJECT_0)][0])
                    } else if (waitRes >= WAIT_ABANDONED && Int64(waitRes - WAIT_ABANDONED) < procCount) {
                        readyEntry = Some(processEntries[Int64(waitRes - WAIT_ABANDONED)][0])
                    } else if (waitRes == WAIT_FAILED) {
                        fallbackNeeded = true
                    }
                }
            }
        }
    } finally {
        for (tf in threadFutures) {
            tf.ClearCompletionWakeup()
        }
        if (let Some(eventWakeup) <- wakeup) {
            eventWakeup.Close()
        }
    }
    if (let Some(entry) <- readyEntry) {
        let _ = entry.Wait()
    } else if (fallbackNeeded) {
        let _ = processEntries[0][0].Wait()
    }
}

@When[os != "Linux" && os != "macOS" && os != "Windows"]
internal func WaitForAnyToolFuture(checklist: TreeMap<Int64, ToolFuture>): Unit {
    for ((_, future) in checklist) {
        let _ = future.Wait()
        return
    }
}
