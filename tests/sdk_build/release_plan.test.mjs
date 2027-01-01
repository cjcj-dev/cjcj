import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { releaseProvenance } from '../../build/ci/release-provenance.mjs';
import { RELEASE_STDLIB_SHARDS } from '../../build/ci/config.mjs';
import { parseCliArgs, repo } from '../../build/common.mjs';
import { RELEASE_TARGETS } from '../../build/lib/platforms.mjs';
import {CROSS_STD_UPLOAD_SLOTS, computeReleasePlan, crossStdJobs, formatGithubOutputs, resolveReleasePlan} from '../../build/release-plan.mjs';
import {CORE_HOSTS, CROSS_STD_BUILDS, DARWIN_X64_CORE_HOST, EXTRAS_HOSTS} from '../../build/ci/config.mjs';
import {parsePlatforms, parseResume} from '../../build/ci/plans.mjs';
import {isWasmStdxPackTarget} from '../../build/package/layout.mjs';
import {buildWindowsCompilerOverrideLinkOption} from '../../build/compiler/windows.mjs';

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-release-plan-'));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  return dir;
}

// Every supported cjpm lists these flags; build-compiler refuses one that does not.
function putCjpm(file) {
  put(file, '#!/bin/sh\necho "--opt-level --override-compile-option --override-link-option"\n');
  fs.chmodSync(file, 0o755);
}

function put(file, content = 'fixture') {
  fs.mkdirSync(path.dirname(file), {recursive: true});
  fs.writeFileSync(file, content);
}

const linux = {skip: process.platform !== 'linux'};

test('release.yml keeps at most 8 workflow_dispatch inputs, guards publish/cancel, and avoids ../ in actions/cache paths', linux, () => {
  const res = spawnSync('/usr/bin/python3', [
    '-c',
    'import json,sys,yaml; w=yaml.safe_load(sys.stdin); print(json.dumps({"inputs": list(w["on"]["workflow_dispatch"]["inputs"].keys()), "jobs": w["jobs"]}))',
  ], {input: fs.readFileSync(path.join(repo, '.github/workflows/release.yml')), encoding: 'utf8'});
  assert.equal(res.status, 0, res.stderr);
  const parsed = JSON.parse(res.stdout);
  assert.ok(parsed.inputs.length <= 8, `expected <=8 workflow_dispatch inputs, got ${parsed.inputs.length}: ${parsed.inputs.join(', ')}`);
  assert.match(parsed.jobs.publish.if, /startsWith\(inputs\.mode, 'publish-'\)/);
  assert.match(parsed.jobs.publish.if, /needs\.plan\.outputs\.publish_allowed == 'true'/);
  for (const [name, job] of Object.entries(parsed.jobs)) {
    // always() alone would run a job after a cancel; every use must also check cancelled().
    if (/\balways\s*\(/.test(job.if ?? '')) assert.match(job.if, /\balways\(\) && !cancelled\(\) && needs\.plan\.result == 'success'/, name);
    for (const step of job.steps || []) {
      if (step.uses?.startsWith('actions/cache/')) {
        assert.doesNotMatch(String(step.with?.path || ''), /\.\./, `${name}/${step.name}: actions/cache path must not contain '..'`);
      }
    }
  }
});

test('publish modes fail closed on any shortcut and produces full clean release plan', () => {
  const full = computeReleasePlan({mode: 'publish-release', bootstrap: 'full', prepareRunId: '48219181432'});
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
  const linuxRunners = {'linux-x64': 'ubuntu-22.04', 'linux-aarch64': 'ubuntu-22.04-arm'};
  for (const matrix of [full.stage2_matrix, full.core_matrix, full.extras_matrix, full.package_matrix]) {
    const linuxJobs = matrix.include.filter(row => Object.hasOwn(linuxRunners, row.host ?? row.platform));
    assert.deepEqual(new Set(linuxJobs.map(row => row.host ?? row.platform)), new Set(Object.keys(linuxRunners)));
    for (const row of linuxJobs) assert.equal(row.runner, linuxRunners[row.host ?? row.platform]);
  }

  assert.throws(() => computeReleasePlan({mode: 'publish-release', prepareRunId: '1', platforms: 'windows-x64'}), /platforms filter is forbidden/);
  for (const mode of ['publish-prerelease', 'publish-release', 'publish-draft', 'publish-draft-release']) {
    assert.equal(computeReleasePlan({mode, prepareRunId: '1'}).publish_allowed, true, mode);
    assert.throws(() => computeReleasePlan({mode, prepareRunId: '1', platforms: 'linux-x64,darwin-arm64'}), /platforms filter is forbidden/, mode);
    for (const resume of ['seed=2', 'stage2=2', 'core=2', 'host=2', 'cross=2', 'ci=2', 'seed=2,host=3']) {
      assert.throws(() => computeReleasePlan({mode, prepareRunId: '1', resume}), /resume is forbidden/, `${mode} ${resume}`);
    }
  }
  // An explicit full platform list is not a shortcut.
  assert.equal(computeReleasePlan({mode: 'publish-release', prepareRunId: '1', platforms: 'all'}).package_matrix.include.length, RELEASE_TARGETS.length);
  assert.throws(() => computeReleasePlan({mode: 'publish', prepareRunId: '1'}), /invalid mode/);
  assert.throws(() => computeReleasePlan({mode: 'verify', prepareRunId: 'latest'}), /invalid prepare_run_id/);
  assert.throws(() => computeReleasePlan({mode: 'verify', prepareRunId: '0'}), /invalid prepare_run_id/);
});

test('single-platform rerun routes windows-x64 core to ubuntu-24.04 cross-build and skips Windows stage2', () => {
  const plan = computeReleasePlan({mode: 'verify', bootstrap: 'full', prepareRunId: '100', platforms: 'windows-x64'});
  assert.equal(plan.publish_allowed, false);
  assert.deepEqual(plan.stage2_matrix.include.map(r => r.platform), ['linux-x64']);
  assert.deepEqual(plan.core_matrix.include, [{platform: 'windows-x64', runner: 'ubuntu-24.04', seed_platform: 'linux-x64'}]);
  assert.deepEqual(plan.extras_matrix.include, [{platform: 'windows-x64', runner: 'windows-2025'}]);
  assert.equal(plan.run_darwin_x64, false);
  assert.equal(plan.run_cross, false);
  assert.deepEqual(plan.package_matrix.include.map(r => r.key), ['win32-x64']);
});

test('breakpoint reuse skips completed upstream stages and tracks exact required artifacts', () => {
  const fromStage2 = computeReleasePlan({mode: 'verify', prepareRunId: '100', platforms: 'windows-x64', resume: 'stage2=200'});
  assert.equal(fromStage2.run_stage2, false);
  assert.equal(fromStage2.run_core, true);
  assert.equal(fromStage2.run_extras, true);
  assert.equal(fromStage2.core_input_artifact_prefix, 'stage2-sdk-');
  assert.equal(fromStage2.core_input_run_id, '200');
  assert.deepEqual(fromStage2.required_artifacts['200'], ['stage2-sdk-linux-x64']);

  const fromCore = computeReleasePlan({mode: 'verify', prepareRunId: '100', platforms: 'windows-x64', resume: 'core=300'});
  assert.equal(fromCore.run_stage2, false);
  assert.equal(fromCore.run_core, false);
  assert.equal(fromCore.run_extras, true);
  assert.equal(fromCore.core_run_id, '300');
  assert.deepEqual(fromCore.required_artifacts['300'], ['host-sdk-core-windows-x64']);

  const fromHost = computeReleasePlan({mode: 'verify', prepareRunId: '100', platforms: 'windows-x64', resume: 'host=400,cross=400'});
  assert.equal(fromHost.run_stage2, false);
  assert.equal(fromHost.run_core, false);
  assert.equal(fromHost.run_extras, false);
  assert.equal(fromHost.run_cross, false);
  assert.equal(fromHost.run_package, true);
  assert.equal(fromHost.host_run_id, '400');
  assert.deepEqual(fromHost.package_matrix.include.map(r => r.key), ['win32-x64', 'win32-x64-android', 'win32-x64-wasm', 'win32-x64-ohos']);
  assert.equal(fromHost.cross_run_ids['android-aarch64'], '400');
  assert.equal(fromHost.cross_run_ids['linux-x64'], '400');

  // Exhaustive reuse combinations must never leave dangling current-run artifacts.
  const fullCoreReuseAll = computeReleasePlan({mode: 'verify', prepareRunId: '100', resume: 'core=300'});
  assert.equal(fullCoreReuseAll.run_stage2, false);
  assert.equal(fullCoreReuseAll.run_core, false);
  // resume=core skips the Intel core too; only host-sdk-extras-darwin-x64 runs and consumes it.
  assert.equal(fullCoreReuseAll.run_darwin_x64, false);
  assert.equal(fullCoreReuseAll.run_extras_darwin_x64, true);
  assert.ok(fullCoreReuseAll.required_artifacts['300'].includes('host-sdk-core-darwin-x64'));
  assert.equal(fullCoreReuseAll.linux_sdk_artifact, 'host-sdk-core-linux-x64');
  assert.equal(fullCoreReuseAll.linux_sdk_run_id, '300');
  assert.equal(fullCoreReuseAll.run_cross, true);
  assert.equal(fullCoreReuseAll.cross_stage2_artifact_prefix, 'host-sdk-core-');
  assert.equal(fullCoreReuseAll.cross_stage2_run_id, '300');
  assert.ok(fullCoreReuseAll.required_artifacts['300'].includes('host-sdk-core-darwin-arm64'));

  const fullHostNoCross = computeReleasePlan({mode: 'verify', prepareRunId: '100', platforms: 'linux-x64', resume: 'host=400'});
  assert.equal(fullHostNoCross.run_stage2, false);
  assert.equal(fullHostNoCross.run_core, false);
  assert.equal(fullHostNoCross.run_cross, true);
  assert.equal(fullHostNoCross.cross_stage2_artifact_prefix, 'host-sdk-');
  assert.equal(fullHostNoCross.cross_stage2_run_id, '400');
  assert.ok(fullHostNoCross.required_artifacts['400'].includes('host-sdk-linux-x64'));

  const fastHostNoCross = computeReleasePlan({mode: 'fast', prepareRunId: '100', platforms: 'linux-x64', resume: 'seed=500,host=400'});
  assert.equal(fastHostNoCross.run_core, false);
  assert.equal(fastHostNoCross.run_cross, true);
  assert.equal(fastHostNoCross.cross_stage2_artifact_prefix, 'host-sdk-');
  assert.equal(fastHostNoCross.cross_stage2_run_id, '400');

  assert.throws(() => computeReleasePlan({mode: 'fast', prepareRunId: '100', resume: 'seed=500,stage2=200'}), /resume\.stage2 is forbidden/);

  // Dropped package target (linux-x64-ohos needs windows-x64 overlay) must not leak stale keys into cross_run_ids.
  const linOnly = computeReleasePlan({mode: 'verify', prepareRunId: '100', platforms: 'linux-x64'});
  assert.equal(linOnly.package_matrix.include.some(t => t.key === 'linux-x64-ohos'), false);
  assert.equal('ohos-aarch64' in linOnly.cross_run_ids, false);
});

test('fast 1-stage mode skips stage2, enables incremental cache, and requires resume seed=', () => {
  assert.throws(() => computeReleasePlan({mode: 'fast', prepareRunId: '100'}), /mode=fast requires resume seed=/);
  assert.throws(() => computeReleasePlan({mode: 'verify', prepareRunId: '100', resume: 'seed=200'}), /resume\.seed is only allowed in mode=fast/);

  const fast = computeReleasePlan({mode: 'fast', prepareRunId: '100', platforms: 'windows-x64', resume: 'seed=500'});
  assert.equal(fast.publish_allowed, false);
  assert.equal(fast.incremental, true);
  assert.equal(fast.run_stage2, false);
  assert.equal(fast.run_core, true);
  assert.equal(fast.run_extras, true);
  assert.equal(fast.core_input_artifact_prefix, 'host-sdk-');
  assert.equal(fast.core_input_run_id, '500');
  assert.deepEqual(fast.required_artifacts['500'], ['cross-std-android-aarch64', 'cross-std-linux-x64', 'cross-std-ohos-aarch64', 'cross-std-ohos-x86_64', 'cross-std-wasm32-js', 'cross-std-wasm32-wasi', 'cross-std-wasm32-wasip2', 'cross-std-wasm32-wasip3', 'host-sdk-linux-x64']);
  const out = formatGithubOutputs(fast);
  assert.match(out, /^incremental=true$/m);
  assert.match(out, /^run_stage2=false$/m);
});

test('release modes map to publish/prerelease/draft flags and outputs refuse unresolved run ids', () => {
  const expected = {
    verify: [false, false, false, 'seed'],
    'publish-prerelease': [true, true, false, 'seed'],
    'publish-release': [true, false, false, 'seed'],
    'publish-draft': [true, true, true, 'seed'],
    'publish-draft-release': [true, false, true, 'seed'],
  };
  for (const [mode, [publish, prerelease, draft, bootstrap]] of Object.entries(expected)) {
    const plan = computeReleasePlan({mode, prepareRunId: '100'});
    assert.deepEqual([plan.publish_allowed, plan.prerelease, plan.draft, plan.bootstrap_mode], [publish, prerelease, draft, bootstrap], mode);
  }
  assert.equal(computeReleasePlan({prepareRunId: '100'}).mode, 'verify');

  // 'auto' defers Prepare resolution: required_artifacts omit it, prepare_artifacts lists it.
  const auto = computeReleasePlan({mode: 'publish-release', bootstrap: 'full'});
  assert.equal(auto.prepare_run_id, 'auto');
  assert.equal(Object.keys(auto.required_artifacts).length, 0);
  assert.ok(auto.prepare_artifacts.includes('native-base-darwin-x64'));
  assert.ok(auto.prepare_artifacts.includes('runtime-tests-linux-aarch64'));
  assert.throws(() => formatGithubOutputs(auto), /unresolved prepare_run_id/);
  const resolved = computeReleasePlan({mode: 'publish-release', bootstrap: 'full', prepareRunId: '100'});
  assert.deepEqual(resolved.required_artifacts['100'], auto.prepare_artifacts);

  // A publish plan never leaves the planner without a CI attestation.
  assert.throws(() => formatGithubOutputs(resolved), /without a CI attestation/);
  const out = formatGithubOutputs({...resolved, ci_run_id: '777'});
  assert.match(out, /^mode=publish-release$/m);
  assert.match(out, /^publish_allowed=true$/m);
  assert.match(out, /^prerelease=false$/m);
  assert.match(out, /^ci_run_id=777$/m);

  const rehearsal = computeReleasePlan({mode: 'verify', prepareRunId: '100', resume: 'ci=42'});
  assert.equal(rehearsal.ci_run_id, '42');
  assert.equal(rehearsal.publish_allowed, false);
});

test('parsePlatforms and parseResume reject invalid inputs cleanly', () => {
  assert.throws(() => parsePlatforms('solaris-sparc'), /unknown platform/);
  assert.throws(() => parseResume('badtoken'), /invalid resume token/);
  assert.throws(() => parseResume('foo=123'), /unknown resume key/);
  assert.throws(() => parseResume('core=abc'), /invalid run id/);
  assert.throws(() => parseResume('core=1,core=2'), /duplicate resume key/);
});

test('build-compiler rejects --incremental on stage1 and keeps the cached target directory for incremental stage3', t => {
  if (process.platform !== 'linux') return;
  const dir = fixture(t);
  const bad = spawnSync(process.execPath, [
    path.join(repo, 'build/build-compiler.mjs'),
    '--stage', 'stage1', '--incremental',
    '--host-sdk', dir, '--native', dir, '--out', path.join(dir, 'out'),
  ], {cwd: dir, encoding: 'utf8'});
  assert.notEqual(bad.status, 0);
  assert.match(bad.stderr, /--incremental is not supported for stage1/);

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
  put(path.join(src, 'schema/chir-attributes.txt'));
  put(path.join(src, 'runtime_shim/build_shim.mjs'), 'process.exit(0);\n');
  for (const obj of ['cjselfhost_llvmshim', 'cjc_llvm_backend', 'cjc_runtime_config', 'cjc_heap_defaults', 'cjc_mimalloc']) {
    put(path.join(src, 'runtime_shim/' + obj + '.o'), 'obj');
  }
  put(path.join(src, 'runtime_shim/libcjselfhost_support.a'), 'support-archive');
  put(path.join(parent, 'bin/cjc'), 'bin');
  put(path.join(parent, 'bin/cjc-frontend'), 'bin');
  put(path.join(parent, 'tools/bin/chir-dis'), 'bin');
  put(path.join(host, 'LICENSE'), 'lic');
  put(path.join(host, 'Open_Source_Software_Notice.docx'), 'oss');
  putCjpm(path.join(host, 'tools/bin/cjpm'));
  put(path.join(nat, 'third_party/llvm/lib/libLLVM.so.23.1'), 'llvm');
  put(path.join(nat, 'third_party/llvm/runtime_shim/cjselfhost_llvmshim.o'), 'shim');
  put(path.join(nat, 'third_party/flatbuffers/bin/flatc'), 'flatc');
  put(path.join(std, 'runtime/lib/' + tuple + '/libcangjie-runtime.so'), 'rt');
  const stdArchive = 'lib/' + tuple + '/libcangjie-std.a';
  put(path.join(std, stdArchive), 'std');
  const sourceEpoch = 1700000000;
  fs.utimesSync(path.join(std, stdArchive), sourceEpoch, sourceEpoch);
  assert.equal(spawnSync('git', ['init', '-q', src]).status, 0);
  // cjpm --incremental decides what to relink, so build-compiler leaves target/release alone.
  put(path.join(target, 'release/bin/cjc'), 'stale-cjc');
  put(path.join(target, 'release/basic@cjcj/basic@cjcj.cjo'), 'cached-cjo');

  put(preload, `import fs from 'node:fs';
import path from 'node:path';
import cp from 'node:child_process';
cp.spawnSync = (cmd, args, opts = {}) => {
  if (cmd === 'git') return {status: 0, stdout: '0123456789abcdef0123456789abcdef01234567\\n'};
  if (cmd === process.execPath && args[0].endsWith('build_shim.mjs')) {
    fs.writeFileSync(${JSON.stringify(log)} + '.shim', JSON.stringify({version: opts.env?.CJCJ_CANGJIE_VERSION ?? null}));
    return {status: 0};
  }
  if (cmd.endsWith('/tools/bin/cjpm')) {
    const staleBinExists = fs.existsSync(${JSON.stringify(path.join(target, 'release/bin/cjc'))});
    const cachedCjoExists = fs.existsSync(${JSON.stringify(path.join(target, 'release/basic@cjcj/basic@cjcj.cjo'))});
    const version = fs.statSync(${JSON.stringify(path.join(src, 'packages/basic/src/Version.cj'))});
    const stdlib = fs.statSync(${JSON.stringify(path.join(out, stdArchive))});
    fs.writeFileSync(${JSON.stringify(log)}, JSON.stringify({
      args, staleBinExists, cachedCjoExists, versionMtime: version.mtimeMs, stdlibMtime: stdlib.mtimeMs,
      versionText: fs.readFileSync(${JSON.stringify(path.join(src, 'packages/basic/src/Version.cj'))}, 'utf8'),
      cjpmVersionEnv: opts.env?.CJCJ_CANGJIE_VERSION ?? null,
    }));
    fs.mkdirSync(${JSON.stringify(path.join(target, 'release/bin'))}, {recursive: true});
    fs.writeFileSync(${JSON.stringify(path.join(target, 'release/bin/cjc'))}, 'fresh-cjc');
    return {status: 0};
  }
  throw Error('unexpected command: ' + cmd + ' ' + JSON.stringify(args));
};`);

  const child = spawnSync(process.execPath, [
    '--import', preload,
    path.join(repo, 'build/build-compiler.mjs'),
    '--stage', 'stage3', '--platform', 'linux-x64',
    '--source', src, '--sdk', parent, '--std', std, '--native', nat, '--host-sdk', host,
    '--target-dir', target, '--incremental', '--version', '0.0.2', '--out', out,
  ], {cwd: dir, encoding: 'utf8', env: { ...process.env, CJCJ_CACHE_SOURCE_EPOCH: String(sourceEpoch) }});
  assert.equal(child.status, 0, child.stderr);
  const info = JSON.parse(fs.readFileSync(log, 'utf8'));
  assert.equal(info.staleBinExists, true, 'the previous release/bin/cjc must remain for cjpm --incremental');
  assert.equal(info.cachedCjoExists, true, 'cached package cjo must remain intact for cjpm --incremental');
  // The version is compiled into runtime_shim/cjc_runtime_config.o; Version.cj stays untouched
  // (content and mtime), so a VERSION bump never invalidates incremental package state.
  assert.equal(info.versionText, 'public let CANGJIE_VERSION: String = "0.0.1"\n');
  assert.notEqual(info.versionMtime, sourceEpoch * 1000);
  assert.deepEqual(JSON.parse(fs.readFileSync(log + '.shim', 'utf8')), {version: '0.0.2'});
  assert.equal(info.cjpmVersionEnv, null, 'CJCJ_CANGJIE_VERSION must not reach cjpm/sccache fingerprints');
  assert.equal(info.stdlibMtime, sourceEpoch * 1000);
  assert.ok(info.args.includes('--incremental'), 'cjpm must receive --incremental');

  // Behavioral fail-closed proof: when source state cannot be hashed (non-git checkout),
  // build-compiler wipes the cached target and drops --incremental instead of reusing stale outputs,
  // while leaving read-only manifests untouched on non-split builds.
  const noGitSrc = path.join(dir, 'src-nogit'), noGitOut = path.join(dir, 'out-nogit');
  const noGitTarget = path.join(dir, 'target-nogit'), noGitLog = path.join(dir, 'nogit.json');
  fs.cpSync(src, noGitSrc, { recursive: true, filter: (p) => path.basename(p) !== '.git' });
  fs.chmodSync(path.join(noGitSrc, 'cjpm.toml'), 0o444);
  fs.chmodSync(path.join(noGitSrc, 'packages/cjc/cjpm.toml'), 0o444);
  t.after(() => {
    for (const rel of ['cjpm.toml', 'packages/cjc/cjpm.toml']) {
      try { fs.chmodSync(path.join(noGitSrc, rel), 0o644); } catch {}
    }
  });
  put(path.join(noGitTarget, 'release/bin/cjc'), 'stale-cjc');
  const noGitPreload = path.join(dir, 'preload-nogit.mjs');
  put(noGitPreload, `import fs from 'node:fs';
import cp from 'node:child_process';
cp.spawnSync = (cmd, args) => {
  if (cmd === 'git') return {status: 0, stdout: '0123456789abcdef0123456789abcdef01234567\\n'};
  if (cmd === process.execPath && args[0].endsWith('build_shim.mjs')) return {status: 0};
  if (cmd.endsWith('/tools/bin/cjpm')) {
    fs.writeFileSync(${JSON.stringify(noGitLog)}, JSON.stringify({
      args,
      staleTargetExists: fs.existsSync(${JSON.stringify(path.join(noGitTarget, 'release/bin/cjc'))}),
    }));
    fs.mkdirSync(${JSON.stringify(path.join(noGitTarget, 'release/bin'))}, {recursive: true});
    fs.writeFileSync(${JSON.stringify(path.join(noGitTarget, 'release/bin/cjc'))}, 'clean-cjc');
    return {status: 0};
  }
  throw Error('unexpected command: ' + cmd + ' ' + JSON.stringify(args));
};`);
  const fallback = spawnSync(process.execPath, [
    '--import', noGitPreload,
    path.join(repo, 'build/build-compiler.mjs'),
    '--stage', 'stage3', '--platform', 'linux-x64',
    '--source', noGitSrc, '--sdk', parent, '--std', std, '--native', nat, '--host-sdk', host,
    '--target-dir', noGitTarget, '--incremental', '--version', '0.0.2', '--out', noGitOut,
  ], { cwd: dir, encoding: 'utf8' });
  assert.equal(fallback.status, 0, fallback.stderr);
  const fbInfo = JSON.parse(fs.readFileSync(noGitLog, 'utf8'));
  assert.equal(fbInfo.staleTargetExists, false, 'stale target must be wiped when source stamping fails');
  assert.equal(fbInfo.args.includes('--incremental'), false, '--incremental must be dropped when source stamping fails');
});

test('the Windows link override uses the fixed .native-link response path', async t => {
  const dir = fixture(t), src = path.join(dir, 'src'), sdk = path.join(dir, 'win sdk'), mingw = path.join(dir, 'mingw');
  put(path.join(src, 'cjpm.toml'), '[workspace]\nmembers = ["packages/cjc"]\n');
  put(path.join(src, 'packages/cjc/cjpm.toml'), '[package]\nlink-option = "runtime_shim/cjselfhost_llvmshim.o"\n[target.x86_64-w64-mingw32]\nlink-option = "--stack=0x4000000 ${CANGJIE_HOME}/third_party/llvm/bin/libLLVM-23.1.dll ${CANGJIE_HOME}/third_party/llvm/bin/libLLVM-Foundation-23.1.dll ${CANGJIE_HOME}/bin/libc++.dll ${CANGJIE_HOME}/bin/libunwind.dll"\n');
  put(path.join(sdk, 'third_party/llvm/bin/libLLVM-23.1.dll'), 'llvm');
  put(path.join(sdk, 'third_party/llvm/bin/libLLVM-Foundation-23.1.dll'), 'llvm-foundation');
  put(path.join(mingw, 'x86_64-w64-mingw32/lib/libc++.dll.a'), 'cxx');
  put(path.join(mingw, 'x86_64-w64-mingw32/lib/libunwind.dll.a'), 'unwind');

  const link = await buildWindowsCompilerOverrideLinkOption(src, sdk, mingw, path.join(src, '.native-link'));
  assert.equal(link, 'runtime_shim/cjselfhost_llvmshim.o --stack=0x4000000 @.native-link/cjc.rsp');
  assert.ok(fs.existsSync(path.join(src, '.native-link/cjc.rsp')));
});

test('Linux->Windows stage3 cross-build uses Linux cjpm/llvm-readobj and mingw32 clang++', t => {
  if (process.platform !== 'linux' || process.arch !== 'x64') return;
  const dir = fixture(t), src = path.join(dir, 'src'), parent = path.join(dir, 'linux-stage2');
  const linuxHost = path.join(dir, 'linux-host'), winHost = path.join(dir, 'win-host');
  const nat = path.join(dir, 'win-native'), std = path.join(dir, 'win-std');
  const mingw = path.join(dir, 'win-mingw'), out = path.join(dir, 'out'), target = path.join(dir, 'stage3.target');
  const log = path.join(dir, 'win-cross-log.json'), preload = path.join(dir, 'preload.mjs');
  const tuple = 'windows_x86_64_cjnative';
  put(path.join(src, 'cjpm.toml'), '[workspace]\nmembers = ["packages/cjc"]\ncompile-option = "-O2"\n');
  put(path.join(src, 'packages/cjc/cjpm.toml'), '[package]\nlink-option = "runtime_shim/cjselfhost_llvmshim.o"\n[target.x86_64-w64-mingw32]\nlink-option = "--stack=0x4000000 ${CANGJIE_HOME}/third_party/llvm/bin/libLLVM-23.1.dll ${CANGJIE_HOME}/third_party/llvm/bin/libLLVM-Foundation-23.1.dll ${CANGJIE_HOME}/bin/libc++.dll ${CANGJIE_HOME}/bin/libunwind.dll"\n');
  put(path.join(src, 'packages/basic/src/Version.cj'), 'public let CANGJIE_VERSION: String = "0.0.1"\n');
  put(path.join(src, 'packages/chir/src/Enums.cj'), fs.readFileSync(path.join(repo, 'packages/chir/src/Enums.cj'), 'utf8'));
  put(path.join(src, 'schema/StdxChirFormat.fbs'), 'table Dummy {}\n');
  put(path.join(src, 'schema/chir-attributes.txt'));
  put(path.join(src, 'runtime_shim/build_shim.mjs'), 'process.exit(0);\n');
  for (const obj of ['cjselfhost_llvmshim', 'cjc_llvm_backend', 'cjc_runtime_config', 'cjc_heap_defaults', 'cjc_mimalloc']) {
    put(path.join(src, 'runtime_shim/' + obj + '.o'), 'obj');
  }
  put(path.join(src, 'runtime_shim/libcjselfhost_support.a'), 'support-archive');
  put(path.join(parent, 'bin/cjc'), 'linux-cjc');
  put(path.join(parent, 'third_party/flatbuffers/bin/flatc'), 'linux-flatc');
  putCjpm(path.join(linuxHost, 'tools/bin/cjpm'));
  put(path.join(winHost, 'LICENSE'), 'lic');
  put(path.join(winHost, 'Open_Source_Software_Notice.docx'), 'oss');
  put(path.join(nat, 'third_party/llvm/bin/libLLVM-23.1.dll'), 'llvm');
  put(path.join(nat, 'third_party/llvm/bin/libLLVM-Foundation-23.1.dll'), 'llvm-f');
  put(path.join(nat, 'third_party/llvm/runtime_shim/cjselfhost_llvmshim.o'), 'shim');
  const passes = 'third_party/llvm/lib/libcjcj-llvm-passes.a';
  put(path.join(nat, passes), 'coff-passes');
  put(path.join(parent, passes), 'elf-passes');
  put(path.join(std, 'runtime/lib/' + tuple + '/libcangjie-runtime.dll'), 'rt');
  put(path.join(std, 'lib/' + tuple + '/libcangjie-std.a'), 'std');
  put(path.join(std, 'modules/' + tuple + '/std/std.core.cjo'), 'cjo');
  put(path.join(std, 'third_party/flatbuffers/modules/flatbuffers.cjo'), 'fb');
  for (const f of ['crt2.o', 'dllcrt2.o', 'crtbegin.o', 'CRT_glob.o', 'crtend.o', 'libmsvcrt.a', 'libmingw32.a', 'libmingwex.a', 'libmoldname.a', 'libm.a', 'libpthread.a', 'libc++.dll.a', 'libunwind.dll.a']) {
    put(path.join(mingw, 'x86_64-w64-mingw32/lib', f), f);
  }
  put(path.join(mingw, 'x86_64-w64-mingw32/bin/libc++.dll'), 'cxx');
  put(path.join(mingw, 'x86_64-w64-mingw32/bin/libunwind.dll'), 'unwind');
  assert.equal(spawnSync('git', ['init', '-q', src]).status, 0);
  put(path.join(mingw, 'bin/llvm-readobj'), 'readobj');

  put(preload, `import fs from 'node:fs';
import cp from 'node:child_process';
const calls = [];
cp.spawnSync = (cmd, args, opts) => {
  calls.push({cmd, args, targetOs: opts?.env?.CJCJ_TARGET_OS, cc: opts?.env?.CC, cxx: opts?.env?.CXX,
    passes: opts?.env?.CJCJ_LLVM_PASSES_LIB});
  if (cmd === 'git') return {status: 0, stdout: '0123456789abcdef0123456789abcdef01234567\\n'};
  if (cmd === process.execPath && args[0].endsWith('build_shim.mjs')) return {status: 0};
  if (cmd.endsWith('/tools/bin/cjpm')) {
    const workspace = fs.readFileSync(opts.cwd + '/cjpm.toml', 'utf8');
    const member = /members = \\["([^"]+)"\\]/.exec(workspace)[1];
    calls.at(-1).workspace = workspace;
    calls.at(-1).manifest = fs.readFileSync(opts.cwd + '/' + member + '/cjpm.toml', 'utf8');
    calls.at(-1).original = fs.readFileSync(opts.cwd + '/packages/cjc/cjpm.toml', 'utf8');
    fs.mkdirSync(${JSON.stringify(path.join(target, 'x86_64-w64-mingw32/release/bin'))}, {recursive: true});
    fs.writeFileSync(${JSON.stringify(path.join(target, 'x86_64-w64-mingw32/release/bin/cjc.exe'))}, 'win-cjc');
    return {status: 0};
  }
  if (cmd.endsWith('/bin/llvm-readobj')) {
    const img = args[1] || '';
    const dll = img.endsWith('libc++.dll') ? 'libunwind.dll' : 'libc++.dll';
    fs.writeFileSync(${JSON.stringify(log)}, JSON.stringify(calls));
    return {status: 0, stdout: 'Import {\\n  Name: ' + dll + '\\n}\\n'};
  }
  throw Error('unexpected command: ' + cmd + ' ' + JSON.stringify(args));
};`);

  const child = spawnSync(process.execPath, [
    '--import', preload,
    path.join(repo, 'build/build-compiler.mjs'),
    '--stage', 'stage3', '--platform', 'windows-x64',
    '--source', src, '--sdk', parent, '--std', std, '--native', nat,
    '--host-sdk', linuxHost, '--windows-host', winHost,
    '--target-dir', target, '--incremental', '--version', '0.0.2', '--out', out,
  ], {cwd: dir, encoding: 'utf8', env: {...process.env, CJCJ_WINDOWS_TOOLCHAIN: mingw}});
  assert.equal(child.status, 0, child.stderr);
  const calls = JSON.parse(fs.readFileSync(log, 'utf8'));
  const shim = calls.find(c => c.args[0]?.endsWith('build_shim.mjs'));
  assert.equal(shim.targetOs, 'win32');
  assert.equal(shim.cc, path.join(mingw, 'bin/x86_64-w64-mingw32-clang'));
  assert.equal(shim.cxx, path.join(mingw, 'bin/x86_64-w64-mingw32-clang++'));
  // CANGJIE_HOME is the Linux SDK, whose passes archive is ELF.
  assert.equal(shim.passes, path.join(nat, passes));
  const cjpm = calls.find(c => c.cmd.endsWith('/tools/bin/cjpm'));
  const override = (flag) => cjpm.args[cjpm.args.indexOf(flag) + 1];
  assert.equal(override('--override-compile-option'), '--trimpath ' + JSON.stringify(src));
  assert.equal(fs.readFileSync(path.join(out, 'share/cjcj/runtime_shim/libcjselfhost_support.a'), 'utf8'), 'support-archive');
  for (const library of ['libLLVM-23.1.dll', 'libc++.dll.a', 'libunwind.dll.a'])
    assert.ok(override('--override-link-option').includes(library), library);
  assert.equal(cjpm.workspace, fs.readFileSync(path.join(src, 'cjpm.toml'), 'utf8'));
  assert.equal(cjpm.manifest, cjpm.original);
  assert.equal(cjpm.original, fs.readFileSync(path.join(src, 'packages/cjc/cjpm.toml'), 'utf8'));
  assert.ok(cjpm.args.includes('--target') && cjpm.args.includes('x86_64-w64-mingw32'));
  assert.ok(cjpm.args.includes('--incremental'));
  assert.ok(calls.some(c => c.cmd === path.join(mingw, 'bin/llvm-readobj')));
  assert.equal(calls.some(c => c.cmd.endsWith('/flatc')), false);
  assert.equal(fs.existsSync(path.join(out, 'include/flatbuffers/StdxChirFormat_generated.h')), false);
  assert.equal(fs.readFileSync(path.join(out, 'bin/cjc.exe'), 'utf8'), 'win-cjc');
  assert.equal(fs.readFileSync(path.join(out, 'bin/cjc-frontend.exe'), 'utf8'), 'win-cjc');
  assert.equal(fs.readFileSync(path.join(out, 'tools/bin/chir-dis.exe'), 'utf8'), 'win-cjc');
  assert.equal(fs.readFileSync(path.join(out, 'tools/bin/LSPMacroServer.exe'), 'utf8'), 'win-cjc');
  assert.equal(fs.existsSync(path.join(out, 'libexec')), false);
  assert.equal(fs.existsSync(path.join(out, '.compiler-exec')), false);
  assert.equal(fs.existsSync(path.join(out, 'bin/cjc.exe.entry')), false);
});

test('Linux->Windows final-stdlib cross-build stages MinGW libs, skips flatc .exe, and checks Windows macro DLLs', t => {
  if (process.platform !== 'linux' || process.arch !== 'x64') return;
  const dir = fixture(t), src = path.join(dir, 'src'), sdk = path.join(dir, 'linux-stage2');
  const rt = path.join(dir, 'win-runtime'), nat = path.join(dir, 'win-native');
  const mingw = path.join(dir, 'win-mingw'), inc = path.join(dir, 'win-include'), out = path.join(dir, 'out');
  const log = path.join(dir, 'win-std-log.json'), preload = path.join(dir, 'preload.mjs');
  const tuple = 'windows_x86_64_cjnative';
  put(path.join(src, 'std/CMakeLists.txt'), 'option(CANGJIE_SKIP_FIND_OPENSSL "Do not look for OpenSSL package" OFF)\n');
  put(path.join(src, 'std/libs/std/ast/native/CMakeLists.txt'), 'set(FLATC_EXECUTABLE ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc)\n');
  put(path.join(src, 'std/libs/cmake/MakeCJNATIVEStdSharedLib.cmake'), 'if(WIN32)\n  list(APPEND set_env_path "LIBRARY_PATH=${CMAKE_BINARY_DIR}/lib/;${ENV_LIBRARY_PATH}")\nendif()\n');
  put(path.join(src, 'pcre2/CMakeLists.txt'), 'pcre2');
  put(path.join(sdk, 'schema/StdAstFormat.fbs'), 'fbs');
  put(path.join(sdk, 'include/flatbuffers/StdAstFormat_generated.h'), 'hdr');
  put(path.join(sdk, 'third_party/flatbuffers/bin/flatc'), 'linux-flatc');
  put(path.join(rt, 'lib/' + tuple + '/libcangjie-runtime.a'), 'rt-a');
  put(path.join(rt, 'runtime/lib/' + tuple + '/libcangjie-runtime.dll'), 'rt-dll');
  put(path.join(rt, 'include/Cangjie.h'), 'h');
  put(path.join(nat, 'lib/' + tuple + '/libcangjie-ast-support.a'), 'ast');
  put(path.join(inc, 'cangjie/CHIR/IR/AttributeInfo.h'), 'class AttributeInfo {};\n');
  for (const f of ['crt2.o', 'dllcrt2.o', 'crtbegin.o', 'CRT_glob.o', 'crtend.o', 'libmsvcrt.a', 'libmingw32.a', 'libmingwex.a', 'libmoldname.a', 'libm.a', 'libpthread.a', 'libc++.dll.a', 'libunwind.dll.a']) {
    put(path.join(mingw, 'x86_64-w64-mingw32/lib', f), f);
  }
  put(preload, `import fs from 'node:fs';
import path from 'node:path';
import cp from 'node:child_process';
const calls = [];
cp.spawnSync = (cmd, args, opts) => {
  if (args[1] === 'build.py') {
    calls.push({args, cangjieHome: opts?.env?.CANGJIE_HOME, pathEnv: opts?.env?.PATH});
    if (args[2] === 'install') {
      const prefix = args[args.indexOf('--prefix') + 1];
      const files = [
        'modules/${tuple}/std/std.core.cjo',
        'modules/${tuple}/std/std.ast.cjo',
        'modules/${tuple}/std/std.unittest.testmacro.cjo',
        'modules/${tuple}/std/std.unittest.mock.mockmacro.cjo',
        'modules/${tuple}/std/std.deriving.cjo',
        'lib/${tuple}/libcangjie-std-core.a',
        'lib/libstdFFI.dll',
        'runtime/lib/${tuple}/libcangjie-std-core.dll',
        'runtime/lib/${tuple}/libcangjie-std-unittest.testmacro.dll',
        'runtime/lib/${tuple}/libcangjie-std-unittest.mock.mockmacro.dll',
        'runtime/lib/${tuple}/libcangjie-std-deriving.dll',
      ];
      for (const rel of files) {
        const dest = path.join(prefix, rel);
        fs.mkdirSync(path.dirname(dest), {recursive: true});
        fs.writeFileSync(dest, 'ok');
      }
      fs.writeFileSync(${JSON.stringify(log)}, JSON.stringify(calls));
    }
    return {status: 0};
  }
  return {status: 0};
};`);

  const child = spawnSync(process.execPath, [
    '--import', preload,
    path.join(repo, 'build/build-stdlib.mjs'),
    '--stage', 'final-stdlib', '--platform', 'windows-x64',
    '--sources', src, '--runtime', rt, '--native', nat, '--sdk', sdk, '--include', inc, '--out', out,
  ], {cwd: dir, encoding: 'utf8', env: {...process.env, CJCJ_WINDOWS_TOOLCHAIN: mingw}});
  assert.equal(child.status, 0, child.stderr);
  const calls = JSON.parse(fs.readFileSync(log, 'utf8'));
  const buildCall = calls.find(c => c.args[2] === 'build');
  assert.ok(buildCall.args.includes('--target') && buildCall.args.includes('windows-x86_64'));
  assert.equal(buildCall.args[buildCall.args.indexOf('--target-toolchain') + 1], path.join(mingw, 'bin'));
  assert.equal(buildCall.args[buildCall.args.indexOf('--target-sysroot') + 1], mingw);
  assert.equal(fs.readFileSync(path.join(src, 'std/CMakeLists.txt'), 'utf8'),
    'option(CANGJIE_SKIP_FIND_OPENSSL "Do not look for OpenSSL package" OFF)\n');
  assert.equal(fs.readFileSync(path.join(src, 'std/libs/std/ast/native/CMakeLists.txt'), 'utf8'),
    'set(FLATC_EXECUTABLE ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc)\n');
  assert.equal(fs.readFileSync(path.join(src, 'std/libs/cmake/MakeCJNATIVEStdSharedLib.cmake'), 'utf8'),
    'if(WIN32)\n  list(APPEND set_env_path "LIBRARY_PATH=${CMAKE_BINARY_DIR}/lib/;${ENV_LIBRARY_PATH}")\nendif()\n');
  assert.ok(fs.existsSync(path.join(out, 'runtime/lib/' + tuple + '/libcangjie-std-deriving.dll')));
});

function loadReleaseWorkflow(name = 'release') {
  const res = spawnSync('/usr/bin/python3', [
    '-c',
    'import json,sys,yaml; print(json.dumps(yaml.safe_load(sys.stdin)))',
  ], {input: fs.readFileSync(path.join(repo, '.github/workflows', name + '.yml')), encoding: 'utf8'});
  assert.equal(res.status, 0, res.stderr);
  return JSON.parse(res.stdout);
}

for (const [workflow, job, fragment] of [
  ['release', 'host-sdk-extras-tools-darwin-x64', 'tools,stdx,compiler'],
  ['release', 'host-sdk-extras-stdx-darwin-x64', 'repos stdx,compiler'],
  ['release-host-sdk', 'stdlib-shard', 'std,cjcjRuntime,pcre2'],
  ['release', 'host-sdk-extras-tools-darwin', 'tools,stdx,compiler'],
  ['release', 'host-sdk-extras-stdx-darwin', 'repos stdx,compiler'],
  ['release', 'cross-std-linux', 'std,cjcjRuntime,pcre2'],
]) {
  test(`parallel sources in ${job}`, () => {
    const step = loadReleaseWorkflow(workflow).jobs[job].steps.find(s => s.run?.includes(fragment));
    assert.match(step.run, /setup\.mjs sources .* --parallel$/m);
  });
}

test('parallel sources overlap, preserve overrides and propagate checkout failures', {skip: process.platform === 'win32'}, t => {
  const dir = fixture(t);
  const sha = 'a'.repeat(40);
  fs.writeFileSync(path.join(dir, 'git'), `#!/usr/bin/env node
    const fs = require('node:fs');
    const dest = process.argv[3];
    if (process.argv.includes('fetch')) {
      fs.writeFileSync(dest + '/started', process.argv.at(-1));
      const deadline = Date.now() + 5000;
      while (!['std','cjcj-runtime','pcre2'].every(name => fs.existsSync(dest + '/../' + name + '/started'))) {
        if (Date.now() > deadline) process.exit(1);
        Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10);
      }
    }
    if (process.argv.includes('checkout') && process.env.FAIL_CHECKOUT && dest.endsWith('/cjcj-runtime')) process.exit(2);
  `, {mode: 0o755});
  for (const fail of ['', 'yes']) {
    const out = path.join(dir, fail || 'ok');
    const result = spawnSync(process.execPath, ['build/setup.mjs', 'sources', '--out', out,
      '--repos', 'std,cjcjRuntime,pcre2,compiler', '--override', `std=${sha}`, '--parallel'],
      {cwd: repo, encoding: 'utf8', env: {...process.env, PATH: `${dir}:${process.env.PATH}`, FAIL_CHECKOUT: fail}});
    if (fail) {
      assert.notEqual(result.status, 0);
      assert.match(result.stderr, /fetch cjcjRuntime failed/);
    } else {
      assert.equal(result.status, 0, result.stderr);
      assert.equal(fs.readFileSync(path.join(out, 'std/started'), 'utf8'), sha);
      assert.ok(fs.existsSync(path.join(out, 'compiler/started')));
    }
  }
});

// Faithful GitHub Actions job-level `if:` evaluator for release.yml DAG simulation.
function evalJobIf(expr, {jobName, declaredNeeds, planOutputs, outputs = {plan: planOutputs}, results, inputs, cancelled}) {
  if (!expr) return declaredNeeds.every(dep => results[dep] === 'success');
  const trimmed = String(expr).trim().replace(/^\$\{\{\s*([\s\S]*?)\s*\}\}$/, '$1');
  const hasStatusFn = /\b(?:always|cancelled|success|failure)\s*\(/.test(trimmed);
  // GitHub Actions implicitly prepends `success()` unless a status check function is present.
  if (!hasStatusFn && !declaredNeeds.every(dep => results[dep] === 'success')) return false;

  const tokens = [];
  const re = /(?:(&&|\|\||==|!=|[()!])|'([^']*)'|([A-Za-z_][\w.-]*(?:\(\))?))/gy;
  let pos = 0;
  while (pos < trimmed.length) {
    while (pos < trimmed.length && /\s/.test(trimmed[pos])) pos++;
    if (pos >= trimmed.length) break;
    if (trimmed.slice(pos).startsWith('startsWith(')) {
      const m = /^startsWith\(\s*inputs\.([A-Za-z_]\w*)\s*,\s*'([^']*)'\s*\)/.exec(trimmed.slice(pos));
      assert.ok(m, `${jobName}: unsupported startsWith in if: ${trimmed.slice(pos)}`);
      tokens.push({type: 'bool', value: String(inputs[m[1]] ?? '').startsWith(m[2])});
      pos += m[0].length;
      continue;
    }
    re.lastIndex = pos;
    const m = re.exec(trimmed);
    assert.ok(m && m.index === pos, `${jobName}: unexpected token in if: ${trimmed.slice(pos)}`);
    pos = re.lastIndex;
    if (m[1]) tokens.push({type: 'op', value: m[1]});
    else if (m[2] !== undefined) tokens.push({type: 'str', value: m[2]});
    else tokens.push({type: 'ident', value: m[3]});
  }

  let idx = 0;
  const peek = () => tokens[idx];
  const consume = () => tokens[idx++];
  const resolveIdent = (name) => {
    if (name === 'cancelled()') return cancelled;
    if (name === 'always()') return true;
    const resMatch = /^needs\.([\w-]+)\.result$/.exec(name);
    if (resMatch) {
      assert.ok(declaredNeeds.includes(resMatch[1]), `${jobName}: if references undeclared need '${resMatch[1]}'`);
      return results[resMatch[1]];
    }
    const outMatch = /^needs\.([\w-]+)\.outputs\.([\w-]+)$/.exec(name);
    if (outMatch) {
      const [, dep, output] = outMatch;
      assert.ok(declaredNeeds.includes(dep), `${jobName}: if references undeclared need '${dep}'`);
      if (dep === 'plan') assert.ok(Object.hasOwn(outputs.plan, output), `${jobName}: unknown plan output '${output}'`);
      return outputs[dep]?.[output] ?? '';
    }
    if (name.startsWith('inputs.')) return inputs[name.slice('inputs.'.length)];
    throw Error(`${jobName}: unsupported identifier '${name}' in if`);
  };
  const parseAtom = () => {
    const t = consume();
    assert.ok(t, `${jobName}: unexpected end of if expression`);
    if (t.type === 'op' && t.value === '(') {
      const v = parseOr();
      assert.equal(consume()?.value, ')', `${jobName}: missing ')'`);
      return v;
    }
    if (t.type === 'op' && t.value === '!') return !parseAtom();
    if (t.type === 'bool') return t.value;
    if (t.type === 'str') return t.value;
    if (t.type === 'ident') return resolveIdent(t.value);
    throw Error(`${jobName}: unexpected token ${JSON.stringify(t)}`);
  };
  const parseCmp = () => {
    const left = parseAtom();
    if (peek()?.type === 'op' && (peek().value === '==' || peek().value === '!=')) {
      const op = consume().value;
      const right = parseAtom();
      return op === '==' ? left === right : left !== right;
    }
    return Boolean(left);
  };
  const parseAnd = () => {
    let v = parseCmp();
    while (peek()?.type === 'op' && peek().value === '&&') { consume(); const rhs = parseCmp(); v = v && rhs; }
    return v;
  };
  const parseOr = () => {
    let v = parseAnd();
    while (peek()?.type === 'op' && peek().value === '||') { consume(); const rhs = parseAnd(); v = v || rhs; }
    return v;
  };
  const out = parseOr();
  assert.equal(idx, tokens.length, `${jobName}: trailing tokens in if`);
  return Boolean(out);
}

test('Release routes all five hosts to independent final stdlib shard pipelines', linux, () => {
  const { jobs } = loadReleaseWorkflow();
  const plan = computeReleasePlan({ bootstrap: 'full', prepareRunId: '100' });
  const hosts = [];
  for (const [name, rows] of [
    ['host-sdk-linux-x64', [{ platform: jobs['host-sdk-linux-x64'].with.platform, runner: jobs['host-sdk-linux-x64'].with.runner }]],
    ['host-sdk-linux-aarch64', [{ platform: jobs['host-sdk-linux-aarch64'].with.platform, runner: jobs['host-sdk-linux-aarch64'].with.runner }]],
    ['host-sdk-windows-x64', [{ platform: jobs['host-sdk-windows-x64'].with.platform, runner: jobs['host-sdk-windows-x64'].with.runner }]],
    ['host-sdk-core-darwin', plan.core_darwin_matrix.include],
    ['host-sdk-darwin-x64', [{ platform: jobs['host-sdk-darwin-x64'].with.platform, runner: jobs['host-sdk-darwin-x64'].with.runner }]],
  ]) {
    const job = jobs[name];
    assert.equal(job.uses, './.github/workflows/release-host-sdk.yml');
    if (job.strategy) {
      assert.equal(job.with.platform, '${{ matrix.platform }}');
      assert.equal(job.with.runner, '${{ matrix.runner }}');
    }
    const shards = JSON.parse(job.with.stdlib_shards);
    for (const { platform, runner } of rows) hosts.push({ platform, runner, shards });
  }
  assert.deepEqual(hosts.map(({ platform }) => platform).sort(), [
    'darwin-arm64', 'darwin-x64', 'linux-aarch64', 'linux-x64', 'windows-x64',
  ]);
  // Five hosts share GitHub's 20 concurrent runners: more shards than that queue in a second wave.
  assert.equal(hosts.reduce((jobs, { shards }) => jobs + shards.length, 0), 20);
  for (const { platform, runner, shards } of hosts) {
    assert.deepEqual(shards, [...RELEASE_STDLIB_SHARDS], platform);
    if (!platform.startsWith('linux-')) assert.equal(runner, 'ubuntu-24.04', platform);
  }
  // Dedicated per-host jobs stay in sync with CORE_HOSTS / DARWIN_X64_CORE_HOST / EXTRAS_HOSTS.
  for (const host of [...CORE_HOSTS.filter(({ platform }) => !platform.startsWith('darwin-')), DARWIN_X64_CORE_HOST]) {
    const w = jobs[`host-sdk-${host.platform}`].with;
    assert.deepEqual({ platform: w.platform, runner: w.runner, seed_platform: w.seed_platform }, host, host.platform);
  }
  for (const host of EXTRAS_HOSTS.filter(({ platform }) => !platform.startsWith('darwin-'))) {
    for (const half of ['stdx', 'tools']) {
      assert.equal(jobs[`host-sdk-extras-${half}-${host.platform}`]['runs-on'], host.runner, `${half}-${host.platform}`);
    }
  }
  const reused = computeReleasePlan({
    bootstrap: 'full', prepareRunId: '100', prepareHostCores: ['linux-x64', 'linux-aarch64'],
  });
  assert.equal(reused.run_core_linux_x64, false);
  assert.equal(reused.run_core_linux_aarch64, false);
  assert.equal(reused.run_core_windows_x64, true);
  // With Linux cores reused from Prepare, cross-std-*-from-core never waits for Windows core.
  const simReusedLinux = simulateReleaseDag({ jobs }, reused);
  assert.equal(simReusedLinux.results['host-sdk-linux-x64'], 'skipped');
  assert.equal(simReusedLinux.results['host-sdk-linux-aarch64'], 'skipped');
  assert.equal(simReusedLinux.results['host-sdk-windows-x64'], 'success');
  assert.equal(simReusedLinux.startTime['cjpm-host-from-core'], simReusedLinux.endTime['stage2-linux']);
  assert.equal(simReusedLinux.startTime['cross-std-linux-from-core'], simReusedLinux.endTime['cjpm-host-from-core']);
  assert.ok(simReusedLinux.startTime['cross-std-linux-from-core'] < simReusedLinux.endTime['host-sdk-windows-x64']);
  assert.equal(simReusedLinux.startTime['cross-std-darwin-from-core'], simReusedLinux.endTime['stage2-linux']);
  // When stage2 is also skipped, host cjpm and iOS can start immediately after plan.
  const reusedSeeded = computeReleasePlan({
    bootstrap: 'seed', prepareRunId: '100', prepareHostCores: ['linux-x64', 'linux-aarch64'],
  });
  const simReusedSeeded = simulateReleaseDag({ jobs }, reusedSeeded);
  assert.equal(simReusedSeeded.startTime['cjpm-host-from-core'], simReusedSeeded.endTime.plan);
  assert.equal(simReusedSeeded.startTime['cross-std-linux-from-core'], simReusedSeeded.endTime['cjpm-host-from-core']);
  assert.equal(simReusedSeeded.startTime['cross-std-darwin-from-core'], simReusedSeeded.endTime.plan);
  const onlyReused = computeReleasePlan({
    bootstrap: 'full', prepareRunId: '100', prepareHostCores: ['linux-x64', 'linux-aarch64'],
    platforms: 'linux-x64,linux-aarch64',
  });
  const simOnlyReused = simulateReleaseDag({ jobs }, onlyReused);
  assert.equal(simOnlyReused.results['host-sdk-linux-x64'], 'skipped');
  assert.equal(simOnlyReused.results['host-sdk-linux-aarch64'], 'skipped');
  assert.equal(simOnlyReused.results['host-sdk-windows-x64'], 'skipped');
});

test('Release final stdlib cache hits skip the entire shard matrix and fan-in tolerates shard failures', linux, () => {
  const { jobs } = loadReleaseWorkflow('release-host-sdk');
  const names = ['stdlib-cache-probe', 'stdlib-shard', 'host-sdk-core'];
  const [probe, shard, core] = names.map(name => jobs[name]);
  assert.ok(names.every(name => jobs[name]['runs-on'] === '${{ inputs.runner }}'));
  assert.equal(shard.needs, names[0]);
  assert.deepEqual(core.needs, names.slice(0, 2));
  assert.equal(shard['continue-on-error'], true);
  assert.equal(shard.strategy['fail-fast'], false);
  assert.equal(shard.strategy.matrix.shard, '${{ fromJSON(inputs.stdlib_shards) }}');
  const lookup = probe.steps.find(s => s.id === 'std_cache');
  const compilerTree = probe.steps.find(s => s.id === 'compiler_tree');
  const stdKey = probe.steps.find(s => s.id === 'std_key');
  const restore = core.steps.find(s => s.id === 'std_cache');
  assert.ok(compilerTree && stdKey);
  assert.match(compilerTree.run, /find \.\.\/stage2 -type f/);
  assert.equal(stdKey.env.RUNTIME_REFS, undefined);
  assert.match(stdKey.run, /final-std-v6-\$PLATFORM-\$COMPILER_TREE-\$STDLIB_SHA-\$RECIPE/);
  assert.doesNotMatch(stdKey.run, /bootstrap_mode|seed_run_id|github\.sha/);
  assert.equal(stdKey.env.COMPILER_TREE, '${{ steps.compiler_tree.outputs.hash }}');
  assert.equal(stdKey.env.STDLIB_SHA, '${{ steps.std_pins.outputs.stdlib }}');
  assert.equal(lookup.uses, 'actions/cache/restore@v6.1.0');
  assert.equal(lookup.with['lookup-only'], true);
  assert.equal(lookup.with.key, '${{ steps.std_key.outputs.key }}');
  assert.equal(restore.with.key, '${{ needs.stdlib-cache-probe.outputs.key }}');
  assert.equal(lookup.with.path, restore.with.path);
  assert.equal(probe.if, undefined);
  assert.equal(restore.if, "needs.stdlib-cache-probe.outputs.key != ''");
  const shouldRun = (jobName, { hit, results = {}, cancelled = false, inputs = {} } = {}) => {
    const job = jobs[jobName];
    return evalJobIf(job.if, {
      jobName, declaredNeeds: [job.needs ?? []].flat(), results, cancelled, inputs,
      outputs: { 'stdlib-cache-probe': { hit } },
    });
  };
  for (const inputs of [
    { bootstrap_mode: 'full', incremental: false },
    { bootstrap_mode: 'seed', incremental: false },
    { bootstrap_mode: 'fast', incremental: true },
  ]) assert.equal(shouldRun(names[0], { inputs }), true);
  assert.equal(shouldRun(names[1], { hit: 'true', results: { [names[0]]: 'success' } }), false);
  assert.equal(shouldRun(names[1], { hit: 'false', results: { [names[0]]: 'success' } }), true);
  for (const result of ['skipped', 'failure'])
    assert.equal(shouldRun(names[1], { results: { [names[0]]: result } }), true);
  for (const result of ['skipped', 'failure', 'success'])
    assert.equal(shouldRun(names[2], { results: { [names[0]]: 'success', [names[1]]: result } }), true);
  assert.equal(shouldRun(names[2], { cancelled: true }), false);
  assert.equal(core.steps.find(s => s.id === 'std_shards')['continue-on-error'], true);
});

const hostSdkSteps = (job) => loadReleaseWorkflow('release-host-sdk').jobs[job].steps;

function runStep(step, cwd, env) {
  const output = path.join(cwd, 'github-output');
  fs.writeFileSync(output, '');
  const res = spawnSync('bash', ['-eo', 'pipefail', '-c', step.run], {
    cwd, encoding: 'utf8', env: { PATH: process.env.PATH, GITHUB_OUTPUT: output, ...env },
  });
  return { status: res.status, log: res.stdout + res.stderr, output: fs.readFileSync(output, 'utf8') };
}

test('a release seed identifies the stdlib cache by version and sha256 without downloading the SDK', linux, (t) => {
  const { jobs } = loadReleaseWorkflow('release-host-sdk');
  const probe = jobs['stdlib-cache-probe'];
  // ci-sdk-* and seed-run artifacts are not the hashed archive, so the gate checks the artifact name too.
  assert.equal(probe.env.RELEASE_SEED,
    "${{ inputs.seed_version != '' && inputs.seed_sha256 != '' && inputs.sdk_artifact == format('seed-sdk-{0}', inputs.seed_platform) }}");
  const heavy = probe.steps.filter((s) => s.uses?.startsWith('actions/download-artifact@') || /unpack-sdk/.test(s.run ?? ''));
  assert.equal(heavy.length, 2);
  for (const step of heavy) assert.equal(step.if, "env.RELEASE_SEED != 'true'", step.name);
  const tree = probe.steps.find((s) => s.id === 'compiler_tree');
  assert.equal(tree.if, undefined);
  assert.deepEqual(tree.env, { SEED_VERSION: '${{ inputs.seed_version }}', SEED_SHA256: '${{ inputs.seed_sha256 }}' });
  // Only the probe computes the key; restore and save reuse its output.
  for (const id of ['cache/restore', 'cache/save']) {
    const step = jobs['host-sdk-core'].steps.find((s) => s.uses?.startsWith(`actions/${id}@`) && s.with.path === '.final-std-cache');
    assert.equal(step.with.key, '${{ needs.stdlib-cache-probe.outputs.key }}', id);
  }

  const cwd = path.join(fixture(t), 'repo');
  fs.mkdirSync(cwd);
  const hash = (env) => {
    const { status, output, log } = runStep(tree, cwd, env);
    assert.equal(status, 0, log);
    return /^hash=([0-9a-f]{64})\n$/.exec(output)[1];
  };
  const seed = { RELEASE_SEED: 'true', SEED_VERSION: '0.0.4', SEED_SHA256: 'a'.repeat(64) };
  const base = hash(seed); // ../stage2 does not exist here.
  assert.equal(hash(seed), base);
  assert.notEqual(hash({ ...seed, SEED_VERSION: '0.0.5' }), base);
  assert.notEqual(hash({ ...seed, SEED_SHA256: 'b'.repeat(64) }), base);
  for (const bad of ['', 'A'.repeat(64), 'a'.repeat(63)])
    assert.notEqual(runStep(tree, cwd, { ...seed, SEED_SHA256: bad }).status, 0, `accepted '${bad}'`);
  put(path.join(cwd, '../stage2/bin/cjc'), 'one');
  const treeHash = hash({ RELEASE_SEED: 'false' });
  put(path.join(cwd, '../stage2/bin/cjc'), 'two');
  assert.notEqual(hash({ RELEASE_SEED: 'false' }), treeHash);
});

test('the plan job exports the verified seed digests and every host SDK caller forwards its own', linux, (t) => {
  const { jobs } = loadReleaseWorkflow();
  const fetch = jobs.plan.steps.find((s) => s.id === 'seed_sdks');
  assert.equal(jobs.plan.outputs.seed_sha256, '${{ steps.seed_sdks.outputs.sha256 }}');
  const callers = Object.entries(jobs).filter(([, job]) => job.uses?.endsWith('/release-host-sdk.yml'));
  assert.equal(callers.length, 5);
  for (const [name, job] of callers) {
    const platform = job.strategy ? 'matrix.seed_platform' : `'${job.with.seed_platform}'`;
    assert.equal(job.with.seed_version, '${{ needs.plan.outputs.seed_version }}', name);
    assert.equal(job.with.seed_sha256, `\${{ fromJSON(needs.plan.outputs.seed_sha256 || '{}')[${platform}] || '' }}`, name);
  }
  // Run the real step with a stubbed download.
  const cwd = fixture(t), temp = path.join(cwd, 'temp');
  put(path.join(cwd, 'build/ci.mjs'), '');
  put(path.join(temp, 'seed-sdk/linux-x64/release-sdk.tar.gz'), 'x64');
  put(path.join(temp, 'seed-sdk/linux-aarch64/release-sdk.tar.gz'), 'arm');
  const { status, output, log } = runStep(fetch, cwd, { RUNNER_TEMP: temp, SEED_VERSION: '0.0.4', SEED_PLATFORMS: 'linux-x64,linux-aarch64' });
  assert.equal(status, 0, log);
  const digest = (text) => createHash('sha256').update(text).digest('hex');
  assert.deepEqual(JSON.parse(/^sha256=(.*)\n$/.exec(output)[1]), { 'linux-x64': digest('x64'), 'linux-aarch64': digest('arm') });
});

test('stage 3 takes cjpm from the compiler SDK only when it is packaged and supports the CLI overrides', linux, (t) => {
  const steps = hostSdkSteps('host-sdk-core');
  const probe = steps.find((s) => s.id === 'sdk_cjpm');
  const at = (test) => steps.findIndex(test);
  const refresh = at((s) => s.name === 'Refresh the Linux runtime for a reused compiler');
  const linuxHost = at((s) => s.name === 'Install Linux cjpm host SDK for cross builds');
  const crossRuntime = at((s) => s.name === 'Build pure-Cangjie runtime for cross host stdlib');
  const stage3 = at((s) => s.name === 'Build stage 3');
  assert.ok(linuxHost >= 0 && linuxHost < crossRuntime, 'cross runtime builds require ../linux-host before running cjpm');
  assert.ok(refresh < at((s) => s === probe) && at((s) => s === probe) < stage3,
    'sdk_cjpm must probe after runtime refresh and before stage 3');
  const shardSteps = hostSdkSteps('stdlib-shard');
  const shardHost = shardSteps.findIndex((s) => s.name === 'Install Linux cjpm host SDK for cross builds');
  const shardCrossRt = shardSteps.findIndex((s) => s.name === 'Build pure-Cangjie runtime for cross host stdlib');
  assert.ok(shardHost >= 0 && shardHost < shardCrossRt, 'stdlib-shard must stage ../linux-host before cross build-runtime');

  // The flags a real cjcj-tools cjpm lists. compile-pipeline-parallel is a [profile.build] key, never a CLI flag.
  const overrides = ['--opt-level <value>', '--override-compile-option <value>', '--override-link-option <value>'];
  const usable = (files, help = `Options: ${overrides.join(' ')}`, exit = 0) => {
    const dir = fixture(t), cwd = path.join(dir, 'repo');
    fs.mkdirSync(cwd);
    fs.mkdirSync(path.join(dir, 'stage2'));
    for (const file of files) put(path.join(dir, 'stage2', file), `#!/bin/sh\necho '${help}'\nexit ${exit}\n`);
    if (files.includes('tools/bin/cjpm')) fs.chmodSync(path.join(dir, 'stage2/tools/bin/cjpm'), 0o755);
    const { status, output, log } = runStep(probe, cwd);
    assert.equal(status, 0, log);
    return output.trim();
  };
  const packaged = ['tools/bin/cjpm', 'LICENSE', 'Open_Source_Software_Notice.docx'];
  assert.equal(usable(packaged), 'usable=true');
  for (const help of ['--jobs <N>', '--compile-pipeline-parallel', ...overrides])
    assert.equal(usable(packaged, `Options: ${help}`), 'usable=false', help);
  assert.equal(usable(packaged, undefined, 1), 'usable=false', 'a cjpm that fails to run');
  assert.doesNotMatch(probe.run, /compile-pipeline-parallel/);
  for (const missing of packaged) assert.equal(usable(packaged.filter((f) => f !== missing)), 'usable=false', missing);

  const build = steps.find((s) => s.name === 'Build stage 3');
  assert.equal(build.env.SDK_CJPM, '${{ steps.sdk_cjpm.outputs.usable }}');
  const args = (platform, sdkCjpm) => {
    const dir = fixture(t), cwd = path.join(dir, 'repo');
    put(path.join(cwd, 'build/build-compiler.mjs'), 'console.log(JSON.stringify(process.argv.slice(2)));');
    const { status, log } = runStep(build, cwd, { PLATFORM: platform, SDK_CJPM: sdkCjpm, VERSION: '0.0.5' });
    assert.equal(status, 0, log);
    return parseCliArgs(JSON.parse(log)); // Rejects a repeated flag, like the real CLI.
  };
  for (const [platform, fallback, windows] of [
    ['linux-x64', '../base/host'], ['darwin-arm64', '../linux-host'], ['darwin-x64', '../linux-host'],
    ['windows-x64', '../linux-host', '../base/host'],
  ]) {
    for (const [flag, host] of [['true', '../stage2'], ['false', fallback], ['', fallback]]) {
      const parsed = args(platform, flag);
      assert.equal(parsed['host-sdk'], host, `${platform} ${flag}`);
      assert.equal(parsed['windows-host'], windows, `${platform} ${flag}`);
    }
  }
});

test('publish-draft verifies and publishes a draft in one Release run', linux, () => {
  const workflow = loadReleaseWorkflow();
  for (const inputs of [{ bootstrap: 'full' }, { bootstrap: 'seed', seedRunId: '90' }]) {
    const plan = computeReleasePlan({ mode: 'publish-draft', prepareRunId: '100', ...inputs });
    assert.equal(plan.publish_allowed, true);
    assert.equal(plan.draft, true);
    const { results } = simulateReleaseDag(workflow, plan);
    // Everything verify runs also runs here, then publish follows in the same run.
    const verify = simulateReleaseDag(workflow, computeReleasePlan({ mode: 'verify', prepareRunId: '100', ...inputs })).results;
    for (const [job, result] of Object.entries(verify)) if (job !== 'publish') assert.equal(results[job], result, job);
    assert.equal(verify.publish, 'skipped');
    for (const job of ['package', 'smoke-darwin-arm64', 'smoke-darwin-x64', 'publish']) assert.equal(results[job], 'success', job);
    for (const failed of [
      'smoke-darwin-arm64', 'smoke-darwin-x64', 'package-darwin', 'package-darwin-native', 'package-darwin-x64',
      'package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64',
    ])
      assert.equal(simulateReleaseDag(workflow, plan, { failJobs: [failed] }).results.publish, 'skipped', failed);
  }
  const publish = JSON.stringify(workflow.jobs.publish);
  assert.match(publish, /needs\.plan\.outputs\.draft/);
  assert.match(publish, /--draft/);
});

test('workflow, build, and SDK test sources use descriptive stage names', () => {
  const retiredStage = /(?<![a-z0-9])h\x31(?![a-z0-9])/i;
  assert.match(String.fromCharCode(72, 49) + '-bootstrap', retiredStage);
  for (const dir of ['.github/workflows', 'build', 'tests/sdk_build']) {
    for (const entry of fs.readdirSync(path.join(repo, dir), { recursive: true, withFileTypes: true })) {
      // Indexed LLVM counters are binary and can contain arbitrary byte pairs.
      if (!entry.isFile() || entry.name.endsWith('.profdata')) continue;
      const file = path.join(entry.parentPath, entry.name);
      assert.doesNotMatch(fs.readFileSync(file, 'utf8'), retiredStage, path.relative(repo, file));
    }
  }
});

function simulateReleaseDag(workflow, plan, {mode = plan.mode, failJobs = [], cancelled = false, sdkHit = true} = {}) {
  const jobs = workflow.jobs;
  const planJobOutputs = jobs.plan.outputs;
  const formattedPlan = plan.bootstrap_mode === 'seed'
    ? {...plan, seed: {runId: plan.seed_run_id || '90', sha: '0'.repeat(40)}, seed_run_id: plan.seed_run_id || '90'}
    : plan;
  const withCi = formattedPlan.publish_allowed ? {...formattedPlan, ci_run_id: formattedPlan.ci_run_id || '777'} : formattedPlan;
  const rawOutputs = Object.fromEntries(
    formatGithubOutputs(withCi).trim().split('\n').map(line => {
      const eq = line.indexOf('=');
      return [line.slice(0, eq), line.slice(eq + 1)];
    }),
  );
  // Every planner output exposed by plan job in release.yml must be emitted by formatGithubOutputs().
  for (const [key, value] of Object.entries(planJobOutputs)) {
    if (value.includes('steps.plan.outputs.')) assert.ok(Object.hasOwn(rawOutputs, key), `release.yml plan.outputs.${key} is not emitted by formatGithubOutputs`);
  }
  const durations = {
    plan: 1,
    'stage2-linux': 15,
    'apple-sdks-probe': 0,
    'apple-sdks-pack': 2,
    'host-sdk-linux-x64': 16,
    'host-sdk-linux-aarch64': 22,
    'host-sdk-windows-x64': 10,
    'host-sdk-core-darwin': 15,
    'host-sdk-extras-stdx-linux-x64': 6,
    'host-sdk-extras-tools-linux-x64': 6,
    'host-sdk-extras-linux-x64': 1,
    'host-sdk-extras-stdx-linux-aarch64': 7,
    'host-sdk-extras-tools-linux-aarch64': 7,
    'host-sdk-extras-linux-aarch64': 1,
    'host-sdk-extras-stdx-windows-x64': 9,
    'host-sdk-extras-tools-windows-x64': 9,
    'host-sdk-extras-windows-x64': 1,
    'host-sdk-extras-stdx-darwin': 8,
    'host-sdk-extras-tools-darwin': 8,
    'host-sdk-extras-darwin': 1,
    'host-sdk-darwin-x64': 20,
    'cross-std-linux': 10,
    'cross-std-darwin': 10,
    'cross-std-linux-from-core': 10,
    'cross-std-darwin-from-core': 10,
    'package-windows-native': 5,
    'package-windows-cross': 5,
    'package-linux-x64': 5,
    'package-linux-aarch64': 5,
    'package-darwin-native': 5,
    'package-darwin': 5,
    'package-darwin-x64': 5,
    publish: 1,
  };
  const failSet = new Set(failJobs);
  const results = {plan: failSet.has('plan') ? 'failure' : 'success'};
  const startTime = {plan: 0};
  const endTime = {plan: durations.plan};
  const remaining = new Set(Object.keys(jobs).filter(name => name !== 'plan'));
  while (remaining.size > 0) {
    let progressed = false;
    for (const jobName of [...remaining]) {
      const job = jobs[jobName];
      const needs = Array.isArray(job.needs) ? job.needs : job.needs ? [job.needs] : [];
      if (!needs.every(dep => Object.hasOwn(results, dep))) continue;
      remaining.delete(jobName);
      progressed = true;
      const shouldRun = evalJobIf(job.if, {
        jobName,
        declaredNeeds: needs,
        outputs: {
          plan: Object.fromEntries(Object.keys(planJobOutputs).map(k => [k, rawOutputs[k]])),
          'apple-sdks-probe': {hit: results['apple-sdks-probe'] === 'success' ? String(sdkHit) : ''},
        },
        results,
        inputs: {mode},
        cancelled,
      });
      const readyAt = Math.max(0, ...needs.map(dep => endTime[dep]));
      if (!shouldRun) {
        results[jobName] = 'skipped';
        startTime[jobName] = readyAt;
        endTime[jobName] = readyAt;
      } else {
        if (job.strategy?.matrix) {
          const m = /fromJSON\(needs\.plan\.outputs\.([\w-]+)\)/.exec(job.strategy.matrix);
          assert.ok(m, `${jobName}: unexpected matrix expression ${job.strategy.matrix}`);
          assert.ok(Object.hasOwn(planJobOutputs, m[1]), `${jobName}: missing plan.outputs.${m[1]}`);
          const matrix = JSON.parse(rawOutputs[m[1]]);
          assert.ok(matrix.include.length > 0, `${jobName}: scheduled to run with empty matrix`);
        }
        startTime[jobName] = readyAt;
        endTime[jobName] = readyAt + (durations[jobName] ?? 1);
        results[jobName] = failSet.has(jobName) ? 'failure' : 'success';
      }
    }
    assert.ok(progressed, `cyclic or unresolved needs among: ${[...remaining].join(', ')}`);
  }
  // Aggregate of the per-family package jobs: 'success' only if every planned family packaged.
  const families = [
    'package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64',
    'package-darwin-native', 'package-darwin', 'package-darwin-x64',
  ];
  results.package = families.every((job) => results[job] === 'success'
    || (plan[`run_${job.replaceAll('-', '_')}`] !== true && results[job] === 'skipped')) ? 'success' : 'skipped';
  return {results, startTime, endTime};
}

test('release package families partition package_matrix', () => {
  for (const plan of [
    computeReleasePlan({mode: 'publish-release', bootstrap: 'full', prepareRunId: '100'}),
    computeReleasePlan({mode: 'verify', bootstrap: 'full', prepareRunId: '100', platforms: 'windows-x64'}),
    computeReleasePlan({mode: 'verify', bootstrap: 'full', prepareRunId: '100', platforms: 'linux-x64'}),
    computeReleasePlan({mode: 'verify', bootstrap: 'full', prepareRunId: '100', platforms: 'darwin-x64'}),
  ]) {
    const keys = (m) => m.include.flatMap((r) => r.targets ?? [r.key]);
    const families = [
      plan.package_windows_native_matrix, plan.package_windows_cross_matrix,
      plan.package_linux_x64_matrix, plan.package_linux_aarch64_matrix,
      plan.package_darwin_native_matrix, plan.package_darwin_matrix, plan.package_darwin_x64_matrix,
    ];
    assert.deepEqual(families.flatMap(keys).sort(), plan.package_matrix.include.map((r) => r.key).sort());
    assert.ok(plan.package_windows_native_matrix.include.every((r) => r.host === 'windows-x64' && r.cross.length === 0));
    assert.ok(plan.package_windows_cross_matrix.include.every((r) => r.host === 'windows-x64' && r.cross.length > 0));
    assert.ok(plan.package_linux_x64_matrix.include.every((r) => r.host === 'linux-x64'));
    assert.ok(plan.package_linux_aarch64_matrix.include.every((r) => r.host === 'linux-aarch64'));
    assert.ok(plan.package_darwin_matrix.include.every((r) => r.host === 'darwin-arm64'));
    assert.ok(plan.package_darwin_x64_matrix.include.every((r) => r.host === 'darwin-x64'));
    assert.equal(plan.run_package_windows_native, plan.package_windows_native_matrix.include.length > 0);
    assert.equal(plan.run_package_windows_cross, plan.package_windows_cross_matrix.include.length > 0);
    assert.equal(plan.run_package_linux_x64, plan.package_linux_x64_matrix.include.length > 0);
    assert.equal(plan.run_package_linux_aarch64, plan.package_linux_aarch64_matrix.include.length > 0);
    assert.ok(plan.package_darwin_native_matrix.include.every((r) => r.host === 'darwin-arm64' && r.cross.length === 0), 'needs no cross std');
    assert.equal(plan.run_package_darwin_native, plan.package_darwin_native_matrix.include.length > 0);
    assert.equal(plan.run_package_darwin, plan.package_darwin_matrix.include.length > 0);
    assert.equal(plan.run_package_darwin_x64, plan.package_darwin_x64_matrix.include.length > 0);
  }
  const full = computeReleasePlan({mode: 'publish-release', bootstrap: 'seed', prepareRunId: '100'});
  const legs = (matrix) => matrix.include.map((r) => ({ key: r.key, targets: r.targets }));
  assert.deepEqual(full.package_windows_native_matrix.include.map((r) => r.key), ['win32-x64']);
  assert.deepEqual(full.package_windows_cross_matrix.include.map((r) => r.key).sort(), ['win32-x64-android', 'win32-x64-ohos', 'win32-x64-wasm']);
  assert.deepEqual(full.package_linux_x64_matrix.include.map((r) => r.key).sort(), ['linux-x64', 'linux-x64-android', 'linux-x64-ohos', 'linux-x64-wasm']);
  assert.deepEqual(full.package_linux_aarch64_matrix.include.map((r) => r.key), ['linux-arm64']);
  assert.deepEqual(legs(full.package_darwin_native_matrix), [{ key: 'darwin-arm64', targets: ['darwin-arm64'] }]);
  assert.deepEqual(legs(full.package_darwin_matrix), [
    { key: 'darwin-arm64-cross', targets: ['darwin-arm64-android', 'darwin-arm64-wasm', 'darwin-arm64-ohos', 'darwin-arm64-ios'] },
  ]);
});

test('release.yml decouples all five host lanes across full (with/without prepare reuse), seed, fast, subset, and failure scenarios', linux, () => {
  const workflow = loadReleaseWorkflow();
  const jobs = workflow.jobs;

  // Static structural invariants: each non-darwin host has its own independent core -> extras -> assembly chain.
  assert.deepEqual(jobs['stage2-linux'].needs, 'plan');
  assert.equal(jobs['stage2-darwin'], undefined, 'Darwin is cross-built from the Linux stage 2');
  const nonDarwinHosts = ['linux-x64', 'linux-aarch64', 'windows-x64'];
  for (const host of nonDarwinHosts) {
    assert.deepEqual(jobs[`host-sdk-${host}`].needs, ['plan', 'stage2-linux'], host);
    assert.deepEqual(jobs[`host-sdk-extras-stdx-${host}`].needs, ['plan', `host-sdk-${host}`], host);
    assert.deepEqual(jobs[`host-sdk-extras-tools-${host}`].needs, ['plan', `host-sdk-${host}`], host);
    assert.deepEqual(jobs[`host-sdk-extras-${host}`].needs,
      ['plan', `host-sdk-extras-stdx-${host}`, `host-sdk-extras-tools-${host}`], host);
  }
  const sdks = ['apple-sdks-probe', 'apple-sdks-pack'];
  assert.deepEqual(jobs['host-sdk-core-darwin'].needs, ['plan', 'stage2-linux', ...sdks]);
  for (const half of ['stdx', 'tools']) {
    assert.deepEqual(jobs[`host-sdk-extras-${half}-darwin`].needs, ['plan', 'host-sdk-core-darwin', ...sdks]);
    assert.deepEqual(jobs[`host-sdk-extras-${half}-darwin-x64`].needs, ['plan', 'host-sdk-darwin-x64', ...sdks]);
  }
  for (const arch of ['', '-x64']) {
    assert.deepEqual(jobs['host-sdk-extras-darwin' + arch].needs,
      ['plan', 'host-sdk-extras-stdx-darwin' + arch, 'host-sdk-extras-tools-darwin' + arch]);
  }
  assert.deepEqual(jobs['host-sdk-darwin-x64'].needs, ['plan', 'stage2-linux', ...sdks]);
  assert.deepEqual(jobs['cjpm-host'].needs, ['plan', 'stage2-linux']);
  assert.deepEqual(jobs['cross-std-linux'].needs, ['plan', 'cjpm-host']);
  assert.deepEqual(jobs['cross-std-darwin'].needs, ['plan', 'stage2-linux', ...sdks]);
  // All 7 cross-std-*-from-core targets depend ONLY on host-sdk-linux-x64 (never windows or arm64).
  assert.deepEqual(jobs['cjpm-host-from-core'].needs, ['plan', 'host-sdk-linux-x64']);
  assert.deepEqual(jobs['cross-std-linux-from-core'].needs, ['plan', 'cjpm-host-from-core']);
  assert.deepEqual(jobs['cross-std-darwin-from-core'].needs, ['plan', 'host-sdk-linux-x64', ...sdks]);
  // Packaging jobs depend strictly on their exact required producers.
  // cross-std-windows-x64 comes straight from host-sdk-windows-x64 (host-sdk-core), never waiting on Windows extras.
  assert.deepEqual(jobs['package-windows-native'].needs, ['plan', 'host-sdk-extras-stdx-windows-x64', 'host-sdk-extras-tools-windows-x64']);
  assert.deepEqual(jobs['package-linux-aarch64'].needs, ['plan', 'host-sdk-extras-linux-aarch64', 'host-sdk-windows-x64']);
  const resumedCoreWin = computeReleasePlan({ mode: 'verify', prepareRunId: '100', resume: 'core=300' });
  assert.equal(resumedCoreWin.cross_run_ids['windows-x64'], '300');
  assert.equal(resumedCoreWin.cross_run_ids['linux-x64'], '');
  // Only jobs that touch Mach-O wait for the Apple SDKs, so a cold SDK cache never delays the others.
  for (const [name, job] of Object.entries(jobs)) {
    const assembles = ['host-sdk-extras-darwin', 'host-sdk-extras-darwin-x64'].includes(name);
    const wantsSdks = /darwin/.test(name) && !/non-darwin|smoke/.test(name) && !assembles;
    assert.equal([job.needs].flat().includes('apple-sdks-pack'), wantsSdks, name);
  }

  // Partition invariants across modes.
  for (const plan of [
    computeReleasePlan({mode: 'publish-release', bootstrap: 'full', prepareRunId: '100'}),
    computeReleasePlan({mode: 'verify', bootstrap: 'full', prepareRunId: '100', prepareCiSdks: ['linux-x64', 'linux-aarch64']}),
    computeReleasePlan({mode: 'publish-release', bootstrap: 'seed', prepareRunId: '100'}),
    computeReleasePlan({mode: 'fast', prepareRunId: '100', resume: 'seed=500'}),
  ]) {
    const union = (a, b, key) => [...a.include.map(r => r[key]), ...b.include.map(r => r[key])].sort();
    assert.ok(plan.stage2_matrix.include.every(r => r.platform.startsWith('linux-')), 'stage 2 is Linux-only');
    assert.deepEqual(
      [...nonDarwinHosts.filter((h) => plan[`run_core_${h.replaceAll('-', '_')}`]), ...plan.core_darwin_matrix.include.map(r => r.platform)].sort(),
      plan.core_matrix.include.map(r => r.platform).sort(),
    );
    assert.deepEqual(
      [...nonDarwinHosts.filter((h) => plan[`run_extras_${h.replaceAll('-', '_')}`]), ...plan.extras_darwin_matrix.include.map(r => r.platform)].sort(),
      plan.extras_matrix.include.map(r => r.platform).sort(),
    );
    assert.deepEqual(union(plan.cross_linux_matrix, plan.cross_darwin_matrix, 'targets').flat(),
      plan.cross_matrix.include.flatMap(r => r.targets).sort());
    for (const row of plan.core_matrix.include) {
      assert.ok(row.seed_platform.startsWith('linux-'), `core ${row.platform} must use a Linux seed`);
    }
  }

  // 1. bootstrap=full WITH Prepare ci-sdk reuse: no stage 2 at all, every core starts right after the plan.
  const fullReused = computeReleasePlan({
    mode: 'verify', bootstrap: 'full', prepareRunId: '100', prepareCiSdks: ['linux-x64', 'linux-aarch64'],
  });
  assert.equal(fullReused.run_stage2, false);
  assert.equal(fullReused.cross_stage2_artifact_prefix, 'host-sdk-core-');
  assert.equal(fullReused.cross_needs_core, true);
  assert.equal(fullReused.run_core_linux_x64, true);
  assert.equal(fullReused.run_core_linux_aarch64, true);
  assert.equal(fullReused.run_core_windows_x64, true);
  assert.deepEqual(fullReused.core_darwin_matrix.include.map(r => r.platform), ['darwin-arm64']);
  const simReused = simulateReleaseDag(workflow, fullReused);
  assert.equal(simReused.results['stage2-linux'], 'skipped');
  assert.equal(simReused.results['apple-sdks-pack'], 'skipped', 'a cache hit requests no macOS runner');
  for (const host of nonDarwinHosts) {
    assert.equal(simReused.results[`host-sdk-${host}`], 'success', host);
    assert.equal(simReused.results[`host-sdk-extras-${host}`], 'success', host);
    assert.equal(simReused.startTime[`host-sdk-${host}`], simReused.endTime.plan,
      `host-sdk-${host} must start immediately after plan when stage2-linux is skipped`);
  }
  // Independent timing proof: Windows extras and native package never wait for slower Linux hosts,
  // and cross-std-*-from-core starts as soon as linux-x64 core finishes without waiting for arm64.
  assert.equal(simReused.startTime['host-sdk-extras-stdx-windows-x64'], simReused.endTime['host-sdk-windows-x64']);
  assert.ok(simReused.startTime['host-sdk-extras-tools-windows-x64'] < simReused.endTime['host-sdk-linux-x64'],
    'windows extras must not wait for slower linux-x64 core');
  assert.equal(simReused.startTime['package-windows-native'], simReused.endTime['host-sdk-extras-tools-windows-x64']);
  assert.ok(simReused.startTime['package-windows-native'] < simReused.endTime['host-sdk-extras-linux-x64'],
    'package-windows-native must not wait for linux-x64 assembly');
  assert.equal(simReused.startTime['cjpm-host-from-core'], simReused.endTime['host-sdk-linux-x64']);
  assert.equal(simReused.startTime['cross-std-linux-from-core'], simReused.endTime['cjpm-host-from-core']);
  assert.equal(simReused.startTime['cross-std-darwin-from-core'], simReused.endTime['host-sdk-linux-x64']);
  assert.ok(simReused.startTime['cross-std-linux-from-core'] < simReused.endTime['host-sdk-linux-aarch64'],
    'cross-std-from-core must not wait for slower linux-aarch64 core');
  assert.equal(simReused.results['cross-std-linux-from-core'], 'success');
  assert.equal(simReused.results['cross-std-linux'], 'skipped');
  assert.equal(simReused.results['host-sdk-core-darwin'], 'success');
  assert.equal(simReused.results['host-sdk-extras-darwin'], 'success');
  assert.equal(simReused.results['host-sdk-darwin-x64'], 'success');
  assert.equal(simReused.results['cross-std-darwin-from-core'], 'success');
  assert.equal(simReused.results['cross-std-darwin'], 'skipped');
  assert.equal(simReused.results.package, 'success');
  assert.equal(simReused.startTime['host-sdk-core-darwin'], simReused.endTime.plan);
  assert.equal(simReused.startTime['host-sdk-darwin-x64'], simReused.endTime.plan);
  // An empty cache packs the SDKs once; only the Darwin lanes wait for it.
  const simMiss = simulateReleaseDag(workflow, fullReused, {sdkHit: false});
  assert.equal(simMiss.results['apple-sdks-pack'], 'success');
  assert.equal(simMiss.startTime['host-sdk-core-darwin'], simMiss.endTime['apple-sdks-pack']);
  for (const host of nonDarwinHosts) assert.equal(simMiss.startTime[`host-sdk-${host}`], simMiss.endTime.plan, host);
  assert.equal(simMiss.results['smoke-darwin-arm64'], 'success');
  assert.equal(simMiss.results['smoke-darwin-x64'], 'success');

  // 2. bootstrap=full WITHOUT Prepare reuse: stage2-linux feeds every core and the iOS std.
  const fullCold = computeReleasePlan({mode: 'publish-release', bootstrap: 'full', prepareRunId: '100'});
  assert.equal(fullCold.cross_stage2_artifact_prefix, 'stage2-sdk-');
  assert.equal(fullCold.cross_needs_core, false);
  assert.deepEqual(fullCold.stage2_matrix.include.map(r => r.platform), ['linux-x64', 'linux-aarch64']);
  const simCold = simulateReleaseDag(workflow, fullCold);
  assert.equal(simCold.startTime['stage2-linux'], simCold.endTime.plan);
  for (const core of ['host-sdk-linux-x64', 'host-sdk-linux-aarch64', 'host-sdk-windows-x64', 'host-sdk-core-darwin', 'host-sdk-darwin-x64'])
    assert.equal(simCold.startTime[core], simCold.endTime['stage2-linux'], core);
  for (const lane of ['linux', 'darwin']) {
    assert.equal(simCold.results[`cross-std-${lane}`], 'success');
    assert.equal(simCold.results[`cross-std-${lane}-from-core`], 'skipped');
    assert.equal(simCold.startTime[`cross-std-${lane}`], simCold.endTime[lane === 'linux' ? 'cjpm-host' : 'stage2-linux']);
    assert.ok(simCold.startTime[`cross-std-${lane}`] < simCold.endTime['host-sdk-linux-x64']);
  }
  assert.equal(simCold.results.package, 'success');
  assert.equal(simCold.results['cjpm-host-from-core'], 'skipped');
  const failedHost = simulateReleaseDag(workflow, fullCold, {failJobs: ['cjpm-host']});
  assert.equal(failedHost.results['cross-std-linux'], 'skipped');
  assert.equal(failedHost.results.package, 'skipped');
  assert.equal(simCold.results.publish, 'success');
  assert.equal(simCold.results['smoke-darwin-arm64'], 'success');
  assert.equal(simCold.results['smoke-darwin-x64'], 'success');
  assert.equal(simCold.startTime['smoke-darwin-arm64'], Math.max(simCold.endTime['package-darwin-native'], simCold.endTime['package-darwin']));
  assert.equal(simCold.startTime['smoke-darwin-x64'], simCold.endTime['package-darwin-x64']);
  assert.ok(simCold.startTime.publish >= simCold.endTime['package-darwin'], 'publish waits for the Darwin cross packages');
  assert.ok(simCold.startTime.publish >= simCold.endTime['smoke-darwin-arm64'], 'publish waits for the arm64 macOS smoke');
  assert.ok(simCold.startTime.publish >= simCold.endTime['smoke-darwin-x64'], 'publish waits for the x64 macOS smoke');

  // 3. bootstrap=seed and mode=fast: both stage2 jobs skipped, all five core lanes start immediately in parallel.
  for (const plan of [
    computeReleasePlan({mode: 'publish-prerelease', bootstrap: 'seed', prepareRunId: '100'}),
    computeReleasePlan({mode: 'fast', prepareRunId: '100', resume: 'seed=500'}),
  ]) {
    const sim = simulateReleaseDag(workflow, plan);
    assert.equal(sim.results['stage2-linux'], 'skipped');
    for (const core of ['host-sdk-linux-x64', 'host-sdk-linux-aarch64', 'host-sdk-windows-x64', 'host-sdk-core-darwin', 'host-sdk-darwin-x64']) {
      assert.equal(sim.startTime[core], sim.endTime.plan, core);
      assert.equal(sim.results[core], 'success', core);
    }
    assert.equal(plan.cross_stage2_artifact_prefix, 'host-sdk-core-');
    assert.equal(plan.cross_needs_core, true);
    for (const lane of ['linux', 'darwin']) {
      assert.equal(sim.results[`cross-std-${lane}`], 'skipped');
      assert.equal(sim.results[`cross-std-${lane}-from-core`], 'success');
      assert.equal(sim.startTime[`cross-std-${lane}-from-core`], sim.endTime[lane === 'linux' ? 'cjpm-host-from-core' : 'host-sdk-linux-x64']);
    }
    assert.equal(sim.results.package, 'success');
    assert.equal(sim.results.publish, plan.publish_allowed ? 'success' : 'skipped');
  }

  // 4. Platform subsets and resume breakpoints run cleanly when unselected lanes are skipped.
  const winReused = computeReleasePlan({mode: 'verify', bootstrap: 'full', prepareRunId: '100', platforms: 'windows-x64', prepareCiSdks: ['linux-x64']});
  const simWin = simulateReleaseDag(workflow, winReused);
  assert.equal(simWin.results['stage2-linux'], 'skipped');
  for (const job of ['apple-sdks-probe', 'apple-sdks-pack', 'smoke-darwin-arm64', 'smoke-darwin-x64', 'host-sdk-linux-x64', 'host-sdk-linux-aarch64'])
    assert.equal(simWin.results[job], 'skipped', job);
  assert.equal(simWin.results['host-sdk-windows-x64'], 'success');
  assert.equal(simWin.results['host-sdk-extras-windows-x64'], 'success');
  assert.equal(simWin.results['package-windows-native'], 'success');
  assert.equal(simWin.results['package-windows-cross'], 'skipped');
  assert.equal(simWin.results['host-sdk-core-darwin'], 'skipped');
  assert.equal(simWin.results.package, 'success');

  const intelFull = computeReleasePlan({mode: 'verify', bootstrap: 'full', prepareRunId: '100', platforms: 'darwin-x64', prepareCiSdks: ['linux-x64', 'linux-aarch64']});
  const simIntelFull = simulateReleaseDag(workflow, intelFull);
  assert.equal(simIntelFull.results['stage2-linux'], 'skipped');
  assert.equal(simIntelFull.results['smoke-darwin-x64'], 'success', 'an Intel-only subset is smoke-tested on x64');
  assert.equal(simIntelFull.results['smoke-darwin-arm64'], 'skipped', 'an Intel-only subset skips the arm64 smoke');
  assert.equal(simIntelFull.results['host-sdk-core-darwin'], 'skipped');
  assert.equal(simIntelFull.results['host-sdk-darwin-x64'], 'success');
  assert.equal(simIntelFull.results.package, 'success');

  const arm64Only = computeReleasePlan({mode: 'verify', bootstrap: 'seed', prepareRunId: '100', platforms: 'darwin-arm64'});
  const simArm64Only = simulateReleaseDag(workflow, arm64Only);
  assert.equal(simArm64Only.results['smoke-darwin-arm64'], 'success', 'an arm64-only subset is smoke-tested on arm64');
  assert.equal(simArm64Only.results['smoke-darwin-x64'], 'skipped', 'an arm64-only subset skips the x64 smoke');
  assert.equal(simArm64Only.results.package, 'success');

  const intelSeed = computeReleasePlan({mode: 'verify', bootstrap: 'seed', prepareRunId: '100', platforms: 'darwin-x64'});
  const simIntelSeed = simulateReleaseDag(workflow, intelSeed);
  assert.equal(simIntelSeed.results['stage2-linux'], 'skipped');
  assert.equal(simIntelSeed.results['host-sdk-core-darwin'], 'skipped');
  assert.equal(simIntelSeed.results['host-sdk-darwin-x64'], 'success');
  assert.equal(simIntelSeed.results.package, 'success');

  const resumedCore = computeReleasePlan({mode: 'verify', prepareRunId: '100', resume: 'core=300'});
  assert.equal(resumedCore.cross_needs_core, false);
  assert.equal(resumedCore.cross_stage2_artifact_prefix, 'host-sdk-core-');
  assert.equal(resumedCore.cross_stage2_run_id, '300');
  const simResumedCore = simulateReleaseDag(workflow, resumedCore);
  for (const host of nonDarwinHosts) {
    assert.equal(simResumedCore.results[`host-sdk-${host}`], 'skipped', host);
    assert.equal(simResumedCore.results[`host-sdk-extras-${host}`], 'success', host);
  }
  assert.equal(simResumedCore.results['host-sdk-core-darwin'], 'skipped');
  assert.equal(simResumedCore.results['host-sdk-extras-darwin'], 'success');
  assert.equal(simResumedCore.results['host-sdk-darwin-x64'], 'skipped');
  assert.equal(simResumedCore.results['host-sdk-extras-darwin-x64'], 'success');
  assert.equal(simResumedCore.results['cross-std-linux'], 'success');
  assert.equal(simResumedCore.results['cross-std-darwin'], 'success');
  assert.equal(simResumedCore.results.package, 'success');
  for (const [resume, prefix] of [['stage2', 'stage2-sdk-'], ['host', 'host-sdk-']]) {
    const plan = computeReleasePlan({mode: 'verify', prepareRunId: '100', resume: `${resume}=300`});
    const sim = simulateReleaseDag(workflow, plan);
    assert.equal(plan.cross_stage2_artifact_prefix, prefix);
    assert.equal(plan.cross_stage2_run_id, '300');
    assert.equal(plan.cross_needs_core, false);
    assert.equal(sim.startTime['cjpm-host'], sim.endTime.plan);
    assert.equal(sim.startTime['cross-std-linux'], sim.endTime['cjpm-host']);
    assert.equal(sim.startTime['cross-std-darwin'], sim.endTime.plan);
    assert.equal(sim.results.package, 'success');
  }

  // 5. Fail-closed negative controls: any active upstream failure skips its dependents, package, and publish.
  const failStage2Linux = simulateReleaseDag(workflow, fullCold, {failJobs: ['stage2-linux']});
  for (const host of nonDarwinHosts) {
    assert.equal(failStage2Linux.results[`host-sdk-${host}`], 'skipped', host);
    assert.equal(failStage2Linux.results[`host-sdk-extras-${host}`], 'skipped', host);
  }
  assert.equal(failStage2Linux.results['cross-std-linux'], 'skipped');
  assert.equal(failStage2Linux.results.package, 'skipped');
  // Darwin is cross-built from the Linux stage 2 as well.
  for (const pkg of ['package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64',
    'package-darwin', 'package-darwin-native', 'package-darwin-x64']) {
    assert.equal(failStage2Linux.results[pkg], 'skipped', pkg);
  }
  assert.equal(failStage2Linux.results['smoke-darwin-arm64'], 'skipped');
  assert.equal(failStage2Linux.results['smoke-darwin-x64'], 'skipped');
  assert.notEqual(failStage2Linux.results.publish, 'success');
  const failExtrasDarwin = simulateReleaseDag(workflow, fullCold, {failJobs: ['host-sdk-extras-darwin']});
  for (const pkg of ['package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64']) {
    assert.equal(failExtrasDarwin.results[pkg], 'success', pkg);
  }
  assert.equal(failExtrasDarwin.results['package-darwin'], 'skipped');
  assert.equal(failExtrasDarwin.results['package-darwin-native'], 'skipped');
  assert.equal(failExtrasDarwin.results['package-darwin-x64'], 'success');
  assert.equal(failExtrasDarwin.results.package, 'skipped');
  assert.equal(failExtrasDarwin.results['smoke-darwin-arm64'], 'skipped');
  assert.equal(failExtrasDarwin.results['smoke-darwin-x64'], 'success');
  assert.notEqual(failExtrasDarwin.results.publish, 'success');
  // Losing either half of one architecture stops only that architecture's SDK and smoke, and always publishing.
  for (const half of ['stdx', 'tools']) {
    for (const [arch, other, smoke, otherSmoke] of [
      ['', '-x64', 'smoke-darwin-arm64', 'smoke-darwin-x64'],
      ['-x64', '', 'smoke-darwin-x64', 'smoke-darwin-arm64'],
    ]) {
      const {results} = simulateReleaseDag(workflow, fullCold, {failJobs: [`host-sdk-extras-${half}-darwin${arch}`]});
      assert.equal(results['host-sdk-extras-darwin' + arch], 'skipped');
      assert.equal(results['package-darwin' + arch], 'skipped');
      assert.equal(results[smoke], 'skipped');
      assert.equal(results['host-sdk-extras-darwin' + other], 'success');
      assert.equal(results['package-darwin' + other], 'success');
      assert.equal(results[otherSmoke], 'success');
      assert.equal(results.publish, 'skipped');
    }
  }
  assert.equal(failStage2Linux.results.publish, 'skipped');

  // Non-darwin host failure isolation: failing one host never blocks unrelated hosts, while still blocking publish.
  const failArm64 = simulateReleaseDag(workflow, fullCold, {failJobs: ['host-sdk-linux-aarch64']});
  assert.equal(failArm64.results['host-sdk-extras-linux-aarch64'], 'skipped');
  assert.equal(failArm64.results['package-linux-aarch64'], 'skipped');
  assert.equal(failArm64.results['package-windows-native'], 'success');
  assert.equal(failArm64.results['package-windows-cross'], 'success');
  assert.equal(failArm64.results['package-linux-x64'], 'success');
  assert.equal(failArm64.results.publish, 'skipped');
  const failWinCore = simulateReleaseDag(workflow, fullReused, {failJobs: ['host-sdk-windows-x64']});
  assert.equal(failWinCore.results['host-sdk-extras-windows-x64'], 'skipped');
  assert.equal(failWinCore.results['host-sdk-extras-linux-x64'], 'success');
  assert.equal(failWinCore.results['cross-std-linux-from-core'], 'success');
  assert.equal(failWinCore.results['cross-std-darwin-from-core'], 'success');
  assert.equal(failWinCore.results['package-windows-native'], 'skipped');
  assert.equal(failWinCore.results.publish, 'skipped');

  // Missing Apple SDKs stop every Darwin job, never the others, and still block publishing.
  for (const options of [{failJobs: ['apple-sdks-probe']}, {failJobs: ['apple-sdks-pack'], sdkHit: false}]) {
    const {results} = simulateReleaseDag(workflow, fullCold, options);
    for (const job of ['host-sdk-core-darwin', 'host-sdk-darwin-x64', 'host-sdk-extras-darwin', 'host-sdk-extras-darwin-x64',
      'cross-std-darwin', 'package-darwin-native', 'package-darwin', 'package-darwin-x64', 'smoke-darwin-arm64', 'smoke-darwin-x64', 'publish']) assert.equal(results[job], 'skipped', job);
    for (const pkg of ['package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64']) {
      assert.equal(results[pkg], 'success', pkg);
    }
  }
  // Both macOS smokes are publish gates: a failure in either never counts as "not planned".
  for (const [failed, other] of [['smoke-darwin-arm64', 'smoke-darwin-x64'], ['smoke-darwin-x64', 'smoke-darwin-arm64']]) {
    const failSmoke = simulateReleaseDag(workflow, fullCold, {failJobs: [failed]});
    assert.equal(failSmoke.results.package, 'success', failed);
    assert.equal(failSmoke.results[other], 'success', failed);
    assert.equal(failSmoke.results.publish, 'skipped', failed);
  }
  for (const [failed, skippedSmoke, passingSmoke] of [
    ['package-darwin-native', 'smoke-darwin-arm64', 'smoke-darwin-x64'],
    ['package-darwin-x64', 'smoke-darwin-x64', 'smoke-darwin-arm64'],
  ]) {
    const {results} = simulateReleaseDag(workflow, fullCold, {failJobs: [failed]});
    assert.equal(results[skippedSmoke], 'skipped', failed);
    assert.equal(results[passingSmoke], 'success', failed);
    assert.equal(results.publish, 'skipped', failed);
  }

  // The Wasm smoke requires the cross package. Native packages and x64 smoke still run independently.
  for (const failed of ['package-darwin', 'cross-std-darwin', 'cross-std-linux']) {
    const {results} = simulateReleaseDag(workflow, fullCold, {failJobs: [failed]});
    assert.equal(results['package-darwin-native'], 'success', failed);
    assert.equal(results['smoke-darwin-arm64'], 'skipped', failed);
    assert.equal(results['smoke-darwin-x64'], 'success', failed);
    assert.notEqual(results['package-darwin'], 'success', failed);
    assert.equal(results.publish, 'skipped', failed);
  }
  // Losing cross-std-linux does not block package-windows-native or package-linux-aarch64.
  const failCrossLinux = simulateReleaseDag(workflow, fullCold, {failJobs: ['cross-std-linux']});
  assert.equal(failCrossLinux.results['package-windows-native'], 'success');
  assert.equal(failCrossLinux.results['package-linux-aarch64'], 'success');
  assert.equal(failCrossLinux.results['package-windows-cross'], 'skipped');
  assert.equal(failCrossLinux.results['package-linux-x64'], 'skipped');
  assert.equal(failCrossLinux.results.publish, 'skipped');

  const failCoreLinuxX64 = simulateReleaseDag(workflow, fullReused, {failJobs: ['host-sdk-linux-x64']});
  assert.equal(failCoreLinuxX64.results['host-sdk-extras-linux-x64'], 'skipped');
  assert.equal(failCoreLinuxX64.results['cross-std-linux-from-core'], 'skipped');
  assert.equal(failCoreLinuxX64.results['cross-std-darwin-from-core'], 'skipped');
  assert.equal(failCoreLinuxX64.results['package-windows-native'], 'success');
  assert.equal(failCoreLinuxX64.results['package-linux-aarch64'], 'success');
  assert.equal(failCoreLinuxX64.results.package, 'skipped');
  const failUnrelatedCore = simulateReleaseDag(workflow, fullCold, {failJobs: ['host-sdk-core-darwin']});
  assert.equal(failUnrelatedCore.results['cross-std-darwin'], 'success');
  assert.equal(failUnrelatedCore.results.package, 'skipped');
  for (const [plan, job] of [[fullCold, 'cross-std-darwin'], [fullReused, 'cross-std-darwin-from-core']]) {
    const failedCross = simulateReleaseDag(workflow, plan, {failJobs: [job]});
    assert.equal(failedCross.results[job], 'failure');
    assert.equal(failedCross.results.package, 'skipped');
    assert.equal(failedCross.results.publish, 'skipped');
  }

  const simCancelled = simulateReleaseDag(workflow, fullReused, {cancelled: true});
  for (const jobName of Object.keys(jobs).filter(n => n !== 'plan' && n !== 'stage2-linux' && !n.startsWith('apple-sdks-'))) {
    assert.equal(simCancelled.results[jobName], 'skipped', `${jobName} must skip on cancel`);
  }
});

test('every cross-std target gets its own job, including iOS targets', () => {
  const plan = computeReleasePlan({mode: 'publish-release', bootstrap: 'full', prepareRunId: '48219181432'});
  const linux = plan.cross_linux_matrix.include;
  const darwin = plan.cross_darwin_matrix.include;
  const linuxTargets = CROSS_STD_BUILDS.filter(({release_host}) => release_host === 'linux-x64').flatMap(({targets}) => targets);
  assert.ok(linuxTargets.length >= 4, 'fixture: android, ohos x2, wasi');
  for (const job of linux) assert.equal(job.targets.length, 1, `Linux cross-std job builds one target: ${job.targets}`);
  assert.deepEqual(linux.map(({targets}) => targets[0]).sort(), [...linuxTargets].sort());
  assert.deepEqual(darwin.map(({targets}) => targets[0]).sort(), ['ios-aarch64', 'ios-simulator-aarch64', 'ios-simulator-x86_64']);
  assert.ok(darwin.every(({host, runner, release_host}) => host === 'linux-x64' && runner === 'ubuntu-24.04' && release_host === 'darwin-arm64'));
  // Every split job still names its own cross-std-<target> artifact for packaging.
  for (const target of linuxTargets) assert.equal(plan.cross_run_ids[target] ?? '', '', target);
});

test('crossStdJobs splits every grouped entry per target', () => {
  const grouped = [
    {targets: ['ohos-aarch64', 'ohos-x86_64', 'wasm32-wasi'], host: 'linux-x64', runner: 'ubuntu-24.04', kind: 'ohos'},
    {targets: ['android-aarch64'], host: 'linux-x64', runner: 'ubuntu-24.04', kind: 'android-ndk'},
    {targets: ['ios-aarch64', 'ios-simulator-aarch64'], host: 'darwin-arm64', runner: 'macos-15', kind: 'xcode-ios'},
  ];
  assert.deepEqual(crossStdJobs(grouped), [
    {targets: ['ohos-aarch64'], host: 'linux-x64', runner: 'ubuntu-24.04', kind: 'ohos'},
    {targets: ['ohos-x86_64'], host: 'linux-x64', runner: 'ubuntu-24.04', kind: 'ohos'},
    {targets: ['wasm32-wasi'], host: 'linux-x64', runner: 'ubuntu-24.04', kind: 'ohos'},
    grouped[1],
    {targets: ['ios-aarch64'], host: 'darwin-arm64', runner: 'macos-15', kind: 'xcode-ios'},
    {targets: ['ios-simulator-aarch64'], host: 'darwin-arm64', runner: 'macos-15', kind: 'xcode-ios'},
  ]);
});

test('crossStdJobs fails closed when a grouped job exceeds the cross-std upload slots', () => {
  const ios = ['ios-aarch64', 'ios-simulator-aarch64', 'ios-simulator-x86_64', 'ios-extra'];
  const darwin = (targets) => ({targets, host: 'darwin-arm64', runner: 'macos-15', kind: 'xcode-ios'});
  assert.equal(CROSS_STD_UPLOAD_SLOTS, 3);
  assert.deepEqual(crossStdJobs([darwin(ios.slice(0, CROSS_STD_UPLOAD_SLOTS))]).map(({targets}) => targets[0]), ios.slice(0, 3));
  assert.equal(crossStdJobs([darwin(ios)]).length, ios.length);
  assert.throws(() => crossStdJobs([darwin([])]), /has 0 targets/);
  // Linux groups are split per target, so their size never hits the slot limit.
  assert.equal(crossStdJobs([{...darwin(ios), host: 'linux-x64'}]).length, 4);
});

test('darwin-x64 core and extras are planned independently across resume modes', () => {
  const full = computeReleasePlan({mode: 'verify', prepareRunId: '100', platforms: 'darwin-x64'});
  assert.equal(full.run_darwin_x64, true);
  assert.equal(full.run_extras_darwin_x64, true);
  assert.equal(full.core_run_id, '');

  const fromCore = computeReleasePlan({mode: 'verify', prepareRunId: '100', platforms: 'darwin-x64', resume: 'core=300'});
  assert.equal(fromCore.run_darwin_x64, false, 'resume=core must not rebuild the Intel core');
  assert.equal(fromCore.run_extras_darwin_x64, true);
  assert.equal(fromCore.core_run_id, '300');
  assert.deepEqual([fromCore.linux_sdk_artifact, fromCore.linux_sdk_run_id], ['host-sdk-core-linux-x64', '300']);
  assert.deepEqual(fromCore.required_artifacts['300'], ['host-sdk-core-darwin-x64', 'host-sdk-core-linux-x64']);
  assert.ok(fromCore.required_artifacts['100'].includes('native-base-darwin-x64'));

  const fromHost = computeReleasePlan({mode: 'verify', prepareRunId: '100', platforms: 'darwin-x64', resume: 'host=400'});
  assert.equal(fromHost.run_darwin_x64, false);
  assert.equal(fromHost.run_extras_darwin_x64, false);
  assert.ok(fromHost.required_artifacts['400'].includes('host-sdk-darwin-x64'));

  const fast = computeReleasePlan({mode: 'fast', prepareRunId: '100', platforms: 'darwin-x64', resume: 'seed=90'});
  assert.equal(fast.run_darwin_x64, true);
  assert.equal(fast.run_extras_darwin_x64, true);
  assert.equal(fast.incremental, true);
  assert.deepEqual([fast.linux_sdk_artifact, fast.linux_sdk_run_id], ['host-sdk-linux-x64', '90']);
});

test('darwin-arm64 extras and packaging are never blocked by the darwin-x64 lane', () => {
  const {jobs} = loadReleaseWorkflow('release');
  for (const name of ['host-sdk-extras-stdx-darwin', 'host-sdk-extras-tools-darwin', 'host-sdk-extras-darwin', 'package-darwin',
    'cross-std-darwin', 'cross-std-darwin-from-core']) {
    const needs = [jobs[name].needs].flat();
    for (const x64 of ['host-sdk-darwin-x64', 'host-sdk-extras-stdx-darwin-x64', 'host-sdk-extras-tools-darwin-x64',
      'host-sdk-extras-darwin-x64', 'package-darwin-x64'])
      assert.ok(!needs.includes(x64), `${name} must not wait for ${x64}`);
    assert.doesNotMatch(String(jobs[name].if), /darwin-x64|darwin_x64/, name);
  }
  for (const half of ['stdx', 'tools']) {
    const extras = jobs[`host-sdk-extras-${half}-darwin-x64`];
    assert.deepEqual(extras.needs, ['plan', 'host-sdk-darwin-x64', 'apple-sdks-probe', 'apple-sdks-pack']);
    assert.deepEqual(extras.steps, jobs[`host-sdk-extras-${half}-darwin`].steps, 'both Darwin extras run the same steps');
    assert.match(extras.if, /needs\.host-sdk-darwin-x64\.result == 'success' \|\| \(needs\.plan\.outputs\.run_darwin_x64 != 'true' && needs\.host-sdk-darwin-x64\.result == 'skipped'\)/);
    assert.match(extras.if, /needs\.plan\.outputs\.run_extras_darwin_x64 == 'true'/);
    assert.equal(jobs.plan.outputs.run_extras_darwin_x64, '${{ steps.plan.outputs.run_extras_darwin_x64 }}');
    // The core and a resume=core Linux SDK are both host-sdk-core.tar: never share a directory.
    const downloads = extras.steps.filter(s => s.uses?.startsWith('actions/download-artifact@'));
    const core = downloads.find(s => s.with.name === 'host-sdk-core-${{ env.PLATFORM }}');
    const start = extras.steps.find(s => s.run?.includes('download-start --name linux-sdk'));
    const linuxDir = /download-start --name linux-sdk --dir (\S+)$/m.exec(start.run)[1];
    assert.ok(core.with.path && core.with.path !== linuxDir);
    assert.equal(core.with['run-id'], '${{ needs.plan.outputs.core_run_id || github.run_id }}');
    assert.equal(start.env.LINUX_SDK, '${{ needs.plan.outputs.linux_sdk_run_id || github.run_id }} ${{ needs.plan.outputs.linux_sdk_artifact }}');
    const unpackCore = extras.steps.find(s => s.name === 'Unpack host SDK core').run;
    assert.ok(unpackCore.includes(`--archives ${core.with.path}/host-sdk-core.tar --dir ../host-sdk`));
    const unpack = extras.steps.find(s => s.id === 'base').run;
    assert.match(unpack, new RegExp(`archives=${linuxDir}/stage2\\.tar,${linuxDir}/host-sdk-core\\.tar`));
    assert.match(unpack, /--dir \.\.\/linux-sdk --verify required --fast-seed "\$INCREMENTAL"/);
    assert.equal(extras.env.INCREMENTAL, "${{ needs.plan.outputs.incremental == 'true' }}");
    // Overlay-only cache per half with sccache requests required only on a cold build.
    const key = extras.steps.find(s => s.id === 'extras_cache_key').run;
    assert.ok(key.includes(`key=host-extras-${half}-v1-$PLATFORM-`));
    const restore = extras.steps.find(s => s.id === 'extras_cache');
    assert.equal(restore.with.path, `extras-${half}-overlay.tar`);
    const report = extras.steps.find(s => s.with?.mode === 'report');
    assert.equal(report.with['require-requests'], "${{ job.status == 'success' && steps.extras_cache.outputs.cache-hit != 'true' }}");
    for (const step of extras.steps.filter(s => /build-extras\.mjs/.test(s.run ?? '')))
      assert.equal(step.if, "steps.extras_cache.outputs.cache-hit != 'true'", step.name);
  }
  assert.deepEqual(jobs['host-sdk-extras-darwin-x64'].steps, jobs['host-sdk-extras-darwin'].steps, 'both assemble jobs run the same steps');
  const pkg = jobs['package-darwin-x64'];
  assert.deepEqual(pkg.needs, ['plan', 'host-sdk-extras-darwin-x64', 'apple-sdks-probe', 'apple-sdks-pack']);
  assert.match(pkg.if, /needs\.plan\.outputs\.run_extras_darwin_x64 != 'true' && needs\.host-sdk-extras-darwin-x64\.result == 'skipped'/);
});

test('release plan hands one verified Linux SDK to every Darwin cross-build', () => {
  const full = computeReleasePlan({ bootstrap: 'full' });
  assert.equal(full.linux_sdk_artifact, 'stage2-sdk-linux-x64');
  assert.equal(full.linux_sdk_run_id, full.core_input_run_id);
  const seed = computeReleasePlan({ bootstrap: 'seed' });
  assert.equal(seed.linux_sdk_artifact, 'host-sdk-linux-x64');
  assert.equal(seed.linux_sdk_run_id, seed.core_input_run_id);

  const linuxSdkOf = (inputs) => {
    const plan = computeReleasePlan(inputs);
    return { plan, sdk: [plan.linux_sdk_artifact, plan.linux_sdk_run_id] };
  };
  // A reused Prepare SDK replaces the Linux stage 2 build, whether or not other hosts are reused.
  for (const prepareCiSdks of [['linux-x64'], ['linux-x64', 'linux-aarch64', 'darwin-arm64', 'windows-x64']]) {
    const prepare = linuxSdkOf({ bootstrap: 'full', prepareRunId: '555', prepareCiSdks });
    assert.deepEqual(prepare.sdk, ['ci-sdk-linux-x64', '555']);
    assert.ok(prepare.plan.prepare_artifacts.includes('ci-sdk-linux-x64'), 'the plan must verify the Prepare SDK');
  }
  // Prepare supplies only Darwin: Linux stage 2 is still built by this run.
  assert.deepEqual(linuxSdkOf({ bootstrap: 'full', prepareRunId: '555', prepareCiSdks: ['darwin-arm64'] }).sdk, ['stage2-sdk-linux-x64', '']);
  const incremental = linuxSdkOf({ bootstrap: 'incremental', ciRunId: '888', incrementalCiSdks: ['linux-x64', 'darwin-arm64'] });
  assert.deepEqual(incremental.sdk, ['ci-sdk-linux-x64', incremental.plan.incremental_ci_run_id]);
  assert.equal(incremental.plan.incremental_ci_run_id, '888');
  assert.ok(incremental.plan.required_artifacts['888'].some((need) => JSON.stringify(need).includes('ci-sdk-linux-x64')));
  // The CI run has no Linux SDK: use the stage 2 this run builds, never a missing ci-sdk.
  const rebuilt = linuxSdkOf({ bootstrap: 'incremental', ciRunId: '888', incrementalCiSdks: ['darwin-arm64'] });
  assert.deepEqual(rebuilt.sdk, ['stage2-sdk-linux-x64', '']);
  assert.ok(rebuilt.plan.stage2_matrix.include.some((host) => host.platform === 'linux-x64'));
  const fast = linuxSdkOf({ mode: 'fast', resume: 'seed=999' });
  assert.deepEqual(fast.sdk, ['host-sdk-linux-x64', '999']);
  assert.ok(fast.plan.required_artifacts['999'].some((need) => JSON.stringify(need).includes('host-sdk-linux-x64')));

  // Windows is cross-built from Linux, so the subset still needs (and verifies) the Linux inputs.
  const platforms = 'windows-x64,darwin-arm64';
  assert.deepEqual(linuxSdkOf({ mode: 'fast', resume: 'seed=999', platforms }).sdk, ['host-sdk-linux-x64', '999']);
  assert.deepEqual(linuxSdkOf({ bootstrap: 'incremental', ciRunId: '888', incrementalCiSdks: ['linux-x64', 'darwin-arm64'], platforms }).sdk,
    ['ci-sdk-linux-x64', '888']);

  // No Darwin core to build: no Linux SDK is requested for it.
  assert.equal(computeReleasePlan({ mode: 'fast', resume: 'seed=999', platforms: 'linux-x64' }).linux_sdk_artifact, '');
  // A Darwin-only subset still needs the Linux compiler, and its iOS packages the linux-x64 core.
  for (const platforms of ['darwin-arm64', 'darwin-x64']) {
    const cold = linuxSdkOf({ bootstrap: 'full', platforms });
    assert.deepEqual(cold.sdk, ['stage2-sdk-linux-x64', ''], platforms);
    assert.deepEqual(cold.plan.stage2_matrix.include.map((host) => host.platform), ['linux-x64'], platforms);
    const seeded = linuxSdkOf({ bootstrap: 'seed', platforms });
    assert.deepEqual(seeded.sdk, ['host-sdk-linux-x64', 'auto'], platforms);
    assert.equal(seeded.plan.run_stage2, false, platforms);
    assert.equal(seeded.plan.run_core_linux_x64, platforms === 'darwin-arm64', platforms);
    assert.equal(seeded.plan.run_core_linux_aarch64, false, platforms);
    assert.equal(seeded.plan.run_core_windows_x64, false, platforms);
  }
  const arm = computeReleasePlan({ bootstrap: 'seed', platforms: 'darwin-arm64' });
  assert.deepEqual(arm.package_matrix.include.map(({ key }) => key), ['darwin-arm64', 'darwin-arm64-ios']);
  assert.equal(computeReleasePlan({ bootstrap: 'seed', platforms: 'linux-x64' }).run_cross_darwin, false, 'iOS ships only in Darwin packages');
});

const PROMOTE_SHA = 'a'.repeat(40);
const fingerprint = sha => sha === 'c'.repeat(40) ? '0'.repeat(64) : '1'.repeat(64);
const promoteInputs = {mode: 'publish-release', version: '0.0.2', promoteRunId: '500'};
const PROMOTE_ARTIFACTS = [
  'linux-x64', 'linux-aarch64', 'windows-x64',
  'linux-x64-android', 'windows-x64-android', 'linux-x64-wasm', 'windows-x64-wasm', 'linux-x64-ohos', 'windows-x64-ohos',
  'darwin-arm64', 'darwin-arm64-cross', 'darwin-x64',
].map(key => `pkg-${key}`);

/** Job names as GitHub renders them: matrix values joined, the whole name cut to 100 characters. */
function promoteJobs() {
  const full = computeReleasePlan({mode: 'verify', bootstrap: 'full', prepareRunId: '1'});
  const matrixJobs = Object.entries({
    'package-windows-native': full.package_windows_native_matrix,
    'package-windows-cross': full.package_windows_cross_matrix,
    'package-linux-x64': full.package_linux_x64_matrix,
    'package-linux-aarch64': full.package_linux_aarch64_matrix,
    'package-darwin-native': full.package_darwin_native_matrix,
    'package-darwin': full.package_darwin_matrix,
    'package-darwin-x64': full.package_darwin_x64_matrix,
  }).flatMap(([id, {include}]) => include.map(row => `${id} (${Object.values(row).flat().join(', ')})`));
  return ['plan', ...matrixJobs, 'smoke-darwin-arm64', 'smoke-darwin-x64'].map(name =>
    ({name: name.length > 100 ? name.slice(0, 97) + '...' : name, conclusion: 'success', steps: [
      {name: name.startsWith('smoke-') ? 'Test the ' + name.slice(6) + ' SDK' : 'Package and test relocated SDK', conclusion: 'success'},
    ]}));
}

/** The metadata artifact is read via the same gh download as in Actions. */
function promoteGh({run = {}, jobs = promoteJobs(), artifacts = PROMOTE_ARTIFACTS.map(name => ({name, expired: false})),
  runs = {}, manifests = {}, downloads = []} = {}) {
  return (args) => {
    if (args[0] === 'run' && args[1] === 'download') {
      const id = args[2];
      downloads.push(id);
      assert.equal(args[args.indexOf('--name') + 1], 'release-provenance');
      if (manifests[id] === null) throw Error('missing release-provenance');
      const inputs = {mode: 'verify', version: '0.0.2', prepareRunId: '100', bootstrap: 'full'};
      const data = releaseProvenance(computeReleasePlan(inputs), inputs, {runId: id, sha: PROMOTE_SHA, fingerprint});
      fs.writeFileSync(path.join(args.at(-1), 'release-provenance.json'), JSON.stringify({...data, ...manifests[id]}));
      return '';
    }
    const url = args.find(arg => arg.startsWith('repos/'));
    const id = url?.match(/actions\/runs\/(\d+)$/)?.[1];
    if (id && (['500', '100'].includes(id) || runs[id])) {
      const name = id === '100' ? 'Prepare' : 'Release';
      return JSON.stringify({
        path: '.github/workflows/' + name.toLowerCase() + '.yml', display_title: name,
        status: 'completed', conclusion: 'success', head_sha: PROMOTE_SHA, head_branch: 'master',
        event: 'workflow_dispatch', head_repository: {full_name: 'o/r'}, ...runs[id], ...(id === '500' ? run : {}),
      });
    }
    if (url === 'repos/o/r/actions/runs/500/jobs?per_page=20&filter=latest') return jobs.map(job => JSON.stringify(job)).join('\n');
    if (url === 'repos/o/r/actions/runs/500/artifacts') {
      assert.match(args.at(-1), /select\(\.expired == false\)/);
      return artifacts.filter(({expired}) => !expired).map(({name}) => name).join('\n');
    }
    throw Error(`unexpected gh ${args.join(' ')}`);
  };
}
const promote = (gh = {}, options = {}) =>
  resolveReleasePlan(promoteInputs, {repo: 'o/r', sha: PROMOTE_SHA, fingerprint, gh: promoteGh(gh), ...options});

test('one package row packs the shared wasm stdx and receives all four wasm32 cross-std artifacts', () => {
  const plan = computeReleasePlan({mode: 'publish-release', bootstrap: 'seed', prepareRunId: '100'});
  const rows = Object.entries(plan).filter(([name]) => /^package_.*_matrix$/.test(name)).flatMap(([, matrix]) => matrix.include);
  const packers = rows.filter(isWasmStdxPackTarget);
  assert.deepEqual(packers.map((row) => row.key), ['linux-x64-wasm']);
  assert.deepEqual([...packers[0].cross].sort(), ['wasm32-js', 'wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3']);
});

test('promote_run_id publishes a green Release run without building anything', linux, () => {
  const workflow = loadReleaseWorkflow();
  for (const [mode, prerelease, draft] of [
    ['publish-release', false, false], ['publish-prerelease', true, false],
    ['publish-draft', true, true], ['publish-draft-release', false, true],
  ]) {
    const plan = resolveReleasePlan({...promoteInputs, mode, seedVersion: '0.0.1'}, {repo: 'o/r', sha: PROMOTE_SHA, fingerprint, gh: promoteGh()});
    assert.deepEqual([plan.publish_allowed, plan.prerelease, plan.draft], [true, prerelease, draft], mode);
    for (const [key, value] of Object.entries(plan)) {
      if (key.startsWith('run_')) assert.equal(value, false, key);
      if (key.endsWith('_matrix')) assert.deepEqual(value, {include: []}, key);
    }
    // No CI run was looked up, and the outputs are accepted without one.
    assert.equal(plan.ci_run_id, '');
    const outputs = formatGithubOutputs(plan);
    assert.match(outputs, /^publish_allowed=true$/m);
    assert.match(outputs, /^promote_run_id=500$/m);
    assert.match(outputs, /^ci_run_id=$/m);
    // The plan job downloads seed SDKs whenever seed_version is set.
    assert.match(outputs, /^seed_version=$/m);

    const {results} = simulateReleaseDag(workflow, plan);
    for (const job of Object.keys(workflow.jobs))
      assert.equal(results[job], ['plan', 'publish'].includes(job) ? 'success' : 'skipped', job);
    assert.equal(simulateReleaseDag(workflow, plan, {cancelled: true}).results.publish, 'skipped');
  }
});

test('promote_run_id rejects bad ids, non-publish modes, resume and platform subsets', () => {
  const plan = (inputs) => computeReleasePlan({...promoteInputs, ...inputs});
  for (const promoteRunId of ['abc', '0', '12x', '-1', '1 2', 'auto'])
    assert.throws(() => plan({promoteRunId}), /invalid promote_run_id/, promoteRunId);
  for (const inputs of [{mode: 'verify'}, {mode: 'fast', resume: 'seed=2'}])
    assert.throws(() => plan(inputs), /promote_run_id requires a publish-\* mode/, inputs.mode);
  for (const resume of ['host=2', 'ci=2']) assert.throws(() => plan({resume}), /promote_run_id cannot be combined with resume/);
  assert.throws(() => plan({platforms: 'linux-x64'}), /promote_run_id cannot be combined with a platforms filter/);
  assert.equal(plan({platforms: 'all'}).promote_run_id, '500');

  // Empty means a normal build, and a promote plan that skipped the API checks is never emitted.
  assert.equal(computeReleasePlan({mode: 'publish-release', promoteRunId: ' '}).promote_run_id, '');
  assert.throws(() => formatGithubOutputs(plan({})), /unverified promote plan/);
});

test('promote_run_id rejects runs that are not a finished green all-platform Release build', () => {
  assert.equal(promote().promote_verified, true);
  assert.throws(() => promote({run: {path: '.github/workflows/ci.yml', name: 'Release'}}), /expected '\.github\/workflows\/release\.yml'/);
  for (const conclusion of ['failure', 'cancelled', null]) assert.throws(() => promote({run: {conclusion}}), /expected 'success'/);
  assert.throws(() => promote({run: {status: 'in_progress'}}), /status is 'in_progress'/);
  for (const tag of ['[fast]', '[incremental]', '[skip_cross]', '[skip_smoke]', '[subset: platforms]'])
    assert.throws(() => promote({run: {display_title: `Release ${tag} [override: prepare]`}}), /not a clean all-platform build/, tag);
});

test('promote_run_id requires every package matrix job and smoke-darwin-{arm64,x64} to have succeeded', () => {
  const jobs = promoteJobs();
  const required = jobs.filter(({name}) => name !== 'plan');
  assert.equal(required.length, PROMOTE_ARTIFACTS.length + 2);
  for (const target of required) {
    const id = target.name.split(' (')[0];
    assert.throws(() => promote({jobs: jobs.filter(job => job !== target)}), new RegExp(`has \\d+ ${id} jobs, expected \\d+$`), target.name);
    for (const conclusion of ['failure', 'skipped', 'cancelled', null])
      assert.throws(() => promote({jobs: jobs.map(job => job === target ? {...job, conclusion} : job)}), /has unsuccessful jobs/, target.name);
  }
});

test('promote_run_id requires every pkg-* artifact to be present and unexpired', () => {
  assert.throws(() => promote({artifacts: [...PROMOTE_ARTIFACTS, 'pkg-unverified'].map(name => ({name}))}),
    /unexpected package artifact/);
  for (const missing of PROMOTE_ARTIFACTS) {
    const artifacts = PROMOTE_ARTIFACTS.map(name => ({name, expired: false}));
    const reason = new RegExp(`missing non-expired artifacts: ${missing}$`);
    assert.throws(() => promote({artifacts: artifacts.filter(({name}) => name !== missing)}), reason, missing);
    assert.throws(() => promote({artifacts: artifacts.map(a => a.name === missing ? {...a, expired: true} : a)}), reason, missing);
  }
});

test('promote_run_id warns when the promoted packages were built from another commit', () => {
  const logs = (sha) => { const lines = []; promote({}, {sha, log: line => lines.push(line)}); return lines.join('\n'); };
  assert.doesNotMatch(logs(PROMOTE_SHA), /::warning::/);
  assert.throws(() => logs('c'.repeat(40)), /source_fingerprint mismatch/);
  const other = 'b'.repeat(40);
  assert.match(logs(other), new RegExp(`::warning::the release tag will point at ${other}, .* built from ${PROMOTE_SHA}`));
});

test('a publish without promote_run_id still needs a resolved Prepare run and a CI attestation', () => {
  const plan = computeReleasePlan({mode: 'publish-release', bootstrap: 'full', prepareRunId: '100'});
  assert.equal(plan.promote_run_id, '');
  assert.throws(() => formatGithubOutputs(plan), /without a CI attestation/);
  assert.throws(() => formatGithubOutputs({...plan, ci_run_id: '7', prepare_run_id: ''}), /unresolved prepare_run_id/);
  assert.match(formatGithubOutputs({...plan, ci_run_id: '7'}), /^promote_run_id=$/m);
});

test('release.yml wires promote_run_id into plan and publish', linux, (t) => {
  const {on, jobs} = loadReleaseWorkflow();
  assert.deepEqual(on.workflow_dispatch.inputs.promote_run_id, {
    description: 'Optional green Release (mode=verify) run ID whose verified pkg-* artifacts to publish directly without rebuilding (publish-* modes only).',
    type: 'string', required: false, default: '',
  });
  const plan = jobs.plan.steps.find(step => step.id === 'plan');
  assert.match(plan.run, /--promote-run-id "\$INPUT_PROMOTE_RUN_ID"/);
  assert.equal(plan.env.INPUT_PROMOTE_RUN_ID, '${{ inputs.promote_run_id }}');
  assert.equal(jobs.plan.outputs.promote_run_id, '${{ steps.plan.outputs.promote_run_id }}');
  const download = jobs.publish.steps.find(step => step.uses?.startsWith('actions/download-artifact@'));
  assert.deepEqual(download.with, {
    pattern: 'pkg-*', 'github-token': '${{ github.token }}',
    'run-id': '${{ needs.plan.outputs.promote_run_id || github.run_id }}', 'merge-multiple': true, path: 'archives',
  });

  const step = jobs.publish.steps.find(({name}) => name === 'Verify all assets and publish tag');
  assert.equal(step.env.PROMOTE_RUN, '${{ needs.plan.outputs.promote_run_id }}');
  const dir = fixture(t);
  const bin = path.join(dir, 'bin');
  put(path.join(bin, 'node'), '#!/bin/sh\nprintf "[%s]" "$@"\n');
  fs.chmodSync(path.join(bin, 'node'), 0o755);
  const publish = (CI_RUN, PROMOTE_RUN) => runStep(step, dir, {
    PATH: `${bin}:${process.env.PATH}`, VERSION: '0.0.2', PRERELEASE: 'false', DRAFT: 'false', CI_RUN, PROMOTE_RUN,
  });
  const args = '[build/package-sdk.mjs][--publish][--version][0.0.2][--out][archives][--prerelease=false][--draft=false]';
  const refused = publish('', '');
  assert.equal(refused.status, 1);
  assert.match(refused.log, /::error::publish requires/);
  assert.deepEqual([publish('', '500').status, publish('', '500').log], [0, args]);
  assert.deepEqual([publish('777', '').status, publish('777', '').log], [0, args + '[--ci-run-id][777]']);
});

test('promote_run_id rejects generic smoke coverage and missing or failed package jobs', () => {
  // One generic job cannot prove both native smoke checks.
  const genericSmokeOnly = [
    ...promoteJobs().filter(job => !job.name.startsWith('smoke-darwin-')),
    {name: 'smoke-darwin', conclusion: 'success', steps: []},
  ];
  assert.throws(() => promote({jobs: genericSmokeOnly}), /has 0 smoke-darwin-arm64 jobs, expected 1/);

  const isLinux = job => job.name.startsWith('package-linux-x64 (');
  const linux = promoteJobs().filter(isLinux);
  assert.ok(linux.length > 0);
  const missingOne = promoteJobs().filter(job => job.name !== linux[0].name);
  assert.throws(() => promote({jobs: missingOne}),
    new RegExp(`has ${linux.length - 1} package-linux-x64 jobs, expected ${linux.length}`));
  const failedOne = promoteJobs().map(job => job.name === linux[0].name ? {...job, conclusion: 'failure'} : job);
  assert.throws(() => promote({jobs: failedOne}), /unsuccessful jobs:.*package-linux-x64.*failure/);
  // A run that packaged through one combined job does not cover the split package families.
  const combined = promoteJobs().map(job => isLinux(job) ? {...job, name: job.name.replace('linux-x64', 'non-darwin')} : job);
  assert.throws(() => promote({jobs: combined}), /has 0 package-linux-x64 jobs/);
});

test('every wasm package overlays all four targets, each built by its own wasi-kind job', () => {
  const targets = ['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js'];
  const plan = computeReleasePlan({mode: 'publish-release', prepareRunId: '100'});
  const packages = plan.package_matrix.include.filter(({key}) => key.endsWith('-wasm'));
  assert.deepEqual(packages.map(({key, cross}) => [key, cross]), [
    ['linux-x64-wasm', targets],
    ['darwin-arm64-wasm', targets],
    ['win32-x64-wasm', targets],
  ]);
  const jobs = plan.cross_matrix.include.filter(({targets: [target]}) => target.startsWith('wasm32-'));
  // The wasi kind is what makes the job install the WASI sysroot; wasm32-js takes its libc from there.
  assert.deepEqual(jobs.map(({targets, kind, host}) => [targets, kind, host]), targets.map(target => [[target], 'wasi', 'linux-x64']));
  for (const target of targets) assert.ok(plan.cross_linux_matrix.include.some(({targets}) => targets.includes(target)), target);
});

test('promotion follows shared and nested resume parents after a smoke failure without rebuilding', linux, () => {
  const downloads = [];
  const resumed = {display_title: 'Release [resume: enabled]'};
  const plan = promote({
    run: resumed, downloads,
    runs: {400: {...resumed, conclusion: 'failure'}, 300: {}, 200: {}},
    manifests: {500: {resume: 'host=400,cross=400'}, 400: {resume: 'core=300'}, 300: {bootstrap: 'seed', seed_run_id: '200'}},
  });
  assert.deepEqual(downloads, ['500', '400', '300', '200']);
  assert.equal(plan.promote_verified, true);
  const workflow = loadReleaseWorkflow();
  const {results} = simulateReleaseDag(workflow, plan);
  assert.deepEqual(Object.keys(workflow.jobs).filter(key => results[key] === 'success'), ['plan', 'publish']);
});

test('promotion rejects missing, foreign, tampered or shortcut metadata at any depth', () => {
  const resumed = {display_title: 'Release [resume: enabled]'};
  const other = 'c'.repeat(40);
  for (const bad of [
    {head_branch: 'feature'}, {event: 'pull_request'}, {head_repository: {full_name: 'fork/r'}},
    {head_branch: undefined}, {display_title: undefined}, {head_sha: other},
    {display_title: 'Release [fast]'}, {display_title: 'Release [subset: platforms]'},
    {inputs: {skip_cross: true}}, {inputs: {skip_smoke: 'true'}},
    {display_title: 'Release [skip_cross]'}, {display_title: 'Release [skip_smoke]'},
    {path: '.github/workflows/ci.yml'},
  ]) {
    assert.throws(() => promote({run: bad}));
    assert.throws(() => promote({run: resumed, runs: {400: bad}, manifests: {500: {resume: 'host=400,cross=400'}}}));
  }
  for (const bad of [
    null, {schema: 2}, {run_id: '123'}, {version: '0.0.3'}, {head_sha: other},
    {source_fingerprint: '0'.repeat(64)}, {source_fingerprint: undefined}, {mode: 'fast'},
    {bootstrap: 'incremental'}, {skip_cross: true}, {skip_smoke: true}, {platforms: 'linux-x64'},
    {prepare_run_id: ''}, {resume: undefined}, {resume: 'host=400'},
  ]) assert.throws(() => promote({manifests: {500: bad}}));
  assert.throws(() => promote({run: resumed}), /unverified resume/);
  for (const key of ['host', 'cross', 'core', 'stage2', 'seed']) {
    const chain = {run: resumed, runs: {400: resumed, 300: {head_sha: other}},
      manifests: {500: {resume: 'host=400'}, 400: {resume: key + '=300'}}};
    assert.throws(() => promote(chain), /source_fingerprint mismatch/);
    chain.runs[300] = {};
    chain.manifests[300] = {source_fingerprint: '0'.repeat(64)};
    assert.throws(() => promote(chain), /source_fingerprint/);
    chain.manifests[300] = null;
    assert.throws(() => promote(chain), /missing release-provenance/);
    chain.manifests[400].resume = key + '=500';
    assert.throws(() => promote(chain), /cyclic/);
  }
  for (const bad of [{head_branch: 'dev'}, {head_sha: other}, {display_title: 'Prepare [override: runtime=x]'},
    {path: '.github/workflows/release.yml'}, {conclusion: 'failure'}])
    assert.throws(() => promote({runs: {100: bad}}));
});

test('all six native and cross-relocation smoke checks require their own successful step', () => {
  const jobs = promoteJobs();
  for (const name of ['package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64',
    'smoke-darwin-arm64', 'smoke-darwin-x64']) {
    const job = jobs.find(j => j.name.startsWith(name));
    for (const steps of [[], [{...job.steps[0], conclusion: 'skipped'}]])
      assert.throws(() => promote({jobs: jobs.map(j => j === job ? {...j, steps} : j)}), new RegExp(`missing successful ${name} `));
  }
});
