package cjcj::driver

import std.collection.*
import std.fs.*
import std.process.{execute, executeWithOutput}
import cjcj::incremental_compilation.AtomicWriteBytes

/**
 * WASI 0.3 component encoding.
 *
 * wasm-tools 1.217 encodes everything a core module needs from WASI 0.2 (wasi-libc imports 0.2 sockets and the
 * Preview 1 adapter), but knows nothing about Component Model async. The driver therefore gives it a placeholder
 * adapter for cjcj:wasip3/async. EncodeP3Component swaps the placeholder for a table of trampolines and appends
 * the 0.3 imports, canonical async built-ins and async lifts. Appending keeps all existing indices valid.
 */
let P3_ASYNC_MODULE: String = "cjcj:wasip3/async"
let P3_RUN_INTERFACE: String = "wasi:cli/run@0.3.0"
let P3_CLOCK_INTERFACE: String = "wasi:clocks/monotonic-clock@0.3.0"
let P3_TABLE: String = "cjcj-table"
// Canonical ABI MAX_FLAT_PARAMS. More parameters are passed through memory, which needs a realloc option.
let P3_MAX_FLAT_PARAMS: Int64 = 16

public class WasmP3Error <: Exception {
    public init(message: String) { super(message) }
}

// Core signatures of the runtime's imports: i is i32 and l is i64.
let P3_ASYNC_FUNCS: Array<(String, String, String)> = [
    ("waitable-set-new", "", "i"), ("waitable-set-wait", "ii", "i"), ("waitable-set-poll", "ii", "i"),
    ("waitable-set-drop", "i", ""), ("waitable-join", "ii", ""), ("subtask-drop", "i", ""),
    ("subtask-cancel", "i", "i"), ("task-return-run", "i", ""), ("monotonic-now", "", "l"),
    ("monotonic-wait-for", "l", "i"), ("stream-u8-new", "", "l"), ("stream-u8-read", "iii", "i"),
    ("stream-u8-write", "iii", "i"), ("stream-u8-drop-readable", "i", ""), ("stream-u8-drop-writable", "i", ""),
    ("future-u32-new", "", "l"), ("future-u32-read", "ii", "i"), ("future-u32-write", "ii", "i"),
    ("future-u32-drop-readable", "i", ""), ("future-u32-drop-writable", "i", ""),
    ("stream-u8-cancel-read", "i", "i"), ("stream-u8-cancel-write", "i", "i"),
    ("future-u32-cancel-read", "i", "i"), ("future-u32-cancel-write", "i", "i")
]

class WasmWriter {
    let bytes = ArrayList<UInt8>()

    func Byte(value: Int64): WasmWriter { bytes.add(UInt8(value)); return this }
    func Bytes(values: Array<UInt8>): WasmWriter { bytes.add(all: values); return this }

    func Unsigned(value: Int64): WasmWriter {
        var rest = value
        while (rest >= 0x80) {
            bytes.add(UInt8((rest & 0x7f) | 0x80))
            rest >>= 7
        }
        bytes.add(UInt8(rest))
        return this
    }

    func Name(value: String): WasmWriter { return Unsigned(value.size).Bytes(value.toArray()) }

    // Component import and export names carry a leading kind byte.
    func ExternName(value: String): WasmWriter { return Byte(0).Name(value) }
    func Section(id: Int64, body: WasmWriter): WasmWriter { return Byte(id).Sized(body) }
    func Sized(body: WasmWriter): WasmWriter { return Unsigned(body.bytes.size).Bytes(body.bytes.toArray()) }
    func ToArray(): Array<UInt8> { return bytes.toArray() }
}

/**
 * Component value types are s33. An index is non-negative, so a last group with bit 6 set needs one more byte.
 * Without it, index 64 would be 0x40, a negative number like the codes of the primitive types.
 */
func WriteSleb33(out: WasmWriter, typeIdx: Int64): WasmWriter {
    var rest = typeIdx
    while (rest >= 0x40) {
        out.Byte((rest & 0x7f) | 0x80)
        rest >>= 7
    }
    return out.Byte(rest)
}

class WasmReader {
    var position: Int64 = 0
    let data: Array<UInt8>

    init(data: Array<UInt8>) { this.data = data }

    func AtEnd(): Bool { return position >= data.size }

    func Byte(): Int64 {
        if (AtEnd()) { throw WasmP3Error("truncated WebAssembly binary") }
        let value = Int64(data[position])
        position++
        return value
    }

    func Unsigned(): Int64 {
        var result = 0
        for (shift in 0..35 : 7) {
            let value = Byte()
            // The fifth byte of a u32 holds its last four bits.
            if (shift == 28 && value > 0x0f) { break }
            result |= (value & 0x7f) << shift
            if (value < 0x80) { return result }
        }
        throw WasmP3Error("invalid LEB128 integer")
    }

    func Take(size: Int64): Array<UInt8> {
        if (size > data.size - position) { throw WasmP3Error("truncated WebAssembly binary") }
        let result = data[position..position + size]
        position += size
        return result
    }

    func Name(): String { return String.fromUtf8(Take(Unsigned())) }
}

func ReadWasmHeader(data: Array<UInt8>, header: Array<UInt8>, kind: String): WasmReader {
    if (data.size < 8 || data[0..8] != header) { throw WasmP3Error("not a " + kind) }
    let reader = WasmReader(data)
    reader.position = 8
    return reader
}

let CORE_HEADER: Array<UInt8> = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]
let COMPONENT_HEADER: Array<UInt8> = [0, 0x61, 0x73, 0x6d, 13, 0, 1, 0]

func CoreValueType(code: Int64): String {
    return match (code) {
        case 0x7f => "i"
        case 0x7e => "l"
        case 0x7d => "f"
        case 0x7c => "d"
        case _ => "?"
    }
}

func CoreValueCode(name: Rune): Int64 {
    return match (name) {
        case r'i' => 0x7f
        case r'l' => 0x7e
        case r'f' => 0x7d
        case _ => 0x7c
    }
}

// The import and export surface of a core module. Signatures read as "params>results".
class CoreSurface {
    let types = ArrayList<String>()
    let functions = ArrayList<Int64>()
    let imports = ArrayList<(String, String, String)>()
    let exports = HashMap<String, (Int64, Int64)>()

    static func Parse(data: Array<UInt8>): CoreSurface {
        let result = CoreSurface()
        let reader = ReadWasmHeader(data, CORE_HEADER, "core WebAssembly module")
        while (!reader.AtEnd()) {
            let id = reader.Byte()
            let body = WasmReader(reader.Take(reader.Unsigned()))
            match (id) {
                case 1 => result.ReadTypes(body)
                case 2 => result.ReadImports(body)
                case 3 => for (_ in 0..body.Unsigned()) { result.functions.add(body.Unsigned()) }
                case 7 => for (_ in 0..body.Unsigned()) {
                    let name = body.Name()
                    let kind = body.Byte()
                    result.exports[name] = (kind, body.Unsigned())
                }
                case _ => ()
            }
        }
        return result
    }

    private func ReadTypes(body: WasmReader): Unit {
        for (_ in 0..body.Unsigned()) {
            // Clang emits plain function types only. Leave anything else unresolved instead of guessing.
            if (body.Byte() != 0x60) { return }
            let params = ReadValueTypes(body)
            types.add(params + ">" + ReadValueTypes(body))
        }
    }

    private func ReadValueTypes(body: WasmReader): String {
        var result = ""
        for (_ in 0..body.Unsigned()) { result += CoreValueType(ReadValueType(body)) }
        return result
    }

    private func ReadValueType(body: WasmReader): Int64 {
        let code = body.Byte()
        // ref and ref null carry a heap type.
        if (code == 0x63 || code == 0x64) { body.Unsigned() }
        return code
    }

    private func ReadLimits(body: WasmReader): Unit {
        let flags = body.Byte()
        body.Unsigned()
        if ((flags & 1) != 0) { body.Unsigned() }
    }

    private func ReadImports(body: WasmReader): Unit {
        for (_ in 0..body.Unsigned()) {
            let from = body.Name()
            let name = body.Name()
            match (body.Byte()) {
                case 0 =>
                    let index = body.Unsigned()
                    functions.add(index)
                    imports.add((from, name, SignatureOf(index)))
                case 1 =>
                    ReadValueType(body)
                    ReadLimits(body)
                case 2 => ReadLimits(body)
                case 3 =>
                    ReadValueType(body)
                    body.Byte()
                case 4 =>
                    body.Byte()
                    body.Unsigned()
                case _ => throw WasmP3Error("unknown core import kind for " + from + "." + name)
            }
        }
    }

    private func SignatureOf(index: Int64): String { return if (index < types.size) { types[index] } else { "?" } }

    func ExportSignature(name: String): ?String {
        let (kind, index) = exports.get(name) ?? return None
        if (kind != 0 || index >= functions.size) { return None }
        return SignatureOf(functions[index])
    }

    func AsyncImports(): ArrayList<Int64> {
        let result = ArrayList<Int64>()
        for ((from, name, signature) in imports where from == P3_ASYNC_MODULE) {
            var slot = -1
            for (i in 0..P3_ASYNC_FUNCS.size where P3_ASYNC_FUNCS[i][0] == name) { slot = i }
            if (slot < 0) { throw WasmP3Error("unknown import " + from + "." + name) }
            if (signature != P3_ASYNC_FUNCS[slot][1] + ">" + P3_ASYNC_FUNCS[slot][2]) {
                throw WasmP3Error("import " + from + "." + name + " has an incompatible signature")
            }
            if (!result.contains(slot)) { result.add(slot) }
        }
        return result
    }
}

func CoreFuncType(params: String, results: String): WasmWriter {
    let out = WasmWriter().Byte(0x60)
    for (types in [params, results]) {
        out.Unsigned(types.size)
        for (value in types.runes()) { out.Byte(CoreValueCode(value)) }
    }
    return out
}

/**
 * A core module exporting every cjcj:wasip3/async function. The placeholder traps, since wasm-tools 1.217 rejects
 * tables in adapters. The real one calls through an exported table that is filled once core memory exists.
 */
func P3AsyncModule(placeholder!: Bool): Array<UInt8> {
    let count = P3_ASYNC_FUNCS.size
    let types = WasmWriter().Unsigned(count)
    let functions = WasmWriter().Unsigned(count)
    let exports = WasmWriter().Unsigned(if (placeholder) { count } else { count + 1 })
    let code = WasmWriter().Unsigned(count)
    if (!placeholder) { exports.Name(P3_TABLE).Byte(1).Unsigned(0) }
    for (i in 0..count) {
        let (name, params, results) = P3_ASYNC_FUNCS[i]
        types.Bytes(CoreFuncType(params, results).ToArray())
        functions.Unsigned(i)
        exports.Name(name).Byte(0).Unsigned(i)
        let body = WasmWriter().Unsigned(0)
        if (placeholder) {
            body.Byte(0x00)
        } else {
            for (local in 0..params.size) { body.Byte(0x20).Unsigned(local) }
            body.Byte(0x41).Byte(i).Byte(0x11).Unsigned(i).Unsigned(0)
        }
        code.Sized(body.Byte(0x0b))
    }
    let out = WasmWriter().Bytes(CORE_HEADER).Section(1, types).Section(3, functions)
    if (!placeholder) {
        out.Section(4, WasmWriter().Unsigned(1).Byte(0x70).Byte(1).Unsigned(count).Unsigned(count))
    }
    return out.Section(7, exports).Section(10, code).ToArray()
}

// Imports the trampoline table and the real functions, then stores them with one active segment each.
func P3FixupModule(slots: ArrayList<Int64>): Array<UInt8> {
    let types = WasmWriter().Unsigned(slots.size)
    let imports = WasmWriter().Unsigned(slots.size + 1)
    let elements = WasmWriter().Unsigned(slots.size)
    imports.Name("").Name(P3_TABLE).Byte(1).Byte(0x70).Byte(1).Unsigned(P3_ASYNC_FUNCS.size)
        .Unsigned(P3_ASYNC_FUNCS.size)
    for (i in 0..slots.size) {
        let (name, params, results) = P3_ASYNC_FUNCS[slots[i]]
        types.Bytes(CoreFuncType(params, results).ToArray())
        imports.Name("").Name(name).Byte(0).Unsigned(i)
        elements.Byte(0).Byte(0x41).Byte(slots[i]).Byte(0x0b).Unsigned(1).Unsigned(i)
    }
    return WasmWriter().Bytes(CORE_HEADER).Section(1, types).Section(2, imports).Section(9, elements).ToArray()
}

// run() for a runtime without its own async entry point: _start, task.return(ok), exit.
func P3StartModule(): Array<UInt8> {
    let types = WasmWriter().Unsigned(4).Bytes(CoreFuncType("", "").ToArray()).Bytes(CoreFuncType("i", "").ToArray())
        .Bytes(CoreFuncType("", "i").ToArray()).Bytes(CoreFuncType("iii", "i").ToArray())
    let imports = WasmWriter().Unsigned(2).Name("").Name("_start").Byte(0).Unsigned(0)
        .Name("").Name("task-return-run").Byte(0).Unsigned(1)
    let exports = WasmWriter().Unsigned(2).Name("cjw_wasip3_run").Byte(0).Unsigned(2)
        .Name("cjw_wasip3_callback").Byte(0).Unsigned(3)
    let run = WasmWriter().Bytes([0, 0x10, 0, 0x41, 0, 0x10, 1, 0x41, 0, 0x0b])
    let callback = WasmWriter().Bytes([0, 0x41, 0, 0x0b])
    return WasmWriter().Bytes(CORE_HEADER).Section(1, types).Section(2, imports)
        .Section(3, WasmWriter().Unsigned(2).Unsigned(2).Unsigned(3)).Section(7, exports)
        .Section(10, WasmWriter().Unsigned(2).Sized(run).Sized(callback)).ToArray()
}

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
func WitScalar(name: String): ?(Int64, String) {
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
        case _ => None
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
        if (WitScalar(name).isNone()) {
            throw WasmP3Error("WIT type '" + name + "' needs wasm-tools with WASI 0.3 support")
        }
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
        for ((_, name) in item.params) { params += WitScalar(name).getOrThrow()[1] }
        let results = if (item.result.isEmpty()) { "" } else { WitScalar(item.result).getOrThrow()[1] }
        let signature = core.ExportSignature(item.name) ??
            throw WasmP3Error("missing core export '" + item.name + "' required by the WIT world")
        if (signature != params + ">" + results) {
            throw WasmP3Error("core export '" + item.name + "' does not match its WIT signature")
        }
    }
}

// Component index spaces. The first four match the binary core sort codes.
let P3_CORE_FUNC: Int64 = 0
let P3_CORE_TABLE: Int64 = 1
let P3_CORE_MEMORY: Int64 = 2
let P3_CORE_TYPE: Int64 = 4
let P3_CORE_MODULE: Int64 = 5
let P3_CORE_INSTANCE: Int64 = 6
// Component sorts 1 to 5 follow in order.
let P3_FUNC: Int64 = 7
let P3_VALUE: Int64 = 8
let P3_TYPE: Int64 = 9
let P3_COMPONENT: Int64 = 10
let P3_INSTANCE: Int64 = 11

class P3ComponentEncoder {
    private let out = WasmWriter().Bytes(COMPONENT_HEADER)
    private let counts = Array<Int64>(12, repeat: 0)
    private var core = CoreSurface()
    private var mainInstance = -1
    private var trampolineModule = -1
    private var trampolineInstance = -1
    private var memory = -1
    private var taskReturn = -1
    private var clock = -1
    private var stream = -1
    private var future = -1
    private var hasRun = false
    private let exportNames = HashSet<String>()

    private func Added(space: Int64, count!: Int64 = 1): Int64 {
        let first = counts[space]
        counts[space] = first + count
        return first
    }

    private func LoadIndex(items: WasmReader, space: Int64): Int64 {
        let index = items.Unsigned()
        if (index >= counts[space]) { throw WasmP3Error("index out of bounds in component") }
        return index
    }

    // Copies the WASI 0.2 component while tracking the size of every index space.
    func LoadBase(base: Array<UInt8>): Unit {
        let reader = ReadWasmHeader(base, COMPONENT_HEADER, "WebAssembly component")
        while (!reader.AtEnd()) {
            let id = reader.Byte()
            var body = reader.Take(reader.Unsigned())
            let items = WasmReader(body)
            match (id) {
                case 0 => ()
                case 1 => body = LoadModule(body)
                case 2 => for (_ in 0..items.Unsigned()) { LoadCoreInstance(items) }
                case 3 => Added(P3_CORE_TYPE, count: items.Unsigned())
                case 4 => Added(P3_COMPONENT)
                case 5 => Added(P3_INSTANCE, count: items.Unsigned())
                case 6 => for (_ in 0..items.Unsigned()) { LoadAlias(items) }
                case 7 => Added(P3_TYPE, count: items.Unsigned())
                case 8 => for (_ in 0..items.Unsigned()) { LoadCanon(items) }
                case 10 => for (_ in 0..items.Unsigned()) {
                    LoadExternName(items)
                    LoadExternDesc(items, define: true)
                }
                case 11 => for (_ in 0..items.Unsigned()) { LoadExport(items) }
                case _ => throw WasmP3Error("unsupported component section " + id.toString())
            }
            // The other sections hold types, instances or nested binaries, whose items are not decoded here.
            let decoded = id == 2 || id == 6 || id == 8 || id == 10 || id == 11
            if (decoded && !items.AtEnd()) {
                throw WasmP3Error("trailing bytes in component section " + id.toString())
            }
            out.Byte(id).Unsigned(body.size).Bytes(body)
        }
        if (mainInstance < 0) { throw WasmP3Error("the component does not instantiate its core module") }
    }

    private func LoadModule(body: Array<UInt8>): Array<UInt8> {
        let index = Added(P3_CORE_MODULE)
        let surface = CoreSurface.Parse(body)
        // wasm-tools encodes the main module first, followed by its adapters and shims.
        if (index == 0) {
            core = surface
            return body
        }
        for ((name, _) in surface.exports) {
            var known = false
            for ((candidate, _, _) in P3_ASYNC_FUNCS where candidate == name) { known = true }
            if (!known) { return body }
        }
        if (surface.exports.isEmpty()) { return body }
        trampolineModule = index
        return P3AsyncModule(placeholder: false)
    }

    private func LoadCoreInstance(items: WasmReader): Unit {
        let index = Added(P3_CORE_INSTANCE)
        let inlined = items.Byte() != 0
        if (!inlined) {
            let from = LoadIndex(items, P3_CORE_MODULE)
            if (from == 0) { mainInstance = index }
            if (from == trampolineModule) { trampolineInstance = index }
        }
        for (_ in 0..items.Unsigned()) {
            items.Name()
            items.Byte()
            items.Unsigned()
        }
    }

    private func LoadSort(items: WasmReader): Int64 {
        let sort = items.Byte()
        if (sort != 0) {
            if (sort > 5) { throw WasmP3Error("unsupported sort in component") }
            return P3_FUNC + sort - 1
        }
        return match (items.Byte()) {
            case 0 => P3_CORE_FUNC
            case 1 => P3_CORE_TABLE
            case 2 => P3_CORE_MEMORY
            case 3 => 3
            case 0x10 => P3_CORE_TYPE
            case 0x11 => P3_CORE_MODULE
            case 0x12 => P3_CORE_INSTANCE
            case _ => throw WasmP3Error("unsupported core sort in component")
        }
    }

    private func LoadAlias(items: WasmReader): Unit {
        Added(LoadSort(items))
        let outer = items.Byte() == 2
        items.Unsigned()
        if (outer) { items.Unsigned() } else { items.Name() }
    }

    private func LoadOptions(items: WasmReader): Unit {
        for (_ in 0..items.Unsigned()) {
            match (items.Byte()) {
                case 0 | 1 | 2 | 6 => ()
                case 3 | 4 | 5 | 7 => items.Unsigned()
                case _ => throw WasmP3Error("unsupported canonical option in component")
            }
        }
    }

    private func LoadCanon(items: WasmReader): Unit {
        let code = items.Byte()
        if (code == 0) {
            items.Take(1)
            LoadIndex(items, P3_CORE_FUNC)
            LoadOptions(items)
            LoadIndex(items, P3_TYPE)
            Added(P3_FUNC)
            return
        }
        match (code) {
            case 1 =>
                items.Take(1)
                items.Unsigned()
                LoadOptions(items)
            case 2 | 3 | 4 | 0x0e | 0x13 | 0x14 | 0x15 | 0x1a | 0x1b => items.Unsigned()
            case 5 | 0x0d | 0x1e | 0x1f | 0x22 | 0x23 | 0x24 | 0x25 => ()
            case 6 | 0x0c => items.Take(1)
            case 9 =>
                items.Take(1)
                items.Unsigned()
                LoadOptions(items)
            case 0x0a | 0x0b | 0x11 | 0x12 | 0x18 | 0x19 | 0x20 | 0x21 =>
                items.Unsigned()
                items.Unsigned()
            case 0x0f | 0x10 | 0x16 | 0x17 =>
                items.Unsigned()
                LoadOptions(items)
            case 0x1c | 0x1d => LoadOptions(items)
            case _ => throw WasmP3Error("unsupported canonical built-in " + code.toString() + " in component")
        }
        Added(P3_CORE_FUNC)
    }

    private func LoadExternName(items: WasmReader): String {
        if (items.Byte() > 1) { throw WasmP3Error("unsupported component name") }
        return items.Name()
    }

    private func LoadExternDesc(items: WasmReader, define!: Bool): Unit {
        let space = LoadSort(items)
        if (space == P3_VALUE) { throw WasmP3Error("unsupported value in component") }
        // A type bound is either an equality with an index or a fresh resource.
        if (space != P3_TYPE || items.Byte() == 0) { items.Unsigned() }
        if (define) { Added(space) }
    }

    private func LoadExport(items: WasmReader): Unit {
        let name = LoadExternName(items)
        if (name == "wasi:cli/run" || name.startsWith("wasi:cli/run@")) { hasRun = true }
        if (exportNames.contains(name)) { throw WasmP3Error("duplicate component export '" + name + "'") }
        exportNames.add(name)
        let space = LoadSort(items)
        LoadIndex(items, space)
        if (items.Byte() != 0) { LoadExternDesc(items, define: false) }
        Added(space)
    }

    private func One(section: Int64, item: WasmWriter): Unit {
        out.Section(section, WasmWriter().Unsigned(1).Bytes(item.ToArray()))
    }

    private func AliasCore(instance: Int64, name: String, space: Int64): Int64 {
        One(6, WasmWriter().Byte(0).Byte(space).Byte(1).Unsigned(instance).Name(name))
        return Added(space)
    }

    private func Canon(item: WasmWriter): Int64 {
        One(8, item)
        return Added(P3_CORE_FUNC)
    }

    private func DefineType(item: WasmWriter): Int64 {
        One(7, item)
        return Added(P3_TYPE)
    }

    private func ClockFunction(name: String): Int64 {
        if (clock < 0) {
            // now: func() -> u64; wait-for: async func(how-long: u64)
            let instance = WasmWriter().Bytes([0x42, 4, 1, 0x40, 0, 0, 0x77]).Byte(4).ExternName("now").Bytes([1, 0])
                .Bytes([1, 0x43, 1]).Name("how-long").Bytes([0x77, 1, 0]).Byte(4).ExternName("wait-for").Bytes([1, 1])
            let instanceType = DefineType(instance)
            One(10, WasmWriter().ExternName(P3_CLOCK_INTERFACE).Byte(5).Unsigned(instanceType))
            clock = Added(P3_INSTANCE)
        }
        One(6, WasmWriter().Byte(1).Byte(0).Unsigned(clock).Name(name))
        return Added(P3_FUNC)
    }

    private func ResultType(): Int64 { return DefineType(WasmWriter().Bytes([0x6a, 0, 0])) }

    private func TaskReturn(): Int64 {
        if (taskReturn < 0) {
            taskReturn = Canon(WriteSleb33(WasmWriter().Bytes([9, 0]), ResultType()).Unsigned(0))
        }
        return taskReturn
    }

    // Stream and future copies are async and read or write core memory.
    private func Copy(code: Int64, element: Int64): Int64 {
        return Canon(WasmWriter().Byte(code).Unsigned(element).Bytes([2, 6, 3]).Unsigned(memory))
    }

    // Synchronous, so the runtime may release the buffer as soon as the call returns.
    private func Cancel(code: Int64, element: Int64): Int64 {
        return Canon(WasmWriter().Byte(code).Unsigned(element).Byte(0))
    }

    private func AsyncBuiltin(slot: Int64): Int64 {
        let name = P3_ASYNC_FUNCS[slot][0]
        if (name.startsWith("stream-") && stream < 0) { stream = DefineType(WasmWriter().Bytes([0x66, 1, 0x7d])) }
        if (name.startsWith("future-") && future < 0) { future = DefineType(WasmWriter().Bytes([0x65, 1, 0x79])) }
        return match (name) {
            case "waitable-set-new" => Canon(WasmWriter().Byte(0x1f))
            case "waitable-set-wait" => Canon(WasmWriter().Bytes([0x20, 0]).Unsigned(memory))
            case "waitable-set-poll" => Canon(WasmWriter().Bytes([0x21, 0]).Unsigned(memory))
            case "waitable-set-drop" => Canon(WasmWriter().Byte(0x22))
            case "waitable-join" => Canon(WasmWriter().Byte(0x23))
            case "subtask-drop" => Canon(WasmWriter().Byte(0x0d))
            case "subtask-cancel" => Canon(WasmWriter().Bytes([6, 0]))
            case "task-return-run" => TaskReturn()
            case "monotonic-now" => Canon(WasmWriter().Bytes([1, 0]).Unsigned(ClockFunction("now")).Unsigned(0))
            case "monotonic-wait-for" =>
                Canon(WasmWriter().Bytes([1, 0]).Unsigned(ClockFunction("wait-for")).Bytes([1, 6]))
            case "stream-u8-new" => Canon(WasmWriter().Byte(0x0e).Unsigned(stream))
            case "stream-u8-read" => Copy(0x0f, stream)
            case "stream-u8-write" => Copy(0x10, stream)
            case "stream-u8-drop-readable" => Canon(WasmWriter().Byte(0x13).Unsigned(stream))
            case "stream-u8-drop-writable" => Canon(WasmWriter().Byte(0x14).Unsigned(stream))
            case "stream-u8-cancel-read" => Cancel(0x11, stream)
            case "stream-u8-cancel-write" => Cancel(0x12, stream)
            case "future-u32-new" => Canon(WasmWriter().Byte(0x15).Unsigned(future))
            case "future-u32-read" => Copy(0x16, future)
            case "future-u32-write" => Copy(0x17, future)
            case "future-u32-drop-readable" => Canon(WasmWriter().Byte(0x1a).Unsigned(future))
            case "future-u32-drop-writable" => Canon(WasmWriter().Byte(0x1b).Unsigned(future))
            case "future-u32-cancel-read" => Cancel(0x18, future)
            case "future-u32-cancel-write" => Cancel(0x19, future)
            case _ => throw WasmP3Error("unknown import " + name)
        }
    }

    // Instantiates a generated module whose only import namespace is "".
    private func Instantiate(module: Array<UInt8>, arguments: ArrayList<(String, Int64, Int64)>): Int64 {
        out.Byte(1).Unsigned(module.size).Bytes(module)
        let moduleIndex = Added(P3_CORE_MODULE)
        let inlined = WasmWriter().Byte(1).Unsigned(arguments.size)
        for ((name, space, index) in arguments) { inlined.Name(name).Byte(space).Unsigned(index) }
        One(2, inlined)
        let instance = Added(P3_CORE_INSTANCE)
        One(2, WasmWriter().Byte(0).Unsigned(moduleIndex).Unsigned(1).Name("").Byte(0x12).Unsigned(instance))
        return Added(P3_CORE_INSTANCE)
    }

    func WireAsyncImports(): Unit {
        let slots = core.AsyncImports()
        if (slots.isEmpty()) { return }
        if (trampolineInstance < 0) { throw WasmP3Error("the component has no adapter for " + P3_ASYNC_MODULE) }
        memory = AliasCore(mainInstance, "memory", P3_CORE_MEMORY)
        let arguments = ArrayList<(String, Int64, Int64)>()
        arguments.add((P3_TABLE, P3_CORE_TABLE, AliasCore(trampolineInstance, P3_TABLE, P3_CORE_TABLE)))
        for (slot in slots) { arguments.add((P3_ASYNC_FUNCS[slot][0], P3_CORE_FUNC, AsyncBuiltin(slot))) }
        Instantiate(P3FixupModule(slots), arguments)
    }

    private func RequireExport(name: String, signature: String): Unit {
        let found = core.ExportSignature(name) ?? throw WasmP3Error("missing core export '" + name + "'")
        if (found != signature) { throw WasmP3Error("core export '" + name + "' has an incompatible signature") }
    }

    func ExportRun(): Unit {
        // An explicit adapter may already provide the command entry point.
        if (hasRun) { return }
        var instance = mainInstance
        if (core.exports.contains("cjw_wasip3_run")) {
            RequireExport("cjw_wasip3_run", ">i")
            RequireExport("cjw_wasip3_callback", "iii>i")
        } else {
            RequireExport("_start", ">")
            let arguments = ArrayList<(String, Int64, Int64)>()
            arguments.add(("_start", P3_CORE_FUNC, AliasCore(mainInstance, "_start", P3_CORE_FUNC)))
            arguments.add(("task-return-run", P3_CORE_FUNC, TaskReturn()))
            instance = Instantiate(P3StartModule(), arguments)
        }
        let run = AliasCore(instance, "cjw_wasip3_run", P3_CORE_FUNC)
        let callback = AliasCore(instance, "cjw_wasip3_callback", P3_CORE_FUNC)
        let runType = DefineType(WriteSleb33(WasmWriter().Bytes([0x43, 0, 0]), ResultType()))
        One(8, WasmWriter().Bytes([0, 0]).Unsigned(run).Bytes([2, 6, 7]).Unsigned(callback).Unsigned(runType))
        One(5, WasmWriter().Byte(1).Unsigned(1).ExternName("run").Byte(1).Unsigned(Added(P3_FUNC)))
        One(11, WasmWriter().ExternName(P3_RUN_INTERFACE).Byte(5).Unsigned(Added(P3_INSTANCE)).Byte(0))
        Added(P3_INSTANCE)
    }

    // A plain core export may implement an async function too. It then completes without suspending.
    func ExportFunctions(exports: ArrayList<WitExport>): Unit {
        CheckP3Exports(core, exports)
        for (item in exports) {
            let function = AliasCore(mainInstance, item.name, P3_CORE_FUNC)
            let functionType = WasmWriter().Byte(if (item.isAsync) { 0x43 } else { 0x40 }).Unsigned(item.params.size)
            for ((label, name) in item.params) { functionType.Name(label).Byte(WitScalar(name).getOrThrow()[0]) }
            if (item.result.isEmpty()) { functionType.Bytes([1, 0]) }
            else { functionType.Byte(0).Byte(WitScalar(item.result).getOrThrow()[0]) }
            let typeIndex = DefineType(functionType)
            One(8, WasmWriter().Bytes([0, 0]).Unsigned(function).Unsigned(0).Unsigned(typeIndex))
            One(11, WasmWriter().ExternName(item.name).Byte(1).Unsigned(Added(P3_FUNC)).Byte(0))
            Added(P3_FUNC)
        }
    }

    func HasRun(): Bool { return hasRun }
    func HasExport(name: String): Bool { return exportNames.contains(name) }
    func Finish(): Array<UInt8> { return out.ToArray() }
}

/**
 * Turns a WASI 0.2 component encoded with the placeholder adapter into a WASI 0.3 component.
 * customAdapter marks an explicit --wasm-adapter, which must supply wasi:cli/run itself.
 */
func EncodeP3Component(base: Array<UInt8>, command: Bool, exports: ArrayList<WitExport>,
    customAdapter!: Bool = false): Array<UInt8> {
    let encoder = P3ComponentEncoder()
    encoder.LoadBase(base)
    if (command && customAdapter && !encoder.HasRun()) {
        throw WasmP3Error("wasm32-wasip3 executable must export wasi:cli/run (check --wasm-adapter)")
    }
    encoder.WireAsyncImports()
    if (command) { encoder.ExportRun() }
    encoder.ExportFunctions(exports)
    return encoder.Finish()
}

// Every section, including those of nested binaries, must be known and end inside its parent.
private func CheckP3Sections(data: Array<UInt8>): Unit {
    let reader = ReadWasmHeader(data, COMPONENT_HEADER, "WebAssembly component")
    while (!reader.AtEnd()) {
        let id = reader.Byte()
        let body = reader.Take(reader.Unsigned())
        if (id == 1) { CoreSurface.Parse(body) }
        if (id == 4) { CheckP3Sections(body) }
        if (id > 11) { throw WasmP3Error("unsupported component section " + id.toString()) }
    }
}

/**
 * Checks the structure of a finished component. customRun accepts any version of wasi:cli/run, since an explicit
 * adapter or WIT world may bring its own.
 */
func ValidateWasiP3Component(data: Array<UInt8>, command!: Bool = true, customRun!: Bool = false): Unit {
    CheckP3Sections(data)
    let component = P3ComponentEncoder()
    component.LoadBase(data)
    let run = component.HasExport(P3_RUN_INTERFACE) || (customRun && component.HasRun())
    if (command && !run) { throw WasmP3Error("the WASI component does not export " + P3_RUN_INTERFACE) }
}

// Tries a component with an async function type and waitable-set.new instead of guessing from the version.
// Only exit code 1 with an unsupported-async parse/feature diagnostic is treated as confirmed lack of WASI 0.3
// support; launch, I/O, signal or other exit-1 operational failures propagate and fail closed.
func IsUnsupportedP3ProbeDiagnostic(stderr: String): Bool {
    let msg = stderr.trimAscii()
    return msg.startsWith("error: invalid leading byte (0x43) for component defined type") ||
        msg.startsWith("error: component model async") ||
        msg.startsWith("error: unknown canonical option") ||
        msg.startsWith("error: invalid canonical function")
}

func SupportsP3Async(wasmTools: String, probe: String, env: HashMap<String, String>): Bool {
    let component = WasmWriter().Bytes(COMPONENT_HEADER).Section(7, WasmWriter().Bytes([1, 0x43, 0, 1, 0]))
        .Section(8, WasmWriter().Bytes([1, 0x1f])).ToArray()
    File.writeTo(probe, component)
    let (rc, _, errBytes) = executeWithOutput(wasmTools, ["validate", "--features", "all", probe], environment: env)
    if (rc == 0) { return true }
    let errText = String.fromUtf8(errBytes)
    if (rc == 1 && IsUnsupportedP3ProbeDiagnostic(errText)) { return false }
    let detail = errText.trimAscii()
    let suffix = if (detail.isEmpty()) { "" } else { ": " + detail }
    throw WasmP3Error("wasm-tools capability probe failed with exit code " + rc.toString() + suffix)
}

// Runs wasm-tools on the finished component if it supports WASI 0.3. The bundled 1.217 does not.
func ValidateWithWasmTools(wasmTools: String, data: Array<UInt8>, file: String, env: HashMap<String, String>): Bool {
    if (!SupportsP3Async(wasmTools, file, env)) { return true }
    File.writeTo(file, data)
    return execute(wasmTools, ["validate", "--features", "all", file], environment: env) == 0
}

// Encodes, validates and only then replaces output. Any failure leaves an existing output untouched.
func PublishP3Component(base: Array<UInt8>, output: String, command: Bool, exports: ArrayList<WitExport>,
    customAdapter!: Bool = false, customRun!: Bool = false,
    validate!: (Array<UInt8>) -> Bool = { _: Array<UInt8> => true }): Bool {
    try {
        let component = EncodeP3Component(base, command, exports, customAdapter: customAdapter)
        ValidateWasiP3Component(component, command: command, customRun: customAdapter || customRun)
        if (!validate(component)) {
            eprintln("error: wasm-tools rejected WASI component " + output)
            return false
        }
        if (AtomicWriteBytes(output, component)) { return true }
        eprintln("error: cannot publish WASI component " + output)
    } catch (e: Exception) {
        eprintln("error: " + e.message)
    }
    return false
}
