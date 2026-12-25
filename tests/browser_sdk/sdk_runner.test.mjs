import assert from 'node:assert/strict';
import path from 'node:path';
import test from 'node:test';
import { Worker } from 'node:worker_threads';
import { pathToFileURL } from 'node:url';
import * as sdk from '../../sdk/browser-wasm/js/cjc-browser-sdk.mjs';
import { FIXTURES } from './lib/glue_fixture.mjs';
import { installBrowserGlobals } from './lib/browser_env.mjs';

const restore = installBrowserGlobals();   // the generated glue now takes its browser-main branches
test.after(restore);

const run = (name, extra = {}) => { const fx = FIXTURES[name](); return sdk.runWasmProgram({ wasmBytes: fx.wasm, jsGlue: fx.glue, ...extra }); };

test('[real-glue] exe: stdout/stderr captured as raw bytes, UTF-8 split across writes is reassembled', async () => {
  const chunks = [];
  const r = await run('exe_hello', { onStdout: t => chunks.push(t) });
  assert.equal(r.error, undefined);
  assert.equal(r.ok, true);
  assert.equal(r.exitCode, 0);
  assert.equal(r.stdout, 'hello from fixture\n你\n');
  assert.equal(r.stderr, 'warn: stderr line\n');
  assert.ok(chunks.length >= 2, 'streaming callback fired per write');
  assert.ok(r.runMs >= 0);
});

test('[real-glue] positive control: without our stdio hook the glue would have used console.log (not captured as text)', async () => {
  // Control arm: call the glue directly. In browser-main mode it prints via console.log, so our capture
  // must have been what produced the text above.
  const fx = FIXTURES.exe_hello();
  const url = 'data:text/javascript;base64,' + Buffer.from(fx.glue + '\n//control\n').toString('base64');
  const glue = await import(url);
  const logged = [];
  const orig = console.log; console.log = (...a) => logged.push(a.join(' '));
  try { await glue.run({ module: await WebAssembly.compile(fx.wasm) }); } finally { console.log = orig; glue.dispose(); }
  assert.ok(logged.some(l => l.includes('hello from fixture')), 'glue itself logs via console in browser mode');
});

test('[real-glue] exit code via proc_exit is reported, not thrown', async () => {
  const r = await run('exe_exit3');
  assert.equal(r.exitCode, 3);
  assert.equal(r.ok, false);
  assert.equal(r.error, undefined);
});

test('[real-glue] wasm trap becomes a structured RuntimeError', async () => {
  const r = await run('exe_trap');
  assert.equal(r.ok, false);
  assert.equal(r.error.kind, 'trap');
  assert.equal(r.error.name, 'RuntimeError');
  assert.match(r.error.message, /unreachable/);
});

test('[real-glue] stdin is delivered through fd_read', async () => {
  const r = await run('exe_stdin', { stdin: 'typed input' });
  assert.equal(r.stdout, 'typed input');
  const empty = await run('exe_stdin');
  assert.equal(empty.stdout, '');
});

test('[real-glue] dylib: exported functions callable, results typed, stdout captured during a later call', async () => {
  const r = await run('dylib_math', {
    keepAlive: true,
    calls: [{ fn: 'add', args: [40, 2] }, { fn: 'mul', args: [2.5, 4] }, { fn: 'say' }],
  });
  try {
    assert.equal(r.error, undefined);
    assert.equal(r.ok, true);
    assert.deepEqual(r.results, [42, 10, undefined]);
    assert.equal(r.stdout, 'from exported call\n');
    assert.equal(typeof r.exports.add, 'function');
    assert.equal(r.exports.add(1, 2), 3);
  } finally { r.exports?.dispose(); }
});

test('[real-glue] dylib: argument type errors surface as TypeError, unknown export as NO_EXPORT', async () => {
  const bad = await run('dylib_math', { calls: [{ fn: 'add', args: ['x', 2] }] });
  assert.equal(bad.ok, false);
  assert.equal(bad.error.name, 'TypeError');
  const missing = await run('dylib_math', { calls: [{ fn: 'nope' }] });
  assert.equal(missing.error.name, 'CjcSdkError');
  assert.match(missing.error.message, /not found/);
});

test('[real-glue] instances are disposed unless keepAlive (no leaked instance, hook restored)', async () => {
  const before = WebAssembly.instantiate;
  const r = await run('dylib_math', { keepAlive: false, calls: [{ fn: 'add', args: [1, 1] }] });
  assert.equal(r.exports, undefined);
  assert.equal(WebAssembly.instantiate, before, 'WebAssembly.instantiate must be restored');
  const r2 = await run('exe_trap');
  assert.equal(WebAssembly.instantiate, before, 'restored even after a trap');
  assert.equal(r2.ok, false);
});

test('[real-glue] concurrent runs are serialised and do not mix output', async () => {
  const rs = await Promise.all([run('exe_hello'), run('exe_stdin', { stdin: 'B' }), run('exe_hello'), run('exe_stdin', { stdin: 'D' })]);
  assert.deepEqual(rs.map(r => r.stdout), ['hello from fixture\n你\n', 'B', 'hello from fixture\n你\n', 'D']);
});

test('runWasmProgram: bad input is reported, not thrown', async () => {
  const r = await sdk.runWasmProgram({ jsGlue: 'export const x = 1;' });
  assert.equal(r.ok, false);
  assert.equal(r.error.name, 'CjcSdkError');
  const r2 = await sdk.runWasmProgram({ wasmBytes: new Uint8Array([0, 1, 2]), jsGlue: FIXTURES.exe_hello().glue });
  assert.equal(r2.ok, false);
  assert.equal(r2.error.name, 'CompileError');
});

// -------------------------------------------------------------------------------------------------
// Worker path. Node has no DOM Worker, so inject a worker_threads factory that provides the
// postMessage/onmessage surface a real browser Worker has. The program source is the SDK's own.
// -------------------------------------------------------------------------------------------------
const sdkUrl = pathToFileURL(path.resolve('sdk/browser-wasm/js/cjc-browser-sdk.mjs')).href;
const nodeWorkerFactory = src => {
  const shim = `import {parentPort} from 'node:worker_threads';
globalThis.postMessage = d => parentPort.postMessage(d);
parentPort.on('message', d => globalThis.onmessage?.({data: d}));
`;
  return new Worker(new URL('data:text/javascript;base64,' + Buffer.from(shim + src).toString('base64')));
};

test('[real-glue] worker: program runs off-thread and streams stdout', async () => {
  const fx = FIXTURES.exe_hello();
  const streamed = [];
  const r = await sdk.runWasmProgramInWorker({ wasmBytes: fx.wasm, jsGlue: fx.glue, workerFactory: nodeWorkerFactory, sdkUrl, timeoutMs: 20000, onStdout: t => streamed.push(t) });
  assert.equal(r.error, undefined);
  assert.equal(r.ok, true);
  assert.equal(r.stdout, 'hello from fixture\n你\n');
  assert.equal(streamed.join(''), r.stdout);
});

test('[real-glue] worker: runaway program is terminated at the timeout (control: finite program is not)', async () => {
  const fx = FIXTURES.exe_loop();
  const t0 = Date.now();
  const r = await sdk.runWasmProgramInWorker({ wasmBytes: fx.wasm, jsGlue: fx.glue, workerFactory: nodeWorkerFactory, sdkUrl, timeoutMs: 600 });
  assert.equal(r.ok, false);
  assert.equal(r.error.name, 'TimeoutError');
  assert.ok(Date.now() - t0 < 10000, 'returned promptly');
  const fin = FIXTURES.exe_hello();
  const ok = await sdk.runWasmProgramInWorker({ wasmBytes: fin.wasm, jsGlue: fin.glue, workerFactory: nodeWorkerFactory, sdkUrl, timeoutMs: 20000 });
  assert.equal(ok.ok, true);
});

test('worker: missing Worker support gives a clear error', async () => {
  const r = await sdk.runWasmProgramInWorker({ wasmBytes: new Uint8Array(8), jsGlue: 'x', timeoutMs: 100 });
  assert.equal(r.ok, false);
  assert.equal(r.error.name, 'CjcSdkError');
  assert.match(r.error.message, /Worker is unavailable/);
});
