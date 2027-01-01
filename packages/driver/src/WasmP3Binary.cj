package cjcj::driver

import std.collection.*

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
