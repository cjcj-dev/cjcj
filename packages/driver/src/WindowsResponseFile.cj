package cjcj::driver

@When[os == "Windows" || test]
import std.collection.ArrayList
@When[os == "Windows" || test]
import cjcj::option.TempFileManager

@When[os == "Windows" || test]
private let WINDOWS_LINKER_RSP_THRESHOLD: Int64 = 32000
@When[os == "Windows" || test]
private let WINDOWS_QUOTE: UInt8 = 0x22u8
@When[os == "Windows" || test]
private let WINDOWS_BACKSLASH: UInt8 = 0x5cu8

@When[os == "Windows" || test]
func WindowsLinkerNeedsResponseFile(program: String, commandLength: Int64): Bool {
    // Policy is selected by the host launch path, not by the target triple.
    let normalized = program.replace("\\", "/")
    let start = (normalized.lastIndexOf("/") ?? -1) + 1
    let name = normalized[start..].toAsciiLower()
    return commandLength >= WINDOWS_LINKER_RSP_THRESHOLD &&
        (name == "ld.lld" || name == "ld.lld.exe" ||
            name == "llvm-ar" || name == "llvm-ar.exe" ||
            name == "wasm-ld" || name == "wasm-ld.exe" ||
            name == "ld64.lld" || name == "ld64.lld.exe")
}

// The Windows CRT treats a backslash literally unless it precedes a quote.
// Double those runs and escape literal quotes; also double the trailing run
// before the closing quote. Use the same encoding in argv and in the rsp.
@When[os == "Windows" || test]
private func AppendWindowsQuotedArgument(out: ArrayList<UInt8>, argument: String): Unit {
    out.add(WINDOWS_QUOTE)
    var backslashes: Int64 = 0
    for (byte in argument.toArray()) {
        if (byte == WINDOWS_BACKSLASH) {
            backslashes++
            continue
        }
        let count = if (byte == WINDOWS_QUOTE) { 2 * backslashes + 1 } else { backslashes }
        for (_ in 0..count) { out.add(WINDOWS_BACKSLASH) }
        out.add(byte)
        backslashes = 0
    }
    for (_ in 0..(2 * backslashes)) { out.add(WINDOWS_BACKSLASH) }
    out.add(WINDOWS_QUOTE)
}

@When[os == "Windows" || test]
func BuildWindowsCommandLine(arguments: Array<String>): String {
    let bytes = ArrayList<UInt8>()
    for (i in 0..arguments.size) {
        if (i != 0) { bytes.add(0x20u8) }
        AppendWindowsQuotedArgument(bytes, arguments[i])
    }
    return String.fromUtf8(bytes.toArray())
}

@When[os == "Windows" || test]
func SerializeWindowsResponseFile(arguments: Array<String>): String {
    if (arguments.size < 2) { return "" }
    let bytes = ArrayList<UInt8>()
    // argv[0] is supplied by CreateProcessW, not by the response file.
    for (i in 1..arguments.size) {
        AppendWindowsQuotedArgument(bytes, arguments[i])
        bytes.add(0x0au8)
    }
    return String.fromUtf8(bytes.toArray())
}

@When[os == "Windows" || test]
func PrepareWindowsToolCommandLine(arguments: Array<String>): String {
    let direct = BuildWindowsCommandLine(arguments)
    if (!arguments.isEmpty() && WindowsLinkerNeedsResponseFile(arguments[0], direct.size)) {
        let body = SerializeWindowsResponseFile(arguments)
        if (!body.isEmpty()) {
            if (let Some(path) <- TempFileManager.Instance().CreateResponseFile(body)) {
                return BuildWindowsCommandLine([arguments[0], "@" + path])
            }
        }
    }
    return direct
}
