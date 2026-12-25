package cjcj::driver

import cjcj::option.WasmJsBinding
import std.collection.*
import std.fs.{Directory as FSDirectory, File, remove}
import std.unittest.*
import std.unittest.testmacro.*

private func encodeTestUleb128(value: Int64, out: ArrayList<UInt8>): Unit {
    var v = value
    while (true) {
        var b = UInt8(v & 0x7F)
        v >>= 7
        if (v != 0) { b |= 0x80u8 }
        out.add(b)
        if (v == 0) { break }
    }
}

internal func BuildTestWasmBinary(exports: Array<(String, UInt8, UInt32)>,
    extraSections!: Array<(UInt8, Array<UInt8>)> = []): Array<UInt8> {
    let out = ArrayList<UInt8>([0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x01u8, 0x00u8, 0x00u8, 0x00u8])
    for ((secId, payload) in extraSections) {
        out.add(secId)
        encodeTestUleb128(payload.size, out)
        out.add(all: payload)
    }
    if (!exports.isEmpty()) {
        let body = ArrayList<UInt8>()
        encodeTestUleb128(exports.size, body)
        for ((name, kind, idx) in exports) {
            let utf8 = name.toArray()
            encodeTestUleb128(utf8.size, body)
            body.add(all: utf8)
            body.add(kind)
            encodeTestUleb128(Int64(idx), body)
        }
        out.add(7u8)
        encodeTestUleb128(body.size, out)
        out.add(all: body)
    }
    return out.toArray()
}

@Test
class WasmExportVerifyTest {
    @TestCase
    func parsesValidExportSectionAcrossAllKinds(): Unit {
        let wasm = BuildTestWasmBinary([
            ("memory", WASM_EXPORT_KIND_MEMORY, 0u32),
            ("__wasm_call_ctors", WASM_EXPORT_KIND_FUNC, 0u32),
            ("cjw_greet", WASM_EXPORT_KIND_FUNC, 130u32),
            ("__indirect_function_table", WASM_EXPORT_KIND_TABLE, 0u32),
            ("__heap_base", WASM_EXPORT_KIND_GLOBAL, 1u32),
            ("cjw_exception_tag", WASM_EXPORT_KIND_TAG, 0u32)
        ], extraSections: [(0u8, [0x01u8, 0x61u8]), (1u8, [0x00u8])])
        let parsed = ParseWasmExports(wasm)
        @Assert(parsed.size, 6)
        @Expect(parsed[0], WasmExportEntry("memory", WASM_EXPORT_KIND_MEMORY, 0u32))
        @Expect(parsed[2], WasmExportEntry("cjw_greet", WASM_EXPORT_KIND_FUNC, 130u32))
        @Expect(parsed[5], WasmExportEntry("cjw_exception_tag", WASM_EXPORT_KIND_TAG, 0u32))

        let funcs = ParseWasmFunctionExports(wasm)
        @Expect(funcs.size, 2)
        @Expect(funcs.contains("__wasm_call_ctors"), true)
        @Expect(funcs.contains("cjw_greet"), true)
        @Expect(funcs.contains("memory"), false)
        @Expect(funcs.contains("__heap_base"), false)
        @Expect(VerifyWasmFunctionExports(wasm, ["__wasm_call_ctors", "cjw_greet"]).isEmpty(), true)
    }

    @TestCase
    func failsClosedNamingExactMissingExport(): Unit {
        let wasm = BuildTestWasmBinary([
            ("__wasm_call_ctors", WASM_EXPORT_KIND_FUNC, 0u32),
            ("CJ_MRT_CjRuntimeInit", WASM_EXPORT_KIND_FUNC, 1u32),
            ("CJ_MRT_PreInitializePackage", WASM_EXPORT_KIND_FUNC, 2u32)
        ])
        let missing = VerifyWasmFunctionExports(wasm, [
            "__wasm_call_ctors",
            "cjw_demo_greet",
            "cjw_demo_format"
        ])
        @Expect(missing, ["cjw_demo_greet", "cjw_demo_format"])
    }

    @TestCase
    func rejectsNonFunctionExportKind(): Unit {
        let wasm = BuildTestWasmBinary([
            ("cjw_value_not_func", WASM_EXPORT_KIND_GLOBAL, 0u32),
            ("memory", WASM_EXPORT_KIND_MEMORY, 0u32)
        ])
        let failures = VerifyWasmFunctionExports(wasm, ["cjw_value_not_func", "memory"])
        @Assert(failures.size, 2)
        @Expect(failures[0].contains("cjw_value_not_func"), true)
        @Expect(failures[0].contains("global"), true)
        @Expect(failures[1].contains("memory"), true)
        @Expect(failures[1].contains("memory"), true)
    }

    @TestCase
    func rejectsMalformedAndTruncatedBinariesCleanly(): Unit {
        let cases = ArrayList<Array<UInt8>>()
        // Empty and short header
        cases.add([])
        cases.add([0x00u8, 0x61u8, 0x73u8, 0x6Du8])
        // Wrong magic / version
        cases.add([0x00u8, 0x61u8, 0x73u8, 0x6Eu8, 0x01u8, 0x00u8, 0x00u8, 0x00u8])
        cases.add([0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x02u8, 0x00u8, 0x00u8, 0x00u8])
        // Section size extends past EOF
        cases.add([0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x01u8, 0x00u8, 0x00u8, 0x00u8, 0x07u8, 0x10u8, 0x01u8])
        // Truncated export entry (count=1, nameLen=3, only 1 byte of name)
        cases.add([0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x01u8, 0x00u8, 0x00u8, 0x00u8, 0x07u8, 0x03u8, 0x01u8, 0x03u8, 0x61u8])
        // Invalid export kind 0x05
        cases.add([0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x01u8, 0x00u8, 0x00u8, 0x00u8,
            0x07u8, 0x05u8, 0x01u8, 0x01u8, 0x61u8, 0x05u8, 0x00u8])
        // Trailing bytes inside export section
        cases.add([0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x01u8, 0x00u8, 0x00u8, 0x00u8,
            0x07u8, 0x06u8, 0x01u8, 0x01u8, 0x61u8, 0x00u8, 0x00u8, 0xFFu8])
        // Duplicate export section
        cases.add([0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x01u8, 0x00u8, 0x00u8, 0x00u8,
            0x07u8, 0x01u8, 0x00u8, 0x07u8, 0x01u8, 0x00u8])
        for (bad in cases) {
            var threw = false
            try {
                let _ = ParseWasmExports(bad)
            } catch (_: IllegalArgumentException) {
                threw = true
            }
            @Expect(threw, true)
        }
    }

    @TestCase
    func collectsExpectedExportsFromRecordAndBindings(): Unit {
        let manifest = String.join([
            wasmJsHeader,
            "export-func\tdemo\tgreet\tgreet\tcjw_greet\tString\t1\tname\tString",
            "export-func\tdemo\tasyncF\tasyncF\tcjw_async_f\tFuture<Int32>\t0",
            "export-class\tdemo\tBox\tBox\tcjw_box_release\tcjw_box_identity",
            "export-interface\tdemo\tHost\tHost",
            "member\tHost\tmethod\tping\tcjw_host_ping\tInt32\t1\tx\tInt32",
            "future-result\tcjw_async_f\tcjw_async_f_ready\tcjw_async_f_get\tcjw_async_f_release"
        ], delimiter: "\n")
        let record = WasmJsExportRecord.Parse(manifest)
        let bindings = [
            WasmJsBinding("import", "host_fn", "cjw_imp_host", "Unit", []),
            WasmJsBinding("handle-deref", "box_deref", "", "Box", []),
            WasmJsBinding("func", "extra_fn", "cjw_extra_binding", "Int32", [])
        ]
        let expected = CollectExpectedWasmJsFunctionExports(record, bindings: bindings, mode: "dylib", threads: true)
        for (sym in ["__wasm_call_ctors", "CJ_MRT_CjRuntimeInit", "CJ_MRT_PreInitializePackage",
            "wasi_thread_start", "cjw_greet", "cjw_box_release", "cjw_box_identity",
            "cjw_async_f_ready", "cjw_async_f_get", "cjw_async_f_release", "cjw_sched_drain_one",
            "cjw_extra_binding"]) {
            @Expect(expected.contains(sym), true)
        }
        // Interface methods and imports are NOT Wasm exports.
        @Expect(expected.contains("cjw_host_ping"), false)
        @Expect(expected.contains("cjw_imp_host"), false)
    }

    @TestCase
    func fileVerifierPassesValidAndRejectsMissingExport(): Unit {
        let dir = FSDirectory.createTemp(".")
        try {
            let wasmPath = dir.join("sample.wasm").toString()
            let record = WasmJsExportRecord.Parse(wasmJsHeader +
                "\nexport-func\tdemo\tgreet\tgreet\tcjw_greet\tString\t1\tname\tString")
            let validWasm = BuildTestWasmBinary([
                ("__wasm_call_ctors", WASM_EXPORT_KIND_FUNC, 0u32),
                ("CJ_MRT_CjRuntimeInit", WASM_EXPORT_KIND_FUNC, 1u32),
                ("CJ_MRT_PreInitializePackage", WASM_EXPORT_KIND_FUNC, 2u32),
                ("cjw_greet", WASM_EXPORT_KIND_FUNC, 3u32)
            ])
            File.writeTo(wasmPath, validWasm)
            VerifyWasmJsExports(wasmPath, record, mode: "dylib")

            // Strip cjw_greet -> must fail closed naming cjw_greet.
            let strippedWasm = BuildTestWasmBinary([
                ("__wasm_call_ctors", WASM_EXPORT_KIND_FUNC, 0u32),
                ("CJ_MRT_CjRuntimeInit", WASM_EXPORT_KIND_FUNC, 1u32),
                ("CJ_MRT_PreInitializePackage", WASM_EXPORT_KIND_FUNC, 2u32)
            ])
            File.writeTo(wasmPath, strippedWasm)
            var message = ""
            try {
                VerifyWasmJsExports(wasmPath, record, mode: "dylib")
            } catch (e: IllegalStateException) {
                message = e.message
            }
            @Expect(message.contains("cjw_greet"), true)
        } finally {
            remove(dir, recursive: true)
        }
    }
}
