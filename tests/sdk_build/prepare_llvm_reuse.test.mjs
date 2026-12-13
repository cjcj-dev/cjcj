import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { cjbindCacheRef } from '../../build/setup.mjs';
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

test('source-built Intel cjbind cache depends on both the source and host SDK pins', () => {
  const pins = JSON.parse(fs.readFileSync(path.join(repo, 'build/pins.json')));
  const intel = cjbindCacheRef('darwin-x64', pins);
  const arm = cjbindCacheRef('darwin-arm64', pins);
  assert.ok(intel.includes(pins.toolchains.cjbind['darwin-x64-source'].sha));
  assert.ok(intel.includes(pins.hostSdk.platforms['darwin-x64'].sha256));
  pins.hostSdk.platforms['darwin-x64'].sha256 = '0'.repeat(64);
  assert.notEqual(cjbindCacheRef('darwin-x64', pins), intel);
  assert.equal(cjbindCacheRef('darwin-arm64', pins), arm);
});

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
  for (const name of fs.readdirSync(path.join(repo, 'build/lib'))) {
    if (name.endsWith('.mjs')) writeFile(path.join(repoRoot, 'build/lib', name), name + '\n');
  }
  writeFile(
    path.join(repoRoot, '.github/actions/native-windows-tools/action.yml'),
    'win-tools-v1\n',
  );
  writeFile(path.join(repoRoot, '.github/actions/setup-runner/action.yml'), 'setup-runner-v1\n');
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
    hostOsRelease: 'ID=ubuntu\nVERSION_ID="22.04"\nNAME="Ubuntu"\n',
    hostGlibcVersion: 'ldd (Ubuntu GLIBC 2.35-0ubuntu3) 2.35',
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

test('LLVM reuse ignores compiler memory budgets', t => {
  const inputs = makeFakeInputs(fixture(t));
  const compute = () => computeLlvmFingerprint({ ...inputs, platform: 'linux-x64' });
  const before = compute();
  writeFile(path.join(inputs.repoRoot, 'build/lib/budget.mjs'), 'export const heap = 32;\n');
  assert.equal(compute(), before);
});

// common.mjs re-exports the entire SDK build API. Follow only the bindings
// selected by the entrypoints, then walk relative dependencies recursively.
function llvmBuildLibraries() {
  const read = rel => fs.readFileSync(path.join(repo, rel), 'utf8');
  const names = list => list.split(',').map(s => s.trim().split(/\s+as\s+/)[0]).filter(Boolean);
  const providers = new Map();
  const reExports = /export\s*{([^}]*)}\s*from\s*['"](.+?)['"]/g;
  for (const [, list, file] of read('build/common.mjs').matchAll(reExports)) {
    for (const name of names(list)) providers.set(name, path.posix.join('build', file));
  }
  const visited = new Set();
  function visit(rel) {
    if (visited.has(rel)) return;
    visited.add(rel);
    let source = read(rel);
    if (rel === 'build/lib/environment.mjs') {
      // Only the non-LLVM cjbind branch of setup uses cleanSdkEnvironment.
      source = source.replace(/export function cleanSdkEnvironment\b.*?^}/ms, '')
        .replace(/import\s*{\s*compilerHeap\s*}\s*from\s*['"]\.\/budget\.mjs['"];?/, '');
      assert.doesNotMatch(source, /\b(?:compilerHeap|cleanSdkEnvironment)\b/);
    }
    const edges = /\b(?:import|export)\s*(?:\(\s*|([^;'"]*?)\s*\bfrom\s*)?['"](\.[^'"]+)['"]/g;
    for (const [, bindings, specifier] of source.matchAll(edges)) {
      const dependency = path.posix.join(path.posix.dirname(rel), specifier);
      if (dependency !== 'build/common.mjs') {
        visit(dependency);
        continue;
      }
      assert.match(bindings, /^{[^}]*}$/);
      for (const name of names(bindings.slice(1, -1))) {
        assert.ok(providers.has(name), 'missing common.mjs provider for ' + name);
        if (name === 'cleanSdkEnvironment') {
          assert.equal(rel, 'build/setup.mjs');
          assert.equal(source.match(/\bcleanSdkEnvironment\b/g).length, 2, 'audit new SDK budget uses');
        }
        visit(providers.get(name));
      }
    }
  }
  visit('build/build-llvm.mjs');
  visit('build/setup.mjs');
  visit('build/lib/llvm-fingerprint.mjs');
  return new Set([...visited].filter(rel => rel.startsWith('build/lib/')));
}

test('LLVM fingerprint covers exactly the build libraries used through common.mjs and transitively', t => {
  const inputs = makeFakeInputs(fixture(t));
  const compute = () => computeLlvmFingerprint({ ...inputs, platform: 'linux-x64' });
  const before = compute();
  const libraries = llvmBuildLibraries();
  for (const name of fs.readdirSync(path.join(inputs.repoRoot, 'build/lib'))) {
    const rel = 'build/lib/' + name;
    const file = path.join(inputs.repoRoot, rel);
    fs.appendFileSync(file, '// change\n');
    assert.equal(compute() !== before, libraries.has(rel), rel);
    fs.writeFileSync(file, name + '\n');
    libraries.delete(rel);
  }
  assert.deepEqual([...libraries], []);
});

test('computeLlvmFingerprint ignores CJO schema edits and removal', t => {
  const inputs = makeFakeInputs(fixture(t));
  const compute = () => computeLlvmFingerprint({ ...inputs, platform: 'linux-x64' });
  const schema = path.join(inputs.repoRoot, 'schema/CjoFormat.fbs');
  writeFile(schema, 'table Cjo {}\n');
  const base = compute();
  writeFile(schema, 'table Cjo { version:int; }\n');
  assert.equal(compute(), base);
  fs.unlinkSync(schema);
  assert.equal(compute(), base);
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
      hostOsRelease: f.hostOsRelease,
      hostGlibcVersion: f.hostGlibcVersion,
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
  assert.notEqual(compute({ hostOsRelease: f.hostOsRelease.replace('ID=ubuntu', 'ID=debian') }), base);
  assert.notEqual(compute({ hostOsRelease: f.hostOsRelease.replace('22.04', '24.04') }), base);
  assert.notEqual(compute({ hostGlibcVersion: 'ldd (Ubuntu GLIBC 2.39-0ubuntu8) 2.39' }), base);
  assert.equal(compute({ hostOsRelease: f.hostOsRelease.replace('"Ubuntu"', '"Ubuntu LTS"') }), base);
  assert.equal(compute({ hostGlibcVersion: f.hostGlibcVersion + '\nCopyright notice' }), base);
  const newPython = structuredClone(f.pins);
  newPython.toolchains.python['linux-x64'].sha256 = 'a'.repeat(64);
  assert.notEqual(compute({ pins: newPython }), base);
  assert.notEqual(compute({ hostCompilerVersion: 'Ubuntu clang version 18.1.3' }), base);
  assert.notEqual(
    compute({ gitHead: (d) => (path.basename(d) === 'llvm' ? '0'.repeat(40) : f.gitHead(d)) }),
    base,
  );

  // Changing build/setup.mjs, native-windows-tools/action.yml or setup-runner/action.yml invalidates.
  writeFile(path.join(f.repoRoot, 'build/setup.mjs'), 'setup-v2\n');
  const setupChanged = compute();
  assert.notEqual(setupChanged, base);

  writeFile(
    path.join(f.repoRoot, '.github/actions/native-windows-tools/action.yml'),
    'win-tools-v2\n',
  );
  const winToolsChanged = compute();
  assert.notEqual(winToolsChanged, setupChanged);

  writeFile(path.join(f.repoRoot, '.github/actions/setup-runner/action.yml'), 'setup-runner-v2\n');
  const setupRunnerChanged = compute();
  assert.notEqual(setupRunnerChanged, winToolsChanged);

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
    assert.equal(prepare.on.workflow_dispatch.inputs.reuse_llvm.default, 'auto');
    // The plan job normalises reuse_llvm and the fingerprint step consumes the planned value.
    assert.equal(prepare.jobs.plan.outputs.reuse_llvm, '${{ steps.plan.outputs.reuse_llvm }}');
    const steps = prepare.jobs['native-base-linux-x64'].steps;
    const depsIdx = steps.findIndex(s => s.name === 'Install build dependencies');
    const priorIdx = steps.findIndex(s => s.id === 'prior_prepare');
    const reuseIdx = steps.findIndex(s => s.id === 'llvm_reuse');
    const buildLlvm = steps.find(s => s.name === 'Build LLVM, CJDB and the compiler shim');
    assert.ok(depsIdx >= 0 && depsIdx < priorIdx && priorIdx < reuseIdx);
    const keyIdx = steps.findIndex(s => s.id === 'keys');
    const cacheIdx = steps.findIndex(s => s.id === 'llvm_cache');
    assert.ok(depsIdx < keyIdx && keyIdx < cacheIdx && cacheIdx < priorIdx);
    assert.match(steps[keyIdx].run, /setup\.mjs llvm-fingerprint/);
    const verifyIdx = steps.findIndex(s => s.id === 'cached_llvm');
    assert.ok(cacheIdx < verifyIdx && verifyIdx < priorIdx);
    assert.equal(steps[verifyIdx].if, "steps.llvm_cache.outputs.cache-hit == 'true'");
    assert.match(steps[verifyIdx].run, /reuse-llvm .*--prior-archive llvm-native\.tar/);
    assert.equal(steps[priorIdx].if, "steps.cached_llvm.outputs.reused != 'true' && needs.plan.outputs.reuse_llvm != 'none'");
    assert.match(steps[priorIdx].run, /setup\.mjs resolve-prior-prepare/);
    assert.equal(steps[priorIdx].env.REUSE_LLVM_RUN_ID, '${{ needs.plan.outputs.reuse_llvm }}');
    assert.equal(steps[reuseIdx].if, "steps.prior_prepare.outputs.run_id != ''");
    assert.match(steps[reuseIdx].run, /reuse-llvm .*--prior-archive ..\/prior-native-base\/native-base\.tar/);
    assert.equal(buildLlvm.if, "steps.cached_llvm.outputs.reused != 'true' && steps.llvm_reuse.outputs.reused != 'true'");

    // Every base/SDK-consuming Release job verifies the refs it unpacks against build/pins.json.
    // unpack-sdk resolves refs at the SDK root (stage2) or under .host/ (host SDKs); see ci_modules.test.mjs.
    const release = parse('.github/workflows/release.yml');
    const verifiedBase = /node build\/ci\.mjs unpack-base --dir \.\.\/base --verify --github-output "\$GITHUB_OUTPUT"/;
    const expectations = {
      stage2: [verifiedBase],
      // mode=fast seeds host-sdk.tar from a prior Release whose refs are legitimately stale: --fast-seed
      // skips only that archive's ref checks; stage2/host-sdk-core inputs stay --verify required.
      'host-sdk-core': [verifiedBase, /unpack-sdk --archives stage2\.tar,host-sdk\.tar --dir \.\.\/stage2 --verify required --fast-seed "\$INCREMENTAL"$/m],
      'host-sdk-extras': [verifiedBase, /unpack-sdk --archives host-sdk-core\.tar --dir \.\.\/host-sdk --verify if-present/],
      'host-sdk-darwin-x64': [verifiedBase, /unpack-sdk --archives stage2\.tar,host-sdk-core\.tar,host-sdk\.tar --dir \.\.\/stage2 --verify required --match-base \.\.\/base --fast-seed "\$INCREMENTAL"$/m],
      'cross-std': [/unpack-sdk --archives stage2\.tar,host-sdk-core\.tar,host-sdk\.tar --dir \.\.\/stage2 --verify required --github-output/],
    };
    for (const [jobName, patterns] of Object.entries(expectations)) {
      const baseStep = release.jobs[jobName].steps.find(s => s.id === 'base');
      assert.ok(baseStep, `missing base step in ${jobName}`);
      const commands = release.jobs[jobName].steps.map(step => step.run).join('\n');
      for (const pattern of patterns) assert.match(commands, pattern, jobName);
    }
    const pkgUnpack = release.jobs.package.steps.find(s => s.name === 'Unpack host and required target libraries');
    assert.match(pkgUnpack.run, /unpack-sdk --archives host-sdk\.tar --dir \.\.\/host --verify if-present/);
    // No Release job may unpack a native base without verification or opt out of SDK verification.
    for (const [jobName, job] of Object.entries(release.jobs)) {
      for (const step of job.steps) {
        const run = step.run ?? '';
        if (/ci\.mjs unpack-base/.test(run)) assert.match(run, /unpack-base[^\n]*--verify\b/, jobName);
        assert.doesNotMatch(run, /--verify none|setup\.mjs unpack --archive (?:native-base|stage2|host-sdk)/, jobName);
        // Only the two jobs that consume the mode=fast seed may relax SDK ref checks, and only via INCREMENTAL.
        if (/--fast-seed/.test(run)) {
          assert.ok(['host-sdk-core', 'host-sdk-darwin-x64'].includes(jobName), `${jobName} must not pass --fast-seed`);
          assert.match(run, /--fast-seed "\$INCREMENTAL"/, jobName);
          assert.equal(job.env?.INCREMENTAL, '${{ needs.plan.outputs.incremental }}', jobName);
        }
      }
    }
    for (const jobName of ['host-sdk-extras', 'cross-std', 'package']) {
      assert.doesNotMatch(JSON.stringify(release.jobs[jobName]), /fast-seed/, jobName);
    }
    // darwin-x64 ships its native-base refs in .host like host-sdk-core, and builds tools under Rosetta.
    const darwin = release.jobs['host-sdk-darwin-x64'];
    const x64Setup = darwin.steps.filter(s => s.uses === './.github/actions/setup-runner').at(-1);
    assert.deepEqual(x64Setup.with, { architecture: 'x64', rosetta: 'true' });
    const pack = darwin.steps.find(s => /setup\.mjs pack --archive host-sdk\.tar/.test(s.run ?? ''));
    assert.match(pack.run, /mkdir -p \.\.\/host-sdk\/\.host\ncp \.\.\/base\/llvm\.ref \.\.\/base\/runtime\.ref \.\.\/host-sdk\/\.host\/\nnode build\/setup\.mjs pack --archive host-sdk\.tar/);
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

test('auto LLVM fallback checks the fingerprint marker before selecting a native archive', () => {
  const fingerprint = 'a'.repeat(64);
  const calls = [];
  const result = resolvePriorPrepareRun({
    platform: 'linux-x64', repository: 'o/r', requestedRunId: 'auto', fingerprint,
    gh(args) {
      if (args[0] === 'run') return JSON.stringify([{ databaseId: 10 }, { databaseId: 9 }]);
      calls.push(args[1]);
      const name = new URL('https://example.test/' + args[1]).searchParams.get('name');
      return JSON.stringify({ artifacts: args[1].includes('/10/') ? [] : [{ name, expired: false }] });
    },
  });
  assert.equal(result.runId, '9');
  assert.deepEqual(calls, [
    `repos/o/r/actions/runs/10/artifacts?name=llvm-fingerprint-linux-x64-${fingerprint}&per_page=100`,
    `repos/o/r/actions/runs/9/artifacts?name=llvm-fingerprint-linux-x64-${fingerprint}&per_page=100`,
    'repos/o/r/actions/runs/9/artifacts?name=native-base-linux-x64&per_page=100',
  ]);
});

test('LLVM cache archive round trips verified native files without runtime or official host', t => {
  const root = fixture(t);
  const base = path.join(root, 'base');
  const archive = path.join(root, 'llvm-native.tar');
  const fingerprint = path.join(base, 'llvm-inputs.sha256');
  writeFile(fingerprint, 'b'.repeat(64));
  writeFile(path.join(base, 'native/third_party/llvm/bin/opt'), 'llvm');
  writeFile(path.join(base, 'host/bin/cjc'), 'host');
  writeFile(path.join(base, 'runtime/runtime'), 'runtime');
  const result = spawnSync(process.execPath, ['build/setup.mjs', 'pack', '--llvm-native',
    '--archive', archive, '--dir', base], { cwd: repo, encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  assert.doesNotMatch(spawnSync('tar', ['-tf', archive], { encoding: 'utf8' }).stdout, /host|runtime/);
  const options = { priorArchive: archive, expectedFingerprintFile: fingerprint,
    outNativeDir: path.join(root, 'native'), workDir: path.join(root, 'scratch') };
  assert.equal(tryReuseLlvmNative(options).reused, true);
  assert.equal(fs.readFileSync(path.join(root, 'native/third_party/llvm/bin/opt'), 'utf8'), 'llvm');
  writeFile(fingerprint, 'a'.repeat(64));
  assert.equal(tryReuseLlvmNative(options).reason, 'fingerprint_mismatch');
});
