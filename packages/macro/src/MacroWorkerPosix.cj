package cjcj::macro_pkg

import cjcj::utils.FileUtil
import std.collection.*
import std.convert.*
import std.env.{getVariable, getVariables}
import std.time.*

@When[os == "Linux"]
let PIPE_EAGAIN: Int32 = 11
@When[os == "macOS" || os == "iOS"]
let PIPE_EAGAIN: Int32 = 35

@When[os == "Linux" || os == "macOS" || os == "iOS"]
@C
struct MacroPollFd {
    let fd: Int32
    let events: Int16
    let revents: Int16
    init(fd: Int32, reading: Bool) {
        this.fd = fd
        events = if (reading) { 1i16 } else { 4i16 } // POLLIN / POLLOUT
        revents = 0
    }
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
foreign {
    func posix_spawn(pid: CPointer<Int32>, path: CString, actions: CPointer<Unit>, attr: CPointer<Unit>,
        argv: CPointer<CString>, envp: CPointer<CString>): Int32
    func posix_spawn_file_actions_init(actions: CPointer<Unit>): Int32
    func posix_spawn_file_actions_destroy(actions: CPointer<Unit>): Int32
    func posix_spawn_file_actions_adddup2(actions: CPointer<Unit>, src: Int32, dst: Int32): Int32
    func posix_spawn_file_actions_addclose(actions: CPointer<Unit>, fd: Int32): Int32
    func getpid(): Int32
    func waitpid(pid: Int32, status: CPointer<Int32>, options: Int32): Int32
    func kill(pid: Int32, sig: Int32): Int32
    func fcntl(fd: Int32, cmd: Int32, ...): Int32
    func poll(fds: CPointer<MacroPollFd>, count: UIntNative, timeout: Int32): Int32
}

@When[os == "Linux"]
foreign {
    func prctl(option: Int32, ...): Int32
    func pipe2(pair: CPointer<Int32>, flags: Int32): Int32
    func sigaction(sig: Int32, action: CPointer<Unit>, previous: CPointer<Unit>): Int32
}

@When[os == "macOS" || os == "iOS"]
foreign {
    func pipe(pair: CPointer<Int32>): Int32
}

// LSPMacroServer checks that both descriptors are pipes. Linux pipes lack
// MSG_NOSIGNAL. Turn only the default SIGPIPE disposition into EPIPE, leaving
// host handlers intact. A thread mask is unsafe across migrating CJ tasks.
@When[os == "Linux"]
private func ignoreDefaultSigpipe(): Bool {
    var ok = false
    try (storage = LibC.malloc<UIntNative>(count: 64).asResource()) {
        unsafe {
            if (storage.value.isNull()) { return false }
            let action = CPointer<Unit>(storage.value)
            if (sigaction(13, CPointer<Unit>(), action) != 0) { return false }
            if (storage.value.read() != 0) { return true }
            storage.value.write(1) // SIG_IGN
            ok = sigaction(13, action, CPointer<Unit>()) == 0
        }
    }
    return ok
}

@When[os == "Linux"]
private func makeChannels(request: CPointer<Int32>, reply: CPointer<Int32>): Bool {
    unsafe {
        let cloexec = 0x80000i32
        return ignoreDefaultSigpipe() && pipe2(request, cloexec) == 0 && pipe2(reply, cloexec) == 0 &&
            fcntl(request.read(1), 4, 0x800i32) == 0 && fcntl(reply.read(), 4, 0x800i32) == 0
    }
}

@When[os == "macOS" || os == "iOS"]
private func makeChannels(request: CPointer<Int32>, reply: CPointer<Int32>): Bool {
    unsafe {
        for (pair in [request, reply]) {
            if (pipe(pair) != 0 || fcntl(pair.read(), 2, 1i32) != 0 || fcntl(pair.read(1), 2, 1i32) != 0) {
                return false
            }
        }
        // F_SETNOSIGPIPE, F_SETFL / O_NONBLOCK.
        return fcntl(request.read(1), 73, 1i32) == 0 &&
            fcntl(request.read(1), 4, 4i32) == 0 && fcntl(reply.read(), 4, 4i32) == 0
    }
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
func closeChannel(slot: CPointer<Int32>): Unit {
    unsafe {
        if (slot.read() >= 0) {
            let _ = close(slot.read())
            slot.write(-1)
        }
    }
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func spawnWorker(actions: CPointer<Unit>, argv: Array<String>): Int32 {
    let env = ArrayList<String>()
    for ((key, value) in getVariables()) { env.add(key + "=" + value) }
    let allocated = ArrayList<CString>()
    var result: Int32 = -1
    try (pid = LibC.malloc<Int32>().asResource(),
        storage = LibC.malloc<CString>(count: argv.size + env.size + 2).asResource()) {
        unsafe {
            if (storage.value.isNull() || pid.value.isNull()) {
                throw IllegalStateException("cannot allocate macro worker arguments")
            }
            var offset: Int64 = 0
            for (values in [argv, env.toArray()]) {
                for (value in values) {
                    let str = LibC.mallocCString(value)
                    if (str.isNull()) { throw IllegalStateException("cannot allocate worker arguments") }
                    allocated.add(str)
                    storage.value.write(offset, str)
                    offset++
                }
                storage.value.write(offset, CString(CPointer<UInt8>()))
                offset++
            }
            let rc = posix_spawn(pid.value, allocated[0], actions, CPointer<Unit>(), storage.value,
                storage.value + argv.size + 1)
            if (rc != 0) { throw IllegalStateException("posix_spawn failed with errno " + rc.toString()) }
            result = pid.value.read()
        }
    } finally {
        for (str in allocated) { unsafe { LibC.free(str) } }
    }
    return result
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
func launchWorker(msger: MacroProcMsger, path: String, compiler: String, parallel: Bool): Int32 {
    let request = msger.pipefdP2C
    let reply = msger.pipefdC2P
    if (!makeChannels(request, reply)) { throw IllegalStateException("cannot create macro worker pipes") }
    let input = unsafe { request.read() }
    let output = unsafe { reply.read(1) }
    let childRead = unsafe { request.read(1) }
    let childWrite = unsafe { reply.read() }
    // Use the two parent descriptor numbers as dup2 targets in the child.
    // This closes both parent ends and clears CLOEXEC only on the copies.
    // Opaque file actions fit in 80 bytes on glibc, one pointer on Darwin.
    var result: Int32 = -1
    try (storage = LibC.malloc<UInt64>(count: 32).asResource()) {
        let actions = CPointer<Unit>(storage.value)
        if (actions.isNull() || input <= 2 || childRead <= 2 || output <= 2 || childWrite <= 2 ||
            unsafe { posix_spawn_file_actions_init(actions) } != 0) {
            throw IllegalStateException("cannot initialize macro worker file actions")
        }
        try {
            let ok = unsafe {
                posix_spawn_file_actions_adddup2(actions, input, childRead) == 0 &&
                posix_spawn_file_actions_adddup2(actions, output, childWrite) == 0 &&
                posix_spawn_file_actions_addclose(actions, input) == 0 &&
                posix_spawn_file_actions_addclose(actions, output) == 0 &&
                posix_spawn_file_actions_adddup2(actions, 2, 1) == 0
            }
            if (!ok) { throw IllegalStateException("cannot redirect macro worker pipes") }
            result = spawnWorker(actions, [path, childRead.toString(), childWrite.toString(),
                if (parallel) { "1" } else { "0" }, compiler, unsafe { getpid() }.toString()])
        } finally {
            unsafe { let _ = posix_spawn_file_actions_destroy(actions) }
        }
    }
    return result
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
func macroTimeoutMs(): Int64 {
    if (let Some(value) <- Int32.tryParse(getVariable("CJCJ_MACRO_TIMEOUT_MS") ?? "")) {
        if (value > 0) { return Int64(value) }
    }
    return 30000
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
class PosixMacroWorker {
    var pid: Int32 = -1
    var timeoutMs = macroTimeoutMs()
    var start = MonoTime.now()
    var compiler = ""
    var parallel = false
    let libraries = HashMap<String, String>()

    func LibrariesCurrent(): Bool {
        for ((path, version) in libraries) {
            if (version.isEmpty() || macroLibraryVersion(path) != version) { return false }
        }
        return true
    }

    func StartRequest(): Unit { start = MonoTime.now() }

    // Only the session owner reaps or signals the pid. Never allow a late
    // waiter to mark a replacement worker dead or kill a recycled pid.
    func Exited(): Bool {
        if (pid <= 0) { return true }
        let rc = unsafe { waitpid(pid, CPointer<Int32>(), 1) } // WNOHANG
        if (rc == 0 || (rc < 0 && GetPosixPipeErrno() == 4)) { return false }
        pid = -1
        return true
    }

    func Stop(): Unit {
        libraries.clear()
        if (Exited()) { return }
        let child = pid
        pid = -1
        unsafe { let _ = kill(child, 9) }
        // A process stuck in kernel I/O must not block the evaluator on waitpid.
        let _ = spawn {
            while (unsafe { waitpid(child, CPointer<Int32>(), 0) } < 0 && GetPosixPipeErrno() == 4) { () }
        }
    }
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
func CreateMacroSrvProcess(evaluation: MacroEvaluation): Unit {
    let msger = MacroProcMsger.GetInstance()
    let compiler = evaluation.ci.GetGlobalOptions().executablePath
    let worker = msger.worker
    synchronized(msger.mutex) {
        if (msger.macroSrvRun.load() && !worker.Exited() && worker.compiler == compiler &&
            worker.parallel == evaluation.enableParallelMacro && worker.LibrariesCurrent()) {
            worker.timeoutMs = macroTimeoutMs()
            return
        }
        let path = FileUtil.JoinPath(FileUtil.GetDirPath(compiler), "../tools/bin/" + MACRO_SRV_NAME)
        if (msger.Launch(path, compiler, evaluation.enableParallelMacro)) {
            // An idle LSP may make no more requests after an asynchronous
            // worker exit. Reap it under the same lock as the stage owner.
            let child = worker.pid
            let _ = spawn {
                while (true) {
                    sleep(Duration.second)
                    synchronized(msger.sessionMutex) {
                        if (worker.pid != child) { break }
                        if (worker.Exited()) {
                            let _ = msger.AbortWorker("macro worker exited unexpectedly")
                            break
                        }
                    }
                }
            }
        }
    }
}
