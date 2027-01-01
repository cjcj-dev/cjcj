package cjcj::driver

import std.collection.*
import std.fs.*

// Canonical ABI MAX_FLAT_PARAMS. More parameters are passed through memory, which needs a realloc option.
let P3_MAX_FLAT_PARAMS: Int64 = 16

public struct WitExport {
    public let name: String
    public let isAsync: Bool
    // Parameters are (label, WIT type). An empty result means no result.
    public let params: Array<(String, String)>
    public let result: String

    public init(name: String, isAsync: Bool, params: Array<(String, String)>, result: String) {
        this.name = name
        this.isAsync = isAsync
        this.params = params
        this.result = result
    }
}

// (component value type, flattened core type)
func WitScalar(name: String): (Int64, String) {
    return match (name) {
        case "bool" => (0x7f, "i")
        case "s8" => (0x7e, "i")
        case "u8" => (0x7d, "i")
        case "s16" => (0x7c, "i")
        case "u16" => (0x7b, "i")
        case "s32" => (0x7a, "i")
        case "u32" => (0x79, "i")
        case "s64" => (0x78, "l")
        case "u64" => (0x77, "l")
        case "f32" => (0x76, "f")
        case "f64" => (0x75, "d")
        case "char" => (0x74, "i")
        case _ => throw WasmP3Error("WIT type '" + name + "' needs wasm-tools with WASI 0.3 support")
    }
}

func IsWitWord(c: UInt8): Bool {
    return (c >= b'a' && c <= b'z') || (c >= b'A' && c <= b'Z') || (c >= b'0' && c <= b'9') || c == b'-' ||
        c == b'_' || c == b'%'
}

func WitTokens(text: String): ArrayList<String> {
    let tokens = ArrayList<String>()
    let source = text.toArray()
    let at = { i: Int64 => if (i < source.size) { source[i] } else { b' ' } }
    var i = 0
    while (i < source.size) {
        if (source[i] == b'/' && at(i + 1) == b'/') {
            while (i < source.size && source[i] != b'\n') { i++ }
        } else if (source[i] == b'/' && at(i + 1) == b'*') {
            var depth = 1
            i += 2
            while (i < source.size && depth > 0) {
                if (source[i] == b'/' && at(i + 1) == b'*') {
                    depth++
                    i++
                } else if (source[i] == b'*' && at(i + 1) == b'/') {
                    depth--
                    i++
                }
                i++
            }
            if (depth > 0) { throw WasmP3Error("invalid WIT: unterminated block comment") }
        } else if (source[i] == b'-' && at(i + 1) == b'>') {
            tokens.add("->")
            i += 2
        } else if (IsWitWord(source[i])) {
            let start = i
            while (IsWitWord(at(i)) && !(source[i] == b'-' && at(i + 1) == b'>')) { i++ }
            tokens.add(String.fromUtf8(source[start..i]))
        } else {
            if (source[i] > b' ' && source[i] < 0x7f) { tokens.add(String.fromUtf8(source[i..i + 1])) }
            i++
        }
    }
    return tokens
}

// A WIT package is one file or the top-level .wit files of a directory.
func ReadWit(path: String): String {
    if (!FileInfo(path).isDirectory()) { return String.fromUtf8(File.readFrom(path)) }
    var text = ""
    for (info in Directory.readFrom(path) where info.isRegular() && info.path.toString().endsWith(".wit")) {
        let part = String.fromUtf8(File.readFrom(info.path))
        // A comment must not run into the next file.
        WitTokens(part)
        text += part + "\n"
    }
    return text
}

// Whether the WIT needs a parser with Component Model async support.
func WitUsesAsync(text: String): Bool {
    let tokens = WitTokens(text)
    for (i in 1..tokens.size) {
        let previous = tokens[i - 1]
        if ((previous == "async" && tokens[i] == "func") ||
            ((previous == "stream" || previous == "future") && tokens[i] == "<")) { return true }
    }
    return false
}

// Reads worlds whose items are scalar function exports, which is all the built-in encoder can lift.
class WitWorldParser {
    private let tokens: ArrayList<String>
    private var next: Int64 = 0

    init(text: String) { tokens = WitTokens(text) }

    private func Peek(ahead!: Int64 = 0): String {
        return if (next + ahead < tokens.size) { tokens[next + ahead] } else { "" }
    }

    private func Take(): String {
        let token = Peek()
        next++
        return token
    }

    private func Expect(token: String): Unit {
        let found = Take()
        if (found != token) { throw WasmP3Error("invalid WIT: expected '" + token + "' but found '" + found + "'") }
    }

    // WIT names that differ only in case are the same name.
    private func Declare(seen: HashSet<String>, kind: String, name: String): Unit {
        let key = name.toAsciiLower()
        if (seen.contains(key)) { throw WasmP3Error("invalid WIT: duplicate " + kind + " '" + name + "'") }
        seen.add(key)
    }

    func Exports(world: String): ArrayList<WitExport> {
        var start = -1
        var worlds = 0
        let seenWorlds = HashSet<String>()
        for (i in 2..tokens.size where tokens[i - 2] == "world" && tokens[i] == "{") {
            let name = tokens[i - 1].replace("%", "")
            Declare(seenWorlds, "world", name)
            worlds++
            if (world.isEmpty() || name == world) { start = i + 1 }
        }
        if (start < 0) { throw WasmP3Error("world '" + world + "' is missing from the WIT") }
        if (world.isEmpty() && worlds > 1) { throw WasmP3Error("the WIT has several worlds, use --wasm-world") }
        next = start
        let result = ArrayList<WitExport>()
        let seenExports = HashSet<String>()
        while (Peek() != "}") {
            let item = Take()
            if (item != "export" || Peek(ahead: 1) != ":" || (Peek(ahead: 2) != "func" && Peek(ahead: 2) != "async")) {
                throw WasmP3Error("this WIT world needs wasm-tools with WASI 0.3 support (near '" + item + "')")
            }
            let function = Function()
            Declare(seenExports, "export", function.name)
            result.add(function)
        }
        return result
    }

    private func Scalar(): String {
        let name = Take()
        let _ = WitScalar(name)
        return name
    }

    private func Function(): WitExport {
        let name = Take().replace("%", "")
        Expect(":")
        let isAsync = Peek() == "async"
        if (isAsync) { Take() }
        Expect("func")
        Expect("(")
        let params = ArrayList<(String, String)>()
        let seenParams = HashSet<String>()
        while (Peek() != ")") {
            let label = Take().replace("%", "")
            Declare(seenParams, "parameter of '" + name + "'", label)
            Expect(":")
            params.add((label, Scalar()))
            if (Peek() != ")") { Expect(",") }
        }
        Expect(")")
        var result = ""
        if (Peek() == "->") {
            Take()
            result = Scalar()
        }
        Expect(";")
        return WitExport(name, isAsync, params.toArray(), result)
    }
}

func CheckP3Exports(core: CoreSurface, exports: ArrayList<WitExport>): Unit {
    for (item in exports) {
        // Every supported WIT type flattens to one core value.
        if (item.params.size > P3_MAX_FLAT_PARAMS) {
            throw WasmP3Error("export '" + item.name + "' has " + item.params.size.toString() +
                " parameters, at most 16 flat parameters supported for direct async lift")
        }
        var params = ""
        for ((_, name) in item.params) { params += WitScalar(name)[1] }
        let results = if (item.result.isEmpty()) { "" } else { WitScalar(item.result)[1] }
        let signature = core.ExportSignature(item.name) ??
            throw WasmP3Error("missing core export '" + item.name + "' required by the WIT world")
        if (signature != params + ">" + results) {
            throw WasmP3Error("core export '" + item.name + "' does not match its WIT signature")
        }
    }
}
