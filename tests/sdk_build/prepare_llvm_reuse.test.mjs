import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {
  RUNTIME_LAYOUT_FILES,
  computeLlvmFingerprint,
  parseCliArgs,
  parseRuntimeLayoutSources,
  repo,
  resolvePriorPrepareRun,
  tryReuseLlvmNative,
  verifyNativeBaseRefs,
} from '../../build/common.mjs';

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-llvm-reuse-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function writeFile(file, content) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content);
}

const DEFAULT_LAYOUT_SCRIPT = `#!/usr/bin/env python3
SOURCES = (
    'CJThread/src/runtime/schedule/include/inner/cjthread.h',
    'Sync/Sync.cpp',
    'Common/BaseObject.h',
    'ObjectModel/MArray.inline.h',
    'ObjectModel/MClass.cpp',
    'ObjectModel/MFuncdesc.inline.h',
)
`;

function makeFakeInputs(dir) {
  const sources = path.join(dir, 'sources');
  for (const name of ['llvm', 'compiler', 'bounds', 'flatbuffers']) {
    fs.mkdirSync(path.join(sources, name), { recursive: true });
  }
  const runtimeDir = path.join(sources, 'runtime');
  for (const rel of RUNTIME_LAYOUT_FILES) {
    writeFile(
      path.join(runtimeDir, rel),
      rel.endsWith('generate-runtime-layout.py') ? DEFAULT_LAYOUT_SCRIPT : `fixture:${rel}\n`,
    );
  }
  writeFile(path.join(runtimeDir, 'runtime/src/UnwindStack/MachineFrame.cpp'), 'v1\n');

  const repoRoot = path.join(dir, 'repo');
  writeFile(path.join(repoRoot, 'build/build-llvm.mjs'), 'build-llvm-v1\n');
  writeFile(path.join(repoRoot, 'build/common.mjs'), 'common-v1\n');
  writeFile(path.join(repoRoot, 'build/setup.mjs'), 'setup-v1\n');
  writeFile(path.join(repoRoot, 'build/lib/files.mjs'), 'files-v1\n');
  writeFile(
    path.join(repoRoot, '.github/actions/native-windows-tools/action.yml'),
    'win-tools-v1\n',
  );
  writeFile(path.join(repoRoot, 'runtime_shim/build_shim.mjs'), 'shim-v1\n');
  writeFile(path.join(repoRoot, 'runtime_shim/third_party/mimalloc/src/static.c'), 'mi-v1\n');
  writeFile(path.join(repoRoot, 'runtime_shim/tests/foo.test.mjs'), 'test-v1\n');
  writeFile(path.join(repoRoot, 'runtime_shim/ignored.o'), 'obj-v1\n');

  const heads = {
    llvm: '1'.repeat(40),
    compiler: '2'.repeat(40),
    bounds: '3'.repeat(40),
    flatbuffers: '4'.repeat(40),
  };
  const pins = {
    repos: {
      runtime: { sha: 'a'.repeat(40) },
      stdx: { sha: 'b'.repeat(40) },
      tools: { sha: 'c'.repeat(40) },
    },
    toolchains: {
      node: '24.22.1',
      sccache: 'v0.21.0-cjcj.9',
      libxml2: { version: '2.14.0', sha256: '5'.repeat(64) },
      python: {
        'linux-x64': { version: '3.11.9', sha256: '6'.repeat(64) },
        'windows-x64-source': { version: '3.11.9', sha256: '7'.repeat(64) },
      },
      cmakeMacos: { version: '3.31.12', sha256: '8'.repeat(64) },
      windowsLlvmMingw: { directory: 'llvm-mingw', sha256: '9'.repeat(64) },
      staticLibs: { ncursesVersion: '6.6' },
    },
  };
  const gitHead = (d) => heads[path.basename(d)];
  return {
    sources,
    runtimeDir,
    repoRoot,
    heads,
    pins,
    gitHead,
    hostOs: 'linux/x64/ubuntu22',
    hostCompilerVersion: 'Ubuntu clang version 14.0.0-1ubuntu1.1',
  };
}

test('parseRuntimeLayoutSources parses dynamic SOURCES (ignoring Python # comments) and fails closed on invalid scripts', () => {
  assert.deepEqual(parseRuntimeLayoutSources(DEFAULT_LAYOUT_SCRIPT), [...RUNTIME_LAYOUT_FILES]);
  const withComment = DEFAULT_LAYOUT_SCRIPT.replace(
    "'Sync/Sync.cpp',",
    "'Sync/Sync.cpp', # don't change (experimental [v1]) without updating LLVM",
  );
  assert.deepEqual(parseRuntimeLayoutSources(withComment), [...RUNTIME_LAYOUT_FILES]);
  assert.throws(() => parseRuntimeLayoutSources('no sources here'), /failed to parse SOURCES/);
  assert.throws(() => parseRuntimeLayoutSources('SOURCES = ()'), /empty SOURCES/);
  assert.throws(
    () => parseRuntimeLayoutSources("SOURCES = ('../escape.h',)"),
    /invalid SOURCES entry/,
  );
});

test('parseCliArgs preserves empty string values so resolve-prior-prepare --run-id "" disables reuse cleanly', () => {
  const parsedSpace = parseCliArgs([
    'resolve-prior-prepare',
    '--platform',
    'linux-x64',
    '--run-id',
    '',
    '--current-run-id',
    '',
    '--repo',
    'cjcj-dev/cjcj',
  ]);
  assert.equal(parsedSpace['run-id'], '');
  assert.equal(parsedSpace['current-run-id'], '');
  assert.deepEqual(
    resolvePriorPrepareRun({
      platform: parsedSpace.platform,
      requestedRunId: parsedSpace['run-id'],
      currentRunId: parsedSpace['current-run-id'],
      repository: parsedSpace.repo,
    }),
    { runId: '', reason: 'disabled' },
  );

  const parsedInline = parseCliArgs([
    'resolve-prior-prepare',
    '--platform',
    'linux-x64',
    '--run-id=',
    '--current-run-id=',
    '--repo=cjcj-dev/cjcj',
  ]);
  assert.equal(parsedInline['run-id'], '');
  assert.equal(parsedInline['current-run-id'], '');
});

test('computeLlvmFingerprint ignores unrelated changes and invalidates on any LLVM, layout, host OS, compiler, or setup change', t => {
  const dir = fixture(t);
  const f = makeFakeInputs(dir);
  const compute = (overrides = {}) =>
    computeLlvmFingerprint({
      platform: 'linux-x64',
      sources: f.sources,
      repoRoot: f.repoRoot,
      pins: f.pins,
      disableMimalloc: false,
      gitHead: f.gitHead,
      hostOs: f.hostOs,
      hostCompilerVersion: f.hostCompilerVersion,
      ...overrides,
    });
  const base = compute();
  assert.match(base, /^[0-9a-f]{64}$/);

  // Unrelated changes (non-layout runtime, runtime_shim/tests, staticLibs, stdx/tools/sccache/node pins) must NOT invalidate.
  writeFile(path.join(f.runtimeDir, 'runtime/src/UnwindStack/MachineFrame.cpp'), 'v2-changed\n');
  writeFile(path.join(f.repoRoot, 'runtime_shim/ignored.o'), 'obj-v2\n');
  writeFile(path.join(f.repoRoot, 'runtime_shim/tests/foo.test.mjs'), 'test-v2\n');
  const pinsUnrelated = structuredClone(f.pins);
  pinsUnrelated.repos.runtime.sha = 'f'.repeat(40);
  pinsUnrelated.repos.stdx.sha = 'e'.repeat(40);
  pinsUnrelated.repos.tools.sha = 'd'.repeat(40);
  pinsUnrelated.toolchains.sccache = 'v0.21.0-cjcj.99';
  pinsUnrelated.toolchains.node = '24.99.0';
  pinsUnrelated.toolchains.staticLibs.ncursesVersion = '9.9';
  assert.equal(compute({ pins: pinsUnrelated }), base);

  // Every real LLVM / host / toolchain / setup input change MUST invalidate.
  assert.notEqual(compute({ platform: 'windows-x64' }), base);
  assert.notEqual(compute({ disableMimalloc: true }), base);
  assert.notEqual(compute({ hostOs: 'linux/x64/ubuntu24' }), base);
  assert.notEqual(compute({ hostCompilerVersion: 'Ubuntu clang version 18.1.3' }), base);
  assert.notEqual(
    compute({ gitHead: (d) => (path.basename(d) === 'llvm' ? '0'.repeat(40) : f.gitHead(d)) }),
    base,
  );

  // Changing build/setup.mjs or native-windows-tools/action.yml invalidates.
  writeFile(path.join(f.repoRoot, 'build/setup.mjs'), 'setup-v2\n');
  const setupChanged = compute();
  assert.notEqual(setupChanged, base);

  writeFile(
    path.join(f.repoRoot, '.github/actions/native-windows-tools/action.yml'),
    'win-tools-v2\n',
  );
  const winToolsChanged = compute();
  assert.notEqual(winToolsChanged, setupChanged);

  // Adding a 7th file to generate-runtime-layout.py SOURCES automatically hashes it!
  writeFile(path.join(f.runtimeDir, 'runtime/src/ExtraLayout.h'), 'extra-v1\n');
  writeFile(
    path.join(f.runtimeDir, 'runtime/tools/generate-runtime-layout.py'),
    DEFAULT_LAYOUT_SCRIPT.replace(')', "    'ExtraLayout.h',\n)"),
  );
  const seventhAdded = compute();
  assert.notEqual(seventhAdded, winToolsChanged);
  writeFile(path.join(f.runtimeDir, 'runtime/src/ExtraLayout.h'), 'extra-v2\n');
  assert.notEqual(compute(), seventhAdded);
});

test('tryReuseLlvmNative extracts selectively, handles EXDEV/EPERM fallback, and fails safe on mismatch/corrupt/symlink archives',
  { skip: process.platform !== 'linux' }, t => {
    const dir = fixture(t);
    const expectedFp = 'a'.repeat(64);
    const fpFile = path.join(dir, 'expected.sha256');
    writeFile(fpFile, expectedFp + '\n');

    // Missing archive -> clean miss.
    const miss0 = tryReuseLlvmNative({
      priorArchive: path.join(dir, 'nope.tar'),
      expectedFingerprintFile: fpFile,
      outNativeDir: path.join(dir, 'out0/native'),
      workDir: path.join(dir, 'work0'),
    });
    assert.equal(miss0.reused, false);
    assert.equal(miss0.reason, 'missing_archive');

    // Corrupt / truncated tar -> clean fallback (never throws!).
    const corrupt = path.join(dir, 'corrupt.tar');
    writeFile(corrupt, 'not-a-valid-tar-archive');
    const missCorrupt = tryReuseLlvmNative({
      priorArchive: corrupt,
      expectedFingerprintFile: fpFile,
      outNativeDir: path.join(dir, 'out-corrupt/native'),
      workDir: path.join(dir, 'work-corrupt'),
    });
    assert.equal(missCorrupt.reused, false);
    assert.equal(missCorrupt.reason, 'corrupt_archive');

    // Archive without llvm-inputs.sha256 -> missing_fingerprint.
    const stageNoFp = path.join(dir, 'stage-nofp');
    writeFile(path.join(stageNoFp, 'native/third_party/llvm/bin/llc'), 'old-llc');
    const archiveNoFp = path.join(dir, 'nofp.tar');
    assert.equal(spawnSync('tar', ['-cf', archiveNoFp, '-C', stageNoFp, '.']).status, 0);
    const missNoFp = tryReuseLlvmNative({
      priorArchive: archiveNoFp,
      expectedFingerprintFile: fpFile,
      outNativeDir: path.join(dir, 'out-nofp/native'),
      workDir: path.join(dir, 'work-nofp'),
    });
    assert.equal(missNoFp.reused, false);
    assert.equal(missNoFp.reason, 'missing_fingerprint');

    // Archive with symlinked llvm-inputs.sha256 -> rejected.
    const stageSym = path.join(dir, 'stage-sym');
    writeFile(path.join(stageSym, 'real-fp'), expectedFp + '\n');
    fs.symlinkSync('real-fp', path.join(stageSym, 'llvm-inputs.sha256'));
    writeFile(path.join(stageSym, 'native/third_party/llvm/bin/llc'), 'sym-llc');
    const archiveSym = path.join(dir, 'sym.tar');
    assert.equal(spawnSync('tar', ['-cf', archiveSym, '-C', stageSym, '.']).status, 0);
    const missSym = tryReuseLlvmNative({
      priorArchive: archiveSym,
      expectedFingerprintFile: fpFile,
      outNativeDir: path.join(dir, 'out-sym/native'),
      workDir: path.join(dir, 'work-sym'),
    });
    assert.equal(missSym.reused, false);
    assert.equal(missSym.reason, 'missing_fingerprint');

    // Build a full realistic prior native-base.tar including host/ and runtime/ alongside native/.
    const stage = path.join(dir, 'prior-stage');
    writeFile(path.join(stage, 'llvm-inputs.sha256'), expectedFp + '\n');
    writeFile(path.join(stage, 'host/bin/cjc'), 'old-host-cjc');
    writeFile(path.join(stage, 'runtime/lib/libcangjie-runtime.so'), 'old-runtime');
    writeFile(path.join(stage, 'native/third_party/llvm/bin/llc'), 'fake-llc');
    const archive = path.join(dir, 'native-base.tar');
    assert.equal(spawnSync('tar', ['-cf', archive, '-C', stage, '.']).status, 0);

    // Exact match -> reuse hit; host/ and runtime/ are NEVER copied into outNativeDir!
    const outOk = path.join(dir, 'out-ok/native');
    const hit = tryReuseLlvmNative({
      priorArchive: archive,
      expectedFingerprintFile: fpFile,
      outNativeDir: outOk,
      workDir: path.join(dir, 'work-ok'),
    });
    assert.equal(hit.reused, true);
    assert.equal(fs.readFileSync(path.join(outOk, 'third_party/llvm/bin/llc'), 'utf8'), 'fake-llc');
    assert.equal(fs.existsSync(path.join(dir, 'work-ok')), false);

    // Simulated Windows EPERM / cross-device EXDEV / EINVAL / ENOTSUP on renameSync -> falls back cleanly to copyTree!
    for (const code of ['EXDEV', 'EPERM', 'EACCES', 'EBUSY', 'EINVAL', 'ENOTSUP']) {
      const outFallback = path.join(dir, `out-${code}/native`);
      const res = tryReuseLlvmNative({
        priorArchive: archive,
        expectedFingerprintFile: fpFile,
        outNativeDir: outFallback,
        workDir: path.join(dir, `work-${code}`),
        renameFn: () => {
          const err = new Error('simulated ' + code);
          err.code = code;
          throw err;
        },
      });
      assert.equal(res.reused, true, code);
      assert.equal(fs.readFileSync(path.join(outFallback, 'third_party/llvm/bin/llc'), 'utf8'), 'fake-llc');
    }

    // File-only archive without an explicit native/ directory entry still succeeds cleanly.
    const fileOnlyArchive = path.join(dir, 'file-only.tar');
    assert.equal(
      spawnSync('tar', [
        '-cf',
        fileOnlyArchive,
        '-C',
        stage,
        'llvm-inputs.sha256',
        'native/third_party/llvm/bin/llc',
      ]).status,
      0,
    );
    const outFileOnly = path.join(dir, 'out-file-only/native');
    const hitFileOnly = tryReuseLlvmNative({
      priorArchive: fileOnlyArchive,
      expectedFingerprintFile: fpFile,
      outNativeDir: outFileOnly,
      workDir: path.join(dir, 'work-file-only'),
    });
    assert.equal(hitFileOnly.reused, true);
    assert.equal(fs.readFileSync(path.join(outFileOnly, 'third_party/llvm/bin/llc'), 'utf8'), 'fake-llc');

    // Mismatched fingerprint -> reuse miss and outNativeDir not created.
    const otherFpFile = path.join(dir, 'other.sha256');
    writeFile(otherFpFile, 'b'.repeat(64) + '\n');
    const outBad = path.join(dir, 'out-bad/native');
    const miss1 = tryReuseLlvmNative({
      priorArchive: archive,
      expectedFingerprintFile: otherFpFile,
      outNativeDir: outBad,
      workDir: path.join(dir, 'work-bad'),
    });
    assert.equal(miss1.reused, false);
    assert.equal(miss1.reason, 'fingerprint_mismatch');
    assert.equal(fs.existsSync(outBad), false);
  });

test('resolvePriorPrepareRun handles none, auto (skipping expired and transient errors), and fail-closed explicit IDs', () => {
  assert.deepEqual(
    resolvePriorPrepareRun({ platform: 'linux-x64', requestedRunId: 'none', repository: 'o/r' }),
    { runId: '', reason: 'disabled' },
  );
  assert.deepEqual(
    resolvePriorPrepareRun({ platform: 'linux-x64', requestedRunId: '', repository: 'o/r' }),
    { runId: '', reason: 'disabled' },
  );

  // auto skips current run and expired artifacts, picking the first unexpired run.
  const autoHit = resolvePriorPrepareRun({
    platform: 'linux-x64',
    requestedRunId: 'auto',
    currentRunId: '100',
    repository: 'cjcj-dev/cjcj',
    gh: (args) => {
      if (args[0] === 'run') return JSON.stringify([{ databaseId: 100 }, { databaseId: 99 }, { databaseId: 98 }]);
      if (args[1].includes('/99/artifacts')) {
        return JSON.stringify({ artifacts: [{ name: 'native-base-linux-x64', expired: true }] });
      }
      if (args[1].includes('/98/artifacts')) {
        return JSON.stringify({ artifacts: [{ name: 'native-base-linux-x64', expired: false }] });
      }
      throw Error('unexpected gh call: ' + args.join(' '));
    },
  });
  assert.deepEqual(autoHit, { runId: '98', reason: 'auto_selected' });

  // auto falls back cleanly with a warning on transient gh API errors.
  const autoErr = resolvePriorPrepareRun({
    platform: 'linux-x64',
    requestedRunId: 'auto',
    repository: 'cjcj-dev/cjcj',
    gh: () => {
      throw Error('HTTP 502 Bad Gateway');
    },
  });
  assert.equal(autoErr.runId, '');
  assert.equal(autoErr.reason, 'auto_lookup_failed');
  assert.match(autoErr.warning, /502/);

  // Explicit numeric run ID fails closed on non-numeric, wrong workflow, or expired artifact.
  assert.throws(
    () => resolvePriorPrepareRun({ platform: 'linux-x64', requestedRunId: 'bad-id', repository: 'o/r' }),
    /must be 'auto', 'none', or a numeric run ID/,
  );
  assert.throws(
    () =>
      resolvePriorPrepareRun({
        platform: 'linux-x64',
        requestedRunId: '42',
        repository: 'o/r',
        gh: () => JSON.stringify({ path: '.github/workflows/ci.yml', conclusion: 'success' }),
      }),
    /must be a successful \.github\/workflows\/prepare\.yml run/,
  );
  assert.throws(
    () =>
      resolvePriorPrepareRun({
        platform: 'linux-x64',
        requestedRunId: '42',
        repository: 'o/r',
        gh: (args) =>
          args[1].includes('/artifacts')
            ? JSON.stringify({ artifacts: [{ name: 'native-base-linux-x64', expired: true }] })
            : JSON.stringify({ path: '.github/workflows/prepare.yml', conclusion: 'success' }),
      }),
    /no unexpired native-base-linux-x64 artifact/,
  );
  assert.deepEqual(
    resolvePriorPrepareRun({
      platform: 'linux-x64',
      requestedRunId: '42',
      repository: 'o/r',
      gh: (args) =>
        args[1].includes('/artifacts')
          ? JSON.stringify({ artifacts: [{ name: 'native-base-linux-x64', expired: false }] })
          : JSON.stringify({ path: '.github/workflows/prepare.yml', conclusion: 'success' }),
    }),
    { runId: '42', reason: 'explicit' },
  );
});

test('prepare.yml wires LLVM reuse after deps and release.yml guards every base-consuming job',
  { skip: process.platform !== 'linux' }, () => {
    const parse = (file) => {
      const res = spawnSync('/usr/bin/python3', [
        '-c', 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))',
      ], { input: fs.readFileSync(path.join(repo, file)), encoding: 'utf8' });
      assert.equal(res.status, 0, res.stderr);
      return JSON.parse(res.stdout);
    };
    const prepare = parse('.github/workflows/prepare.yml');
    assert.equal(prepare.on.workflow_dispatch.inputs.reuse_llvm_run_id.default, 'auto');
    const steps = prepare.jobs['native-base'].steps;
    const depsIdx = steps.findIndex(s => s.name === 'Install build dependencies');
    const priorIdx = steps.findIndex(s => s.id === 'prior_prepare');
    const reuseIdx = steps.findIndex(s => s.id === 'llvm_reuse');
    const buildLlvm = steps.find(s => s.name === 'Build LLVM, CJDB and the compiler shim');
    assert.ok(depsIdx >= 0 && depsIdx < priorIdx && priorIdx < reuseIdx);
    assert.match(steps[priorIdx].run, /setup\.mjs llvm-fingerprint/);
    assert.match(steps[priorIdx].run, /setup\.mjs resolve-prior-prepare/);
    assert.match(steps[reuseIdx].run, /setup\.mjs reuse-llvm/);
    assert.equal(buildLlvm.if, "steps.llvm_reuse.outputs.reused != 'true'");

    const release = parse('.github/workflows/release.yml');
    for (const jobName of ['stage2', 'host-sdk-core', 'host-sdk-extras', 'host-sdk-darwin-x64', 'cross-std']) {
      const baseStep = release.jobs[jobName].steps.find(s => s.id === 'base');
      assert.ok(baseStep, `missing base step in ${jobName}`);
      assert.match(baseStep.run, /setup\.mjs verify-native-base --base/);
    }
    const extrasBase = release.jobs['host-sdk-extras'].steps.find(s => s.id === 'base');
    assert.match(extrasBase.run, /verify-native-base --base \.\.\/host-sdk\/\.host/);
    const pkgUnpack = release.jobs.package.steps.find(s => s.name === 'Unpack host and required target libraries');
    assert.match(pkgUnpack.run, /verify-native-base --base \.\.\/host\/\.host/);
  });

test('verifyNativeBaseRefs accepts matching refs and fails closed on stale llvm/runtime refs', t => {
  const dir = fixture(t);
  const pins = {
    repos: {
      llvm: { sha: '1'.repeat(40) },
      runtime: { sha: '2'.repeat(40) },
    },
  };
  const baseDir = path.join(dir, 'base');
  writeFile(path.join(baseDir, 'llvm.ref'), '1'.repeat(40) + '\n');
  writeFile(path.join(baseDir, 'runtime.ref'), '2'.repeat(40) + '\n');
  assert.deepEqual(verifyNativeBaseRefs({ baseDir, pins }), {
    llvm: '1'.repeat(40),
    runtime: '2'.repeat(40),
  });

  writeFile(path.join(baseDir, 'runtime.ref'), '3'.repeat(40) + '\n');
  assert.throws(
    () => verifyNativeBaseRefs({ baseDir, pins }),
    /prepare_run_id runtime\.ref .* does not match build\/pins\.json/,
  );

  writeFile(path.join(baseDir, 'runtime.ref'), '2'.repeat(40) + '\n');
  writeFile(path.join(baseDir, 'llvm.ref'), '4'.repeat(40) + '\n');
  assert.throws(
    () => verifyNativeBaseRefs({ baseDir, pins }),
    /prepare_run_id llvm\.ref .* does not match build\/pins\.json/,
  );
});

test('verifyNativeBaseRefs rejects symlinked ref files', { skip: process.platform === 'win32' }, t => {
  const dir = fixture(t);
  const pins = {
    repos: {
      llvm: { sha: '1'.repeat(40) },
      runtime: { sha: '2'.repeat(40) },
    },
  };
  const baseDir = path.join(dir, 'base');
  const realRef = path.join(dir, 'outside.ref');
  writeFile(realRef, '1'.repeat(40) + '\n');
  writeFile(path.join(baseDir, 'runtime.ref'), '2'.repeat(40) + '\n');
  fs.symlinkSync(realRef, path.join(baseDir, 'llvm.ref'));
  assert.throws(
    () => verifyNativeBaseRefs({ baseDir, pins }),
    /missing or invalid llvm\.ref/,
  );
});
