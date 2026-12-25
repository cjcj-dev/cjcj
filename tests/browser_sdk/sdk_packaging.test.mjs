import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import * as sdk from '../../sdk/browser-wasm/js/cjc-browser-sdk.mjs';
import { installBrowserGlobals, startStaticServer } from './lib/browser_env.mjs';
import { findNativeSdk } from './lib/native_oracle_backend.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, '../..');
const buildScript = path.join(repoRoot, 'scripts/build_browser_wasm_sdk.sh');

const restoreGlobals = installBrowserGlobals();
test.after(restoreGlobals);

test('playground.html and playground.mjs are pure browser ESM with zero node:* imports', () => {
  const html = fs.readFileSync(path.join(repoRoot, 'sdk/browser-wasm/playground/playground.html'), 'utf8');
  const js = fs.readFileSync(path.join(repoRoot, 'sdk/browser-wasm/playground/playground.mjs'), 'utf8');
  assert.match(html, /<script\s+type="module"\s+src="\.\/playground\.mjs">/);
  assert.doesNotMatch(js, /\b(?:from|import)\s*\(?\s*['"]node:/);
  assert.doesNotMatch(js, /\brequire\s*\(/);
  assert.match(js, /createCjcBrowserCompiler/);
  assert.match(js, /compileAndRun/);
});

const nativeSdk = findNativeSdk();
const realCompilerDir = process.env.CJC_BROWSER_COMPILER_DIR
  ?? (fs.existsSync(path.join(repoRoot, 'sdk/browser-wasm/compiler/cjc-compiler.wasm'))
    ? path.join(repoRoot, 'sdk/browser-wasm/compiler') : null);

test('build_browser_wasm_sdk.sh produces reproducible tarball with verified manifest, stdlib .cjo assets, and HTTP boot', {
  skip: (!realCompilerDir && !nativeSdk) && 'no compiler dir or native wasm32-js SDK available',
}, async () => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'cjc-sdk-pack-'));
  const out1 = path.join(work, 'out1');
  const out2 = path.join(work, 'out2');
  const extract = path.join(work, 'extract');
  try {
    const baseArgs = ['--version', '0.0.8'];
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
    for (const reqFlag of ['--wasm-jspi', '--wasm-stack-switching', '--wasm-wide-arithmetic', '--wasm-fp16', '--wasm-tail-call', '--wasm-relaxed-simd']) {
      assert.ok(manifest.enabledFlags.includes(reqFlag), `manifest must list ${reqFlag}`);
    }
    for (const entry of manifest.files) {
      const full = path.join(pkgDir, entry.path);
      assert.ok(fs.existsSync(full), `missing file in tarball: ${entry.path}`);
      const got = crypto.createHash('sha256').update(fs.readFileSync(full)).digest('hex');
      assert.equal(got, entry.sha256, `sha256 mismatch for ${entry.path}`);
    }
    // Packaged playground.mjs should use flat relative paths
    const packedPg = fs.readFileSync(path.join(pkgDir, 'playground.mjs'), 'utf8');
    assert.match(packedPg, /from '\.\/cjc-browser-sdk\.mjs'/);
    assert.match(packedPg, /'\.\/cjc-compiler\.wasm'/);

    // Boot the packaged SDK over a local HTTP server (verifies streaming compile + stdlib .cjo manifest loading!)
    const server = await startStaticServer(pkgDir);
    try {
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
