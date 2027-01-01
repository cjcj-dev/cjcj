import assert from 'node:assert/strict';
import path from 'node:path';
import test from 'node:test';
import { Worker } from 'node:worker_threads';
import { pathToFileURL } from 'node:url';
import * as sdk from '../../sdk/browser-wasm/js/cjc-browser-sdk.mjs';
import { FIXTURES, buildGlue, wasmFixture } from './lib/glue_fixture.mjs';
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

test('[real-glue] without output callbacks the adapter uses console.log', async () => {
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

test('[real-glue] exit code via cj.exit is reported, not thrown', async () => {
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

test('[real-glue] stdin is delivered through cj.read', async () => {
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

test('[real-glue] instances are disposed unless keepAlive, including after traps', async () => {
  const before = WebAssembly.instantiate;
  const r = await run('dylib_math', { keepAlive: false, calls: [{ fn: 'add', args: [1, 1] }] });
  assert.equal(r.exports, undefined);
  assert.equal(WebAssembly.instantiate, before);
  const r2 = await run('exe_trap');
  assert.equal(WebAssembly.instantiate, before);
  assert.equal(r2.ok, false);
});

test('[real-glue] concurrent runs do not mix output', async () => {
  const rs = await Promise.all([run('exe_hello'), run('exe_stdin', { stdin: 'B' }), run('exe_hello'), run('exe_stdin', { stdin: 'D' })]);
  assert.deepEqual(rs.map(r => r.stdout), ['hello from fixture\n你\n', 'B', 'hello from fixture\n你\n', 'D']);
});

test('a suspended glue loader cannot intercept unrelated Wasm instantiation', async () => {
  const original = WebAssembly.instantiate;
  const entered = Promise.withResolvers();
  const resume = Promise.withResolvers();
  const running = sdk.runWasmProgram({
    wasmBytes: FIXTURES.exe_hello().wasm,
    jsGlueModule: {
      async run({ module, imports, instantiate }) {
        entered.resolve();
        await resume.promise;
        const instance = await instantiate(module, imports);
        instance.exports._start();
      },
    },
  });
  await entered.promise;
  try {
    const unrelated = await WebAssembly.instantiate(FIXTURES.exe_hello().wasm, { cj: { write: () => 0 } });
    assert.ok(unrelated.instance instanceof WebAssembly.Instance);
    assert.equal(WebAssembly.instantiate, original);
  } finally {
    resume.resolve();
  }
  const result = await running;
  assert.equal(result.ok, true, result.error?.message);
  assert.equal(result.stdout, 'hello from fixture\n你\n');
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

const hostModule = new WebAssembly.Module(wasmFixture('cj_host'));
const hostOptions = { wasmModule: hostModule, args: ['你', ''], env: { K: '值=1' }, stdin: 'abc' };
const hostGlue = buildGlue({ stem: 'cj_host', mode: 'exe' });

test('native cj ABI uses byte counts, distinct streams and fresh memory views', async () => {
  const out = [], err = [];
  const r = await sdk.runWasmProgram({ ...hostOptions, mode: 'dylib', keepAlive: true,
    onStdout: text => out.push(text), onStderr: text => err.push(text) });
  assert.equal(r.error, undefined);
  const h = r.exports;
  assert.equal(WebAssembly.Module.imports(hostModule).length, 15);
  assert.ok(WebAssembly.Module.imports(hostModule).every(i => i.module === 'cj'));
  assert.equal(h.read(1, 0, 1), -8);
  assert.equal(h.write(0, 0, 1), -8);
  assert.equal(h.read(0, 0, 1), 1);
  assert.equal(h.read(0, 1, 9), 2);
  assert.equal(h.read(0, 3, 1), 0);
  assert.equal(h.write(1, 0, 3), 3);
  h.memory.grow(1);
  const bytes = new Uint8Array(h.memory.buffer);
  const ptr = 131072;
  bytes.fill(255, ptr);
  assert.equal(h.args_count(), 2);
  assert.equal(h.args_len(0), 3);
  assert.equal(h.args_len(1), 0);
  assert.equal(h.args_read(0, ptr), 3);
  assert.equal(bytes[ptr + 3], 255);
  assert.equal(h.print(ptr, 3, 2), undefined);
  assert.throws(() => h.panic(ptr, 3), e => e.code === 'GUEST_PANIC' && e.message === '你');
  assert.equal(h.env_count(), 1);
  assert.equal(h.env_len(0), 7);
  assert.equal(h.env_read(0, ptr), 7);
  assert.equal(bytes[ptr + 7], 255);
  assert.equal(h.write(1, ptr, 7), 7);
  assert.deepEqual(out, ['abc', 'K=值=1']);
  assert.deepEqual(err, ['你']);
  assert.throws(() => h.exit(31), e => e.code === 'PROC_EXIT' && e.exitCode === 31);
});

test('native clocks return i64 nanoseconds and synchronous sleep cannot block the window', async () => {
  const { exports: h } = await sdk.runWasmProgram({ ...hostOptions, mode: 'dylib', keepAlive: true });
  const wall = BigInt(Date.now()) * 1000000n, mono = BigInt(Math.floor(performance.now() * 1e6));
  const a = h.clock_wall_ns(), b = h.clock_mono_ns();
  assert.ok(a >= wall && a <= BigInt(Date.now()) * 1000000n);
  assert.ok(b >= mono && b <= BigInt(Math.floor(performance.now() * 1e6)));
  assert.equal(h.sleep_ms(-1n), 0);
  assert.equal(h.sleep_ms(0n), 0);
  assert.equal(h.sleep_ms(1n), -58);
});

test('random_fill respects the Web Crypto quota and reports failures', async t => {
  const { exports: h } = await sdk.runWasmProgram({ ...hostOptions, mode: 'dylib', keepAlive: true });
  const calls = [];
  const original = Object.getOwnPropertyDescriptor(globalThis, 'crypto');
  t.after(() => original ? Object.defineProperty(globalThis, 'crypto', original) : delete globalThis.crypto);
  Object.defineProperty(globalThis, 'crypto', { configurable: true, value: { getRandomValues(bytes) {
    calls.push(bytes.length);
    return bytes.fill(17);
  } } });
  assert.equal(h.random_fill(1, 65537), 0);
  assert.deepEqual(calls, [65536, 1]);
  const bytes = new Uint8Array(h.memory.buffer);
  assert.deepEqual([bytes[0], bytes[1], bytes[65537], bytes[65538]], [0, 17, 17, 0]);
  globalThis.crypto.getRandomValues = () => { throw Error('unavailable'); };
  assert.ok(h.random_fill(0, 1) < 0);
  delete globalThis.crypto;
  assert.ok(h.random_fill(0, 1) < 0);
});

test('native host works without glue, with generated glue, and inside a Worker', async () => {
  for (const jsGlue of [undefined, hostGlue]) {
    const r = await sdk.runWasmProgram({ ...hostOptions, jsGlue, imports: { cj: { sleep_ms: ms => ms === 1n ? 0 : 1 } } });
    assert.equal(r.error, undefined);
    assert.deepEqual([r.stdout, r.stderr, r.exitCode], ['你', 'K=值=1', 0]);
    const worker = await sdk.runWasmProgramInWorker({ ...hostOptions, jsGlue, workerFactory: nodeWorkerFactory, sdkUrl });
    assert.equal(worker.error, undefined);
    assert.deepEqual([worker.stdout, worker.stderr, worker.exitCode], ['你', 'K=值=1', 0]);
  }
  const exited = await run('exe_exit3', { jsGlue: undefined });
  assert.equal(exited.exitCode, 3);
  assert.equal(exited.error, undefined);
  const panic = await sdk.runWasmProgram({ ...hostOptions, mode: 'dylib',
    calls: [{ fn: 'args_read', args: [0, 8] }, { fn: 'panic', args: [8, 3] }] });
  assert.equal(panic.error.code, 'GUEST_PANIC');
  assert.equal(panic.error.message, '你');
});

test('generated glue alone provides the cj host and handles exits', async () => {
  const load = source => import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
  const glue = await load(hostGlue);
  let out = '', err = '';
  try {
    assert.equal(await glue.run({ ...hostOptions, module: hostModule, onStdout: t => out += t, onStderr: t => err += t }), -58);
    assert.deepEqual([out, err], ['你', 'K=值=1']);
  } finally { glue.dispose(); }
  const fx = FIXTURES.exe_exit3();
  const command = await load(fx.glue);
  try { assert.equal(await command.run({ module: fx.wasm }), 3); } finally { command.dispose(); }
});

test('Preview 1 imports require an explicit caller implementation with or without glue', async () => {
  // (module (import "wasi_snapshot_preview1" "sched_yield" (func (result i32))) (export "_start" (func 0)))
  const wasmBytes = Uint8Array.from([
    0,97,115,109,1,0,0,0, 1,5,1,96,0,1,127,
    2,38,1,22,...Buffer.from('wasi_snapshot_preview1'),11,...Buffer.from('sched_yield'),0,0,
    7,10,1,6,...Buffer.from('_start'),0,0,
  ]);
  for (const jsGlue of [undefined, hostGlue]) {
    const missing = await sdk.runWasmProgram({ wasmBytes, jsGlue });
    assert.match(missing.error.message, /wasi_snapshot_preview1/);
    const imports = { wasi_snapshot_preview1: { sched_yield: () => 17 } };
    const supplied = await sdk.runWasmProgram({ wasmBytes, jsGlue, imports });
    assert.equal(supplied.error, undefined);
    assert.equal(supplied.exitCode, 17);
  }
});

test('generated JSPI commands suspend for positive sleeps when the engine supports JSPI', async () => {
  const jsGlue = buildGlue({ stem: 'cj_host', mode: 'exe', jspi: true });
  const r = await sdk.runWasmProgram({ ...hostOptions, jsGlue });
  if (typeof WebAssembly.Suspending !== 'function' || typeof WebAssembly.promising !== 'function') {
    assert.match(r.error.message, /requires WebAssembly JSPI/);
  } else {
    assert.equal(r.error, undefined);
    assert.equal(r.exitCode, 0);
  }
});

test('JSPI sleeps longer than the timer limit wait for the whole duration', async () => {
  const W = globalThis.WebAssembly, real = { Suspending: W.Suspending, promising: W.promising };
  const suspending = [];
  // Plain functions stand in for JSPI, so the import can be called directly.
  W.Suspending = function (fn) { suspending.push(fn); return fn; };
  W.promising = fn => fn;
  try {
    const r = await sdk.runWasmProgram({ ...hostOptions, jsGlue: buildGlue({ stem: 'cj_host', mode: 'exe', jspi: true }) });
    assert.equal(r.error, undefined);
  } finally {
    for (const [key, value] of Object.entries(real)) if (value) W[key] = value; else delete W[key];
  }
  assert.equal(suspending.length, 1);
  const realTimeout = globalThis.setTimeout, limit = 2 ** 31 - 1;
  for (const ms of [1, limit, limit + 1, 2 * limit, 5_000_000_000]) {
    const delays = [];
    globalThis.setTimeout = (resolve, delay) => { delays.push(delay); queueMicrotask(resolve); };
    try { assert.equal(await suspending[0](BigInt(ms)) ?? 0, 0); } finally { globalThis.setTimeout = realTimeout; }
    assert.ok(delays.every(d => d > 0 && d <= limit), `${ms}: ${delays}`);
    assert.equal(delays.reduce((a, b) => a + b, 0), ms);
  }
  assert.equal(await suspending[0](0n), 0);
});
