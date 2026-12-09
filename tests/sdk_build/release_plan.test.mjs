import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {RELEASE_TARGETS, repo} from '../../build/common.mjs';
import {computeReleasePlan, formatGithubOutputs, parsePlatforms, parseReuse} from '../../build/release-plan.mjs';
import {withWindowsCompilerLinks} from '../../build/build-compiler.mjs';

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-release-plan-'));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  return dir;
}

function put(file, content = 'fixture') {
  fs.mkdirSync(path.dirname(file), {recursive: true});
  fs.writeFileSync(file, content);
}

test('release.yml stays within GitHub Actions 10 workflow_dispatch input limit and guards publish', () => {
  const res = spawnSync('/usr/bin/python3', [
    '-c',
    'import json,sys,yaml; w=yaml.safe_load(sys.stdin); print(json.dumps({"inputs": list(w["on"]["workflow_dispatch"]["inputs"].keys()), "publish": w["jobs"]["publish"]}))',
  ], {input: fs.readFileSync(path.join(repo, '.github/workflows/release.yml')), encoding: 'utf8'});
  assert.equal(res.status, 0, res.stderr);
  const parsed = JSON.parse(res.stdout);
  assert.ok(parsed.inputs.length <= 10, `expected <=10 workflow_dispatch inputs, got ${parsed.inputs.length}: ${parsed.inputs.join(', ')}`);
  assert.match(parsed.publish.if, /!inputs\.dry_run/);
  assert.match(parsed.publish.if, /needs\.plan\.outputs\.publish_allowed == 'true'/);
});

test('dry_run=false fails closed on any shortcut flag and produces full clean release plan', () => {
  const full = computeReleasePlan({dryRun: false, prepareRunId: '48219181432'});
  assert.equal(full.publish_allowed, true);
  assert.equal(full.incremental, false);
  assert.equal(full.bootstrap_mode, 'full');
  assert.equal(full.run_stage2, true);
  assert.equal(full.run_core, true);
  assert.equal(full.run_extras, true);
  assert.equal(full.run_darwin_x64, true);
  assert.equal(full.run_cross, true);
  assert.equal(full.run_package, true);
  assert.equal(full.package_matrix.include.length, RELEASE_TARGETS.length);

  assert.throws(() => computeReleasePlan({dryRun: false, prepareRunId: '1', platforms: 'windows-x64'}), /platforms filter is forbidden/);
  assert.throws(() => computeReleasePlan({dryRun: false, prepareRunId: '1', bootstrapMode: 'fast', seedRunId: '2'}), /bootstrap_mode=fast is forbidden/);
  assert.throws(() => computeReleasePlan({dryRun: false, prepareRunId: '1', seedRunId: '2'}), /seed_run_id is forbidden/);
  assert.throws(() => computeReleasePlan({dryRun: false, prepareRunId: '1', reuse: 'core=2'}), /reuse is forbidden/);
});

test('single-platform rerun isolates windows-x64 with zero Linux/macOS jobs', () => {
  const plan = computeReleasePlan({dryRun: true, prepareRunId: '100', platforms: 'windows-x64'});
  assert.equal(plan.publish_allowed, false);
  assert.deepEqual(plan.stage2_matrix.include.map(r => r.platform), ['windows-x64']);
  assert.deepEqual(plan.core_matrix.include.map(r => r.platform), ['windows-x64']);
  assert.deepEqual(plan.extras_matrix.include.map(r => r.platform), ['windows-x64']);
  assert.equal(plan.run_darwin_x64, false);
  assert.equal(plan.run_cross, false);
  assert.deepEqual(plan.package_matrix.include.map(r => r.key), ['win32-x64']);
});

test('breakpoint reuse skips completed upstream stages and tracks exact required artifacts', () => {
  const fromStage2 = computeReleasePlan({dryRun: true, prepareRunId: '100', platforms: 'windows-x64', reuse: 'stage2=200'});
  assert.equal(fromStage2.run_stage2, false);
  assert.equal(fromStage2.run_core, true);
  assert.equal(fromStage2.run_extras, true);
  assert.equal(fromStage2.core_input_artifact_prefix, 'stage2-sdk-');
  assert.equal(fromStage2.core_input_run_id, '200');
  assert.deepEqual(fromStage2.required_artifacts['200'], ['stage2-sdk-windows-x64']);

  const fromCore = computeReleasePlan({dryRun: true, prepareRunId: '100', platforms: 'windows-x64', reuse: 'core=300'});
  assert.equal(fromCore.run_stage2, false);
  assert.equal(fromCore.run_core, false);
  assert.equal(fromCore.run_extras, true);
  assert.equal(fromCore.core_run_id, '300');
  assert.deepEqual(fromCore.required_artifacts['300'], ['host-sdk-core-windows-x64']);

  const fromHost = computeReleasePlan({dryRun: true, prepareRunId: '100', platforms: 'windows-x64', reuse: 'host=400,cross=400'});
  assert.equal(fromHost.run_stage2, false);
  assert.equal(fromHost.run_core, false);
  assert.equal(fromHost.run_extras, false);
  assert.equal(fromHost.run_cross, false);
  assert.equal(fromHost.run_package, true);
  assert.equal(fromHost.host_run_id, '400');
  assert.deepEqual(fromHost.package_matrix.include.map(r => r.key), ['win32-x64', 'win32-x64-android', 'win32-x64-wasm', 'win32-x64-ohos']);
  assert.equal(fromHost.cross_run_ids['android-aarch64'], '400');
  assert.equal(fromHost.cross_run_ids['linux-x64'], '400');
});

test('fast 1-stage mode skips stage2, enables incremental cache, and requires seed_run_id', () => {
  assert.throws(() => computeReleasePlan({dryRun: true, prepareRunId: '100', bootstrapMode: 'fast'}), /requires a numeric seed_run_id/);
  assert.throws(() => computeReleasePlan({dryRun: true, prepareRunId: '100', bootstrapMode: 'full', seedRunId: '200'}), /only allowed when bootstrap_mode=fast/);

  const fast = computeReleasePlan({dryRun: true, prepareRunId: '100', platforms: 'windows-x64', bootstrapMode: 'fast', seedRunId: '500'});
  assert.equal(fast.publish_allowed, false);
  assert.equal(fast.incremental, true);
  assert.equal(fast.run_stage2, false);
  assert.equal(fast.run_core, true);
  assert.equal(fast.run_extras, true);
  assert.equal(fast.core_input_artifact_prefix, 'host-sdk-');
  assert.equal(fast.core_input_run_id, '500');
  assert.deepEqual(fast.required_artifacts['500'], ['cross-std-android-aarch64', 'cross-std-linux-x64', 'cross-std-ohos-aarch64', 'cross-std-ohos-x86_64', 'cross-std-wasm32-wasi', 'host-sdk-windows-x64']);
  const out = formatGithubOutputs(fast);
  assert.match(out, /^incremental=true$/m);
  assert.match(out, /^run_stage2=false$/m);
});

test('parsePlatforms and parseReuse reject invalid inputs cleanly', () => {
  assert.throws(() => parsePlatforms('solaris-sparc'), /unknown platform/);
  assert.throws(() => parseReuse('badtoken'), /invalid reuse token/);
  assert.throws(() => parseReuse('foo=123'), /unknown reuse key/);
  assert.throws(() => parseReuse('core=abc'), /invalid run id/);
  assert.throws(() => parseReuse('core=1,core=2'), /duplicate reuse key/);
});

test('build-compiler rejects --incremental on stage0 and clears release/bin before incremental stage3', t => {
  if (process.platform !== 'linux') return;
  const dir = fixture(t);
  const bad = spawnSync(process.execPath, [
    path.join(repo, 'build/build-compiler.mjs'),
    '--stage', 'stage0', '--incremental',
    '--host-sdk', dir, '--native', dir, '--out', path.join(dir, 'out'),
  ], {cwd: dir, encoding: 'utf8'});
  assert.notEqual(bad.status, 0);
  assert.match(bad.stderr, /--incremental is not supported for stage0/);

  // Positive control: stage3 --incremental clears stale release/bin and forwards --incremental to cjpm.
  const src = path.join(dir, 'src'), parent = path.join(dir, 'parent'), host = path.join(dir, 'host');
  const nat = path.join(dir, 'native'), std = path.join(dir, 'std'), out = path.join(dir, 'out'), target = path.join(dir, 'stage3.target');
  const log = path.join(dir, 'cjpm-log.json'), preload = path.join(dir, 'preload.mjs');
  const tuple = 'linux_x86_64_cjnative';
  put(path.join(src, 'cjpm.toml'), '[package]\ncompile-option = "-O2"\n');
  put(path.join(src, 'packages/cjc/cjpm.toml'), '[package]\nlink-option = ""\n');
  put(path.join(src, 'packages/basic/src/Version.cj'), 'public let CANGJIE_VERSION: String = "0.0.1"\n');
  put(path.join(src, 'packages/chir/src/Enums.cj'), fs.readFileSync(path.join(repo, 'packages/chir/src/Enums.cj'), 'utf8'));
  put(path.join(src, 'schema/StdxChirFormat.fbs'), 'table Dummy {}\n');
  put(path.join(src, 'runtime_shim/build_shim.mjs'), 'process.exit(0);\n');
  for (const obj of ['cjselfhost_llvmshim', 'cjc_llvm_backend', 'cjc_runtime_config', 'cjc_heap_defaults', 'cjc_mimalloc']) {
    put(path.join(src, 'runtime_shim/' + obj + '.o'), 'obj');
  }
  put(path.join(parent, '.compiler-exec/runtime/lib/' + tuple + '/libcangjie-runtime.so'), 'rt');
  put(path.join(parent, 'libexec/compiler/cjcj-stage1'), 'bin');
  for (const rel of ['bin/cjc', 'bin/cjc-frontend', 'bin/cjcj-stage1', 'tools/bin/chir-dis']) {
    put(path.join(parent, rel), 'entry');
    put(path.join(parent, rel + '.entry'), 'entry');
  }
  put(path.join(host, 'LICENSE'), 'lic');
  put(path.join(host, 'Open_Source_Software_Notice.docx'), 'oss');
  put(path.join(host, 'tools/bin/cjpm'), 'cjpm');
  put(path.join(nat, 'third_party/llvm/lib/libLLVM-15.so'), 'llvm');
  put(path.join(nat, 'third_party/llvm/fixed-llc/cjselfhost_llvmshim.o'), 'shim');
  put(path.join(nat, 'third_party/flatbuffers/bin/flatc'), 'flatc');
  put(path.join(std, 'runtime/lib/' + tuple + '/libcangjie-runtime.so'), 'rt');
  put(path.join(std, 'lib/' + tuple + '/libcangjie-std.a'), 'std');
  // Pre-seed stale binary in target/release/bin to verify build-compiler deletes it before cjpm runs!
  put(path.join(target, 'release/bin/cjc'), 'stale-cjc');
  put(path.join(target, 'release/basic@cjcj/basic@cjcj.cjo'), 'cached-cjo');

  put(preload, `import fs from 'node:fs';
import path from 'node:path';
import cp from 'node:child_process';
cp.spawnSync = (cmd, args) => {
  if (cmd === 'git') return {status: 0, stdout: '0123456789abcdef0123456789abcdef01234567\\n'};
  if (cmd === process.execPath && args[0].endsWith('build_shim.mjs')) return {status: 0};
  if (cmd.endsWith('/tools/bin/cjpm')) {
    const staleBinExists = fs.existsSync(${JSON.stringify(path.join(target, 'release/bin/cjc'))});
    const cachedCjoExists = fs.existsSync(${JSON.stringify(path.join(target, 'release/basic@cjcj/basic@cjcj.cjo'))});
    fs.writeFileSync(${JSON.stringify(log)}, JSON.stringify({args, staleBinExists, cachedCjoExists}));
    fs.mkdirSync(${JSON.stringify(path.join(target, 'release/bin'))}, {recursive: true});
    fs.writeFileSync(${JSON.stringify(path.join(target, 'release/bin/cjc'))}, 'fresh-cjc');
    return {status: 0};
  }
  if (args.includes('-std=c++17')) {
    fs.writeFileSync(args[args.indexOf('-o') + 1], 'launcher');
    return {status: 0};
  }
  if (cmd.endsWith('/flatc')) return {status: 0};
  throw Error('unexpected command: ' + cmd + ' ' + JSON.stringify(args));
};`);

  const child = spawnSync(process.execPath, [
    '--import', preload,
    path.join(repo, 'build/build-compiler.mjs'),
    '--stage', 'stage3', '--platform', 'linux-x64',
    '--source', src, '--sdk', parent, '--std', std, '--native', nat, '--host-sdk', host,
    '--target-dir', target, '--incremental', '--version', '0.0.2', '--out', out,
  ], {cwd: dir, encoding: 'utf8'});
  assert.equal(child.status, 0, child.stderr);
  const info = JSON.parse(fs.readFileSync(log, 'utf8'));
  assert.equal(info.staleBinExists, false, 'stale release/bin/cjc must be deleted before cjpm --incremental');
  assert.equal(info.cachedCjoExists, true, 'cached package cjo must remain intact for cjpm --incremental');
  assert.ok(info.args.includes('--incremental'), 'cjpm must receive --incremental');
});

test('withWindowsCompilerLinks deterministic mode uses fixed .native-link response path and cleans up', async t => {
  const dir = fixture(t), src = path.join(dir, 'src'), sdk = path.join(dir, 'sdk'), mingw = path.join(dir, 'mingw');
  put(path.join(src, 'packages/cjc/cjpm.toml'), '[package]\nlink-option = "${CANGJIE_HOME}/third_party/llvm/lib/libLLVM-15.so -lstdc++"\n');
  put(path.join(sdk, 'third_party/llvm/bin/libLLVM-15.dll'), 'llvm');
  put(path.join(sdk, 'third_party/llvm/bin/libLLVM-Foundation-15.dll'), 'llvm-foundation');
  put(path.join(mingw, 'x86_64-w64-mingw32/lib/libc++.dll.a'), 'cxx');
  put(path.join(mingw, 'x86_64-w64-mingw32/lib/libunwind.dll.a'), 'unwind');

  let seenToml = '';
  const changes = await withWindowsCompilerLinks(src, sdk, mingw, () => {
    seenToml = fs.readFileSync(path.join(src, 'packages/cjc/cjpm.toml'), 'utf8');
  }, {deterministic: true});
  assert.equal(changes['packages/cjc/cjpm.toml'].rsp, '.native-link/cjc.rsp');
  assert.match(seenToml, /link-option = "@\.native-link\/cjc\.rsp"/);
  assert.equal(fs.existsSync(path.join(src, '.native-link')), false);
});
