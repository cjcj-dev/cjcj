// A *mock* ABI v1 compiler backend. It does not compile Cangjie: it returns pre-built fixture modules
// so the SDK layers (request building, VFS sync, diagnostics, stats, validation, run) can be tested
// without cjc-compiler.wasm. Every test that uses it is named "[mock-abi]"; real compile tests live in
// e2e_programs.test.mjs and are reported SKIPPED when no real backend is available.
import { FIXTURES } from './glue_fixture.mjs';

export function createMockBackend({ flagsBuiltWith = {}, abi = 1, failCompileWith, corruptWasm = false, outputType = 'exe' } = {}) {
  const vfs = new Map();
  const calls = { vfsWrite: [], vfsRemove: [], compile: [] };
  let last = null;
  return {
    calls, vfs,
    version: () => JSON.stringify({ abi, name: 'mock-abi', cjc: '0.0.8-mock', target: 'wasm32-js', flags: flagsBuiltWith }),
    vfsWrite(p, b) { calls.vfsWrite.push(p); vfs.set(p, b); },
    vfsRemove(p) { calls.vfsRemove.push(p); return vfs.delete(p); },
    vfsList(prefix) { return JSON.stringify([...vfs.keys()].filter(k => k.startsWith(prefix))); },
    compile(json) {
      if (failCompileWith) throw new Error(failCompileWith);
      const req = JSON.parse(json);
      calls.compile.push(req);
      const bad = req.files.find(f => f.content.includes('__SYNTAX_ERROR__'));
      if (bad) {
        return JSON.stringify({ ok: false, diagnostics: [{ severity: 'error', file: bad.path, line: 1, column: 1, code: 'E0001', message: 'unclosed delimiter' }], stats: {} });
      }
      const mode = req.outputType ?? outputType;
      const fx = FIXTURES[mode === 'exe' ? 'exe_hello' : 'dylib_math']();
      last = { wasm: corruptWasm ? new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]) : fx.wasm, mjs: new TextEncoder().encode(fx.glue) };
      return JSON.stringify({
        ok: true, diagnostics: [{ severity: 'warning', file: req.files[0].path, line: 1, column: 1, message: 'unused variable' }],
        outputType: mode, stats: { frontendMs: 1 }, jsGlue: fx.glue,
      });
    },
    takeArtifact(name) { return last[name === 'wasm' ? 'wasm' : 'mjs']; },
    dispose() {},
  };
}
