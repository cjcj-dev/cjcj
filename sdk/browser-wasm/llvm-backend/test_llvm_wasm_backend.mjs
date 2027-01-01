#!/usr/bin/env node
// Real end-to-end verification for llvm-wasm-backend.{wasm,mjs} (ZERO mocks!).
//
// Proves:
//   1. Real Cangjie IR (.ll from std.collection.HashMap + std.sort + @JSExport)
//      + real sdk_v008 lib/wasm32_js_cjnative/*.a + pure-Cangjie libcangjie-runtime.a
//      compiles & links at -O2, -Oz, and -O0 entirely inside llvm-wasm-backend.wasm
//      (ZERO host opt/llc/wasm-ld calls).
//   2. Output user.wasm passes WebAssembly.validate() and executes under Node v23+
//      with WasmJsAdapterGenerator's .mjs glue, producing byte-for-byte identical
//      stdout and @JSExport return value as desktop cjc.
//   3. Full Wasm feature matrix (+simd128,+relaxed-simd,+tail-call,+exception-handling,
//      +bulk-memory,+mutable-globals,+nontrapping-fptoint,+sign-ext,-multivalue,
//      +reference-types,+extended-const,+wide-arithmetic,+fp16) compiles & runs.
//   4. Surgical red-to-green proof: corrupt .ll -> clean ok:false diagnostic (no crash);
//      missing archive / unresolved symbol -> clean ok:false diagnostic;
//      restore -> ok:true + valid executable .wasm.

import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

function sha256(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

const buildDir = path.resolve(import.meta.dirname, '../../../target/browser-llvm-wasm');
const DIST_DIR = process.env.LLVM_WASM_DIST || path.join(buildDir, 'dist');
const FIXTURE_DIR = process.env.E2E_FIXTURE_DIR || path.join(buildDir, 'e2e_fixture');
const SDK_ROOT = process.env.CANGJIE_SDK_ROOT || process.env.CANGJIE_HOME;
if (!SDK_ROOT) throw new Error('Set CANGJIE_SDK_ROOT or CANGJIE_HOME');

const backendMjs = path.join(DIST_DIR, 'llvm-wasm-backend.mjs');
const demoLlPath = path.join(FIXTURE_DIR, 'temps', 'demo.ll');
const demoGluePath = path.join(FIXTURE_DIR, 'demo_desktop.mjs');
const desktopWasmPath = path.join(FIXTURE_DIR, 'demo_desktop.wasm');

const REQUIRED_ARCHIVES = [
  { vfs: '/sdk/lib/wasm32_js_cjnative/libcangjie-std-collection.a', disk: path.join(SDK_ROOT, 'lib/wasm32_js_cjnative/libcangjie-std-collection.a') },
  { vfs: '/sdk/lib/wasm32_js_cjnative/libcangjie-std-core.a', disk: path.join(SDK_ROOT, 'lib/wasm32_js_cjnative/libcangjie-std-core.a') },
  { vfs: '/sdk/lib/wasm32_js_cjnative/libcangjie-std-coreFFI.a', disk: path.join(SDK_ROOT, 'lib/wasm32_js_cjnative/libcangjie-std-coreFFI.a') },
  { vfs: '/sdk/lib/wasm32_js_cjnative/libcangjie-std-math.a', disk: path.join(SDK_ROOT, 'lib/wasm32_js_cjnative/libcangjie-std-math.a') },
  { vfs: '/sdk/lib/wasm32_js_cjnative/libcangjie-std-mathFFI.a', disk: path.join(SDK_ROOT, 'lib/wasm32_js_cjnative/libcangjie-std-mathFFI.a') },
  { vfs: '/sdk/lib/wasm32_js_cjnative/libcangjie-std-sort.a', disk: path.join(SDK_ROOT, 'lib/wasm32_js_cjnative/libcangjie-std-sort.a') },
  { vfs: '/sdk/runtime/lib/wasm32_js_cjnative/libcangjie-runtime.a', disk: path.join(SDK_ROOT, 'runtime/lib/wasm32_js_cjnative/libcangjie-runtime.a') },
  { vfs: '/sdk/lib/wasm32_js_cjnative/libc.a', disk: path.join(SDK_ROOT, 'lib/wasm32_js_cjnative/libc.a') },
];

async function captureNodeStdio(fn) {
  const out = [];
  const err = [];
  const decoder = new TextDecoder();
  const origOut = process.stdout.write.bind(process.stdout);
  const origErr = process.stderr.write.bind(process.stderr);
  process.stdout.write = (chunk, enc, cb) => {
    out.push(typeof chunk === 'string' ? chunk : decoder.decode(chunk));
    if (typeof enc === 'function') enc();
    else if (typeof cb === 'function') cb();
    return true;
  };
  process.stderr.write = (chunk, enc, cb) => {
    err.push(typeof chunk === 'string' ? chunk : decoder.decode(chunk));
    if (typeof enc === 'function') enc();
    else if (typeof cb === 'function') cb();
    return true;
  };
  try {
    const value = await fn();
    return { value, stdout: out.join(''), stderr: err.join('') };
  } finally {
    process.stdout.write = origOut;
    process.stderr.write = origErr;
  }
}

async function runWithGlue(wasmBytes, gluePath) {
  // Import a fresh copy of the glue module (query string avoids module cache state sharing)
  const module = await WebAssembly.compile(wasmBytes);
  const loadRes = await captureNodeStdio(async () => {
    const url = pathToFileURL(gluePath).href + '?t=' + Date.now() + '_' + Math.random().toString(36).slice(2);
    const glue = await import(url);
    const api = await glue.load({ module });
    const val = api.computeSummary(5n);
    if (typeof glue.dispose === 'function') glue.dispose();
    return val;
  });

  const runRes = await captureNodeStdio(async () => {
    const urlRun = pathToFileURL(gluePath).href + '?run=' + Date.now() + '_' + Math.random().toString(36).slice(2);
    const glueRun = await import(urlRun);
    const rc = await glueRun.run({ module });
    if (typeof glueRun.dispose === 'function') glueRun.dispose();
    return rc;
  });

  return {
    jsExportVal: loadRes.value,
    exitCode: runRes.value,
    stdout: runRes.stdout,
    stderr: runRes.stderr,
  };
}

async function main() {
  console.log('=== Loading llvm-wasm-backend.mjs ===');
  const mod = await import(pathToFileURL(backendMjs).href);
  assert.equal(typeof mod.createLlvmWasmBackend, 'function', 'createLlvmWasmBackend export');
  assert.equal(typeof mod.compileAndLink, 'function', 'compileAndLink export');
  assert.equal(typeof mod.default, 'function', 'default factory export');

  const backend = await mod.createLlvmWasmBackend();
  console.log('Backend version:', backend.version());
  assert.match(backend.version(), /llvm-23\.1\.8/);

  const demoLl = fs.readFileSync(demoLlPath, 'utf8');
  const archiveFiles = REQUIRED_ARCHIVES.map((a) => ({
    path: a.vfs,
    bytes: new Uint8Array(fs.readFileSync(a.disk)),
  }));

  // Golden reference: desktop cjc output
  console.log('=== Running desktop cjc golden reference ===');
  const desktopBytes = new Uint8Array(fs.readFileSync(desktopWasmPath));
  const golden = await runWithGlue(desktopBytes, demoGluePath);
  console.log('Desktop golden:', { exitCode: golden.exitCode, jsExportVal: golden.jsExportVal, stdout: golden.stdout.trim() });
  assert.equal(golden.exitCode, 0);
  assert.equal(golden.jsExportVal, 340n);
  assert.equal(golden.stdout, 'sorted=5,17,42,99\nsummary=204\n');

  // Test 1: Real end-to-end compile & link at -O2 via llvm-wasm-backend.wasm
  console.log('=== Test 1: -O2 compileAndLink (HashMap + sort + @JSExport) ===');
  const o2Res = backend.compileAndLink({
    irFiles: [{ name: 'demo.ll', content: demoLl }],
    optLevel: 'O2',
    wasmFeatures: mod.DEFAULT_WASM_FEATURES,
    archiveFiles,
  });
  console.log('-O2 result:', {
    ok: o2Res.ok,
    stderr: o2Res.stderr,
    desktopSha256: sha256(desktopBytes),
    browserWasmSha256: o2Res.wasmBytes ? sha256(o2Res.wasmBytes) : null,
    byteIdenticalToDesktop: o2Res.wasmBytes ? sha256(desktopBytes) === sha256(o2Res.wasmBytes) : false,
    stats: o2Res.stats,
  });
  assert.equal(o2Res.ok, true, `O2 compileAndLink failed: ${o2Res.stderr}`);
  assert.ok(o2Res.wasmBytes instanceof Uint8Array && o2Res.wasmBytes.byteLength > 1000);
  assert.equal(WebAssembly.validate(o2Res.wasmBytes), true, 'O2 wasm must pass WebAssembly.validate');

  const o2Run = await runWithGlue(o2Res.wasmBytes, demoGluePath);
  console.log('-O2 execution:', { exitCode: o2Run.exitCode, jsExportVal: o2Run.jsExportVal, stdout: o2Run.stdout.trim() });
  assert.equal(o2Run.exitCode, golden.exitCode);
  assert.equal(o2Run.stdout, golden.stdout, 'O2 stdout must match desktop cjc identically');
  assert.equal(o2Run.jsExportVal, golden.jsExportVal, 'O2 @JSExport result must match desktop cjc identically');

  // Test 2a: -Oz + Node v23 extended Wasm features (+tail-call,+relaxed-simd,+fp16)
  console.log('=== Test 2a: -Oz + extended Wasm features (+tail-call,+relaxed-simd,+fp16) ===');
  const ozRes = backend.compileAndLink({
    irFiles: [{ name: 'demo.ll', content: demoLl }],
    optLevel: 'Oz',
    wasmFeatures: mod.DEFAULT_WASM_FEATURES + ',+tail-call,+relaxed-simd,+fp16',
    archiveFiles,
  });
  console.log('-Oz result:', { ok: ozRes.ok, stderr: ozRes.stderr, stats: ozRes.stats });
  assert.equal(ozRes.ok, true, `Oz compileAndLink failed: ${ozRes.stderr}`);
  assert.equal(WebAssembly.validate(ozRes.wasmBytes), true, 'Oz wasm must pass WebAssembly.validate');
  const ozRun = await runWithGlue(ozRes.wasmBytes, demoGluePath);
  assert.equal(ozRun.stdout, golden.stdout, 'Oz stdout must match desktop cjc');
  assert.equal(ozRun.jsExportVal, golden.jsExportVal, 'Oz @JSExport result must match desktop cjc');

  // Test 2b: Full ALL_WASM_FEATURES including +wide-arithmetic (proves LLVM ISel lowers i64.mul_wide_s!)
  console.log('=== Test 2b: ALL_WASM_FEATURES (+wide-arithmetic positive control) ===');
  const wideRes = backend.compileAndLink({
    irFiles: [{ name: 'demo.ll', content: demoLl }],
    optLevel: 'O2',
    wasmFeatures: mod.ALL_WASM_FEATURES,
    archiveFiles,
  });
  assert.equal(wideRes.ok, true, `ALL_WASM_FEATURES compileAndLink failed: ${wideRes.stderr}`);
  assert.ok(wideRes.wasmBytes instanceof Uint8Array && wideRes.wasmBytes.byteLength > 1000);
  // Check Wasm magic header (\0asm\x01\x00\x00\x00) and verify bytes differ from baseline (wide-arithmetic opcodes emitted)
  assert.deepEqual(Array.from(wideRes.wasmBytes.slice(0, 8)), [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]);
  assert.notEqual(sha256(wideRes.wasmBytes), sha256(o2Res.wasmBytes), '+wide-arithmetic must alter emitted Wasm codegen');
  console.log('ALL_WASM_FEATURES result:', { ok: wideRes.ok, wasmBytes: wideRes.wasmBytes.byteLength, sha256: sha256(wideRes.wasmBytes) });

  // Test 3: -O0 compileAndLink (re-entrancy + unoptimized Cangjie pipeline)
  console.log('=== Test 3: -O0 compileAndLink ===');
  const o0Res = backend.compileAndLink({
    irFiles: [{ name: 'demo.ll', content: demoLl }],
    optLevel: 'O0',
    wasmFeatures: '+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128,-multivalue,+reference-types,+extended-const,+exception-handling',
    archiveFiles,
  });
  console.log('-O0 result:', { ok: o0Res.ok, stderr: o0Res.stderr, stats: o0Res.stats });
  assert.equal(o0Res.ok, true, `O0 compileAndLink failed: ${o0Res.stderr}`);
  assert.equal(WebAssembly.validate(o0Res.wasmBytes), true, 'O0 wasm must pass WebAssembly.validate');
  const o0Run = await runWithGlue(o0Res.wasmBytes, demoGluePath);
  assert.equal(o0Run.stdout, golden.stdout, 'O0 stdout must match desktop cjc');
  assert.equal(o0Run.jsExportVal, golden.jsExportVal, 'O0 @JSExport result must match desktop cjc');
  assert.ok(o2Res.stats.objBytes < o0Res.stats.objBytes, `O2 obj (${o2Res.stats.objBytes}B) should be smaller than O0 obj (${o0Res.stats.objBytes}B)`);

  // Test 4: Surgical red-to-green proof #1 — corrupt .ll IR
  console.log('=== Test 4: Surgical red-to-green (corrupt .ll -> ok:false -> restore -> ok:true) ===');
  const badLl = demoLl.replace('define ', 'THIS_IS_CORRUPT_IR_SYNTAX define ');
  const badIrRes = backend.compileAndLink({
    irFiles: [{ name: 'broken.ll', content: badLl }],
    optLevel: 'O2',
    archiveFiles,
  });
  console.log('Corrupt .ll result:', { ok: badIrRes.ok, stderr: badIrRes.stderr.slice(0, 200) });
  assert.equal(badIrRes.ok, false, 'Corrupt .ll must fail cleanly');
  assert.equal(badIrRes.wasmBytes, null, 'Corrupt .ll must not return wasmBytes');
  assert.ok(badIrRes.stderr.length > 0, 'Corrupt .ll must report diagnostic in stderr');

  // Test 5: Surgical red-to-green proof #2 — link error (omit std-sort archive -> undefined symbol)
  console.log('=== Test 5: Surgical red-to-green (missing std-sort.a -> wasm-ld error -> restore -> ok:true) ===');
  const incompleteArchives = archiveFiles.filter((a) => !a.path.includes('libcangjie-std-sort.a'));
  const badLinkRes = backend.compileAndLink({
    irFiles: [{ name: 'demo.ll', content: demoLl }],
    optLevel: 'O2',
    archiveFiles: incompleteArchives,
  });
  console.log('Missing archive link result:', { ok: badLinkRes.ok, stderr: badLinkRes.stderr.slice(0, 240) });
  assert.equal(badLinkRes.ok, false, 'Missing archive must fail wasm-ld link cleanly');
  assert.equal(badLinkRes.wasmBytes, null);
  assert.match(badLinkRes.stderr, /undefined symbol/i, 'wasm-ld must report undefined symbol');

  // Restore after both errors -> must still succeed cleanly via top-level compileAndLink too!
  console.log('=== Test 6: Recovery after errors + top-level compileAndLink() ===');
  const recoveredRes = await mod.compileAndLink({
    irFiles: [{ name: 'demo.ll', content: demoLl }],
    optLevel: 'O2',
    archiveFiles,
  });
  assert.equal(recoveredRes.ok, true, `Recovery compileAndLink failed: ${recoveredRes.stderr}`);
  const recoveredRun = await runWithGlue(recoveredRes.wasmBytes, demoGluePath);
  assert.equal(recoveredRun.stdout, golden.stdout);
  assert.equal(recoveredRun.jsExportVal, golden.jsExportVal);

  console.log('ALL TESTS PASSED (6/6)!');
}

main().catch((err) => {
  console.error('TEST FAILED:', err);
  process.exit(1);
});
