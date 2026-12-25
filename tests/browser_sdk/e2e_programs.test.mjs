// End-to-end verification of >=8 diverse Cangjie programs compiled to wasm32-js and executed
// through the Browser SDK (`createCjcBrowserCompiler` -> `compileAndRun`).
//
// Backend selection (reported explicitly in test output):
//   1. If CJC_BROWSER_COMPILER_DIR is set (or sdk/browser-wasm/compiler/cjc-compiler.wasm exists),
//      loads the real in-browser cjc-compiler.wasm over local HTTP (WebAssembly.compileStreaming).
//   2. Otherwise uses the native-oracle backend (host `cjc --target=wasm32-js`) implementing ABI v1,
//      compiling every program with ALL JS/Wasm flags supported by this engine.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import * as sdk from '../../sdk/browser-wasm/js/cjc-browser-sdk.mjs';
import { installBrowserGlobals, startStaticServer } from './lib/browser_env.mjs';
import { createNativeOracleBackend, findNativeSdk } from './lib/native_oracle_backend.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, '../..');
const progDir = path.join(here, 'programs');
const manifest = JSON.parse(fs.readFileSync(path.join(progDir, 'programs.json'), 'utf8'));

const restoreGlobals = installBrowserGlobals();
test.after(restoreGlobals);

// ------------------------------------------------------------------ Static browser-bundle hygiene
test('browser SDK bundle has ZERO node:* imports, ZERO require(), and clean ESM syntax', () => {
  const sdkPath = path.join(repoRoot, 'sdk/browser-wasm/js/cjc-browser-sdk.mjs');
  const src = fs.readFileSync(sdkPath, 'utf8');
  assert.doesNotMatch(src, /\b(?:from|import)\s*\(?\s*['"]node:/, 'must not import node:* (static, side-effect, or dynamic)');
  assert.doesNotMatch(src, /\brequire\s*\(/, 'must not call CommonJS require()');
  assert.doesNotMatch(src, /\bprocess\.env\b/, 'must not depend on Node process.env');
  // Positive control: confirm the regex catches all three forms of node: import
  assert.match("import fs from 'node:fs';", /\b(?:from|import)\s*\(?\s*['"]node:/);
  assert.match("import 'node:fs';", /\b(?:from|import)\s*\(?\s*['"]node:/);
  assert.match("await import('node:path')", /\b(?:from|import)\s*\(?\s*['"]node:/);
});

// ------------------------------------------------------------------ Design A `"cj"` standalone contract test
test('[design-a] runWasmProgram executes standalone `"cj"` module (print/panic/main/@JSExport) with no .mjs glue', async () => {
  // Hand-assembled minimal wasm: imports cj.print(i32,i32,i32), exports memory, main()->i64, add(i32,i32)->i32
  // Built cleanly via wasm-tools if available, else skip? No — encode 100% deterministically in JS!
  const encStr = s => [...new TextEncoder().encode(s)];
  const msg = encStr('design-a-ok\n');
  const uleb = n => { const out = []; do { let b = n & 0x7f; n >>>= 7; if (n) b |= 0x80; out.push(b); } while (n); return out; };
  const sec = (id, body) => [id, ...uleb(body.length), ...body];
  const vec = items => [...uleb(items.length), ...items.flat()];
  const str = s => { const b = encStr(s); return [...uleb(b.length), ...b]; };
  // types: 0:(i32,i32,i32)->(), 1:()->i64, 2:(i32,i32)->i32
  const tSec = sec(1, vec([
    [0x60, 3, 0x7f, 0x7f, 0x7f, 0],
    [0x60, 0, 1, 0x7e],
    [0x60, 2, 0x7f, 0x7f, 1, 0x7f],
  ]));
  const iSec = sec(2, vec([[...str('cj'), ...str('print'), 0x00, 0]]));
  const fSec = sec(3, vec([[1], [2]]));
  const mSec = sec(5, vec([[0, 1]]));
  const eSec = sec(7, vec([
    [...str('memory'), 0x02, 0],
    [...str('main'), 0x00, 1],
    [...str('add'), 0x00, 2],
  ]));
  // func 1 (main): cj.print(0, msg.length, 1); i64.const 0
  const body1 = [0, 0x41, 0, 0x41, ...uleb(msg.length), 0x41, 1, 0x10, 0, 0x42, 0, 0x0b];
  // func 2 (add): local.get 0; local.get 1; i32.add
  const body2 = [0, 0x20, 0, 0x20, 1, 0x6a, 0x0b];
  const cSec = sec(10, vec([[...uleb(body1.length), ...body1], [...uleb(body2.length), ...body2]]));
  const dSec = sec(11, vec([[0, 0x41, 0, 0x0b, ...uleb(msg.length), ...msg]]));
  const wasm = new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, ...tSec, ...iSec, ...fSec, ...mSec, ...eSec, ...cSec, ...dSec]);
  assert.equal(WebAssembly.validate(wasm), true);

  const r = await sdk.runWasmProgram({ wasmBytes: wasm, mode: 'exe', calls: [{ fn: 'add', args: [19, 23] }] });
  assert.equal(r.error, undefined);
  assert.equal(r.ok, true);
  assert.equal(r.stdout, 'design-a-ok\n');
  assert.equal(r.exitCode, 0);
  assert.equal(r.returnValue, 0n);
  assert.deepEqual(r.results, [42]);
});

// ------------------------------------------------------------------ Real E2E compiler backend setup
const defaultCompilerDir = path.join(repoRoot, 'sdk/browser-wasm/compiler');
const compilerDir = process.env.CJC_BROWSER_COMPILER_DIR
  ?? (fs.existsSync(path.join(defaultCompilerDir, 'cjc-compiler.wasm')) ? defaultCompilerDir : null);

let compiler = null;
let server = null;
let backendLabel = 'none';

const hasRealBackend = !!(compilerDir || findNativeSdk());

test('E2E Cangjie program suite (>=8 programs, compile + execute + negative diagnostics)', { skip: !hasRealBackend && 'no cjc-compiler.wasm or native wasm32-js SDK available' }, async t => {
  if (compilerDir) {
    server = await startStaticServer(compilerDir);
    compiler = await sdk.createCjcBrowserCompiler({
      wasmUrl: server.url + 'cjc-compiler.wasm',
      stdlibManifestUrl: fs.existsSync(path.join(compilerDir, 'stdlib-manifest.json')) ? server.url + 'stdlib-manifest.json' : undefined,
      flags: 'all',
    });
    backendLabel = `browser-wasm (${compiler.info.name ?? 'cjc-compiler.wasm'})`;
  } else {
    const oracle = createNativeOracleBackend();
    compiler = await sdk.createCjcBrowserCompiler({ backend: oracle, flags: 'all' });
    backendLabel = `native-oracle (${oracle.home})`;
  }
  t.after(async () => { compiler?.dispose(); await server?.close(); });

  const feat = compiler.features;
  const activeFlags = sdk.resolveFlags('all', feat);
  // Check that ALL engine-supported JS/Wasm flags are active in compileAndRun
  assert.equal(activeFlags.jspi, true);
  assert.equal(activeFlags.stackSwitching, true);
  assert.equal(activeFlags.tailCall, true);
  assert.equal(activeFlags.relaxedSimd, true);

  for (const prog of manifest.programs) {
    await t.test(`[${backendLabel}] ${prog.name}: ${prog.description}`, async () => {
      const files = prog.files.map(f => ({ path: f, content: fs.readFileSync(path.join(progDir, f), 'utf8') }));
      // Note: v0.0.7 native-oracle had a -O2 DCE bug on @JSExport dylibs (fixed in v0.0.8 guard-export-roots).
      const optLevel = (prog.mode === 'dylib' && backendLabel.includes('sdk_v007')) ? 'O0' : 'O2';

      if (prog.expectErrors) {
        const res = await compiler.compileAndRun(files, { outputType: prog.mode, optLevel });
        assert.equal(res.ok, false, `${prog.name} must fail compilation`);
        assert.equal(res.wasmBytes, null);
        assert.equal(res.run, null);
        const errs = res.diagnostics.filter(d => d.severity === 'error');
        assert.ok(errs.length >= 1, `${prog.name} must emit at least one error diagnostic`);
        for (const exp of prog.expectErrors) {
          assert.ok(
            errs.some(d => d.message.includes(exp.messageIncludes)),
            `expected error containing "${exp.messageIncludes}", got: ${JSON.stringify(errs)}`,
          );
        }
        return;
      }

      if (prog.mode === 'dylib') {
        const calls = prog.calls.map(c => c.new ? { ctor: c.fn, args: c.new, then: c.then } : { fn: c.fn, args: c.args });
        const res = await compiler.compileAndRun(files, { outputType: 'dylib', optLevel, calls });
        assert.equal(res.ok, true, `${prog.name} failed: ${JSON.stringify({ diagnostics: res.diagnostics, error: res.run?.error })}`);
        assert.ok(res.wasmBytes.byteLength > 100);
        for (let i = 0; i < prog.calls.length; i++) {
          const spec = prog.calls[i];
          const got = res.results[i];
          if (spec.new) {
            assert.deepEqual(got, spec.then.map(s => s.expect), `${prog.name} class call ${spec.fn}`);
          } else {
            const expected = typeof spec.expect === 'string' && spec.expect.endsWith('n') ? BigInt(spec.expect.slice(0, -1)) : spec.expect;
            assert.equal(got, expected, `${prog.name} fn ${spec.fn}`);
          }
        }
        return;
      }

      const res = await compiler.compileAndRun(files, { outputType: 'exe', optLevel });
      assert.equal(res.ok, true, `${prog.name} failed: ${JSON.stringify({ diagnostics: res.diagnostics, error: res.run?.error })}`);
      assert.equal(res.exitCode, prog.expectExit);
      assert.equal(res.stdout, prog.expectStdout, `${prog.name} stdout mismatch`);
      assert.ok(res.wasmBytes.byteLength > 100);
      assert.ok(res.stats.args.includes('--wasm-jspi'), 'must compile with --wasm-jspi');
      assert.ok(res.stats.args.includes('--wasm-stack-switching'), 'must compile with --wasm-stack-switching');
      assert.ok(res.stats.args.includes('--experimental'), 'must include --experimental');
      assert.ok(res.stats.args.includes('--wasm-tail-call'), 'must compile with --wasm-tail-call');
      assert.ok(res.stats.args.includes('--wasm-relaxed-simd'), 'must compile with --wasm-relaxed-simd');
    });
  }
});
