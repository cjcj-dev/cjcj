// Prepare/CI cache wiring: the Windows CPython cache (build-llvm.mjs, prepare.yml), the
// cjpm-manifest-scoped incremental target cache keys and the shared ci-build sccache (ci.yml).
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { loadPins, repo } from '../../build/common.mjs';
import {
  WINDOWS_CPYTHON_RECIPE,
  copyWindowsCpython,
  windowsCpythonCacheKey,
  windowsCpythonIdentity,
  windowsCpythonReady,
  windowsCpythonStampPath,
  writeWindowsCpythonStamp,
} from '../../build/lib/sdk-install.mjs';
import { buildFingerprint, listManifestFiles, manifestDigest } from '../../build/lib/source-stamps.mjs';
import { compilerPackagesTreeHash, crossStdCacheKey } from '../../build/ci/caches.mjs';

const pin = loadPins().toolchains.python['windows-x64-source'];
const linuxOnly = { skip: process.platform !== 'linux' };
const PREFIX_FILES = ['python.exe', 'libs/python311.lib', 'include/Python.h'];

test('cross-std cache keys are deterministic and scoped to exact cross inputs', () => {
  const pins = loadPins();
  const input = {
    platform: 'darwin-arm64',
    target: 'ios-aarch64',
    refs: `${pins.repos.llvm.sha}.${pins.repos.runtime.sha}`,
    crossPinHash: 'c'.repeat(32),
    compilerTreeHash: 'a'.repeat(40),
    recipeHash: 'b'.repeat(40),
    pins,
  };
  const key = crossStdCacheKey(input);
  assert.equal(key, crossStdCacheKey(structuredClone(input)));
  assert.match(key, /^cross-std-v3-darwin-arm64-ios-aarch64-[0-9a-f]{64}$/);
  assert.notEqual(key, crossStdCacheKey({ ...input, target: 'ios-simulator-aarch64' }));
  assert.notEqual(key, crossStdCacheKey({ ...input, crossPinHash: 'd'.repeat(32) }));
  assert.notEqual(key, crossStdCacheKey({ ...input, refs: 'f'.repeat(40) + '.' + pins.repos.runtime.sha }));
  const stdBump = structuredClone(pins);
  stdBump.repos.std.sha = 'c'.repeat(40);
  assert.notEqual(key, crossStdCacheKey({ ...input, pins: stdBump }));
  const sdkBump = structuredClone(pins);
  sdkBump.crossSdks.wasiSysroot.sha256 = 'd'.repeat(64);
  assert.notEqual(key, crossStdCacheKey({ ...input, pins: sdkBump }));
  const unrelated = structuredClone(pins);
  unrelated.repos.runtime.sha = 'b'.repeat(40);
  unrelated.repos.tools.sha = 'e'.repeat(40);
  unrelated.repos.stdx.sha = 'f'.repeat(40);
  assert.equal(key, crossStdCacheKey({ ...input, pins: unrelated }));
  assert.equal(key, crossStdCacheKey({ ...input, stdxRecipeHash: 'e'.repeat(64) }));
});

test('only the wasm32 cross-std keys follow the stdx pin and its build recipe', () => {
  const pins = loadPins();
  const bump = structuredClone(pins);
  bump.repos.stdx.sha = 'f'.repeat(40);
  const base = { platform: 'linux-x64', refs: 'a.b', compilerTreeHash: 'a'.repeat(40), recipeHash: 'b'.repeat(40),
    stdxRecipeHash: 'c'.repeat(64), cjpmHostDigest: '1'.repeat(64), pins };
  for (const target of ['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js']) {
    const input = { ...base, target };
    const key = crossStdCacheKey(input);
    assert.equal(key, crossStdCacheKey(structuredClone(input)));
    assert.notEqual(key, crossStdCacheKey({ ...input, pins: bump }), target + ': a stdx bump must rebuild the archive');
    assert.notEqual(key, crossStdCacheKey({ ...input, stdxRecipeHash: 'd'.repeat(64) }), target);
    assert.notEqual(key, crossStdCacheKey({ ...input, cjpmHostDigest: '2'.repeat(64) }), target);
    assert.throws(() => crossStdCacheKey({ ...input, cjpmHostDigest: '' }), /host cjpm artifact digest/);
    assert.throws(() => crossStdCacheKey({ ...input, stdxRecipeHash: '' }), /requires the stdx recipe hash/);
  }
  for (const target of ['android-aarch64', 'ohos-aarch64', 'ohos-x86_64', 'ios-aarch64'])
    assert.equal(crossStdCacheKey({ ...base, target }), crossStdCacheKey({ ...base, target, pins: bump, stdxRecipeHash: '' }), target);
});

test('compiler package tree hashes ignore mtimes and directory order', (t) => {
  const root = tempDir(t, 'cross-tree-');
  put(path.join(root, 'packages/b.cj'), 'b');
  put(path.join(root, 'packages/a.cj'), 'a');
  const first = compilerPackagesTreeHash(path.join(root, 'packages'));
  fs.utimesSync(path.join(root, 'packages/a.cj'), 1, 1);
  assert.equal(first, compilerPackagesTreeHash(path.join(root, 'packages')));
  put(path.join(root, 'packages/a.cj'), 'changed');
  assert.notEqual(first, compilerPackagesTreeHash(path.join(root, 'packages')));
});

test('Release cross-std jobs restore and save one cross.tar per target', () => {
  const { jobs } = yaml('.github/workflows/release.yml');
  for (const name of ['cross-std-linux', 'cross-std-darwin', 'cross-std-linux-from-core', 'cross-std-darwin-from-core']) {
    const steps = jobs[name].steps;
    const restore = steps.find((step) => step.id === 'cross_cache_restore');
    const save = steps.find((step) => step.uses === 'actions/cache/save@v6.1.0');
    const key = steps.find((step) => step.id === 'cross_cache_key');
    const build = steps.find((step) => step.name === 'Build cross runtime and stdlib');
    assert.ok(key && restore && save && build, name);
    assert.equal(restore.uses, 'actions/cache/restore@v6.1.0', name);
    assert.equal(restore.with.key, '${{ steps.cross_cache_key.outputs.key }}', name);
    assert.equal(save.with.key, restore.with.key, name);
    assert.equal(restore.with.path, 'cross-artifacts/${{ matrix.targets[0] }}/cross.tar', name);
    assert.equal(save.with.path, restore.with.path, name);
    assert.match(String(steps.find((step) => step.name === 'Build cross runtime and stdlib').run), /--cross \"\$TARGET\"/);
    assert.doesNotMatch(String(build.run), /for target in/);
    assert.equal(steps.filter((step) => step.uses?.startsWith('actions/upload-artifact@')).length, 1, name);
    assert.match(String(key.run), /setup\.mjs tree-hash --dir \.\.\/stage2 --paths bin,lib,modules,runtime,schema,third_party\/llvm\/bin,third_party\/llvm\/lib/);
    assert.doesNotMatch(String(key.run), /rev-parse HEAD:packages/);
    assert.match(String(key.run), /cross-std-cache-key/);
    assert.match(String(key.run), /--stdx-recipe "\$STDX_RECIPE"/);
    assert.match(String(key.run), /--cjpm-host-digest "\$CJPM_HOST_DIGEST"/);
    assert.match(key.env.STDX_RECIPE, /build\/build-extras\.mjs/);
    assert.match(String(key.run), /steps\.pin_hash\.outputs\.cross/);
    const miss = "steps.cross_cache_restore.outputs.cache-hit != 'true'";
    assert.equal(build.if, miss);
    // A cache hit must not pay for the source checkout, so the key cannot depend on ../src.
    const fetch = steps.find((step) => step.name === 'Fetch matching sources');
    assert.equal(fetch.if, miss, name);
    const order = [steps.find((step) => step.id === 'pin_hash'), key, restore, fetch, build].map((step) => steps.indexOf(step));
    assert.deepEqual(order, [...order].sort((a, b) => a - b), `${name}: restore the cache before fetching sources`);
    assert.doesNotMatch(String(key.run) + steps[order[0]].run, /\.\.\/src/, name);
  }
});

function tempDir(t, prefix = 'ci-caches-') {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}
function put(file, data = '') {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, data);
}
function fakePrefix(root, files = PREFIX_FILES) {
  for (const rel of files) put(path.join(root, 'python', rel), 'built ' + rel);
}
function ci(args, options = {}) {
  return spawnSync(process.execPath, [path.join(repo, 'build/ci.mjs'), ...args], { encoding: 'utf8', ...options });
}
function outputs(file) {
  return Object.fromEntries(fs.readFileSync(file, 'utf8').trim().split('\n').map((line) => line.split(/=(.*)/s).slice(0, 2)));
}
function yaml(file) {
  const result = spawnSync('/usr/bin/python3', ['-c', 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))'],
    { input: fs.readFileSync(path.join(repo, file)), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}
function git(root, ...args) {
  const result = spawnSync('git', ['-C', root, ...args], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
}
function gitTree(t) {
  const root = tempDir(t, 'ci-manifests-');
  git(root, 'init', '-q');
  put(path.join(root, '.gitignore'), 'target/\n');
  put(path.join(root, 'cjpm.toml'), '[workspace]\nmembers = ["packages/a"]\n');
  put(path.join(root, 'cjpm.lock'), 'version = 1\n');
  put(path.join(root, 'packages/a/cjpm.toml'), '[package]\nname = "a"\n');
  put(path.join(root, 'packages/a/src/main.cj'), 'main() {}\n');
  git(root, 'add', '-A');
  return root;
}

// ---- Windows CPython identity, stamp and cache copy -------------------------------------

test('Windows CPython identity covers the recipe and every pin field that selects the source', () => {
  const identity = JSON.parse(windowsCpythonIdentity(pin));
  assert.deepEqual(identity, { recipe: WINDOWS_CPYTHON_RECIPE, version: pin.version, url: pin.url, sha256: pin.sha256 });
  const key = windowsCpythonCacheKey(pin);
  assert.equal(key, windowsCpythonCacheKey({ ...pin }));
  assert.match(key, new RegExp(`^cpython-windows-x64-r${WINDOWS_CPYTHON_RECIPE}-[0-9a-f]{64}$`));
  assert.equal(key.split('-').at(-1), crypto.createHash('sha256').update(windowsCpythonIdentity(pin)).digest('hex'));
  for (const changed of [
    { ...pin, sha256: 'f'.repeat(64) },
    { ...pin, url: pin.url.replace('3.11.17', '3.11.18') },
    { ...pin, version: '3.11.18' },
  ]) assert.notEqual(windowsCpythonCacheKey(changed), key);
});

test('Windows CPython identity rejects pins without a url or a sha256', () => {
  for (const bad of [undefined, {}, { ...pin, url: '' }, { ...pin, sha256: 'abc' }, { ...pin, sha256: undefined }])
    assert.throws(() => windowsCpythonIdentity(bad), /windows-x64-source needs a url and a 64-hex sha256/);
});

test('a Windows CPython prefix is ready only with a matching stamp and every file LLDB reads', (t) => {
  const work = tempDir(t);
  assert.equal(windowsCpythonReady(work, pin), false);
  fakePrefix(work);
  assert.equal(windowsCpythonReady(work, pin), false, 'no stamp yet');
  writeWindowsCpythonStamp(work, pin);
  assert.equal(windowsCpythonStampPath(work), path.join(work, 'python.cjcj-cpython.json'));
  assert.ok(!fs.existsSync(path.join(work, 'python', 'python.cjcj-cpython.json')), 'the stamp must not ship inside python/');
  assert.equal(windowsCpythonReady(work, pin), true);
  assert.equal(windowsCpythonReady(work, { ...pin, sha256: '0'.repeat(64) }), false, 'another pin');
  for (const rel of PREFIX_FILES) {
    const file = path.join(work, 'python', rel);
    fs.renameSync(file, file + '.gone');
    assert.equal(windowsCpythonReady(work, pin), false, rel);
    fs.renameSync(file + '.gone', file);
  }
  fs.writeFileSync(windowsCpythonStampPath(work), JSON.stringify({ recipe: WINDOWS_CPYTHON_RECIPE + 1 }) + '\n');
  assert.equal(windowsCpythonReady(work, pin), false, 'another recipe');
});

test('copyWindowsCpython copies only a complete prefix and replaces a stale one', (t) => {
  const root = tempDir(t);
  const from = path.join(root, 'from'), to = path.join(root, 'to');
  fakePrefix(from, PREFIX_FILES.slice(1));
  writeWindowsCpythonStamp(from, pin);
  assert.equal(copyWindowsCpython(from, to, pin), false);
  assert.ok(!fs.existsSync(to), 'nothing copied from an incomplete prefix');
  fakePrefix(from);
  put(path.join(from, 'python/Lib/os.py'), 'stdlib');
  put(path.join(to, 'python/stale.txt'), 'old');
  put(windowsCpythonStampPath(to), '{"recipe":0}\n');
  assert.equal(copyWindowsCpython(from, to, pin), true);
  assert.equal(windowsCpythonReady(to, pin), true);
  assert.equal(fs.readFileSync(path.join(to, 'python/Lib/os.py'), 'utf8'), 'stdlib');
  assert.ok(!fs.existsSync(path.join(to, 'python/stale.txt')), 'the previous prefix is replaced, not merged');
});

test('ci.mjs cpython-key prints the cache key and, with --dir, whether the prefix is ready', (t) => {
  const dir = tempDir(t);
  const out = path.join(dir, 'github-output');
  let result = ci(['cpython-key', '--platform', 'windows-x64', '--github-output', out]);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(outputs(out), { key: windowsCpythonCacheKey(pin) });
  const cache = path.join(dir, 'cpython');
  fs.rmSync(out);
  result = ci(['cpython-key', '--platform', 'windows-x64', '--dir', cache, '--github-output', out]);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(outputs(out).ready, 'false');
  fakePrefix(cache);
  writeWindowsCpythonStamp(cache, pin);
  fs.rmSync(out);
  result = ci(['cpython-key', '--dir', cache, '--github-output', out], { env: { ...process.env, PLATFORM: 'windows-x64' } });
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(outputs(out), { key: windowsCpythonCacheKey(pin), ready: 'true' });
  for (const platform of ['linux-x64', 'darwin-arm64']) {
    result = ci(['cpython-key', '--platform', platform]);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /only windows-x64 builds CPython from source/);
  }
});

// ---- cjpm manifest digest ---------------------------------------------------------------

test('manifestDigest follows exactly the cjpm manifests the incremental fingerprint covers', (t) => {
  const root = gitTree(t);
  assert.deepEqual(listManifestFiles(root), ['cjpm.lock', 'cjpm.toml', 'packages/a/cjpm.toml']);
  const digest = manifestDigest(root);
  assert.match(digest, /^[0-9a-f]{64}$/);
  const fingerprint = buildFingerprint({ root });
  // Sources, ignored target directories and non-manifest files never move it.
  put(path.join(root, 'packages/a/src/main.cj'), 'main() { println("changed") }\n');
  put(path.join(root, 'target/cjpm.toml'), 'ignored\n');
  put(path.join(root, 'README.md'), 'docs\n');
  assert.equal(manifestDigest(root), digest);
  assert.equal(buildFingerprint({ root }), fingerprint);
  // Every manifest edit moves both, so a target cache keyed by the digest always fails or
  // passes the fingerprint together with it.
  for (const [rel, body] of [
    ['cjpm.toml', '[workspace]\nmembers = ["packages/a", "packages/b"]\n'],
    ['cjpm.lock', 'version = 2\n'],
    ['packages/a/cjpm.toml', '[package]\nname = "a"\nversion = "1.0.0"\n'],
    ['packages/b/cjpm.toml', '[package]\nname = "b"\n'],
  ]) {
    const before = manifestDigest(root), fingerprintBefore = buildFingerprint({ root });
    put(path.join(root, rel), body);
    assert.notEqual(manifestDigest(root), before, rel);
    assert.notEqual(buildFingerprint({ root }), fingerprintBefore, rel);
  }
});

test('ci.mjs cjpm-manifest-digest writes the digest of --root to GITHUB_OUTPUT', (t) => {
  const root = gitTree(t);
  const out = path.join(tempDir(t), 'github-output');
  const result = ci(['cjpm-manifest-digest', '--root', root, '--github-output', out]);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(outputs(out), { sha256: manifestDigest(root) });
});

// ---- ci.yml -----------------------------------------------------------------------------

const targetKey = (platform, ...rest) =>
  ['cjcj-ci-target-v2', platform, '${{ steps.sdk_digest.outputs.sha256 }}', '${{ steps.manifests.outputs.sha256 }}', ...rest].join('-');
const runKey = (platform) => targetKey(platform, '${{ github.sha }}', '${{ github.run_id }}');

test('ci.yml keys every incremental target cache by SDK and cjpm manifest digests', linuxOnly, () => {
  const { jobs } = yaml('.github/workflows/ci.yml');
  const manifestStep = (steps) => steps.find((step) => step.id === 'manifests');
  const plan = {
    'build-and-smoke': ['${{ matrix.platform }}', [targetKey('${{ matrix.platform }}', '')]],
    'package-tests-build': ['linux-x64', [targetKey('linux-x64', '${{ github.sha }}', ''), targetKey('linux-x64', '')]],
    'package-tests': ['linux-x64', [targetKey('linux-x64', '${{ github.sha }}', ''), targetKey('linux-x64', '')]],
  };
  for (const [job, [platform, restoreKeys]] of Object.entries(plan)) {
    const { steps } = jobs[job];
    const digest = steps.find((step) => step.id === 'sdk_digest');
    const manifests = manifestStep(steps);
    assert.ok(manifests, job);
    assert.equal(manifests.run, 'node build/ci.mjs cjpm-manifest-digest --github-output "$GITHUB_OUTPUT"', job);
    assert.equal(manifests.if, digest.if, job);
    const caches = steps.filter((step) => String(step.uses).startsWith('actions/cache'));
    assert.ok(caches.length, job);
    for (const cache of caches) {
      assert.ok(steps.indexOf(manifests) < steps.indexOf(cache), job);
      assert.equal(cache.with.key, runKey(platform), job);
      if (cache.uses.startsWith('actions/cache/restore'))
        assert.deepEqual(cache.with['restore-keys'].trim().split('\n'), restoreKeys, job);
    }
  }
  assert.ok(!JSON.stringify(jobs).includes('cjcj-ci-target-v1'));
});

test('package-tests-build reuses build-and-smoke sccache objects without writing either cache', linuxOnly, () => {
  const { jobs } = yaml('.github/workflows/ci.yml');
  const session = (job) => jobs[job].steps.filter((step) => step.uses === './.github/actions/sccache');
  const [start, report] = session('package-tests-build');
  assert.equal(start.with['restore-from'], 'ci-build');
  assert.equal(start.with.platform, 'linux-x64');
  assert.equal(report.with.save, 'false');
  const [smoke] = session('build-and-smoke');
  assert.equal(smoke.with.component, 'ci-build');
  assert.equal(smoke.with.pin, start.with.pin);
  assert.equal(smoke.with['cache-size'], start.with['cache-size']);
  assert.ok(!jobs['build-and-smoke'].steps.some((step) => step.with?.['restore-from']));
  // Identical compile: same command, same SDK layout and the linux-x64 image (ubuntu-22.04).
  const build = (job, name) => jobs[job].steps.find((step) => step.name === name).run;
  const command = (text) => text.split('\n').find((line) => line.includes('build/build-compiler.mjs'));
  assert.equal(command(build('package-tests-build', 'Build the shared compiler once on a cold target')),
    command(build('build-and-smoke', 'Build and smoke test this checkout (fast incremental)')));
  assert.equal(jobs['package-tests-build']['runs-on'], 'ubuntu-22.04');
  // The test shards still compile test packages and keep saving their own component.
  const [shard, shardReport] = session('package-tests');
  assert.equal(shard.with.component, 'ci-package-tests');
  assert.equal(shard.with['restore-from'], undefined);
  assert.notEqual(shardReport.with.save, 'false');
});

// ---- prepare.yml ------------------------------------------------------------------------

test('Windows native-base caches CPython by pin while every LLVM shard skips it', linuxOnly, () => {
  const { jobs } = yaml('.github/workflows/prepare.yml');
  const gate = "steps.native_base_cache.outputs.cache-hit != 'true' && steps.llvm_cache.outputs.cache-hit != 'true'";
  for (const host of ['linux-x64', 'linux-aarch64', 'windows-x64', 'darwin-arm64', 'darwin-x64']) {
    const { steps } = jobs['native-base-' + host];
    const index = (predicate) => steps.findIndex(predicate);
    const key = index((step) => step.id === 'cpython_key');
    const restore = index((step) => step.id === 'cpython_cache');
    const build = index((step) => step.run?.includes('build/build-llvm.mjs'));
    const ready = index((step) => step.id === 'cpython_ready');
    const save = index((step) => step.uses === 'actions/cache/save@v6.1.0' && step.with.key === '${{ steps.cpython_key.outputs.key }}');
    assert.ok(key >= 0 && key < restore && restore < build && build < ready && ready < save, host);
    assert.equal(steps[key].if, `runner.os == 'Windows' && ${gate}`, host);
    assert.equal(steps[key].run, 'node build/ci.mjs cpython-key --platform "$PLATFORM" --github-output "$GITHUB_OUTPUT"');
    assert.equal(steps[restore].if, "steps.cpython_key.outcome == 'success'");
    assert.deepEqual(steps[restore].with, { path: '${{ runner.temp }}/cpython', key: '${{ steps.cpython_key.outputs.key }}' });
    assert.equal(steps[build].env.CJCJ_WINDOWS_CPYTHON_CACHE, steps[restore].with.path);
    assert.equal(steps[build].if, gate);
    assert.equal(steps[ready].if, "always() && steps.cpython_key.outcome == 'success' && steps.cpython_cache.outputs.cache-hit != 'true'");
    assert.equal(steps[ready].run,
      'node build/ci.mjs cpython-key --platform "$PLATFORM" --dir "$RUNNER_TEMP/cpython" --github-output "$GITHUB_OUTPUT"');
    assert.equal(steps[save].if, "always() && steps.cpython_key.outcome == 'success' && steps.cpython_ready.outputs.ready == 'true'");
    assert.deepEqual(steps[save].with, steps[restore].with);
  }
  for (const host of ['linux-x64', 'linux-aarch64', 'windows-x64', 'darwin-arm64', 'darwin-x64']) {
    const text = JSON.stringify(jobs['llvm-shard-' + host].steps);
    assert.ok(!/cpython/i.test(text), host);
    assert.ok(text.includes('--llvm-shard'), host);
  }
});

test('the LLVM cache key still hashes every module that decides the Windows CPython build', linuxOnly, () => {
  const text = fs.readFileSync(path.join(repo, '.github/workflows/prepare.yml'), 'utf8');
  const llvmKey = text.match(/LLVM_KEY: &llvm_cache_key ([^\n]+)/)[1];
  for (const file of ['build/build-llvm.mjs', 'build/lib/sdk-install.mjs', 'build/lib/llvm-shards.mjs', 'build/lib/windows-cross.mjs'])
    assert.ok(llvmKey.includes(`'${file}'`), file);
});

// build-llvm.mjs compiles llvm_passes into libcjcj-llvm-passes.a inside the cached native base. The .ll
// cases never reach that archive, so the exact list also rejects a broad llvm_passes/** glob.
test('the LLVM cache key hashes the llvm_passes build inputs but not their testcases', () => {
  const text = fs.readFileSync(path.join(repo, '.github/workflows/prepare.yml'), 'utf8');
  const [, patterns] = text.match(/LLVM_KEY: &llvm_cache_key [^\n]*hashFiles\(([^)]*)\)/);
  const passes = [...patterns.matchAll(/'([^']+)'/g)].map((match) => match[1]).filter((file) => file.includes('llvm_passes'));
  assert.deepEqual(passes.sort(), ['llvm_passes/CMakeLists.txt', 'llvm_passes/include/**', 'llvm_passes/lib/**']);
});

test('every multi-repo source fetch in ci/prepare/release runs with --parallel', () => {
  const fetches = [];
  for (const name of ['ci.yml', 'prepare.yml', 'release.yml', 'release-host-sdk.yml']) {
    const text = fs.readFileSync(path.join(repo, '.github/workflows', name), 'utf8');
    for (const line of text.split('\n')) {
      const match = /node build\/setup\.mjs sources\b.*--repos\s+(\S+)/.exec(line);
      if (match) fetches.push({ name, line: line.trim(), repos: match[1] });
    }
  }
  assert.ok(fetches.length >= 10, 'expected the workflow source fetches to be found');
  const serial = fetches.filter(({ repos, line }) => (repos.includes(',') || repos === '"$repos"') && !/\s--parallel\b/.test(line));
  assert.deepEqual(serial, []);
  const release = fs.readFileSync(path.join(repo, '.github/workflows/release.yml'), 'utf8');
  assert.match(release, /\n  stage2-linux:\n[\s\S]*?sources --out \.\.\/src --repos std,cjcjRuntime,pcre2 --parallel\n/);
});

test('package-tests-build enables the bootstrap swap only on the build-once path', () => {
  const text = fs.readFileSync(path.join(repo, '.github/workflows/ci.yml'), 'utf8');
  const job = (name) => {
    const start = text.indexOf('\n  ' + name + ':\n');
    assert.notEqual(start, -1, name);
    const end = text.slice(start + 1).search(/\n  [a-z0-9-]+:\n/);
    return end === -1 ? text.slice(start) : text.slice(start, start + 1 + end);
  };
  const build = job('package-tests-build');
  const setup = build.slice(build.indexOf('./.github/actions/setup-runner'), build.indexOf('actions/download-artifact'));
  assert.doesNotMatch(setup, /swap:/);
  const swap = build.indexOf('node build/setup.mjs swap');
  assert.notEqual(swap, -1);
  const swapStep = build.slice(build.lastIndexOf('- name:', swap), swap);
  assert.match(swapStep, /if: steps\.mode\.outputs\.shared_build == 'true'/);
  assert.ok(build.indexOf('id: mode') < swap, 'swap must follow the cache lookup');
  assert.ok(swap < build.indexOf('Build the shared compiler once'), 'swap must precede the build');
  // Jobs that always compile keep the swap file from setup-runner.
  for (const name of ['build-and-smoke', 'package-tests'])
    assert.match(job(name), /setup-runner\n\s+id: pins\n\s+with:\n\s+swap: 'true'/, name);
});
