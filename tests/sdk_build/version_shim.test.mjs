// Regression guards for the release-version shim and the cache keys that rely on it.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  cjpmBuildEnvironment,
  runtimeConfigDefines,
  versionDefineEnvironment,
} from '../../build/build-compiler.mjs';
import { stage3CacheKeyHash } from '../../build/ci.mjs';
import os from 'node:os';

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const read = (rel) => fs.readFileSync(path.join(repo, rel), 'utf8');
const DEFAULT_VERSION = '1.2.0-alpha.20260721165458';

test('CANGJIE_VERSION is read from the native runtime config, not a Cangjie literal', () => {
  const source = read('packages/basic/src/Version.cj');
  assert.match(source, /^foreign func CjcjCangjieVersion\(\): CString$/m);
  assert.match(source, /^public let CANGJIE_VERSION: String = unsafe \{ CjcjCangjieVersion\(\)\.toString\(\) \}$/m);
  assert.doesNotMatch(source, /CANGJIE_VERSION: String = "/, 'no version literal may remain in Version.cj');
  // cjc -v formatting is unchanged.
  assert.match(source, /"Cangjie Compiler: " \+ CANGJIE_VERSION \+\s*\n\s*VERSION_TAIL/);
});

test('cjc_runtime_config.c exports CjcjCangjieVersion with the previous default', () => {
  const source = read('runtime_shim/cjc_runtime_config.c');
  assert.match(source, /#ifndef CJCJ_CANGJIE_VERSION\n#define CJCJ_CANGJIE_VERSION "([^"]+)"\n#endif/);
  assert.equal(source.match(/#define CJCJ_CANGJIE_VERSION "([^"]+)"/)[1], DEFAULT_VERSION);
  assert.match(source, /const char\* CjcjCangjieVersion\(void\)\s*\{\s*return CJCJ_CANGJIE_VERSION;\s*\}/);
  // The root workspace links this object into every package, tests included.
  assert.match(read('cjpm.toml'), /link-option = "runtime_shim\/cjc_runtime_config\.o"/);
});

test('versionDefineEnvironment validates SemVer and is empty without a version', () => {
  assert.deepEqual(versionDefineEnvironment(undefined), {});
  assert.deepEqual(versionDefineEnvironment('0.0.3'), { CJCJ_CANGJIE_VERSION: '0.0.3' });
  assert.deepEqual(versionDefineEnvironment('1.2.0-alpha.1+b.2'), { CJCJ_CANGJIE_VERSION: '1.2.0-alpha.1+b.2' });
  for (const bad of ['1.2', 'v1.2.3', '1.2.3"; evil', '1.2.3 4'])
    assert.throws(() => versionDefineEnvironment(bad), /not SemVer/);
});

test('runtimeConfigDefines forwards the commit and optional version to the C compiler', () => {
  assert.deepEqual(runtimeConfigDefines({ CJCJ_COMMIT: 'abc' }), ['-DCJCJ_COMMIT="abc"']);
  assert.deepEqual(runtimeConfigDefines({ CJCJ_COMMIT: 'abc', CJCJ_CANGJIE_VERSION: '0.0.3' }),
    ['-DCJCJ_COMMIT="abc"', '-DCJCJ_CANGJIE_VERSION="0.0.3"']);
});

test('the release version never reaches cjpm, so sccache/incremental state survives a bump', () => {
  for (const stage of ['stage2', 'stage3']) {
    const env = cjpmBuildEnvironment(stage, { CJCJ_COMMIT: 'abc', CJCJ_CANGJIE_VERSION: '0.0.3', KEEP: '1' });
    assert.equal(env.CJCJ_CANGJIE_VERSION, undefined);
    assert.equal(env.CJCJ_COMMIT, undefined);
    assert.equal(env.KEEP, '1');
  }
});

test('build-compiler no longer rewrites Version.cj or fingerprints the version', () => {
  const source = read('build/build-compiler.mjs');
  assert.doesNotMatch(source, /injectVersion|VERSION_SOURCE|VERSION_LINE/);
  assert.doesNotMatch(source, /version: options\.version/);
  assert.match(source, /\.\.\.\(!stage1 \? versionDefineEnvironment\(options\.version\) : \{\}\)/);
});

test('build_shim.mjs compiles CJCJ_CANGJIE_VERSION into cjc_runtime_config.o with validation', () => {
  const source = read('runtime_shim/build_shim.mjs');
  assert.match(source, /process\.env\.CJCJ_CANGJIE_VERSION/);
  assert.match(source, /invalid CJCJ_CANGJIE_VERSION/);
  assert.match(source, /commitDefine, \.\.\.versionDefines, \.\.\.configInputs, '-o', here \+ '\/cjc_runtime_config\.o'/);
});

// Resolve build-stdlib.mjs's transitive relative imports.
function localImports(entry, seen = new Set()) {
  if (seen.has(entry)) return seen;
  seen.add(entry);
  const text = read(entry);
  for (const match of text.matchAll(/from '(\.{1,2}\/[^']+\.mjs)'/g)) {
    const next = path.posix.normalize(path.posix.join(path.posix.dirname(entry), match[1]));
    localImports(next, seen);
  }
  return seen;
}

test('final-std-v5 RECIPE hashes exactly build-stdlib.mjs and its transitive imports', () => {
  const workflow = read('.github/workflows/release-host-sdk.yml');
  const recipe = workflow.match(/^\s*RECIPE: \$\{\{ hashFiles\(([^)]*)\) \}\}\s*\n\s*run: \|\n\s*runtime_sha=/m);
  assert.ok(recipe, 'final std RECIPE line not found');
  const files = [...recipe[1].matchAll(/'([^']+)'/g)].map((m) => m[1]).sort();
  assert.ok(!files.some((f) => f.includes('*')), 'final std RECIPE must not glob');
  // darwin-cross.mjs selects the Mach-O toolchain of the Linux-hosted Darwin std.
  assert.deepEqual(files, [...new Set([...localImports('build/build-stdlib.mjs'), 'build/lib/darwin-cross.mjs'])].sort());
  assert.match(workflow, /key=final-std-v5-\$PLATFORM-/);
  assert.doesNotMatch(workflow, /final-std-v4-/);
});

test('stage 3 target cache key drops VERSION and covers native refs and build inputs', () => {
  const workflow = read('.github/workflows/release-host-sdk.yml');
  assert.doesNotMatch(workflow, /cjcj-target-v1-/);
  const keys = [...workflow.matchAll(/cjcj-stage3-v3-[^\n]*/g)].map((m) => m[0]);
  // host-sdk-core restores (key + restore-key) and saves.
  assert.equal(keys.length, 3);
  for (const key of keys) {
    assert.doesNotMatch(key, /inputs\.version|env\.VERSION/);
    assert.match(key, /\$\{\{ steps\.stage3_key\.outputs\.hash \}\}/);
  }
  const step = workflow.slice(workflow.indexOf('id: stage3_key'), workflow.indexOf('id: target_cache'));
  for (const input of ["'cjpm.lock'", "'packages/*/cjpm.toml'", "'build/compiler/**'", "'runtime_shim/**'", '../base/llvm.ref', '../base/runtime.ref'])
    assert.ok(step.includes(input), `stage 3 key must include ${input}`);
});

test('host-sdk-core sccache uses a 2G cache while stdlib shards keep 512M', () => {
  const workflow = read('.github/workflows/release-host-sdk.yml');
  assert.match(workflow, /cache-size: \$\{\{ github\.job == 'host-sdk-core' && '2G' \|\| '512M' \}\}/);
});

test('stage3CacheKeyHash changes with native refs and repo inputs only', (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'stage3-key-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const llvm = path.join(dir, 'llvm.ref'), runtime = path.join(dir, 'runtime.ref');
  fs.writeFileSync(llvm, 'aaa\n');
  fs.writeFileSync(runtime, 'bbb\n');
  const base = stage3CacheKeyHash({ refFiles: [llvm, runtime], repoInputs: '0123456789abcdef0123' });
  assert.match(base, /^[0-9a-f]{16}-0123456789abcdef$/);
  assert.equal(stage3CacheKeyHash({ refFiles: [llvm, runtime], repoInputs: '0123456789abcdef0123' }), base);
  assert.notEqual(stage3CacheKeyHash({ refFiles: [llvm, runtime], repoInputs: 'ffff456789abcdef' }), base);
  fs.writeFileSync(llvm, 'ccc\n');
  assert.notEqual(stage3CacheKeyHash({ refFiles: [llvm, runtime], repoInputs: '0123456789abcdef0123' }), base);
});

test('host extras sccache report tolerates a warm extras cache hit', () => {
  const workflow = read('.github/workflows/release.yml');
  assert.match(workflow, /component: release-host-extras-tools\n\s*platform: \$\{\{ env\.PLATFORM \}\}\n(?:\s*#[^\n]*\n)?\s*require-requests: \$\{\{ job\.status == 'success' && steps\.extras_cache\.outputs\.cache-hit != 'true' \}\}/);
  assert.match(workflow, /id: extras_cache\n/);
});
