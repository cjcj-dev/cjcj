package cjcj::driver

import std.collection.*
import std.fs.Directory as FSDirectory
import std.fs.File
import cjcj::utils.TryParseInt
import cjcj::frontend.{DiagnosticEngine, SourceManager}
import cjcj::option.{ArgList, ArgType, CreateOptionTable, ID, OptionArgInstance, TempFileManager}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
foreign {
    func fcntl(fd: Int32, cmd: Int32, ...): Int32
    func fork(): Int32
    func execv(path: CString, argv: CPointer<CString>): Int32
    func _exit(status: Int32): Unit
    func dup2(oldfd: Int32, newfd: Int32): Int32
    func open(path: CString, flags: Int32, ...): Int32
    func read(fd: Int32, buf: CPointer<UInt8>, count: UIntNative): IntNative
    func kill(pid: Int32, signal: Int32): Int32
    func usleep(usec: UInt32): Int32
    func isatty(fd: Int32): Int32
}

internal class DiffRunResult {
    let status: Int32
    let stdoutBytes: Array<UInt8>
    let stderrBytes: Array<UInt8>
    let timedOut: Bool
    let failure: String
    prop failed: Bool { get() { !failure.isEmpty() } }

    init(status: Int32, stdoutBytes: Array<UInt8>, stderrBytes: Array<UInt8>, timedOut: Bool) {
        this.status = status
        this.stdoutBytes = stdoutBytes
        this.stderrBytes = stderrBytes
        this.timedOut = timedOut
        failure = ""
    }

    init(failure: String) {
        this.failure = failure
        status = -1
        stdoutBytes = []
        stderrBytes = []
        timedOut = false
    }
}

internal class DiffArguments {
    var enabled = false
    var level = "-O2"
    let compiler = ArrayList<String>()
    let program = ArrayList<String>()

    init(args: Array<String>) {
        let parsed = ArgList()
        if (!CreateOptionTable().ParseArgs(args, parsed) || args.isEmpty()) { return }
        compiler.add(args[0])
        for (i in 0..parsed.args.size) {
            let arg = parsed.args[i]
            if (parsed.EndOfOptions >= 0 && i >= parsed.EndOfOptions) {
                program.add(arg.str)
                continue
            }
            if (let Some(opt) <- (arg as OptionArgInstance)) {
                match (opt.info.GetID()) {
                    case ID.DIFF_OPT =>
                        enabled = true
                        continue
                    case ID.OPTIMIZATION_1 | ID.OPTIMIZATION_2 | ID.OPTIMIZATION_3 |
                         ID.OPTIMIZATION_S | ID.OPTIMIZATION_Z => level = opt.info.GetName()
                    case ID.OPTIMIZATION_CUSTOM =>
                        // Visible-only option tables parse -O3 through the joined -O form.
                        let n = TryParseInt(opt.value) ?? 0
                        if (n > 0) { level = if (n >= 3) { "-O3" } else { "-O${n}" } }
                    case _ => ()
                }
                if (opt.argType == ArgType.PartiallyParsed) {
                    compiler.add(opt.name)
                    compiler.add(opt.value)
                    continue
                }
            }
            compiler.add(arg.str)
        }
    }

    func CompileArgs(level: String, output: String): Array<String> {
        let result = ArrayList<String>(compiler)
        result.add(all: [level, "-o", output])
        return result.toArray()
    }
}

public func HasDiffOptFlag(args: Array<String>): Bool {
    return args.contains("--diff-opt") && DiffArguments(args).enabled
}

private func CompileDiffVariant(args: DiffArguments, level: String, output: String,
    executablePath: String, environment: HashMap<String, String>): Bool {
    return WithDiffVariant { diag =>
        let driver = Driver(args.CompileArgs(level, output), diag, executableName: executablePath)
        driver.EnvironmentSetup(environment)
        driver.ParseArgs() && driver.ExecuteCompilation()
    }
}

internal func WithDiffVariant(compile: (DiagnosticEngine) -> Bool): Bool {
    var ok = false
    try (diag = DiagnosticEngine()) {
        var completed = false
        try {
            diag.SetSourceManager(SourceManager())
            ok = compile(diag)
            completed = true
        } finally {
            try {
                TempFileManager.Instance().DeleteTempFiles()
            } catch (e: Exception) {
                if (completed) { throw e }
            }
        }
    }
    return ok
}

@When[os == "Linux"]
private let DIFF_WRITE_FLAGS: Int32 = 1 | 64 | 512 // O_WRONLY | O_CREAT | O_TRUNC
@When[os == "macOS" || os == "iOS"]
private let DIFF_WRITE_FLAGS: Int32 = 1 | 0x200 | 0x400

@When[os == "Linux" || os == "macOS" || os == "iOS"]
internal func CopyStdin(path: String, inputFd!: Int32 = 0): Bool {
    try (pathC = unsafe { LibC.mallocCString(path) }.asResource()) {
        let fd = unsafe { open(pathC.value, DIFF_WRITE_FLAGS, 0o600) }
        if (fd < 0) { return false }
        if (unsafe { isatty(inputFd) } != 0) {
            let _ = unsafe { close(fd) }
            return true
        }
        try (buffer = LibC.malloc<UInt8>(count: 65536).asResource()) {
            if (buffer.value.isNull()) {
                let _ = unsafe { close(fd) }
                return false
            }
            while (true) {
                let got = unsafe { read(inputFd, buffer.value, UIntNative(65536)) }
                if (got == 0) { break }
                if (got < 0) {
                    if (CurrentWaitErrorNumber() == EINTR) { continue }
                    let _ = unsafe { close(fd) }
                    return false
                }
                var written: IntNative = 0
                while (written < got) {
                    let n = unsafe { write(fd, buffer.value + Int64(written), UIntNative(got - written)) }
                    if (n < 0 && CurrentWaitErrorNumber() == EINTR) { continue }
                    if (n <= 0) {
                        let _ = unsafe { close(fd) }
                        return false
                    }
                    written += n
                }
            }
        }
        if (unsafe { close(fd) } != 0) { return false }
    }
    return true
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
internal func ReapDiffChild(wait: () -> Int32, errorNumber!: () -> Int32 = CurrentWaitErrorNumber): Bool {
    var result = wait()
    while (result < 0 && errorNumber() == EINTR) { result = wait() }
    return result > 0
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
internal func RunDiffExecutable(executable: String, programArgs: Array<String>, inputPath: String,
    outputPath: String, errorPath: String, timeoutSeconds: Int64): DiffRunResult {
    let nativeArgs = ArrayList<CString>()
    var launch: (Int32, Int32) = (-1, -1)
    try (argv = LibC.malloc<CString>(count: programArgs.size + 2).asResource(),
        inC = unsafe { LibC.mallocCString(inputPath) }.asResource(),
        outC = unsafe { LibC.mallocCString(outputPath) }.asResource(),
        errC = unsafe { LibC.mallocCString(errorPath) }.asResource()) {
        if (argv.value.isNull() || inC.value.isNull() || outC.value.isNull() || errC.value.isNull()) {
            return DiffRunResult("cannot allocate launch arguments")
        }
        if (!WriteNativeStringArray([executable].concat(programArgs), argv.value, nativeArgs)) {
            return DiffRunResult("cannot allocate launch arguments")
        }
        launch = LaunchDiffChild(nativeArgs[0], argv.value, inC.value, outC.value, errC.value)
    } finally {
        FreeCStringList(nativeArgs)
    }
    let (pid, launchFd) = launch
    if (pid < 0) { return DiffRunResult("cannot launch " + executable) }
    try {
        return WaitDiffChild(pid, launchFd, timeoutSeconds, outputPath, errorPath)
    } finally {
        let _ = unsafe { close(launchFd) }
    }
}

// The write end closes on successful exec. A byte means redirection or exec failed,
// leaving every program exit status (including 127) available for comparison.
@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func LaunchDiffChild(executable: CString, argv: CPointer<CString>, inC: CString, outC: CString,
    errC: CString): (Int32, Int32) {
    var fds = PipeFds()
    if (unsafe { pipe(inout fds) } < 0) { return (-1, -1) }
    if (fds.writeFd <= 2 || unsafe { fcntl(fds.writeFd, 2, 1i32) } < 0) { // F_SETFD, FD_CLOEXEC
        unsafe { close(fds.readFd); close(fds.writeFd) }
        return (-1, -1)
    }
    let pid = unsafe { fork() }
    if (pid == 0) {
        unsafe {
            close(fds.readFd)
            let input = open(inC, 0, 0)
            let output = open(outC, DIFF_WRITE_FLAGS, 0o600)
            let error = open(errC, DIFF_WRITE_FLAGS, 0o600)
            if (input >= 0 && output >= 0 && error >= 0 && dup2(input, 0) >= 0 &&
                dup2(output, 1) >= 0 && dup2(error, 2) >= 0) {
                if (input > 2) { close(input) }
                if (output > 2) { close(output) }
                if (error > 2) { close(error) }
                execv(executable, argv)
            }
            var byte: UInt8 = 1
            while (write(fds.writeFd, inout byte, 1) < 0 && CurrentWaitErrorNumber() == EINTR) {}
            _exit(127)
        }
    }
    unsafe { close(fds.writeFd) }
    if (pid < 0) { unsafe { close(fds.readFd) } }
    return (pid, fds.readFd)
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func WaitDiffChild(pid: Int32, launchFd: Int32, timeoutSeconds: Int64, outputPath: String,
    errorPath: String): DiffRunResult {
    var status: Int32 = 0
    let timeoutMs = timeoutSeconds * 1000
    var elapsed: Int64 = 0
    while (true) {
        let result = unsafe { waitpid(pid, inout status, 1) }
        if (result == pid) { break }
        if (result < 0) {
            let err = CurrentWaitErrorNumber()
            if (err == EINTR) { continue }
            // ECHILD means there is no longer a child whose PID we own.
            if (err == 10) { return DiffRunResult("child already reaped") }
        }
        if (result < 0 || elapsed >= timeoutMs) {
            let _ = unsafe { kill(pid, 9) }
            let reaped = ReapDiffChild({ => unsafe { waitpid(pid, CPointer<Int32>(), 0) } })
            if (!reaped || result < 0) { return DiffRunResult("cannot wait for child") }
            return DiffRunResult(124, [], [], true)
        }
        let _ = unsafe { usleep(10_000u32) }
        elapsed += 10
    }
    // Check after reaping so a stalled setup is subject to the same timeout.
    var byte: UInt8 = 0
    var n: IntNative = -1
    do {
        n = unsafe { read(launchFd, inout byte, 1) }
    } while (n < 0 && CurrentWaitErrorNumber() == EINTR)
    if (n != 0) { return DiffRunResult("cannot redirect streams or execute child") }
    let code = if ((status & 0x7f) == 0) { (status >> 8) & 0xff } else { 128i32 + (status & 0x7f) }
    try {
        return DiffRunResult(code, File.readFrom(outputPath), File.readFrom(errorPath), false)
    } catch (e: Exception) {
        return DiffRunResult("cannot read captured output: " + e.message)
    }
}

private func DiffLineStart(text: Array<UInt8>, index: Int64): Int64 {
    var start = index
    while (start > 0 && text[start - 1] != b'\n') { start-- }
    return start
}

private func DiffLineEnd(text: Array<UInt8>, index: Int64): Int64 {
    for (pos in index..text.size) {
        if (text[pos] == b'\n') { return pos }
    }
    return text.size
}

private func DisplayDiffLine(bytes: Array<UInt8>): String {
    try {
        return String.fromUtf8(bytes)
    } catch (_: Exception) {
        return bytes.toString()
    }
}

internal func FirstDifference(label: String, left: Array<UInt8>, right: Array<UInt8>, leftName: String,
    rightName: String): String {
    let limit = if (left.size < right.size) { left.size } else { right.size }
    var index: Int64 = 0
    while (index < limit && left[index] == right[index]) { index++ }
    if (index == limit && left.size == right.size) { return "" }
    var line: Int64 = 1
    var cursor: Int64 = 0
    while (cursor < index) {
        if (left[cursor] == b'\n' || right[cursor] == b'\n') { line++ }
        cursor++
    }
    let leftStart = DiffLineStart(left, index)
    let rightStart = DiffLineStart(right, index)
    let leftEnd = DiffLineEnd(left, index)
    let rightEnd = DiffLineEnd(right, index)
    let leftLine = if (leftStart < left.size) { DisplayDiffLine(left[leftStart..leftEnd]) } else { "<EOF>" }
    let rightLine = if (rightStart < right.size) { DisplayDiffLine(right[rightStart..rightEnd]) } else { "<EOF>" }
    return "  ${label} first differs at line ${line}:\n    ${leftName}: ${leftLine}\n    ${rightName}: ${rightLine}\n"
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
internal func ParseTimeout(environment: HashMap<String, String>): Int64 {
    let raw = environment.get("CJCJ_DIFF_TIMEOUT") ?? "10"
    let maxSeconds = (Int64.Max - 10) / 1000
    var value: Int64 = 0
    for (byte in raw.toArray()) {
        if (byte < b'0' || byte > b'9') { return 10 }
        let digit = Int64(byte - b'0')
        if (value > (maxSeconds - digit) / 10) { return 10 }
        value = value * 10 + digit
    }
    return if (value > 0) { value } else { 10 }
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
public func RunDiffOpt(args: Array<String>, executablePath: String,
    environment: HashMap<String, String>): Int64 {
    let parent = environment.get("TMPDIR") ?? "/tmp"
    let directory = try {
        FSDirectory.createTemp(parent).toString()
    } catch (e: Exception) {
        eprintln("--diff-opt: cannot create temporary directory: ${e.message}")
        return 1
    }
    let inputPath = FileUtil.JoinPath(directory, "stdin")
    let o0Path = FileUtil.JoinPath(directory, "O0")
    let optPath = FileUtil.JoinPath(directory, "opt")
    let o0Out = FileUtil.JoinPath(directory, "O0.stdout")
    let o0Err = FileUtil.JoinPath(directory, "O0.stderr")
    let optOut = FileUtil.JoinPath(directory, "opt.stdout")
    let optErr = FileUtil.JoinPath(directory, "opt.stderr")
    try {
        if (!CopyStdin(inputPath)) {
            eprintln("--diff-opt: cannot capture stdin")
            return 1
        }
        let parsed = DiffArguments(args)
        let optLevel = parsed.level
        if (!CompileDiffVariant(parsed, "-O0", o0Path, executablePath, environment) ||
            !CompileDiffVariant(parsed, optLevel, optPath, executablePath, environment)) {
            eprintln("--diff-opt: compilation failed")
            return 1
        }
        let programArgs = parsed.program.toArray()
        let timeout = ParseTimeout(environment)
        let left = RunDiffExecutable(o0Path, programArgs, inputPath, o0Out, o0Err, timeout)
        let right = RunDiffExecutable(optPath, programArgs, inputPath, optOut, optErr, timeout)
        if (left.failed || right.failed) {
            eprintln("diff-opt: " + if (left.failed) { left.failure } else { right.failure })
            return 1
        }
        if (left.timedOut || right.timedOut) {
            eprintln("diff-opt: timed out after ${timeout}s (CJCJ_DIFF_TIMEOUT)")
            return 1
        }
        // The hook is intentionally opt-in and exists only for the surgical
        // R2G to exercise the RED diagnostic deterministically.
        let simulation = environment.get("CJCJ_DIFF_OPT_SIMULATE") ?? ""
        let simulatedStatus = if (simulation == "exit") { 1i32 } else { right.status }
        let simulatedStdout = if (simulation == "stdout") {
            right.stdoutBytes.concat("simulated diff-opt output\n".toArray())
        } else { right.stdoutBytes }
        let simulatedStderr = if (simulation == "stderr") {
            right.stderrBytes.concat("simulated diff-opt diagnostic\n".toArray())
        } else { right.stderrBytes }
        var report = ""
        if (left.status != simulatedStatus) {
            report += "  exit status differs: -O0=${left.status}, ${optLevel}=${simulatedStatus}\n"
        }
        report += FirstDifference("standard output", left.stdoutBytes, simulatedStdout, "-O0", optLevel)
        report += FirstDifference("standard error", left.stderrBytes, simulatedStderr, "-O0", optLevel)
        if (!report.isEmpty()) {
            eprintln("diff-opt: -O0 and ${optLevel} differ:")
            eprintln(report)
            return 1
        }
        eprintln("diff-opt: -O0 and ${optLevel} agree (${left.stdoutBytes.size + left.stderrBytes.size} bytes of output, exit ${left.status})")
        return 0
    } finally {
        let _ = FileUtil.RemoveDirectoryRecursively(directory)
    }
}

@When[os != "Linux" && os != "macOS" && os != "iOS"]
public func RunDiffOpt(_: Array<String>, _: String, _: HashMap<String, String>): Int64 {
    eprintln("--diff-opt is only supported on POSIX hosts")
    return 1
}
