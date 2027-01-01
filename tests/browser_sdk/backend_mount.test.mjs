import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

test('successive links see changes inside an archive at the same path', () => {
  const files = new Map();
  const FS = {
    mkdir() {},
    analyzePath: path => ({ exists: files.has(path) }),
    readFile: path => files.get(path).slice(),
    writeFile: (path, bytes) => files.set(path, Uint8Array.from(bytes)),
    unlink: path => files.delete(path),
    rmdir() {},
  };
  const Module = {};
  const post = new URL('../../sdk/browser-wasm/llvm-backend/llvm_wasm_post.js', import.meta.url);
  vm.runInNewContext(readFileSync(post, 'utf8'), {
    Module, FS, TextEncoder, Uint8Array, _cj_llvm_wasm_init() {},
  });
  Module.linkObjects = args => {
    assert.ok(args.includes('/sdk/lib.a'));
    return { ok: true, wasmBytes: FS.readFile('/sdk/lib.a') };
  };
  const bytes = new Uint8Array([1, 2, 3]);
  const link = () => Module.compileAndLink({
    objectFiles: [{ bytes: new Uint8Array([0]) }],
    archiveFiles: [{ path: 'lib.a', bytes }],
  }).wasmBytes;
  assert.deepEqual(link(), bytes);
  bytes[1] = 99;
  assert.deepEqual(link(), bytes);
  files.delete('/sdk/lib.a');
  assert.deepEqual(link(), bytes);
});
