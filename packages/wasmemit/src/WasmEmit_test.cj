package cjcj::wasmemit

import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmBinaryTest {
    @TestCase
    func emitsValidHeaderAndExportedAddFunction(): Unit {
        let mod = WasmModuleBuilder()
        let (fnAdd, f) = mod.addFunc([WASM_I64, WASM_I64], [WASM_I64])
        f.localGet(0u32)
        f.localGet(1u32)
        f.op(0x7Cu8) // i64.add
        mod.addExport("add", WASM_EXPORT_FUNC, fnAdd)
        mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)

        let bytes = mod.finish()
        @Assert(bytes.size > 16)
        // WebAssembly magic \0asm + version 1
        @Assert(bytes[0], 0x00u8)
        @Assert(bytes[1], 0x61u8)
        @Assert(bytes[2], 0x73u8)
        @Assert(bytes[3], 0x6Du8)
        @Assert(bytes[4], 0x01u8)
        @Assert(bytes[5], 0x00u8)
        @Assert(bytes[6], 0x00u8)
        @Assert(bytes[7], 0x00u8)
    }

    @TestCase
    func runtimeHelpersEmitCleanModule(): Unit {
        let mod = WasmModuleBuilder()
        let rt = WasmRuntime(mod)
        let (fnMain, f) = mod.addFunc([], [WASM_I64])
        f.i64Const(42)
        f.call(rt.fnPrintlnI64)
        f.i64Const(0)
        mod.addExport("main", WASM_EXPORT_FUNC, fnMain)
        mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)
        rt.finalizeHeapBase()

        let bytes = mod.finish()
        @Assert(bytes.size > 100)
        @Assert(bytes[0], 0x00u8)
        @Assert(bytes[1], 0x61u8)
    }
}
