package cjcj::driver

import std.collection.*
import std.fs.Directory as FSDirectory
import std.fs.File
import cjcj::frontend.{DiagnosticEngine, SourceManager}
import cjcj::option.TempFileManager

@When[os == "Linux" || os == "macOS" || os == "iOS"]
foreign {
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

private class DiffRunResult {
    public let status: Int32
    public let stdoutText: String
    public let stderrText: String
    public let timedOut: Bool

    init(status: Int32, stdoutText: String, stderrText: String, timedOut: Bool) {
        this.status = status
        this.stdoutText = stdoutText
        this.stderrText = stderrText
        this.timedOut = timedOut
    }
}

public func HasDiffOptFlag(args: Array<String>): Bool {
    for (arg in args) {
        if (arg == "--diff-opt") { return true }
        if (arg == "--") { break }
    }
    return false
}

internal func DiffOptLevel(args: Array<String>): String {
    var level = "-O2"
    for (arg in args) {
        if (arg == "--") { break }
        if (arg == "-O1" || arg == "-O2" || arg == "-O3" || arg == "-Os" || arg == "-Oz") {
            level = arg
        }
    }
    return level
}

private func DiffCompileArgs(args: Array<String>, level: String, output: String): Array<String> {
    let result = ArrayList<String>()
    result.add(args[0])
    for (i in 1..args.size) {
        if (args[i] == "--") { break }
        if (args[i] == "--diff-opt") { continue }
        result.add(args[i])
    }
    // Appending the level makes it deterministic even when the user supplied
    // a different -O flag earlier in the invocation.
    result.add(level)
    result.add("-o")
    result.add(output)
    return result.toArray()
}

private func CompileDiffVariant(args: Array<String>, level: String, output: String,
    executablePath: String, environment: HashMap<String, String>): Bool {
    let sourceManager = SourceManager()
    let diag = DiagnosticEngine()
    diag.SetSourceManager(sourceManager)
    let driver = Driver(DiffCompileArgs(args, level, output), diag, executableName: executablePath)
    driver.EnvironmentSetup(environment)
    let ok = driver.ParseArgs() && driver.ExecuteCompilation()
    TempFileManager.Instance().DeleteTempFiles()
    diag.close()
    return ok
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func CopyStdin(path: String): Bool {
    try (pathC = unsafe { LibC.mallocCString(path) }.asResource()) {
        let fd = unsafe { open(pathC.value, 1 | 64 | 512, 0o600) }
        if (fd < 0) { return false }
        if (unsafe { isatty(0) } != 0) {
            let _ = unsafe { close(fd) }
            return true
        }
        try (buffer = LibC.malloc<UInt8>(count: 65536).asResource()) {
            if (buffer.value.isNull()) {
                let _ = unsafe { close(fd) }
                return false
            }
            while (true) {
                let got = unsafe { read(0, buffer.value, UIntNative(65536)) }
                if (got <= 0) { break }
                var written: IntNative = 0
                while (written < got) {
                    let n = unsafe { write(fd, buffer.value + Int64(written), UIntNative(got - written)) }
                    if (n <= 0) {
                        let _ = unsafe { close(fd) }
                        return false
                    }
                    written += n
                }
            }
        }
        let _ = unsafe { close(fd) }
    }
    return true
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func ReadText(path: String): String {
    try {
        return String.fromUtf8(File.readFrom(path))
    } catch (e: Exception) {
        return ""
    }
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func RunDiffExecutable(executable: String, programArgs: Array<String>, inputPath: String,
    outputPath: String, errorPath: String, timeoutSeconds: Int64): DiffRunResult {
    let values = ArrayList<String>()
    values.add(executable)
    for (arg in programArgs) { values.add(arg) }
    let nativeArgs = ArrayList<CString>()
    let argv = LibC.malloc<CString>(count: values.size + 1)
    if (argv.isNull()) { return DiffRunResult(-1, "", "", false) }
    var i: Int64 = 0
    while (i < values.size) {
        let value = unsafe { LibC.mallocCString(values[i]) }
        if (value.isNull()) {
            for (allocated in nativeArgs) { unsafe { LibC.free(allocated) } }
            unsafe { LibC.free(argv) }
            return DiffRunResult(-1, "", "", false)
        }
        nativeArgs.add(value)
        unsafe { (argv + i).write(value) }
        i++
    }
    unsafe { (argv + values.size).write(CString(CPointer<UInt8>())) }
    let pid = unsafe { fork() }
    if (pid == 0) {
        try (inC = unsafe { LibC.mallocCString(inputPath) }.asResource(),
            outC = unsafe { LibC.mallocCString(outputPath) }.asResource(),
            errC = unsafe { LibC.mallocCString(errorPath) }.asResource()) {
            let input = unsafe { open(inC.value, 0, 0) }
            let output = unsafe { open(outC.value, 1 | 64 | 512, 0o600) }
            let error = unsafe { open(errC.value, 1 | 64 | 512, 0o600) }
            if (input < 0 || output < 0 || error < 0 || unsafe { dup2(input, 0) } < 0 ||
                unsafe { dup2(output, 1) } < 0 || unsafe { dup2(error, 2) } < 0) {
                unsafe { _exit(127) }
            }
            let _ = unsafe { close(input) }
            let _ = unsafe { close(output) }
            let _ = unsafe { close(error) }
            let _ = unsafe { execv(nativeArgs[0], argv) }
            unsafe { _exit(127) }
        }
    }
    if (pid < 0) {
        for (value in nativeArgs) { unsafe { LibC.free(value) } }
        unsafe { LibC.free(argv) }
        return DiffRunResult(-1, "", "", false)
    }
    var status: Int32 = 0
    let timeoutMs = timeoutSeconds * 1000
    var elapsed: Int64 = 0
    var timedOut = false
    var waitFailed = false
    while (true) {
        let result = unsafe { waitpid(pid, inout status, 1) }
        if (result == pid) { break }
        if (result < 0) {
            if (CurrentWaitErrorNumber() == 4) { continue }
            let _ = unsafe { kill(pid, 9) }
            while (true) {
                let reap = unsafe { waitpid(pid, inout status, 0) }
                if (reap >= 0 || CurrentWaitErrorNumber() != 4) { break }
            }
            waitFailed = true
            break
        }
        if (elapsed >= timeoutMs) {
            let _ = unsafe { kill(pid, 9) }
            let _ = unsafe { waitpid(pid, inout status, 0) }
            timedOut = true
            break
        }
        let _ = unsafe { usleep(10_000u32) }
        elapsed += 10
    }
    for (value in nativeArgs) { unsafe { LibC.free(value) } }
    let code = if (timedOut) { 124i32 } else if (waitFailed) { -1i32 } else if ((status & 0x7f) == 0) {
        (status >> 8) & 0xff
    } else { 128i32 + (status & 0x7f) }
    let result = DiffRunResult(code, ReadText(outputPath), ReadText(errorPath), timedOut)
    unsafe { LibC.free(argv) }
    return result
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func DiffLineStart(text: String, index: Int64): Int64 {
    var start = index
    while (start > 0 && text[start - 1] != b'\n') { start-- }
    return start
}

private func DiffLineEnd(text: String, index: Int64): Int64 {
    var end = index
    while (end < text.size && text[end] != b'\n') { end++ }
    return end
}

private func FirstDifference(label: String, left: String, right: String, leftName: String,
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
    let leftLine = if (leftStart < left.size) { left[leftStart..leftEnd] } else { "<EOF>" }
    let rightLine = if (rightStart < right.size) { right[rightStart..rightEnd] } else { "<EOF>" }
    return "  ${label} first differs at line ${line}:\n    ${leftName}: ${leftLine}\n    ${rightName}: ${rightLine}\n"
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
private func ParseTimeout(environment: HashMap<String, String>): Int64 {
    let raw = environment.get("CJCJ_DIFF_TIMEOUT") ?? "10"
    var value: Int64 = 0
    for (byte in raw.toArray()) {
        if (byte < b'0' || byte > b'9') { return 10 }
        value = value * 10 + Int64(byte - b'0')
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
        let optLevel = DiffOptLevel(args)
        if (!CompileDiffVariant(args, "-O0", o0Path, executablePath, environment) ||
            !CompileDiffVariant(args, optLevel, optPath, executablePath, environment)) {
            eprintln("--diff-opt: compilation failed")
            return 1
        }
        let programArgs = ArrayList<String>()
        var separator = false
        for (arg in args) {
            if (separator) { programArgs.add(arg) }
            else if (arg == "--") { separator = true }
        }
        let timeout = ParseTimeout(environment)
        let left = RunDiffExecutable(o0Path, programArgs.toArray(), inputPath, o0Out, o0Err, timeout)
        let right = RunDiffExecutable(optPath, programArgs.toArray(), inputPath, optOut, optErr, timeout)
        if (left.timedOut || right.timedOut) {
            eprintln("diff-opt: timed out after ${timeout}s (CJCJ_DIFF_TIMEOUT)")
            return 1
        }
        // The hook is intentionally opt-in and exists only for the surgical
        // R2G to exercise the RED diagnostic deterministically.
        let simulation = environment.get("CJCJ_DIFF_OPT_SIMULATE") ?? ""
        let simulatedStatus = if (simulation == "exit") { 1i32 } else { right.status }
        let simulatedStdout = if (simulation == "stdout") {
            right.stdoutText + "simulated diff-opt output\n"
        } else { right.stdoutText }
        let simulatedStderr = if (simulation == "stderr") {
            right.stderrText + "simulated diff-opt diagnostic\n"
        } else { right.stderrText }
        var report = ""
        if (left.status != simulatedStatus) {
            report += "  exit status differs: -O0=${left.status}, ${optLevel}=${simulatedStatus}\n"
        }
        report += FirstDifference("standard output", left.stdoutText, simulatedStdout, "-O0", optLevel)
        report += FirstDifference("standard error", left.stderrText, simulatedStderr, "-O0", optLevel)
        if (!report.isEmpty()) {
            eprintln("diff-opt: -O0 and ${optLevel} differ:")
            eprintln(report)
            return 1
        }
        eprintln("diff-opt: -O0 and ${optLevel} agree (${left.stdoutText.size + left.stderrText.size} bytes of output, exit ${left.status})")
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
