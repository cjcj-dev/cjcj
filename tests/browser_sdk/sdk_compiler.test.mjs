import assert from 'node:assert/strict';
import test from 'node:test';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import * as sdk from '../../sdk/browser-wasm/js/cjc-browser-sdk.mjs';
import { createMockBackend } from './lib/mock_backend.mjs';
import { installBrowserGlobals, startStaticServer } from './lib/browser_env.mjs';
import { buildAbiStub } from './lib/abi_stub_build.mjs';

const restore = installBrowserGlobals();
test.after(restore);

// ------------------------------------------------------------------ mock ABI backend (SDK logic only)
test('[mock-abi] createCjcBrowserCompiler validates the compiler ABI version', async () => {
  const bad = createMockBackend({ abi: 2 });
  await assert.rejects(sdk.createCjcBrowserCompiler({ backend: bad }), { code: 'ABI_MISMATCH' });
  await assert.rejects(sdk.createCjcBrowserCompiler({}), { code: 'BAD_OPTION' });
  await assert.rejects(sdk.createCjcBrowserCompiler({ backend: { version: () => '{"abi":1}' } }).then(c => c.compile('main(){}')), /./);
});

test('[mock-abi] compile(): request carries canonical argv + files, VFS is mirrored under /work, stats are filled', async () => {
  const backend = createMockBackend();
  const c = await sdk.createCjcBrowserCompiler({ backend, flags: 'all' });
  const r = await c.compile('main() { println("x") }', { optLevel: 'O1', outputType: 'exe' });
  assert.equal(r.ok, true);
  assert.equal(r.outputType, 'exe');
  assert.ok(r.wasmBytes instanceof Uint8Array && r.wasmBytes.length > 8);
  assert.equal(typeof r.jsGlue, 'string');
  assert.equal(r.stats.wasmSize, r.wasmBytes.length);
  assert.equal(r.stats.sha256, crypto.createHash('sha256').update(r.wasmBytes).digest('hex'));
  assert.ok(r.stats.compileMs >= 0 && r.stats.args.includes('-O1'));
  assert.deepEqual(r.diagnostics.map(d => d.severity).filter(s => s === 'warning').length > 0, true);
  const req = backend.calls.compile[0];
  assert.equal(req.abi, 1);
  assert.deepEqual(req.files, [{ path: 'main.cj', content: 'main() { println("x") }' }]);
  assert.deepEqual(req.args.slice(0, 3), ['--target=wasm32-js', '--output-type=exe', '-O1']);
  assert.ok(req.args.includes('--wasm-stack-switching') && req.args.includes('--experimental'));
  assert.deepEqual(backend.calls.vfsWrite, ['/work/main.cj']);
  // second compile with different files replaces the previous /work set (incremental sync)
  await c.compile({ 'a.cj': 'func a() {}', 'b.cj': 'main() {}' });
  assert.deepEqual(backend.calls.vfsRemove, ['/work/main.cj']);
  assert.deepEqual(backend.calls.vfsWrite.slice(1), ['/work/a.cj', '/work/b.cj']);
});

test('[mock-abi] compiler declarations determine mode, including main inside multiline strings', async () => {
  const backend = createMockBackend({ outputType: 'dylib' });
  const c = await sdk.createCjcBrowserCompiler({ backend, flags: 'none' });
  const r = await c.compile('package p\nlet s = """\nmain()\n"""\n@JSExport public func f(): Int32 { 1 }');
  assert.equal(r.outputType, 'dylib');
  assert.equal(r.stats.outputType, 'dylib');
  assert.equal(backend.calls.compile[0].outputType, null);
  assert.deepEqual(backend.calls.compile[0].args, ['--target=wasm32-js', '-O2']);
});

test('[mock-abi] a single artifact cannot represent two reported IR modules', async () => {
  const backend = createMockBackend();
  backend.compile = () => ({ ok: true, artifactKind: 'll', stats: { irFileCount: 2 } });
  let reads = 0;
  backend.takeArtifact = () => { reads++; return new Uint8Array(); };
  const c = await sdk.createCjcBrowserCompiler({ backend, flags: 'none' });
  const result = await c.compile('main() {}');
  assert.equal(result.ok, false);
  assert.equal(result.diagnostics.at(-1).code, 'SDK_IR_COUNT');
  assert.equal(reads, 0);
});

test('[mock-abi] compiler diagnostics -> ok:false, no wasm, structured location', async () => {
  const c = await sdk.createCjcBrowserCompiler({ backend: createMockBackend(), flags: 'none' });
  const r = await c.compile('main() { __SYNTAX_ERROR__ }');
  assert.equal(r.ok, false);
  assert.equal(r.wasmBytes, null);
  assert.deepEqual(r.diagnostics.find(d => d.severity === 'error'), { severity: 'error', file: 'main.cj', line: 1, column: 1, code: 'E0001', message: 'unclosed delimiter' });
});

test('[mock-abi] bad input / compiler crash / corrupt output become diagnostics, never exceptions', async () => {
  const c = await sdk.createCjcBrowserCompiler({ backend: createMockBackend() });
  const r1 = await c.compile({ 'x.txt': 'nope' });
  assert.equal(r1.ok, false); assert.equal(r1.diagnostics.at(-1).code, 'BAD_SOURCE');
  const r2 = await c.compile('main(){}', { optLevel: 'O9' });
  assert.equal(r2.ok, false); assert.equal(r2.diagnostics.at(-1).code, 'BAD_OPTION');
  const crash = await sdk.createCjcBrowserCompiler({ backend: createMockBackend({ failCompileWith: 'out of memory' }) });
  const r3 = await crash.compile('main(){}');
  assert.equal(r3.ok, false); assert.equal(r3.diagnostics.at(-1).code, 'COMPILER_CRASH'); assert.match(r3.diagnostics.at(-1).message, /out of memory/);
  const corrupt = await sdk.createCjcBrowserCompiler({ backend: createMockBackend({ corruptWasm: true }) });
  const r4 = await corrupt.compile('main(){}');
  assert.equal(r4.ok, false); assert.equal(r4.diagnostics.at(-1).code, 'SDK_INVALID_WASM');
});

test('[mock-abi] unsupported engine flags: compile() warns, compileAndRun() drops, onUnsupportedFlag:"error" refuses', async () => {
  const c = await sdk.createCjcBrowserCompiler({ backend: createMockBackend(), flags: ['wideArithmetic', 'tailCall'] });
  c.features.wideArithmetic = false;   // simulate an engine without wide-arithmetic (Node 23 really lacks it)
  c.features.tailCall = true;
  const warn = await c.compile('main(){}');
  assert.equal(warn.ok, true);
  assert.ok(warn.diagnostics.some(d => d.code === 'SDK_FLAG_UNSUPPORTED' && /--wasm-wide-arithmetic/.test(d.message)));
  assert.equal(warn.flags.wideArithmetic, true);
  const run = await c.compileAndRun('main(){}');
  assert.ok(run.diagnostics.some(d => d.code === 'SDK_FLAG_DROPPED'));
  assert.equal(run.flags.wideArithmetic, false);
  assert.equal(run.flags.tailCall, true);
  assert.ok(!run.stats.args.includes('--wasm-wide-arithmetic'));
  const strict = await c.compile('main(){}', { onUnsupportedFlag: 'error' });
  assert.equal(strict.ok, false);
  assert.equal(strict.diagnostics.at(-1).code, 'FEATURE_UNAVAILABLE');
});

test('[mock-abi] requireFlags fails fast with an actionable CjcFeatureError', async () => {
  const realValidate = WebAssembly.validate;
  try {
    // Control arm: with the real engine, requiring tail calls (supported on Node 22+) succeeds.
    await sdk.createCjcBrowserCompiler({ backend: createMockBackend(), requireFlags: ['tailCall'] });
    // Treatment: engine claims nothing is valid -> must reject and name the flag + how to enable it.
    WebAssembly.validate = () => false;
    await assert.rejects(sdk.createCjcBrowserCompiler({ backend: createMockBackend(), requireFlags: ['tailCall', 'fp16'] }), e => {
      assert.ok(e instanceof sdk.CjcFeatureError);
      assert.deepEqual(e.missing.map(m => m.flag).sort(), ['--wasm-fp16', '--wasm-tail-call']);
      assert.match(e.message, /--wasm-fp16/);
      return true;
    });
  } finally { WebAssembly.validate = realValidate; }
});

test('[mock-abi] compileAndRun: exe + dylib through the real generated glue', async () => {
  const c = await sdk.createCjcBrowserCompiler({ backend: createMockBackend(), flags: 'none' });
  const exe = await c.compileAndRun('main() {}');
  assert.equal(exe.ok, true);
  assert.equal(exe.stdout, 'hello from fixture\n你\n');
  assert.equal(exe.exitCode, 0);
  const lib = await c.compileAndRun('package p\n@JSExport public func add(a: Int32, b: Int32): Int32 { a + b }', { outputType: 'dylib', calls: [{ fn: 'add', args: [20, 22] }] });
  assert.equal(lib.ok, true);
  assert.deepEqual(lib.results, [42]);
  const keep = await c.compileAndRun('package p\n@JSExport public func add(a: Int32, b: Int32): Int32 { a + b }', { outputType: 'dylib', keepAlive: true });
  assert.equal(keep.exports.add(1, 2), 3);
  keep.exports.dispose();
  const failed = await c.compileAndRun('main() { __SYNTAX_ERROR__ }');
  assert.equal(failed.ok, false); assert.equal(failed.run, null);
});

test('[mock-abi] Design B-Split two-module pipeline: cjc-frontend (.ll) + VFS (.a) -> llvm-wasm-backend -> run', async () => {
  const { FIXTURES } = await import('./lib/glue_fixture.mjs');
  const fx = FIXTURES.exe_hello();
  const seenLink = [];
  const frontendBackend = {
    version: () => JSON.stringify({ abi: 1, name: 'cjc-frontend-ll', target: 'wasm32-js', flags: {} }),
    vfsWrite() {},
    compile(reqJson) {
      const req = JSON.parse(reqJson);
      assert.equal(req.backendMode, 'llvm');
      return JSON.stringify({
        ok: true,
        diagnostics: [],
        outputType: 'exe',
        irFiles: [{ name: 'main.ll', content: 'target triple = "wasm32-unknown-unknown"\ndefine void @_start() { ret void }\n' },
          { name: 'helper.ll', content: 'define void @helper() { ret void }\n' }],
        ldArgs: ['--export=_start'],
        jsGlue: fx.glue,
        stats: { frontendMs: 2, irFileCount: 2 },
      });
    },
    takeArtifact() { throw new Error('should not call takeArtifact when irFiles is returned'); },
  };
  const llvmBackend = {
    async compileAndLink(req) {
      seenLink.push(req);
      return { ok: true, wasmBytes: fx.wasm, stderr: '', stats: { optMs: 3, linkMs: 4 } };
    },
  };
  const vfs = new sdk.VirtualFileSystem();
  vfs.writeFile('/sdk/lib/wasm32_js_cjnative/libcangjie-std-core.a', new Uint8Array([0x21, 0x3c, 0x61, 0x72, 0x63, 0x68, 0x3e, 0x0a]));
  const c = await sdk.createCjcBrowserCompiler({ backend: frontendBackend, llvmBackend, backendMode: 'llvm', vfs, flags: 'none' });
  assert.equal(c.describe().hasLlvmBackend, true);
  assert.equal(c.describe().backendMode, 'llvm');
  const res = await c.compileAndRun('main() {}');
  assert.equal(res.ok, true);
  assert.equal(res.stdout, 'hello from fixture\n你\n');
  assert.equal(res.stats.pipeline, 'cjc-frontend+llvm-wasm');
  assert.equal(res.stats.frontendMs, 2);
  assert.ok(typeof res.stats.llvmMs === 'number' && res.stats.llvmMs >= 0);
  assert.ok(res.stats.compileMs >= res.stats.llvmMs);
  assert.equal(seenLink.length, 1);
  assert.deepEqual(seenLink[0].irFiles.map(file => file.name), ['main.ll', 'helper.ll']);
  assert.equal(seenLink[0].outputType, 'exe');
  assert.deepEqual(seenLink[0].ldArgs, ['--export=_start']);
  assert.equal(seenLink[0].archiveFiles.length, 1);
  assert.equal(seenLink[0].archiveFiles[0].path, '/sdk/lib/wasm32_js_cjnative/libcangjie-std-core.a');

  // Verify llvmBackendUrl + llvmWasmUrl invokes createLlvmWasmBackend({ wasmUrl }) even when compileAndLink is also exported
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjc-llvm-url-'));
  try {
    fs.writeFileSync(path.join(dir, 'llvm-wasm-backend.mjs'), `
      export async function createLlvmWasmBackend(opts) {
        return { async compileAndLink(req) { return { ok: true, wasmBytes: new Uint8Array([0,0x61,0x73,0x6d,1,0,0,0]), stats: { receivedWasmUrl: opts.wasmUrl } }; } };
      }
      export async function compileAndLink() { throw new Error('must prefer createLlvmWasmBackend when llvmWasmUrl is passed'); }
    `);
    const srv = await startStaticServer(dir);
    try {
      const cUrl = await sdk.createCjcBrowserCompiler({
        backend: frontendBackend,
        llvmBackendUrl: srv.url + 'llvm-wasm-backend.mjs',
        llvmWasmUrl: srv.url + 'custom-llvm.wasm',
        backendMode: 'llvm',
        flags: 'none',
      });
      const rUrl = await cUrl.compile('main() {}');
      assert.equal(rUrl.ok, true);
      assert.equal(rUrl.stats.llvmStats.receivedWasmUrl, srv.url + 'custom-llvm.wasm');
      cUrl.dispose();
    } finally { await srv.close(); }
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }

  // Negative control 1: LLVM backend failure becomes LLVM_BACKEND_ERROR diagnostic
  const failingLlvm = { compileAndLink: async () => ({ ok: false, stderr: 'wasm-ld: error: undefined symbol: foo' }) };
  const cFail = await sdk.createCjcBrowserCompiler({ backend: frontendBackend, llvmBackend: failingLlvm, backendMode: 'llvm', flags: 'none' });
  const rFail = await cFail.compile('main() {}');
  assert.equal(rFail.ok, false);
  assert.equal(rFail.diagnostics.at(-1).code, 'LLVM_BACKEND_ERROR');
  assert.match(rFail.diagnostics.at(-1).message, /undefined symbol: foo/);

  // Negative control 2: frontend emits .ll but no llvmBackend configured -> SDK_NO_LLVM_BACKEND
  const cNoLlvm = await sdk.createCjcBrowserCompiler({ backend: frontendBackend, backendMode: 'llvm', flags: 'none' });
  const rNoLlvm = await cNoLlvm.compile('main() {}');
  assert.equal(rNoLlvm.ok, false);
  assert.equal(rNoLlvm.diagnostics.at(-1).code, 'SDK_NO_LLVM_BACKEND');
});

// ------------------------------------------------------------------ std asset manifest over real HTTP
test('loadAssetManifest: fetches over HTTP, verifies size + sha256, mounts under /sdk', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjc-assets-'));
  const a = Buffer.from('cjo-a-bytes'), b = Buffer.from('cjo-b-bytes-longer');
  fs.mkdirSync(path.join(dir, 'modules/wasm32_js_cjnative/std'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'modules/wasm32_js_cjnative/std.cjo'), a);
  fs.writeFileSync(path.join(dir, 'modules/wasm32_js_cjnative/std/core.cjo'), b);
  const sha = x => crypto.createHash('sha256').update(x).digest('hex');
  const manifest = { abi: 1, target: 'wasm32-js', files: [
    { path: 'modules/wasm32_js_cjnative/std.cjo', size: a.length, sha256: sha(a) },
    { path: 'modules/wasm32_js_cjnative/std/core.cjo', size: b.length, sha256: sha(b) },
  ] };
  fs.writeFileSync(path.join(dir, 'stdlib-manifest.json'), JSON.stringify(manifest));
  const server = await startStaticServer(dir);
  try {
    const vfs = new sdk.VirtualFileSystem();
    const progress = [];
    const r = await sdk.loadAssetManifest(vfs, server.url + 'stdlib-manifest.json', { onProgress: p => progress.push(p.loaded) });
    assert.equal(r.files, 2);
    assert.equal(vfs.readText('/sdk/modules/wasm32_js_cjnative/std.cjo'), 'cjo-a-bytes');
    assert.deepEqual(progress.sort(), [1, 2]);
    // end-to-end: the compiler receives the assets through vfsWrite
    const backend = createMockBackend();
    const c = await sdk.createCjcBrowserCompiler({ backend, stdlibManifestUrl: server.url + 'stdlib-manifest.json' });
    assert.deepEqual([...backend.vfs.keys()].sort(), ['/sdk/modules/wasm32_js_cjnative/std.cjo', '/sdk/modules/wasm32_js_cjnative/std/core.cjo']);
    assert.equal(c.describe().stdlibFiles, 2);
    // tampered asset -> hash mismatch is fatal (control: unverified load accepts it)
    manifest.files[1].sha256 = '0'.repeat(64);
    const bad = await startStaticServer(dir, { overrides: { '/stdlib-manifest.json': { headers: { 'content-type': 'application/json' }, body: JSON.stringify(manifest) } } });
    try {
      await assert.rejects(sdk.loadAssetManifest(new sdk.VirtualFileSystem(), bad.url + 'stdlib-manifest.json'), { code: 'ASSET_HASH' });
      await sdk.loadAssetManifest(new sdk.VirtualFileSystem(), bad.url + 'stdlib-manifest.json', { verify: false });
      manifest.files[1].size = 3;
      const sized = await startStaticServer(dir, { overrides: { '/stdlib-manifest.json': { headers: { 'content-type': 'application/json' }, body: JSON.stringify(manifest) } } });
      try { await assert.rejects(sdk.loadAssetManifest(new sdk.VirtualFileSystem(), sized.url + 'stdlib-manifest.json'), { code: 'ASSET_SIZE' }); } finally { await sized.close(); }
    } finally { await bad.close(); }
    await assert.rejects(sdk.loadAssetManifest(new sdk.VirtualFileSystem(), server.url + 'missing.json'), { code: 'ASSET_FETCH' });
  } finally { await server.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

// ------------------------------------------------------------------ real wasm32-js compiler module over HTTP
const stubDir = (() => { try { return buildAbiStub(); } catch (e) { console.error('abi stub build failed:', e.message); return null; } })();
const stubTest = (name, fn) => test(name, { skip: stubDir ? false : 'no native wasm32-js cjc available to build the ABI stub' }, fn);

stubTest('[abi-stub wasm over HTTP] cjc-compiler.wasm is fetched, compiled with compileStreaming, and speaks ABI v1', async () => {
  const server = await startStaticServer(stubDir);
  const streaming = [];
  const orig = WebAssembly.compileStreaming;
  WebAssembly.compileStreaming = function (...a) { streaming.push(true); return orig.apply(this, a); };
  try {
    const c = await sdk.createCjcBrowserCompiler({ wasmUrl: server.url + 'cjc-compiler.wasm', flags: 'none' });
    assert.equal(c.info.name, 'abi-stub');
    assert.equal(streaming.length, 1, 'WebAssembly.compileStreaming must be used for application/wasm responses');
    assert.ok(server.requests.some(r => r.path === '/cjc-compiler.wasm') && server.requests.some(r => r.path === '/cjc-compiler.mjs'));
    // bytes survive the JS <-> Cangjie boundary intact (stub reports size + checksum computed inside wasm)
    c.vfs.writeFile('/sdk/a.bin', new Uint8Array([1, 2, 3, 250, 255, 0, 7]));
    c.vfs.writeFile('/sdk/b.txt', 'héllo');
    await c.syncVfs();
    const listing = c.vfsList('/sdk');
    let sum = 0; for (const b of [1, 2, 3, 250, 255, 0, 7]) sum = (sum * 31 + b) % 1000000007;
    assert.equal(listing, `/sdk/a.bin:7:${sum};/sdk/b.txt:6:${[...Buffer.from('héllo')].reduce((s, b) => (s * 31 + b) % 1000000007, 0)};`);
    // compile() round trip: diagnostics come back structured; success returns the artifact bytes
    const bad = await c.compile('main() { __SYNTAX_ERROR__ }');
    assert.equal(bad.ok, false);
    assert.equal(bad.diagnostics.at(-1).message, 'stub diagnostic');
    const good = await c.compile('main() {}');
    assert.equal(good.ok, true);
    assert.deepEqual([...good.wasmBytes], [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]);
    assert.equal(good.jsGlue, null);
    const run = await c.compileAndRun('main() {}');
    assert.equal(run.ok, false);
    assert.equal(run.diagnostics.at(-1).code, 'SDK_NO_GLUE');
    c.dispose();
  } finally { WebAssembly.compileStreaming = orig; await server.close(); }
});

stubTest('[abi-stub wasm over HTTP] wrong MIME type falls back to buffered compilation; 404 and non-wasm are clear errors', async () => {
  const wasm = fs.readFileSync(path.join(stubDir, 'cjc-compiler.wasm'));
  const server = await startStaticServer(stubDir, { overrides: { '/octet/cjc-compiler.wasm': { headers: { 'content-type': 'application/octet-stream' }, body: wasm } } });
  try {
    // octet-stream: glue skips compileStreaming and uses WebAssembly.compile(arrayBuffer) -> still works
    const mjsSrc = fs.readFileSync(path.join(stubDir, 'cjc-compiler.mjs'), 'utf8');
    const c = await sdk.createCjcBrowserCompiler({ wasmUrl: server.url + 'octet/cjc-compiler.wasm', glueSource: mjsSrc, flags: 'none' });
    assert.equal(c.info.name, 'abi-stub');
    await assert.rejects(sdk.createCjcBrowserCompiler({ wasmUrl: server.url + 'nope/cjc-compiler.wasm', glueSource: mjsSrc }), { code: 'COMPILER_FETCH' });
    const junk = await startStaticServer(stubDir, { overrides: { '/cjc-compiler.wasm': { headers: { 'content-type': 'application/wasm' }, body: 'this is not wasm' } } });
    try { await assert.rejects(sdk.createCjcBrowserCompiler({ wasmUrl: junk.url + 'cjc-compiler.wasm', glueSource: mjsSrc }), { code: 'COMPILER_LOAD' }); } finally { await junk.close(); }
  } finally { await server.close(); }
});

stubTest('[abi-stub wasm] a compiler wasm that lacks the ABI surface is rejected with ABI_MISMATCH', async () => {
  // Control: the dylib_math fixture glue exports add/mul/say but not version/compile/takeArtifact.
  const { FIXTURES } = await import('./lib/glue_fixture.mjs');
  const fx = FIXTURES.dylib_math();
  await assert.rejects(sdk.createCjcBrowserCompiler({ wasmBytes: fx.wasm, glueSource: fx.glue }), { code: 'ABI_MISMATCH' });
});

test('[mock-abi] threads follow the flags the compiler reports', async () => {
  const create = async (threads, options) => {
    const backend = createMockBackend({ flagsBuiltWith: threads === undefined ? {} : { threads } });
    const c = await sdk.createCjcBrowserCompiler({ backend, ...options });
    Object.assign(c.features, { sharedArrayBuffer: true, crossOriginIsolated: true });
    return { c, backend };
  };
  for (const threads of [undefined, true]) {
    const { c, backend } = await create(threads);
    assert.equal((await c.compile('main(){}')).flags.threads, true);
    assert.equal(backend.calls.compile[0].flags.threads, true);
  }
  const { c, backend } = await create(false);
  const all = await c.compile('main(){}');
  assert.equal(all.ok, true);
  assert.equal(all.flags.threads, false);
  assert.equal(backend.calls.compile[0].flags.threads, false);
  assert.ok(!backend.calls.compile[0].args.includes('--wasm-threads'));
  assert.ok(!all.diagnostics.some(d => /wasm-threads/.test(d.message)));

  const explicit = await c.compile('main(){}', { flags: ['threads'] });
  assert.equal(explicit.ok, false);
  assert.equal(explicit.diagnostics.at(-1).code, 'FEATURE_UNAVAILABLE');
  assert.match(explicit.diagnostics.at(-1).message, /--wasm-threads/);
  assert.equal(backend.calls.compile.length, 1);
  const dropped = await c.compile('main(){}', { flags: ['threads'], onUnsupportedFlag: 'drop' });
  assert.equal(dropped.ok, true);
  assert.ok(dropped.diagnostics.some(d => d.code === 'SDK_FLAG_DROPPED' && /--wasm-threads/.test(d.message)));
});

test('[mock-abi] linked modules must not import WASI', async () => {
  const name = s => [s.length, ...new TextEncoder().encode(s)];
  const section = (id, body) => [id, body.length, ...body];
  const importing = module => new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
    ...section(1, [1, 0x60, 0, 0]), ...section(2, [1, ...name(module), ...name('f'), 0, 0])]);
  const backend = {
    version: () => JSON.stringify({ abi: 1, name: 'cjc-frontend-ll', flags: {} }),
    vfsWrite() {},
    compile: () => JSON.stringify({ ok: true, diagnostics: [], irFiles: [{ name: 'main.ll', content: '' }], jsGlue: '' }),
    takeArtifact() { return null; },
  };
  const compile = async module => {
    const llvmBackend = { compileAndLink: async () => ({ ok: true, wasmBytes: importing(module) }) };
    return (await sdk.createCjcBrowserCompiler({ backend, llvmBackend, backendMode: 'llvm', flags: 'none' })).compile('main(){}');
  };
  for (const module of ['wasi_snapshot_preview1', 'wasi_unstable', 'wasi', 'wasi:io/streams@0.2.0']) {
    const r = await compile(module);
    assert.equal(r.ok, false, module);
    assert.equal(r.wasmBytes, null);
    assert.ok(r.diagnostics.some(d => d.code === 'SDK_WASI_IMPORT' && d.message.includes(module + '.f')));
  }
  for (const module of ['cj', 'env', './wasi.mjs']) assert.equal((await compile(module)).ok, true, module);
});
