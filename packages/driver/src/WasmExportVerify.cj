package cjcj::driver

import cjcj::option.WasmJsBinding
import std.collection.*
import std.fs.*
import std.sort.*

public let WASM_EXPORT_KIND_FUNC: UInt8 = 0x00u8
public let WASM_EXPORT_KIND_TABLE: UInt8 = 0x01u8
public let WASM_EXPORT_KIND_MEMORY: UInt8 = 0x02u8
public let WASM_EXPORT_KIND_GLOBAL: UInt8 = 0x03u8
public let WASM_EXPORT_KIND_TAG: UInt8 = 0x04u8

public struct WasmExportEntry <: Equatable<WasmExportEntry> {
    public WasmExportEntry(public let name: String, public let kind: UInt8, public let index: UInt32) {}

    public operator func ==(other: WasmExportEntry): Bool {
        return name == other.name && kind == other.kind && index == other.index
    }

    public operator func !=(other: WasmExportEntry): Bool {
        return !(this == other)
    }
}

private func readExportUleb128(bytes: Array<UInt8>, start: Int64, limit: Int64): ?(Int64, Int64) {
    var result: Int64 = 0
    var shift: Int64 = 0
    var pos = start
    while (pos < limit && shift < 35) {
        let b = Int64(bytes[pos])
        pos += 1
        if (shift == 28 && (b & 0xF0) != 0) {
            return None
        }
        result |= (b & 0x7F) << shift
        if ((b & 0x80) == 0) {
            return Some((result, pos))
        }
        shift += 7
    }
    return None
}

private func exportKindLabel(kind: UInt8): String {
    return match (kind) {
        case 0x00u8 => "func"
        case 0x01u8 => "table"
        case 0x02u8 => "memory"
        case 0x03u8 => "global"
        case 0x04u8 => "tag"
        case _ => "unknown(0x" + kind.toString() + ")"
    }
}

// Parse the WebAssembly binary Export Section (section ID 7) without external tools.
// Fails closed by throwing IllegalArgumentException on any malformed or truncated binary.
public func ParseWasmExports(bytes: Array<UInt8>): Array<WasmExportEntry> {
    if (bytes.size < 8 ||
        bytes[0] != 0x00u8 || bytes[1] != 0x61u8 || bytes[2] != 0x73u8 || bytes[3] != 0x6Du8 ||
        bytes[4] != 0x01u8 || bytes[5] != 0x00u8 || bytes[6] != 0x00u8 || bytes[7] != 0x00u8) {
        throw IllegalArgumentException("invalid WebAssembly binary header")
    }
    let exports = ArrayList<WasmExportEntry>()
    var exportSectionSeen = false
    var pos: Int64 = 8
    while (pos < bytes.size) {
        let secId = bytes[pos]
        pos += 1
        let (secSize, bodyStart) = readExportUleb128(bytes, pos, bytes.size) ??
            throw IllegalArgumentException("truncated or invalid WebAssembly section size")
        let secEnd = bodyStart + secSize
        if (secSize < 0 || secEnd > bytes.size) {
            throw IllegalArgumentException("WebAssembly section extends past end of binary")
        }
        if (secId != 7u8) {
            pos = secEnd
            continue
        }
        if (exportSectionSeen) {
            throw IllegalArgumentException("duplicate WebAssembly export section")
        }
        exportSectionSeen = true
        var p = bodyStart
        let (count, nextP) = readExportUleb128(bytes, p, secEnd) ??
            throw IllegalArgumentException("truncated WebAssembly export count")
        p = nextP
        for (_ in 0..count) {
            let (nameLen, nameStart) = readExportUleb128(bytes, p, secEnd) ??
                throw IllegalArgumentException("truncated WebAssembly export name length")
            if (nameLen < 0 || nameStart + nameLen > secEnd) {
                throw IllegalArgumentException("WebAssembly export name extends past export section")
            }
            let name = String.fromUtf8(bytes[nameStart..(nameStart + nameLen)])
            p = nameStart + nameLen
            if (p >= secEnd) {
                throw IllegalArgumentException("truncated WebAssembly export kind for '" + name + "'")
            }
            let kind = bytes[p]
            p += 1
            if (kind > WASM_EXPORT_KIND_TAG) {
                throw IllegalArgumentException("invalid WebAssembly export kind for '" + name + "'")
            }
            let (idx, afterIdx) = readExportUleb128(bytes, p, secEnd) ??
                throw IllegalArgumentException("truncated WebAssembly export index for '" + name + "'")
            p = afterIdx
            exports.add(WasmExportEntry(name, kind, UInt32(idx)))
        }
        if (p != secEnd) {
            throw IllegalArgumentException("trailing bytes in WebAssembly export section")
        }
        pos = secEnd
    }
    return exports.toArray()
}

public func ParseWasmFunctionExports(bytes: Array<UInt8>): HashSet<String> {
    let funcs = HashSet<String>()
    for (entry in ParseWasmExports(bytes)) {
        if (entry.kind == WASM_EXPORT_KIND_FUNC) {
            funcs.add(entry.name)
        }
    }
    return funcs
}

// Compute the exact set of Wasm function export names required by the JS adapter for a linked wasm32-js module.
public func CollectExpectedWasmJsFunctionExports(record: WasmJsExportRecord,
    bindings!: Array<WasmJsBinding> = [], mode!: String = "dylib", threads!: Bool = false,
    freestanding!: Bool = false): Array<String> {
    let expected = HashSet<String>()
    for (op in record.operations) {
        if (op.op == "import") { continue }
        if (record.types.get(op.owner).map({ t => t[0] }) == Some("export-interface")) { continue }
        if (op.op == "callback") {
            expected.add(op.row[2])
            expected.add(op.row[3])
        } else {
            expected.add(op.symbol)
        }
    }
    for ((_, row) in record.types where row[0] == "export-class" || row[0] == "export-struct") {
        for (symbol in row[4..]) { expected.add(symbol) }
    }
    for ((_, row) in record.futureResults) {
        for (symbol in row[2..]) { expected.add(symbol) }
    }
    if (!record.futureResults.isEmpty()) {
        expected.add("cjw_sched_drain_one")
    }
    for (binding in bindings) {
        if (binding.kind == "import" || binding.kind == "env-import" ||
            binding.kind.startsWith("handle-") || binding.symbol.isEmpty()) {
            continue
        }
        expected.add(binding.symbol)
    }
    expected.add("__wasm_call_ctors")
    if (mode == "exe") {
        expected.add(record.entry)
    } else if (!freestanding) {
        expected.add("CJ_MRT_CjRuntimeInit")
        expected.add("CJ_MRT_PreInitializePackage")
    }
    if (threads || record.features.contains("threads")) {
        expected.add("wasi_thread_start")
    }
    let ordered = expected.toArray()
    sort(ordered)
    return ordered
}

// Verify every expected symbol is exported as a Wasm function (kind 0x00).
// Returns a deterministic list of missing or wrong-kind symbols (empty means valid).
public func VerifyWasmFunctionExports(bytes: Array<UInt8>, expected: Array<String>): Array<String> {
    let entries = ParseWasmExports(bytes)
    let kinds = HashMap<String, UInt8>()
    for (entry in entries) {
        kinds.add(entry.name, entry.kind)
    }
    let failures = ArrayList<String>()
    for (symbol in expected) {
        if (let Some(kind) <- kinds.get(symbol)) {
            if (kind != WASM_EXPORT_KIND_FUNC) {
                failures.add(symbol + " (exported as " + exportKindLabel(kind) + ", expected func)")
            }
        } else {
            failures.add(symbol)
        }
    }
    return failures.toArray()
}

// A stale JS sysroot can satisfy the link with WASI libc symbols. Check the
// actual imports, including their core signatures, before publishing the glue.
func VerifyWasmJsHostImports(bytes: Array<UInt8>): Unit {
    for ((moduleName, name, signature) in CoreSurface.Parse(bytes).imports) {
        // Preview 0/1, wasi-threads and component interfaces such as "wasi:io/streams@0.2.0".
        if (moduleName == "wasi" || moduleName.startsWith("wasi_") || moduleName.startsWith("wasi:")) {
            throw IllegalStateException("wasm32-js cannot import " + moduleName + "." + name +
                ". Use a runtime and libc built for the native cj host")
        }
        if (moduleName != "cj") { continue }
        let expected = match (name) {
            case "write" | "read" => "iii>i"
            case "print" => "iii>"
            case "clock_wall_ns" | "clock_mono_ns" => ">l"
            case "random_fill" | "args_read" | "env_read" => "ii>i"
            case "sleep_ms" => "l>i"
            case "exit" => "i>"
            case "panic" => "ii>"
            case "args_count" | "env_count" => ">i"
            case "args_len" | "env_len" => "i>i"
            case _ => throw IllegalStateException("unknown wasm32-js host import cj." + name)
        }
        if (signature != expected) {
            throw IllegalStateException("incompatible wasm32-js host import cj." + name +
                " (expected " + expected + ", got " + signature + ")")
        }
    }
}

// Fail-closed post-link contract guard: verifies the linked .wasm binary exports every function
// required by the JS adapter before emitting .mjs / .d.mts.
public func VerifyWasmJsExports(wasmPath: String, record: WasmJsExportRecord,
    bindings!: Array<WasmJsBinding> = [], mode!: String = "dylib", threads!: Bool = false,
    freestanding!: Bool = false): Unit {
    if (wasmPath.isEmpty() || !exists(wasmPath)) {
        throw IllegalStateException("linked Wasm binary not found: " + wasmPath)
    }
    let info = FileInfo(wasmPath)
    if (!info.isRegular()) {
        throw IllegalStateException("linked Wasm path is not a regular file: " + wasmPath)
    }
    let bytes = File.readFrom(wasmPath)
    VerifyWasmJsHostImports(bytes)
    let expected = CollectExpectedWasmJsFunctionExports(record, bindings: bindings, mode: mode,
        threads: threads, freestanding: freestanding)
    let missing = VerifyWasmFunctionExports(bytes, expected)
    if (!missing.isEmpty()) {
        throw IllegalStateException("missing required Wasm function export(s): " +
            String.join(missing, delimiter: ", "))
    }
}
