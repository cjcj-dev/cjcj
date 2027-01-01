package cjcj::driver

import std.collection.*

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
let P3_TABLE: String = "cjcj-table"
let P3_SOCKETS_TABLE: String = "cjcj-sockets-table"
let P3_HTTP_TABLE: String = "cjw_wasip3_http_table"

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
