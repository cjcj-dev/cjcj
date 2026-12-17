// Phase 2 distributed build: LLVM shard partitioning, the optional S3/R2 sccache
// backend, and the Prepare fan-out/fan-in topology that wires them together.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import {
  LLVM_SHARD_COUNT,
  LLVM_SHARD_GROUPS,
  externalProjectConfigureStamp,
  llvmShardGroup,
  parseLlvmShardSpec,
  parseNinjaLibraryTargets,
  partitionLlvmTargets,
} from '../../build/lib/llvm-shards.mjs';
import { sccacheBackend } from '../../build/ci/sccache-backend.mjs';

function yaml(file) {
  const result = spawnSync('/usr/bin/python3', [
    '-c', 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))',
  ], { input: fs.readFileSync(path.join(repo, file)), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

// A realistic slice of `ninja -t targets all` in the cjnative build tree.
const LIBS = [
  'LLVMSupport', 'LLVMDemangle', 'LLVMCore', 'LLVMBitReader', 'LLVMBitWriter', 'LLVMIRReader', 'LLVMObject',
  'LLVMMC', 'LLVMMCParser', 'LLVMOption', 'LLVMProfileData', 'LLVMTextAPI', 'LLVMRemarks', 'LLVMLinker',
  'LLVMAnalysis', 'LLVMTransformUtils', 'LLVMScalarOpts', 'LLVMInstCombine', 'LLVMipo', 'LLVMVectorize',
  'LLVMInstrumentation', 'LLVMCodeGen', 'LLVMSelectionDAG', 'LLVMGlobalISel', 'LLVMAsmPrinter', 'LLVMPasses',
  'LLVMCodeGenTypes', 'LLVMTarget', 'LLVMCFGuard', 'LLVMCoroutines', 'LLVMObjCARCOpts', 'LLVMAggressiveInstCombine',
  'LLVMX86CodeGen', 'LLVMX86Desc', 'LLVMX86Info', 'LLVMX86AsmParser', 'LLVMX86Disassembler',
  'LLVMAArch64CodeGen', 'LLVMAArch64Desc', 'LLVMAArch64Info', 'LLVMAArch64Utils',
  'LLVMARMCodeGen', 'LLVMARMDesc', 'LLVMARMInfo', 'LLVMARMUtils',
  'LLVMWebAssemblyCodeGen', 'LLVMWebAssemblyDesc', 'LLVMWebAssemblyInfo',
  'lldCommon', 'lldELF', 'lldCOFF', 'lldMachO', 'lldWasm', 'lldMinGW',
  'clangBasic', 'clangLex', 'clangParse', 'clangAST', 'clangSema', 'clangCodeGen', 'clangDriver', 'clangFrontend',
  'LLVMCangjieSomethingNew', 'gtest',
];
const NINJA = [
  'build.ninja: RERUN_CMAKE',
  'all: phony',
  'bin/llvm-tblgen: CXX_EXECUTABLE_LINKER__llvm-tblgen_Release',
  'lib/libLLVM.so: CXX_SHARED_LIBRARY_LINKER__LLVM_Release',
  'tools/clang/lib/Basic/CMakeFiles/obj.clangBasic.dir/Version.cpp.o: CXX_COMPILER__obj.clangBasic_Release',
  ...LIBS.map((name) => `lib/lib${name}.a: CXX_STATIC_LIBRARY_LINKER__${name}_Release`),
  'lib/libLLVMSupport.a: phony',
].join('\n');

test('ninja target parsing keeps exactly the static libraries of the cjnative tree', () => {
  const targets = parseNinjaLibraryTargets(NINJA);
  assert.deepEqual(targets, LIBS.map((name) => `lib/lib${name}.a`).sort());
  assert.deepEqual(parseNinjaLibraryTargets('lib/LLVMCore.lib: CXX_STATIC_LIBRARY_LINKER__LLVMCore_Release\n'),
    ['lib/LLVMCore.lib']);
});

test('LLVM shard groups route the named libraries and catch everything else in core', () => {
  assert.deepEqual(LLVM_SHARD_GROUPS, ['core', 'codegen_transforms', 'targets_lld', 'clang']);
  assert.equal(LLVM_SHARD_COUNT, LLVM_SHARD_GROUPS.length);
  for (const [lib, group] of [
    ['lib/libLLVMSupport.a', 'core'], ['lib/libLLVMCore.a', 'core'], ['lib/libgtest.a', 'core'],
    ['lib/libLLVMCangjieSomethingNew.a', 'core'],
    ['lib/libLLVMCodeGen.a', 'codegen_transforms'], ['lib/libLLVMipo.a', 'codegen_transforms'],
    ['lib/libLLVMScalarOpts.a', 'codegen_transforms'], ['lib/libLLVMAnalysis.a', 'codegen_transforms'],
    ['lib/libLLVMX86CodeGen.a', 'targets_lld'], ['lib/libLLVMAArch64Desc.a', 'targets_lld'],
    ['lib/libLLVMARMUtils.a', 'targets_lld'], ['lib/libLLVMWebAssemblyInfo.a', 'targets_lld'],
    ['lib/liblldELF.a', 'targets_lld'], ['lib/LLVMX86Desc.lib', 'targets_lld'],
    ['lib/libclangSema.a', 'clang'], ['lib/libclangBasic.a', 'clang'],
  ]) assert.equal(llvmShardGroup(lib), group, lib);
});

test('LLVM shard partition is complete, disjoint and deterministic for every K', () => {
  const targets = parseNinjaLibraryTargets(NINJA);
  for (let k = 1; k <= 8; k++) {
    const shards = partitionLlvmTargets(targets, k);
    assert.equal(shards.length, k);
    const flat = shards.flat();
    assert.equal(new Set(flat).size, flat.length, `K=${k}: overlap`);
    assert.deepEqual([...flat].sort(), [...targets].sort(), `K=${k}: incomplete`);
    assert.deepEqual(partitionLlvmTargets([...targets].reverse(), k), shards, `K=${k}: order dependent`);
  }
  const four = partitionLlvmTargets(targets, 4);
  for (const [i, group] of LLVM_SHARD_GROUPS.entries()) {
    assert.ok(four[i].length > 0, group);
    assert.ok(four[i].every((lib) => llvmShardGroup(lib) === group), group);
  }
  assert.ok(partitionLlvmTargets(targets, 8).every((shard) => shard.length > 0));
  assert.throws(() => partitionLlvmTargets(targets, 0), /shard count/);
});

test('--llvm-shard accepts i/K and rejects anything else', () => {
  assert.deepEqual(parseLlvmShardSpec('1/4'), { index: 1, count: 4 });
  assert.deepEqual(parseLlvmShardSpec('4/4'), { index: 4, count: 4 });
  for (const bad of ['0/4', '5/4', '1', '1/0', 'a/b', '1/4/2', '', true, '-1/4'])
    assert.throws(() => parseLlvmShardSpec(bad), /--llvm-shard/, String(bad));
});

test('the cjnative ExternalProject configure stamp is discovered, never guessed', () => {
  const outer = [
    'third_party/cjnative-prefix/src/cjnative-stamp/cjnative-build: CUSTOM_COMMAND',
    'third_party/cjnative-prefix/src/cjnative-stamp/cjnative-configure: CUSTOM_COMMAND',
    'third_party/xml2-prefix/src/xml2-stamp/xml2-configure: CUSTOM_COMMAND',
  ].join('\n');
  assert.equal(externalProjectConfigureStamp(outer, 'cjnative'),
    'third_party/cjnative-prefix/src/cjnative-stamp/cjnative-configure');
  assert.throws(() => externalProjectConfigureStamp('all: phony\n', 'cjnative'), /cjnative-configure/);
});

test('build-llvm.mjs shard mode warms only its partition and stops before install', () => {
  const source = fs.readFileSync(path.join(repo, 'build/build-llvm.mjs'), 'utf8');
  assert.match(source, /parseLlvmShardSpec\(options\['llvm-shard'\]\)/);
  assert.match(source, /externalProjectConfigureStamp\(/);
  assert.match(source, /partitionLlvmTargets\(/);
  // The shard returns before `cmake --install` and the default (assemble) path is unchanged.
  const fn = source.slice(source.indexOf('function buildAndInstallLlvm()'));
  assert.ok(fn.indexOf('if (shard)') < fn.indexOf("cmake('--install', build)"));
  assert.match(source, /if \(shard\) \{[^}]*warmLlvmShard\(\);[^}]*\}/s);
});

test('sccache backend: GHA/local by default, S3/R2 only with a bucket and credentials', () => {
  assert.deepEqual(sccacheBackend({}), { backend: 'local', env: {}, warning: null });
  assert.deepEqual(sccacheBackend({ bucket: '', endpoint: 'https://x.r2.cloudflarestorage.com' }),
    { backend: 'local', env: {}, warning: null });
  const noCreds = sccacheBackend({ bucket: 'cjcj-sccache', hasCredentials: false, platform: 'linux-x64' });
  assert.equal(noCreds.backend, 'local');
  assert.match(noCreds.warning, /credentials/);
  const r2 = sccacheBackend({
    bucket: 'cjcj-sccache', endpoint: 'https://acc.r2.cloudflarestorage.com', hasCredentials: true,
    platform: 'linux-x64', keyPrefix: '',
  });
  assert.deepEqual(r2, {
    backend: 's3', warning: null,
    env: {
      SCCACHE_BUCKET: 'cjcj-sccache', SCCACHE_ENDPOINT: 'https://acc.r2.cloudflarestorage.com',
      SCCACHE_REGION: 'auto', SCCACHE_S3_USE_SSL: 'true', SCCACHE_S3_KEY_PREFIX: 'cjcj/linux-x64',
    },
  });
  const s3 = sccacheBackend({ bucket: 'b', hasCredentials: true, platform: 'darwin-arm64', region: 'eu-west-1', keyPrefix: 'ci' });
  assert.deepEqual(s3.env, { SCCACHE_BUCKET: 'b', SCCACHE_REGION: 'eu-west-1', SCCACHE_S3_KEY_PREFIX: 'ci/darwin-arm64' });
  assert.throws(() => sccacheBackend({ bucket: 'b', hasCredentials: true, platform: 'linux x64' }), /platform/);
  assert.throws(() => sccacheBackend({ bucket: 'b', hasCredentials: true, platform: 'linux-x64', endpoint: 'ftp://x' }), /endpoint/);
});

test('sccache action selects the backend and skips actions/cache when S3/R2 is active', () => {
  const { inputs, outputs, runs } = yaml('.github/actions/sccache/action.yml');
  for (const name of ['s3-bucket', 's3-endpoint', 's3-region', 's3-key-prefix', 's3-access-key-id', 's3-secret-access-key', 'restore-from'])
    assert.equal(inputs[name].required, false, name);
  assert.equal(outputs.backend.value, '${{ steps.backend.outputs.backend }}');
  const step = (id) => runs.steps.find((s) => s.id === id);
  assert.match(step('backend').run, /node build\/ci\.mjs sccache-backend/);
  assert.equal(step('backend').env.HAS_CREDENTIALS,
    "${{ inputs.s3-access-key-id != '' && inputs.s3-secret-access-key != '' }}");
  // Credentials reach only the step that starts the server, never $GITHUB_ENV.
  const start = runs.steps.find((s) => s.name === 'Start sccache server on the restored cache');
  assert.equal(start.env.AWS_ACCESS_KEY_ID, "${{ steps.backend.outputs.backend == 's3' && inputs.s3-access-key-id || '' }}");
  assert.equal(start.env.AWS_SECRET_ACCESS_KEY, "${{ steps.backend.outputs.backend == 's3' && inputs.s3-secret-access-key || '' }}");
  // Elsewhere the credentials may only be tested for emptiness, never passed on.
  for (const s of runs.steps) if (s !== start) assert.doesNotMatch(JSON.stringify(s.env ?? {}), /inputs\.s3-(?:access-key-id|secret-access-key) (?:\}\}|\|\|)/, s.name);
  assert.match(step('restore').if, /steps\.backend\.outputs\.backend == 'local'/);
  // actions/cache matches on key and path: a restore-from session must use that component's dir.
  assert.match(step('restore').with.key, /^sccache-\$\{\{ inputs\.restore-from \|\| inputs\.component \}\}-/);
  assert.equal(step('restore').with.path, '${{ runner.temp }}/sccache-${{ inputs.restore-from || inputs.component }}');
  const configure = runs.steps.find((s) => s.name === 'Configure sccache disk cache and compiler launchers');
  assert.equal(configure.env.RESTORE_FROM, '${{ inputs.restore-from }}');
  assert.match(configure.run, /dir="\$RUNNER_TEMP\/sccache-\$\{RESTORE_FROM:-\$COMPONENT\}"/);
  assert.match(configure.run, /case "\$COMPONENT\$PLATFORM\$PIN\$RESTORE_FROM" in/);
  const save = runs.steps.find((s) => s.name === 'Save sccache disk cache');
  assert.match(save.if, /env\.SCCACHE_BACKEND != 's3'/);
});

test('Prepare probes the LLVM cache and fans out K=4 shards only on a miss', () => {
  const { jobs } = yaml('.github/workflows/prepare.yml');
  const native = jobs['native-base-linux-x64'].steps;
  const nativeKey = native.find((s) => s.id === 'llvm_cache').with.key;
  for (const platform of ['linux-x64', 'linux-aarch64']) {
    const probe = jobs[`llvm-probe-${platform}`];
    const shard = jobs[`llvm-shard-${platform}`];
    const base = jobs[`native-base-${platform}`];
    assert.equal(probe.env.PLATFORM, platform);
    assert.equal(shard.env.PLATFORM, platform);
    assert.equal(base.env.PLATFORM, platform);
    // Same key text as the assemble job; lookup-only so a hit downloads nothing.
    const lookup = probe.steps.find((s) => s.id === 'llvm_cache');
    assert.equal(lookup.uses, 'actions/cache/restore@v6.1.0');
    assert.equal(lookup.with.key, nativeKey);
    assert.equal(lookup.with['lookup-only'], true);
    assert.equal(probe.outputs.hit, '${{ steps.llvm_cache.outputs.cache-hit }}');
    // A probe failure must not turn the Prepare run red (Release/CI only accept green runs).
    assert.equal(probe['continue-on-error'], true);
    assert.equal(shard['continue-on-error'], true);
    // Zero shard runners on a cache hit.
    assert.deepEqual(shard.needs, ['plan', `llvm-probe-${platform}`]);
    assert.match(shard.if, new RegExp(`needs\\.llvm-probe-${platform}\\.outputs\\.hit != 'true'`));
    assert.deepEqual(shard.strategy.matrix.shard, [1, 2, 3, 4]);
    assert.equal(shard.strategy['fail-fast'], false);
    const warm = shard.steps.find((s) => s.run?.includes('build/build-llvm.mjs'));
    assert.match(warm.run, /--llvm-shard "\$\{\{ matrix\.shard \}\}\/4"/);
    assert.match(warm.run, /--sources \.\.\/sources --out \.\.\/base\/native --work \.\.\/native-work/);
    const session = shard.steps.find((s) => s.uses === './.github/actions/sccache' && s.with.mode !== 'report');
    assert.equal(session.with['restore-from'], 'native');
    assert.equal(session.with['cache-size'], '2G');
    const upload = shard.steps.find((s) => s.uses?.startsWith('actions/upload-artifact@'));
    assert.equal(upload.with.name, 'llvm-shard-sccache-${{ env.PLATFORM }}-${{ matrix.shard }}');
    const archive = shard.steps.find((s) => s.name === "Archive the shard's new sccache objects");
    assert.match(archive.run, /^cd "\$RUNNER_TEMP\/sccache-native"$/m);
    assert.equal(upload.with['retention-days'], 1);
    assert.match(upload.if, /steps\.shard_session\.outputs\.backend == 'local'/);
    // Fan-in: the assemble job waits for the shards but never because of them.
    assert.ok(base.needs.includes(`llvm-shard-${platform}`));
    assert.match(base.if, /^\$\{\{ !cancelled\(\) && needs\.plan\.result == 'success' && /);
    assert.doesNotMatch(base.if, /llvm-shard.*result/);
  }
  assert.equal(jobs['native-base-other'].needs, 'plan');
  // The assemble job seeds its sccache dir from the shard artifacts before the server starts.
  const seed = native.findIndex((s) => s.uses?.startsWith('actions/download-artifact@'));
  const llvmSession = native.findIndex((s) => s.id === 'llvm_session');
  assert.ok(seed > 0 && seed < llvmSession);
  assert.equal(native[seed].with.pattern, 'llvm-shard-sccache-${{ env.PLATFORM }}-*');
  assert.equal(native[seed]['continue-on-error'], true);
  assert.equal(native[seed].id, 'shard_download');
  assert.equal(native[seed + 1].if, "steps.shard_download.outcome == 'success'");
  assert.equal(native[seed + 1]['continue-on-error'], true);
  const build = native.find((s) => s.run?.startsWith('node build/build-llvm.mjs'));
  assert.equal(build.if, "steps.llvm_cache.outputs.cache-hit != 'true'");
  assert.ok(native.indexOf(build) > llvmSession);
  // Optional S3/R2: every LLVM session forwards the repo vars/secrets.
  for (const steps of [native, jobs['llvm-shard-linux-x64'].steps]) {
    for (const s of steps.filter((s) => s.uses === './.github/actions/sccache' && s.with.mode !== 'report')) {
      assert.equal(s.with['s3-bucket'], '${{ vars.SCCACHE_BUCKET }}');
      assert.equal(s.with['s3-endpoint'], '${{ vars.SCCACHE_ENDPOINT }}');
      assert.equal(s.with['s3-access-key-id'], '${{ secrets.SCCACHE_AWS_ACCESS_KEY_ID }}');
      assert.equal(s.with['s3-secret-access-key'], '${{ secrets.SCCACHE_AWS_SECRET_ACCESS_KEY }}');
    }
  }
});

test('Prepare shard import discards truncated archives and still seeds the native cache', (t) => {
  const steps = yaml('.github/workflows/prepare.yml').jobs['native-base-linux-x64'].steps;
  const download = steps.findIndex((s) => s.name === 'Download LLVM shard caches');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'llvm-seed-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const cwd = path.join(root, 'workspace');
  fs.mkdirSync(cwd);
  const seed = () => {
    const result = spawnSync('bash', ['-eo', 'pipefail', '-c', steps[download + 1].run], {
      cwd, env: { ...process.env, RUNNER_TEMP: root }, encoding: 'utf8',
    });
    assert.equal(result.status, 0, `optional shard import blocked the build: ${result.stderr}`);
  };
  seed(); // No artifacts (e.g. S3).
  for (const name of ['bad', 'good']) {
    const dir = path.resolve(cwd, steps[download].with.path, name);
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(cwd, name), name.repeat(1024));
    const archive = path.join(dir, 'cache.tar');
    const tar = spawnSync('tar', ['-cf', archive, name], { cwd });
    assert.equal(tar.status, 0);
    if (name === 'bad') fs.truncateSync(archive, 1024); // Header and partial payload.
  }
  seed();
  const cache = path.join(root, 'sccache-native');
  assert.deepEqual(fs.readdirSync(cache), ['good']);
  assert.equal(fs.readFileSync(path.join(cache, 'good'), 'utf8'), 'good'.repeat(1024));
});

test('macOS runner demand: the LLVM fan-out never adds macOS jobs and Darwin cross-std is Xcode-only', async () => {
  const { jobs } = yaml('.github/workflows/prepare.yml');
  const added = Object.keys(jobs).filter((name) => /^llvm-(probe|shard)-/.test(name));
  assert.deepEqual(added.sort(), ['llvm-probe-linux-aarch64', 'llvm-probe-linux-x64', 'llvm-shard-linux-aarch64', 'llvm-shard-linux-x64']);
  for (const name of added) assert.doesNotMatch(String(jobs[name]['runs-on']), /macos|matrix\.runner/, name);
  // Darwin native bases keep their own single runner each; only Linux fans out.
  assert.equal(jobs['native-base-other'].strategy.matrix, '${{ fromJSON(needs.plan.outputs.native_matrix) }}');
  const { CROSS_STD_TARGETS } = await import('../../build/ci/config.mjs');
  const darwin = CROSS_STD_TARGETS.filter(({ host }) => host.startsWith('darwin-'));
  assert.ok(darwin.length > 0);
  for (const { target, kind, runner } of darwin) {
    assert.equal(kind, 'xcode-ios', target);
    assert.match(runner, /^macos-/, target);
  }
  for (const { target, runner } of CROSS_STD_TARGETS.filter(({ kind }) => kind !== 'xcode-ios'))
    assert.match(runner, /^ubuntu-/, target);
});
