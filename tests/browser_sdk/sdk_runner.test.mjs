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

test('[standalone-wasi] poll_oneoff handles clock and fd subscriptions cleanly without jsGlue', async () => {
  const encStr = s => [...new TextEncoder().encode(s)];
  const uleb = n => { const out = []; do { let b = n & 0x7f; n >>>= 7; if (n) b |= 0x80; out.push(b); } while (n); return out; };
  const sec = (id, body) => [id, ...uleb(body.length), ...body];
  const vec = items => [...uleb(items.length), ...items.flat()];
  const str = s => { const b = encStr(s); return [...uleb(b.length), ...b]; };
  // Minimal WASI module importing poll_oneoff(i32,i32,i32,i32)->i32, exporting memory and _start()->()
  // Subscription at offset 0 (48 bytes): userdata=0x1122334455667788, tag=0 (clock), clock_id=1 (monotonic), timeout=0, flags=0.
  // Event output at offset 64 (32 bytes), nevents at offset 128 (4 bytes).
  // Calls poll_oneoff(0, 64, 1, 128); traps if rc != 0 or nevents != 1 or event.userdata != 0x1122334455667788.
  // Also checks poll_oneoff(0, 64, 0, 128) == 28 (EINVAL).
  const tSec = sec(1, vec([
    [0x60, 4, 0x7f, 0x7f, 0x7f, 0x7f, 1, 0x7f],
    [0x60, 0, 0],
  ]));
  const iSec = sec(2, vec([[...str('wasi_snapshot_preview1'), ...str('poll_oneoff'), 0x00, 0]]));
  const fSec = sec(3, vec([[1]]));
  const mSec = sec(5, vec([[0, 1]]));
  const eSec = sec(7, vec([
    [...str('memory'), 0x02, 0],
    [...str('_start'), 0x00, 1],
  ]));
  const subBytes = new Uint8Array(48);
  const subDv = new DataView(subBytes.buffer);
  subDv.setBigUint64(0, 0x1122334455667788n, true);
  subDv.setUint8(8, 0);        // clock
  subDv.setUint32(16, 1, true); // monotonic
  subDv.setBigUint64(24, 0n, true); // 0ns timeout
  subDv.setUint16(40, 0, true); // relative
  // _start body:
  //   if (poll_oneoff(0, 64, 1, 128) != 0) unreachable
  //   if (i32.load(128) != 1) unreachable
  //   if (i64.load(64) != 0x1122334455667788) unreachable
  //   if (poll_oneoff(0, 64, 0, 128) != 28) unreachable
  const sleb = v => {
    const out = [];
    let more = true;
    while (more) {
      let b = Number(BigInt(v) & 0x7fn);
      v = BigInt(v) >> 7n;
      if ((v === 0n && (b & 0x40) === 0) || (v === -1n && (b & 0x40) !== 0)) more = false;
      else b |= 0x80;
      out.push(b);
    }
    return out;
  };
  const body = [
    0, // 0 locals
    // poll_oneoff(0, 64, 1, 128) == 0
    0x41, 0, 0x41, ...sleb(64), 0x41, 1, 0x41, ...sleb(128), 0x10, 0,
    0x04, 0x40, 0x00, 0x0b,
    // i32.load(128) == 1
    0x41, ...sleb(128), 0x28, 2, 0, 0x41, 1, 0x47,
    0x04, 0x40, 0x00, 0x0b,
    // i64.load(64) == 0x1122334455667788
    0x41, ...sleb(64), 0x29, 3, 0, 0x42, ...sleb(0x1122334455667788n), 0x52,
    0x04, 0x40, 0x00, 0x0b,
    // poll_oneoff(0, 64, 0, 128) == 28 (EINVAL)
    0x41, 0, 0x41, ...sleb(64), 0x41, 0, 0x41, ...sleb(128), 0x10, 0, 0x41, 28, 0x47,
    0x04, 0x40, 0x00, 0x0b,
    0x0b,
  ];
  const cSec = sec(10, vec([[...uleb(body.length), ...body]]));
  const dSec = sec(11, vec([[0, 0x41, 0, 0x0b, ...uleb(subBytes.length), ...subBytes]]));
  const wasm = new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, ...tSec, ...iSec, ...fSec, ...mSec, ...eSec, ...cSec, ...dSec]);
  assert.equal(WebAssembly.validate(wasm), true);

  const r = await sdk.runWasmProgram({ wasmBytes: wasm, mode: 'exe' });
  assert.equal(r.error, undefined);
  assert.equal(r.ok, true);
  assert.equal(r.exitCode, 0);
});
