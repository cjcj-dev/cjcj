// Phase 2 distributed build: LLVM shard partitioning, the optional S3/R2 sccache
// backend, and the Prepare fan-out/fan-in topology that wires them together.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import {
  batchNinjaTargets,
  externalProjectConfigureStamp,
  linksSharedLibrary,
  llvmHostTools,
  llvmLibraryWeight,
  llvmShardBuildTargets,
  llvmShardWeights,
  needsExternalProjectBuild,
  objectGroupUnits,
  parseLlvmShardSpec,
  parseNinjaLibraryTargets,
  parseNinjaObjectTargets,
  partitionLlvmTargets,
  prebuiltHostToolsDir,
  rejectCostlyUnits,
  shardObjects,
} from '../../build/lib/llvm-shards.mjs';
import { sccacheBackend } from '../../build/ci/sccache-backend.mjs';
import { collectNewCacheFiles, listCacheFiles, manifestEntry, seedCache, snapshotCache } from '../../build/ci/llvm-shard-cache.mjs';
import { ALL_PLATFORMS, CROSS_STD_BUILDS } from '../../build/ci/config.mjs';
import { SHARDED_OTHER_PLATFORMS, planPrepare } from '../../build/ci/plans.mjs';
import os from 'node:os';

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

// Every library with at least 14 objects in the linux-x64 native build of Prepare #51192585381.
const OBJECTS = {
  LLVMCodeGen: 242, LLVMSupport: 172, clangStaticAnalyzerCheckers: 138, LLVMAnalysis: 125, clangAST: 114,
  clangCodeGen: 104, LLVMTransformUtils: 98, LLVMDebugInfoPDB: 93, clangSema: 87, LLVMCore: 85,
  LLVMScalarOpts: 82, clangDriver: 78, LLVMMC: 73, clangBasic: 73, LLVMX86CodeGen: 71,
  LLVMAArch64CodeGen: 68, LLVMOrcJIT: 58, LLVMWebAssemblyCodeGen: 52, LLVMipo: 49,
  clangStaticAnalyzerCore: 49, lldELF: 41, LLVMDebugInfoCodeView: 40, LLVMJITLink: 37, LLVMObject: 37,
  LLVMVectorize: 37, clangAnalysis: 33, clangFrontend: 32, LLVMObjectYAML: 31, lldMachO: 30,
  LLVMDebugInfoDWARF: 29, LLVMGlobalISel: 29, clangScalableStaticAnalysisCore: 29, LLVMInstrumentation: 28,
  LLVMAsmPrinter: 27, LLVMObjCopy: 26, LLVMSelectionDAG: 26, clangLex: 26, LLVMTableGenCommon: 25,
  LLVMMCA: 24, clangFormat: 23, LLVMProfileData: 22, LLVMDebugInfoGSYM: 20, LLVMDebugInfoLogicalView: 20,
  LLVMCAS: 19, clangParse: 19, clangAnalysisFlowSensitive: 18, lldCOFF: 18, LLVMTargetParser: 17,
  LLVMX86Desc: 17, clangSerialization: 17, clangTooling: 17, LLVMInstCombine: 15, LLVMOrcTargetProcess: 15,
  LLVMSandboxIR: 15, LLVMTextAPI: 15, LLVMBinaryFormat: 14, LLVMMCParser: 14, LLVMTableGen: 14,
  LLVMXRay: 14, clangScalableStaticAnalysisAnalyses: 14, lldWasm: 14,
};
const WEIGHTED_NINJA = [
  NINJA,
  ...Object.keys(OBJECTS).filter((name) => !LIBS.includes(name))
    .map((name) => `lib/lib${name}.a: CXX_STATIC_LIBRARY_LINKER__${name}_Release`),
].join('\n') + '\n' + Object.entries(OBJECTS).flatMap(([name, n]) => Array.from({ length: n }, (_, i) =>
  name.startsWith('clang')
    ? `tools/clang/lib/X/CMakeFiles/obj.${name}.dir/File${i}.cpp.o: CXX_COMPILER__obj.${name}_Release`
    : `lib/X/CMakeFiles/${name}.dir/File${i}.cpp.o: CXX_COMPILER__${name}_Release`)).join('\n');
const clangLoad = (shard, objects) =>
  shard.filter((t) => t.includes('clang')).reduce((sum, t) => sum + llvmLibraryWeight(t, objects), 0);

test('LLVM library objects come from the same ninja listing in the spelling ninja accepts', () => {
  const objects = parseNinjaObjectTargets(WEIGHTED_NINJA);
  assert.equal(objects.get('LLVMCodeGen').length, 242);
  assert.equal(objects.get('clangSema').length, 87, 'obj.<name> object libraries map to the archive name');
  assert.equal(objects.get('clangBasic').length, 74, 'the base fixture already lists one clangBasic object');
  assert.ok(objects.get('clangBasic').includes('tools/clang/lib/Basic/CMakeFiles/obj.clangBasic.dir/Version.cpp.o'));
  assert.equal(objects.has('LLVMDemangle'), false);
  assert.equal(llvmLibraryWeight('lib/libLLVMCodeGen.a', objects), 242);
  assert.equal(llvmLibraryWeight('lib/libLLVMDemangle.a', objects), 1, 'a library without listed objects still weighs one');
  // Windows ninja: backslashes and .obj objects are kept verbatim; dependency files are not objects.
  const win = parseNinjaObjectTargets([
    'tools\\clang\\lib\\Sema\\CMakeFiles\\obj.clangSema.dir\\SemaExpr.cpp.obj: CXX_COMPILER__obj.clangSema_Release',
    'lib\\CodeGen\\CMakeFiles\\LLVMCodeGen.dir\\MachineInstr.cpp.obj: CXX_COMPILER__LLVMCodeGen_Release',
    'lib\\CodeGen\\CMakeFiles\\LLVMCodeGen.dir\\MachineInstr.cpp.obj.d: phony',
  ].join('\r\n'));
  assert.deepEqual([...win.entries()].sort(), [
    ['LLVMCodeGen', ['lib\\CodeGen\\CMakeFiles\\LLVMCodeGen.dir\\MachineInstr.cpp.obj']],
    ['clangSema', ['tools\\clang\\lib\\Sema\\CMakeFiles\\obj.clangSema.dir\\SemaExpr.cpp.obj']],
  ]);
});

test('a shard builds object files, never archives that would pull in every linked library', () => {
  const objects = parseNinjaObjectTargets(WEIGHTED_NINJA);
  const built = llvmShardBuildTargets(['lib/libclangSema.a', 'lib/libLLVMDemangle.a'], objects);
  assert.equal(built.length, 88);
  assert.ok(built.slice(0, 87).every((t) => t.endsWith('.cpp.o') && t.includes('obj.clangSema.dir')));
  assert.deepEqual(built.slice(87), ['lib/libLLVMDemangle.a'], 'archive fallback only when no object is listed');
  const batches = batchNinjaTargets(Array.from({ length: 1000 }, (_, i) => 'x'.repeat(99) + i % 10), 24000);
  assert.ok(batches.length > 1 && batches.every((b) => b.join(' ').length <= 24000));
  assert.equal(batches.flat().length, 1000);
  assert.deepEqual(batchNinjaTargets([]), []);
  const source = fs.readFileSync(path.join(repo, 'build/build-llvm.mjs'), 'utf8');
  const warm = source.slice(source.indexOf('function warmLlvmShard()'), source.indexOf('function bundlePythonAndLldb()'));
  assert.match(warm, /llvmShardBuildTargets\(/);
  assert.match(warm, /batchNinjaTargets\(targets\)/);
});

test('LLVM shard partition is complete, disjoint and deterministic for every K', () => {
  const listing = WEIGHTED_NINJA + '\n' + Array.from({ length: 100 }, (_, i) =>
    `tools\\big\\CMakeFiles\\big-tool.dir\\File${i}.cpp.obj: CXX_COMPILER__big-tool_Release`).join('\n');
  const objects = parseNinjaObjectTargets(listing);
  const libraries = parseNinjaLibraryTargets(listing);
  const targets = [...libraries, ...objectGroupUnits(libraries, objects)];
  assert.ok(targets.includes('objects:big-tool'));
  for (let k = 1; k <= 16; k++) {
    for (const objectTargets of [objects, new Map()]) {
      const shards = partitionLlvmTargets(targets, k, objectTargets);
      assert.equal(shards.length, k);
      // What ninja is asked for, not how the units are spelled: a chunk names no ninja target.
      const flat = shards.flatMap((shard) => llvmShardBuildTargets(shard, objectTargets));
      assert.equal(new Set(flat).size, flat.length, `K=${k}: overlap`);
      assert.deepEqual([...flat].sort(), llvmShardBuildTargets(targets, objectTargets).sort(), `K=${k}: incomplete`);
      assert.deepEqual(partitionLlvmTargets([...targets].reverse(), k, objectTargets), shards, `K=${k}: order dependent`);
      assert.ok(shards.every((shard) => shard.length > 0 && shard.join() === [...shard].sort().join()), `K=${k}: empty or unsorted`);
      assert.deepEqual(llvmShardWeights(shards, objectTargets), shards.map((shard) => llvmShardBuildTargets(shard, objectTargets).length));
    }
    // Without listed objects a unit cannot be split: the archives themselves are the partition.
    assert.deepEqual(partitionLlvmTargets(targets, k).flat().sort(), [...targets].sort());
  }
  assert.deepEqual(partitionLlvmTargets(targets, 1, objects), [[...targets].sort()], 'one shard needs no chunks');
  assert.throws(() => partitionLlvmTargets(targets, 0), /shard count/);
});

test('LLVM shards share every large library evenly, so one library cannot form a long pole', () => {
  const targets = parseNinjaLibraryTargets(WEIGHTED_NINJA);
  const objects = parseNinjaObjectTargets(WEIGHTED_NINJA);
  const libraryOf = new Map([...objects].flatMap(([name, list]) => list.map((object) => [object, name])));
  const large = [...objects].filter(([, list]) => list.length > 60);
  assert.ok(large.some(([name]) => name === 'LLVMAArch64CodeGen'));
  const spread = (values) => Math.max(...values) - Math.min(...values);
  for (const k of [2, 4, 8]) {
    const shards = partitionLlvmTargets(targets, k, objects);
    for (const unit of shards.flat()) assert.ok(llvmLibraryWeight(unit, objects) <= 60, `K=${k}: ${unit}`);
    const built = shards.map((shard) => llvmShardBuildTargets(shard, objects));
    for (const [name] of large) {
      const parts = built.map((list) => list.filter((object) => libraryOf.get(object) === name).length);
      assert.ok(spread(parts) <= 1, `K=${k}: ${name} ${parts}`);
    }
    const weights = llvmShardWeights(shards, objects);
    assert.ok(Math.max(...weights) / Math.min(...weights) <= 1.15, `K=${k}: ${weights}`);
    // clang objects cost more than LLVM ones, so each family is level on its own.
    const clang = shards.map((shard) => clangLoad(shard, objects));
    const clangTotal = clangLoad(targets, objects);
    assert.equal(clang.reduce((a, b) => a + b, 0), clangTotal);
    assert.ok(Math.max(...clang) <= clangTotal / k + 60, `K=${k}: clang ${clang}`);
    assert.ok(clang.every((c) => c > 0), `K=${k}: a shard without clang work ${clang}`);
  }
});

test('--llvm-shard accepts i/K and rejects anything else', () => {
  assert.deepEqual(parseLlvmShardSpec('2/2'), { index: 2, count: 2 });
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

test('shards also cover the objects no static library owns: tools, libclang, compiler-rt', () => {
  const groups = { libclang: 23, 'llvm-cov': 12, 'llvm-tblgen': 42, 'clang_rt.builtins-x86_64': 173, 'RTAsan.x86_64': 31 };
  const listing = WEIGHTED_NINJA + '\n' + Object.entries(groups).flatMap(([name, n]) =>
    Array.from({ length: n }, (_, i) => `x/CMakeFiles/${name}.dir/F${i}.cpp.o: CXX_COMPILER__${name}_Release`)).join('\n');
  const libraries = parseNinjaLibraryTargets(listing);
  const objects = parseNinjaObjectTargets(listing);
  const units = objectGroupUnits(libraries, objects);
  assert.deepEqual(units, Object.keys(groups).map((name) => 'objects:' + name).sort());
  for (const k of [4, 8]) {
    const shards = partitionLlvmTargets([...libraries, ...units], k, objects);
    const built = shards.flatMap((shard) => llvmShardBuildTargets(shard, objects)).filter((t) => t.endsWith('.o'));
    assert.deepEqual(built.sort(), [...objects.values()].flat().sort(), `K=${k}: every listed object is built exactly once`);
    // The cheap C builtins must not displace clang objects: clang alone stays balanced.
    const clang = shards.map((shard) => llvmShardBuildTargets(shard, objects).filter((t) => /obj\.clang|libclang/.test(t)).length);
    const total = clang.reduce((a, b) => a + b, 0);
    assert.ok(Math.max(...clang) <= Math.ceil(total / k) + 30, `K=${k}: ${clang}`);
  }
});

test('a shard never links libLLVM or runs the cjnative build to reach an object', () => {
  assert.equal(linksSharedLibrary('clang++ -fPIC -O3 -shared -Wl,-soname,libLLVM.so.23.1 -o lib/libLLVM.so.23.1'), true);
  assert.equal(linksSharedLibrary('clang++ -dynamiclib -o lib/libLLVM.dylib'), true);
  assert.equal(linksSharedLibrary('clang++ -o bin/llvm-tblgen a.o\nclang++ -DX=-shared-ish -c a.cpp'), false);
  const stamp = 'third_party/cjnative-prefix/src/cjnative-stamp/cjnative-';
  assert.equal(needsExternalProjectBuild(`cmake -E touch /w/${stamp}build`, 'cjnative'), true);
  assert.equal(needsExternalProjectBuild(('touch D:/w/' + stamp + 'build').replaceAll('/', '\\'), 'cjnative'), true);
  assert.equal(needsExternalProjectBuild(`touch /w/${stamp}configure`, 'cjnative'), false);
  const source = fs.readFileSync(path.join(repo, 'build/build-llvm.mjs'), 'utf8');
  const warm = source.slice(source.indexOf('function warmLlvmShard()'), source.indexOf('function unusedToolFlags()'));
  assert.match(warm, /linksSharedLibrary\(ninjaCommands\(llvmBuild,/);
  assert.match(warm, /!needsExternalProjectBuild\(ninjaCommands\(build, \[group\[0\]\]\), 'cjnative'\)/);
  // The guard covers libraries too: lld objects depend on the linked libLLVM.
  assert.match(warm, /units = rejectCostlyUnits\(\[\.\.\.libraries, \.\.\.objectGroupUnits\(libraries, objectTargets\)\],/);
  assert.match(warm, /partitionLlvmTargets\(units, shard\.count, objectTargets\)/);
  assert.match(warm, /\n  warmCompilerObjects\(\);\n\}/);
});

test('one lld library cannot make a shard compile the libLLVM it links', () => {
  const units = LIBS.map((name) => `lib/lib${name}.a`);
  let queries = 0;
  const lld = (some) => { queries++; return some.some((unit) => unit.includes('/liblld')); };
  const kept = rejectCostlyUnits(units, lld);
  assert.deepEqual(kept, units.filter((unit) => !unit.includes('/liblld')));
  assert.ok(queries < units.length, `${queries} queries for ${units.length} units`);
  assert.deepEqual(rejectCostlyUnits(units, () => false), units);
  assert.deepEqual(rejectCostlyUnits(units, () => true), []);
  assert.deepEqual(rejectCostlyUnits([], () => true), []);
});

test('cangjie-compiler objects are dealt evenly out of every group', () => {
  const objects = ['Sema', 'CHIRBase', 'CHIRExtra'].flatMap((name, g) =>
    Array.from({ length: [232, 77, 72][g] }, (_, i) => `src/${name}/CMakeFiles/Cangjie${name}.dir/F${i}.cpp.o`));
  for (const count of [1, 4, 8]) {
    const shards = Array.from({ length: count }, (_, i) => shardObjects([...objects].reverse(), { index: i + 1, count }));
    assert.deepEqual(shards.flat().sort(), [...objects].sort());
    for (const name of ['Sema', 'CHIRBase', 'CHIRExtra']) {
      const sizes = shards.map((shard) => shard.filter((t) => t.includes(`src/${name}/`)).length);
      assert.ok(Math.max(...sizes) - Math.min(...sizes) <= 1, `K=${count} ${name}: ${sizes}`);
    }
  }
});

test('the Darwin cross host tools leave LLVM no reason to build a nested NATIVE tree', () => {
  assert.deepEqual(llvmHostTools(true), ['llvm-tblgen', 'clang-tblgen', 'llvm-config']);
  assert.deepEqual(llvmHostTools(false), ['llvm-tblgen', 'clang-tblgen', 'llvm-config', 'lldb-tblgen']);
});

test('Prepare probes the LLVM cache and fans out its shards only on a miss', () => {
  const { jobs } = yaml('.github/workflows/prepare.yml');
  const native = jobs['native-base-linux-x64'].steps;
  const nativeKey = native.find((s) => s.id === 'llvm_cache').with.key;
  for (const platform of ALL_PLATFORMS) {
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
    // The packed native-base entry also makes the LLVM build unnecessary: native-base restores it
    // before any LLVM step, so a packed hit alone must skip the shards even if the LLVM entry
    // was evicted. Same key step (anchored) and same paths (the cache version hashes them).
    const nativeKeyStep = native.find((s) => s.id === 'native_base_key');
    assert.deepEqual(probe.steps.find((s) => s.id === 'native_base_key'), nativeKeyStep);
    const packed = probe.steps.find((s) => s.id === 'native_base_cache');
    const nativePacked = native.find((s) => s.id === 'native_base_cache');
    assert.equal(packed.uses, 'actions/cache/restore@v6.1.0');
    assert.equal(packed.with.key, nativePacked.with.key);
    assert.equal(packed.with.path, nativePacked.with.path);
    assert.equal(packed.with['lookup-only'], true);
    assert.ok(probe.steps.indexOf(packed) < probe.steps.indexOf(lookup));
    assert.equal(lookup.if, "steps.native_base_cache.outputs.cache-hit != 'true'");
    assert.equal(
      probe.outputs.hit,
      "${{ steps.native_base_cache.outputs.cache-hit == 'true' || steps.llvm_cache.outputs.cache-hit == 'true' }}",
    );
    // A probe failure must not turn the Prepare run red (Release/CI only accept green runs).
    assert.equal(probe['continue-on-error'], true);
    assert.equal(shard['continue-on-error'], true);
    // Zero shard runners on a cache hit. Cross Linux builds also share llvm-host-tools.
    const hostTools = platform.startsWith('linux-') ? [] : ['llvm-host-tools'];
    const apple = platform.startsWith('darwin-') ? ['apple-sdks-probe', 'apple-sdks-pack'] : [];
    assert.deepEqual(shard.needs, ['plan', `llvm-probe-${platform}`, ...hostTools, ...apple]);
    assert.match(shard.if, new RegExp(`needs\\.llvm-probe-${platform}\\.outputs\\.hit != 'true'`));
    assert.deepEqual(shard.strategy.matrix, { shard: '${{ fromJSON(needs.plan.outputs.llvm_shards) }}' });
    assert.equal(shard.strategy['fail-fast'], false);
    const warm = shard.steps.find((s) => s.run?.includes('build/build-llvm.mjs'));
    assert.match(warm.run, /--llvm-shard "\$\{\{ matrix\.shard \}\}\/\$\{\{ strategy\.job-total \}\}"/);
    assert.match(warm.run, /--sources \.\.\/sources --out \.\.\/base\/native --work \.\.\/native-work/);
    const session = shard.steps.find((s) => s.uses === './.github/actions/sccache' && s.with.mode !== 'report');
    assert.equal(session.with['restore-from'], 'native');
    assert.equal(session.with['cache-size'], '2G');
    const upload = shard.steps.find((s) => s.uses?.startsWith('actions/upload-artifact@'));
    assert.equal(upload.with.name, 'llvm-shard-sccache-${{ env.PLATFORM }}-${{ matrix.shard }}');
    const archive = shard.steps.find((s) => s.name === "Archive the shard's new sccache objects");
    assert.match(archive.run, /^node build\/ci\.mjs llvm-shard-collect --dir "\$RUNNER_TEMP\/sccache-native" --manifest "\$RUNNER_TEMP\/llvm-shard\.manifest" --out "\$RUNNER_TEMP\/llvm-shard-sccache"$/);
    assert.doesNotMatch(JSON.stringify(shard.steps), /tar -|find \./);
    assert.equal(upload.with.path, '${{ runner.temp }}/llvm-shard-sccache');
    const snapshot = shard.steps.findIndex((s) => s.run?.startsWith('node build/ci.mjs llvm-shard-snapshot'));
    assert.ok(snapshot > shard.steps.findIndex((s) => s.id === 'shard_session'));
    assert.ok(snapshot < shard.steps.indexOf(warm));
    // Same runner image as the assemble job so the objects are hits there.
    assert.equal(shard['runs-on'], base['runs-on'], platform);
    // Linux probes may use any ubuntu image; Windows/macOS cache entries are only visible there.
    if (platform.startsWith('linux-')) assert.match(probe['runs-on'], /^ubuntu-/, platform);
    else assert.equal(probe['runs-on'], base['runs-on'], platform);
    assert.equal(upload.with['retention-days'], 1);
    assert.match(upload.if, /steps\.shard_session\.outputs\.backend == 'local'/);
    // Fan-in: the assemble job waits for the shards but never because of them.
    assert.ok(base.needs.includes(`llvm-shard-${platform}`));
    assert.match(base.if, /^\$\{\{ (?:always\(\) && )?!cancelled\(\) && needs\.plan\.result == 'success' && /);
    assert.doesNotMatch(base.if, /llvm-shard.*result/);
  }
  assert.equal(jobs['native-base-other'], undefined);
  // Windows shards get the same llvm-mingw toolchain as native-base, before the deps step.
  const shardSteps = jobs['llvm-shard-windows-x64'].steps;
  const tools = shardSteps.findIndex((s) => s.uses === './.github/actions/native-windows-tools');
  assert.ok(tools > 0 && tools < shardSteps.findIndex((s) => s.name === 'Install build dependencies'));
  assert.equal(shardSteps[tools].if, "runner.os == 'Windows'");
  const cross = shardSteps.findIndex((s) => s.name === 'Install Linux->Windows cross toolchain');
  assert.ok(cross > 0 && cross < shardSteps.findIndex((s) => s.name === 'Install build dependencies'));
  assert.equal(shardSteps[cross].if, "env.PLATFORM == 'windows-x64' && runner.os == 'Linux'");
  // Every assemble job seeds its sccache dir from the shard artifacts before the server starts.
  for (const platform of ALL_PLATFORMS) {
    const steps = jobs[`native-base-${platform}`].steps;
    const seed = steps.findIndex((s) => s.uses?.startsWith('actions/download-artifact@'));
    const llvmSession = steps.findIndex((s) => s.id === 'llvm_session');
    assert.ok(seed > 0 && seed < llvmSession, platform);
    assert.equal(steps[seed].with.pattern, 'llvm-shard-sccache-${{ env.PLATFORM }}-*');
    assert.equal(steps[seed]['continue-on-error'], true);
    assert.equal(steps[seed].with.path, '${{ runner.temp }}/llvm-shard-sccache');
    assert.equal(steps[seed].with['merge-multiple'], true);
    assert.doesNotMatch(steps[seed].if, /runner\.os/, platform);
    assert.equal(steps[seed + 1].name, 'Seed the LLVM sccache with the shard caches');
    assert.doesNotMatch(steps[seed + 1].if, /runner\.os/, platform);
    assert.equal(steps[seed + 1]['continue-on-error'], true);
    assert.equal(steps[seed + 1].run,
      'node build/ci.mjs llvm-shard-seed --from "$RUNNER_TEMP/llvm-shard-sccache" --dir "$RUNNER_TEMP/sccache-native"');
    const build = steps.find((s) => s.run?.startsWith('node build/build-llvm.mjs'));
    assert.equal(build.if, "steps.native_base_cache.outputs.cache-hit != 'true' && steps.llvm_cache.outputs.cache-hit != 'true'", platform);
    assert.ok(steps.indexOf(build) > llvmSession, platform);
  }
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

// Mainline 2db601c isolated shard imports so a broken download never blocks the build or
// leaks into SCCACHE_DIR. With the node seed and merge-multiple the unit is the whole
// download: on every native-base host the seed runs only when that download succeeded.
test('Prepare shard import seeds only after a successful download and never blocks the build', (t) => {
  const { jobs } = yaml('.github/workflows/prepare.yml');
  for (const platform of ALL_PLATFORMS) {
    const steps = jobs[`native-base-${platform}`].steps;
    const download = steps.find((s) => s.name === 'Download LLVM shard caches');
    const seed = steps[steps.indexOf(download) + 1];
    assert.equal(download.id, 'shard_download', platform);
    assert.equal(seed.if, `steps.${download.id}.outcome == 'success'`, platform);
  }
  const steps = jobs['native-base-linux-x64'].steps;
  const seedStep = steps.find((s) => s.name === 'Seed the LLVM sccache with the shard caches');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'llvm-seed-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const run = () => {
    const result = spawnSync('bash', ['-eo', 'pipefail', '-c', seedStep.run], {
      cwd: repo, env: { ...process.env, RUNNER_TEMP: root }, encoding: 'utf8',
    });
    assert.equal(result.status, 0, `optional shard import blocked the build: ${result.stderr}`);
    return result.stdout;
  };
  assert.match(run(), /seeded 0 shard/); // No artifacts (e.g. S3/R2 backend).
  const from = path.join(root, 'llvm-shard-sccache');
  fs.mkdirSync(path.join(from, 'a'), { recursive: true });
  fs.writeFileSync(path.join(from, 'a', 'obj'), 'good'.repeat(1024));
  assert.match(run(), /seeded 1 shard/);
  assert.deepEqual(listCacheFiles(path.join(root, 'sccache-native')), ['a/obj']);
});

test('Darwin LLVM probes and eight-way builds and the iOS cross-std use Ubuntu', () => {
  const { jobs } = yaml('.github/workflows/prepare.yml');
  const added = Object.keys(jobs).filter((name) => /^llvm-(probe|shard)-/.test(name));
  assert.deepEqual(added.sort(), ALL_PLATFORMS.flatMap((p) => [`llvm-probe-${p}`, `llvm-shard-${p}`]).sort());
  const plan = planPrepare({});
  for (const arch of ['arm64', 'x64']) {
    for (const kind of ['llvm-probe', 'llvm-shard', 'native-base']) {
      const job = jobs[`${kind}-darwin-${arch}`];
      const [, runner] = /needs\.plan\.outputs\.(\w+_runner)/.exec(job['runs-on']);
      assert.equal(plan[runner], 'ubuntu-24.04');
      assert.ok(job['timeout-minutes'] >= (kind === 'llvm-probe' ? 30 : 240));
    }
  }
  assert.deepEqual(CROSS_STD_BUILDS.filter(({ kind }) => kind === 'xcode-ios'), [{
    host: 'linux-x64', kind: 'xcode-ios', runner: 'ubuntu-24.04', release_host: 'darwin-arm64',
    targets: ['ios-aarch64', 'ios-simulator-aarch64', 'ios-simulator-x86_64'],
  }]);
});

test('Prepare plans a scalar gate and runner for every sharded non-CI-SDK host', () => {
  assert.deepEqual(SHARDED_OTHER_PLATFORMS, ['darwin-arm64', 'darwin-x64', 'windows-x64']);
  const all = planPrepare({});
  assert.equal(all.windows_x64_runner, 'ubuntu-24.04');
  assert.equal(all.darwin_arm64_runner, 'ubuntu-24.04');
  assert.equal(all.darwin_x64_runner, 'ubuntu-24.04');
  const only = planPrepare({ platforms: 'windows-x64' });
  assert.deepEqual([only.build_windows_x64, only.build_darwin_arm64, only.build_darwin_x64], [true, false, false]);
  const { jobs } = yaml('.github/workflows/prepare.yml');
  for (const platform of SHARDED_OTHER_PLATFORMS) {
    const id = platform.replaceAll('-', '_');
    assert.equal(jobs.plan.outputs[`build_${id}`], `\${{ steps.plan.outputs.build_${id} }}`);
    assert.equal(jobs.plan.outputs[`${id}_runner`], `\${{ steps.plan.outputs.${id}_runner }}`);
    const base = jobs[`native-base-${platform}`];
    assert.equal(base.env.PLATFORM, platform);
    assert.equal(base['runs-on'], `\${{ needs.plan.outputs.${id}_runner }}`);
    if (platform.startsWith('darwin-')) {
      assert.ok(base.if.includes(`needs.plan.outputs.build_${id} == 'true'`));
      assert.ok(base.if.includes('always() && !cancelled()'));
    } else assert.equal(base.if, `\${{ !cancelled() && needs.plan.result == 'success' && needs.native-runtime-${platform}.result == 'success' && needs.plan.outputs.build_${id} == 'true' }}`);
    assert.deepEqual(base.steps, jobs['native-base-linux-x64'].steps);
  }
});

test('Windows ninja paths: backslash targets and CRLF listings shard like forward-slash ones', () => {
  const win = NINJA.replaceAll('lib/', 'lib\\').replaceAll('\n', '\r\n');
  const targets = parseNinjaLibraryTargets(win);
  assert.deepEqual(targets.map((t) => t.replaceAll('\\', '/')), parseNinjaLibraryTargets(NINJA));
  assert.ok(targets.every((t) => t.startsWith('lib\\')), 'targets keep the spelling ninja printed');
  assert.equal(llvmLibraryWeight('lib\\libLLVMX86CodeGen.a'), 1);
  const flat = partitionLlvmTargets(targets, 4).flat();
  assert.equal(flat.length, targets.length);
  assert.equal(externalProjectConfigureStamp(
    'third_party\\cjnative-prefix\\src\\cjnative-stamp\\cjnative-configure: CUSTOM_COMMAND\r\n', 'cjnative'),
  'third_party\\cjnative-prefix\\src\\cjnative-stamp\\cjnative-configure');
});

test('shard sccache hand-off: only new objects are collected and seeding merges without tar', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'llvm-shard-cache-'));
  try {
    const cache = path.join(root, 'sccache-native');
    const write = (dir, rel, text) => {
      fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
      fs.writeFileSync(path.join(dir, rel), text);
    };
    write(cache, 'a/b/restored1', 'old');
    write(cache, 'c/d/restored2', 'old');
    const manifest = path.join(root, 'state', 'llvm-shard.manifest');
    assert.equal(snapshotCache(cache, manifest), 2);
    assert.deepEqual(fs.readFileSync(manifest, 'utf8').split('\n').filter(Boolean), ['a/b/restored1', 'c/d/restored2']);
    write(cache, 'a/b/new1', 'n1');
    write(cache, 'e/f/new2', 'n2');
    const out = path.join(root, 'llvm-shard-sccache');
    assert.deepEqual(collectNewCacheFiles(cache, manifest, out), { files: 2, bytes: 4 });
    assert.deepEqual(listCacheFiles(out), ['a/b/new1', 'e/f/new2']);
    // A Windows-written manifest (CRLF, backslashes) still identifies the restored files.
    fs.writeFileSync(manifest, 'a\\b\\restored1\r\nc\\d\\restored2\r\na\\b\\new1\r\n');
    assert.equal(manifestEntry('.\\x\\y\r'), 'x/y');
    assert.deepEqual(collectNewCacheFiles(cache, manifest, path.join(root, 'again')), { files: 1, bytes: 2 });
    // Fan-in: merge into a cache that already holds some entries; existing ones are kept.
    const target = path.join(root, 'assemble', 'sccache-native');
    write(target, 'a/b/new1', 'n1');
    assert.deepEqual(seedCache(out, target), { seeded: 1, skipped: 1 });
    assert.deepEqual(listCacheFiles(target), ['a/b/new1', 'e/f/new2']);
    // No shard artifact (all shards failed or skipped): seeding is a no-op that still creates the dir.
    assert.deepEqual(seedCache(path.join(root, 'missing'), path.join(root, 'fresh')), { seeded: 0, skipped: 0 });
    assert.ok(fs.statSync(path.join(root, 'fresh')).isDirectory());
    assert.deepEqual(listCacheFiles(path.join(root, 'missing')), []);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('the LLVM shard hand-off CLI runs end to end through build/ci.mjs', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'llvm-shard-cli-'));
  try {
    const cache = path.join(root, 'cache');
    fs.mkdirSync(path.join(cache, '0', '1'), { recursive: true });
    fs.writeFileSync(path.join(cache, '0', '1', 'old'), 'x');
    const ci = (...args) => {
      const result = spawnSync(process.execPath, [path.join(repo, 'build/ci.mjs'), ...args], { encoding: 'utf8' });
      assert.equal(result.status, 0, result.stderr + result.stdout);
      return result.stdout;
    };
    const manifest = path.join(root, 'm');
    assert.match(ci('llvm-shard-snapshot', '--dir', cache, '--manifest', manifest), /1 restored sccache files/);
    fs.writeFileSync(path.join(cache, '0', '1', 'new'), 'y');
    assert.match(ci('llvm-shard-collect', '--dir', cache, '--manifest', manifest, '--out', path.join(root, 'out')), /collected 1 new/);
    assert.match(ci('llvm-shard-seed', '--from', path.join(root, 'out'), '--dir', path.join(root, 'seeded')), /seeded 1 shard/);
    assert.deepEqual(listCacheFiles(path.join(root, 'seeded')), ['0/1/new']);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('prebuiltHostToolsDir validates cached tablegen tools and prepare.yml shares llvm-host-tools across cross builds', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'llvm-host-tools-'));
  try {
    assert.equal(prebuiltHostToolsDir('', true), null);
    assert.equal(prebuiltHostToolsDir(root, true), null);
    for (const tool of ['llvm-tblgen', 'clang-tblgen', 'llvm-config']) {
      fs.writeFileSync(path.join(root, tool), '#!/bin/sh\n', { mode: 0o644 });
    }
    assert.equal(prebuiltHostToolsDir(root, true), null, 'non-executable binaries are rejected');
    for (const tool of ['llvm-tblgen', 'clang-tblgen', 'llvm-config']) {
      fs.chmodSync(path.join(root, tool), 0o755);
    }
    assert.equal(prebuiltHostToolsDir(root, true), path.resolve(root), 'shards only require 3 host tools');
    assert.equal(prebuiltHostToolsDir(root, false), null, 'full cross builds also require lldb-tblgen');
    fs.writeFileSync(path.join(root, 'lldb-tblgen'), '#!/bin/sh\n', { mode: 0o755 });
    assert.equal(prebuiltHostToolsDir(root, false), path.resolve(root));
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
  const { jobs } = yaml('.github/workflows/prepare.yml');
  const ht = jobs['llvm-host-tools'];
  assert.equal(ht['continue-on-error'], true);
  assert.deepEqual(ht.needs, ['plan', 'llvm-probe-windows-x64', 'llvm-probe-darwin-arm64', 'llvm-probe-darwin-x64']);
  assert.ok(ht.steps.some((s) => s.run?.includes('build/build-llvm.mjs --host-tools-only')));
  for (const platform of ['windows-x64', 'darwin-arm64', 'darwin-x64']) {
    assert.ok(jobs[`llvm-shard-${platform}`].needs.includes('llvm-host-tools'), platform);
    assert.ok(jobs[`native-base-${platform}`].steps.some((s) => s.env?.CJCJ_HOST_TABLEGEN_DIR), platform);
  }
});
