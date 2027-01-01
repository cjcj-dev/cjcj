package cjcj::utils

import std.collection.*
import std.convert.*
import std.env.{atExit, getVariable}
import std.sync.*

// GNU make grants one implicit slot. Each extra slot costs one opaque POSIX
// byte (returned unchanged) or one count on a Windows named semaphore.
private let JOBSERVER_DISABLED_LEASE: Int64 = 0
private let JOBSERVER_IMPLICIT_LEASE: Int64 = 1
private let JOBSERVER_TOKEN_LEASE: Int64 = 2
private let JOBSERVER_LOCAL_LEASE: Int64 = 3

@When[os == "Windows"]
private let SEMAPHORE_ACCESS: UInt32 = 0x00100002u32 // SYNCHRONIZE | SEMAPHORE_MODIFY_STATE
@When[os == "Windows"]
private let WAIT_OBJECT_0: UInt32 = 0u32

@When[os == "Windows"]
foreign {
    func OpenSemaphoreA(access: UInt32, inheritHandle: Int32, name: CString): CPointer<Unit>
    func WaitForSingleObject(handle: CPointer<Unit>, milliseconds: UInt32): UInt32
    func ReleaseSemaphore(handle: CPointer<Unit>, count: Int32, previousCount: CPointer<Int32>): Int32
    func CloseHandle(handle: CPointer<Unit>): Int32
}

@When[os == "Linux"]
private let JOBSERVER_OPEN_NONBLOCK: Int32 = 0x800
@When[os == "Linux"]
private let JOBSERVER_OPEN_CLOEXEC: Int32 = 0x80000
@When[os == "Linux"]
private let JOBSERVER_EAGAIN: Int32 = 11
@When[os == "macOS" || os == "iOS"]
private let JOBSERVER_OPEN_NONBLOCK: Int32 = 0x4
@When[os == "macOS" || os == "iOS"]
private let JOBSERVER_OPEN_CLOEXEC: Int32 = 0x1000000
@When[os == "macOS" || os == "iOS"]
private let JOBSERVER_EAGAIN: Int32 = 35

@When[os != "Windows" && os != "JS"]
foreign {
    func write(fd: Int32, buffer: CPointer<UInt8>, count: UIntNative): IntNative
    func fcntl(fd: Int32, command: Int32, ...): Int32
}

@When[os == "Linux" || os == "iOS" || (os == "macOS" && arch != "x86_64")]
foreign func fstat(fd: Int32, info: CPointer<Stat>): Int32

// On Intel macOS the plain fstat symbol uses the old 32-bit inode layout.
@When[os == "macOS" && arch == "x86_64"]
foreign func fstat64(fd: Int32, info: CPointer<Stat>): Int32

@When[os != "Windows" && os != "JS"]
private func IsJobserverFifo(fd: Int32): Bool {
    var valid = false
    try (info = LibC.malloc<Stat>().asResource()) {
        if (info.value.isNull()) { return false }
        @When[os == "macOS" && arch == "x86_64"]
        let status = unsafe { fstat64(fd, info.value) }
        @When[os == "Linux" || os == "iOS" || (os == "macOS" && arch != "x86_64")]
        let status = unsafe { fstat(fd, info.value) }
        valid = status == 0 && S_ISFIFO(UInt32(unsafe { info.value.read().st_mode }))
    }
    return valid
}

@When[os != "Windows" && os != "JS"]
public func IsPipeDescriptor(fd: Int32): Bool {
    return fd >= 0 && IsJobserverFifo(fd)
}

@When[os == "Windows" || os == "JS"]
public func IsPipeDescriptor(_: Int32): Bool {
    return false
}

@When[os != "Windows" && os != "JS"]
private func IsJobserverPipe(reader: Int32, writer: Int32): Bool {
    if (reader < 0 || writer < 0 || !IsJobserverFifo(reader) || !IsJobserverFifo(writer)) {
        return false
    }
    let F_GETFL: Int32 = 3
    let O_ACCMODE: Int32 = 3
    let readFlags = unsafe { fcntl(reader, F_GETFL) }
    let writeFlags = unsafe { fcntl(writer, F_GETFL) }
    let readAccess = readFlags & O_ACCMODE
    let writeAccess = writeFlags & O_ACCMODE
    // Never change the open file description shared with make. A blocking
    // reader could wait forever under the budget lock if another client wins.
    return readFlags >= 0 && writeFlags >= 0 && (readFlags & JOBSERVER_OPEN_NONBLOCK) != 0 &&
        (readAccess == 0 || readAccess == 2) && (writeAccess == 1 || writeAccess == 2)
}

@When[os != "Windows" && os != "JS"]
private func RetryJobserverIO(error: Int32): Bool {
    if (error == JOBSERVER_EAGAIN) {
        sleep(200 * Duration.microsecond)
        return true
    }
    return error == 4 // EINTR
}

@When[os != "Windows" && os != "JS"]
private func OpenJobserverFifo(path: CString): Int32 {
    let readWrite: Int32 = 2
    for (_ in 0..32) {
        let fd = unsafe { open(path, readWrite | JOBSERVER_OPEN_NONBLOCK | JOBSERVER_OPEN_CLOEXEC) }
        if (fd >= 0 || !RetryJobserverIO(currentErrno())) {
            return fd
        }
    }
    return -1
}

func IsJobserverAuthDisabled(auth: String): Bool {
    return auth.startsWith("-") || (!auth.startsWith("fifo:") && auth.contains(",-"))
}

@When[os == "Windows" || test]
func ParseWindowsSemaphoreAuth(auth: String): Option<String> {
    if (auth.isEmpty() || IsJobserverAuthDisabled(auth) || auth.startsWith("fifo:") ||
        auth.contains("\0") || auth.contains(" ") || auth.contains("\t")) {
        return None
    }
    // Commas are legal in a name, but a descriptor pair belongs to a POSIX jobserver.
    if (let Some(comma) <- auth.indexOf(",")) {
        if (Int32.tryParse(auth[..comma], radix: 10).isSome() &&
            Int32.tryParse(auth[comma + 1..], radix: 10).isSome()) {
            return None
        }
    }
    return Some(auth)
}

func FindJobserverAuth(flags: String): Option<String> {
    let authPrefix = "--jobserver-auth="
    let fdsPrefix = "--jobserver-fds="
    var auth: ?String = None
    // GNU make can append a disabling -2,-2 after an earlier valid pair.
    for (field in flags.replace("\t", " ").split(" ", removeEmpty: true)) {
        if (field.startsWith(authPrefix)) {
            auth = Some(field[authPrefix.size..])
        } else if (field.startsWith(fdsPrefix)) {
            auth = Some(field[fdsPrefix.size..])
        }
    }
    return auth
}

private func GetJobserverAuthFromEnvironment(): Option<String> {
    for (name in ["CARGO_MAKEFLAGS", "MAKEFLAGS", "MFLAGS"]) {
        if (let Some(flags) <- getVariable(name)) {
            if (let Some(auth) <- FindJobserverAuth(flags)) {
                return Some(auth)
            }
        }
    }
    return None
}

public class ConcurrencyLease {
    private let owner: ConcurrencyBudget
    private let kind: Int64
    private let token: UInt8
    private var released: Bool = false

    init(owner: ConcurrencyBudget, kind: Int64, token!: UInt8 = 0u8) {
        this.owner = owner
        this.kind = kind
        this.token = token
    }

    public func Release(): Unit {
        if (released) {
            return
        }
        released = true
        owner.ReleaseLease(kind, token)
    }
}

// An inherited jobserver provides one implicit slot plus one worker per token.
// Without a jobserver, only an explicit opt-in enforces a shared local -j limit.
public class ConcurrencyBudget {
    private static let singleton = ConcurrencyBudget()
    private let mutex = Mutex()
    private var initialized: Bool = false
    private var enabled: Bool = false
    private var jobserverReady: Bool = false
    @When[os == "Windows"]
    private var semaphore = CPointer<Unit>()
    @When[os != "Windows"]
    private var ownsDescriptors: Bool = false
    @When[os != "Windows"]
    private var readFd: Int32 = -1
    @When[os != "Windows"]
    private var writeFd: Int32 = -1
    private var implicitHeld: Bool = false
    private var localLimit: Int64 = 1
    private var localHeld: Int64 = 0
    private var acquiredCount: Int64 = 0
    private var releasedCount: Int64 = 0
    private var activeCount: Int64 = 0
    private var peakActiveCount: Int64 = 0
    private let heldTokens = ArrayList<UInt8>()
    private let leaseThreadIds = HashSet<Int64>()

    private init() {
        atExit({ => ReleaseAllAtExit() })
    }

    public static func Get(): ConcurrencyBudget {
        return singleton
    }

    public func Configure(requestedParallelism: Int64): Unit {
        EnsureInitialized()
        synchronized(mutex) {
            localLimit = if (requestedParallelism > 0) { requestedParallelism } else { 1 }
        }
    }

    // Jobserver availability takes precedence over -j. The token pool is the hard
    // limit, while hardware concurrency is only a finite upper bound on how many
    // workers a single task queue attempts to create.
    public func GetParallelism(requestedParallelism: Int64, hardwareParallelism: Int64): Int64 {
        EnsureInitialized()
        let requested = if (requestedParallelism > 0) { requestedParallelism } else { 1 }
        let hardware = if (hardwareParallelism > 0) { hardwareParallelism } else { 1 }
        synchronized(mutex) {
            return if (enabled && jobserverReady) { hardware } else { requested }
        }
    }

    public func IsEnabled(): Bool {
        EnsureInitialized()
        synchronized(mutex) {
            return enabled
        }
    }

    public func TryAcquire(): Option<ConcurrencyLease> {
        EnsureInitialized()
        synchronized(mutex) {
            // A worker that already owns one execution slot must run nested work
            // serially. In particular, it must never hold a jobserver token while
            // waiting for another token-backed worker.
            if (enabled && leaseThreadIds.contains(Thread.currentThread.id)) {
                return None
            }
            if (!enabled) {
                return Some(ConcurrencyLease(this, JOBSERVER_DISABLED_LEASE))
            }
            if (jobserverReady) {
                if (!implicitHeld) {
                    implicitHeld = true
                    RecordAcquire()
                    return Some(ConcurrencyLease(this, JOBSERVER_IMPLICIT_LEASE))
                }
                if (let Some(token) <- TryAcquireToken()) {
                    heldTokens.add(token)
                    RecordAcquire()
                    return Some(ConcurrencyLease(this, JOBSERVER_TOKEN_LEASE, token: token))
                }
                return None
            }
            if (localHeld < localLimit) {
                localHeld++
                RecordAcquire()
                return Some(ConcurrencyLease(this, JOBSERVER_LOCAL_LEASE))
            }
            return None
        }
    }

    public func SpawnBudgeted<T>(body: () -> T): Option<Future<T>> {
        if (let Some(lease) <- TryAcquire()) {
            return Some(SpawnWithLease(lease, body))
        }
        return None
    }

    public func SpawnWithLease<T>(lease: ConcurrencyLease, body: () -> T): Future<T> {
        try {
            return spawn {
                try {
                    EnterLeaseThread()
                    try { body() } finally { LeaveLeaseThread() }
                } finally {
                    lease.Release()
                }
            }
        } catch (e: Exception) {
            // Spawn failed before a worker could take ownership of this admission.
            lease.Release()
            throw e
        }
    }

    private func EnterLeaseThread(): Unit {
        synchronized(mutex) {
            if (enabled) {
                leaseThreadIds.add(Thread.currentThread.id)
            }
        }
    }

    private func LeaveLeaseThread(): Unit {
        synchronized(mutex) {
            if (enabled) {
                leaseThreadIds.remove(Thread.currentThread.id)
            }
        }
    }

    // I/O reapers do not consume a CPU execution slot, but still route through the
    // authority so raw production spawn sites remain centralized and auditable.
    public func SpawnUnbudgeted<T>(body: () -> T): Future<T> {
        return spawn { body() }
    }

    public func ReleaseLease(kind: Int64, token: UInt8): Unit {
        synchronized(mutex) {
            if (kind == JOBSERVER_IMPLICIT_LEASE) {
                implicitHeld = false
            } else if (kind == JOBSERVER_TOKEN_LEASE && ReturnToken(token)) {
                // Keep failed returns in heldTokens for a final retry at exit.
                var index: Int64 = 0
                while (index < heldTokens.size) {
                    if (heldTokens[index] == token) {
                        heldTokens.remove(at: index)
                        break
                    }
                    index++
                }
            } else if (kind == JOBSERVER_LOCAL_LEASE && localHeld > 0) {
                localHeld--
            }
            if (enabled) {
                releasedCount++
                if (activeCount > 0) {
                    activeCount--
                }
            }
        }
    }

    private func RecordAcquire(): Unit {
        acquiredCount++
        activeCount++
        if (activeCount > peakActiveCount) {
            peakActiveCount = activeCount
        }
    }

    private func EnsureInitialized(): Unit {
        synchronized(mutex) {
            if (initialized) {
                return
            }
            initialized = true
            let setting = getVariable("CJPM_JOBSERVER") ?? ""
            if (setting == "0") {
                enabled = false
                return
            }
            if (let Some(auth) <- GetJobserverAuthFromEnvironment()) {
                if (IsJobserverAuthDisabled(auth)) {
                    return
                }
                @When[os == "Windows"]
                let nativeAuth = ParseWindowsSemaphoreAuth(auth)
                @When[os != "Windows"]
                let nativeAuth = Some(auth)
                if (let Some(value) <- nativeAuth) {
                    jobserverReady = InitializeJobserver(value)
                    @When[os == "Windows"]
                    let resource = "semaphore"
                    @When[os != "Windows"]
                    let resource = if (value.startsWith("fifo:") && setting != "1") { "FIFO" } else { "" }
                    if (!jobserverReady && !resource.isEmpty()) {
                        enabled = setting == "1"
                        eprintln("warning: unusable inherited GNU jobserver ${resource}; using -j fallback")
                        return
                    }
                }
            }
            enabled = jobserverReady || setting == "1"
            if (setting == "1" && !jobserverReady) {
                eprintln("warning: CJPM_JOBSERVER is enabled but no usable GNU jobserver was inherited; using -j fallback")
            }
        }
    }

    @When[os != "Windows" && os != "JS"]
    private func InitializeJobserver(auth: String): Bool {
        if (auth.startsWith("fifo:")) {
            let path = auth[5..]
            if (path.isEmpty()) {
                return false
            }
            try (cPath = unsafe { LibC.mallocCString(path) }.asResource()) {
                if (cPath.value.isNull()) {
                    return false
                }
                let fd = OpenJobserverFifo(cPath.value)
                if (fd < 0) {
                    return false
                }
                if (!IsJobserverFifo(fd)) {
                    let _ = unsafe { close(fd) }
                    return false
                }
                readFd = fd
                writeFd = fd
                ownsDescriptors = true
                return true
            }
        }
        if (let Some(comma) <- auth.indexOf(",")) {
            let reader = Int32.tryParse(auth[..comma], radix: 10) ?? -1
            let writer = Int32.tryParse(auth[comma + 1..], radix: 10) ?? -1
            if (!IsJobserverPipe(reader, writer)) {
                return false
            }
            readFd = reader
            writeFd = writer
            return true
        }
        return false
    }

    @When[os == "Windows"]
    private func InitializeJobserver(name: String): Bool {
        try (cName = unsafe { LibC.mallocCString(name) }.asResource()) {
            if (cName.value.isNull()) { return false }
            semaphore = unsafe { OpenSemaphoreA(SEMAPHORE_ACCESS, 0, cName.value) }
        }
        return !semaphore.isNull()
    }

    @When[os == "JS"]
    private func InitializeJobserver(_: String): Bool {
        return false
    }

    @When[os != "Windows" && os != "JS"]
    private func TryAcquireToken(): Option<UInt8> {
        // Both named FIFOs and inherited readers are nonblocking.
        try (token = LibC.malloc<UInt8>().asResource()) {
            if (!token.value.isNull() && unsafe { read(readFd, token.value, UIntNative(1)) } == 1) {
                return Some(unsafe { token.value.read() })
            }
        }
        return None
    }

    @When[os == "Windows"]
    private func TryAcquireToken(): Option<UInt8> {
        // The mutex protects the lease list, so never wait for another worker here.
        if (unsafe { WaitForSingleObject(semaphore, 0u32) } == WAIT_OBJECT_0) {
            return Some(0u8)
        }
        return None
    }

    @When[os == "JS"]
    private func TryAcquireToken(): Option<UInt8> {
        return None
    }

    @When[os != "Windows" && os != "JS"]
    private func ReturnToken(tokenValue: UInt8): Bool {
        try (token = LibC.malloc<UInt8>().asResource()) {
            if (token.value.isNull()) {
                eprintln("warning: cannot allocate GNU jobserver token buffer")
                return false
            }
            unsafe { token.value.write(tokenValue) }
            for (_ in 0..32) {
                let count = unsafe { write(writeFd, token.value, UIntNative(1)) }
                if (count == 1) {
                    return true
                }
                if (count == 0 || !RetryJobserverIO(currentErrno())) {
                    break
                }
            }
        }
        eprintln("warning: failed to return GNU jobserver token")
        return false
    }

    @When[os == "Windows"]
    private func ReturnToken(_: UInt8): Bool {
        if (unsafe { ReleaseSemaphore(semaphore, 1, CPointer<Int32>()) } != 0) {
            return true
        }
        eprintln("warning: failed to return GNU jobserver token")
        return false
    }

    @When[os == "JS"]
    private func ReturnToken(_: UInt8): Bool {
        return false
    }

    private func ReleaseAllAtExit(): Unit {
        synchronized(mutex) {
            if ((getVariable("CJCJ_JOBSERVER_TRACE") ?? "") == "1") {
                // Keep CLI stdout available for version and dependency-scan protocols.
                eprintln("CJCJ_JOBSERVER acquired=${acquiredCount} released=${releasedCount} " +
                    "active=${activeCount} peak=${peakActiveCount} held_tokens=${heldTokens.size}")
            }
            for (token in heldTokens) {
                let _ = ReturnToken(token)
            }
            heldTokens.clear()
            implicitHeld = false
            localHeld = 0
            CloseJobserver()
        }
    }

    @When[os != "Windows" && os != "JS"]
    private func CloseJobserver(): Unit {
        if (ownsDescriptors && readFd >= 0) {
            let _ = unsafe { close(readFd) }
        }
        readFd = -1
        writeFd = -1
        ownsDescriptors = false
        jobserverReady = false
    }

    @When[os == "Windows"]
    private func CloseJobserver(): Unit {
        if (!semaphore.isNull()) {
            let _ = unsafe { CloseHandle(semaphore) }
            semaphore = CPointer<Unit>()
        }
        jobserverReady = false
    }

    @When[os == "JS"]
    private func CloseJobserver(): Unit {
        jobserverReady = false
    }
}
