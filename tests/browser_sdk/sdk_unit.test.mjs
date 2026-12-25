import assert from 'node:assert/strict';
import test from 'node:test';
import * as sdk from '../../sdk/browser-wasm/js/cjc-browser-sdk.mjs';

const ALL_ON = { sharedArrayBuffer: true, crossOriginIsolated: true };

test('flag table mirrors packages/option/src/Options.cj wasm flags', async () => {
  const fs = await import('node:fs');
  const options = fs.readFileSync(new URL('../../packages/option/src/Options.cj', import.meta.url), 'utf8');
  for (const def of sdk.FLAG_TABLE) {
    assert.match(options, new RegExp(`OptionDefinition\\("${def.cli}"`), `${def.cli} must be a real cjc option`);
  }
  assert.equal(sdk.FLAG_TABLE.length, 7);
});

test('resolveFlags("all") enables every flag; threads only when isolated', () => {
  const all = sdk.resolveFlags('all', ALL_ON);
  for (const k of sdk.ALL_FLAG_KEYS) assert.equal(all[k], true, k);
  const notIsolated = sdk.resolveFlags('all', { sharedArrayBuffer: true, crossOriginIsolated: false });
  assert.equal(notIsolated.threads, false);
  assert.equal(notIsolated.jspi, true);
  assert.deepEqual(Object.values(sdk.resolveFlags('none')), Array(7).fill(false));
});

test('stackSwitching implies jspi; unknown flags are rejected', () => {
  const f = sdk.resolveFlags(['stackSwitching']);
  assert.equal(f.jspi, true);
  assert.equal(f.stackSwitching, true);
  assert.throws(() => sdk.resolveFlags(['nope']), { code: 'BAD_FLAG' });
  assert.throws(() => sdk.resolveFlags({ nope: true }), { code: 'BAD_FLAG' });
  assert.throws(() => sdk.resolveFlags(42), { code: 'BAD_FLAG' });
});

test('buildCjcArgs: canonical argv with --experimental only for stack-switching', () => {
  const all = sdk.buildCjcArgs({ flags: sdk.resolveFlags('all', ALL_ON), optLevel: 'O2', outputType: 'exe' });
  assert.deepEqual(all, ['--target=wasm32-js', '--output-type=exe', '-O2', '--experimental', '--wasm-jspi', '--wasm-stack-switching',
    '--wasm-wide-arithmetic', '--wasm-fp16', '--wasm-tail-call', '--wasm-relaxed-simd', '--wasm-threads']);
  const none = sdk.buildCjcArgs({ flags: sdk.resolveFlags('none'), optLevel: 'O0', outputType: 'dylib' });
  assert.deepEqual(none, ['--target=wasm32-js', '--output-type=dylib', '-O0']);
  assert.ok(!sdk.buildCjcArgs({ flags: sdk.resolveFlags(['fp16']) }).includes('--experimental'));
  assert.deepEqual(sdk.buildCjcArgs({ flags: sdk.resolveFlags('none'), jsAssets: ['host.mjs'] }).slice(-2), ['--wasm-js-asset', 'host.mjs']);
  assert.throws(() => sdk.buildCjcArgs({ optLevel: 'O9' }), { code: 'BAD_OPTION' });
  assert.throws(() => sdk.buildCjcArgs({ outputType: 'wat' }), { code: 'BAD_OPTION' });
});

test('flagsToLlvmFeatures maps FlagSet to LLVM 23 WebAssembly target features', () => {
  const all = sdk.flagsToLlvmFeatures(sdk.resolveFlags('all', ALL_ON));
  for (const feat of ['+simd128', '+bulk-memory', '+exception-handling', '+tail-call', '+relaxed-simd', '+wide-arithmetic', '+fp16', '+atomics']) {
    assert.ok(all.includes(feat), `expected ${feat} in ${all}`);
  }
  const minimal = sdk.flagsToLlvmFeatures(sdk.resolveFlags('none'));
  assert.ok(minimal.includes('+simd128') && !minimal.includes('+fp16') && !minimal.includes('+atomics'));
});

test('detectFeatures: positive and negative controls', () => {
  const f = sdk.detectFeatures();
  assert.equal(f.webAssembly, true);
  // positive controls: these are supported by the Node 22+/V8 12.x used in CI
  assert.equal(f.simd, true); assert.equal(f.bulkMemory, true); assert.equal(f.tailCall, true); assert.equal(f.exceptions, true);
  // negative control: an invalid encoding must not validate
  assert.equal(WebAssembly.validate(new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 10, 4, 1, 2, 0, 0x99])), false);
  // an engine without WebAssembly
  assert.deepEqual(sdk.detectFeatures({}), { webAssembly: false });
  // an engine with a stubbed WebAssembly whose validate() always says no
  const none = sdk.detectFeatures({ WebAssembly: { validate: () => false } });
  assert.equal(none.simd, false); assert.equal(none.jspi, false); assert.equal(none.wideArithmetic, false);
  // JSPI is API detection
  const jspi = sdk.detectFeatures({ WebAssembly: { validate: () => true, Suspending: function () {}, promising: () => {} } });
  assert.equal(jspi.jspi, true);
  assert.equal(jspi.wideArithmetic, true);
});

test('checkFlagSupport names the missing engine feature and how to enable it', () => {
  const features = { jspi: false, fp16: true, wideArithmetic: false, tailCall: true };
  const missing = sdk.checkFlagSupport(sdk.resolveFlags(['stackSwitching', 'fp16', 'wideArithmetic', 'tailCall']), features);
  assert.deepEqual(missing.map(m => m.key).sort(), ['jspi', 'stackSwitching', 'wideArithmetic']);
  assert.match(missing.find(m => m.key === 'jspi').help, /experimental-wasm-jspi/);
  assert.match(missing.find(m => m.key === 'wideArithmetic').help, /wide-arithmetic/);
  assert.deepEqual(sdk.checkFlagSupport(sdk.resolveFlags('none'), {}), []);
});

test('VirtualFileSystem: normalise, read/write, list, change tracking', () => {
  const v = new sdk.VirtualFileSystem();
  v.writeFile('/sdk/modules/std.cjo', new Uint8Array([1, 2, 3]));
  v.writeFile('work//a/../b.cj', 'main(){}');
  assert.deepEqual([...v.readFile('/sdk/modules/./std.cjo')], [1, 2, 3]);
  assert.equal(v.readText('/work/b.cj'), 'main(){}');
  assert.deepEqual(v.list('/sdk'), ['/sdk/modules/std.cjo']);
  assert.deepEqual(v.list('/'), ['/sdk/modules/std.cjo', '/work/b.cj']);
  assert.equal(v.size, 2); assert.equal(v.totalBytes, 3 + 8);
  assert.deepEqual(v.takeChanges(), { write: ['/sdk/modules/std.cjo', '/work/b.cj'], remove: [] });
  assert.deepEqual(v.takeChanges(), { write: [], remove: [] });
  assert.equal(v.remove('/work/b.cj'), true);
  assert.equal(v.remove('/work/b.cj'), false);
  assert.deepEqual(v.takeChanges(), { write: [], remove: ['/work/b.cj'] });
  assert.throws(() => v.readFile('/nope'), { code: 'ENOENT' });
  assert.throws(() => v.writeFile('../../etc/passwd', 'x'), { code: 'BAD_PATH' });
  assert.throws(() => v.writeFile('', 'x'), { code: 'BAD_PATH' });
  // data is copied: later mutation of the caller's buffer must not leak in
  const src = new Uint8Array([9, 9]); v.writeFile('/c', src); src[0] = 0;
  assert.equal(v.readFile('/c')[0], 9);
});

test('normalizeSources / inferOutputType', () => {
  assert.deepEqual(sdk.normalizeSources('main(){}'), [{ path: 'main.cj', content: 'main(){}' }]);
  assert.deepEqual(sdk.normalizeSources({ 'src/a.cj': 'x', 'b.cj': 'y' }).map(f => f.path), ['src/a.cj', 'b.cj']);
  assert.throws(() => sdk.normalizeSources([]), { code: 'BAD_SOURCE' });
  assert.throws(() => sdk.normalizeSources({ 'a.txt': 'x' }), { code: 'BAD_SOURCE' });
  assert.throws(() => sdk.normalizeSources([{ path: 'a.cj', content: 'x' }, { path: './a.cj', content: 'y' }]), { code: 'BAD_SOURCE' });
  assert.throws(() => sdk.normalizeSources(7), { code: 'BAD_SOURCE' });
  assert.equal(sdk.inferOutputType(sdk.normalizeSources('main() { println(1) }')), 'exe');
  assert.equal(sdk.inferOutputType(sdk.normalizeSources('package p\n@JSExport public func f(): Int32 { 1 }')), 'dylib');
  // a `main(` inside a comment must not make a library an executable
  assert.equal(sdk.inferOutputType(sdk.normalizeSources('// main() {}\n/* main() */\n@JSExport public func f(): Int32 { 1 }')), 'dylib');
});

test('diagnostics: normalise + format', () => {
  const d = sdk.normalizeDiagnostic({ severity: 'weird', file: 'a.cj', line: 3, column: 7, message: 'boom', code: 'E1' });
  assert.deepEqual(d, { severity: 'error', file: 'a.cj', line: 3, column: 7, code: 'E1', message: 'boom' });
  assert.equal(sdk.formatDiagnostic(d), 'a.cj:3:7: error[E1]: boom');
  assert.equal(sdk.formatDiagnostic(sdk.normalizeDiagnostic({ message: 'x' })), 'error: x');
});

test('sha256Hex matches known vectors', async () => {
  assert.equal(await sdk.sha256Hex('abc'), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
  assert.equal(await sdk.sha256Hex(new Uint8Array(0)), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
  assert.equal(await sdk.sha256Hex('x', {}), null);
});
