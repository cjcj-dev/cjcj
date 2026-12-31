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
let P3_SOCKETS_MODULE: String = "cjcj:wasip3/sockets"
let P3_RUN_INTERFACE: String = "wasi:cli/run@0.3.0"
let P3_CLOCK_INTERFACE: String = "wasi:clocks/monotonic-clock@0.3.0"
let P3_SOCKETS_TYPES_INTERFACE: String = "wasi:sockets/types@0.3.0"
let P3_SOCKETS_LOOKUP_INTERFACE: String = "wasi:sockets/ip-name-lookup@0.3.0"
let P3_HTTP_TYPES_INTERFACE: String = "wasi:http/types@0.3.0"
let P3_HTTP_CLIENT_INTERFACE: String = "wasi:http/client@0.3.0"
let P3_TABLE: String = "cjcj-table"
let P3_SOCKETS_TABLE: String = "cjcj-sockets-table"
let P3_HTTP_TABLE: String = "cjw_wasip3_http_table"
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

// Core signatures of cjcj:wasip3/sockets imports (std.net over wasi:sockets/{types,ip-name-lookup}@0.3.0).
let P3_SOCKETS_FUNCS: Array<(String, String, String)> = [
    ("tcp-create", "ii", ""),
    ("tcp-bind", "iiiiiiiiiiiiii", ""),
    ("tcp-connect", "ii", "i"),
    ("tcp-listen", "ii", ""),
    ("tcp-send", "ii", "i"),
    ("tcp-receive", "ii", ""),
    ("tcp-get-local-address", "ii", ""),
    ("tcp-get-remote-address", "ii", ""),
    ("tcp-set-listen-backlog-size", "ili", ""),
    ("tcp-get-keep-alive-enabled", "ii", ""),
    ("tcp-set-keep-alive-enabled", "iii", ""),
    ("tcp-get-keep-alive-idle-time", "ii", ""),
    ("tcp-set-keep-alive-idle-time", "ili", ""),
    ("tcp-get-keep-alive-interval", "ii", ""),
    ("tcp-set-keep-alive-interval", "ili", ""),
    ("tcp-get-keep-alive-count", "ii", ""),
    ("tcp-set-keep-alive-count", "iii", ""),
    ("tcp-get-hop-limit", "ii", ""),
    ("tcp-set-hop-limit", "iii", ""),
    ("tcp-get-receive-buffer-size", "ii", ""),
    ("tcp-set-receive-buffer-size", "ili", ""),
    ("tcp-get-send-buffer-size", "ii", ""),
    ("tcp-set-send-buffer-size", "ili", ""),
    ("tcp-drop", "i", ""),
    ("udp-create", "ii", ""),
    ("udp-bind", "iiiiiiiiiiiiii", ""),
    ("udp-connect", "iiiiiiiiiiiiii", ""),
    ("udp-disconnect", "ii", ""),
    ("udp-send", "ii", "i"),
    ("udp-receive", "ii", "i"),
    ("udp-get-local-address", "ii", ""),
    ("udp-get-remote-address", "ii", ""),
    ("udp-get-unicast-hop-limit", "ii", ""),
    ("udp-set-unicast-hop-limit", "iii", ""),
    ("udp-get-receive-buffer-size", "ii", ""),
    ("udp-set-receive-buffer-size", "ili", ""),
    ("udp-get-send-buffer-size", "ii", ""),
    ("udp-set-send-buffer-size", "ili", ""),
    ("udp-drop", "i", ""),
    ("resolve-addresses", "iii", "i"),
    ("stream-tcp-read", "iii", "i"),
    ("stream-tcp-cancel-read", "i", "i"),
    ("stream-tcp-drop-readable", "i", ""),
    ("future-result-read", "ii", "i"),
    ("future-result-cancel-read", "i", "i"),
    ("future-result-drop-readable", "i", "")
]

// Core signatures of slots 0..32 in cjw_wasip3_http_table (stdx.net.http over wasi:http/{types,client}@0.3.0).
let P3_HTTP_SLOT_SIGNATURES: Array<(String, String)> = [
    ("i", ""),        // 0:  [resource-drop]fields
    ("i", ""),        // 1:  [resource-drop]request
    ("i", ""),        // 2:  [resource-drop]request-options
    ("i", ""),        // 3:  [resource-drop]response
    ("iii", ""),      // 4:  [static]fields.from-list
    ("ii", ""),       // 5:  [method]fields.copy-all
    ("iiiiiii", ""),  // 6:  [static]request.new
    ("iiii", "i"),    // 7:  [method]request.set-method
    ("iiii", "i"),    // 8:  [method]request.set-path-with-query
    ("iiiii", "i"),   // 9:  [method]request.set-scheme
    ("iiii", "i"),    // 10: [method]request.set-authority
    ("", "i"),        // 11: [constructor]request-options
    ("iili", ""),     // 12: [method]request-options.set-connect-timeout
    ("iili", ""),     // 13: [method]request-options.set-first-byte-timeout
    ("iili", ""),     // 14: [method]request-options.set-between-bytes-timeout
    ("i", "i"),       // 15: [method]response.get-status-code
    ("i", "i"),       // 16: [method]response.get-headers
    ("iii", ""),      // 17: [static]response.consume-body
    ("ii", "i"),      // 18: wasi:http/client@0.3.0#send (async)
    ("", "l"),        // 19: future<trailers>.new
    ("ii", "i"),      // 20: future<trailers>.read (async)
    ("ii", "i"),      // 21: future<trailers>.write (async)
    ("i", "i"),       // 22: future<trailers>.cancel-read
    ("i", "i"),       // 23: future<trailers>.cancel-write
    ("i", ""),        // 24: future<trailers>.drop-readable
    ("i", ""),        // 25: future<trailers>.drop-writable
    ("", "l"),        // 26: future<io-result>.new
    ("ii", "i"),      // 27: future<io-result>.read (async)
    ("ii", "i"),      // 28: future<io-result>.write (async)
    ("i", "i"),       // 29: future<io-result>.cancel-read
    ("i", "i"),       // 30: future<io-result>.cancel-write
    ("i", ""),        // 31: future<io-result>.drop-readable
    ("i", "")         // 32: future<io-result>.drop-writable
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

    // Heap types use signed LEB128 s33, unlike the unsigned indices used by
    // most of the core-module sections parsed here.
    func SignedS33(): Int64 {
        var result: Int64 = 0
        var shift: Int64 = 0
        var last: Int64 = 0
        var done = false
        for (_ in 0..5) {
            last = Byte()
            result |= (last & 0x7f) << shift
            shift += 7
            if (last < 0x80) {
                done = true
                break
            }
        }
        if (!done) { throw WasmP3Error("invalid signed s33 integer") }
        if ((last & 0x40) != 0) { result |= (-1) << shift }
        if (result < -4294967296 || result > 4294967295) {
            throw WasmP3Error("signed s33 integer is out of range")
        }
        return result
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
        case 0x7b => "v"
        // Shorthand reference types are nullable abstract heap types.
        case _ where code >= 0x69 && code <= 0x74 => "refnull:" + (code - 0x80).toString()
        case _ => "?"
    }
}

func CoreValueCode(name: Rune): Int64 {
    return match (name) {
        case r'i' => 0x7f
        case r'l' => 0x7e
        case r'f' => 0x7d
        case r'd' => 0x7c
        case _ => throw WasmP3Error("unsupported core value signature code '" + name.toString() + "'")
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
            let form = body.Byte()
            if (form == 0x4e) { // rec: each member occupies its own type index
                for (_ in 0..body.Unsigned()) {
                    if (!ReadSubtype(body, body.Byte())) { return }
                }
            } else if (!ReadSubtype(body, form)) { return }
        }
        if (!body.AtEnd()) { throw WasmP3Error("trailing bytes in core type section") }
    }

    // Skip non-function types without shifting later function indices. For
    // unknown forms the size is unknown too, so leave remaining signatures
    // unresolved. Only consumers of a required signature reject "?".
    private func ReadSubtype(body: WasmReader, first: Int64): Bool {
        var form = first
        if (form == 0x4f || form == 0x50) { // final / non-final subtype
            for (_ in 0..body.Unsigned()) { body.Unsigned() }
            form = body.Byte()
        }
        if (form == 0x65) { form = body.Byte() } // shared composite type
        if (form == 0x60) {
            let params = ReadValueTypes(body)
            types.add(params + ">" + ReadValueTypes(body))
            return true
        }
        types.add("?")
        match (form) {
            case 0x5f => for (_ in 0..body.Unsigned()) { SkipField(body) } // struct
            case 0x5e => SkipField(body) // array
            case 0x5d => body.Unsigned() // continuation
            case _ => return false
        }
        return true
    }

    private func SkipField(body: WasmReader): Unit {
        let _ = ReadValueType(body) // includes single-byte packed i8/i16 storage
        body.Byte() // mutability
    }

    private func ReadValueTypes(body: WasmReader): String {
        var result = ""
        for (_ in 0..body.Unsigned()) { result += ReadValueType(body) }
        return result
    }

    private func ReadValueType(body: WasmReader): String {
        let code = body.Byte()
        // ref and ref null carry a signed s33 heap type, which may be either
        // an abstract heap type or a type-section index.
        if (code == 0x63 || code == 0x64) {
            let heap = body.SignedS33()
            if (heap < 0 && (heap < -23 || heap > -12)) { return "?" }
            return (if (code == 0x63) { "refnull:" } else { "ref:" }) + heap.toString()
        }
        return CoreValueType(code)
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
                    let _ = ReadValueType(body)
                    ReadLimits(body)
                case 2 => ReadLimits(body)
                case 3 =>
                    let _ = ReadValueType(body)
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

    private func ModuleImports(moduleName: String, table: Array<(String, String, String)>): ArrayList<Int64> {
        let result = ArrayList<Int64>()
        for ((from, name, signature) in imports where from == moduleName) {
            var slot = -1
            for (i in 0..table.size where table[i][0] == name) { slot = i }
            if (slot < 0) { throw WasmP3Error("unknown import " + from + "." + name) }
            if (signature != table[slot][1] + ">" + table[slot][2]) {
                throw WasmP3Error("import " + from + "." + name + " has an incompatible signature")
            }
            if (!result.contains(slot)) { result.add(slot) }
        }
        return result
    }

    func AsyncImports(): ArrayList<Int64> { return ModuleImports(P3_ASYNC_MODULE, P3_ASYNC_FUNCS) }
    func SocketsImports(): ArrayList<Int64> { return ModuleImports(P3_SOCKETS_MODULE, P3_SOCKETS_FUNCS) }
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
 * A core module exporting every function of a cjcj:wasip3 adapter. The placeholder traps, since wasm-tools 1.217
 * rejects tables in adapters. The real one calls through an exported table filled once core memory exists.
 */
func P3TrampolineModule(funcs: Array<(String, String, String)>, tableName: String, placeholder!: Bool): Array<UInt8> {
    let count = funcs.size
    let types = WasmWriter().Unsigned(count)
    let functions = WasmWriter().Unsigned(count)
    let exports = WasmWriter().Unsigned(if (placeholder) { count } else { count + 1 })
    let code = WasmWriter().Unsigned(count)
    if (!placeholder) { exports.Name(tableName).Byte(1).Unsigned(0) }
    for (i in 0..count) {
        let (name, params, results) = funcs[i]
        types.Bytes(CoreFuncType(params, results).ToArray())
        functions.Unsigned(i)
        exports.Name(name).Byte(0).Unsigned(i)
        let body = WasmWriter().Unsigned(0)
        if (placeholder) {
            body.Byte(0x00)
        } else {
            for (local in 0..params.size) { body.Byte(0x20).Unsigned(local) }
            WriteSleb33(body.Byte(0x41), i).Byte(0x11).Unsigned(i).Unsigned(0)
        }
        code.Sized(body.Byte(0x0b))
    }
    let out = WasmWriter().Bytes(CORE_HEADER).Section(1, types).Section(3, functions)
    if (!placeholder) {
        out.Section(4, WasmWriter().Unsigned(1).Byte(0x70).Byte(1).Unsigned(count).Unsigned(count))
    }
    return out.Section(7, exports).Section(10, code).ToArray()
}

func P3AsyncModule(placeholder!: Bool): Array<UInt8> {
    return P3TrampolineModule(P3_ASYNC_FUNCS, P3_TABLE, placeholder: placeholder)
}

func P3SocketsModule(placeholder!: Bool): Array<UInt8> {
    return P3TrampolineModule(P3_SOCKETS_FUNCS, P3_SOCKETS_TABLE, placeholder: placeholder)
}

// Imports a trampoline table and the real functions, then stores them with one active segment each.
func P3TableFixupModule(funcs: Array<(String, String, String)>, tableName: String,
    slots: ArrayList<Int64>): Array<UInt8> {
    let types = WasmWriter().Unsigned(slots.size)
    let imports = WasmWriter().Unsigned(slots.size + 1)
    let elements = WasmWriter().Unsigned(slots.size)
    imports.Name("").Name(tableName).Byte(1).Byte(0x70).Byte(1).Unsigned(funcs.size).Unsigned(funcs.size)
    for (i in 0..slots.size) {
        let (name, params, results) = funcs[slots[i]]
        types.Bytes(CoreFuncType(params, results).ToArray())
        imports.Name("").Name(name).Byte(0).Unsigned(i)
        WriteSleb33(elements.Byte(0).Byte(0x41), slots[i]).Byte(0x0b).Unsigned(1).Unsigned(i)
    }
    return WasmWriter().Bytes(CORE_HEADER).Section(1, types).Section(2, imports).Section(9, elements).ToArray()
}

func P3FixupModule(slots: ArrayList<Int64>): Array<UInt8> {
    return P3TableFixupModule(P3_ASYNC_FUNCS, P3_TABLE, slots)
}

func P3SocketsFixupModule(slots: ArrayList<Int64>): Array<UInt8> {
    return P3TableFixupModule(P3_SOCKETS_FUNCS, P3_SOCKETS_TABLE, slots)
}

// Core module importing cjw_wasip3_http_table (unbounded funcref table min=33) + f0..f32 and filling slots 0..32.
func P3HttpFixupModule(): Array<UInt8> {
    let count = P3_HTTP_SLOT_SIGNATURES.size
    let types = WasmWriter().Unsigned(count)
    let imports = WasmWriter().Unsigned(count + 1)
    let elements = WasmWriter().Unsigned(count)
    imports.Name("").Name(P3_HTTP_TABLE).Byte(1).Byte(0x70).Byte(0).Unsigned(count)
    for (i in 0..count) {
        let (params, results) = P3_HTTP_SLOT_SIGNATURES[i]
        types.Bytes(CoreFuncType(params, results).ToArray())
        imports.Name("").Name("f" + i.toString()).Byte(0).Unsigned(i)
        WriteSleb33(elements.Byte(0).Byte(0x41), i).Byte(0x0b).Unsigned(1).Unsigned(i)
    }
    return WasmWriter().Bytes(CORE_HEADER).Section(1, types).Section(2, imports).Section(9, elements).ToArray()
}

// Component Model valtype: primitive s33 code or non-negative component type index.
enum P3ValType {
    | Prim(Int64)
    | Idx(Int64)
}

let P3_PRIM_BOOL = P3ValType.Prim(0x7f)
let P3_PRIM_U8 = P3ValType.Prim(0x7d)
let P3_PRIM_U16 = P3ValType.Prim(0x7b)
let P3_PRIM_U32 = P3ValType.Prim(0x79)
let P3_PRIM_U64 = P3ValType.Prim(0x77)
let P3_PRIM_STRING = P3ValType.Prim(0x73)

func WriteP3ValType(out: WasmWriter, vt: P3ValType): WasmWriter {
    return match (vt) {
        case Prim(code) => out.Byte(code)
        case Idx(index) => WriteSleb33(out, index)
    }
}

func P3Own(resIdx: Int64): WasmWriter { return WasmWriter().Byte(0x69).Unsigned(resIdx) }
func P3Borrow(resIdx: Int64): WasmWriter { return WasmWriter().Byte(0x68).Unsigned(resIdx) }
func P3Option(vt: P3ValType): WasmWriter { return WriteP3ValType(WasmWriter().Byte(0x6b), vt) }
func P3List(vt: P3ValType): WasmWriter { return WriteP3ValType(WasmWriter().Byte(0x70), vt) }
func P3Stream(vt: P3ValType): WasmWriter { return WriteP3ValType(WasmWriter().Bytes([0x66, 1]), vt) }
func P3Future(vt: P3ValType): WasmWriter { return WriteP3ValType(WasmWriter().Bytes([0x65, 1]), vt) }

func P3Tuple(vts: Array<P3ValType>): WasmWriter {
    let out = WasmWriter().Byte(0x6f).Unsigned(vts.size)
    for (vt in vts) { WriteP3ValType(out, vt) }
    return out
}

func P3Record(fields: Array<(String, P3ValType)>): WasmWriter {
    let out = WasmWriter().Byte(0x72).Unsigned(fields.size)
    for ((name, vt) in fields) { WriteP3ValType(out.Name(name), vt) }
    return out
}

func P3Enum(cases: Array<String>): WasmWriter {
    let out = WasmWriter().Byte(0x6d).Unsigned(cases.size)
    for (name in cases) { out.Name(name) }
    return out
}

func P3Variant(cases: Array<(String, ?P3ValType)>): WasmWriter {
    let out = WasmWriter().Byte(0x71).Unsigned(cases.size)
    for ((label, payload) in cases) {
        out.Name(label)
        match (payload) {
            case Some(vt) => WriteP3ValType(out.Byte(1), vt).Byte(0)
            case None => out.Bytes([0, 0])
        }
    }
    return out
}

func P3Result(ok: ?P3ValType, err: ?P3ValType): WasmWriter {
    let out = WasmWriter().Byte(0x6a)
    match (ok) {
        case Some(vt) => WriteP3ValType(out.Byte(1), vt)
        case None => out.Byte(0)
    }
    match (err) {
        case Some(vt) => WriteP3ValType(out.Byte(1), vt)
        case None => out.Byte(0)
    }
    return out
}

func P3Func(params: Array<(String, P3ValType)>, result: ?P3ValType, isAsync!: Bool = false): WasmWriter {
    let out = WasmWriter().Byte(if (isAsync) { 0x43 } else { 0x40 }).Unsigned(params.size)
    for ((label, vt) in params) { WriteP3ValType(out.Name(label), vt) }
    match (result) {
        case Some(vt) => WriteP3ValType(out.Byte(0), vt)
        case None => out.Bytes([1, 0])
    }
    return out
}

// Builds a Component Model instance type (0x42) tracking its local type index space.
class P3InstanceTypeBuilder {
    private let decls = ArrayList<Array<UInt8>>()
    private var typeCount: Int64 = 0

    private func NewType(): Int64 {
        let t = typeCount
        typeCount++
        return t
    }

    func DefType(body: WasmWriter): Int64 {
        decls.add(WasmWriter().Byte(1).Bytes(body.ToArray()).ToArray())
        return NewType()
    }

    func AliasOuterType(outerIdx: Int64): Int64 {
        decls.add(WasmWriter().Bytes([2, 3, 2]).Unsigned(1).Unsigned(outerIdx).ToArray())
        return NewType()
    }

    func ExportResource(name: String): Int64 {
        decls.add(WasmWriter().Byte(4).ExternName(name).Bytes([3, 1]).ToArray())
        return NewType()
    }

    func ExportTypeEq(name: String, targetIdx: Int64): Int64 {
        decls.add(WasmWriter().Byte(4).ExternName(name).Bytes([3, 0]).Unsigned(targetIdx).ToArray())
        return NewType()
    }

    func ExportFunc(name: String, funcTypeIdx: Int64): Unit {
        decls.add(WasmWriter().Byte(4).ExternName(name).Byte(1).Unsigned(funcTypeIdx).ToArray())
    }

    func Finish(): WasmWriter {
        let out = WasmWriter().Byte(0x42).Unsigned(decls.size)
        for (decl in decls) { out.Bytes(decl) }
        return out
    }
}

func BuildWasiSocketsTypesInstanceType(): WasmWriter {
    let b = P3InstanceTypeBuilder()
    let tcp = b.ExportResource("tcp-socket")
    let udp = b.ExportResource("udp-socket")
    let optStr = b.DefType(P3Option(P3_PRIM_STRING))
    let errV = b.DefType(P3Variant([
        ("access-denied", None), ("not-supported", None), ("invalid-argument", None), ("out-of-memory", None),
        ("timeout", None), ("invalid-state", None), ("address-not-bindable", None), ("address-in-use", None),
        ("remote-unreachable", None), ("connection-refused", None), ("connection-broken", None),
        ("connection-reset", None), ("connection-aborted", None), ("datagram-too-large", None),
        ("other", Some(P3ValType.Idx(optStr)))
    ]))
    let errT = b.ExportTypeEq("error-code", errV)
    let famV = b.DefType(P3Enum(["ipv4", "ipv6"]))
    let famT = b.ExportTypeEq("ip-address-family", famV)
    let four = b.DefType(P3Tuple([P3_PRIM_U8, P3_PRIM_U8, P3_PRIM_U8, P3_PRIM_U8]))
    let six = b.DefType(P3Tuple([P3_PRIM_U16, P3_PRIM_U16, P3_PRIM_U16, P3_PRIM_U16,
        P3_PRIM_U16, P3_PRIM_U16, P3_PRIM_U16, P3_PRIM_U16]))
    let ipV = b.DefType(P3Variant([("ipv4", Some(P3ValType.Idx(four))), ("ipv6", Some(P3ValType.Idx(six)))]))
    b.ExportTypeEq("ip-address", ipV)
    let v4V = b.DefType(P3Record([("port", P3_PRIM_U16), ("address", P3ValType.Idx(four))]))
    let v4T = b.ExportTypeEq("ipv4-socket-address", v4V)
    let v6V = b.DefType(P3Record([("port", P3_PRIM_U16), ("flow-info", P3_PRIM_U32),
        ("address", P3ValType.Idx(six)), ("scope-id", P3_PRIM_U32)]))
    let v6T = b.ExportTypeEq("ipv6-socket-address", v6V)
    let addrV = b.DefType(P3Variant([("ipv4", Some(P3ValType.Idx(v4T))), ("ipv6", Some(P3ValType.Idx(v6T)))]))
    let addrT = b.ExportTypeEq("ip-socket-address", addrV)

    let ownTcp = b.DefType(P3Own(tcp))
    let borrowTcp = b.DefType(P3Borrow(tcp))
    let ownUdp = b.DefType(P3Own(udp))
    let borrowUdp = b.DefType(P3Borrow(udp))

    let conns = b.DefType(P3Stream(P3ValType.Idx(ownTcp)))
    let bytesStream = b.DefType(P3Stream(P3_PRIM_U8))
    let resUnit = b.DefType(P3Result(None, Some(P3ValType.Idx(errT))))
    let futDone = b.DefType(P3Future(P3ValType.Idx(resUnit)))
    let resOwnTcp = b.DefType(P3Result(Some(P3ValType.Idx(ownTcp)), Some(P3ValType.Idx(errT))))
    let resConns = b.DefType(P3Result(Some(P3ValType.Idx(conns)), Some(P3ValType.Idx(errT))))
    let recvPair = b.DefType(P3Tuple([P3ValType.Idx(bytesStream), P3ValType.Idx(futDone)]))
    let resAddr = b.DefType(P3Result(Some(P3ValType.Idx(addrT)), Some(P3ValType.Idx(errT))))
    let resBool = b.DefType(P3Result(Some(P3_PRIM_BOOL), Some(P3ValType.Idx(errT))))
    let resU8 = b.DefType(P3Result(Some(P3_PRIM_U8), Some(P3ValType.Idx(errT))))
    let resU32 = b.DefType(P3Result(Some(P3_PRIM_U32), Some(P3ValType.Idx(errT))))
    let resU64 = b.DefType(P3Result(Some(P3_PRIM_U64), Some(P3ValType.Idx(errT))))
    let resOwnUdp = b.DefType(P3Result(Some(P3ValType.Idx(ownUdp)), Some(P3ValType.Idx(errT))))
    let listU8 = b.DefType(P3List(P3_PRIM_U8))
    let optAddr = b.DefType(P3Option(P3ValType.Idx(addrT)))
    let udpPacket = b.DefType(P3Tuple([P3ValType.Idx(listU8), P3ValType.Idx(addrT)]))
    let resUdpRecv = b.DefType(P3Result(Some(P3ValType.Idx(udpPacket)), Some(P3ValType.Idx(errT))))

    b.ExportFunc("[static]tcp-socket.create",
        b.DefType(P3Func([("address-family", P3ValType.Idx(famT))], Some(P3ValType.Idx(resOwnTcp)))))
    b.ExportFunc("[method]tcp-socket.bind",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("local-address", P3ValType.Idx(addrT))],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.connect",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("remote-address", P3ValType.Idx(addrT))],
            Some(P3ValType.Idx(resUnit)), isAsync: true)))
    b.ExportFunc("[method]tcp-socket.listen",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resConns)))))
    b.ExportFunc("[method]tcp-socket.send",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("data", P3ValType.Idx(bytesStream))],
            Some(P3ValType.Idx(futDone)))))
    b.ExportFunc("[method]tcp-socket.receive",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(recvPair)))))
    b.ExportFunc("[method]tcp-socket.get-local-address",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resAddr)))))
    b.ExportFunc("[method]tcp-socket.get-remote-address",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resAddr)))))
    b.ExportFunc("[method]tcp-socket.set-listen-backlog-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-keep-alive-enabled",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resBool)))))
    b.ExportFunc("[method]tcp-socket.set-keep-alive-enabled",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_BOOL)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-keep-alive-idle-time",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]tcp-socket.set-keep-alive-idle-time",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-keep-alive-interval",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]tcp-socket.set-keep-alive-interval",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-keep-alive-count",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU32)))))
    b.ExportFunc("[method]tcp-socket.set-keep-alive-count",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U32)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-hop-limit",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU8)))))
    b.ExportFunc("[method]tcp-socket.set-hop-limit",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U8)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-receive-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]tcp-socket.set-receive-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]tcp-socket.get-send-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]tcp-socket.set-send-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowTcp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))

    b.ExportFunc("[static]udp-socket.create",
        b.DefType(P3Func([("address-family", P3ValType.Idx(famT))], Some(P3ValType.Idx(resOwnUdp)))))
    b.ExportFunc("[method]udp-socket.bind",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("local-address", P3ValType.Idx(addrT))],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.connect",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("remote-address", P3ValType.Idx(addrT))],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.disconnect",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.send",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("data", P3ValType.Idx(listU8)),
            ("remote-address", P3ValType.Idx(optAddr))], Some(P3ValType.Idx(resUnit)), isAsync: true)))
    b.ExportFunc("[method]udp-socket.receive",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resUdpRecv)), isAsync: true)))
    b.ExportFunc("[method]udp-socket.get-local-address",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resAddr)))))
    b.ExportFunc("[method]udp-socket.get-remote-address",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resAddr)))))
    b.ExportFunc("[method]udp-socket.get-unicast-hop-limit",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resU8)))))
    b.ExportFunc("[method]udp-socket.set-unicast-hop-limit",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("value", P3_PRIM_U8)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.get-receive-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]udp-socket.set-receive-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    b.ExportFunc("[method]udp-socket.get-send-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp))], Some(P3ValType.Idx(resU64)))))
    b.ExportFunc("[method]udp-socket.set-send-buffer-size",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowUdp)), ("value", P3_PRIM_U64)],
            Some(P3ValType.Idx(resUnit)))))
    return b.Finish()
}

func BuildWasiSocketsLookupInstanceType(outerIpType: Int64): WasmWriter {
    let b = P3InstanceTypeBuilder()
    let ips = b.AliasOuterType(outerIpType)
    let ipT = b.ExportTypeEq("ip-address", ips)
    let optStr = b.DefType(P3Option(P3_PRIM_STRING))
    let errV = b.DefType(P3Variant([
        ("access-denied", None), ("invalid-argument", None), ("name-unresolvable", None),
        ("temporary-resolver-failure", None), ("permanent-resolver-failure", None),
        ("other", Some(P3ValType.Idx(optStr)))
    ]))
    let errT = b.ExportTypeEq("error-code", errV)
    let listIp = b.DefType(P3List(P3ValType.Idx(ipT)))
    let resIps = b.DefType(P3Result(Some(P3ValType.Idx(listIp)), Some(P3ValType.Idx(errT))))
    b.ExportFunc("resolve-addresses",
        b.DefType(P3Func([("name", P3_PRIM_STRING)], Some(P3ValType.Idx(resIps)), isAsync: true)))
    return b.Finish()
}

func BuildWasiHttpTypesInstanceType(): WasmWriter {
    let b = P3InstanceTypeBuilder()
    let fieldsRes = b.ExportResource("fields")
    let requestRes = b.ExportResource("request")
    let roRes = b.ExportResource("request-options")
    let responseRes = b.ExportResource("response")

    let methodV = b.DefType(P3Variant([
        ("get", None), ("head", None), ("post", None), ("put", None), ("delete", None),
        ("connect", None), ("options", None), ("trace", None), ("patch", None),
        ("other", Some(P3_PRIM_STRING))
    ]))
    let methodT = b.ExportTypeEq("method", methodV)

    let schemeV = b.DefType(P3Variant([("HTTP", None), ("HTTPS", None), ("other", Some(P3_PRIM_STRING))]))
    let schemeT = b.ExportTypeEq("scheme", schemeV)

    let optStr = b.DefType(P3Option(P3_PRIM_STRING))
    let optU8 = b.DefType(P3Option(P3_PRIM_U8))
    let optU16 = b.DefType(P3Option(P3_PRIM_U16))
    let optU32 = b.DefType(P3Option(P3_PRIM_U32))
    let optU64 = b.DefType(P3Option(P3_PRIM_U64))

    let dnsV = b.DefType(P3Record([("rcode", P3ValType.Idx(optStr)), ("info-code", P3ValType.Idx(optU16))]))
    let dnsT = b.ExportTypeEq("DNS-error-payload", dnsV)

    let tlsV = b.DefType(P3Record([("alert-id", P3ValType.Idx(optU8)), ("alert-message", P3ValType.Idx(optStr))]))
    let tlsT = b.ExportTypeEq("TLS-alert-received-payload", tlsV)

    let fsV = b.DefType(P3Record([("field-name", P3ValType.Idx(optStr)), ("field-size", P3ValType.Idx(optU32))]))
    let fsT = b.ExportTypeEq("field-size-payload", fsV)
    let optFs = b.DefType(P3Option(P3ValType.Idx(fsT)))

    let errV = b.DefType(P3Variant([
        ("DNS-timeout", None),
        ("DNS-error", Some(P3ValType.Idx(dnsT))),
        ("destination-not-found", None),
        ("destination-unavailable", None),
        ("destination-IP-prohibited", None),
        ("destination-IP-unroutable", None),
        ("connection-refused", None),
        ("connection-terminated", None),
        ("connection-timeout", None),
        ("connection-read-timeout", None),
        ("connection-write-timeout", None),
        ("connection-limit-reached", None),
        ("TLS-protocol-error", None),
        ("TLS-certificate-error", None),
        ("TLS-alert-received", Some(P3ValType.Idx(tlsT))),
        ("HTTP-request-denied", None),
        ("HTTP-request-length-required", None),
        ("HTTP-request-body-size", Some(P3ValType.Idx(optU64))),
        ("HTTP-request-method-invalid", None),
        ("HTTP-request-URI-invalid", None),
        ("HTTP-request-URI-too-long", None),
        ("HTTP-request-header-section-size", Some(P3ValType.Idx(optU32))),
        ("HTTP-request-header-size", Some(P3ValType.Idx(optFs))),
        ("HTTP-request-trailer-section-size", Some(P3ValType.Idx(optU32))),
        ("HTTP-request-trailer-size", Some(P3ValType.Idx(fsT))),
        ("HTTP-response-incomplete", None),
        ("HTTP-response-header-section-size", Some(P3ValType.Idx(optU32))),
        ("HTTP-response-header-size", Some(P3ValType.Idx(fsT))),
        ("HTTP-response-body-size", Some(P3ValType.Idx(optU64))),
        ("HTTP-response-trailer-section-size", Some(P3ValType.Idx(optU32))),
        ("HTTP-response-trailer-size", Some(P3ValType.Idx(fsT))),
        ("HTTP-response-transfer-coding", Some(P3ValType.Idx(optStr))),
        ("HTTP-response-content-coding", Some(P3ValType.Idx(optStr))),
        ("HTTP-response-timeout", None),
        ("HTTP-upgrade-failed", None),
        ("HTTP-protocol-error", None),
        ("loop-detected", None),
        ("configuration-error", None),
        ("internal-error", Some(P3ValType.Idx(optStr)))
    ]))
    let errT = b.ExportTypeEq("error-code", errV)

    let hdrErrV = b.DefType(P3Variant([
        ("invalid-syntax", None), ("forbidden", None), ("immutable", None), ("size-exceeded", None),
        ("other", Some(P3ValType.Idx(optStr)))
    ]))
    let hdrErrT = b.ExportTypeEq("header-error", hdrErrV)

    let roErrV = b.DefType(P3Variant([
        ("not-supported", None), ("immutable", None), ("other", Some(P3ValType.Idx(optStr)))
    ]))
    let roErrT = b.ExportTypeEq("request-options-error", roErrV)

    let ownFields = b.DefType(P3Own(fieldsRes))
    let borrowFields = b.DefType(P3Borrow(fieldsRes))
    let ownReq = b.DefType(P3Own(requestRes))
    let borrowReq = b.DefType(P3Borrow(requestRes))
    let ownRo = b.DefType(P3Own(roRes))
    let borrowRo = b.DefType(P3Borrow(roRes))
    let ownResp = b.DefType(P3Own(responseRes))
    let borrowResp = b.DefType(P3Borrow(responseRes))

    let listU8 = b.DefType(P3List(P3_PRIM_U8))
    let fieldPair = b.DefType(P3Tuple([P3_PRIM_STRING, P3ValType.Idx(listU8)]))
    let fieldList = b.DefType(P3List(P3ValType.Idx(fieldPair)))

    let bodyStream = b.DefType(P3Stream(P3_PRIM_U8))
    let optBodyStream = b.DefType(P3Option(P3ValType.Idx(bodyStream)))
    let optOwnFields = b.DefType(P3Option(P3ValType.Idx(ownFields)))
    let trailersRes = b.DefType(P3Result(Some(P3ValType.Idx(optOwnFields)), Some(P3ValType.Idx(errT))))
    let trailersFut = b.DefType(P3Future(P3ValType.Idx(trailersRes)))
    let ioRes = b.DefType(P3Result(None, Some(P3ValType.Idx(errT))))
    let ioFut = b.DefType(P3Future(P3ValType.Idx(ioRes)))
    let optOwnRo = b.DefType(P3Option(P3ValType.Idx(ownRo)))

    let resFieldsHdrErr = b.DefType(P3Result(Some(P3ValType.Idx(ownFields)), Some(P3ValType.Idx(hdrErrT))))
    let reqNewTuple = b.DefType(P3Tuple([P3ValType.Idx(ownReq), P3ValType.Idx(ioFut)]))
    let unitRes = b.DefType(P3Result(None, None))
    let optScheme = b.DefType(P3Option(P3ValType.Idx(schemeT)))
    let roSetRes = b.DefType(P3Result(None, Some(P3ValType.Idx(roErrT))))
    let consumeTuple = b.DefType(P3Tuple([P3ValType.Idx(bodyStream), P3ValType.Idx(trailersFut)]))

    b.ExportFunc("[static]fields.from-list",
        b.DefType(P3Func([("entries", P3ValType.Idx(fieldList))], Some(P3ValType.Idx(resFieldsHdrErr)))))
    b.ExportFunc("[method]fields.copy-all",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowFields))], Some(P3ValType.Idx(fieldList)))))
    b.ExportFunc("[static]request.new",
        b.DefType(P3Func([
            ("headers", P3ValType.Idx(ownFields)),
            ("contents", P3ValType.Idx(optBodyStream)),
            ("trailers", P3ValType.Idx(trailersFut)),
            ("options", P3ValType.Idx(optOwnRo))
        ], Some(P3ValType.Idx(reqNewTuple)))))
    b.ExportFunc("[method]request.set-method",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowReq)), ("method", P3ValType.Idx(methodT))],
            Some(P3ValType.Idx(unitRes)))))
    b.ExportFunc("[method]request.set-path-with-query",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowReq)), ("path-with-query", P3ValType.Idx(optStr))],
            Some(P3ValType.Idx(unitRes)))))
    b.ExportFunc("[method]request.set-scheme",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowReq)), ("scheme", P3ValType.Idx(optScheme))],
            Some(P3ValType.Idx(unitRes)))))
    b.ExportFunc("[method]request.set-authority",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowReq)), ("authority", P3ValType.Idx(optStr))],
            Some(P3ValType.Idx(unitRes)))))
    b.ExportFunc("[constructor]request-options", b.DefType(P3Func([], Some(P3ValType.Idx(ownRo)))))
    for (methodName in [
        "[method]request-options.set-connect-timeout",
        "[method]request-options.set-first-byte-timeout",
        "[method]request-options.set-between-bytes-timeout"
    ]) {
        b.ExportFunc(methodName,
            b.DefType(P3Func([("self", P3ValType.Idx(borrowRo)), ("duration", P3ValType.Idx(optU64))],
                Some(P3ValType.Idx(roSetRes)))))
    }
    b.ExportFunc("[method]response.get-status-code",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowResp))], Some(P3_PRIM_U16))))
    b.ExportFunc("[method]response.get-headers",
        b.DefType(P3Func([("self", P3ValType.Idx(borrowResp))], Some(P3ValType.Idx(ownFields)))))
    b.ExportFunc("[static]response.consume-body",
        b.DefType(P3Func([("this", P3ValType.Idx(ownResp)), ("res", P3ValType.Idx(ioFut))],
            Some(P3ValType.Idx(consumeTuple)))))
    return b.Finish()
}

func BuildWasiHttpClientInstanceType(outerReqType: Int64, outerRespType: Int64, outerErrType: Int64): WasmWriter {
    let b = P3InstanceTypeBuilder()
    let r1 = b.AliasOuterType(outerReqType)
    let r2 = b.AliasOuterType(outerRespType)
    let e1 = b.AliasOuterType(outerErrType)
    let reqT = b.ExportTypeEq("request", r1)
    let respT = b.ExportTypeEq("response", r2)
    let errT = b.ExportTypeEq("error-code", e1)
    let ownReq = b.DefType(P3Own(reqT))
    let ownResp = b.DefType(P3Own(respT))
    let sendRes = b.DefType(P3Result(Some(P3ValType.Idx(ownResp)), Some(P3ValType.Idx(errT))))
    b.ExportFunc("send",
        b.DefType(P3Func([("request", P3ValType.Idx(ownReq))], Some(P3ValType.Idx(sendRes)), isAsync: true)))
    return b.Finish()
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
    private var socketsTrampolineModule = -1
    private var socketsTrampolineInstance = -1
    private var memory = -1
    private var realloc = -1
    private var taskReturn = -1
    private var clock = -1
    private var stream = -1
    private var future = -1
    private var socketsTypes = -1
    private var socketsLookup = -1
    private var tcpSocketType = -1
    private var udpSocketType = -1
    private var socketErrorType = -1
    private var ipAddressType = -1
    private var incomingTcpStream = -1
    private var socketDoneFuture = -1
    private let runInstances = HashSet<String>()
    private let importNames = HashSet<String>()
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
                    importNames.add(LoadExternName(items))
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

    private static func MatchesAdapterTable(surface: CoreSurface, table: Array<(String, String, String)>,
        tableName: String): Bool {
        // A foreign module may share names with an adapter. Classify the
        // entire export set before reporting any kind or signature mismatch.
        let slots = HashMap<String, Int64>()
        for (i in 0..table.size) { slots[table[i][0]] = i }
        for ((name, _) in surface.exports where name != tableName) {
            if (!slots.contains(name)) { return false }
        }
        var matched = 0
        for ((name, (kind, _)) in surface.exports) {
            if (name == tableName) {
                if (kind != 1) {
                    throw WasmP3Error("adapter export '" + name + "' is not a table")
                }
                continue
            }
            let slot = slots[name]
            if (kind != 0) {
                throw WasmP3Error("adapter export '" + name + "' is not a function")
            }
            let signature = surface.ExportSignature(name) ??
                throw WasmP3Error("adapter export '" + name + "' has no function signature")
            if (signature != table[slot][1] + ">" + table[slot][2]) {
                throw WasmP3Error("adapter export '" + name + "' has an incompatible signature")
            }
            matched++
        }
        // wasm-tools component new trims placeholders to imported functions.
        return matched > 0
    }

    private func LoadModule(body: Array<UInt8>): Array<UInt8> {
        let index = Added(P3_CORE_MODULE)
        let surface = CoreSurface.Parse(body)
        // wasm-tools encodes the main module first, followed by its adapters and shims.
        if (index == 0) {
            core = surface
            return body
        }
        if (MatchesAdapterTable(surface, P3_ASYNC_FUNCS, P3_TABLE)) {
            trampolineModule = index
            return P3AsyncModule(placeholder: false)
        }
        if (MatchesAdapterTable(surface, P3_SOCKETS_FUNCS, P3_SOCKETS_TABLE)) {
            socketsTrampolineModule = index
            return P3SocketsModule(placeholder: false)
        }
        return body
    }

    private func LoadCoreInstance(items: WasmReader): Unit {
        let index = Added(P3_CORE_INSTANCE)
        let inlined = items.Byte() != 0
        if (!inlined) {
            let from = LoadIndex(items, P3_CORE_MODULE)
            if (from == 0) { mainInstance = index }
            if (from == trampolineModule) { trampolineInstance = index }
            if (from == socketsTrampolineModule) { socketsTrampolineInstance = index }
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
        if (exportNames.contains(name)) { throw WasmP3Error("duplicate component export '" + name + "'") }
        exportNames.add(name)
        let space = LoadSort(items)
        LoadIndex(items, space)
        if (space == P3_INSTANCE && (name == "wasi:cli/run" || name.startsWith("wasi:cli/run@"))) {
            runInstances.add(name)
        }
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

    private func AliasCompExport(instance: Int64, name: String, compSort: Int64, space: Int64): Int64 {
        One(6, WasmWriter().Byte(compSort).Byte(0).Unsigned(instance).Name(name))
        return Added(space)
    }

    private func ImportInstance(name: String, typeIdx: Int64): Int64 {
        One(10, WasmWriter().ExternName(name).Byte(5).Unsigned(typeIdx))
        importNames.add(name)
        return Added(P3_INSTANCE)
    }

    private func MainMemory(): Int64 {
        if (memory < 0) {
            let (kind, _) = core.exports.get("memory") ?? throw WasmP3Error("core module does not export 'memory'")
            if (kind != 2) { throw WasmP3Error("core export 'memory' is not a memory") }
            memory = AliasCore(mainInstance, "memory", P3_CORE_MEMORY)
        }
        return memory
    }

    private func MainRealloc(): Int64 {
        if (realloc < 0) {
            let (kind, _) = core.exports.get("cabi_realloc") ??
                throw WasmP3Error("core module does not export 'cabi_realloc'")
            if (kind != 0) { throw WasmP3Error("core export 'cabi_realloc' is not a function") }
            realloc = AliasCore(mainInstance, "cabi_realloc", P3_CORE_FUNC)
        }
        return realloc
    }

    private func LowerFunc(funcIdx: Int64, isAsync!: Bool = false, mem!: ?Int64 = None,
        reallocFn!: ?Int64 = None): Int64 {
        let opts = ArrayList<Array<UInt8>>()
        if (isAsync) { opts.add([6]) }
        if (let Some(m) <- mem) { opts.add(WasmWriter().Byte(3).Unsigned(m).ToArray()) }
        if (let Some(r) <- reallocFn) { opts.add(WasmWriter().Byte(4).Unsigned(r).ToArray()) }
        let out = WasmWriter().Bytes([1, 0]).Unsigned(funcIdx).Unsigned(opts.size)
        for (opt in opts) { out.Bytes(opt) }
        return Canon(out)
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
        MainMemory()
        let arguments = ArrayList<(String, Int64, Int64)>()
        arguments.add((P3_TABLE, P3_CORE_TABLE, AliasCore(trampolineInstance, P3_TABLE, P3_CORE_TABLE)))
        for (slot in slots) { arguments.add((P3_ASYNC_FUNCS[slot][0], P3_CORE_FUNC, AsyncBuiltin(slot))) }
        Instantiate(P3FixupModule(slots), arguments)
    }

    private func EnsureSocketsTypes(): Unit {
        if (socketsTypes >= 0) { return }
        let typesInstType = DefineType(BuildWasiSocketsTypesInstanceType())
        socketsTypes = ImportInstance(P3_SOCKETS_TYPES_INTERFACE, typesInstType)
        tcpSocketType = AliasCompExport(socketsTypes, "tcp-socket", 3, P3_TYPE)
        udpSocketType = AliasCompExport(socketsTypes, "udp-socket", 3, P3_TYPE)
        socketErrorType = AliasCompExport(socketsTypes, "error-code", 3, P3_TYPE)
        ipAddressType = AliasCompExport(socketsTypes, "ip-address", 3, P3_TYPE)
    }

    private func EnsureSocketsLookup(): Unit {
        if (socketsLookup >= 0) { return }
        EnsureSocketsTypes()
        let lookupInstType = DefineType(BuildWasiSocketsLookupInstanceType(ipAddressType))
        socketsLookup = ImportInstance(P3_SOCKETS_LOOKUP_INTERFACE, lookupInstType)
    }

    private func EnsureIncomingTcpStream(): Int64 {
        if (incomingTcpStream < 0) {
            EnsureSocketsTypes()
            let ownTcp = DefineType(P3Own(tcpSocketType))
            incomingTcpStream = DefineType(P3Stream(P3ValType.Idx(ownTcp)))
        }
        return incomingTcpStream
    }

    private func EnsureSocketDoneFuture(): Int64 {
        if (socketDoneFuture < 0) {
            EnsureSocketsTypes()
            let resErr = DefineType(P3Result(None, Some(P3ValType.Idx(socketErrorType))))
            socketDoneFuture = DefineType(P3Future(P3ValType.Idx(resErr)))
        }
        return socketDoneFuture
    }

    private func SocketLower(witName: String, isAsync!: Bool = false): Int64 {
        EnsureSocketsTypes()
        let fn = AliasCompExport(socketsTypes, witName, 1, P3_FUNC)
        return LowerFunc(fn, isAsync: isAsync, mem: Some(MainMemory()), reallocFn: Some(MainRealloc()))
    }

    private func SocketsBuiltin(slot: Int64): Int64 {
        let name = P3_SOCKETS_FUNCS[slot][0]
        return match (name) {
            case "tcp-create" => SocketLower("[static]tcp-socket.create")
            case "tcp-bind" => SocketLower("[method]tcp-socket.bind")
            case "tcp-connect" => SocketLower("[method]tcp-socket.connect", isAsync: true)
            case "tcp-listen" => SocketLower("[method]tcp-socket.listen")
            case "tcp-send" => SocketLower("[method]tcp-socket.send")
            case "tcp-receive" => SocketLower("[method]tcp-socket.receive")
            case "tcp-get-local-address" => SocketLower("[method]tcp-socket.get-local-address")
            case "tcp-get-remote-address" => SocketLower("[method]tcp-socket.get-remote-address")
            case "tcp-set-listen-backlog-size" => SocketLower("[method]tcp-socket.set-listen-backlog-size")
            case "tcp-get-keep-alive-enabled" => SocketLower("[method]tcp-socket.get-keep-alive-enabled")
            case "tcp-set-keep-alive-enabled" => SocketLower("[method]tcp-socket.set-keep-alive-enabled")
            case "tcp-get-keep-alive-idle-time" => SocketLower("[method]tcp-socket.get-keep-alive-idle-time")
            case "tcp-set-keep-alive-idle-time" => SocketLower("[method]tcp-socket.set-keep-alive-idle-time")
            case "tcp-get-keep-alive-interval" => SocketLower("[method]tcp-socket.get-keep-alive-interval")
            case "tcp-set-keep-alive-interval" => SocketLower("[method]tcp-socket.set-keep-alive-interval")
            case "tcp-get-keep-alive-count" => SocketLower("[method]tcp-socket.get-keep-alive-count")
            case "tcp-set-keep-alive-count" => SocketLower("[method]tcp-socket.set-keep-alive-count")
            case "tcp-get-hop-limit" => SocketLower("[method]tcp-socket.get-hop-limit")
            case "tcp-set-hop-limit" => SocketLower("[method]tcp-socket.set-hop-limit")
            case "tcp-get-receive-buffer-size" => SocketLower("[method]tcp-socket.get-receive-buffer-size")
            case "tcp-set-receive-buffer-size" => SocketLower("[method]tcp-socket.set-receive-buffer-size")
            case "tcp-get-send-buffer-size" => SocketLower("[method]tcp-socket.get-send-buffer-size")
            case "tcp-set-send-buffer-size" => SocketLower("[method]tcp-socket.set-send-buffer-size")
            case "tcp-drop" =>
                EnsureSocketsTypes()
                Canon(WasmWriter().Byte(3).Unsigned(tcpSocketType))
            case "udp-create" => SocketLower("[static]udp-socket.create")
            case "udp-bind" => SocketLower("[method]udp-socket.bind")
            case "udp-connect" => SocketLower("[method]udp-socket.connect")
            case "udp-disconnect" => SocketLower("[method]udp-socket.disconnect")
            case "udp-send" => SocketLower("[method]udp-socket.send", isAsync: true)
            case "udp-receive" => SocketLower("[method]udp-socket.receive", isAsync: true)
            case "udp-get-local-address" => SocketLower("[method]udp-socket.get-local-address")
            case "udp-get-remote-address" => SocketLower("[method]udp-socket.get-remote-address")
            case "udp-get-unicast-hop-limit" => SocketLower("[method]udp-socket.get-unicast-hop-limit")
            case "udp-set-unicast-hop-limit" => SocketLower("[method]udp-socket.set-unicast-hop-limit")
            case "udp-get-receive-buffer-size" => SocketLower("[method]udp-socket.get-receive-buffer-size")
            case "udp-set-receive-buffer-size" => SocketLower("[method]udp-socket.set-receive-buffer-size")
            case "udp-get-send-buffer-size" => SocketLower("[method]udp-socket.get-send-buffer-size")
            case "udp-set-send-buffer-size" => SocketLower("[method]udp-socket.set-send-buffer-size")
            case "udp-drop" =>
                EnsureSocketsTypes()
                Canon(WasmWriter().Byte(3).Unsigned(udpSocketType))
            case "resolve-addresses" =>
                EnsureSocketsLookup()
                let fn = AliasCompExport(socketsLookup, "resolve-addresses", 1, P3_FUNC)
                LowerFunc(fn, isAsync: true, mem: Some(MainMemory()), reallocFn: Some(MainRealloc()))
            case "stream-tcp-read" =>
                let st = EnsureIncomingTcpStream()
                Canon(WasmWriter().Byte(0x0f).Unsigned(st).Bytes([2, 6, 3]).Unsigned(MainMemory()))
            case "stream-tcp-cancel-read" => Cancel(0x11, EnsureIncomingTcpStream())
            case "stream-tcp-drop-readable" => Canon(WasmWriter().Byte(0x13).Unsigned(EnsureIncomingTcpStream()))
            case "future-result-read" =>
                let ft = EnsureSocketDoneFuture()
                Canon(WasmWriter().Byte(0x16).Unsigned(ft).Bytes([3, 6, 3]).Unsigned(MainMemory())
                    .Byte(4).Unsigned(MainRealloc()))
            case "future-result-cancel-read" => Cancel(0x18, EnsureSocketDoneFuture())
            case "future-result-drop-readable" => Canon(WasmWriter().Byte(0x1a).Unsigned(EnsureSocketDoneFuture()))
            case _ => throw WasmP3Error("unknown socket import " + name)
        }
    }

    func WireSocketsImports(): Unit {
        let slots = core.SocketsImports()
        if (slots.isEmpty()) { return }
        if (socketsTrampolineInstance < 0) {
            throw WasmP3Error("the component has no adapter for " + P3_SOCKETS_MODULE)
        }
        let arguments = ArrayList<(String, Int64, Int64)>()
        arguments.add((P3_SOCKETS_TABLE, P3_CORE_TABLE,
            AliasCore(socketsTrampolineInstance, P3_SOCKETS_TABLE, P3_CORE_TABLE)))
        for (slot in slots) { arguments.add((P3_SOCKETS_FUNCS[slot][0], P3_CORE_FUNC, SocketsBuiltin(slot))) }
        Instantiate(P3SocketsFixupModule(slots), arguments)
    }

    func WireHttpImports(): Unit {
        let (tableKind, _) = match (core.exports.get(P3_HTTP_TABLE)) {
            case Some(entry) => entry
            case None => return
        }
        if (importNames.contains(P3_HTTP_CLIENT_INTERFACE)) { return }
        if (tableKind != 1) { throw WasmP3Error("core export '" + P3_HTTP_TABLE + "' is not a table") }

        let mem = MainMemory()
        let reallocFn = MainRealloc()
        let table = AliasCore(mainInstance, P3_HTTP_TABLE, P3_CORE_TABLE)

        let typesInstType = DefineType(BuildWasiHttpTypesInstanceType())
        let typesInst = ImportInstance(P3_HTTP_TYPES_INTERFACE, typesInstType)

        let fieldsType = AliasCompExport(typesInst, "fields", 3, P3_TYPE)
        let reqType = AliasCompExport(typesInst, "request", 3, P3_TYPE)
        let roType = AliasCompExport(typesInst, "request-options", 3, P3_TYPE)
        let respType = AliasCompExport(typesInst, "response", 3, P3_TYPE)
        let errType = AliasCompExport(typesInst, "error-code", 3, P3_TYPE)

        let fnFieldsFromList = AliasCompExport(typesInst, "[static]fields.from-list", 1, P3_FUNC)
        let fnFieldsCopyAll = AliasCompExport(typesInst, "[method]fields.copy-all", 1, P3_FUNC)
        let fnReqNew = AliasCompExport(typesInst, "[static]request.new", 1, P3_FUNC)
        let fnReqSetMethod = AliasCompExport(typesInst, "[method]request.set-method", 1, P3_FUNC)
        let fnReqSetPath = AliasCompExport(typesInst, "[method]request.set-path-with-query", 1, P3_FUNC)
        let fnReqSetScheme = AliasCompExport(typesInst, "[method]request.set-scheme", 1, P3_FUNC)
        let fnReqSetAuth = AliasCompExport(typesInst, "[method]request.set-authority", 1, P3_FUNC)
        let fnRoNew = AliasCompExport(typesInst, "[constructor]request-options", 1, P3_FUNC)
        let fnRoConnect = AliasCompExport(typesInst, "[method]request-options.set-connect-timeout", 1, P3_FUNC)
        let fnRoFirst = AliasCompExport(typesInst, "[method]request-options.set-first-byte-timeout", 1, P3_FUNC)
        let fnRoBetween = AliasCompExport(typesInst, "[method]request-options.set-between-bytes-timeout", 1, P3_FUNC)
        let fnRespStatus = AliasCompExport(typesInst, "[method]response.get-status-code", 1, P3_FUNC)
        let fnRespHeaders = AliasCompExport(typesInst, "[method]response.get-headers", 1, P3_FUNC)
        let fnRespConsume = AliasCompExport(typesInst, "[static]response.consume-body", 1, P3_FUNC)

        let clientInstType = DefineType(BuildWasiHttpClientInstanceType(reqType, respType, errType))
        let clientInst = ImportInstance(P3_HTTP_CLIENT_INTERFACE, clientInstType)
        let fnClientSend = AliasCompExport(clientInst, "send", 1, P3_FUNC)

        let ownFieldsType = DefineType(P3Own(fieldsType))
        let optOwnFieldsType = DefineType(P3Option(P3ValType.Idx(ownFieldsType)))
        let trailersResType = DefineType(P3Result(Some(P3ValType.Idx(optOwnFieldsType)), Some(P3ValType.Idx(errType))))
        let trailersFutType = DefineType(P3Future(P3ValType.Idx(trailersResType)))

        let ioResType = DefineType(P3Result(None, Some(P3ValType.Idx(errType))))
        let ioFutType = DefineType(P3Future(P3ValType.Idx(ioResType)))

        let slots: Array<Int64> = [
            // 0..3: resource drops
            Canon(WasmWriter().Byte(3).Unsigned(fieldsType)),
            Canon(WasmWriter().Byte(3).Unsigned(reqType)),
            Canon(WasmWriter().Byte(3).Unsigned(roType)),
            Canon(WasmWriter().Byte(3).Unsigned(respType)),
            // 4..18: lowered HTTP functions
            LowerFunc(fnFieldsFromList, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnFieldsCopyAll, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnReqNew, mem: Some(mem)),
            LowerFunc(fnReqSetMethod, mem: Some(mem)),
            LowerFunc(fnReqSetPath, mem: Some(mem)),
            LowerFunc(fnReqSetScheme, mem: Some(mem)),
            LowerFunc(fnReqSetAuth, mem: Some(mem)),
            LowerFunc(fnRoNew),
            LowerFunc(fnRoConnect, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnRoFirst, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnRoBetween, mem: Some(mem), reallocFn: Some(reallocFn)),
            LowerFunc(fnRespStatus),
            LowerFunc(fnRespHeaders),
            LowerFunc(fnRespConsume, mem: Some(mem)),
            LowerFunc(fnClientSend, isAsync: true, mem: Some(mem), reallocFn: Some(reallocFn)),
            // 19..25: future<result<option<own<fields>>, error-code>>
            Canon(WasmWriter().Byte(0x15).Unsigned(trailersFutType)),
            Canon(WasmWriter().Byte(0x16).Unsigned(trailersFutType).Bytes([3, 6, 3]).Unsigned(mem)
                .Byte(4).Unsigned(reallocFn)),
            Canon(WasmWriter().Byte(0x17).Unsigned(trailersFutType).Bytes([2, 6, 3]).Unsigned(mem)),
            Cancel(0x18, trailersFutType),
            Cancel(0x19, trailersFutType),
            Canon(WasmWriter().Byte(0x1a).Unsigned(trailersFutType)),
            Canon(WasmWriter().Byte(0x1b).Unsigned(trailersFutType)),
            // 26..32: future<result<_, error-code>>
            Canon(WasmWriter().Byte(0x15).Unsigned(ioFutType)),
            Canon(WasmWriter().Byte(0x16).Unsigned(ioFutType).Bytes([3, 6, 3]).Unsigned(mem)
                .Byte(4).Unsigned(reallocFn)),
            Canon(WasmWriter().Byte(0x17).Unsigned(ioFutType).Bytes([2, 6, 3]).Unsigned(mem)),
            Cancel(0x18, ioFutType),
            Cancel(0x19, ioFutType),
            Canon(WasmWriter().Byte(0x1a).Unsigned(ioFutType)),
            Canon(WasmWriter().Byte(0x1b).Unsigned(ioFutType))
        ]

        let arguments = ArrayList<(String, Int64, Int64)>()
        arguments.add((P3_HTTP_TABLE, P3_CORE_TABLE, table))
        for (i in 0..slots.size) { arguments.add(("f" + i.toString(), P3_CORE_FUNC, slots[i])) }
        Instantiate(P3HttpFixupModule(), arguments)
    }

    private func RequireExport(name: String, signature: String): Unit {
        let found = core.ExportSignature(name) ?? throw WasmP3Error("missing core export '" + name + "'")
        if (found != signature) { throw WasmP3Error("core export '" + name + "' has an incompatible signature") }
    }

    func ExportRun(): Unit {
        // An explicit adapter may already provide the command entry point.
        if (HasRun()) { return }
        if (HasExport(P3_RUN_INTERFACE)) {
            throw WasmP3Error("component export '" + P3_RUN_INTERFACE + "' is not an instance")
        }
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

    func HasRun(anyVersion!: Bool = true): Bool {
        return if (anyVersion) { !runInstances.isEmpty() } else { runInstances.contains(P3_RUN_INTERFACE) }
    }
    func HasImport(name: String): Bool { return importNames.contains(name) }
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
    encoder.WireSocketsImports()
    encoder.WireHttpImports()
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
    let run = component.HasRun(anyVersion: customRun)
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
