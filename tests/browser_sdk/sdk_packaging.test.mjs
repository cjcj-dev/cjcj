import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import * as sdk from '../../sdk/browser-wasm/js/cjc-browser-sdk.mjs';
import { installBrowserGlobals, startStaticServer } from './lib/browser_env.mjs';
import { FIXTURES } from './lib/glue_fixture.mjs';
import { findNativeSdk } from './lib/native_oracle_backend.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, '../..');
const buildScript = path.join(repoRoot, 'scripts/build_browser_wasm_sdk.sh');
const playgroundJsPath = path.join(repoRoot, 'sdk/browser-wasm/playground/playground.mjs');
const playgroundHtmlPath = path.join(repoRoot, 'sdk/browser-wasm/playground/playground.html');

const restoreGlobals = installBrowserGlobals();
test.after(restoreGlobals);

function makeFakeElement(tag, id = '') {
  const listeners = new Map();
  const children = [];
  const el = {
    tagName: tag.toUpperCase(),
    id,
    className: '',
    title: '',
    type: '',
    value: '',
    checked: false,
    disabled: false,
    dataset: {},
    children,
    options: children,
    _text: '',
    get textContent() {
      if (children.length && !this._text) return children.map(c => (typeof c === 'string' ? c : c.textContent)).join(' ');
      return this._text;
    },
    set textContent(v) {
      this._text = String(v);
      children.length = 0;
    },
    appendChild(child) {
      children.push(child);
      return child;
    },
    append(...nodes) {
      for (const n of nodes) children.push(n);
    },
    addEventListener(ev, fn) {
      if (!listeners.has(ev)) listeners.set(ev, []);
      listeners.get(ev).push(fn);
    },
    dispatch(ev) {
      for (const fn of listeners.get(ev) ?? []) fn({ target: el });
    },
  };
  return el;
}

function makeFakePlaygroundDom() {
  const byId = new Map();
  const ids = [
    'status', 'backend-badge', 'engine-badges', 'sample', 'backend', 'opt',
    'flags', 'editor', 'mode-hint', 'output', 'exit-code', 'diagnostics',
    'diag-count', 'stats', 'runBtn', 'compileBtn', 'downloadBtn',
  ];
  for (const id of ids) byId.set(id, makeFakeElement(id === 'backend' || id === 'opt' || id === 'sample' ? 'select' : 'div', id));
  const backendEl = byId.get('backend');
  for (const [val, label] of [['auto', 'Auto'], ['llvm', 'LLVM -O2 (Full stdlib)'], ['fast', 'Fast (wasmemit -O0)']]) {
    const o = makeFakeElement('option');
    o.value = val; o.textContent = label;
    backendEl.appendChild(o);
  }
  backendEl.value = 'auto';
  const optEl = byId.get('opt');
  for (const val of ['O0', 'O2', 'Oz']) {
    const o = makeFakeElement('option');
    o.value = val; o.textContent = '-' + val;
    optEl.appendChild(o);
  }
  optEl.value = 'O2';
  return {
    byId,
    getElementById: id => byId.get(id) ?? null,
    createElement: tag => makeFakeElement(tag),
  };
}

test('playground.html and playground.mjs are pure browser ESM with dual-mode selectors, HashMap+sort sample, and zero node:* imports', async () => {
  const html = fs.readFileSync(playgroundHtmlPath, 'utf8');
  const js = fs.readFileSync(playgroundJsPath, 'utf8');
  assert.match(html, /<script\s+type="module"\s+src="\.\/playground\.mjs">/);
  assert.match(html, /<select\s+id="backend">/);
  assert.match(html, /<option\s+value="auto"[^>]*>Auto<\/option>/);
  assert.match(html, /<option\s+value="llvm"[^>]*>LLVM -O2 \(Full stdlib\)<\/option>/);
  assert.match(html, /<option\s+value="fast"[^>]*>Fast \(wasmemit -O0\)<\/option>/);
  assert.match(html, /<select\s+id="opt">/);
  assert.match(html, /value="O0"/);
  assert.match(html, /value="O2"/);
  assert.match(html, /value="Oz"/);

  const sdkJs = fs.readFileSync(path.join(repoRoot, 'sdk/browser-wasm/js/cjc-browser-sdk.mjs'), 'utf8');
  for (const [label, src] of [['cjc-browser-sdk.mjs', sdkJs], ['playground.mjs', js]]) {
    assert.doesNotMatch(src, /\b(?:from|import)\s*\(?\s*['"]node:/, `${label} must not import node:*`);
    assert.doesNotMatch(src, /\brequire\s*\(/, `${label} must not call require()`);
    assert.doesNotMatch(src, /\bprocess\.env\b/, `${label} must not reference process.env`);
  }
  assert.match(js, /createCjcBrowserCompiler/);
  assert.match(js, /compileAndRun/);

  // Dynamically import playground.mjs (with document temporarily hidden so it does not auto-mount)
  const savedDoc = globalThis.document;
  let pg;
  try {
    globalThis.document = undefined;
    pg = await import(pathToFileURL(playgroundJsPath).href);
  } finally {
    globalThis.document = savedDoc;
  }

  assert.deepEqual(pg.BACKEND_OPTIONS.map(b => b.value), ['auto', 'llvm', 'fast']);
  assert.deepEqual([...pg.OPT_OPTIONS], ['O0', 'O2', 'Oz']);
  const ids = pg.SAMPLES.map(s => s.id);
  for (const required of ['hello', 'hashmap_sort', 'fib', 'struct_gc', 'closures', 'jsexport', 'error']) {
    assert.ok(ids.includes(required), `missing sample '${required}'`);
  }
  const hm = pg.SAMPLES.find(s => s.id === 'hashmap_sort');
  assert.match(hm.code, /import std\.collection\.HashMap/);
  assert.match(hm.code, /import std\.sort\.\*/);
  assert.equal(hm.recommendedBackend, 'llvm');

  // Verify two-stage timing breakdown formatting for both LLVM and Fast pipelines
  const llvmTiming = pg.formatTimingBreakdown({
    stats: {
      pipeline: 'cjc-frontend+llvm-wasm',
      optLevel: 'O2',
      frontendMs: 142.4,
      llvmMs: 517.2,
      llvmStats: { optMs: 210.1, codegenMs: 180.4, linkMs: 126.7 },
      wasmSize: 1485437,
      sha256: 'abcdef0123456789',
      args: ['--target=wasm32-js', '--wasm-jspi', '--wasm-tail-call'],
    },
    run: { runMs: 18.6 },
  });
  assert.equal(llvmTiming.frontendMs, 142);
  assert.equal(llvmTiming.llvmMs, 517);
  assert.equal(llvmTiming.wasmBytes, 1485437);
  assert.equal(llvmTiming.executeMs, 19);
  assert.match(llvmTiming.summary, /Frontend: 142 ms/);
  assert.match(llvmTiming.summary, /LLVM\/wasm-ld: 517 ms \(opt 210 \/ cg 180 \/ ld 127 ms\)/);
  assert.match(llvmTiming.summary, /Output \.wasm: 1,485,437 bytes/);
  assert.match(llvmTiming.summary, /Execute: 19 ms/);

  const fastTiming = pg.formatTimingBreakdown({
    stats: { pipeline: 'single-wasm', optLevel: 'O0', frontendMs: 14.1, wasmSize: 2172 },
    run: { runMs: 2.4 },
  });
  assert.equal(fastTiming.llvmMs, null);
  assert.match(fastTiming.summary, /Frontend: 14 ms/);
  assert.match(fastTiming.summary, /LLVM\/wasm-ld: skipped \(fast\)/);
  assert.match(fastTiming.summary, /Output \.wasm: 2,172 bytes/);
  assert.match(fastTiming.summary, /Execute: 2 ms/);
});

test('mountPlayground boots over local HTTP, switches dual-mode backends/opt/samples, and renders live timing breakdown', async () => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'cjc-pg-http-'));
  const savedDoc = globalThis.document;
  try {
    // Serve minimal static files to verify real HTTP HEAD probes + playground HTTP delivery
    fs.writeFileSync(path.join(work, 'cjc-compiler.wasm'), new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]));
    fs.writeFileSync(path.join(work, 'stdlib-manifest.json'), JSON.stringify({ abi: 1, target: 'wasm32-js', files: [] }));
    fs.writeFileSync(path.join(work, 'llvm-wasm-backend.mjs'), 'export default () => ({});\n');
    fs.writeFileSync(path.join(work, 'llvm-wasm-backend.wasm'), new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]));
    fs.copyFileSync(playgroundHtmlPath, path.join(work, 'playground.html'));
    fs.copyFileSync(playgroundJsPath, path.join(work, 'playground.mjs'));
    const server = await startStaticServer(work);
    try {
      // HTTP serving smoke for playground.html & playground.mjs
      const htmlRes = await fetch(server.url + 'playground.html');
      assert.equal(htmlRes.status, 200);
      assert.match(htmlRes.headers.get('content-type') ?? '', /text\/html/);
      const jsRes = await fetch(server.url + 'playground.mjs');
      assert.equal(jsRes.status, 200);
      assert.match(jsRes.headers.get('content-type') ?? '', /text\/javascript/);

      globalThis.document = undefined;
      const pg = await import(pathToFileURL(playgroundJsPath).href);
      globalThis.document = savedDoc;

      const fx = FIXTURES.exe_hello();
      const seenInit = [];
      const seenCompile = [];
      const doc = makeFakePlaygroundDom();
      const win = { WebAssembly, location: { href: server.url, search: '' }, fetch };

      const dualBackend = {
        version: () => JSON.stringify({ abi: 1, name: 'cjc-browser', cjc: '0.0.8', target: 'wasm32-js', backends: ['fast', 'llvm'], backend: 'wasmemit-chir+lltext' }),
        vfsWrite() {},
        compile(reqJson) {
          const req = JSON.parse(reqJson);
          seenCompile.push(req);
          if (req.backend === 'llvm') {
            return JSON.stringify({
              ok: true,
              diagnostics: [],
              irFiles: [{ name: 'main.ll', content: 'target triple = "wasm32-unknown-unknown"\n' }],
              ldArgs: ['--export=_start'],
              jsGlue: fx.glue,
              stats: { frontendMs: 85 },
            });
          }
          return JSON.stringify({ ok: true, diagnostics: [], jsGlue: fx.glue, stats: { frontendMs: 12 } });
        },
        takeArtifact() { return fx.wasm; },
      };
      const fakeLlvm = {
        async compileAndLink() {
          return { ok: true, wasmBytes: fx.wasm, stderr: '', stats: { optMs: 15, codegenMs: 11, linkMs: 9 } };
        },
      };

      const ctrl = await pg.mountPlayground(doc, win, {
        wasmUrl: server.url + 'cjc-compiler.wasm',
        stdlibManifestUrl: server.url + 'stdlib-manifest.json',
        llvmBackendUrl: server.url + 'llvm-wasm-backend.mjs',
        llvmWasmUrl: server.url + 'llvm-wasm-backend.wasm',
        createCompiler: async opts => {
          seenInit.push(opts);
          return sdk.createCjcBrowserCompiler({
            backend: dualBackend,
            llvmBackend: opts.llvmBackendUrl ? fakeLlvm : undefined,
            stdlibManifestUrl: opts.stdlibManifestUrl,
            flags: 'none',
          });
        },
      });

      assert.equal(seenInit.length, 1);
      assert.equal(seenInit[0].stdlibManifestUrl, server.url + 'stdlib-manifest.json');
      assert.equal(seenInit[0].llvmBackendUrl, server.url + 'llvm-wasm-backend.mjs');
      assert.equal(seenInit[0].llvmWasmUrl, server.url + 'llvm-wasm-backend.wasm');
      assert.equal(doc.byId.get('backend-badge').textContent, 'Dual-Mode: Fast + LLVM -O2');
      assert.equal(doc.byId.get('runBtn').disabled, false);

      // 1. Switch to Fast mode -> opt defaults to O0, compileAndRun hits single-wasm
      doc.byId.get('backend').value = 'fast';
      doc.byId.get('backend').dispatch('change');
      assert.equal(doc.byId.get('opt').value, 'O0');
      const fastRes = await ctrl.execute(true);
      assert.equal(fastRes.ok, true);
      assert.equal(seenCompile.at(-1).backendMode, 'fast');
      assert.equal(seenCompile.at(-1).optLevel, 'O0');
      assert.match(doc.byId.get('stats').dataset.summary, /Frontend: 12 ms/);
      assert.match(doc.byId.get('stats').dataset.summary, /LLVM\/wasm-ld: skipped \(fast\)/);
      assert.match(doc.byId.get('stats').dataset.summary, /Output \.wasm:/);
      assert.match(doc.byId.get('stats').dataset.summary, /Execute:/);

      // 2. Select HashMap+sort sample -> auto-upgrades from fast to llvm -O2
      doc.byId.get('sample').value = 'hashmap_sort';
      doc.byId.get('sample').dispatch('change');
      assert.equal(doc.byId.get('backend').value, 'llvm');
      assert.equal(doc.byId.get('opt').value, 'O2');
      assert.match(doc.byId.get('editor').value, /HashMap/);
      const llvmRes = await ctrl.execute(true);
      assert.equal(llvmRes.ok, true);
      assert.equal(seenCompile.at(-1).backendMode, 'llvm');
      assert.equal(seenCompile.at(-1).optLevel, 'O2');
      assert.equal(llvmRes.stats.pipeline, 'cjc-frontend+llvm-wasm');
      assert.match(doc.byId.get('stats').dataset.summary, /Frontend: 85 ms/);
      assert.match(doc.byId.get('stats').dataset.summary, /LLVM\/wasm-ld: \d+ ms \(opt 15 \/ cg 11 \/ ld 9 ms\)/);
      assert.match(doc.byId.get('stats').dataset.summary, /Output \.wasm:/);
      assert.match(doc.byId.get('stats').dataset.summary, /Execute:/);
      assert.equal(doc.byId.get('output').textContent, 'hello from fixture\nwarn: stderr line\n你\n');

      // 3. Switch opt to -Oz in LLVM mode
      doc.byId.get('opt').value = 'Oz';
      doc.byId.get('opt').dispatch('change');
      await ctrl.execute(false);
      assert.equal(seenCompile.at(-1).optLevel, 'Oz');
      assert.equal(seenCompile.at(-1).backendMode, 'llvm');
      ctrl.getCompiler().dispose();
    } finally {
      await server.close();
    }
  } finally {
    globalThis.document = savedDoc;
    fs.rmSync(work, { recursive: true, force: true });
  }
});

const nativeSdk = findNativeSdk();
const realCompilerDir = process.env.CJC_BROWSER_COMPILER_DIR
  ?? (fs.existsSync(path.join(repoRoot, 'sdk/browser-wasm/compiler/cjc-compiler.wasm'))
    ? path.join(repoRoot, 'sdk/browser-wasm/compiler') : null);

test('packaging derives the stdlib manifest only from the current staged assets', async t => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'sdk assets '));
  t.after(() => fs.rmSync(work, { recursive: true, force: true }));
  const module = 'modules/wasm32_js_cjnative/fixture.cjo';
  fs.mkdirSync(path.dirname(path.join(work, module)), { recursive: true });
  fs.writeFileSync(path.join(work, module), 'fresh');
  fs.writeFileSync(path.join(work, 'cjc-compiler.wasm'), Buffer.from([0]));
  fs.writeFileSync(path.join(work, 'cjc-compiler.mjs'), 'export {};');
  fs.writeFileSync(path.join(work, 'stdlib-manifest.json'), '{"files":[{"path":"stale"}]}');
  const name = 'cjcj-v0.0.8-wasm32-js-browser-sdk';
  const pack = (...args) => {
    execFileSync('bash', [buildScript, '--compiler-dir', work, '--out-dir', work, ...args]);
    const dest = fs.mkdtempSync(path.join(work, 'extract-'));
    execFileSync('tar', ['-xzf', path.join(work, `${name}.tar.gz`), '-C', dest]);
    return path.join(dest, name);
  };
  const pkg = pack('--stdlib-dir', work);
  const stdlib = JSON.parse(fs.readFileSync(path.join(pkg, 'stdlib-manifest.json')));
  assert.deepEqual(stdlib.files, [{ path: module, url: `assets/${module}`, size: 5,
    sha256: crypto.createHash('sha256').update('fresh').digest('hex') }]);
  assert.deepEqual(fs.readFileSync(path.join(pkg, 'playground.mjs')), fs.readFileSync(playgroundJsPath));
  const savedDoc = globalThis.document;
  t.after(() => { globalThis.document = savedDoc; });
  globalThis.document = undefined;
  const pg = await import(pathToFileURL(path.join(pkg, 'playground.mjs')));
  assert.ok(pg.SAMPLES.length);
  const { compilerBase } = await import(pathToFileURL(path.join(pkg, 'layout.mjs')));
  assert.equal(fileURLToPath(compilerBase), pkg + path.sep);
  const bare = pack();
  assert.equal(fs.existsSync(path.join(bare, 'stdlib-manifest.json')), false);
  assert.equal(JSON.parse(fs.readFileSync(path.join(bare, 'manifest.json'))).entrypoints.stdlibManifest, null);
});

test('build_browser_wasm_sdk.sh produces reproducible tarball with verified manifest, stdlib .cjo assets, and HTTP boot', {
  skip: (!realCompilerDir && !nativeSdk) && 'no compiler dir or native wasm32-js SDK available',
}, async () => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'cjc-sdk-pack-'));
  const out1 = path.join(work, 'out1');
  const out2 = path.join(work, 'out2');
  const extract = path.join(work, 'extract');
  const fakeLlvmDir = path.join(work, 'fake-llvm');
  try {
    fs.mkdirSync(fakeLlvmDir, { recursive: true });
    fs.writeFileSync(path.join(fakeLlvmDir, 'llvm-wasm-backend.wasm'), new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]));
    fs.writeFileSync(path.join(fakeLlvmDir, 'llvm-wasm-backend.mjs'), 'export async function createLlvmWasmBackend(){ return { compileAndLink: async () => ({ ok: false }) }; }\n');

    const baseArgs = ['--version', '0.0.8', '--llvm-backend-dir', fakeLlvmDir];
    if (realCompilerDir) baseArgs.push('--compiler-dir', realCompilerDir);
    else baseArgs.push('--allow-stub');
    if (nativeSdk) baseArgs.push('--stdlib-dir', nativeSdk);

    execFileSync('bash', [buildScript, ...baseArgs, '--out-dir', out1], { stdio: 'pipe' });
    execFileSync('bash', [buildScript, ...baseArgs, '--out-dir', out2], { stdio: 'pipe' });

    const tarName = 'cjcj-v0.0.8-wasm32-js-browser-sdk.tar.gz';
    const sha1 = crypto.createHash('sha256').update(fs.readFileSync(path.join(out1, tarName))).digest('hex');
    const sha2 = crypto.createHash('sha256').update(fs.readFileSync(path.join(out2, tarName))).digest('hex');
    assert.equal(sha1, sha2, 'tarball must be bit-for-bit reproducible');
    assert.ok(fs.readFileSync(path.join(out1, tarName + '.sha256'), 'utf8').startsWith(sha1));

    fs.mkdirSync(extract, { recursive: true });
    execFileSync('tar', ['-xzf', path.join(out1, tarName), '-C', extract]);
    const pkgDir = path.join(extract, 'cjcj-v0.0.8-wasm32-js-browser-sdk');
    const manifest = JSON.parse(fs.readFileSync(path.join(pkgDir, 'manifest.json'), 'utf8'));

    assert.equal(manifest.abi, 1);
    assert.equal(manifest.target, 'wasm32-js');
    assert.equal(manifest.entrypoints.llvmBackendWasm, 'llvm-wasm-backend.wasm');
    assert.equal(manifest.entrypoints.llvmBackendGlue, 'llvm-wasm-backend.mjs');
    for (const reqFlag of ['--wasm-jspi', '--wasm-stack-switching', '--wasm-wide-arithmetic', '--wasm-fp16', '--wasm-tail-call', '--wasm-relaxed-simd']) {
      assert.ok(manifest.enabledFlags.includes(reqFlag), `manifest must list ${reqFlag}`);
    }
    for (const entry of manifest.files) {
      const full = path.join(pkgDir, entry.path);
      assert.ok(fs.existsSync(full), `missing file in tarball: ${entry.path}`);
      const got = crypto.createHash('sha256').update(fs.readFileSync(full)).digest('hex');
      assert.equal(got, entry.sha256, `sha256 mismatch for ${entry.path}`);
    }
    const packedPgPath = path.join(pkgDir, 'playground.mjs');
    assert.deepEqual(fs.readFileSync(packedPgPath), fs.readFileSync(playgroundJsPath));
    execFileSync(process.execPath, ['--check', packedPgPath], { stdio: 'pipe' });

    // Boot the packaged SDK over a local HTTP server (verifies streaming compile + stdlib .cjo manifest loading + playground HTTP serving)
    const server = await startStaticServer(pkgDir);
    try {
      const pgHtmlRes = await fetch(server.url + 'playground.html');
      assert.equal(pgHtmlRes.status, 200);
      const pgJsRes = await fetch(server.url + 'playground.mjs');
      assert.equal(pgJsRes.status, 200);
      const c = await sdk.createCjcBrowserCompiler({
        wasmUrl: server.url + 'cjc-compiler.wasm',
        stdlibManifestUrl: manifest.entrypoints.stdlibManifest ? server.url + manifest.entrypoints.stdlibManifest : undefined,
        flags: 'none',
      });
      assert.equal(c.abi, 1);
      if (nativeSdk) {
        assert.ok(c.describe().stdlibFiles >= 1, 'preloaded .cjo stdlib assets must be mounted into VFS');
        assert.ok(c.vfs.list('/sdk').some(p => p.endsWith('.cjo')), 'VFS must contain .cjo files');
      }
      c.dispose();
    } finally { await server.close(); }
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
});
