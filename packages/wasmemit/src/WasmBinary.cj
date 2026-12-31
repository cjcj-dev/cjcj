// Minimal, self-contained WebAssembly binary module & function encoder.
package cjcj::wasmemit

import std.collection.*

public let WASM_I32: UInt8 = 0x7Fu8
public let WASM_I64: UInt8 = 0x7Eu8
public let WASM_F32: UInt8 = 0x7Du8
public let WASM_F64: UInt8 = 0x7Cu8
public let WASM_VOID: UInt8 = 0x40u8
public let WASM_FUNCREF: UInt8 = 0x70u8

public let WASM_EXPORT_FUNC: UInt8 = 0x00u8
public let WASM_EXPORT_TABLE: UInt8 = 0x01u8
public let WASM_EXPORT_MEMORY: UInt8 = 0x02u8
public let WASM_EXPORT_GLOBAL: UInt8 = 0x03u8

// i32.const encodes a signed immediate, including for unsigned addresses.
@OverflowWrapping
func i32Bits(v: Int64): Int32 {
    return Int32(v)
}

@OverflowWrapping
func i32Bits(v: UInt32): Int32 {
    return Int32(v)
}

private func checkedU32(n: Int64): UInt32 {
    if (n < 0 || n > Int64(UInt32.Max)) {
        throw IllegalArgumentException("Wasm u32 out of range: ${n}")
    }
    return UInt32(n)
}

// Appending must leave a representable count as well as a valid index.
private func nextIndex(count: Int64): UInt32 {
    if (count >= Int64(UInt32.Max)) {
        throw IllegalArgumentException("Wasm vector exceeds the u32 limit")
    }
    return UInt32(count)
}

public class ByteBuf {
    public let data = ArrayList<UInt8>()

    public func size(): Int64 { data.size }

    public func byte(b: UInt8): Unit { data.add(b) }

    public func bytes(bs: Array<UInt8>): Unit {
        for (b in bs) { data.add(b) }
    }

    public func u32(v: UInt32): Unit {
        var x = v
        while (true) {
            var b = UInt8(x & 0x7Fu32)
            x = x >> 7
            if (x != 0u32) { b = b | 0x80u8 }
            data.add(b)
            if (x == 0u32) { break }
        }
    }

    public func u32(v: Int64): Unit { u32(checkedU32(v)) }

    public func i32(v: Int32): Unit {
        var x = Int64(v)
        while (true) {
            let b = UInt8(x & 0x7F)
            x = x >> 7
            let done = (x == 0 && (b & 0x40u8) == 0u8) || (x == -1 && (b & 0x40u8) != 0u8)
            data.add(if (done) { b } else { b | 0x80u8 })
            if (done) { break }
        }
    }

    public func i64(v: Int64): Unit {
        var x = v
        while (true) {
            let b = UInt8(x & 0x7F)
            x = x >> 7
            let done = (x == 0 && (b & 0x40u8) == 0u8) || (x == -1 && (b & 0x40u8) != 0u8)
            data.add(if (done) { b } else { b | 0x80u8 })
            if (done) { break }
        }
    }

    public func f32Bits(bits: UInt32): Unit {
        data.add(UInt8(bits & 0xFFu32))
        data.add(UInt8((bits >> 8) & 0xFFu32))
        data.add(UInt8((bits >> 16) & 0xFFu32))
        data.add(UInt8((bits >> 24) & 0xFFu32))
    }

    public func f64Bits(bits: UInt64): Unit {
        for (i in 0..8) {
            data.add(UInt8((bits >> (i * 8)) & 0xFFu64))
        }
    }

    public func f64(v: Float64): Unit { f64Bits(v.toBits()) }
    public func f32(v: Float32): Unit { f32Bits(v.toBits()) }

    public func str(s: String): Unit {
        let bs = s.toArray()
        u32(bs.size)
        bytes(bs)
    }

    public func section(id: UInt8, body: ByteBuf): Unit {
        if (body.size() == 0) { return }
        let length = checkedU32(body.size())
        byte(id)
        u32(length)
        bytes(body.toArray())
    }

    public func toArray(): Array<UInt8> { data.toArray() }
}

public class WasmFuncBuilder {
    public let typeIdx: UInt32
    public let paramCount: UInt32
    public let localTypes = ArrayList<UInt8>()
    public let code = ByteBuf()
    var usesTable = false

    public init(typeIdx: UInt32, paramCount: UInt32) {
        this.typeIdx = typeIdx
        this.paramCount = paramCount
    }

    public func addLocal(ty: UInt8): UInt32 {
        let idx = nextIndex(Int64(paramCount) + localTypes.size)
        localTypes.add(ty)
        return idx
    }

    public func unreachable(): Unit { code.byte(0x00u8) }
    public func nop(): Unit { code.byte(0x01u8) }
    public func block(bt!: UInt8 = WASM_VOID): Unit { code.byte(0x02u8); code.byte(bt) }
    public func loop(bt!: UInt8 = WASM_VOID): Unit { code.byte(0x03u8); code.byte(bt) }
    public func ifOp(bt!: UInt8 = WASM_VOID): Unit { code.byte(0x04u8); code.byte(bt) }
    public func elseOp(): Unit { code.byte(0x05u8) }
    public func end(): Unit { code.byte(0x0Bu8) }
    public func br(depth: UInt32): Unit { code.byte(0x0Cu8); code.u32(depth) }
    public func brIf(depth: UInt32): Unit { code.byte(0x0Du8); code.u32(depth) }
    public func brTable(targets: Array<UInt32>, defaultTarget: UInt32): Unit {
        code.byte(0x0Eu8)
        code.u32(targets.size)
        for (t in targets) { code.u32(t) }
        code.u32(defaultTarget)
    }
    public func returnOp(): Unit { code.byte(0x0Fu8) }
    public func call(funcIdx: UInt32): Unit { code.byte(0x10u8); code.u32(funcIdx) }
    public func callIndirect(typeIdx: UInt32, tableIdx!: UInt32 = 0u32): Unit {
        usesTable = true
        code.byte(0x11u8); code.u32(typeIdx); code.u32(tableIdx)
    }
    public func returnCall(funcIdx: UInt32): Unit { code.byte(0x12u8); code.u32(funcIdx) }
    public func drop(): Unit { code.byte(0x1Au8) }
    public func select(): Unit { code.byte(0x1Bu8) }

    public func localGet(idx: UInt32): Unit { code.byte(0x20u8); code.u32(idx) }
    public func localSet(idx: UInt32): Unit { code.byte(0x21u8); code.u32(idx) }
    public func localTee(idx: UInt32): Unit { code.byte(0x22u8); code.u32(idx) }
    public func globalGet(idx: UInt32): Unit { code.byte(0x23u8); code.u32(idx) }
    public func globalSet(idx: UInt32): Unit { code.byte(0x24u8); code.u32(idx) }

    public func memOp(op: UInt8, align: UInt32, offset: UInt32): Unit {
        code.byte(op); code.u32(align); code.u32(offset)
    }
    public func i32Load(offset!: UInt32 = 0u32): Unit { memOp(0x28u8, 2u32, offset) }
    public func i64Load(offset!: UInt32 = 0u32): Unit { memOp(0x29u8, 3u32, offset) }
    public func f32Load(offset!: UInt32 = 0u32): Unit { memOp(0x2Au8, 2u32, offset) }
    public func f64Load(offset!: UInt32 = 0u32): Unit { memOp(0x2Bu8, 3u32, offset) }
    public func i32Load8S(offset!: UInt32 = 0u32): Unit { memOp(0x2Cu8, 0u32, offset) }
    public func i32Load8U(offset!: UInt32 = 0u32): Unit { memOp(0x2Du8, 0u32, offset) }
    public func i32Load16S(offset!: UInt32 = 0u32): Unit { memOp(0x2Eu8, 1u32, offset) }
    public func i32Load16U(offset!: UInt32 = 0u32): Unit { memOp(0x2Fu8, 1u32, offset) }
    public func i32Store(offset!: UInt32 = 0u32): Unit { memOp(0x36u8, 2u32, offset) }
    public func i64Store(offset!: UInt32 = 0u32): Unit { memOp(0x37u8, 3u32, offset) }
    public func f32Store(offset!: UInt32 = 0u32): Unit { memOp(0x38u8, 2u32, offset) }
    public func f64Store(offset!: UInt32 = 0u32): Unit { memOp(0x39u8, 3u32, offset) }
    public func i32Store8(offset!: UInt32 = 0u32): Unit { memOp(0x3Au8, 0u32, offset) }
    public func i32Store16(offset!: UInt32 = 0u32): Unit { memOp(0x3Bu8, 1u32, offset) }

    public func memorySize(): Unit { code.byte(0x3Fu8); code.byte(0x00u8) }
    public func memoryGrow(): Unit { code.byte(0x40u8); code.byte(0x00u8) }
    public func memoryCopy(): Unit { code.byte(0xFCu8); code.u32(10u32); code.byte(0x00u8); code.byte(0x00u8) }
    public func memoryFill(): Unit { code.byte(0xFCu8); code.u32(11u32); code.byte(0x00u8) }

    public func i32Const(v: Int32): Unit { code.byte(0x41u8); code.i32(v) }
    public func i64Const(v: Int64): Unit { code.byte(0x42u8); code.i64(v) }
    public func f32Const(v: Float32): Unit { code.byte(0x43u8); code.f32(v) }
    public func f64Const(v: Float64): Unit { code.byte(0x44u8); code.f64(v) }
    public func f64ConstBits(bits: UInt64): Unit { code.byte(0x44u8); code.f64Bits(bits) }

    public func op(b: UInt8): Unit { code.byte(b) }

    public func encode(): Array<UInt8> {
        // localTypes is public. Bound the total again before counting any run.
        checkedU32(Int64(paramCount) + localTypes.size)
        let body = ByteBuf()
        // Run-length encode locals
        let groups = ArrayList<(UInt32, UInt8)>()
        for (ty in localTypes) {
            if (!groups.isEmpty() && groups[groups.size - 1][1] == ty) {
                let last = groups[groups.size - 1]
                groups[groups.size - 1] = (last[0] + 1u32, ty)
            } else {
                groups.add((1u32, ty))
            }
        }
        body.u32(groups.size)
        for ((cnt, ty) in groups) {
            body.u32(cnt)
            body.byte(ty)
        }
        body.bytes(code.toArray())
        body.byte(0x0Bu8) // function end
        let out = ByteBuf()
        out.u32(body.size())
        out.bytes(body.toArray())
        return out.toArray()
    }
}

public struct WasmImportEntry {
    public let moduleName: String
    public let fieldName: String
    public let typeIdx: UInt32
    public init(moduleName: String, fieldName: String, typeIdx: UInt32) {
        this.moduleName = moduleName
        this.fieldName = fieldName
        this.typeIdx = typeIdx
    }
}

public struct WasmGlobalEntry {
    public let valType: UInt8
    public let mutable: Bool
    public let initI32: Int32
    public let initI64: Int64
    public let initF32: UInt32
    public let initF64: UInt64
    public init(valType: UInt8, mutable: Bool, initI32!: Int32 = 0, initI64!: Int64 = 0,
        initF32!: UInt32 = 0u32, initF64!: UInt64 = 0u64) {
        this.valType = valType
        this.mutable = mutable
        this.initI32 = initI32
        this.initI64 = initI64
        this.initF32 = initF32
        this.initF64 = initF64
    }
}

public struct WasmExportEntry {
    public let name: String
    public let kind: UInt8
    public let idx: UInt32
    public init(name: String, kind: UInt8, idx: UInt32) {
        this.name = name
        this.kind = kind
        this.idx = idx
    }
}

public struct WasmDataSegment {
    public let offset: UInt32
    public let bytes: Array<UInt8>
    public init(offset: UInt32, bytes: Array<UInt8>) {
        this.offset = offset
        this.bytes = bytes
    }
}

public class WasmModuleBuilder {
    private let typeList = ArrayList<(Array<UInt8>, Array<UInt8>)>()
    private let typeMap = HashMap<String, UInt32>()
    private let imports = ArrayList<WasmImportEntry>()
    private let funcs = ArrayList<WasmFuncBuilder>()
    private let globals = ArrayList<WasmGlobalEntry>()
    private let exports = ArrayList<WasmExportEntry>()
    private let exportedNames = HashSet<String>()
    private let tableEntries = ArrayList<UInt32>()
    private let dataSegments = ArrayList<WasmDataSegment>()
    private var nextDataOffset: UInt32 = 1024u32 // reserve 0..1023 for null guard & scratch
    public var initialPages: UInt32 = 16u32
    public var maxPages: UInt32 = 1024u32

    public func internType(params: Array<UInt8>, results: Array<UInt8>): UInt32 {
        checkedU32(params.size)
        checkedU32(results.size)
        let sb = StringBuilder()
        for (p in params) { sb.append(p.toString()); sb.append(",") }
        sb.append("->")
        for (r in results) { sb.append(r.toString()); sb.append(",") }
        let key = sb.toString()
        if (let Some(idx) <- typeMap.get(key)) { return idx }
        let idx = nextIndex(typeList.size)
        typeList.add((params.clone(), results.clone()))
        typeMap[key] = idx
        return idx
    }

    // All imports must be added before any defined functions.
    public func addImportFunc(moduleName: String, fieldName: String,
        params: Array<UInt8>, results: Array<UInt8>): UInt32 {
        if (!funcs.isEmpty()) {
            throw IllegalArgumentException("Wasm imports must precede function definitions")
        }
        let idx = nextIndex(imports.size)
        let ty = internType(params, results)
        imports.add(WasmImportEntry(moduleName, fieldName, ty))
        return idx
    }

    public func addFunc(params: Array<UInt8>, results: Array<UInt8>): (UInt32, WasmFuncBuilder) {
        let idx = nextIndex(imports.size + funcs.size)
        let ty = internType(params, results)
        let fb = WasmFuncBuilder(ty, checkedU32(params.size))
        funcs.add(fb)
        return (idx, fb)
    }

    public func addGlobal(entry: WasmGlobalEntry): UInt32 {
        let idx = nextIndex(globals.size)
        globals.add(entry)
        return idx
    }

    public func setGlobalI32(idx: UInt32, value: Int32): Unit {
        if (Int64(idx) >= globals.size) {
            throw IllegalArgumentException("Wasm global index out of range: ${idx}")
        }
        let old = globals[Int64(idx)]
        if (old.valType != WASM_I32) {
            throw IllegalArgumentException("Wasm global ${idx} is not i32")
        }
        globals[Int64(idx)] = WasmGlobalEntry(old.valType, old.mutable, initI32: value)
    }

    public func addExport(name: String, kind: UInt8, idx: UInt32): Unit {
        // The standalone ABI reserves this name for linear memory, regardless of export order.
        if (name == "memory" && kind != WASM_EXPORT_MEMORY) { return }
        if (!exportedNames.add(name)) { return }
        exports.add(WasmExportEntry(name, kind, idx))
    }

    func exportNames(): Array<String> {
        return Array<String>(exports.size, { i => exports[i].name })
    }

    public func addTableFunc(funcIdx: UInt32): UInt32 {
        let slot = nextIndex(tableEntries.size)
        tableEntries.add(funcIdx)
        return slot
    }

    private func alignedOffset(align: UInt32): UInt32 {
        if (align == 0 || (align & (align - 1)) != 0) {
            throw IllegalArgumentException("Wasm data alignment must be a positive power of two")
        }
        let mask = UInt64(align) - 1
        let offset = (UInt64(nextDataOffset) + mask) & (!mask)
        if (offset > UInt64(UInt32.Max)) {
            throw IllegalArgumentException("Wasm data alignment exceeds memory32")
        }
        return UInt32(offset)
    }

    public func addData(bytes: Array<UInt8>, align!: UInt32 = 8u32): UInt32 {
        let off = alignedOffset(align)
        if (!bytes.isEmpty()) {
            let endOffset = UInt64(off) + UInt64(bytes.size)
            if (endOffset > UInt64(UInt32.Max)) {
                throw IllegalArgumentException("Wasm data end exceeds memory32")
            }
            dataSegments.add(WasmDataSegment(off, bytes))
            nextDataOffset = UInt32(endOffset)
        }
        return off
    }

    public func currentDataEnd(): UInt32 { alignedOffset(16) }

    private func memoryMinimum(): UInt32 {
        // Segments are appended in address order. The last exclusive end
        // must fit before any code (including the allocator) can run.
        let pages = if (dataSegments.isEmpty()) { 0u32 }
            else { UInt32((UInt64(nextDataOffset) + 65535) / 65536) }
        let minimum = max(initialPages, pages)
        if (minimum > maxPages || maxPages > 65536) {
            throw IllegalArgumentException("Invalid memory32 limits: minimum ${minimum}, maximum ${maxPages}")
        }
        return minimum
    }

    public func finish(): Array<UInt8> {
        let minimum = memoryMinimum()
        let out = ByteBuf()
        // Magic + version 1
        out.bytes([0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x01u8, 0x00u8, 0x00u8, 0x00u8])

        // 1: Type section
        if (!typeList.isEmpty()) {
            let s = ByteBuf()
            s.u32(typeList.size)
            for ((params, results) in typeList) {
                s.byte(0x60u8)
                s.u32(params.size)
                s.bytes(params)
                s.u32(results.size)
                s.bytes(results)
            }
            out.section(1u8, s)
        }

        // 2: Import section
        if (!imports.isEmpty()) {
            let s = ByteBuf()
            s.u32(imports.size)
            for (imp in imports) {
                s.str(imp.moduleName)
                s.str(imp.fieldName)
                s.byte(0x00u8) // func
                s.u32(imp.typeIdx)
            }
            out.section(2u8, s)
        }

        // 3: Function section
        if (!funcs.isEmpty()) {
            let s = ByteBuf()
            s.u32(funcs.size)
            for (f in funcs) { s.u32(f.typeIdx) }
            out.section(3u8, s)
        }

        // 4: Table section (indirect call table)
        if (!tableEntries.isEmpty() || funcs.any({ f => f.usesTable })) {
            let s = ByteBuf()
            s.u32(1u32)
            s.byte(WASM_FUNCREF)
            s.byte(0x00u8) // min only
            s.u32(tableEntries.size)
            out.section(4u8, s)
        }

        // 5: Memory section
        let memSec = ByteBuf()
        memSec.u32(1u32)
        memSec.byte(0x01u8) // min + max
        memSec.u32(minimum)
        memSec.u32(maxPages)
        out.section(5u8, memSec)

        // 6: Global section
        if (!globals.isEmpty()) {
            let s = ByteBuf()
            s.u32(globals.size)
            for (g in globals) {
                s.byte(g.valType)
                s.byte(if (g.mutable) { 0x01u8 } else { 0x00u8 })
                if (g.valType == WASM_I32) {
                    s.byte(0x41u8); s.i32(g.initI32)
                } else if (g.valType == WASM_I64) {
                    s.byte(0x42u8); s.i64(g.initI64)
                } else if (g.valType == WASM_F32) {
                    s.byte(0x43u8); s.f32Bits(g.initF32)
                } else {
                    s.byte(0x44u8); s.f64Bits(g.initF64)
                }
                s.byte(0x0Bu8)
            }
            out.section(6u8, s)
        }

        // 7: Export section
        if (!exports.isEmpty()) {
            let s = ByteBuf()
            s.u32(exports.size)
            for (e in exports) {
                s.str(e.name)
                s.byte(e.kind)
                s.u32(e.idx)
            }
            out.section(7u8, s)
        }

        // 9: Element section
        if (!tableEntries.isEmpty()) {
            let s = ByteBuf()
            s.u32(1u32)
            s.byte(0x00u8) // active table 0
            s.byte(0x41u8); s.i32(0); s.byte(0x0Bu8) // offset 0
            s.u32(tableEntries.size)
            for (fi in tableEntries) { s.u32(fi) }
            out.section(9u8, s)
        }

        // 10: Code section
        if (!funcs.isEmpty()) {
            let s = ByteBuf()
            s.u32(funcs.size)
            for (f in funcs) { s.bytes(f.encode()) }
            out.section(10u8, s)
        }

        // 11: Data section
        if (!dataSegments.isEmpty()) {
            let s = ByteBuf()
            s.u32(dataSegments.size)
            for (seg in dataSegments) {
                s.byte(0x00u8) // active memory 0
                s.byte(0x41u8); s.i32(i32Bits(seg.offset)); s.byte(0x0Bu8)
                s.u32(seg.bytes.size)
                s.bytes(seg.bytes)
            }
            out.section(11u8, s)
        }

        return out.toArray()
    }
}
