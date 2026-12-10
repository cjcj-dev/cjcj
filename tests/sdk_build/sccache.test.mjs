import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { javaInteropBuildEnvironment } from '../../build/build-extras.mjs';
import { pcre2Objects } from '../../build/build-stdlib.mjs';
import { configureWindowsCpythonSccache, repo } from '../../build/common.mjs';
import { patchCjprofBootstrap } from '../../build/extras/source-patches.mjs';

const actionPath = './.github/actions/sccache';
const succeeded = "${{ job.status == 'success' }}";
const action = '.github/actions/sccache/action.yml';
const workflowJobs = {
  ci: {
    'build-and-smoke': ['ci-build', '${{ matrix.platform }}', 'base', 'refs'],
    'package-tests': ['ci-package-tests', 'linux-x64', 'prepare', 'run'],
  },
  prepare: {
    'native-base': ['native', '${{ matrix.platform }}', 'sources', 'refs'],
    'ci-sdk': ['prepare-ci-sdk', 'linux-x64', 'base', 'refs'],
  },
  release: {
    stage2: ['release-stage2', '${{ matrix.platform }}', 'base', 'refs'],
    'host-sdk-core': ['release-host-core', '${{ matrix.platform }}', 'base', 'refs'],
    'host-sdk-extras': ['release-host-extras', '${{ matrix.platform }}', 'base', 'refs'],
    'host-sdk-darwin-x64': ['release-darwin-x64', 'darwin-x64', 'base', 'refs'],
    'cross-std': ['release-cross-std', '${{ matrix.host }}-${{ matrix.target }}', 'base', 'refs'],
  },
};

function yaml(file) {
  const result = spawnSync('/usr/bin/python3', [
    '-c', 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))',
  ], { input: fs.readFileSync(path.join(repo, file)), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

const compilerBuild = /\bbuild\/build-(?:compiler|stdlib|extras|runtime|llvm)\.mjs\b/;
for (const [workflow, expected] of Object.entries(workflowJobs)) {
  test(`${workflow} wraps every native SDK build in a scoped sccache session`,
    { skip: process.platform !== 'linux' }, () => {
      const { jobs } = yaml(`.github/workflows/${workflow}.yml`);
      const { inputs, runs } = yaml(action);
      assert.deepEqual(Object.keys(jobs).filter(job =>
        jobs[job].steps.some(step => compilerBuild.test(step.run ?? ''))), Object.keys(expected));
      assert.equal(inputs.mode.default, 'start');
      assert.equal(inputs['require-requests'].default, 'true');
      assert.match(runs.steps.find(step => step.id === 'stats').run, /stats\.compile_requests/);
      assert.match(runs.steps.find(step => step.id === 'restore').with.key,
        /inputs\.component.*inputs\.platform.*inputs\.pin.*github\.run_id.*github\.run_attempt/);

      for (const [job, [component, platform, pinStep, pinOutput]] of Object.entries(expected)) {
        const { steps } = jobs[job];
        const sessions = steps.filter(step => step.uses === actionPath);
        assert.equal(sessions.length, 2, job);
        const [start, report] = sessions;
        const first = steps.indexOf(start);
        const last = steps.indexOf(report);
        assert.equal(start.if, undefined, job);
        assert.equal(start.with.mode ?? inputs.mode.default, 'start', job);
        assert.equal(start.with.component, component, job);
        assert.equal(start.with.platform, platform, job);
        assert.equal(start.with.pin,
          `${'${{'} format('{0}.{1}', steps.${pinStep}.outputs.${pinOutput}, hashFiles('build/pins.json')) }}`,
          job);
        assert.ok(steps.slice(0, first).some(step =>
          step.id === pinStep && step.run?.includes(`"${pinOutput}=`)), job);
        assert.equal(start.with['sccache-version'], '${{ steps.pins.outputs.sccache }}', job);
        assert.ok(steps.slice(0, first).some(step =>
          step.id === 'pins' && step.run?.includes('p.sccache')), job);
        assert.deepEqual(report.with, {
          mode: 'report', component, platform, 'require-requests': succeeded, save: succeeded,
        }, job);
        assert.equal(report.if, 'always()', job);
        for (const [i, step] of steps.entries()) {
          if (compilerBuild.test(step.run ?? '')) assert.ok(first < i && i < last, step.name);
        }
      }
    });
}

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

test('cjprof compiles the JNI C object through the launcher and links with the original inputs', t => {
  const dir = fixture(t);
  const file = path.join(dir, 'packages/cjprof/build/build.mjs');
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, `import path from 'node:path';
const [root, build, extra] = process.argv.slice(2);
const run = argv => console.log(JSON.stringify(argv));
const bootstrap = ['clang', '-std=c11', '-shared', '-include', 'Cangjie.h',
  path.join(root, 'native', 'jni-bootstrap.c'), extra, '-o', 'jni'];
run(bootstrap);
`);
  assert.equal(patchCjprofBootstrap(dir), true);
  assert.equal(patchCjprofBootstrap(dir), false);
  const root = path.dirname(file);
  const source = path.join(root, 'native', 'jni-bootstrap.c');
  const object = path.join(dir, 'jni-bootstrap.o');
  for (const linkInput of ['-ldl', 'cjprof-jni.def']) {
    for (const launcher of ['/cache bin/sccache', undefined]) {
      const result = spawnSync(process.execPath, [file, root, dir, linkInput], {
        encoding: 'utf8', env: { ...process.env, CMAKE_C_COMPILER_LAUNCHER: launcher },
      });
      assert.equal(result.status, 0, result.stderr);
      const calls = result.stdout.trim().split('\n').map(JSON.parse);
      assert.deepEqual(calls, launcher ? [
        [launcher, 'clang', '-std=c11', '-include', 'Cangjie.h', '-c', source, '-o', object],
        ['clang', '-shared', object, linkInput, '-o', 'jni'],
      ] : [['clang', '-std=c11', '-shared', '-include', 'Cangjie.h', source, linkInput, '-o', 'jni']]);
    }
  }
});

test('isolated Java interop builds inherit the launcher and sccache settings', () => {
  const base = { JAVA_HOME: '/jdk', CANGJIE_HOME: '/old-sdk' };
  const cache = {
    CMAKE_C_COMPILER_LAUNCHER: '/cache bin/sccache',
    CMAKE_CXX_COMPILER_LAUNCHER: '/cache bin/sccache',
    SCCACHE_DIR: '/cache',
  };
  const plain = javaInteropBuildEnvironment(base, '/sdk', '/work', 'LD_LIBRARY_PATH');
  for (const key of Object.keys(cache)) assert.ok(!(key in plain), key);
  assert.deepEqual(
    javaInteropBuildEnvironment({ ...base, ...cache }, '/sdk', '/work', 'LD_LIBRARY_PATH'),
    { ...plain, ...cache },
  );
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
