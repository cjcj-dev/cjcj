package cjcj::wasmemit

import std.unittest.*
import std.unittest.testmacro.*
import std.fs.*
import std.process.executeWithOutput

private func BuildRuntimeProbe(): Array<UInt8> {
    let mod = WasmModuleBuilder()
    let rt = WasmRuntime(mod)
    let (fnRune, rune) = mod.addFunc([WASM_I32], [WASM_I32])
    rune.localGet(0u32); rune.call(rt.fnRuneToStr)
    mod.addExport("runeToString", WASM_EXPORT_FUNC, fnRune)
    let (fnAlloc, alloc) = mod.addFunc([WASM_I32], [WASM_I32])
    alloc.localGet(0u32); alloc.call(rt.fnAlloc)
    mod.addExport("alloc", WASM_EXPORT_FUNC, fnAlloc)
    mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)
    rt.finalizeHeapBase()
    mod.finish()
}

private func BuildVirtualDispatchProbe(): Array<UInt8> {
    let mod = WasmModuleBuilder()
    let rt = WasmRuntime(mod)
    let (fnDispatch, dispatch) = mod.addFunc([WASM_I32], [WASM_I32])
    let lResult = dispatch.addLocal(WASM_I32)
    dispatch.block()
    dispatch.localGet(0u32); dispatch.i32Const(7); dispatch.op(0x46u8) // receiver type ID match
    dispatch.ifOp()
    dispatch.i32Const(42); dispatch.localSet(lResult)
    // This is the exact block shape emitted by virtual/interface dispatch.
    // br(1) exits the surrounding block; it does not fall through to panic.
    dispatch.br(1u32)
    dispatch.end()
    dispatch.call(rt.fnPanicDefault)
    dispatch.end()
    dispatch.localGet(lResult)
    mod.addExport("dispatch", WASM_EXPORT_FUNC, fnDispatch)
    mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)
    rt.finalizeHeapBase()
    mod.finish()
}

private let runtimeProbeRunner = """
const fs = require('fs');
const wasm = fs.readFileSync(process.argv[2]);
const mode = process.argv[3];
WebAssembly.instantiate(wasm, { cj: {
  print() {},
  panic() { throw new Error('panic'); }
}}).then(({ instance }) => {
  if (mode === 'runes') {
    const dv = new DataView(instance.exports.memory.buffer);
    const out = process.argv.slice(4).map(Number).map(cp => {
      const str = instance.exports.runeToString(cp);
      const raw = dv.getUint32(str, true);
      const start = dv.getUint32(str + 4, true);
      const len = dv.getUint32(str + 8, true);
      return Buffer.from(instance.exports.memory.buffer, raw + 8 + start, len).toString('hex');
    });
    const pagesBefore = instance.exports.memory.buffer.byteLength / 65536;
    instance.exports.alloc(0x100000);
    const pagesAfter = instance.exports.memory.buffer.byteLength / 65536;
    let overflowTrapped = false;
    try { instance.exports.alloc(0xffffffff); } catch (_) { overflowTrapped = true; }
    process.stdout.write(out.join(',') + '|' + pagesBefore + '|' + pagesAfter + '|' + overflowTrapped);
  } else {
    if (instance.exports.dispatch(7) !== 42) throw new Error('matched dispatch mismatch');
    let trapped = false;
    try { instance.exports.dispatch(8); } catch (_) { trapped = true; }
    if (!trapped) throw new Error('unmatched dispatch did not trap');
    process.stdout.write('ok');
  }
}).catch(error => { console.error(error); process.exit(1); });
"""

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

    @TestCase
    func runeToStringUsesUtf8ByteLengthsAndAllocatorRejectsOverflow(): Unit {
        let root = Directory.createTemp("/tmp/v009_wasmemit_fix_work")
        try {
            let wasm = root.join("runtime_probe.wasm")
            let runner = root.join("runtime_probe.js")
            File.writeTo(wasm, BuildRuntimeProbe())
            File.writeTo(runner, runtimeProbeRunner.toArray())
            let (rc, out, err) = executeWithOutput("node", [runner.toString(), wasm.toString(), "runes",
                "65", "162", "20013", "128512"])
            if (rc != 0) { println(String.fromUtf8(err)) }
            @Expect(rc, 0)
            @Expect(String.fromUtf8(out), "41,c2a2,e4b8ad,f09f9880|16|17|true")
        } finally {
            remove(root, recursive: true)
        }
    }

    @TestCase
    func virtualDispatchMatchedCallsSkipPanicAndUnmatchedCallsTrap(): Unit {
        let root = Directory.createTemp("/tmp/v009_wasmemit_fix_work")
        try {
            let wasm = root.join("dispatch_probe.wasm")
            let runner = root.join("dispatch_probe.js")
            File.writeTo(wasm, BuildVirtualDispatchProbe())
            File.writeTo(runner, runtimeProbeRunner.toArray())
            let (rc, out, err) = executeWithOutput("node", [runner.toString(), wasm.toString(), "dispatch"])
            if (rc != 0) { println(String.fromUtf8(err)) }
            @Expect(rc, 0)
            @Expect(String.fromUtf8(out), "ok")
        } finally {
            remove(root, recursive: true)
        }
    }
}
