import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { javaInteropBuildEnvironment, prepareJavaInteropCjcShim } from '../../build/build-extras.mjs';
import { pcre2Objects } from '../../build/build-stdlib.mjs';
import { loadPins, repo } from '../../build/common.mjs';
import { listCacheFiles } from '../../build/ci/llvm-shard-cache.mjs';
import {
  extractArgs, packCache, parseBytes, pruneCache, tarCommand, unpackCache,
} from '../../build/ci/sccache-winpack.mjs';
import { configureWindowsCpythonSccache } from '../../build/lib/sdk-install.mjs';
import { installSccache, resolveSccacheSpec } from '../../build/install-sccache.mjs';

const actionPath = './.github/actions/sccache';
const succeeded = "${{ job.status == 'success' }}";
const extrasMiss = "steps.extras_cache.outputs.cache-hit != 'true'";
const crossMiss = "steps.cross_cache_restore.outputs.cache-hit != 'true'";
const releaseCore = "${{ inputs.platform == 'darwin-x64' && 'release-darwin-x64' || 'release-host-core' }}";
const action = '.github/actions/sccache/action.yml';
const nativeCachePlatform = "${{ (startsWith(env.PLATFORM, 'darwin-') || (env.PLATFORM == 'windows-x64' && runner.os == 'Linux')) && format('v5-linux-cross-{0}', env.PLATFORM) || env.PLATFORM }}";
const workflowJobs = {
  ci: {
    'build-and-smoke': ['ci-build', '${{ matrix.platform }}', 'needs.plan', 'prepare_run', null,
      "${{ job.status == 'success' && (github.ref == 'refs/heads/master' || github.event_name == 'workflow_dispatch') }}"],
    // Restores build-and-smoke's ci-build objects (restore-from), so it never saves.
    'package-tests-build': ['ci-package-tests', 'linux-x64', 'needs.plan', 'prepare_run', null, 'false',
      "steps.mode.outputs.shared_build == 'true'"],
    'package-tests': ['ci-package-tests', 'linux-x64', 'needs.plan', 'prepare_run', null,
      "${{ job.status == 'success' && matrix.shard == 'backend' && github.ref == 'refs/heads/master' }}"],
  },
  prepare: {
    'native-base-linux-x64': ['native'],
    'native-base-linux-aarch64': ['native'],
    'native-base-windows-x64': ['native'],
    'native-base-darwin-arm64': ['native'],
    'native-base-darwin-x64': ['native'],
    'llvm-host-tools': ['llvm-host-tools', 'linux-x64', 'refs', 'llvm', null, succeeded,
      "steps.host_tools_cache.outputs.cache-hit != 'true'"],
    'llvm-shard-linux-x64': ['native-shard${{ matrix.shard }}', nativeCachePlatform, 'refs', 'llvm', null, 'false'],
    'llvm-shard-linux-aarch64': ['native-shard${{ matrix.shard }}', nativeCachePlatform, 'refs', 'llvm', null, 'false'],
    'llvm-shard-windows-x64': ['native-shard${{ matrix.shard }}', nativeCachePlatform, 'refs', 'llvm', null, 'false'],
    'llvm-shard-darwin-arm64': ['native-shard${{ matrix.shard }}', nativeCachePlatform, 'refs', 'llvm', null, 'false'],
    'llvm-shard-darwin-x64': ['native-shard${{ matrix.shard }}', nativeCachePlatform, 'refs', 'llvm', null, 'false'],
    'bootstrap-x64': ['prepare-bootstrap', '${{ env.PLATFORM }}', 'pins', 'sccache'],
    'bootstrap-arm64': ['prepare-bootstrap', '${{ env.PLATFORM }}', 'pins', 'sccache'],
    'stdlib-shard-x64': ['prepare-stdlib-shard-${{ matrix.shard }}', '${{ env.PLATFORM }}', 'pins', 'sccache'],
    'stdlib-shard-arm64': ['prepare-stdlib-shard-${{ matrix.shard }}', '${{ env.PLATFORM }}', 'pins', 'sccache'],
    'ci-sdk-x64': ['prepare-ci-sdk', '${{ env.PLATFORM }}', 'pins', 'sccache'],
    'ci-sdk-arm64': ['prepare-ci-sdk', '${{ env.PLATFORM }}', 'pins', 'sccache'],
  },
  release: {
    'stage2-linux': ['release-stage2', '${{ matrix.platform }}', 'pins', 'sccache', null,
      "${{ job.status == 'success' && steps.stage2_cache.outputs.cache-hit != 'true' }}"],
    'host-sdk-extras-stdx-linux-x64': ['release-host-extras-stdx', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'host-sdk-extras-tools-linux-x64': ['release-host-extras-tools', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'host-sdk-extras-stdx-linux-aarch64': ['release-host-extras-stdx', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'host-sdk-extras-tools-linux-aarch64': ['release-host-extras-tools', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'host-sdk-extras-stdx-windows-x64': ['release-host-extras-stdx', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'host-sdk-extras-tools-windows-x64': ['release-host-extras-tools', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'host-sdk-extras-stdx-darwin': ['release-host-extras-stdx', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'host-sdk-extras-tools-darwin': ['release-host-extras-tools', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'host-sdk-extras-stdx-darwin-x64': ['release-host-extras-stdx', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'host-sdk-extras-tools-darwin-x64': ['release-host-extras-tools', '${{ env.PLATFORM }}', 'base', 'refs', 'extras', undefined, extrasMiss],
    'cjpm-host': ['release-cjpm-host', 'linux-x64', 'pins', 'sccache'],
    'cjpm-host-from-core': ['release-cjpm-host', 'linux-x64', 'pins', 'sccache'],
    'cross-std-linux': ['release-cross-std', '${{ matrix.host }}-${{ matrix.targets[0] }}', 'base', 'refs', 'cross', undefined, crossMiss],
    'cross-std-darwin': ['release-cross-std', '${{ matrix.host }}-${{ matrix.targets[0] }}', 'base', 'refs', 'cross', undefined, crossMiss],
    'cross-std-linux-from-core': ['release-cross-std', '${{ matrix.host }}-${{ matrix.targets[0] }}', 'base', 'refs', 'cross', undefined, crossMiss],
    'cross-std-darwin-from-core': ['release-cross-std', '${{ matrix.host }}-${{ matrix.targets[0] }}', 'base', 'refs', 'cross', undefined, crossMiss],
  },
  'release-host-sdk': {
    'stdlib-shard': [releaseCore, '${{ inputs.platform }}', 'pins', 'sccache', null, 'false'],
    'host-sdk-core': [releaseCore, '${{ inputs.platform }}', 'pins', 'sccache'],
  },
};

function yaml(file) {
  const result = spawnSync('/usr/bin/python3', [
    '-c', 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))',
  ], { input: fs.readFileSync(path.join(repo, file)), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

// A pin producer is either a step that writes `<output>=` itself or a build/ci.mjs
// subcommand that emits it to $GITHUB_OUTPUT (unit-tested in ci_modules.test.mjs).
const ciOutputProducers = {
  refs: /\bnode build\/ci\.mjs unpack-(?:base|sdk)\b[^\n]*--github-output "\$GITHUB_OUTPUT"/,
  run: /\bnode build\/ci\.mjs resolve-prepare\b[^\n]*--github-output "\$GITHUB_OUTPUT"/,
};
const producesOutput = (step, output) =>
  Boolean(step.run?.includes(`"${output}=`) || ciOutputProducers[output]?.test(step.run ?? ''));
const setupRunner = './.github/actions/setup-runner';

const compilerBuild = /\bbuild\/build-(?:compiler|stdlib|extras|runtime|llvm)\.mjs\b/;
for (const [workflow, expected] of Object.entries(workflowJobs)) {
  test(`${workflow} wraps every native SDK build in a scoped sccache session`,
    { skip: process.platform !== 'linux' }, () => {
      const { jobs } = yaml(`.github/workflows/${workflow}.yml`);
      const { inputs, runs } = yaml(action);
      const actualJobs = Object.keys(jobs).filter(job =>
        jobs[job].steps?.some(step => compilerBuild.test(step.run ?? '')));
      assert.deepEqual(actualJobs, Object.keys(expected));
      assert.equal(inputs.mode.default, 'start');
      assert.equal(inputs['require-requests'].default, 'true');
      // The zero-compile guard and save=<bool> output live in build/ci.mjs
      // (behaviour exercised below and in ci_modules.test.mjs).
      assert.match(runs.steps.find(step => step.id === 'stats').run,
        /node build\/ci\.mjs sccache-report --stats "\$stats"[^\n]*\\\n[^\n]*--github-output "\$GITHUB_OUTPUT" --require-requests "\$REQUIRE_REQUESTS"/);
      assert.match(runs.steps.find(step => step.id === 'restore').with.key,
        /inputs\.component.*inputs\.platform.*inputs\.pin.*github\.run_id.*github\.run_attempt/);

      for (const [job, [component, platform, pinStep, pinOutput, pinHashComponent, expectedSave = succeeded, expectedStartIf = undefined]] of Object.entries(expected)) {
        const { steps } = jobs[job];
        const sessions = steps.filter(step => step.uses === actionPath);
        if (component === 'native') {
          const name = 'llvm';
          assert.equal(sessions.length, 2);
          assert.equal(sessions[0].with.pin, `\${{ steps.refs.outputs.${name} }}`);
          assert.equal(sessions[0].with['cache-size'], '2G');
          for (const [expectedComponent, start, end] of [[component, ...sessions]]) {
            const build = steps.findIndex(step => step.run?.includes('build/build-' + name + '.mjs'));
            assert.ok(steps.indexOf(start) < build && build < steps.indexOf(end));
            assert.equal(start.id, name + '_session');
            assert.equal(start.if, `steps.native_base_cache.outputs.cache-hit != 'true' && steps.${name}_cache.outputs.cache-hit != 'true'`);
            assert.equal(steps[build].if, start.if);
            assert.equal(end.if, `always() && steps.${start.id}.outcome == 'success'`);
            assert.equal(start.with.component, expectedComponent);
            assert.equal(start.with.platform, nativeCachePlatform);
            assert.equal(start.with['sccache-version'], '${{ steps.pins.outputs.sccache }}');
            assert.deepEqual(end.with, {
              mode: 'report', component: start.with.component, platform: nativeCachePlatform,
              'require-requests': succeeded, save: succeeded,
            });
          }
          continue;
        }
        assert.equal(sessions.length, 2, job);
        const [start, report] = sessions;
        const first = steps.indexOf(start);
        const last = steps.indexOf(report);
        assert.equal(start.if, expectedStartIf, job);
        assert.equal(start.with.mode ?? inputs.mode.default, 'start', job);
        assert.equal(start.with.component, component, job);
        assert.equal(start.with.platform, platform, job);
        const pinSource = pinStep.startsWith('needs.') ? `${pinStep}.outputs.${pinOutput}` : `steps.${pinStep}.outputs.${pinOutput}`;
        if (pinStep === 'pins') {
          assert.equal(start.with.pin, '${{ steps.pins.outputs.sccache }}');
        } else if (pinHashComponent) {
          assert.equal(start.with.pin,
            `${'${{'} format('{0}.{1}', ${pinSource}, steps.pin_hash.outputs.${pinHashComponent}) }}`,
            job);
        } else {
          assert.equal(start.with.pin, `${'${{'} ${pinSource} }}`, job);
        }
        if (pinStep.startsWith('needs.')) {
          // Job-level pin: the upstream plan job resolves it once for every consumer.
          const upstream = pinStep.slice('needs.'.length);
          assert.ok([jobs[job].needs].flat().includes(upstream), job);
          const [, stepId, output] = jobs[upstream].outputs[pinOutput].match(/^\$\{\{ steps\.([\w-]+)\.outputs\.(\w+) \}\}$/);
          assert.ok(jobs[upstream].steps.some(step => step.id === stepId && producesOutput(step, output)), job);
        } else if (pinStep !== 'pins') {
          assert.ok(steps.slice(0, first).some(step => step.id === pinStep && producesOutput(step, pinOutput)), job);
        }
        assert.equal(start.with['sccache-version'], '${{ steps.pins.outputs.sccache }}', job);
        assert.ok(steps.slice(0, first).some(step => step.id === 'pins' && step.uses === setupRunner), job);
        assert.deepEqual(report.with, {
          mode: 'report', component, platform, save: expectedSave,
          'require-requests': job.startsWith('cross-std-')
            ? "${{ steps.cross_cache_restore.outputs.cache-hit != 'true' && job.status == 'success' }}"
            : job === 'stdlib-shard' ? 'false' : job === 'package-tests'
            // A shard on the shared cold path only runs tests; package-tests-build compiled it.
            ? "${{ job.status == 'success' && needs.package-tests-build.outputs.shared_build != 'true' }}"
            : {
              'prepare-bootstrap': "${{ job.status == 'success' && steps.sources.outcome == 'success' }}",
              'prepare-stdlib-shard-${{ matrix.shard }}': 'false',
              // A warm extras cache hit compiles nothing.
              'release-host-extras': "${{ job.status == 'success' && steps.extras_cache.outputs.cache-hit != 'true' }}",
              'release-host-extras-stdx': "${{ job.status == 'success' && steps.extras_cache.outputs.cache-hit != 'true' }}",
              'release-host-extras-tools': "${{ job.status == 'success' && steps.extras_cache.outputs.cache-hit != 'true' }}",
            }[component] ?? (workflow === 'release' && job.startsWith('stage2-')
              ? "${{ job.status == 'success' && steps.stage2_cache.outputs.cache-hit != 'true' }}"
              : succeeded),
        }, job);
        assert.equal(report.if, (workflow === 'release-host-sdk' || expectedStartIf)
          ? "always() && steps.sccache.outcome == 'success'" : 'always()', job);
        for (const [i, step] of steps.entries()) {
          if (compilerBuild.test(step.run ?? '')) assert.ok(first < i && i < last, step.name);
        }
      }
    });
}

test('setup-runner exports the pinned sccache release consumed by every sccache session',
  { skip: process.platform !== 'linux' }, () => {
    const runner = yaml('.github/actions/setup-runner/action.yml');
    assert.equal(runner.outputs.sccache.value, '${{ steps.pins.outputs.sccache }}');
    assert.equal(runner.outputs.node.value, '${{ steps.pins.outputs.node }}');
    const pinsStep = runner.runs.steps.find(step => step.id === 'pins');
    assert.equal(pinsStep.run, 'node build/ci.mjs pins --github-output "$GITHUB_OUTPUT"');
    const out = spawnSync(process.execPath, [path.join(repo, 'build/ci.mjs'), 'pins'], { encoding: 'utf8' });
    assert.equal(out.status, 0, out.stderr);
    assert.match(out.stdout, new RegExp(`^sccache=${loadPins().toolchains.sccache.replaceAll('.', '\\.')}$`, 'm'));
  });

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-sccache-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

test('sccache report requires a cacheable compile when enabled',
  { skip: process.platform !== 'linux' }, t => {
    const dir = fixture(t);
    const cache = path.join(dir, 'sccache');
    fs.writeFileSync(cache, `#!/bin/sh
if [ "$*" = '--show-stats --stats-format=json' ]; then
  printf '%s\\n' "$FIXTURE_STATS"
fi
`, { mode: 0o755 });
    const statsScript = yaml(action).runs.steps.find(step => step.id === 'stats').run;
    for (const [required, requests, hits, misses, exit, save] of [
      ['true', 0, 0, 0, 1, ''],
      ['true', 2, 0, 0, 1, ''],
      ['true', 2, 2, 0, 0, 'save=false\n'],
      ['true', 2, 1, 1, 0, 'save=true\n'],
      ['false', 0, 0, 0, 0, 'save=false\n'],
    ]) {
      const output = path.join(dir, 'output');
      fs.writeFileSync(output, '');
      const result = spawnSync('bash', ['-c', statsScript], {
        encoding: 'utf8',
        env: {
          ...process.env,
          RUNNER_TEMP: dir,
          GITHUB_STEP_SUMMARY: path.join(dir, 'summary'),
          GITHUB_OUTPUT: output,
          COMPONENT: 'fixture',
          REQUIRE_REQUESTS: required,
          SCCACHE_PATH: cache,
          FIXTURE_STATS: JSON.stringify({ stats: {
            compile_requests: requests,
            cache_hits: { counts: { C: hits } },
            cache_misses: { counts: { C: misses } },
          } }),
        },
      });
      assert.equal(result.status, exit, result.stderr);
      if (exit) assert.match(result.stderr, /no cacheable compile requests/);
      assert.equal(fs.readFileSync(output, 'utf8'), save);
    }
  });

test('WASI pcre2 passes compile-only arguments and the cache environment to its launcher', t => {
  const dir = fixture(t);
  const src = path.join(dir, 'src');
  fs.mkdirSync(src);
  for (const name of ['config.h.generic', 'pcre2.h.generic', 'pcre2_chartables.c.dist', 'pcre2_compile.c'])
    fs.writeFileSync(path.join(src, name), 'fixture');
  const clang = '/sdk/bin/clang';
  for (const launcher of ['/cache bin/sccache', undefined]) {
    const env = launcher ? { CMAKE_C_COMPILER_LAUNCHER: launcher, SCCACHE_DIR: '/cache' } : {};
    const calls = [];
    const result = pcre2Objects({
      pcre2Source: dir, clang, sysroot: '/sysroot', work: path.join(dir, 'build'), env,
      run: (cmd, args, opts) => { calls.push({ cmd, args, opts }); return { ok: true }; },
    });
    assert.equal(result.ok, true);
    assert.equal(calls.length, 2);
    for (const { cmd, args, opts } of calls) {
      assert.equal(cmd, launcher ?? clang);
      assert.deepEqual(args.slice(0, launcher ? 2 : 1),
        launcher ? [clang, '--target=wasm32-wasi'] : ['--target=wasm32-wasi']);
      assert.ok(args.includes('-c'));
      assert.equal(opts.env, env);
    }
  }
});

test('parallel Java interop gets one compiler slot and the same per-job heap as stdx', () => {
  const env = { CANGJIE_BUILD_JOBS: '8', cjHeapSize: '12288MB' };
  const budget = { jobs: '3', cjHeapSize: '4096MB' };
  const java = javaInteropBuildEnvironment(env, '/sdk', '/work', 'LD_LIBRARY_PATH', budget);
  assert.equal(java.CANGJIE_BUILD_JOBS, '1');
  assert.equal(java.cjHeapSize, budget.cjHeapSize);
  const serial = javaInteropBuildEnvironment(env, '/sdk', '/work', 'LD_LIBRARY_PATH');
  assert.equal(serial.CANGJIE_BUILD_JOBS, '8');
  assert.equal(serial.cjHeapSize, env.cjHeapSize);
});

test('isolated Java interop builds inherit C/C++ and Cangjie launchers and sccache settings', () => {
  const base = { JAVA_HOME: '/jdk', CANGJIE_HOME: '/old-sdk' };
  const cache = {
    CMAKE_C_COMPILER_LAUNCHER: '/cache bin/sccache',
    CMAKE_CXX_COMPILER_LAUNCHER: '/cache bin/sccache',
    CANGJIE_COMPILER_LAUNCHER: '/cache bin/sccache',
    CMAKE_CANGJIE_COMPILER_LAUNCHER: '/cache bin/sccache',
    CJPM_CJC_WRAPPER: '/cache bin/sccache',
    SCCACHE_DIR: '/cache',
  };
  const plain = javaInteropBuildEnvironment(base, '/sdk', '/work', 'LD_LIBRARY_PATH');
  for (const key of Object.keys(cache)) assert.ok(!(key in plain), key);
  assert.deepEqual(
    javaInteropBuildEnvironment({ ...base, ...cache }, '/sdk', '/work', 'LD_LIBRARY_PATH'),
    { ...plain, ...cache },
  );
});

test('prepareJavaInteropCjcShim forces --apc=1 ahead of SDK bin on PATH',
  { skip: process.platform !== 'linux' }, t => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'java-cjc-shim-'));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const sdk = path.join(dir, 'sdk');
    const work = path.join(dir, 'work');
    fs.mkdirSync(path.join(sdk, 'bin'), { recursive: true });
    fs.writeFileSync(path.join(sdk, 'bin', 'cjc'), '#!/bin/sh\nprintf "%s\\n" "$@"\n', { mode: 0o755 });
    const shimDir = prepareJavaInteropCjcShim(sdk, work);
    const jenv = javaInteropBuildEnvironment({ JAVA_HOME: '/jdk' }, sdk, work, 'LD_LIBRARY_PATH');
    assert.equal(jenv.PATH.split(':')[0], shimDir);
    const out = spawnSync(path.join(shimDir, 'cjc'), ['--output-type=staticlib', '-O2', 'jni.cj'], { encoding: 'utf8' });
    assert.equal(out.status, 0, out.stderr);
    assert.deepEqual(out.stdout.trim().split('\n'), ['--apc=1', '--output-type=staticlib', '-O2', 'jni.cj']);
  });

test('cjcj-dev/sccache pin and installer verify SHA256, reject pre-existing/tampered files, and export Cangjie launchers',
  { skip: process.platform !== 'linux' }, t => {
    const pins = loadPins();
    assert.equal(pins.toolchains.sccacheRepo, 'cjcj-dev/sccache');
    assert.match(pins.toolchains.sccache, /^v\d+\.\d+\.\d+-cjcj\.\d+$/);
    for (const [os, arch, key, triple] of [
      ['Linux', 'X64', 'linux-x64', 'x86_64-unknown-linux-musl'],
      ['Linux', 'ARM64', 'linux-aarch64', 'aarch64-unknown-linux-musl'],
      ['macOS', 'ARM64', 'darwin-arm64', 'aarch64-apple-darwin'],
      ['macOS', 'X64', 'darwin-x64', 'x86_64-apple-darwin'],
      ['Windows', 'X64', 'windows-x64', 'x86_64-pc-windows-msvc'],
    ]) {
      const spec = resolveSccacheSpec({ pins, version: pins.toolchains.sccache, runnerOs: os, runnerArch: arch });
      assert.equal(spec.platformKey, key);
      assert.equal(spec.triple, triple);
      assert.match(spec.expectedSha, /^[0-9a-f]{64}$/, key);
      assert.equal(spec.url, `https://github.com/cjcj-dev/sccache/releases/download/${pins.toolchains.sccache}/sccache-${pins.toolchains.sccache}-${triple}.tar.gz`);
    }
    assert.throws(
      () => resolveSccacheSpec({ pins, version: '../evil', runnerOs: 'Linux', runnerArch: 'X64' }),
      /invalid sccache version tag/,
    );

    const { runs } = yaml(action);
    const installStep = runs.steps.find(step => step.id === 'install');
    const configScript = runs.steps.find(step => step.name.includes('Configure sccache')).run;
    assert.match(installStep.run, /node build\/install-sccache\.mjs --version "\$SCCACHE_VERSION"/);
    assert.doesNotMatch(installStep.run, /CJCJ_PINS_PATH|CJCJ_SCCACHE_DOWNLOAD_BASE/);
    assert.match(configScript, /CANGJIE_COMPILER_LAUNCHER=\$SCCACHE_PATH/);
    assert.match(configScript, /CMAKE_CANGJIE_COMPILER_LAUNCHER=\$SCCACHE_PATH/);
    assert.match(configScript, /SCCACHE_CACHE_MULTIARCH=1/);

    const dir = fixture(t);
    const version = 'v0.21.0-cjcj.9';
    const pkg = `sccache-${version}-x86_64-unknown-linux-musl`;
    const stage = path.join(dir, 'stage', pkg);
    fs.mkdirSync(stage, { recursive: true });
    fs.writeFileSync(path.join(stage, 'sccache'), '#!/bin/sh\necho "sccache 0.21.0"\n', { mode: 0o755 });
    const dist = path.join(dir, 'dist');
    fs.mkdirSync(dist);
    const archive = path.join(dist, `${pkg}.tar.gz`);
    const tarRes = spawnSync('tar', ['-C', path.join(dir, 'stage'), '-czf', archive, pkg], { encoding: 'utf8' });
    assert.equal(tarRes.status, 0, tarRes.stderr);
    const sha = crypto.createHash('sha256').update(fs.readFileSync(archive)).digest('hex');

    const testPins = {
      toolchains: {
        sccache: version,
        sccacheRepo: 'cjcj-dev/sccache',
        sccacheSha256: { 'linux-x64': sha },
      },
    };

    const okTemp = path.join(dir, 'temp-ok');
    const okEnv = path.join(dir, 'env-ok');
    fs.mkdirSync(okTemp);
    fs.writeFileSync(okEnv, '');
    // Pre-create a stale/poisoned binary at the install destination: installer must wipe and verify SHA256.
    const preExisting = path.join(okTemp, 'sccache-tool', pkg, pkg, 'sccache');
    fs.mkdirSync(path.dirname(preExisting), { recursive: true });
    fs.writeFileSync(preExisting, '#!/bin/sh\necho "poisoned 9.9.9"\n', { mode: 0o755 });

    const installed = installSccache({
      pins: testPins,
      version,
      runnerOs: 'Linux',
      runnerArch: 'X64',
      runnerTemp: okTemp,
      githubEnv: okEnv,
      downloadBase: `file://${dist}`,
    });
    assert.equal(installed.versionOut, 'sccache 0.21.0');
    assert.match(fs.readFileSync(okEnv, 'utf8'), /^SCCACHE_PATH=.*\/sccache$/m);

    // Tamper 1 byte -> must fail closed on SHA256 verification even when destination already exists.
    const bytes = fs.readFileSync(archive);
    bytes[bytes.length - 1] ^= 0xff;
    fs.writeFileSync(archive, bytes);
    const badEnv = path.join(dir, 'env-bad');
    fs.writeFileSync(badEnv, '');
    assert.throws(
      () => installSccache({
        pins: testPins,
        version,
        runnerOs: 'Linux',
        runnerArch: 'X64',
        runnerTemp: okTemp,
        githubEnv: badEnv,
        downloadBase: `file://${dist}`,
      }),
      /sccache sha256 mismatch/,
    );
    assert.equal(fs.readFileSync(badEnv, 'utf8'), '');
  });

test('Windows CPython MSBuild sccache uses CLToolPath and rewrites ProgramDatabase to OldStyle', t => {
  const dir = fixture(t);
  const workDir = path.join(dir, 'work');
  const cpythonDir = path.join(dir, 'cpython');
  const props = path.join(cpythonDir, 'PCbuild/pyproject.props');
  const sccacheExe = path.join(dir, 'sccache.exe');
  fs.mkdirSync(path.dirname(props), { recursive: true });
  const initialProps = `<Project>
  <ItemDefinitionGroup>
    <ClCompile>
      <DebugInformationFormat>ProgramDatabase</DebugInformationFormat>
    </ClCompile>
  </ItemDefinitionGroup>
</Project>
`;
  fs.writeFileSync(props, initialProps);
  fs.writeFileSync(sccacheExe, 'fake-sccache-binary');

  assert.deepEqual(configureWindowsCpythonSccache(undefined, workDir, cpythonDir), []);
  assert.equal(fs.readFileSync(props, 'utf8'), initialProps);

  const flags = configureWindowsCpythonSccache(sccacheExe, workDir, cpythonDir);
  const expectedWrapperDir = path.join(workDir, 'cpython-sccache');
  assert.deepEqual(flags, [
    '"/p:CLToolPath=' + expectedWrapperDir + '"',
    '"/p:TrackFileAccess=false"',
    '"/p:UseMultiToolTask=true"',
    '"/p:EnforceProcessCountAcrossBuilds=true"',
  ]);
  assert.ok(!flags.some(f => f.includes('CLToolExe')), 'must not pass full path via CLToolExe');
  assert.equal(fs.readFileSync(path.join(expectedWrapperDir, 'cl.exe'), 'utf8'), 'fake-sccache-binary');
  const patchedProps = fs.readFileSync(props, 'utf8');
  assert.ok(!patchedProps.includes('ProgramDatabase'));
  assert.ok(patchedProps.includes('<DebugInformationFormat>OldStyle</DebugInformationFormat>'));
});

test('official cjpm resolves a scoped launcher and modern cjpm gets the wrapper directly',
  { skip: process.platform === 'win32' }, async t => {
    const { cjpmBuildEnvironment, withCjpmLauncher } = await import('../../build/build-compiler.mjs');
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjpm wrapper '));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const wrapper = path.join(dir, 'sccache');
    const cjpm = path.join(dir, 'cjpm');
    const target = path.join(dir, 'target');
    fs.writeFileSync(wrapper, '#!/bin/sh\nprintf "%s\\n" "$@"\n', { mode: 0o755 });
    fs.writeFileSync(cjpm, '#!/bin/sh\ncjc -p "source dir"\n', { mode: 0o755 });
    const original = {
      CJCJ_COMMIT: 'must-stay-on-the-native-shim', CANGJIE_HOME: dir,
      CJPM_CJC_WRAPPER: wrapper, PATH: process.env.PATH,
    };
    const env = cjpmBuildEnvironment('stage3', original);
    assert.equal(env.CJPM_CJC_WRAPPER, wrapper);
    // sccache/action.yml exports CJPM_CJC_WRAPPER itself; cjc launchers are not promoted to it.
    const launcherOnly = cjpmBuildEnvironment('stage3', { CANGJIE_COMPILER_LAUNCHER: wrapper, PATH: process.env.PATH });
    assert.equal(launcherOnly.CJPM_CJC_WRAPPER, undefined);
    assert.equal(env.CJCJ_COMMIT, undefined);
    assert.ok(original.CJCJ_COMMIT);
    fs.mkdirSync(target + '.launcher');
    fs.writeFileSync(path.join(target + '.launcher', 'cjc'), 'stale launcher', { mode: 0o644 });
    const result = withCjpmLauncher(cjpm, env, target, env => spawnSync(cjpm, [], { env, encoding: 'utf8' }));
    assert.equal(fs.existsSync(target + '.launcher'), false);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, dir + '/bin/cjc\n-p\nsource dir\n');
    const prefixed = { ...env, CJPM_CJC_WRAPPER: wrapper + ';;--label;two words;' };
    const launched = withCjpmLauncher(cjpm, prefixed, target, env => spawnSync(cjpm, [], { env, encoding: 'utf8' }));
    assert.equal(launched.stdout, '--label\ntwo words\n' + result.stdout);
    assert.throws(() => withCjpmLauncher(cjpm, env, target, () => { throw Error('failed'); }), /failed/);
    assert.equal(fs.existsSync(target + '.launcher'), false);
    fs.writeFileSync(cjpm, 'CJPM_CJC_WRAPPER');
    const explicit = cjpmBuildEnvironment('stage2', { ...original, CJPM_CJC_WRAPPER: '/custom' });
    withCjpmLauncher(cjpm, explicit, target, current => {
      assert.equal(current.CJPM_CJC_WRAPPER, '/custom');
      assert.equal(current.PATH, original.PATH);
    });
  });

test('only the hosted Windows cache restore gets a temporary scanning exclusion', () => {
  const { runs: { steps } } = yaml(action);
  const defender = steps.find(step => step.id === 'defender');
  const restore = steps.findIndex(step => step.id === 'restore');
  const cleanup = steps.findIndex(step => step.run?.includes('Remove-MpPreference'));
  assert.ok(steps.indexOf(defender) < restore && restore < cleanup);
  for (const name of ['Restore the packed Windows sccache disk cache', 'Unpack the Windows sccache disk cache']) {
    const index = steps.findIndex(step => step.name === name);
    assert.ok(steps.indexOf(defender) < index && index < cleanup, name);
  }
  assert.match(defender.if, /Windows.*github-hosted/);
  assert.match(defender.run, /Add-MpPreference -ExclusionPath \$env:RUNNER_TEMP/);
  assert.match(defender.run, /catch/);
  assert.match(steps[cleanup].if, /always\(\).*outputs.added/);
  assert.match(steps[cleanup].run, /catch/);
  assert.doesNotMatch(JSON.stringify(steps), /CJCJ_SCCACHE_KEY/);
});

// ---- Windows single-file cache (build/ci/sccache-winpack.mjs) ----

const winpack = path.join(repo, 'build/ci/sccache-winpack.mjs');
const runWinpack = (...args) => spawnSync(process.execPath, [winpack, ...args], { encoding: 'utf8' });

/** Writes `count` objects in sccache's nested hex layout, one second apart, oldest first. */
function cacheObjects(dir, count, size = 1000) {
  return Array.from({ length: count }, (_, i) => {
    const key = crypto.createHash('sha256').update(String(i)).digest('hex');
    const name = `${key[0]}/${key[1]}/${key}`;
    const file = path.join(dir, name);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, crypto.createHash('shake256', { outputLength: size }).update(key).digest());
    fs.utimesSync(file, 1700000000 + i, 1700000000 + i);
    return name;
  });
}
const snapshot = (dir) => Object.fromEntries(listCacheFiles(dir).map((name) => {
  const file = path.join(dir, name);
  return [name, [fs.readFileSync(file, 'hex'), Math.floor(fs.statSync(file).mtimeMs / 1000)]];
}));

test('sccache-winpack round-trips nested objects, bytes and mtimes through one tar', t => {
  const dir = fixture(t);
  const cache = path.join(dir, 'cache');
  const archive = path.join(dir, 'pack', 'native.tar');
  cacheObjects(cache, 40, 1337);
  fs.writeFileSync(path.join(cache, 'empty'), '');
  const output = path.join(dir, 'output');
  const packed = runWinpack('pack', cache, archive, '--max-bytes', '1200M', '--github-output', output);
  assert.equal(packed.status, 0, packed.stderr);
  assert.match(packed.stdout, /packed 41 files \(0\.1 MiB\), pruned 0, in \d+\.\ds/);
  assert.equal(fs.readFileSync(output, 'utf8'), 'packed=true\n');
  assert.deepEqual(fs.readdirSync(path.dirname(archive)), ['native.tar']);

  const restored = path.join(dir, 'restored');
  const unpacked = runWinpack('unpack', archive, restored);
  assert.equal(unpacked.status, 0, unpacked.stderr);
  assert.match(unpacked.stdout, /^sccache-winpack: unpacked 41 files in \d+\.\ds$/m);
  assert.deepEqual(snapshot(restored), snapshot(cache));
  // The reader used when Windows has no System32 tar.exe agrees with the native one.
  const fallback = path.join(dir, 'fallback');
  assert.deepEqual(unpackCache(archive, fallback, { tar: null }), { files: 41, error: null });
  assert.deepEqual(snapshot(fallback), snapshot(cache));
});

test('sccache-winpack prunes the oldest objects first', t => {
  const dir = fixture(t);
  const cache = path.join(dir, 'cache');
  const names = cacheObjects(cache, 10);
  const archive = path.join(dir, 'native.tar');
  assert.deepEqual(packCache(cache, archive, { maxBytes: 4500 }), { files: 4, bytes: 4000, pruned: 6, error: null });
  assert.deepEqual(listCacheFiles(cache), names.slice(6).sort());
  const restored = path.join(dir, 'restored');
  assert.equal(unpackCache(archive, restored).files, 4);
  assert.deepEqual(listCacheFiles(restored), names.slice(6).sort());
  assert.deepEqual(pruneCache(cache, { minMtimeMs: 1700000008000 }), { files: 2, bytes: 2000, pruned: 2 });
  const pruned = runWinpack('prune', cache, '--max-bytes', '1K');
  assert.equal(pruned.status, 0, pruned.stderr);
  assert.deepEqual(listCacheFiles(cache), [names[9]]);
  assert.equal(parseBytes('1200M'), 1200 * 1024 * 1024);
  assert.equal(parseBytes('2G'), 2 * 1024 ** 3);
  assert.throws(() => parseBytes('1.5G'), /invalid byte count/);
});

test('sccache-winpack ignores unusable archives and keeps the seeded shard objects', t => {
  const dir = fixture(t);
  const cache = path.join(dir, 'cache');
  const names = cacheObjects(cache, 20);
  const archive = path.join(dir, 'native.tar');
  packCache(cache, archive);
  // Half an archive: both mid-entry and header-boundary truncations (where GNU tar exits 0).
  const rawArchive = fs.readFileSync(archive);
  const truncated = path.join(dir, 'truncated.tar');
  fs.writeFileSync(truncated, rawArchive.subarray(0, 20000));
  const boundaryTruncated = path.join(dir, 'boundary-truncated.tar');
  fs.writeFileSync(boundaryTruncated, rawArchive.subarray(0, 18432));
  const junk = path.join(dir, 'junk.tar');
  fs.writeFileSync(junk, 'not a tar archive\n'.repeat(100));
  for (const [index, bad] of [truncated, boundaryTruncated, junk, path.join(dir, 'missing.tar')].entries()) {
    const seeded = path.join(dir, `seeded-${index}`);
    const seed = path.join(seeded, names[0]);
    fs.mkdirSync(path.dirname(seed), { recursive: true });
    fs.writeFileSync(seed, 'compiled by a shard');
    for (const tar of [undefined, null]) {
      const { files, error } = unpackCache(bad, seeded, { tar });
      assert.equal(files, 0, bad);
      assert.ok(error, bad);
    }
    const result = runWinpack('unpack', bad, seeded);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /^::warning::sccache-winpack: cache archive ignored, nothing restored: .+$/m);
    assert.deepEqual(listCacheFiles(seeded), [names[0]], bad);
    assert.equal(fs.readFileSync(seed, 'utf8'), 'compiled by a shard');
  }
  // A good archive adds to the seeded objects and never overwrites one.
  for (const tar of [undefined, null]) {
    const seeded = path.join(dir, `good-${tar}`);
    fs.mkdirSync(path.join(seeded, path.dirname(names[0])), { recursive: true });
    fs.writeFileSync(path.join(seeded, names[0]), 'compiled by a shard');
    assert.deepEqual(unpackCache(archive, seeded, { tar }), { files: 19, error: null });
    assert.equal(fs.readFileSync(path.join(seeded, names[0]), 'utf8'), 'compiled by a shard');
  }
});

test('sccache-winpack never leaves an archive to save for an empty cache or a failed tar', t => {
  const dir = fixture(t);
  const archive = path.join(dir, 'native.tar');
  const output = path.join(dir, 'output');
  fs.mkdirSync(path.join(dir, 'empty'));
  for (const cache of ['empty', 'absent']) {
    fs.writeFileSync(archive, 'archive restored at the start of the job');
    const result = runWinpack('pack', path.join(dir, cache), archive, '--github-output', output);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(fs.existsSync(archive), false, cache);
  }
  assert.equal(fs.readFileSync(output, 'utf8'), 'packed=false\npacked=false\n');
  cacheObjects(path.join(dir, 'cache'), 2);
  for (const tar of [null, path.join(dir, 'no-such-tar')]) {
    fs.writeFileSync(archive, 'stale');
    assert.ok(packCache(path.join(dir, 'cache'), archive, { tar }).error);
    assert.deepEqual([fs.existsSync(archive), fs.existsSync(archive + '.tmp')], [false, false]);
  }
});

test('sccache-winpack runs only the System32 tar on Windows', () => {
  const env = { SystemRoot: 'D:\\Windows', PATH: 'C:\\Program Files\\Git\\usr\\bin' };
  assert.equal(tarCommand({ platform: 'win32', env, exists: () => true }), 'D:\\Windows\\System32\\tar.exe');
  assert.equal(tarCommand({ platform: 'win32', env: {}, exists: () => true }), 'C:\\Windows\\System32\\tar.exe');
  assert.equal(tarCommand({ platform: 'win32', env, exists: () => false }), null);
  assert.equal(tarCommand({ platform: 'linux' }), 'tar');
  // bsdtar has no --skip-old-files; GNU tar fails on existing files with -k.
  assert.deepEqual(extractArgs('a.tar', 'd', 'win32'), ['-xf', 'a.tar', '-k', '-C', 'd']);
  assert.deepEqual(extractArgs('a.tar', 'd', 'linux'), ['-xf', 'a.tar', '--skip-old-files', '-C', 'd']);
});

test('the sccache action caches one tar on Windows and the plain directory elsewhere',
  { skip: process.platform !== 'linux' }, t => {
    const { outputs, runs: { steps } } = yaml(action);
    const caches = steps.filter(step => step.uses?.startsWith('actions/cache'));
    const component = '${{ inputs.restore-from || inputs.component }}';
    const start = "inputs.mode != 'report' && steps.backend.outputs.backend == 'local' && runner.os";
    const report = "inputs.mode == 'report' && inputs.save == 'true' && steps.stats.outputs.save == 'true' && env.SCCACHE_BACKEND != 's3' && runner.os";
    const pin = '${{ inputs.platform }}-${{ inputs.pin }}-';
    const restore = (id, os, prefix, cached) => ({
      id, if: `${start} ${os} 'Windows'`, uses: 'actions/cache/restore@v6.1.0', path: cached,
      key: `${prefix}${component}-${pin}\${{ github.run_id }}-\${{ github.run_attempt }}`,
      keys: [`${prefix}${component}-${pin}`, `${prefix}${component}-\${{ inputs.platform }}-`],
    });
    const save = (condition, cached) => ({
      id: undefined, if: condition, uses: 'actions/cache/save@v6.1.0', path: cached, key: '${{ env.SCCACHE_PRIMARY_KEY }}', keys: undefined,
    });
    assert.deepEqual(caches.map(step => ({
      id: step.id, if: step.if, uses: step.uses, path: step.with.path, key: step.with.key,
      keys: step.with['restore-keys']?.trim().split('\n'),
    })), [
      restore('restore', '!=', 'sccache-', `\${{ runner.temp }}/sccache-${component}`),
      restore('winpack_restore', '==', 'sccache-winpack-v1-', `\${{ runner.temp }}/sccache-winpack/${component}.tar`),
      save(`${report} != 'Windows'`, '${{ runner.temp }}/sccache-${{ inputs.component }}'),
      save("inputs.mode == 'report' && steps.winpack.outputs.packed == 'true'",
        '${{ runner.temp }}/sccache-winpack/${{ inputs.component }}.tar'),
    ]);
    // The save key and the restored key come from whichever restore step ran.
    const either = (name) => `\${{ steps.restore.outputs.${name} || steps.winpack_restore.outputs.${name} }}`;
    const server = steps.find(step => step.name === 'Start sccache server on the restored cache');
    assert.equal(server.env.PRIMARY_KEY, either('cache-primary-key'));
    assert.equal(server.env.RESTORED_KEY, either('cache-matched-key'));
    for (const name of ['primary-key', 'restored-key']) {
      assert.equal(outputs[name].value, `\${{ steps.${server.id}.outputs.${name} }}`);
      assert.ok(server.run.includes(`echo "${name}=$${name.replace('-', '_').toUpperCase()}"`), name);
    }

    const unpack = steps.find(step => step.name === 'Unpack the Windows sccache disk cache');
    const pack = steps.find(step => step.id === 'winpack');
    assert.equal(unpack.if, "inputs.mode != 'report' && steps.winpack_restore.outputs.cache-matched-key != ''");
    assert.equal(pack.if, `${report} == 'Windows'`);
    assert.ok(steps.indexOf(caches[1]) < steps.indexOf(unpack) && steps.indexOf(unpack) < steps.indexOf(server));
    assert.ok(steps.findIndex(step => step.id === 'stats') < steps.indexOf(pack) && steps.indexOf(pack) < steps.indexOf(caches[3]));

    // Run both scripts as the action does: what the report packs, a restore-from session unpacks.
    const dir = fixture(t);
    const output = path.join(dir, 'output');
    const run = (step, env) => {
      const result = spawnSync('bash', ['-c', step.run], {
        cwd: repo, encoding: 'utf8',
        env: { ...process.env, RUNNER_TEMP: dir, GITHUB_OUTPUT: output, SCCACHE_CACHE_SIZE: '2K', ...env },
      });
      assert.equal(result.status, 0, result.stderr);
    };
    for (const [name, kept] of [['native', 5], ['release-host-core', 2]]) {
      const cache = path.join(dir, 'cache-' + name);
      const restored = path.join(dir, 'restored-' + name);
      cacheObjects(cache, 5);
      fs.writeFileSync(output, '');
      run(pack, { COMPONENT: name, SCCACHE_DIR: cache });
      assert.equal(fs.readFileSync(output, 'utf8'), 'packed=true\n');
      const archive = path.join(dir, 'sccache-winpack', name + '.tar');
      assert.ok(fs.existsSync(archive));
      run(unpack, { COMPONENT: name + '-shard1', RESTORE_FROM: name, SCCACHE_DIR: restored });
      assert.equal(listCacheFiles(restored).length, kept, 'native has its own 1200M cap, others SCCACHE_CACHE_SIZE');
      assert.equal(fs.existsSync(archive), false);
    }
  });

test('Prepare stages all five seed runtimes without starting a compiler cache', { skip: process.platform !== 'linux' }, () => {
  const { jobs } = yaml('.github/workflows/prepare.yml');
  for (const platform of ['linux-x64', 'linux-aarch64', 'darwin-arm64', 'darwin-x64', 'windows-x64']) {
    const { steps } = jobs['native-runtime-' + platform];
    assert.equal(steps.some(step => step.uses === actionPath || compilerBuild.test(step.run ?? '')), false, platform);
    assert.equal(steps.filter(step => step.run?.includes('stage-seed-runtime')).length, 1, platform);
  }
});
