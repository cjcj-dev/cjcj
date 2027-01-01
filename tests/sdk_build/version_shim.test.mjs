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
import { spawnSync } from 'node:child_process';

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
  for (const match of text.matchAll(/(?:\bfrom\s*|\bimport\s*\(\s*|\bimport\s+)['"](\.{1,2}\/[^'"]+\.mjs)['"]/g)) {
    const next = path.posix.normalize(path.posix.join(path.posix.dirname(entry), match[1]));
    localImports(next, seen);
  }
  return seen;
}

test('final-std-v6 RECIPE hashes exactly build-stdlib.mjs and its transitive imports', () => {
  const workflow = read('.github/workflows/release-host-sdk.yml');
  const recipe = workflow.match(/^\s*RECIPE: \$\{\{ hashFiles\(([^)]*)\) \}\}\s*\n\s*run: \|\n\s*echo "key=final-std-/m);
  assert.ok(recipe, 'final std RECIPE line not found');
  const files = [...recipe[1].matchAll(/'([^']+)'/g)].map((m) => m[1]).sort();
  assert.ok(!files.some((f) => f.includes('*')), 'final std RECIPE must not glob');
  // darwin-cross.mjs selects the Mach-O toolchain of the Linux-hosted Darwin std.
  assert.deepEqual(files, [...new Set([...localImports('build/build-stdlib.mjs'), 'build/lib/darwin-cross.mjs'])].sort());
  assert.match(workflow, /key=final-std-v6-\$PLATFORM-/);
  assert.doesNotMatch(workflow, /final-std-v[45]-/);
});

test('stage 3 target cache key drops VERSION and covers native refs and build inputs', () => {
  const workflow = read('.github/workflows/release-host-sdk.yml');
  assert.doesNotMatch(workflow, /cjcj-target-v1-/);
  const keys = [...workflow.matchAll(/cjcj-stage3-v4-[^\n]*/g)].map((m) => m[0]);
  // host-sdk-core restores (key + restore-key) and saves.
  assert.equal(keys.length, 3);
  for (const key of keys) {
    assert.doesNotMatch(key, /inputs\.version|env\.VERSION/);
    assert.match(key, /^cjcj-stage3-v4-\$\{\{ inputs\.platform \}\}-\$\{\{ steps\.stage3_key\.outputs\.hash \}\}-/);
    // A run ID says nothing about content: a new Prepare run with identical outputs must still hit.
    assert.doesNotMatch(key, /prepare_run_id|seed_run_id/);
  }
  const step = workflow.slice(workflow.indexOf('id: stage3_key'), workflow.indexOf('id: target_cache'));
  for (const input of ["'cjpm.lock'", "'packages/*/cjpm.toml'", "'build/compiler/**'", "'runtime_shim/**'", "'llvm_passes/**'", '../base/llvm.ref', '../base/runtime.ref'])
    assert.ok(step.includes(input), `stage 3 key must include ${input}`);
});

test('stage 3 key hashes every build-compiler.mjs import that can change its output', () => {
  const workflow = read('.github/workflows/release-host-sdk.yml');
  const step = workflow.slice(workflow.indexOf('id: stage3_key'), workflow.indexOf('id: target_cache'));
  for (const file of localImports('build/build-compiler.mjs')) {
    // budget.mjs only sets parallelism.
    if (file === 'build/lib/budget.mjs' || file.startsWith('build/compiler/')) continue;
    assert.ok(step.includes(`'${file}'`), file);
  }
});

test('stage 3 key follows the staged compiler, stdlib and native bytes', { skip: process.platform !== 'linux' }, (t) => {
  const workflow = read('.github/workflows/release-host-sdk.yml');
  const step = workflow.slice(workflow.indexOf('id: stage3_key'), workflow.indexOf('- name: Restore incremental stage 3 target cache'));
  const script = step.slice(step.indexOf('run: |-\n') + 8).replaceAll(/^ {8}/gm, '')
    .replaceAll('node build/ci.mjs', `'${process.execPath}' '${repo}/build/ci.mjs'`);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'stage3-trees-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const write = (rel, text) => {
    fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
    fs.writeFileSync(path.join(dir, rel), text);
  };
  fs.mkdirSync(path.join(dir, 'repo'));
  // The seed's passes come from Prepare; neither llvm.ref nor buildFingerprint() sees them change.
  const files = ['stage2/bin/cjc', 'stage2/third_party/llvm/lib/libpasses.a', 'final-std/modules/std.core.cjo',
    'base/native/lib/shim.a', 'base/llvm.ref', 'base/runtime.ref', 'linux-host/tools/bin/cjpm'];
  for (const file of files) write(file, file);
  const link = path.join(dir, 'stage2/third_party/llvm/lib/libLLVM.so');
  fs.symlinkSync('libLLVM.so.1', link);
  const output = path.join(dir, 'output');
  const run = () => {
    fs.rmSync(output, { force: true });
    const result = spawnSync('bash', ['--noprofile', '--norc', '-eo', 'pipefail', '-c', script],
      { cwd: path.join(dir, 'repo'), encoding: 'utf8', env: { ...process.env, PLATFORM: 'linux-x64', REPO_INPUTS: '0123456789abcdef0123', GITHUB_OUTPUT: output } });
    return result.status === 0 ? fs.readFileSync(output, 'utf8') : null;
  };
  const base = run();
  assert.match(base, /^hash=[0-9a-f]{16}-0123456789abcdef$/m);
  fs.utimesSync(path.join(dir, files[0]), 1, 1);
  assert.equal(run(), base, 'timestamps are not content');
  for (const file of files) {
    write(file, 'changed');
    assert.notEqual(run(), base, file);
    write(file, file);
  }
  assert.equal(run(), base);
  fs.unlinkSync(link);
  fs.symlinkSync('libLLVM.so.2', link);
  assert.notEqual(run(), base, 'symlink target');
  fs.rmSync(path.join(dir, 'final-std'), { recursive: true });
  assert.equal(run(), null, 'a missing tree fails the step');
});

test('stage 2 base digest fails when any part of the listing fails', { skip: process.platform !== 'linux' }, (t) => {
  const workflow = read('.github/workflows/release.yml');
  const step = workflow.slice(workflow.indexOf('id: base_tree'));
  const script = step.slice(step.indexOf('run: |-\n') + 8).match(/^(?: {8}.*\n)+/)[0].replaceAll(/^ {8}/gm, '');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'base-tree-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const base = path.join(dir, 'base'), bin = path.join(dir, 'bin'), output = path.join(dir, 'output');
  fs.mkdirSync(path.join(dir, 'repo'));
  fs.mkdirSync(bin);
  const run = (PATH = process.env.PATH) => {
    fs.rmSync(output, { force: true });
    const { status } = spawnSync('bash', ['--noprofile', '--norc', '-eo', 'pipefail', '-c', script],
      { cwd: path.join(dir, 'repo'), encoding: 'utf8', env: { ...process.env, PATH, GITHUB_OUTPUT: output } });
    return { status, output: fs.existsSync(output) ? fs.readFileSync(output, 'utf8') : '' };
  };
  const missing = run();
  assert.notEqual(missing.status, 0, 'missing ../base');
  assert.equal(missing.output, '');

  fs.mkdirSync(base);
  fs.writeFileSync(path.join(base, 'llvm.ref'), 'a');
  fs.symlinkSync('llvm.ref', path.join(base, 'link'));
  const good = run();
  assert.equal(good.status, 0);
  assert.match(good.output, /^hash=[0-9a-f]{64}\n$/);
  assert.deepEqual(run(), good, 'the digest is stable');
  fs.writeFileSync(path.join(base, 'llvm.ref'), 'b');
  assert.notEqual(run().output, good.output);

  // Hashing the files fails while listing the symlinks still succeeds.
  fs.writeFileSync(path.join(bin, 'sha256sum'), '#!/bin/sh\ncase "$*" in *../base/*) exit 1;; esac\nPATH=${PATH#*:} exec sha256sum "$@"\n', { mode: 0o755 });
  const failed = run(`${bin}:${process.env.PATH}`);
  assert.notEqual(failed.status, 0, 'a failed sha256sum must fail the step');
  assert.equal(failed.output, '');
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
