import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { RELEASE_TARGETS } from '../../build/lib/platforms.mjs';
import {computeReleasePlan, formatGithubOutputs} from '../../build/release-plan.mjs';
import {parsePlatforms, parseResume} from '../../build/ci/plans.mjs';
import {withWindowsCompilerLinks} from '../../build/compiler/windows.mjs';
import {patchWindowsStdlibCmake} from '../../build/build-stdlib.mjs';

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-release-plan-'));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  return dir;
}

function put(file, content = 'fixture') {
  fs.mkdirSync(path.dirname(file), {recursive: true});
  fs.writeFileSync(file, content);
}

const linux = {skip: process.platform !== 'linux'};

test('release.yml keeps at most 7 workflow_dispatch inputs, guards publish/cancel, and avoids ../ in actions/cache paths', linux, () => {
  const res = spawnSync('/usr/bin/python3', [
    '-c',
    'import json,sys,yaml; w=yaml.safe_load(sys.stdin); print(json.dumps({"inputs": list(w["on"]["workflow_dispatch"]["inputs"].keys()), "jobs": w["jobs"]}))',
  ], {input: fs.readFileSync(path.join(repo, '.github/workflows/release.yml')), encoding: 'utf8'});
  assert.equal(res.status, 0, res.stderr);
  const parsed = JSON.parse(res.stdout);
  assert.ok(parsed.inputs.length <= 7, `expected <=7 workflow_dispatch inputs, got ${parsed.inputs.length}: ${parsed.inputs.join(', ')}`);
  assert.match(parsed.jobs.publish.if, /startsWith\(inputs\.mode, 'publish-'\)/);
  assert.match(parsed.jobs.publish.if, /needs\.plan\.outputs\.publish_allowed == 'true'/);
  for (const [name, job] of Object.entries(parsed.jobs)) {
    if (job.if) assert.doesNotMatch(job.if, /\balways\s*\(/, `${name} must use !cancelled(), not always()`);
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
  assert.equal(fullCoreReuseAll.run_darwin_x64, true);
  assert.equal(fullCoreReuseAll.darwin_x64_stage2_artifact, 'host-sdk-core-darwin-arm64');
  assert.equal(fullCoreReuseAll.darwin_x64_stage2_run_id, '300');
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
  assert.deepEqual(fast.required_artifacts['500'], ['cross-std-android-aarch64', 'cross-std-linux-x64', 'cross-std-ohos-aarch64', 'cross-std-ohos-x86_64', 'cross-std-wasm32-wasi', 'host-sdk-linux-x64']);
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
  put(path.join(parent, 'bin/cjc'), 'bin');
  put(path.join(parent, 'bin/cjc-frontend'), 'bin');
  put(path.join(parent, 'tools/bin/chir-dis'), 'bin');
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

test('withWindowsCompilerLinks uses fixed .native-link response path and cleans up', async t => {
  const dir = fixture(t), src = path.join(dir, 'src'), sdk = path.join(dir, 'sdk'), mingw = path.join(dir, 'mingw');
  put(path.join(src, 'cjpm.toml'), '[workspace]\nmembers = ["packages/cjc"]\n');
  put(path.join(src, 'packages/cjc/cjpm.toml'), '[package]\nlink-option = "${CANGJIE_HOME}/third_party/llvm/lib/libLLVM-15.so -lstdc++"\n');
  put(path.join(sdk, 'third_party/llvm/bin/libLLVM-15.dll'), 'llvm');
  put(path.join(sdk, 'third_party/llvm/bin/libLLVM-Foundation-15.dll'), 'llvm-foundation');
  put(path.join(mingw, 'x86_64-w64-mingw32/lib/libc++.dll.a'), 'cxx');
  put(path.join(mingw, 'x86_64-w64-mingw32/lib/libunwind.dll.a'), 'unwind');

  let seenToml = '';
  const changes = await withWindowsCompilerLinks(src, sdk, mingw, () => {
    seenToml = fs.readFileSync(path.join(src, '.native-link/packages/cjc/cjpm.toml'), 'utf8');
  });
  assert.equal(changes['packages/cjc/cjpm.toml'].rsp, '.native-link/cjc.rsp');
  assert.match(seenToml, /link-option = "@\.native-link\/cjc\.rsp"/);
  assert.equal(fs.existsSync(path.join(src, '.native-link')), false);
});

test('patchWindowsStdlibCmake skips flatc .exe suffix on Linux hosts, skips OpenSSL find, and fixes WIN32 LIBRARY_PATH guard', t => {
  const dir = fixture(t);
  const rootCmake = path.join(dir, 'CMakeLists.txt');
  const ast = path.join(dir, 'libs/std/ast/native/CMakeLists.txt');
  const shared = path.join(dir, 'libs/cmake/MakeCJNATIVEStdSharedLib.cmake');
  const rootOrig = 'option(CANGJIE_SKIP_FIND_OPENSSL "Do not look for OpenSSL package, OpenSSL library will be searched by linker" OFF)\n';
  const astOrig = 'set(FLATC_EXECUTABLE ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc)\n';
  const sharedOrig = [
    '        if(WIN32)',
    '            list(APPEND set_env_path "LIBRARY_PATH=${CMAKE_BINARY_DIR}/lib/;${ENV_LIBRARY_PATH}")',
    '        else()',
    '            list(APPEND set_env_path "LIBRARY_PATH=${CMAKE_BINARY_DIR}/lib/:${ENV_LIBRARY_PATH}")',
    '        endif()',
    '',
  ].join('\n');
  put(rootCmake, rootOrig);
  put(ast, astOrig);
  put(shared, sharedOrig);
  assert.equal(patchWindowsStdlibCmake(dir, 'win32', {hostWin: false}), true);
  assert.match(fs.readFileSync(rootCmake, 'utf8'), /option\(CANGJIE_SKIP_FIND_OPENSSL "[^"]+" ON\)/);
  assert.equal(fs.readFileSync(ast, 'utf8'), astOrig, 'Linux host must keep flatc without .exe suffix');
  assert.match(fs.readFileSync(shared, 'utf8'), /if\(CMAKE_HOST_WIN32\)\n\s+list\(APPEND set_env_path "LIBRARY_PATH=\$\{CMAKE_BINARY_DIR\}\/lib\/;\$\{ENV_LIBRARY_PATH\}"\)/);
  assert.equal(patchWindowsStdlibCmake(dir, 'win32', {hostWin: false}), false, 'patch must be idempotent');
});

test('Linux->Windows stage3 cross-build uses Linux cjpm/flatc/llvm-readobj and mingw32 clang++', t => {
  if (process.platform !== 'linux' || process.arch !== 'x64') return;
  const dir = fixture(t), src = path.join(dir, 'src'), parent = path.join(dir, 'linux-stage2');
  const linuxHost = path.join(dir, 'linux-host'), winHost = path.join(dir, 'win-host');
  const nat = path.join(dir, 'win-native'), std = path.join(dir, 'win-std');
  const mingw = path.join(dir, 'win-mingw'), out = path.join(dir, 'out'), target = path.join(dir, 'stage3.target');
  const log = path.join(dir, 'win-cross-log.json'), preload = path.join(dir, 'preload.mjs');
  const tuple = 'windows_x86_64_cjnative';
  put(path.join(src, 'cjpm.toml'), '[workspace]\nmembers = ["packages/cjc"]\ncompile-option = "-O2"\n');
  put(path.join(src, 'packages/cjc/cjpm.toml'), '[package]\nlink-option = "${CANGJIE_HOME}/third_party/llvm/lib/libLLVM-15.so -lstdc++"\n');
  put(path.join(src, 'packages/basic/src/Version.cj'), 'public let CANGJIE_VERSION: String = "0.0.1"\n');
  put(path.join(src, 'packages/chir/src/Enums.cj'), fs.readFileSync(path.join(repo, 'packages/chir/src/Enums.cj'), 'utf8'));
  put(path.join(src, 'schema/StdxChirFormat.fbs'), 'table Dummy {}\n');
  put(path.join(src, 'runtime_shim/build_shim.mjs'), 'process.exit(0);\n');
  for (const obj of ['cjselfhost_llvmshim', 'cjc_llvm_backend', 'cjc_runtime_config', 'cjc_heap_defaults', 'cjc_mimalloc']) {
    put(path.join(src, 'runtime_shim/' + obj + '.o'), 'obj');
  }
  put(path.join(parent, 'bin/cjc'), 'linux-cjc');
  put(path.join(parent, 'third_party/flatbuffers/bin/flatc'), 'linux-flatc');
  put(path.join(linuxHost, 'tools/bin/cjpm'), 'linux-cjpm');
  put(path.join(winHost, 'LICENSE'), 'lic');
  put(path.join(winHost, 'Open_Source_Software_Notice.docx'), 'oss');
  put(path.join(nat, 'third_party/llvm/bin/libLLVM-15.dll'), 'llvm');
  put(path.join(nat, 'third_party/llvm/bin/libLLVM-Foundation-15.dll'), 'llvm-f');
  put(path.join(nat, 'third_party/llvm/fixed-llc/cjselfhost_llvmshim.o'), 'shim');
  put(path.join(std, 'runtime/lib/' + tuple + '/libcangjie-runtime.dll'), 'rt');
  put(path.join(std, 'lib/' + tuple + '/libcangjie-std.a'), 'std');
  put(path.join(std, 'modules/' + tuple + '/std/std.core.cjo'), 'cjo');
  put(path.join(std, 'third_party/flatbuffers/modules/flatbuffers.cjo'), 'fb');
  for (const f of ['crt2.o', 'dllcrt2.o', 'crtbegin.o', 'CRT_glob.o', 'crtend.o', 'libmsvcrt.a', 'libmingw32.a', 'libmingwex.a', 'libmoldname.a', 'libm.a', 'libpthread.a', 'libc++.dll.a', 'libunwind.dll.a']) {
    put(path.join(mingw, 'x86_64-w64-mingw32/lib', f), f);
  }
  put(path.join(mingw, 'x86_64-w64-mingw32/bin/libc++.dll'), 'cxx');
  put(path.join(mingw, 'x86_64-w64-mingw32/bin/libunwind.dll'), 'unwind');
  put(path.join(mingw, 'bin/llvm-readobj'), 'readobj');

  put(preload, `import fs from 'node:fs';
import cp from 'node:child_process';
const calls = [];
cp.spawnSync = (cmd, args, opts) => {
  calls.push({cmd, args, targetOs: opts?.env?.CJCJ_TARGET_OS, cc: opts?.env?.CC, cxx: opts?.env?.CXX});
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
    return {status: 0, stdout: 'Import {\\n  Name: ' + dll + '\\n}\\n'};
  }
  if (cmd.endsWith('/third_party/flatbuffers/bin/flatc')) {
    fs.writeFileSync(${JSON.stringify(log)}, JSON.stringify(calls));
    return {status: 0};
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
  const cjpm = calls.find(c => c.cmd.endsWith('/tools/bin/cjpm'));
  const options = JSON.parse(/compile-option = (.*)/.exec(cjpm.workspace)[1]);
  assert.equal(options, '-O2 --trimpath ' + JSON.stringify(path.join(src, '.native-link')));
  assert.match(cjpm.manifest, /@\.native-link\/cjc\.rsp/);
  assert.equal(cjpm.original, fs.readFileSync(path.join(src, 'packages/cjc/cjpm.toml'), 'utf8'));
  assert.ok(cjpm.args.includes('--target') && cjpm.args.includes('x86_64-w64-mingw32'));
  assert.ok(cjpm.args.includes('--incremental'));
  assert.ok(calls.some(c => c.cmd === path.join(mingw, 'bin/llvm-readobj')));
  assert.equal(fs.readFileSync(path.join(out, 'bin/cjc.exe'), 'utf8'), 'win-cjc');
  assert.equal(fs.readFileSync(path.join(out, 'bin/cjc-frontend.exe'), 'utf8'), 'win-cjc');
  assert.equal(fs.readFileSync(path.join(out, 'tools/bin/chir-dis.exe'), 'utf8'), 'win-cjc');
  assert.equal(fs.existsSync(path.join(out, 'libexec')), false);
  assert.equal(fs.existsSync(path.join(out, '.compiler-exec')), false);
  assert.equal(fs.existsSync(path.join(out, 'bin/cjc.exe.entry')), false);
});

test('Linux->Windows stage3-std cross-build stages MinGW libs, skips flatc .exe, and checks Windows macro DLLs', t => {
  if (process.platform !== 'linux' || process.arch !== 'x64') return;
  const dir = fixture(t), src = path.join(dir, 'src'), sdk = path.join(dir, 'linux-stage2');
  const rt = path.join(dir, 'win-runtime'), nat = path.join(dir, 'win-native');
  const mingw = path.join(dir, 'win-mingw'), inc = path.join(dir, 'win-include'), out = path.join(dir, 'out');
  const log = path.join(dir, 'win-std-log.json'), preload = path.join(dir, 'preload.mjs');
  const tuple = 'windows_x86_64_cjnative';
  put(path.join(src, 'runtime/stdlib/CMakeLists.txt'), 'option(CANGJIE_SKIP_FIND_OPENSSL "Do not look for OpenSSL package" OFF)\n');
  put(path.join(src, 'runtime/stdlib/libs/std/ast/native/CMakeLists.txt'), 'set(FLATC_EXECUTABLE ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc)\n');
  put(path.join(src, 'runtime/stdlib/libs/cmake/MakeCJNATIVEStdSharedLib.cmake'), 'if(WIN32)\n  list(APPEND set_env_path "LIBRARY_PATH=${CMAKE_BINARY_DIR}/lib/;${ENV_LIBRARY_PATH}")\nendif()\n');
  put(path.join(src, 'bounds/CMakeLists.txt'), 'bounds');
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
    '--stage', 'stage3-std', '--platform', 'windows-x64',
    '--sources', src, '--runtime', rt, '--native', nat, '--sdk', sdk, '--include', inc, '--out', out,
  ], {cwd: dir, encoding: 'utf8', env: {...process.env, CJCJ_WINDOWS_TOOLCHAIN: mingw}});
  assert.equal(child.status, 0, child.stderr);
  const calls = JSON.parse(fs.readFileSync(log, 'utf8'));
  const buildCall = calls.find(c => c.args[2] === 'build');
  assert.ok(buildCall.args.includes('--target') && buildCall.args.includes('windows-x86_64'));
  assert.equal(buildCall.args[buildCall.args.indexOf('--target-toolchain') + 1], path.join(mingw, 'bin'));
  assert.equal(buildCall.args[buildCall.args.indexOf('--target-sysroot') + 1], mingw);
  assert.match(fs.readFileSync(path.join(src, 'runtime/stdlib/CMakeLists.txt'), 'utf8'), /option\(CANGJIE_SKIP_FIND_OPENSSL "[^"]+" ON\)/);
  assert.equal(fs.readFileSync(path.join(src, 'runtime/stdlib/libs/std/ast/native/CMakeLists.txt'), 'utf8'),
    'set(FLATC_EXECUTABLE ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc)\n');
  assert.match(fs.readFileSync(path.join(src, 'runtime/stdlib/libs/cmake/MakeCJNATIVEStdSharedLib.cmake'), 'utf8'), /if\(CMAKE_HOST_WIN32\)/);
  assert.ok(fs.existsSync(path.join(out, 'runtime/lib/' + tuple + '/libcangjie-std-deriving.dll')));
});
