// Unit and contract tests for build/ci/* and build/ci.mjs: the Node modules that
// own every runner table, matrix, dispatch default and inline script the
// workflows used to carry.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import { cjbindCacheRef, darwinDepsForMode, linuxDepsForMode, parseAptPrintUris } from '../../build/setup.mjs';
import { javaRunsBesideStdx, orderToolsForConcurrency, runToolsWithConcurrency, sdkToolConcurrency } from '../../build/build-extras.mjs';
import { packageTestCommands, packageTestEnvironment, testWorkerArgs } from '../../build/test-sdk.mjs';
import { formatOutputs, loadPins, repo } from '../../build/common.mjs';
import {
  ALL_PLATFORMS,
  CI_HOSTS,
  CI_PREPARE_ARTIFACTS,
  CI_SDK_PLATFORM,
  CI_SDK_PLATFORMS,
  CI_TEST_SHARDS,
  CI_TEST_WORKER_LIMIT,
  CORE_HOSTS,
  CROSS_STD_BUILDS,
  DISPATCH_DEFAULTS,
  NATIVE_HOSTS,
  PREPARE_BOOTSTRAPS,
  prepareLlvmShards,
  RELEASE_BOOTSTRAPS,
  RELEASE_SEEDS,
  RELEASE_MODES,
  RESUME_KEYS,
  CORE_SEED, DARWIN_X64_CORE_HOST, EXTRAS_HOSTS, RUNNER_OVERRIDES,
} from '../../build/ci/config.mjs';
import {
  isPlatformSubset,
  parsePlatforms,
  parseReleaseMode,
  parseResume,
  parseSourceRefs,
  planCi,
  planPrepare,
} from '../../build/ci/plans.mjs';
import {
  canonicalJson,
  createGh,
  isOverrideRun,
  isTransientGhError,
  JOBS_PER_PAGE,
  listRunJobs,
  PREPARE_CACHE_WARMER_JOB_RE,
  prepareRunConclusionError,
  resolveCiAttestation,
  resolvePrepareRun,
  resolvePreparePlan,
  resolveSeedRun,
  runGhOnce,
  sameCompilerTree,
} from '../../build/ci/runs.mjs';
import { overlayPlan, prepareNativeSeed, readRefs, sdkRefDir, unpackBase, unpackSdk, verifyNativeBaseRefs } from '../../build/ci/artifacts.mjs';
import {
  PIN_HASH_COMPONENTS, SUBCOMMANDS, checkPins, componentPinHash, parseBool, parseChecks, pinOutputs,
  resolveSccachePath, sccacheReport, smokePrograms, smokeSdk, summarizeSccacheStats,
} from '../../build/ci.mjs';
import { computeReleasePlan, formatGithubOutputs, resolveReleasePlan } from '../../build/release-plan.mjs';

const SHA_A = 'a'.repeat(40);
const SHA_B = 'b'.repeat(40);
const SHA_C = 'c'.repeat(40);
const OWNER = 'o/r';
const tmp = (prefix) => fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), prefix));

// ---------------------------------------------------------------- YAML helpers
function yamlFiles(dir) {
  const out = [];
  for (const entry of fs.readdirSync(path.join(repo, dir), { withFileTypes: true })) {
    const rel = path.posix.join(dir, entry.name);
    if (entry.isDirectory()) out.push(...yamlFiles(rel));
    else if (/\.ya?ml$/.test(entry.name)) out.push(rel);
  }
  return out.sort();
}
const GITHUB_YAML = yamlFiles('.github');
const parsed = (() => {
  const script = 'import json,sys,yaml\nfiles=json.load(sys.stdin)\nprint(json.dumps({f: yaml.safe_load(open(f)) for f in files}))';
  const result = spawnSync('/usr/bin/python3', ['-c', script], { cwd: repo, input: JSON.stringify(GITHUB_YAML), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
})();
const workflow = (name) => parsed[`.github/workflows/${name}.yml`];
// PyYAML (YAML 1.1) parses the bare `on:` key as boolean true.
const dispatchInputs = (name) => (workflow(name).on ?? workflow(name)[true]).workflow_dispatch.inputs;
const allSteps = () =>
  Object.entries(parsed).flatMap(([file, doc]) => [
    ...Object.entries(doc?.jobs ?? {}).flatMap(([job, spec]) => (spec.steps ?? []).map((step) => ({ file, job, step, steps: spec.steps }))),
    ...(doc?.runs?.steps ?? []).map((step) => ({ file, job: '(composite)', step, steps: doc.runs.steps })),
  ]);

// ---------------------------------------------------------------- fake gh
function fakeGh({ runs = {}, lists = {}, artifacts = {}, jobs = {}, pins = {}, compares = {} } = {}) {
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    const url = args.find((arg) => arg.startsWith('repos/')) ?? '';
    let m;
    if ((m = url.match(/^repos\/o\/r\/actions\/runs\/(\d+)$/))) {
      if (!runs[m[1]]) throw Error(`gh: HTTP 404 run ${m[1]}`);
      return JSON.stringify(runs[m[1]]);
    }
    if ((m = url.match(/^repos\/o\/r\/actions\/runs\/(\d+)\/artifacts$/))) {
      return (artifacts[m[1]] ?? artifacts['*'] ?? []).join('\n') + '\n';
    }
    if ((m = url.match(/^repos\/o\/r\/actions\/runs\/(\d+)\/jobs\?per_page=20&filter=latest$/))) {
      const list = jobs[m[1]] ?? jobs['*'] ?? [];
      return list.map((j) => JSON.stringify(j)).join('\n') + (list.length ? '\n' : '');
    }
    if ((m = url.match(/^repos\/o\/r\/compare\/([0-9a-f]+)\.\.\.([0-9a-f]+)$/))) {
      const key = `${m[1]}...${m[2]}`;
      if (!(key in compares)) throw Error(`gh: HTTP 404 compare ${key}`);
      const res = compares[key];
      if (res instanceof Error) throw res;
      return JSON.stringify(res);
    }
    if ((m = url.match(/^repos\/o\/r\/actions\/workflows\/([a-z]+\.yml)\/runs\?(.*)$/))) {
      // Prepare lists completed runs outside publishing (red only from optional LLVM cache warmers).
      assert.match(m[2], m[1] === 'prepare.yml' ? /&status=(?:success|completed)&per_page=\d+$/ : /&status=success&per_page=\d+$/);
      assert.match(args.at(-1), /\.head_branch, \.display_title/);
      return (lists[m[1]] ?? []).map(([id, sha, status, event, file, title, branch = 'master']) =>
        [id, sha, status, event, file, branch, title].join('\t')).join('\n') + '\n';
    }
    if ((m = url.match(/^repos\/o\/r\/contents\/build\/pins\.json\?ref=([0-9a-f]+)$/))) {
      if (!(m[1] in pins)) throw Error(`gh: HTTP 404 pins at ${m[1]}`);
      return Buffer.from(pins[m[1]]).toString('base64').replace(/(.{60})/g, '$1\n');
    }
    throw Error(`unexpected gh ${args.join(' ')}`);
  };
  gh.calls = calls;
  return gh;
}
const prepareRun = (headSha = SHA_A, conclusion = 'success') => ({ path: '.github/workflows/prepare.yml', conclusion, head_sha: headSha, head_branch: 'master' });
const releaseRun = (conclusion = 'success') => ({ path: '.github/workflows/release.yml', conclusion, head_sha: SHA_A });
const ciRun = (headSha, conclusion = 'success', event = 'push') => ({ path: '.github/workflows/ci.yml', conclusion, head_sha: headSha, event });
const CI_PATH = '.github/workflows/ci.yml';
const PREPARE_PATH = '.github/workflows/prepare.yml';

// ---------------------------------------------------------------- config + plans
test('config owns the runner topology the workflows consume', () => {
  assert.deepEqual(ALL_PLATFORMS, ['linux-x64', 'linux-aarch64', 'darwin-arm64', 'darwin-x64', 'windows-x64']);
  assert.equal(planPrepare({}).linux_runner, 'ubuntu-22.04');
  assert.equal(planPrepare({}).arm64_runner, 'ubuntu-22.04-arm');
  // darwin-x64 has its own jobs; the other four share the matrices.
  assert.deepEqual(NATIVE_HOSTS.map((h) => h.platform), ['linux-x64', 'linux-aarch64', 'darwin-arm64', 'windows-x64']);
  assert.deepEqual(CORE_HOSTS.find((h) => h.platform === 'windows-x64'), { platform: 'windows-x64', runner: 'ubuntu-24.04', seed_platform: 'linux-x64' });
  assert.equal(NATIVE_HOSTS.find((h) => h.platform === 'windows-x64').runner, 'windows-2025');
  // Every Darwin and iOS job builds on Linux from the linux-x64 SDK, like windows-x64 core.
  const linux = 'ubuntu-24.04';
  for (const platform of ['darwin-arm64', 'darwin-x64']) {
    for (const stage of ['prepare', 'core', 'extras', 'cross', 'package']) assert.equal(RUNNER_OVERRIDES[stage][platform], linux, `${stage} ${platform}`);
    assert.equal(CORE_SEED[platform], 'linux-x64');
  }
  assert.deepEqual(CORE_HOSTS.find((h) => h.platform === 'darwin-arm64'), { platform: 'darwin-arm64', runner: linux, seed_platform: 'linux-x64' });
  assert.deepEqual(DARWIN_X64_CORE_HOST, { platform: 'darwin-x64', runner: linux, seed_platform: 'linux-x64' });
  assert.equal(EXTRAS_HOSTS.find((h) => h.platform === 'darwin-arm64').runner, linux);
  assert.deepEqual(RELEASE_SEEDS, ['host-sdk-linux-x64', 'host-sdk-linux-aarch64']);
  assert.equal(CROSS_STD_BUILDS.length, 5);
  for (const target of CROSS_STD_BUILDS.at(-1).targets) assert.equal(RUNNER_OVERRIDES.cross[target], linux, target);
  assert.deepEqual(
    CROSS_STD_BUILDS.filter(({ host }) => host === 'linux-x64')
      .map(({ targets, runner }) => [targets, runner]),
    [
      [['android-aarch64'], 'ubuntu-24.04'],
      [['ohos-aarch64'], 'ubuntu-24.04'],
      [['ohos-x86_64'], 'ubuntu-24.04'],
      [['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js'], 'ubuntu-24.04'],
      [['ios-aarch64', 'ios-simulator-aarch64', 'ios-simulator-x86_64'], 'ubuntu-24.04'],
    ],
  );
  assert.deepEqual(planCi().build_matrix.include, CI_HOSTS.map((h) => ({ ...h })));
  assert.deepEqual(CI_HOSTS.map(({ platform, runner }) => [platform, runner]), [
    ['linux-x64', 'ubuntu-22.04'],
    ['linux-aarch64', 'ubuntu-22.04-arm'],
  ]);
});

test('dispatch parsers fail closed with actionable messages', () => {
  assert.deepEqual(parsePlatforms(''), ALL_PLATFORMS);
  assert.deepEqual(parsePlatforms(' ALL '), ALL_PLATFORMS);
  assert.deepEqual(parsePlatforms('windows-x64, linux-x64,linux-x64'), ['linux-x64', 'windows-x64']);
  assert.throws(() => parsePlatforms('linux-x64,freebsd-x64'), /unknown platform 'freebsd-x64'/);
  assert.equal(isPlatformSubset('all'), false);
  assert.equal(isPlatformSubset(ALL_PLATFORMS.join(',')), false);
  assert.equal(isPlatformSubset('darwin-x64'), true);

  assert.deepEqual(parseResume(' seed=1 , ci=22 '), { seed: '1', ci: '22' });
  assert.throws(() => parseResume('seed'), /invalid resume token 'seed'/);
  assert.throws(() => parseResume('seed='), /invalid resume token/);
  assert.throws(() => parseResume('prepare=1'), /unknown resume key 'prepare'/);
  assert.throws(() => parseResume('host=01'), /invalid run id '01' for resume.host/);
  assert.throws(() => parseResume('host=1,host=2'), /duplicate resume key 'host'/);
  assert.deepEqual(RESUME_KEYS, ['seed', 'stage2', 'core', 'host', 'cross', 'ci']);

  assert.equal(parseReleaseMode('').mode, 'verify');
  for (const mode of Object.keys(RELEASE_MODES)) assert.equal(parseReleaseMode(mode).publish, mode.startsWith('publish-'));
  assert.throws(() => parseReleaseMode('publish'), /invalid mode 'publish'/);

  assert.deepEqual(parseSourceRefs(`llvm=${SHA_A}`), { llvm: SHA_A });
  assert.throws(() => parseSourceRefs('llvm=abc'), /40-hex/);
  assert.throws(() => parseSourceRefs(`llvm=${SHA_A.toUpperCase()}`), /40-hex/);
  assert.throws(() => parseSourceRefs(`stdx=${SHA_A}`), /unknown source_refs key 'stdx'/);
});

test('planPrepare gates the CI SDK and forwards source refs', () => {
  const plan = planPrepare({ platforms: 'darwin-x64', sourceRefs: `runtime=${SHA_B}` });
  assert.deepEqual(plan, {
    bootstrap_mode: 'auto',
    linux_runner: 'ubuntu-22.04',
    arm64_runner: 'ubuntu-22.04-arm',
    native_only: false,
    build_linux_x64: false,
    build_linux_aarch64: false,
    build_ci_sdk: false,
    build_ci_sdk_arm64: false,
    llvm_shards: [1, 2, 3, 4, 5, 6, 7, 8],
    stdlib_shards: [1, 2, 3, 4, 5, 6, 7, 8],
    build_darwin_arm64: false,
    darwin_arm64_runner: 'ubuntu-24.04',
    build_darwin_x64: true,
    darwin_x64_runner: 'ubuntu-24.04',
    build_windows_x64: false,
    windows_x64_runner: 'ubuntu-24.04',
    llvm_commit: loadPins().repos.llvm.sha,
    llvm_ref: '',
    runtime_ref: SHA_B,
  });
  assert.equal(planPrepare({ sourceRefs: `llvm=${SHA_A}` }).llvm_commit, SHA_A);
  assert.equal(planPrepare({ platforms: 'linux-x64' }).build_ci_sdk, true);
  assert.equal(planPrepare({ platforms: 'linux-x64' }).build_ci_sdk_arm64, false);
  assert.equal(planPrepare({ platforms: 'linux-aarch64' }).build_ci_sdk_arm64, true);
  assert.deepEqual(prepareLlvmShards(1), [1, 2, 3, 4, 5, 6, 7, 8]);
  assert.deepEqual(prepareLlvmShards(2), [1, 2, 3, 4, 5, 6, 7, 8]);
  assert.deepEqual(prepareLlvmShards(3), [1, 2, 3, 4, 5, 6]);
  assert.deepEqual(prepareLlvmShards(4), [1, 2, 3, 4, 5]);
  assert.deepEqual(prepareLlvmShards(5), [1, 2, 3, 4]);
  assert.deepEqual(planPrepare().llvm_shards, [1, 2, 3, 4]);
  assert.deepEqual(planPrepare({ platforms: 'linux-x64,windows-x64' }).llvm_shards, [1, 2, 3, 4, 5, 6, 7, 8]);
  assert.equal(
    formatOutputs(plan, ['build_ci_sdk', 'stdlib_shards']),
    'build_ci_sdk=false\nstdlib_shards=[1,2,3,4,5,6,7,8]\n',
  );
  assert.throws(() => formatOutputs(plan, ['nope']), /missing output 'nope'/);
  assert.throws(() => formatOutputs({ x: 'a\nb' }), /single-line/);
});

test('pins helpers export tool versions and validate the pins schema', () => {
  const pins = loadPins();
  assert.deepEqual(pinOutputs(pins), { node: pins.toolchains.node, sccache: pins.toolchains.sccache });
  assert.deepEqual(checkPins(pins, ALL_PLATFORMS), []);
  for (const name of ['llvm', 'std', 'stdx', 'cjcjLibs']) {
    const broken = structuredClone(pins);
    delete broken.repos[name];
    assert.ok(checkPins(broken, ALL_PLATFORMS).some(problem => problem.startsWith(`repos.${name}.sha `)), name);
  }
  const droppedDigest = structuredClone(pins);
  delete droppedDigest.toolchains.lombok.sha256;
  delete droppedDigest.crossSdks.wasiSysroot.sha256;
  delete droppedDigest.toolchains.python['linux-x64'].sha256;
  const digestProblems = checkPins(droppedDigest, ALL_PLATFORMS);
  assert.ok(digestProblems.some(p => p.includes('toolchains.lombok.sha256')));
  assert.ok(digestProblems.some(p => p.includes('crossSdks.wasiSysroot.sha256')));
  assert.ok(digestProblems.some(p => p.includes('toolchains.python.linux-x64.sha256')));
});

// ---------------------------------------------------------------- run resolution
test('resolvePrepareRun validates explicit ids and scans master for pins-matching runs', () => {
  const pinsText = fs.readFileSync(path.join(repo, 'build/pins.json'), 'utf8');
  const reordered = JSON.stringify(Object.fromEntries(Object.entries(JSON.parse(pinsText)).reverse()), null, 4);
  const gh = fakeGh({
    runs: { 5: prepareRun(), 6: releaseRun(), 7: prepareRun(SHA_A, 'failure') },
    lists: { 'prepare.yml': [[300, SHA_C, 'success'], [200, SHA_B, 'success'], [100, SHA_A, 'success']] },
    pins: { [SHA_C]: '{"repos":{}}', [SHA_B]: reordered, [SHA_A]: reordered },
    artifacts: { 200: ['native-base-linux-x64'], 100: ['native-base-linux-x64', 'ci-sdk-linux-x64'] },
  });
  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: '5', gh }), { runId: '5', reason: 'explicit' });
  assert.throws(() => resolvePrepareRun({ repo: OWNER, requested: '6', gh }), /is '.github\/workflows\/release.yml', expected/);
  assert.throws(() => resolvePrepareRun({ repo: OWNER, requested: '7', gh }), /conclusion is 'failure'/);
  assert.throws(() => resolvePrepareRun({ repo: OWNER, requested: 'latest', gh }), /invalid prepare_run_id 'latest'/);
  assert.throws(() => resolvePrepareRun({ requested: 'auto', gh }), /GITHUB_REPOSITORY/);

  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: '', gh }), { runId: '300', reason: 'auto-latest' });
  const logs = [];
  assert.deepEqual(
    resolvePrepareRun({
      repo: OWNER,
      requested: 'auto',
      matchPins: true,
      pinsText,
      requiredArtifacts: ['native-base-linux-x64', 'ci-sdk-linux-x64'],
      gh,
      log: (line) => logs.push(line),
    }),
    { runId: '100', reason: 'auto-pins-match' },
  );
  assert.deepEqual(logs, [`PREPARE_AUTO run_id=100 head_sha=${SHA_A}`]);
  assert.ok(gh.calls.some((args) => args.some((arg) => /prepare\.yml\/runs\?branch=master&status=completed/.test(arg))));

  const none = fakeGh({ lists: { 'prepare.yml': [[300, SHA_C, 'success']] }, pins: { [SHA_C]: '{"repos":{}}' } });
  assert.throws(
    () => resolvePrepareRun({ repo: OWNER, requested: 'auto', matchPins: true, pinsText, gh: none }),
    /no successful master Prepare run matching build\/pins.json \(rejected: 300: build\/pins.json differs\)/,
  );
  assert.equal(canonicalJson('{"b":1,"a":[{"d":1,"c":2}]}'), '{"a":[{"c":2,"d":1}],"b":1}');
});

test('auto and publish require clean master Prepare provenance even if the API ignores branch filters', () => {
  const gh = fakeGh({
    runs: {
      9: { ...prepareRun(), head_branch: 'feature' },
      8: { ...prepareRun(), display_title: 'Prepare [override: llvm=abc]' },
    },
    lists: { 'prepare.yml': [
      [9, SHA_A, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare', 'feature'],
      [8, SHA_A, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare [override: llvm=abc]'],
      [7, SHA_A, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare'],
    ] },
  });
  assert.equal(resolvePrepareRun({ repo: OWNER, requested: 'auto', gh }).runId, '7');
  for (const [prepareRunId, reason] of [['9', /expected master/], ['8', /source_refs override/]]) {
    assert.equal(resolvePrepareRun({ repo: OWNER, requested: prepareRunId, gh }).runId, prepareRunId);
    for (const mode of Object.keys(RELEASE_MODES).filter(mode => mode.startsWith('publish-'))) {
      assert.throws(() => resolveReleasePlan({ mode, prepareRunId, bootstrap: 'full' }, { repo: OWNER, gh }), reason);
    }
  }
});

test('a Prepare run red only because LLVM cache warmers were never acquired stays usable outside publishing', () => {
  const ok = (name) => ({ name, conclusion: 'success' });
  const notAcquired = (name) => ({ name, conclusion: 'cancelled' });
  // Prepare #50127611622: both darwin-arm64 shards were never acquired by a hosted runner, yet
  // native-base-darwin-arm64 built and cached LLVM and every artifact job succeeded.
  const warmersOnly = [ok('plan'), ok('llvm-probe-darwin-arm64'), notAcquired('llvm-shard-darwin-arm64 (1)'),
    notAcquired('llvm-shard-darwin-arm64 (2)'), ok('native-base-darwin-arm64'), ok('native-base-linux-x64'),
    { name: 'llvm-shard-linux-x64 (1)', conclusion: 'skipped' }, ok('ci-sdk-x64')];
  const nativeBaseFailed = [...warmersOnly.slice(0, 4), { name: 'native-base-darwin-arm64', conclusion: 'failure' }];
  // Cancelled while the shards ran: native-base never ran, so nothing proves the LLVM build.
  const cancelledDuringShards = [...warmersOnly.slice(0, 4), { name: 'native-base-darwin-arm64', conclusion: 'skipped' }];
  const gh = fakeGh({
    runs: { 8: prepareRun(SHA_A, 'failure'), 9: prepareRun(SHA_A, 'failure'), 10: prepareRun(SHA_A, 'failure'), 11: prepareRun(SHA_A, 'cancelled') },
    lists: { 'prepare.yml': [[400, SHA_A, 'failure'], [300, SHA_A, 'failure'], [200, SHA_A, 'timed_out'], [100, SHA_A, 'success']] },
    jobs: { 8: warmersOnly, 9: nativeBaseFailed, 10: [], 11: cancelledDuringShards, 400: nativeBaseFailed, 300: warmersOnly },
    artifacts: { '*': ['native-base-linux-x64', 'ci-sdk-linux-x64'] },
  });
  assert.equal(prepareRunConclusionError({ repo: OWNER, runId: '8', conclusion: 'success', gh }), null);
  assert.equal(prepareRunConclusionError({ repo: OWNER, runId: '8', conclusion: 'failure', gh }), null);
  assert.match(prepareRunConclusionError({ repo: OWNER, runId: '9', conclusion: 'failure', gh }), /native-base-darwin-arm64: failure/);
  assert.match(prepareRunConclusionError({ repo: OWNER, runId: '10', conclusion: 'failure', gh }), /no failed job listed/);
  assert.match(prepareRunConclusionError({ repo: OWNER, runId: '11', conclusion: 'cancelled', gh }), /native-base-darwin-arm64 did not succeed/);
  assert.throws(() => resolvePrepareRun({ repo: OWNER, requested: '11', gh }), /conclusion is 'cancelled'/);
  assert.match(prepareRunConclusionError({ repo: OWNER, runId: '8', conclusion: 'timed_out', gh }), /conclusion is 'timed_out'/);

  // Explicit ids: CI and non-publishing Release accept the run; publishing still demands green.
  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: '8', gh }), { runId: '8', reason: 'explicit' });
  assert.throws(() => resolvePrepareRun({ repo: OWNER, requested: '9', gh }), /conclusion is 'failure', expected 'success' \(native-base-darwin-arm64: failure\)/);
  assert.throws(() => resolvePrepareRun({ repo: OWNER, requested: '8', publish: true, gh }), /conclusion is 'failure', expected 'success'/);

  // Auto: skip the run whose native base really failed, take the warmer-only red run over an older green one.
  const required = ['native-base-linux-x64', 'ci-sdk-linux-x64'];
  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: 'auto', requiredArtifacts: required, gh }), { runId: '300', reason: 'auto-latest' });
  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: 'auto', publish: true, requiredArtifacts: required, gh }), { runId: '100', reason: 'auto-latest' });
  assert.ok(gh.calls.some((args) => args.some((arg) => /prepare\.yml\/runs\?branch=master&status=success&/.test(arg))), 'publishing lists only green runs');
});

test('listRunJobs uses per_page=20&filter=latest and createGh retries transient HTTP 5xx while failing fast on 4xx', (t) => {
  assert.equal(JOBS_PER_PAGE, 20);
  const job = { name: 'package-linux-x64 (linux-x64)', conclusion: 'success', steps: [] };

  // Transient 502 recovers on retry and passes the paginated per_page=20&filter=latest query.
  for (const status of [500, 502, 503, 504]) {
    let calls = 0;
    const sleeps = [];
    const logs = [];
    const urls = [];
    const gh = createGh({
      exec: (args) => {
        calls++;
        urls.push(args.find((arg) => arg.startsWith('repos/')));
        if (calls < 3) throw Error(`gh api ... exited 1: gh: Server Error (HTTP ${status})`);
        return JSON.stringify(job) + '\n';
      },
      sleep: (ms) => sleeps.push(ms),
      log: (msg) => logs.push(msg),
    });
    assert.deepEqual(listRunJobs({ repo: OWNER, runId: '51388430605', gh }), [job]);
    assert.equal(calls, 3, `HTTP ${status} should retry until attempt 3`);
    assert.deepEqual(sleeps, [2000, 4000]);
    assert.equal(logs.length, 2);
    assert.ok(urls.every((url) => url === 'repos/o/r/actions/runs/51388430605/jobs?per_page=20&filter=latest'));
  }

  // Exhausting maxAttempts rethrows the last transient 502 error.
  {
    let calls = 0;
    const sleeps = [];
    const gh = createGh({
      maxAttempts: 3,
      exec: () => {
        calls++;
        throw Error(`gh: Bad Gateway (HTTP 502) attempt ${calls}`);
      },
      sleep: (ms) => sleeps.push(ms),
      log: () => {},
    });
    assert.throws(() => listRunJobs({ repo: OWNER, runId: '51388430605', gh }), /HTTP 502.*attempt 3/);
    assert.equal(calls, 3);
    assert.deepEqual(sleeps, [2000, 4000]);
  }

  // Non-retryable 404/403 errors fail fast with zero retries, even when the run ID itself is 500 or 502.
  for (const [runId, status, label] of [
    ['500', 404, 'Not Found'],
    ['502', 403, 'Forbidden'],
  ]) {
    let calls = 0;
    const sleeps = [];
    const gh = createGh({
      exec: (args) => {
        calls++;
        throw Error(`gh ${args.join(' ')} exited 1: gh: ${label} (HTTP ${status})`);
      },
      sleep: (ms) => sleeps.push(ms),
      log: () => {},
    });
    assert.throws(() => listRunJobs({ repo: OWNER, runId, gh }), new RegExp(`HTTP ${status}`));
    assert.equal(calls, 1, `HTTP ${status} must not retry`);
    assert.deepEqual(sleeps, []);
  }
  assert.equal(isTransientGhError(Error('gh api repos/o/r/actions/runs/502/jobs exited 1: gh: Not Found (HTTP 404)')), false);
  assert.equal(isTransientGhError(Error('gh: Server Error (HTTP 502)')), true);

  // End-to-end subprocess check: runGhOnce captures stderr so real gh HTTP 502 triggers createGh retry.
  if (process.platform !== 'win32') {
    const dir = tmp('cjcj-fake-gh-');
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const stateFile = path.join(dir, 'count');
    const fakeBin = path.join(dir, 'gh');
    fs.writeFileSync(
      fakeBin,
      `#!${process.execPath}\n` +
        `const fs = require('node:fs');\n` +
        `const n = (fs.existsSync(${JSON.stringify(stateFile)}) ? Number(fs.readFileSync(${JSON.stringify(stateFile)}, 'utf8')) : 0) + 1;\n` +
        `fs.writeFileSync(${JSON.stringify(stateFile)}, String(n));\n` +
        `if (n === 1) { process.stderr.write('gh: Server Error (HTTP 502)\\n'); process.exit(1); }\n` +
        `process.stdout.write(${JSON.stringify(JSON.stringify(job) + '\n')});\n`,
      { mode: 0o755 },
    );
    const sleeps = [];
    const gh = createGh({
      exec: (args) => runGhOnce(args, { cmd: fakeBin }),
      sleep: (ms) => sleeps.push(ms),
      log: () => {},
    });
    assert.deepEqual(listRunJobs({ repo: OWNER, runId: '51388430605', gh }), [job]);
    assert.equal(Number(fs.readFileSync(stateFile, 'utf8')), 2);
    assert.deepEqual(sleeps, [2000]);
  }
});

test('only continue-on-error LLVM cache warmers in prepare.yml match the tolerated job names', () => {
  const jobs = workflow('prepare').jobs;
  const warmers = Object.keys(jobs).filter((id) => PREPARE_CACHE_WARMER_JOB_RE.test(id));
  assert.deepEqual(warmers.sort(), Object.keys(jobs).filter((id) => /^llvm-(?:probe|shard)-/.test(id)).sort());
  assert.ok(warmers.length >= 9, warmers.join(', '));
  for (const id of warmers) {
    assert.equal(jobs[id]['continue-on-error'], true, id);
    // A warmer only hands native-base its sccache objects, which native-base fetches as optional.
    for (const step of (jobs[id].steps ?? []).filter((step) => step.uses?.startsWith('actions/upload-artifact@'))) {
      assert.match(step.with.name, /^llvm-shard-sccache-/, id);
      assert.equal(step.with['retention-days'], 1, id);
    }
    if (jobs[id].strategy) {
      const lastShard = Array.isArray(jobs[id].strategy.matrix.shard)
        ? jobs[id].strategy.matrix.shard.at(-1)
        : planPrepare().llvm_shards.at(-1);
      assert.ok(PREPARE_CACHE_WARMER_JOB_RE.test(`${id} (${lastShard})`), id);
    }
  }
  // Every artifact-producing job stays strict, and native-base never waits on a warmer's result.
  for (const [id, job] of Object.entries(jobs)) {
    if (warmers.includes(id)) continue;
    assert.ok(!PREPARE_CACHE_WARMER_JOB_RE.test(id), id);
    if (id.startsWith('native-base-')) {
      assert.match(job.if, /^\$\{\{ (?:always\(\) && )?!cancelled\(\) && needs\.plan\.result == 'success'/, id);
      assert.doesNotMatch(job.if, /llvm-shard/, id);
    }
  }
});

test('resolvePrepareRun auto skips source_refs override runs and Prepare run-name tags them', () => {
  const pinsText = fs.readFileSync(path.join(repo, 'build/pins.json'), 'utf8');
  const all = [...CI_PREPARE_ARTIFACTS];
  const gh = fakeGh({
    lists: {
      'prepare.yml': [
        [400, SHA_A, 'success', 'workflow_dispatch', PREPARE_PATH, `Prepare [override: runtime=${SHA_C}]`],
        [300, SHA_A, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare'],
        [200, SHA_A, 'success'],
      ],
    },
    pins: { [SHA_A]: pinsText },
    artifacts: { '*': all },
  });
  const logs = [];
  // Release (matchPins), CI (preferPins) and the plain newest scan all skip the override run.
  assert.deepEqual(
    resolvePrepareRun({ repo: OWNER, requested: 'auto', matchPins: true, pinsText, requiredArtifacts: all, gh, log: (l) => logs.push(l) }),
    { runId: '300', reason: 'auto-pins-match' },
  );
  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: 'auto', preferPins: true, pinsText, requiredArtifacts: all, gh }), { runId: '300', reason: 'auto-pins-match' });
  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: '', gh }), { runId: '300', reason: 'auto-latest' });
  assert.deepEqual(logs, [`PREPARE_AUTO run_id=300 head_sha=${SHA_A}`]);
  // The override run is rejected before any pins/artifact lookup.
  assert.ok(!gh.calls.some((args) => args.some((arg) => /runs\/400\/artifacts/.test(arg))));
  // Legacy runs titled 'Prepare' (or without a title) stay eligible.
  assert.equal(isOverrideRun({ title: 'Prepare' }), false);
  assert.equal(isOverrideRun({}), false);
  assert.equal(isOverrideRun({ display_title: 'Prepare [override: llvm=abc]' }), true);

  const onlyOverride = fakeGh({
    lists: { 'prepare.yml': [[400, SHA_A, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare [override: runtime=x]']] },
    pins: { [SHA_A]: pinsText },
    artifacts: { '*': all },
  });
  assert.throws(
    () => resolvePrepareRun({ repo: OWNER, requested: 'auto', matchPins: true, pinsText, requiredArtifacts: all, gh: onlyOverride }),
    /rejected: 400: dispatched with source_refs override/,
  );

  // The deterministic run-name is what surfaces as display_title.
  const runName = workflow('prepare')['run-name'];
  assert.equal(runName, "Prepare${{ inputs.source_refs != '' && format(' [override: {0}]', inputs.source_refs) || '' }}");
  assert.ok(runName.includes(" [override: {0}]") && `Prepare [override: runtime=${SHA_C}]`.includes('[override:'));
});

test('CI resolve-prepare requires every CI artifact and prefers pins-matching runs', () => {
  const pinsText = fs.readFileSync(path.join(repo, 'build/pins.json'), 'utf8');
  assert.deepEqual([...CI_PREPARE_ARTIFACTS], [...CI_HOSTS.map((h) => `native-base-${h.platform}`), `ci-sdk-${CI_SDK_PLATFORM}`]);
  assert.deepEqual([...CI_PREPARE_ARTIFACTS], ['native-base-linux-x64', 'native-base-linux-aarch64', 'ci-sdk-linux-x64']);
  const ci = workflow('ci');
  assert.ok(JSON.stringify(ci).includes(`ci-sdk-${CI_SDK_PLATFORM}`));
  assert.ok(JSON.stringify(ci).includes('native-base-${{ matrix.platform }}'));
  const all = [...CI_PREPARE_ARTIFACTS];
  const darwinOnly = ['native-base-darwin-x64'];
  const lists = {
    'prepare.yml': [
      [500, SHA_C, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare'], // platforms=darwin-x64
      [400, SHA_B, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare'], // complete, older pins
      [300, SHA_A, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare'], // complete, matching pins
      [200, SHA_A, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare'],
    ],
  };
  // SHA_B's Prepare predates a runtime-only (non-ABI) pin bump: same LLVM pin, different runtime pin.
  const withPins = (mutate) => { const p = JSON.parse(pinsText); mutate(p); return JSON.stringify(p); };
  const olderRuntime = withPins((p) => { p.repos.runtime.sha = '0'.repeat(40); });
  const olderLlvm = withPins((p) => { p.repos.llvm.sha = 'f'.repeat(40); });
  const pinsBySha = { [SHA_A]: pinsText, [SHA_B]: olderRuntime, [SHA_C]: pinsText };
  let gh = fakeGh({ lists, pins: pinsBySha, artifacts: { 500: darwinOnly, 400: all, 300: all, 200: all } });
  assert.deepEqual(
    resolvePrepareRun({ repo: OWNER, requested: '', preferPins: true, pinsText, requiredArtifacts: all, gh }),
    { runId: '300', reason: 'auto-pins-match' },
  );
  // Non-LLVM pins bumped before Prepare reran: fall back to the newest complete run with the same LLVM pin.
  gh = fakeGh({ lists, pins: { ...pinsBySha, [SHA_A]: olderRuntime }, artifacts: { 500: darwinOnly, 400: all, 300: all, 200: all } });
  const logs = [];
  assert.deepEqual(
    resolvePrepareRun({ repo: OWNER, requested: 'auto', preferPins: true, pinsText, requiredArtifacts: all, gh, log: (l) => logs.push(l) }),
    { runId: '400', reason: 'auto-latest' },
  );
  assert.match(logs[0], /^PREPARE_AUTO run_id=400 .*newest complete run with the same LLVM pin/);
  // L-0: an LLVM pin bump must never fall back to a native base built with the older LLVM (stale
  // intrinsics/ABI); it fails closed with an actionable message instead.
  gh = fakeGh({ lists, pins: { [SHA_A]: olderLlvm, [SHA_B]: olderLlvm, [SHA_C]: olderLlvm }, artifacts: { 500: darwinOnly, 400: all, 300: all, 200: all } });
  assert.throws(
    () => resolvePrepareRun({ repo: OWNER, requested: '', preferPins: true, pinsText, requiredArtifacts: all, gh }),
    (e) => /LLVM pin changed: build\/pins\.json repos\.llvm\.sha=\w+/.test(e.message)
      && e.message.includes(`400: repos.llvm.sha ${'f'.repeat(40)} differs`)
      && /dispatch Prepare on master first \(gh workflow run prepare\.yml --ref master\)/.test(e.message),
  );
  // ...even when a same-LLVM run is older than the LLVM-mismatched one, the older same-LLVM run wins.
  gh = fakeGh({ lists, pins: { [SHA_A]: olderRuntime, [SHA_B]: olderLlvm, [SHA_C]: pinsText }, artifacts: { 500: darwinOnly, 400: all, 300: all, 200: all } });
  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: '', preferPins: true, pinsText, requiredArtifacts: all, gh }), { runId: '300', reason: 'auto-latest' });
  // Unreadable pins cannot prove the LLVM pin, so they are never a fallback either.
  gh = fakeGh({ lists, pins: {}, artifacts: { 500: darwinOnly, 400: all, 300: all, 200: all } });
  assert.throws(() => resolvePrepareRun({ repo: OWNER, requested: '', preferPins: true, pinsText, requiredArtifacts: all, gh }), /unreadable pins/);
  assert.throws(() => resolvePrepareRun({ repo: OWNER, requested: '', preferPins: true, pinsText: '{"repos":{}}', requiredArtifacts: all, gh }), /llvm/i);
  // CI only verifies the unpacked base when the selected Prepare's pins equal the checkout.
  const ciJobs = workflow('ci').jobs;
  assert.equal(ciJobs.plan.outputs.prepare_pins_match, '${{ steps.prepare.outputs.pins_match }}');
  const unpack = ciJobs['build-and-smoke'].steps.find((st) => st.name === 'Unpack native base');
  assert.match(unpack.run, /unpack-base --dir \.\.\/base --verify "\$VERIFY_BASE"/);
  assert.equal(unpack.env.VERIFY_BASE, "${{ needs.plan.outputs.prepare_pins_match == 'true' }}");
  assert.match(fs.readFileSync(path.join(repo, 'build/ci.mjs'), 'utf8'), /const pinsMatch = reason === 'auto-pins-match';/);
  // A partial (darwin-only) Prepare never wins, even as the newest.
  gh = fakeGh({ lists, pins: pinsBySha, artifacts: { 500: darwinOnly } });
  assert.throws(
    () => resolvePrepareRun({ repo: OWNER, requested: '', preferPins: true, pinsText, requiredArtifacts: all, gh }),
    /with all required artifacts \(rejected: 500: missing native-base-linux-x64, native-base-linux-aarch64, ci-sdk-linux-x64/,
  );
  assert.throws(() => resolvePrepareRun({ repo: OWNER, requested: '', matchPins: true, preferPins: true, pinsText, gh }), /mutually exclusive/);

  // Explicit ids are validated against the same artifact set.
  gh = fakeGh({ runs: { 500: prepareRun(SHA_C), 300: prepareRun() }, artifacts: { 500: darwinOnly, 300: all } });
  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: '300', requiredArtifacts: all, gh }), { runId: '300', reason: 'explicit' });
  assert.throws(
    () => resolvePrepareRun({ repo: OWNER, requested: '500', requiredArtifacts: all, gh }),
    /prepare_run_id 500 is missing unexpired artifacts: native-base-linux-x64, native-base-linux-aarch64, ci-sdk-linux-x64/,
  );
});

test('resolveCiAttestation only accepts a green push-triggered ci.yml run on the exact commit', () => {
  const gh = fakeGh({
    runs: {
      41: ciRun(SHA_B),
      42: ciRun(SHA_A),
      43: ciRun(SHA_A, 'failure'),
      44: prepareRun(),
      45: ciRun(SHA_A, 'success', 'pull_request'),
      46: ciRun(SHA_A, 'success', 'workflow_dispatch'),
    },
    lists: {
      'ci.yml': [
        [90, SHA_B, 'success', 'push', CI_PATH, 'CI'],
        [85, SHA_A, 'success', 'pull_request', CI_PATH, 'PR'],
        [84, SHA_A, 'success', 'workflow_dispatch', CI_PATH, 'CI'],
        [83, SHA_A, 'success', 'push', PREPARE_PATH, 'Prepare'],
        [80, SHA_A, 'success', 'push', CI_PATH, 'CI'],
        [70, SHA_A, 'success', 'push', CI_PATH, 'CI'],
      ],
    },
  });
  assert.equal(resolveCiAttestation({ repo: OWNER, sha: SHA_A, gh }), '80');
  assert.ok(
    gh.calls.some((args) => args.some((arg) => arg.includes(`ci.yml/runs?head_sha=${SHA_A}&event=push&exclude_pull_requests=true&status=success`))),
    'the run query must ask for push runs only',
  );
  assert.equal(resolveCiAttestation({ repo: OWNER, sha: SHA_A, requested: '42', gh }), '42');
  assert.equal(resolveCiAttestation({ repo: OWNER, sha: SHA_A, requested: '42', requirePush: true, gh }), '42');
  assert.throws(() => resolveCiAttestation({ repo: OWNER, sha: SHA_A, requested: '41', gh }), /attests b{40}, not a{40}/);
  assert.throws(() => resolveCiAttestation({ repo: OWNER, sha: SHA_A, requested: '43', gh }), /conclusion is 'failure'/);
  assert.throws(() => resolveCiAttestation({ repo: OWNER, sha: SHA_A, requested: '44', gh }), /expected '.github\/workflows\/ci.yml'/);
  assert.throws(() => resolveCiAttestation({ repo: OWNER, sha: SHA_A, requested: '45', requirePush: true, gh }), /triggered by 'pull_request', expected 'push'/);
  assert.throws(() => resolveCiAttestation({ repo: OWNER, sha: SHA_A, requested: '46', requirePush: true, gh }), /triggered by 'workflow_dispatch', expected 'push'/);
  assert.throws(() => resolveCiAttestation({ repo: OWNER, sha: SHA_C, gh }), /no successful CI run for c{40}/);
  assert.throws(() => resolveCiAttestation({ repo: OWNER, sha: 'HEAD', gh }), /invalid commit sha/);

  // Even if the API ignored event=push, pull_request / workflow_dispatch / foreign-path rows never attest.
  const onlyForeign = fakeGh({
    lists: {
      'ci.yml': [
        [85, SHA_A, 'success', 'pull_request', CI_PATH, 'PR'],
        [84, SHA_A, 'success', 'workflow_dispatch', CI_PATH, 'CI'],
        [83, SHA_A, 'success', 'push', PREPARE_PATH, 'Prepare'],
        [82, SHA_A, 'success'],
      ],
    },
  });
  assert.throws(() => resolveCiAttestation({ repo: OWNER, sha: SHA_A, gh: onlyForeign }), /no successful CI run for a{40}; publishing requires a green push-triggered ci.yml run/);
});

test('incremental Release reuses push CI SDKs on both Linux lanes and fails closed on missing or mismatched inputs', () => {
  const pinsText = fs.readFileSync(path.join(repo, 'build/pins.json'), 'utf8');
  const base = computeReleasePlan({ bootstrap: 'incremental', prepareRunId: '100', ciRunId: '42' });
  const prepareArtifacts = base.prepare_artifacts;
  const ciArtifacts = ['ci-sdk-linux-x64', 'ci-sdk-linux-aarch64'];
  const gh = fakeGh({
    runs: { 100: prepareRun(SHA_A), 42: ciRun(SHA_A) },
    lists: {
      'ci.yml': [[42, SHA_A, 'success', 'push', CI_PATH, 'CI']],
    },
    pins: { [SHA_A]: pinsText },
    artifacts: { 100: prepareArtifacts, 42: ciArtifacts },
  });
  const plan = resolveReleasePlan(
    { mode: 'verify', bootstrap: 'incremental', prepareRunId: '100' },
    { repo: OWNER, sha: SHA_A, pinsText, gh },
  );
  assert.equal(plan.bootstrap_mode, 'incremental');
  assert.equal(plan.incremental, true);
  assert.equal(plan.incremental_ci_run_id, '42');
  assert.deepEqual(plan.incremental_ci_sdks, ['linux-aarch64', 'linux-x64']);
  assert.deepEqual(plan.required_artifacts['42'], [...ciArtifacts].sort());
  assert.deepEqual(plan.stage2_matrix.include, []);
  assert.deepEqual(plan.core_input_artifact_prefix, 'ci-sdk-');
  assert.equal(plan.core_input_run_id, '42');

  const missingArm = fakeGh({
    runs: { 100: prepareRun(SHA_A), 42: ciRun(SHA_A) },
    lists: { 'ci.yml': [[42, SHA_A, 'success', 'push', CI_PATH, 'CI']] },
    pins: { [SHA_A]: pinsText },
    artifacts: { 100: prepareArtifacts, 42: ['ci-sdk-linux-x64'] },
  });
  assert.throws(
    () => resolveReleasePlan({ mode: 'verify', bootstrap: 'incremental', prepareRunId: '100' }, { repo: OWNER, sha: SHA_A, pinsText, gh: missingArm }),
    /missing ci-sdk artifacts: linux-aarch64/,
  );

  const wrongCommit = fakeGh({
    runs: { 100: prepareRun(SHA_A), 42: ciRun(SHA_B) },
    lists: { 'ci.yml': [[42, SHA_B, 'success', 'push', CI_PATH, 'CI']] },
    pins: { [SHA_A]: pinsText },
    artifacts: { 100: prepareArtifacts, 42: ciArtifacts },
  });
  assert.throws(
    () => resolveReleasePlan({ mode: 'verify', bootstrap: 'incremental', prepareRunId: '100' }, { repo: OWNER, sha: SHA_A, pinsText, gh: wrongCommit }),
    /no successful CI run for a{40}/,
  );
});

test('resolveReleasePlan pins auto Prepare, attests CI for publish and validates resume runs', () => {
  const pinsText = fs.readFileSync(path.join(repo, 'build/pins.json'), 'utf8');
  const everything = (inputs) => {
    const plan = computeReleasePlan({ ...inputs, prepareRunId: inputs.prepareRunId === 'auto' ? '100' : inputs.prepareRunId });
    return [...new Set([...plan.prepare_artifacts, ...Object.values(plan.required_artifacts).flat()])];
  };
  const base = {
    runs: { 100: prepareRun(), 77: releaseRun(), 78: releaseRun('failure'), 42: ciRun(SHA_A), 43: ciRun(SHA_B) },
    lists: { 'prepare.yml': [[100, SHA_A, 'success']], 'ci.yml': [[42, SHA_A, 'success', 'push', CI_PATH, 'CI']] },
    pins: { [SHA_A]: pinsText },
  };

  const verify = { mode: 'verify', prepareRunId: 'auto' };
  let gh = fakeGh({ ...base, artifacts: { '*': everything(verify) } });
  let plan = resolveReleasePlan(verify, { repo: OWNER, sha: SHA_A, pinsText, gh });
  assert.equal(plan.prepare_run_id, '100');
  assert.equal(plan.ci_run_id, '');
  assert.ok(!gh.calls.some((args) => args.some((arg) => arg.includes('ci.yml'))), 'verify must not need a CI attestation');
  const listsPrepare = (calls, status) => calls.some((args) => args.some((arg) => arg.includes(`prepare.yml/runs?branch=master&status=${status}&`)));
  assert.ok(listsPrepare(gh.calls, 'completed'), 'a non-publishing Release accepts Prepare runs red only from LLVM cache warmers');

  // A publishing Release resolving Prepare automatically still lists green runs only.
  const publishAuto = { mode: 'publish-release', prepareRunId: 'auto' };
  gh = fakeGh({ ...base, artifacts: { '*': everything(publishAuto) } });
  assert.equal(resolveReleasePlan(publishAuto, { repo: OWNER, sha: SHA_A, pinsText, gh }).prepare_run_id, '100');
  assert.ok(listsPrepare(gh.calls, 'success') && !listsPrepare(gh.calls, 'completed'));

  const publish = { mode: 'publish-release', prepareRunId: '100' };
  gh = fakeGh({ ...base, artifacts: { '*': everything(publish) } });
  plan = resolveReleasePlan(publish, { repo: OWNER, sha: SHA_A, pinsText, gh });
  assert.equal(plan.ci_run_id, '42');
  assert.equal(plan.publish_allowed, true);
  assert.throws(
    () => resolveReleasePlan(publish, { repo: OWNER, sha: SHA_C, pinsText, gh }),
    /no successful CI run for c{40}; publishing requires/,
  );
  assert.throws(
    () => resolveReleasePlan(publish, { repo: OWNER, sha: SHA_A, pinsText, gh: fakeGh({ ...base, artifacts: { '*': [] } }) }),
    /run 100 is missing required non-expired artifacts/,
  );
  const prOnly = { ...base, lists: { ...base.lists, 'ci.yml': [[42, SHA_A, 'success', 'pull_request', CI_PATH, 'PR'], [41, SHA_A, 'success', 'workflow_dispatch', CI_PATH, 'CI']] } };
  assert.throws(
    () => resolveReleasePlan(publish, { repo: OWNER, sha: SHA_A, pinsText, gh: fakeGh({ ...prOnly, artifacts: { '*': everything(publish) } }) }),
    /no successful CI run for a{40}; publishing requires a green push-triggered ci.yml run/,
  );

  const rehearsal = { mode: 'verify', prepareRunId: '100', resume: 'ci=43' };
  gh = fakeGh({ ...base, artifacts: { '*': everything(rehearsal) } });
  assert.throws(() => resolveReleasePlan(rehearsal, { repo: OWNER, sha: SHA_A, pinsText, gh }), /resume.ci run 43 attests b{40}/);

  const fast = { mode: 'fast', prepareRunId: '100', resume: 'seed=77' };
  gh = fakeGh({ ...base, artifacts: { '*': everything(fast) } });
  assert.equal(resolveReleasePlan(fast, { repo: OWNER, sha: SHA_A, pinsText, gh }).seed_run_id, '77');
  const badSeed = { mode: 'fast', prepareRunId: '100', resume: 'seed=78' };
  assert.throws(() => resolveReleasePlan(badSeed, { repo: OWNER, sha: SHA_A, pinsText, gh }), /resume.seed run 78 conclusion is 'failure'/);
  // Partial resumes only need the run to be a Release run, not a green one.
  const partial = { mode: 'verify', prepareRunId: '100', resume: 'cross=78' };
  gh = fakeGh({ ...base, artifacts: { '*': everything(partial) } });
  assert.equal(resolveReleasePlan(partial, { repo: OWNER, sha: SHA_A, pinsText, gh }).cross_run_id, '78');
  assert.throws(() => resolveReleasePlan(verify, { sha: SHA_A, pinsText, gh }), /GITHUB_REPOSITORY/);
});

// ---------------------------------------------------------------- artifacts
function makeTar(dir, name, files) {
  const src = fs.mkdtempSync(path.join(dir, 'src-'));
  for (const [rel, text] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(src, rel)), { recursive: true });
    fs.writeFileSync(path.join(src, rel), text);
  }
  const archive = path.join(dir, name);
  const result = spawnSync('tar', ['-cf', archive, '-C', src, '.'], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return archive;
}
const pins = { repos: { llvm: { sha: SHA_A }, runtime: { sha: SHA_B } } };
const goodRefs = { 'llvm.ref': `${SHA_A}\n`, 'runtime.ref': `${SHA_B}\n` };
const badRefs = { 'llvm.ref': `${SHA_A}\n`, 'runtime.ref': `${SHA_C}\n` };

test('unpackBase extracts, removes the archive and verifies refs against pins', () => {
  const dir = tmp('ci-unpack-base-');
  try {
    let archive = makeTar(dir, 'native-base.tar', { ...goodRefs, 'bin/x': '' });
    assert.deepEqual(unpackBase({ archive, dir: path.join(dir, 'ok'), verify: true, pins }), { refs: `${SHA_A}.${SHA_B}` });
    assert.ok(!fs.existsSync(archive));
    assert.ok(fs.existsSync(path.join(dir, 'ok/bin/x')));

    archive = makeTar(dir, 'native-base.tar', badRefs);
    assert.throws(() => unpackBase({ archive, dir: path.join(dir, 'bad'), verify: true, pins }), /runtime.ref \(c{40}\) does not match build\/pins.json/);
    archive = makeTar(dir, 'native-base.tar', badRefs);
    assert.deepEqual(unpackBase({ archive, dir: path.join(dir, 'override'), pins }), { refs: `${SHA_A}.${SHA_C}` });
    assert.throws(() => unpackBase({ archive, pins }), /requires --dir/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('unpackSdk finds refs at the root or in .host and applies the verify policy', () => {
  const dir = tmp('ci-unpack-sdk-');
  const run = (name, files, options) => {
    const archive = makeTar(dir, name, files);
    const out = path.join(dir, `out-${Math.random().toString(16).slice(2)}`);
    return { out, result: () => unpackSdk({ archives: [path.join(dir, 'absent.tar'), archive], dir: out, pins, ...options }) };
  };
  try {
    let { out, result } = run('stage2.tar', { ...goodRefs, 'bin/cjc': '' }, { verify: 'required' });
    assert.deepEqual(result(), { archive: path.join(dir, 'stage2.tar'), refDir: out, refs: `${SHA_A}.${SHA_B}`, seeded: false });

    ({ out, result } = run('host-sdk.tar', { '.host/llvm.ref': goodRefs['llvm.ref'], '.host/runtime.ref': goodRefs['runtime.ref'] }, { verify: 'required' }));
    assert.equal(result().refDir, path.join(out, '.host'));

    const coreMetadata = {
      '.host/llvm.ref': goodRefs['llvm.ref'], '.host/runtime.ref': goodRefs['runtime.ref'],
      '.host/compiler.ref': SHA_C + '\n', '.host/version': '0.0.2\n',
    };
    ({ result } = run('host-sdk-core.tar', coreMetadata, { compilerSha: SHA_C, version: '0.0.2' }));
    assert.equal(result().refs, `${SHA_A}.${SHA_B}`);
    ({ result } = run('host-sdk-core.tar', coreMetadata, { compilerSha: SHA_B }));
    assert.throws(result, /mismatched SDK metadata in .host\/compiler\.ref/);
    ({ result } = run('host-sdk-core.tar', coreMetadata, { version: '0.0.3' }));
    assert.throws(result, /mismatched SDK metadata in .host\/version/);

    ({ result } = run('host-sdk.tar', { 'bin/cjc': '' }, { verify: 'if-present' }));
    assert.deepEqual({ ...result(), archive: '' }, { archive: '', refDir: '', refs: '', seeded: false });
    ({ result } = run('host-sdk.tar', { 'bin/cjc': '' }, { verify: 'required' }));
    assert.throws(result, /carries no llvm.ref\/runtime.ref/);

    ({ result } = run('host-sdk.tar', { '.host/llvm.ref': badRefs['llvm.ref'], '.host/runtime.ref': badRefs['runtime.ref'] }, { verify: 'if-present' }));
    assert.throws(result, /does not match build\/pins.json/);
    ({ result } = run('host-sdk.tar', badRefs, { verify: 'none' }));
    assert.equal(result().refs, `${SHA_A}.${SHA_C}`);

    const base = path.join(dir, 'base');
    fs.mkdirSync(base);
    for (const [name, text] of Object.entries(badRefs)) fs.writeFileSync(path.join(base, name), text);
    ({ result } = run('host-sdk.tar', goodRefs, { verify: 'if-present', matchBase: base }));
    assert.throws(result, /do not match native base/);
    assert.equal(readRefs(base), `${SHA_A}.${SHA_C}`);

    assert.throws(() => unpackSdk({ archives: [path.join(dir, 'absent.tar')], dir: base }), /none of the SDK archives are present/);
    assert.throws(() => unpackSdk({ dir: base, verify: 'maybe' }), /invalid --verify 'maybe'/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('unpackSdk skips ref checks only for a mode=fast seed host-sdk.tar', () => {
  const dir = tmp('ci-host-seed-');
  const base = path.join(dir, 'base');
  fs.mkdirSync(base);
  for (const [name, text] of Object.entries(goodRefs)) fs.writeFileSync(path.join(base, name), text);
  // A prior Release's seed records that release's (now stale) llvm/runtime refs.
  const staleHost = { '.host/llvm.ref': `${SHA_C}\n`, '.host/runtime.ref': `${SHA_C}\n`, 'bin/cjc': '' };
  const unpack = (name, files, options) => {
    const archive = makeTar(dir, name, files);
    const out = path.join(dir, `out-${Math.random().toString(16).slice(2)}`);
    return unpackSdk({ archives: [path.join(dir, 'stage2.tar'), path.join(dir, 'host-sdk-core.tar'), archive], dir: out, pins, verify: 'required', matchBase: base, ...options });
  };
  try {
    // mode=fast: the stale seed passes (no pins check, no match-base) and reports no refs.
    const seeded = unpack('host-sdk.tar', staleHost, { fastSeed: true });
    assert.deepEqual({ ...seeded, archive: path.basename(seeded.archive) }, { archive: 'host-sdk.tar', refDir: '', refs: '', seeded: true });
    // Legacy seeds without refs (or with malformed ones) are fine too.
    assert.equal(unpack('host-sdk.tar', { 'bin/cjc': '' }, { fastSeed: true }).seeded, true);
    assert.equal(unpack('host-sdk.tar', { '.host/llvm.ref': 'junk\n' }, { fastSeed: true }).seeded, true);
    // Any other mode: the very same archive fails closed.
    assert.throws(() => unpack('host-sdk.tar', staleHost, { fastSeed: false }), /llvm.ref \(c{40}\) does not match build\/pins.json/);
    assert.throws(() => unpack('host-sdk.tar', staleHost, {}), /does not match build\/pins.json/);
    assert.throws(() => unpack('host-sdk.tar', staleHost, { fastSeed: false, verify: 'if-present' }), /does not match build\/pins.json/);
    // fastSeed never relaxes stage2.tar / host-sdk-core.tar.
    const staleRoot = { 'llvm.ref': `${SHA_C}\n`, 'runtime.ref': `${SHA_C}\n` };
    let archive = makeTar(dir, 'stage2.tar', staleRoot);
    assert.throws(() => unpackSdk({ archives: [archive], dir: path.join(dir, 's2'), pins, verify: 'required', fastSeed: true }), /does not match build\/pins.json/);
    archive = makeTar(dir, 'host-sdk-core.tar', staleHost);
    assert.throws(() => unpackSdk({ archives: [archive], dir: path.join(dir, 'core'), pins, verify: 'required', fastSeed: true }), /does not match build\/pins.json/);
    // Fresh refs that disagree with the native base still fail match-base outside fast mode.
    archive = makeTar(dir, 'stage2.tar', goodRefs);
    const other = path.join(dir, 'other-base');
    fs.mkdirSync(other);
    for (const [name, text] of Object.entries(badRefs)) fs.writeFileSync(path.join(other, name), text);
    assert.throws(() => unpackSdk({ archives: [archive], dir: path.join(dir, 's2b'), pins, matchBase: other, fastSeed: false }), /do not match native base/);
    assert.throws(() => unpackSdk({ archives: [archive], dir: path.join(dir, 's2c'), pins, fastSeed: 'true' }), /invalid fastSeed 'true'/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('sdkRefDir fails closed on symlinked .host, symlinked refs and partial ref sets', () => {
  const dir = tmp('ci-sdk-refdir-');
  const mk = (name) => {
    const root = path.join(dir, name);
    fs.mkdirSync(root, { recursive: true });
    return root;
  };
  try {
    // Symlinked .host: throws instead of reporting "no refs".
    let root = mk('host-link');
    const real = mk('real-host');
    for (const [name, text] of Object.entries(goodRefs)) fs.writeFileSync(path.join(real, name), text);
    fs.symlinkSync(real, path.join(root, '.host'));
    assert.throws(() => sdkRefDir(root), /\.host must not be a symlink/);
    assert.throws(() => unpackSdk({ archives: [makeTarWithLinks(dir, 'host-sdk.tar', root)], dir: path.join(dir, 'o1'), pins, verify: 'if-present' }), /\.host must not be a symlink/);
    assert.throws(() => unpackSdk({ archives: [makeTarWithLinks(dir, 'host-sdk.tar', root)], dir: path.join(dir, 'o1b'), pins, fastSeed: true }), /\.host must not be a symlink/);

    // Symlinked runtime.ref: selected, then rejected by verification under if-present.
    root = mk('ref-link');
    fs.mkdirSync(path.join(root, '.host'));
    fs.writeFileSync(path.join(root, '.host/llvm.ref'), goodRefs['llvm.ref']);
    fs.symlinkSync(path.join(real, 'runtime.ref'), path.join(root, '.host/runtime.ref'));
    assert.equal(sdkRefDir(root), path.join(root, '.host'));
    assert.throws(
      () => unpackSdk({ archives: [makeTarWithLinks(dir, 'host-sdk.tar', root)], dir: path.join(dir, 'o2'), pins, verify: 'if-present' }),
      /missing or invalid runtime.ref/,
    );
    // Even a dangling symlinked ref counts as present.
    root = mk('dangling');
    fs.symlinkSync(path.join(dir, 'nowhere'), path.join(root, 'runtime.ref'));
    assert.equal(sdkRefDir(root), root);

    // llvm.ref-only archive: verification runs and fails on the missing partner ref.
    root = mk('llvm-only');
    fs.mkdirSync(path.join(root, '.host'));
    fs.writeFileSync(path.join(root, '.host/llvm.ref'), goodRefs['llvm.ref']);
    assert.equal(sdkRefDir(root), path.join(root, '.host'));
    assert.throws(
      () => unpackSdk({ archives: [makeTarWithLinks(dir, 'host-sdk.tar', root)], dir: path.join(dir, 'o3'), pins, verify: 'if-present' }),
      /missing or invalid runtime.ref/,
    );
    assert.equal(sdkRefDir(mk('none')), null);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

function makeTarWithLinks(dir, name, src) {
  const archive = path.join(dir, name);
  const result = spawnSync('tar', ['-cf', archive, '-C', src, '.'], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return archive;
}

test('parseBool accepts only true/false spellings', () => {
  assert.equal(parseBool(true, 'x'), true);
  assert.equal(parseBool('true', 'x'), true);
  assert.equal(parseBool(undefined, 'x'), false);
  assert.equal(parseBool(false, 'x'), false);
  assert.equal(parseBool('false', 'x'), false);
  for (const bad of ['', 'yes', '1', 'TRUE', 'maybe']) assert.throws(() => parseBool(bad, 'verify'), /invalid --verify/);
});

test('overlayPlan maps cross targets to their producing run and rejects unsafe input', () => {
  assert.deepEqual(overlayPlan({ cross: 'ohos-aarch64, wasm32-wasi', runIds: '{"ohos-aarch64":"55"}', currentRunId: '9' }), [
    { target: 'ohos-aarch64', runId: '55', artifact: 'cross-std-ohos-aarch64' },
    { target: 'wasm32-wasi', runId: '9', artifact: 'cross-std-wasm32-wasi' },
  ]);
  assert.deepEqual(overlayPlan({ cross: '' }), []);
  assert.throws(() => overlayPlan({ cross: '../x', currentRunId: '9' }), /invalid cross target/);
  assert.throws(() => overlayPlan({ cross: 'wasm32-wasi' }), /no run id for cross-std-wasm32-wasi/);
});

// ---------------------------------------------------------------- smoke
test('smokeSdk compiles and runs each check with a clean SDK environment', () => {
  const programs = smokePrograms('stage3');
  const calls = [];
  let workDir = '';
  const spawn = (cmd, args, options) => {
    calls.push([path.basename(cmd), args.map((arg) => path.basename(arg))]);
    if (args[0] && args[0].endsWith('.cj')) {
      workDir = path.dirname(args[0]);
      assert.match(fs.readFileSync(args[0], 'utf8'), /main\(\): Int64/);
    }
    assert.equal(options.env.PLATFORM, 'windows-x64');
    const check = path.basename(cmd).replace(/_smoke(\.exe)?$/, '');
    return { status: 0, stdout: programs[check]?.expect ?? '' };
  };
  const out = [];
  const passed = smokeSdk({
    sdk: '/sdk',
    platform: 'windows-x64',
    label: 'stage3',
    checks: ['hello', 'macro'],
    spawn,
    hostPlatform: 'win32',
    environment: (root, platform) => ({ ROOT: root, PLATFORM: platform }),
    stdout: (text) => out.push(text),
    stderr: () => {},
  });
  assert.deepEqual(passed, ['hello', 'macro']);
  assert.deepEqual(calls, [
    ['cjc.exe', ['--version']],
    ['cjc.exe', ['hello_smoke.cj', '-o', 'hello_smoke.exe']],
    ['hello_smoke.exe', []],
    ['cjc.exe', ['macro_smoke.cj', '-o', 'macro_smoke.exe']],
    ['macro_smoke.exe', []],
  ]);
  assert.deepEqual(out, ['stage3-smoke-ok', 'stage3-macro-ok:SmokeDerive()']);
  assert.ok(workDir && !fs.existsSync(workDir), 'smoke scratch dir is removed');

  const common = { sdk: '/sdk', platform: 'linux-x64', label: 'stage2', hostPlatform: 'linux', environment: () => ({}), stdout() {}, stderr() {} };
  assert.throws(() => smokeSdk({ ...common, checks: ['hello'], spawn: () => ({ status: 0, stdout: 'wrong' }) }), /missing expected output/);
  assert.throws(() => smokeSdk({ ...common, spawn: (cmd, args) => ({ status: args[0] === '--version' ? 0 : 1 }) }), /stage2 smoke hello-compile exited 1/);
  assert.throws(() => smokeSdk({ ...common, sdk: '' }), /requires --sdk/);
  assert.throws(() => smokePrograms('Bad Label'), /invalid smoke label/);
  assert.deepEqual(parseChecks(), ['hello', 'macro']);
  assert.deepEqual(parseChecks('macro,macro'), ['macro']);
  assert.throws(() => parseChecks(' , '), /at least one check/);
  assert.throws(() => parseChecks('hello,run'), /unknown smoke check 'run'/);
});

// ---------------------------------------------------------------- sccache
test('sccache helpers resolve the launcher and gate the cache save on real compiles', () => {
  const files = new Set(['/t/sccache.exe', '/u/sccache']);
  assert.equal(resolveSccachePath('/t/sccache', { exists: (f) => files.has(f) }), '/t/sccache.exe');
  assert.equal(resolveSccachePath('/u/sccache', { exists: (f) => files.has(f) }), '/u/sccache');
  assert.throws(() => resolveSccachePath('/v/sccache', { exists: (f) => files.has(f) }), /neither \/v\/sccache nor/);
  assert.throws(() => resolveSccachePath(''), /SCCACHE_PATH is not set/);

  const stats = (requests, hits, misses) => ({
    stats: { compile_requests: requests, cache_hits: { counts: hits }, cache_misses: { counts: misses } },
  });
  assert.deepEqual(summarizeSccacheStats(stats(5, { 'C/C++': 3, Rust: 1 }, { 'C/C++': 1 })), {
    requests: 5, hits: 4, misses: 1, summary: 'sccache: 4 hits, 1 misses (CC++: 3/4, Rust: 1/1)', save: true,
  });
  assert.throws(() => summarizeSccacheStats({ stats: {} }), /invalid sccache statistics/);
  assert.throws(() => summarizeSccacheStats({}), /invalid sccache statistics/);

  const dir = tmp('ci-sccache-');
  try {
    const statsFile = path.join(dir, 'stats.json');
    const summaryFile = path.join(dir, 'summary');
    const outputFile = path.join(dir, 'output');
    fs.writeFileSync(statsFile, JSON.stringify(stats(2, {}, {})));
    assert.throws(() => sccacheReport({ statsFile, summaryFile, outputFile, requireRequests: true }), /no cacheable compile requests/);
    assert.equal(fs.readFileSync(summaryFile, 'utf8'), 'sccache: 0 hits, 0 misses\n', 'summary is written before the guard');
    assert.ok(!fs.existsSync(outputFile), 'no save output when the guard trips');
    sccacheReport({ statsFile, outputFile, requireRequests: false });
    assert.equal(fs.readFileSync(outputFile, 'utf8'), 'save=false\n', 'zero misses skips redundant cache upload');
    fs.writeFileSync(statsFile, JSON.stringify(stats(4, { 'C/C++': 4 }, {})));
    fs.writeFileSync(outputFile, '');
    sccacheReport({ statsFile, outputFile, requireRequests: true });
    assert.equal(fs.readFileSync(outputFile, 'utf8'), 'save=false\n', '100% cache hit skips redundant cache upload');
    fs.writeFileSync(statsFile, JSON.stringify(stats(4, { 'C/C++': 3 }, { 'C/C++': 1 })));
    fs.writeFileSync(outputFile, '');
    sccacheReport({ statsFile, outputFile, requireRequests: true });
    assert.equal(fs.readFileSync(outputFile, 'utf8'), 'save=true\n', 'misses > 0 persists updated cache');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------- CLI
const cli = (args, env = {}) => {
  const clean = { ...process.env };
  delete clean.GITHUB_REPOSITORY;
  for (const key of Object.keys(clean)) if (key.startsWith('INPUT_')) delete clean[key];
  return spawnSync(process.execPath, [path.join(repo, 'build/ci.mjs'), ...args], { cwd: repo, env: { ...clean, ...env }, encoding: 'utf8' });
};

test('build/ci.mjs writes GITHUB_OUTPUT and fails with ::error:: annotations', () => {
  const dir = tmp('ci-cli-');
  try {
    const output = path.join(dir, 'out');
    let result = cli(['plan-prepare', '--github-output', output], { INPUT_PLATFORMS: 'darwin-x64' });
    assert.equal(result.status, 0, result.stderr);
    const lines = fs.readFileSync(output, 'utf8').trim().split('\n');
    assert.deepEqual(lines, [
      'bootstrap_mode=full',
      'linux_runner=ubuntu-22.04',
      'arm64_runner=ubuntu-22.04-arm',
      'native_only=false',
      'build_linux_x64=false',
      'build_linux_aarch64=false',
      'build_ci_sdk=false',
      'build_ci_sdk_arm64=false',
      'stdlib_shards=[1,2,3,4,5,6,7,8]',
      'llvm_shards=[1,2,3,4,5,6,7,8]',
      'build_darwin_arm64=false',
      'darwin_arm64_runner=ubuntu-24.04',
      'build_darwin_x64=true',
      'darwin_x64_runner=ubuntu-24.04',
      'build_windows_x64=false',
      'windows_x64_runner=ubuntu-24.04',
      `llvm_commit=${loadPins().repos.llvm.sha}`,
      'llvm_ref=',
      'runtime_ref=',
      'seed=null',
      'bootstrap_mode_arm64=full',
      'seed_arm64=null',
    ]);

    result = cli(['pins', '--github-output', output]);
    assert.equal(result.status, 0, result.stderr);
    const tools = loadPins().toolchains;
    assert.match(result.stdout, new RegExp(`^node=${tools.node}\nsccache=${tools.sccache}\n$`));

    result = cli(['check-pins']);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /build\/pins.json OK/);

    for (const [args, env, message] of [
      [[], {}, /^::error::usage: node build\/ci.mjs <pins\|/m],
      [['bogus'], {}, /^::error::usage:/m],
      [['plan-ci', 'extra'], {}, /unexpected positional arguments: extra/],
      [['plan-prepare'], { INPUT_SOURCE_REFS: 'llvm=main' }, /::error::source_refs.llvm must be a full lowercase 40-hex/],
      [['resolve-prepare'], {}, /::error::GITHUB_REPOSITORY or --repo is required/],
      [['unpack-sdk', '--dir', dir, '--verify', 'maybe'], {}, /::error::invalid --verify 'maybe'/],
      [['overlays'], { CROSS: 'wasm32-wasi', GITHUB_RUN_ID: '' }, /::error::no run id for cross-std-wasm32-wasi/],
      [['smoke', '--sdk', dir, '--label', 'x'], { PLATFORM: '' }, /::error::smoke requires --platform/],
    ]) {
      result = cli(args, env);
      assert.equal(result.status, 1, `${args.join(' ')} should fail`);
      assert.match(result.stderr, message, args.join(' '));
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------- workflow contracts
test('a stage 2 cache hit unpacks stage2.tar and keeps it for the artifact upload', () => {
  const steps = workflow('release').jobs['stage2-linux'].steps;
  const index = steps.findIndex((step) => step.name === 'Unpack cached stage 2 SDK');
  const { run } = steps[index];
  assert.match(run, / --keep-archive true$/);
  // The upload runs on hits too, where nothing repacks the archive.
  const upload = steps.findIndex((step) => step.uses?.startsWith('actions/upload-artifact@') && step.with.path === 'stage2.tar');
  assert.ok(upload > index);
  assert.equal(steps[upload].if, undefined);
  assert.equal(steps[upload].with['if-no-files-found'], 'error');

  const { repos } = loadPins();
  const files = { 'llvm.ref': `${repos.llvm.sha}\n`, 'runtime.ref': `${repos.runtime.sha}\n`, 'bin/cjc': 'cjc' };
  const unpack = (command) => {
    const dir = tmp('ci-stage2-hit-');
    try {
      const cwd = path.join(dir, 'repo');
      fs.mkdirSync(cwd);
      const archive = makeTar(cwd, 'stage2.tar', files);
      const before = fs.readFileSync(archive);
      const script = command.replace('node build/ci.mjs', `'${process.execPath}' '${repo}/build/ci.mjs'`);
      const { status, stderr } = spawnSync('bash', ['--noprofile', '--norc', '-eo', 'pipefail', '-c', script], { cwd, encoding: 'utf8' });
      const cjc = path.join(dir, 'stage2/bin/cjc');
      return {
        status,
        stderr,
        unpacked: fs.existsSync(cjc) && fs.readFileSync(cjc, 'utf8') === 'cjc',
        kept: fs.existsSync(archive) && fs.readFileSync(archive).equals(before),
      };
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  };
  const flagless = run.replace(' --keep-archive true', '');
  for (const [command, kept] of [[flagless, false], [`${flagless} --keep-archive false`, false], [run, true]])
    assert.deepEqual(unpack(command), { status: 0, stderr: '', unpacked: true, kept }, command);
  const invalid = unpack(`${flagless} --keep-archive yes`);
  assert.equal(invalid.status, 1);
  assert.match(invalid.stderr, /::error::invalid --keep-archive 'yes'/);
});

test('unpack-sdk --fast-seed and unpack-base --verify are strict booleans end to end', () => {
  const dir = tmp('ci-cli-seed-');
  const stale = { '.host/llvm.ref': `${SHA_C}\n`, '.host/runtime.ref': `${SHA_C}\n`, 'bin/cjc': '' };
  const seed = (name) => {
    const src = makeTar(dir, 'host-sdk.tar', stale);
    const archive = path.join(dir, `${name}.tar`);
    fs.renameSync(src, archive);
    return archive;
  };
  try {
    let result = cli(['unpack-sdk', '--archives', seed('a'), '--dir', path.join(dir, 'a'), '--verify', 'required', '--fast-seed', 'true']);
    // Only a file named host-sdk.tar is a fast-mode seed: a renamed archive stays strict.
    assert.equal(result.status, 1);
    assert.match(result.stderr, /::error::.*does not match build\/pins.json/);
    const named = makeTar(dir, 'host-sdk.tar', stale);
    result = cli(['unpack-sdk', '--archives', named, '--dir', path.join(dir, 'b'), '--verify', 'required', '--match-base', path.join(dir, 'nobase'), '--fast-seed', 'true']);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /fast-mode seed: refs not verified/);
    for (const value of ['false', '', 'yes']) {
      const archive = makeTar(dir, 'host-sdk.tar', stale);
      result = cli(['unpack-sdk', '--archives', archive, '--dir', path.join(dir, `c${value}`), '--verify', 'required', '--fast-seed', value]);
      assert.equal(result.status, 1, `--fast-seed '${value}'`);
      assert.match(result.stderr, value === 'false' ? /does not match build\/pins.json/ : /invalid --fast-seed/);
    }
    const base = makeTar(dir, 'native-base.tar', goodRefs);
    result = cli(['unpack-base', '--archive', base, '--dir', path.join(dir, 'base'), '--verify', 'maybe']);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /::error::invalid --verify 'maybe'/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('the Release plan always emits a literal incremental=true|false for --fast-seed', () => {
  const lines = (inputs) => formatGithubOutputs({ ...computeReleasePlan({ ...inputs, prepareRunId: '100' }) }).split('\n');
  assert.ok(lines({ mode: 'verify', bootstrap: 'full' }).includes('incremental=false'));
  assert.ok(lines({ mode: 'fast', resume: 'seed=77' }).includes('incremental=true'));
  const release = workflow('release');
  assert.equal(release.jobs.plan.outputs.incremental, '${{ steps.plan.outputs.incremental }}');
});

test('workflow YAML carries no inline scripts or JSON tables', () => {
  assert.ok(GITHUB_YAML.length >= 5, GITHUB_YAML.join(', '));
  for (const file of GITHUB_YAML) {
    const text = fs.readFileSync(path.join(repo, file), 'utf8');
    assert.ok(parsed[file], `${file} parses to an empty document`);
    for (const banned of [/fromJSON\(\s*'/, /\bnode\s+(-e|--eval|-p|--print)\b/, /--input-type/]) {
      assert.doesNotMatch(text, banned, `${file} must delegate to a Node module`);
    }
  }
});

test('every build/ci.mjs invocation names a real subcommand', () => {
  const used = new Set();
  for (const { file, step } of allSteps()) {
    for (const [, sub] of String(step.run ?? '').matchAll(/node build\/ci\.mjs ([a-z0-9-]+)/g)) {
      assert.ok(Object.hasOwn(SUBCOMMANDS, sub), `${file}: unknown build/ci.mjs ${sub}`);
      used.add(sub);
    }
  }
  const optIn = ['pgo-train'];
  assert.deepEqual([...used, ...optIn].sort(), Object.keys(SUBCOMMANDS).sort(),
    'every subcommand is used by a workflow or explicitly opt-in');
});

test('workflow concurrency cancels superseded CI PRs and serializes Prepare and Release', () => {
  assert.deepEqual(workflow('ci').concurrency, {
    group: 'ci-${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}',
    'cancel-in-progress': "${{ github.event_name == 'pull_request' }}",
  });
  assert.deepEqual(workflow('prepare').concurrency, {
    group: 'prepare-${{ github.ref }}', 'cancel-in-progress': false,
  });
  assert.deepEqual(workflow('release').concurrency, {
    group: "release-${{ inputs.version || github.ref }}${{ !startsWith(inputs.mode, 'publish-') && format('-{0}-{1}', inputs.mode, github.ref) || '' }}",
    'cancel-in-progress': false,
  });
});

test('dispatch inputs mirror DISPATCH_DEFAULTS and RELEASE_MODES', () => {
  for (const name of ['release', 'prepare', 'ci']) {
    const inputs = dispatchInputs(name);
    assert.deepEqual(Object.keys(inputs), Object.keys(DISPATCH_DEFAULTS[name]), `${name}.yml inputs`);
    for (const [key, value] of Object.entries(DISPATCH_DEFAULTS[name])) {
      assert.equal(String(inputs[key].default ?? ''), value, `${name}.yml inputs.${key}.default`);
    }
  }
  const release = dispatchInputs('release');
  assert.ok(Object.keys(release).length <= 8);
  assert.deepEqual(release.bootstrap.options, RELEASE_BOOTSTRAPS);
  assert.deepEqual(dispatchInputs('prepare').bootstrap_mode.options, PREPARE_BOOTSTRAPS);
  assert.equal(release.mode.type, 'choice');
  assert.deepEqual(release.mode.options, Object.keys(RELEASE_MODES));
  for (const key of RESUME_KEYS) assert.match(release.resume.description, new RegExp(`\\b${key}\\b`), `resume description documents ${key}`);
});

test('composite actions declare shells and wire outputs to step outputs', () => {
  const actions = Object.entries(parsed).filter(([file]) => file.startsWith('.github/actions/'));
  assert.ok(actions.some(([file]) => file === '.github/actions/setup-runner/action.yml'));
  for (const [file, action] of actions) {
    assert.equal(action.runs.using, 'composite', file);
    for (const step of action.runs.steps) if (step.run) assert.ok(step.shell, `${file}: run step '${step.name}' needs shell:`);
    for (const [name, output] of Object.entries(action.outputs ?? {})) {
      const match = String(output.value).match(/^\$\{\{ steps\.([a-z-]+)\.outputs\.([a-z_-]+) \}\}$/);
      assert.ok(match, `${file}: outputs.${name}.value`);
      assert.ok(action.runs.steps.some((step) => step.id === match[1]), `${file}: outputs.${name} refers to missing step ${match[1]}`);
    }
  }
  const setup = parsed['.github/actions/setup-runner/action.yml'];
  assert.deepEqual(Object.keys(setup.inputs).sort(), ['architecture', 'swap']);
  assert.deepEqual(Object.keys(setup.outputs).sort(), ['node', 'sccache']);
});

test('local actions run only after checkout and cache paths stay inside the workspace', () => {
  for (const { file, job, step, steps } of allSteps()) {
    if (String(step.uses ?? '').startsWith('./')) {
      const index = steps.indexOf(step);
      assert.ok(
        steps.slice(0, index).some((prior) => String(prior.uses ?? '').startsWith('actions/checkout@')),
        `${file}:${job} uses ${step.uses} before actions/checkout`,
      );
    }
    if (String(step.uses ?? '').startsWith('actions/cache')) {
      assert.doesNotMatch(String(step.with?.path ?? ''), /\.\.\//, `${file}:${job} cache path escapes the workspace`);
    }
  }
});

function seedFixture(workflow, names, { info = {}, newer = [], pins = JSON.stringify(loadPins()) } = {}) {
  const run = {
    id: 90, head_sha: SHA_A, head_branch: 'master', head_repository: { full_name: OWNER },
    display_title: workflow, path: `.github/workflows/${workflow}.yml`,
    event: 'workflow_dispatch', conclusion: 'success', ...info,
  };
  const candidates = [...newer.map(fields => ({ ...run, ...fields })), run];
  return fakeGh({
    runs: { ...Object.fromEntries(candidates.map(row => [row.id, row])), 100: prepareRun() },
    lists: {
      [workflow + '.yml']: candidates.map(row =>
        [row.id, row.head_sha, row.conclusion, row.event, row.path, row.display_title, row.head_branch]),
      'ci.yml': [[42, SHA_B, 'success', 'push', CI_PATH, 'CI']],
    },
    artifacts: { ...Object.fromEntries(candidates.map(row => [row.id, names])), 100: computeReleasePlan().prepare_artifacts },
    pins: { [SHA_A]: pins, [SHA_C]: '{}' },
  });
}

test('Prepare runs each Linux bootstrap, eight stdlib shards and assembly on its own runner chain', () => {
  const jobs = workflow('prepare').jobs;
  for (const platform of ALL_PLATFORMS)
    assert.deepEqual(jobs['native-base-linux-x64'].steps, jobs[`native-base-${platform}`].steps);
  for (const job of ['bootstrap', 'stdlib-shard', 'ci-sdk'])
    assert.deepEqual(jobs[`${job}-x64`].steps, jobs[`${job}-arm64`].steps);

  for (const [arch, platform, flag] of [
    ['x64', 'linux-x64', 'build_ci_sdk'], ['arm64', 'linux-aarch64', 'build_ci_sdk_arm64'],
  ]) {
    const bootstrap = `bootstrap-${arch}`;
    const shards = `stdlib-shard-${arch}`;
    const sdk = jobs[`ci-sdk-${arch}`];
    assert.deepEqual(jobs[bootstrap].needs, ['plan', `native-base-${platform}`]);
    assert.equal(jobs[bootstrap].if, `\${{ !cancelled() && needs.native-base-${platform}.result == 'success' && needs.plan.outputs.${flag} == 'true' }}`);
    assert.deepEqual(jobs[shards].needs, ['plan', bootstrap]);
    assert.equal(jobs[shards].if, `\${{ !cancelled() && needs.${bootstrap}.result == 'success' && needs.${bootstrap}.outputs.final_std_hit != 'true' }}`);
    assert.equal(jobs[shards].strategy.matrix.shard, '${{ fromJSON(needs.plan.outputs.stdlib_shards) }}');
    assert.deepEqual(sdk.needs, ['plan', bootstrap, shards]);
    assert.ok(sdk.if.includes(`needs.${bootstrap}.result == 'success'`));
    assert.ok(sdk.if.includes(`needs.${shards}.result == 'success'`));
    assert.ok(sdk.if.includes(`needs.${bootstrap}.outputs.final_std_hit == 'true' && needs.${shards}.result == 'skipped'`));
    const stages = jobs[bootstrap].steps.filter(step => step.run?.includes('--stage '));
    assert.equal(stages[0].name, 'Build stage 1 compiler (bootstrap with published cjcj seed)');
    assert.match(stages[0].run, /--stage stage1.*--host-sdk \.\.\/seed/);
    assert.match(stages[1].run, /--stage bootstrap-stdlib .*--sdk \.\.\/stage1 /);
    assert.match(stages[2].run, /--stage stage2 .*--std \.\.\/bootstrap-stdlib-rebuild /);
    for (const step of stages.slice(0, 3)) assert.equal(step.if, "steps.sources.outcome == 'success'");
    assert.match(sdk.steps.find(s => s.name === 'Build stage 3').run, /--stage stage3 --incremental --target-dir/);
    assert.match(sdk.steps.find(s => s.name?.includes('Pack incremental stage 3')).run, /pack --pax/);
  }
  for (const platforms of ['all', ...ALL_PLATFORMS, 'windows-x64,linux-x64']) {
    const plan = planPrepare({ platforms });
    assert.equal(Object.hasOwn(plan, 'native_matrix'), false);
    assert.equal(Object.hasOwn(plan, 'build_other'), false);
    assert.deepEqual(plan.stdlib_shards, [1, 2, 3, 4, 5, 6, 7, 8]);
    assert.equal(plan.build_ci_sdk, parsePlatforms(platforms).includes('linux-x64'));
    assert.equal(plan.build_ci_sdk_arm64, parsePlatforms(platforms).includes('linux-aarch64'));
  }
});

test('Prepare restores a packed native base before any native work on a full warm hit', () => {
  const { jobs } = workflow('prepare');
  const steps = jobs['native-base-linux-x64'].steps;
  const byId = id => steps.find(s => s.id === id);
  const key = byId('native_base_key');
  // The packed key is derived from the exact component keys (aliases, so they cannot drift)...
  assert.equal(key.env.LLVM_KEY, byId('llvm_cache').with.key);
  assert.equal(key.env.RUNTIME_KEY, jobs['native-runtime-linux-x64'].steps.find(s => s.id === 'runtime_cache').with.key);
  assert.equal(key.env.CJBIND_KEY, byId('cjbind').with.key);
  assert.equal(workflow('prepare').jobs['llvm-probe-linux-x64'].steps.find(s => s.id === 'llvm_cache').with.key, key.env.LLVM_KEY);
  // ...plus what the component keys ignore but the archive records.
  assert.equal(key.env.EXACT_REFS, '${{ steps.refs.outputs.llvm }}-${{ steps.refs.outputs.runtime }}');
  assert.match(key.env.RECIPE, /hashFiles\('build\/pins\.json'/);
  const output = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'native-base-key-')), 'out');
  const digest = spawnSync('bash', ['-c', key.run], {
    encoding: 'utf8', env: { ...process.env, PLATFORM: 'linux-x64', GITHUB_OUTPUT: output, LLVM_KEY: 'a', RUNTIME_KEY: 'b', CJBIND_KEY: 'c', EXACT_REFS: 'd', RECIPE: 'e' },
  });
  assert.equal(digest.status, 0, digest.stderr);
  const expected = crypto.createHash('sha256').update('a\nb\nc\nd\ne\n').digest('hex');
  assert.equal(fs.readFileSync(output, 'utf8'), `key=native-base-v1-linux-x64-${expected}\n`);
  fs.rmSync(path.dirname(output), { recursive: true, force: true });
  const restore = byId('native_base_cache');
  assert.equal(restore.uses, 'actions/cache/restore@v6.1.0');
  assert.equal(restore.with.key, '${{ steps.native_base_key.outputs.key }}');
  assert.deepEqual(restore.with.path.split('\n'), ['native-base.tar', 'runtime-tests.tar']);
  const save = steps.find(s => s.uses === 'actions/cache/save@v6.1.0');
  assert.deepEqual(save.with, restore.with);
  const gate = "steps.native_base_cache.outputs.cache-hit != 'true'";
  assert.equal(save.if, gate);
  // Every native step after the restore is skipped on a hit, except restores-on-hit,
  // sccache reports of skipped sessions and the artifact uploads.
  const start = steps.indexOf(restore);
  const exempt = s => s === save || s.uses?.startsWith('actions/upload-artifact') ||
    /cache-hit == 'true'|\.outcome == 'success'/.test(s.if ?? '');
  for (const step of steps.slice(start + 1).filter(s => !exempt(s)))
    assert.ok(step.if?.includes(gate), `${step.name ?? step.uses ?? step.id} must skip on a packed hit`);
  const uploads = steps.filter(s => s.uses?.startsWith('actions/upload-artifact'));
  assert.deepEqual(uploads.map(s => s.with.path), ['${{ runner.temp }}/sccache-artifact/sccache.tar', 'runtime-tests.tar', 'native-base.tar']);
  assert.ok(steps.indexOf(save) > steps.findIndex(s => s.name === 'Archive native base'));
});

test('Prepare fans the final stdlib out with the Release package-shard mechanism', () => {
  const text = fs.readFileSync(new URL('../../.github/workflows/prepare.yml', import.meta.url), 'utf8');
  for (const dead of ['--prepare-shards', '--bitcode-shard', '--assemble-shards', 'stdlib-foundation', 'stdlib-bitcode'])
    assert.ok(!text.includes(dead), dead);
  const jobs = workflow('prepare').jobs;
  for (const arch of ['x64', 'arm64']) {
    const shard = jobs[`stdlib-shard-${arch}`];
    const sdk = jobs[`ci-sdk-${arch}`];
    const bootstrap = jobs[`bootstrap-${arch}`];
    // Failures propagate: no best-effort shards, and ci-sdk requires every shard.
    assert.equal(shard['continue-on-error'], undefined);
    assert.equal(shard.strategy['fail-fast'], false);
    assert.equal(shard.env.SHARD, '${{ matrix.shard }}/${{ strategy.job-total }}');
    const names = shard.steps.map(s => s.with?.name).filter(Boolean);
    assert.ok(names.includes('native-base-${{ env.PLATFORM }}'));
    assert.ok(names.includes('prepare-stage2-${{ env.PLATFORM }}'));
    const compile = shard.steps.find(s => /--package-shard "\$SHARD"/.test(s.run ?? ''));
    assert.match(compile.run, /--stage final-stdlib --sources \.\.\/src --runtime \.\.\/base\/runtime --sdk \.\.\/stage2 --include \.\.\/base\/native\/include "\$\{extra\[@\]\}" --package-shard "\$SHARD" --out "\$RUNNER_TEMP\/stdlib-shard"$/m);
    assert.match(compile.run, /extra=\(--local-mode-api\)/);
    assert.match(shard.steps.find(s => s.name === 'Fetch stdlib sources').run, /--repos std,pcre2 --parallel$/);
    const upload = shard.steps.find(s => s.uses?.startsWith('actions/upload-artifact'));
    assert.equal(upload.with.name, 'final-std-shard-${{ env.PLATFORM }}-${{ matrix.shard }}');
    assert.equal(upload.with.path, '${{ runner.temp }}/stdlib-shard');
    assert.equal(upload.with['if-no-files-found'], 'error');
    // ci-sdk merges every slice into one tree, the layout the reuse launcher looks up.
    const download = sdk.steps.find(s => s.with?.pattern);
    assert.equal(download.if, "env.FINAL_STD_HIT != 'true'");
    assert.equal(download['continue-on-error'], undefined);
    assert.deepEqual(download.with, { pattern: 'final-std-shard-${{ env.PLATFORM }}-*', path: '${{ runner.temp }}/stdlib-shards', 'merge-multiple': true });
    const install = sdk.steps.find(s => s.name === 'Install final stdlib').run;
    assert.equal(install.match(/node build\/build-stdlib\.mjs/g).length, 1, 'one final build, never retried');
    assert.match(install, /\[\[ "\$FINAL_STD_HIT" == true \]\] \|\| extra\+=\(--package-shards "\$RUNNER_TEMP\/stdlib-shards"\)/);
    // A warm final-std hit still skips every shard runner.
    assert.equal(shard.if, `\${{ !cancelled() && needs.bootstrap-${arch}.result == 'success' && needs.bootstrap-${arch}.outputs.final_std_hit != 'true' }}`);
    assert.ok(!bootstrap.steps.some(s => s.uses?.startsWith('actions/upload-artifact') && /stdlib/.test(s.with.name)));
    const report = bootstrap.steps.find(s => s.with?.mode === 'report');
    assert.equal(report.with['require-requests'], "${{ job.status == 'success' && steps.sources.outcome == 'success' }}");
  }
});

test('Prepare caches exact native, stage 2 and final stdlib inputs', () => {
  const jobs = workflow('prepare').jobs;
  const native = jobs['native-base-linux-x64'].steps;
  const runtime = jobs['native-runtime-linux-x64'].steps;
  const bootstrap = jobs['bootstrap-x64'].steps;
  const sdk = jobs['ci-sdk-x64'].steps;
  for (const [steps, id, dir, inputs] of [
    [native, 'llvm_cache', 'llvm-native', ['env.PLATFORM', 'refs.outputs.llvm', 'pin_hash.outputs.llvm', 'build/build-llvm.mjs', 'runtime_shim/cjselfhost_llvmshim.cpp', 'runtime_shim/third_party/mimalloc/**']],
    [runtime, 'runtime_cache', 'runtime-native', ['env.PLATFORM', 'pin_hash.outputs.runtime_core', 'build/build-runtime.mjs']],
  ]) {
    const cache = steps.find(step => step.id === id);
    assert.equal(cache.uses, id === 'llvm_cache' || id === 'runtime_cache' ? 'actions/cache/restore@v6.1.0' : 'actions/cache@v6.1.0');
    assert.equal(cache.with.path, dir + '-cache');
    assert.equal(cache.with['restore-keys'], undefined);
    assert.ok(cache.with.key.startsWith(`${dir}-${id === 'llvm_cache' ? 'v6' : 'v5-seed-0.0.7'}-`), cache.with.key);
    // Surgical keys must NOT hash the monolithic build/pins.json file.
    assert.ok(!cache.with.key.includes('build/pins.json'), `${id} must not hash monolithic build/pins.json`);
    for (const input of [...inputs, 'hashFiles(', 'build/common.mjs']) assert.ok(cache.with.key.includes(input), input);
    if (id === 'runtime_cache') assert.ok(cache.with.key.includes('build/lib/**'));
    if (id === 'llvm_cache') {
      // Only build-llvm.mjs's real transitive imports. budget.mjs only sets parallelism,
      // so retuning it (or other CI scheduling code) must never cold-start every LLVM cache.
      assert.ok(!cache.with.key.includes('build/lib/**'), 'llvm key must not glob build/lib');
      assert.ok(!cache.with.key.includes('budget.mjs'), 'llvm key must not hash budget.mjs');
      for (const file of ['darwin-cross', 'download', 'elf-glibc', 'environment', 'llvm-shards', 'platforms', 'sdk-install', 'windows-cross'])
        assert.ok(cache.with.key.includes('build/lib/' + file + '.mjs'), file);
    }
  }
  const stage2 = bootstrap.find(s => s.id === 'stage2_cache');
  assert.equal(stage2.if, "env.BOOTSTRAP_MODE == 'full'");
  assert.equal(stage2.with.path, 'stage2.tar');
  for (const input of ['env.PLATFORM', 'github.sha', 'steps.base.outputs.refs', 'env.VERSION'])
    assert.ok(stage2.with.key.includes(input));
  assert.equal(bootstrap.find(s => s.id === 'sources').if,
    "env.BOOTSTRAP_MODE == 'full' && steps.stage2_cache.outputs.cache-hit != 'true'");
  const probe = bootstrap.find(s => s.id === 'final_std_cache');
  assert.equal(probe.with['lookup-only'], true);
  assert.equal(probe.with.key, '${{ steps.final_std_key.outputs.key }}');
  assert.equal(probe.with.path, sdk.find(s => s.id === 'final_std_cache').with.path);
  // No shared native stdlib prerequisite build: the shards configure and compile packages themselves.
  assert.ok(!bootstrap.some(s => /build-stdlib\.mjs/.test(s.run ?? '') && /final-stdlib/.test(s.run)));
  const archive = sdk.find(s => s.name?.startsWith('Archive host SDK core'));
  assert.match(archive.run, /\.host\/compiler\.ref/);
  assert.match(archive.run, /\.host\/version/);
  // Legacy runtime.ref metadata does not affect the LLVM or seed runtime binaries.
  for (const [steps, id] of [[native, 'llvm_cache'], [runtime, 'runtime_cache']]) {
    const key = steps.find(s => s.id === id).with.key;
    assert.ok(!/refs\.outputs\.runtime }}/.test(key) && !/pin_hash\.outputs\.runtime }}/.test(key), key);
  }
  assert.equal(native.find(s => s.id === 'llvm_cache').if, "steps.native_base_cache.outputs.cache-hit != 'true'");
  assert.equal(native.find(s => s.name === 'Stage built LLVM for caching'), undefined);
  assert.equal(native.find(s => s.name === 'Stage built runtime for caching'), undefined);
  const refs = native.find(s => s.id === 'refs');
  assert.match(refs.run, /node build\/ci\.mjs source-keys --llvm-ref "\$LLVM_COMMIT" --runtime-ref "\$RUNTIME_REF"/);
  assert.doesNotMatch(refs.run, /--repos/);
  const packedCacheIdx = native.findIndex(s => s.id === 'native_base_cache');
  const llvmCacheIdx = native.findIndex(s => s.id === 'llvm_cache');
  const provenanceStep = native.find(s => s.name === 'Record source provenance refs');
  const fetchLlvmStep = native.find(s => s.name === 'Fetch LLVM build sources');
  assert.ok(provenanceStep && fetchLlvmStep);
  assert.ok(native.indexOf(refs) < packedCacheIdx && packedCacheIdx < native.indexOf(provenanceStep));
  assert.ok(llvmCacheIdx < native.indexOf(fetchLlvmStep));
  assert.equal(provenanceStep.if, "steps.native_base_cache.outputs.cache-hit != 'true'");
  assert.equal(provenanceStep.env.RUNTIME_COMMIT, '${{ steps.refs.outputs.runtime }}');
  assert.match(provenanceStep.run, /"\$RUNTIME_COMMIT" > \.\.\/base\/runtime\.ref/);
  assert.equal(fetchLlvmStep.if, "steps.native_base_cache.outputs.cache-hit != 'true' && steps.llvm_cache.outputs.cache-hit != 'true'");
  assert.match(fetchLlvmStep.run, /--repos llvm\b/);
  assert.doesNotMatch(fetchLlvmStep.run, /\b(compiler|bounds|flatbuffers)\b/);
  assert.match(fetchLlvmStep.run, /git -C \.\.\/sources\/llvm rev-parse HEAD > \.\.\/base\/llvm\.ref/);
  assert.match(native.find(s => s.id === 'pin_hash').run, /--components llvm,runtime_core /);
});

test('Prepare fingerprints the compiler bytes and ABI files and fails on a missing compiler',
  { skip: process.platform !== 'linux' }, t => {
    const root = tmp('prepare-final-std-');
    t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    for (const dir of ['checkout', 'stage2/bin', 'stage2/lib', 'stage2/runtime/lib', 'stage2/modules', 'stage2/include', 'stage2/schema', 'stage2/third_party/flatbuffers', 'base/runtime', 'base/native/include'])
      fs.mkdirSync(path.join(root, dir), { recursive: true });
    const compiler = path.join(root, 'stage2/bin/cjc');
    const runtime = path.join(root, 'base/runtime/runtime.so');
    const output = path.join(root, 'output');
    const script = workflow('prepare').jobs['bootstrap-x64'].steps.find(s => s.id === 'final_std_key').run;
    const run = () => spawnSync('bash', ['-eo', 'pipefail', '-c', script], {
      cwd: path.join(root, 'checkout'), env: { ...process.env, GITHUB_OUTPUT: output }, encoding: 'utf8',
    });
    const fingerprint = () => {
      fs.writeFileSync(output, '');
      const result = run();
      assert.equal(result.status, 0, result.stderr);
      return Object.fromEntries(fs.readFileSync(output, 'utf8').trim().split('\n').map(line => line.split('=')));
    };
    fs.writeFileSync(compiler, 'stage2');
    fs.writeFileSync(runtime, 'runtime');
    const first = fingerprint();
    assert.match(first.key, /-[a-f0-9]{64}-/);
    assert.deepEqual(fingerprint(), first);
    fs.writeFileSync(compiler, 'stage2 changed');
    const second = fingerprint();
    assert.notEqual(second.key, first.key);
    fs.writeFileSync(runtime, 'runtime changed');
    assert.notEqual(fingerprint().key, second.key);
    fs.rmSync(compiler);
    assert.equal(run().status, 1);
  });

test('Prepare reuses runnable seed cjpm only with matching build inputs and rolls back a failed probe', t => {
  const steps = workflow('prepare').jobs['ci-sdk-x64'].steps;
  const seed = steps.find(s => s.id === 'seed_cjpm');
  const fallback = steps.find(s => s.run?.includes('build-extras.mjs --only cjpm'));
  assert.ok(steps.indexOf(seed) < steps.indexOf(fallback));
  assert.equal(seed.if, "env.BOOTSTRAP_MODE == 'seed' && needs.plan.outputs.runtime_ref == '' && needs.plan.outputs.llvm_ref == ''");
  assert.equal(workflow('prepare').jobs['ci-sdk-x64'].env.SEED_SHA, '${{ fromJSON(needs.plan.outputs.seed).sha }}');
  assert.equal(fallback.if, "steps.seed_cjpm.outputs.reused != 'true'");
  assert.match(fallback.run, /--repos tools,stdx/);
  assert.match(fallback.run, /--sdk \.\.\/host-sdk --host-sdk \.\.\/base\/host\b/);

  const dir = tmp('prepare-cjpm-');
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const cwd = dir + '/checkout';
  const tools = dir + '/stage2/tools';
  const dest = dir + '/host-sdk/tools';
  const inputs = ['pins.json', 'common.mjs', 'lib/sdk-install.mjs', 'build-extras.mjs', 'extras/components.mjs', 'build-runtime.mjs', 'build-stdlib.mjs'];
  fs.mkdirSync(cwd + '/build/extras', { recursive: true });
  fs.mkdirSync(cwd + '/build/lib', { recursive: true });
  for (const file of inputs) fs.writeFileSync(cwd + '/build/' + file, 'seed');
  const git = (...args) => execFileSync('git', args, { cwd, encoding: 'utf8' }).trim();
  git('init', '-q');
  git('add', 'build');
  git('-c', 'user.name=fixture', '-c', 'user.email=test@example.org', 'commit', '-qm', 'seed');
  const sha = git('rev-parse', 'HEAD');
  for (const sub of ['bin', 'config', 'lib', 'share']) fs.mkdirSync(tools + '/' + sub, { recursive: true });
  fs.mkdirSync(dest + '/lib', { recursive: true });
  fs.writeFileSync(dest + '/lib/existing', 'stage3');
  const output = dir + '/out';
  function stage() {
    fs.writeFileSync(output, '');
    execFileSync('bash', ['-eo', 'pipefail', '-c', seed.run], {
      cwd, env: { ...process.env, SEED_SHA: sha, GITHUB_OUTPUT: output },
    });
    return fs.readFileSync(output, 'utf8').trim();
  }
  fs.writeFileSync(tools + '/bin/cjpm', '#!/bin/bash\nexit 1\n', { mode: 0o755 });
  assert.equal(stage(), '');
  fs.writeFileSync(tools + '/config/cangjie-repo.toml', 'configuration');
  fs.writeFileSync(tools + '/lib/existing', 'stale-seed');
  fs.writeFileSync(tools + '/lib/stale', 'stale-library');
  fs.writeFileSync(tools + '/share/data', 'data');
  assert.equal(stage(), '');
  assert.equal(fs.readFileSync(dest + '/lib/existing', 'utf8'), 'stage3');
  assert.equal(fs.existsSync(dest + '/bin/cjpm'), false);
  fs.writeFileSync(tools + '/bin/cjpm', `#!/bin/bash
[[ "$1" == --version && "$CANGJIE_HOME" == "$(realpath ../host-sdk)" && -s "$CANGJIE_HOME/tools/config/cangjie-repo.toml" &&
   "$(cat "$CANGJIE_HOME/tools/lib/existing")" == stage3 && ! -e "$CANGJIE_HOME/tools/lib/stale" ]]
`, { mode: 0o755 });
  for (const file of inputs) {
    fs.writeFileSync(cwd + '/build/' + file, 'changed');
    assert.equal(stage(), '', file);
    fs.writeFileSync(cwd + '/build/' + file, 'seed');
  }
  assert.equal(stage(), 'reused=true');
  assert.equal(fs.readFileSync(dest + '/lib/existing', 'utf8'), 'stage3');
  assert.equal(fs.existsSync(dest + '/lib/stale'), false);
});

test('Prepare auto and required seeds select a pins-matching prior run, full bypasses discovery', () => {
  const name = 'ci-sdk-linux-x64';
  const gh = seedFixture('prepare', [name]);
  for (const bootstrapMode of ['auto', 'seed']) {
    const plan = resolvePreparePlan(planPrepare({ bootstrapMode }), { repo: OWNER, gh });
    assert.equal(plan.bootstrap_mode, 'seed');
    assert.equal(plan.seed.sha, SHA_A);
    assert.equal(plan.seed.runId, '90');
  }
  const none = { repo: OWNER, gh: fakeGh() };
  assert.equal(resolvePreparePlan(planPrepare(), none).bootstrap_mode, 'full');
  assert.throws(() => resolvePreparePlan(planPrepare({ bootstrapMode: 'seed' }), none), /no eligible/);
  for (const inputs of [{ bootstrapMode: 'full' }, { platforms: 'darwin-x64' }])
    assert.equal(resolvePreparePlan(planPrepare(inputs), { gh: assert.fail }).seed, null);
  assert.throws(() => planPrepare({ bootstrapMode: 'fast' }), /invalid prepare bootstrap/);
  const override = seedFixture('prepare', [name], { info: { display_title: 'Prepare [override: llvm=...]' } });
  assert.equal(resolvePreparePlan(planPrepare(), { repo: OWNER, gh: override }).seed, null);
});

test('Prepare native_only skips the seed scan and every CI SDK job but keeps the native bases', () => {
  for (const bootstrapMode of ['auto', 'seed', 'full']) {
    const plan = resolvePreparePlan(planPrepare({ nativeOnly: 'true', bootstrapMode }), { repo: OWNER, gh: assert.fail });
    assert.deepEqual([plan.build_ci_sdk, plan.build_ci_sdk_arm64], [false, false]);
    assert.deepEqual([plan.bootstrap_mode, plan.seed, plan.bootstrap_mode_arm64, plan.seed_arm64], ['full', null, 'full', null]);
    for (const platform of ALL_PLATFORMS) assert.equal(plan[`build_${platform.replaceAll('-', '_')}`], true, platform);
  }
  const one = planPrepare({ nativeOnly: 'true', platforms: 'linux-aarch64' });
  assert.deepEqual([one.build_linux_x64, one.build_linux_aarch64, one.build_windows_x64], [false, true, false]);
  for (const nativeOnly of [undefined, '', 'false', false]) assert.equal(planPrepare({ nativeOnly }).build_ci_sdk, true);
  assert.throws(() => planPrepare({ nativeOnly: 'yes' }), /invalid native_only 'yes'/);

  const dir = tmp('ci-native-only-');
  try {
    const output = path.join(dir, 'out');
    const result = cli(['plan-prepare', '--github-output', output], { INPUT_NATIVE_ONLY: 'true', INPUT_BOOTSTRAP_MODE: 'seed' });
    assert.equal(result.status, 0, result.stderr);
    const lines = fs.readFileSync(output, 'utf8').split('\n');
    for (const line of ['native_only=true', 'build_linux_x64=true', 'build_linux_aarch64=true', 'build_ci_sdk=false', 'build_ci_sdk_arm64=false', 'seed=null'])
      assert.ok(lines.includes(line), line);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }

  const { jobs } = workflow('prepare');
  const input = dispatchInputs('prepare').native_only;
  assert.deepEqual([input.type, input.default], ['boolean', false]);
  assert.equal(jobs.plan.steps.find(s => s.id === 'plan').env.INPUT_NATIVE_ONLY, '${{ inputs.native_only }}');
  // Only the CI SDK lane reads build_ci_sdk*, so clearing it cannot drop a native base.
  for (const [name, job] of Object.entries(jobs)) {
    const lane = /^(bootstrap|stdlib-shard|ci-sdk)-/.test(name);
    if (/build_ci_sdk/.test(String(job.if))) assert.ok(lane, name);
    if (/^bootstrap-/.test(name)) assert.match(job.if, /build_ci_sdk/);
    if (/^(native-base|native-runtime|llvm-probe|llvm-shard)-linux-/.test(name)) {
      const platform = name.slice(name.indexOf('linux-')).replaceAll('-', '_');
      assert.ok(job.if.includes(`needs.plan.outputs.build_${platform} == 'true'`), name);
    }
  }
  for (const id of ['build_linux_x64', 'build_linux_aarch64', 'llvm_commit'])
    assert.equal(jobs.plan.outputs[id], `\${{ steps.plan.outputs.${id} }}`);
});

test('Prepare stages the published seed runtime beside the LLVM shards', () => {
  const { jobs } = workflow('prepare');
  const gate = "steps.native_base_cache.outputs.cache-hit != 'true'";
  const at = (steps, predicate) => steps.findIndex(predicate);
  const runs = (steps, text) => at(steps, s => s.run?.includes(text));
  const isUpload = s => s.uses?.startsWith('actions/upload-artifact');
  for (const platform of ALL_PLATFORMS) {
    const runtime = jobs[`native-runtime-${platform}`];
    const base = jobs[`native-base-${platform}`];
    const darwin = platform.startsWith('darwin-');
    assert.deepEqual(runtime.needs, darwin ? ['plan', 'apple-sdks-probe', 'apple-sdks-pack'] : ['plan'], platform);
    assert.equal(runtime['runs-on'], base['runs-on'], platform);
    assert.equal(runtime.env.PLATFORM, platform);
    assert.equal(runtime['continue-on-error'], undefined);
    assert.ok(base.needs.includes(`native-runtime-${platform}`) && base.needs.includes(`llvm-shard-${platform}`), platform);
    // !cancelled() drops the implicit success(): a failed runtime must skip the LLVM build, not start it.
    assert.ok(base.if.includes(` && needs.native-runtime-${platform}.result == 'success'`), `native-base-${platform} must require its runtime`);

    // native-runtime: the same packed-base key as native-base, looked up without a download.
    const steps = runtime.steps;
    assert.deepEqual(steps, jobs['native-runtime-linux-x64'].steps);
    assert.deepEqual(steps.find(s => s.id === 'native_base_key'), base.steps.find(s => s.id === 'native_base_key'));
    const lookup = at(steps, s => s.id === 'native_base_cache');
    assert.deepEqual(steps[lookup].with, { ...base.steps.find(s => s.id === 'native_base_cache').with, 'lookup-only': true });
    for (const step of steps.slice(lookup + 1).filter(s => !/cache-hit == 'true'|\.outcome == 'success'/.test(s.if ?? '')))
      assert.ok(step.if?.includes(gate), `${step.name ?? step.uses} must skip on a packed hit`);
    const build = at(steps, s => s.name === 'Stage the published cjcj seed runtime');
    assert.ok(build >= 0);
    assert.ok(lookup < build);
    assert.equal(runs(steps, 'build/build-runtime.mjs'), -1);
    assert.equal(runs(steps, 'unpack-apple-sdks'), -1);
    assert.match(steps[build].run, /fetch-release-seed --version 0\.0\.7 --platforms "\$PLATFORM".*\n.*unpack-sdk .*release-sdk\.zip".*\n.*stage-seed-runtime --platform "\$PLATFORM" --sdk \.\.\/seed --dir \.\.\/base\/runtime$/);
    const language = steps[runs(steps, '--archive runtime-tests.tar')];
    assert.match(language.run, /sources --repos cjcjRuntime --out \.\.\/sources$/m);
    assert.ok(language.run.includes('cp ../sources/cjcj-runtime/tests/gc_unit/{finalizer_trigger,phase_entry_major}.cj ../language/'));
    assert.match(language.run, /pack --archive runtime-tests\.tar --dir \.\.\/language$/);
    assert.equal(language.if, "startsWith(env.PLATFORM, 'linux-') && " + gate);
    assert.match(steps[runs(steps, '--archive native-runtime.tar')].run, /pack .*--dir \.\.\/base\/runtime$/);
    const uploads = steps.filter(isUpload);
    assert.deepEqual(uploads.map(s => s.with.name), ['native-runtime-${{ env.PLATFORM }}']);
    assert.deepEqual(uploads[0].with.path.split('\n'), ['native-runtime.tar', 'runtime-tests.tar']);

    // native-base: no runtime build; stage the artifact before LLVM, so a missing one fails before that build.
    assert.equal(runs(base.steps, 'build/build-runtime.mjs'), -1, platform);
    const download = at(base.steps, s => s.with?.name === 'native-runtime-${{ env.PLATFORM }}');
    const stage = runs(base.steps, 'unpack --archive native-runtime.tar --dir ../base/runtime');
    const pack = runs(base.steps, '--archive native-base.tar');
    assert.ok(base.steps[download].uses.startsWith('actions/download-artifact'));
    assert.deepEqual([base.steps[download].if, base.steps[stage].if], [gate, gate]);
    const tests = at(base.steps, s => s.with?.name === 'runtime-tests-${{ env.PLATFORM }}');
    const llvm = runs(base.steps, 'build/build-llvm.mjs');
    assert.ok(download < stage && stage < llvm && llvm < pack && stage < tests, platform);
    // Release consumes this artifact, so a packed-cache hit must publish it as well.
    assert.equal(base.steps[tests].if, "startsWith(env.PLATFORM, 'linux-')");
  }
});

test('workflows preserve runtime.ref metadata without fetching the legacy runtime', () => {
  const { jobs } = workflow('prepare');
  const refs = jobs['llvm-probe-linux-x64'].steps.find(s => s.id === 'refs');
  assert.doesNotMatch(refs.run, /--repos/);
  assert.equal(refs.env.LLVM_COMMIT, '${{ needs.plan.outputs.llvm_commit }}');
  assert.equal(refs.env.RUNTIME_REF, '${{ needs.plan.outputs.runtime_ref }}');
  for (const platform of ALL_PLATFORMS) {
    for (const lane of ['llvm-probe', 'native-runtime', 'native-base'])
      assert.deepEqual(jobs[lane + '-' + platform].steps.find(s => s.id === 'refs'), refs);
  }
  for (const { file, job, step } of allSteps())
    assert.doesNotMatch(step.run ?? '', /--repos(?:\s+|=)["']?(?:\w+,)*runtime\b/, `${file}: ${job}`);
});

test('native source keys resolve exact pins and overrides without a checkout', () => {
  const { repos } = loadPins();
  for (const runtime of ['', SHA_C]) {
    const result = cli(['source-keys', '--llvm-ref', SHA_A, '--runtime-ref', runtime]);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, `llvm=${SHA_A}\nruntime=${runtime || repos.runtime.sha}\n`);
  }
  assert.notEqual(cli(['source-keys', '--runtime-ref', 'master']).status, 0);
});

test('Prepare budgets LLVM shards to the 20-runner cap and uses eight stdlib shards per Linux SDK', () => {
  const { jobs } = workflow('prepare');
  const eight = [1, 2, 3, 4, 5, 6, 7, 8];
  for (const platform of ALL_PLATFORMS) {
    assert.equal(jobs[`llvm-shard-${platform}`].strategy.matrix.shard, '${{ fromJSON(needs.plan.outputs.llvm_shards) }}', platform);
  }
  assert.deepEqual(planPrepare().llvm_shards, [1, 2, 3, 4]);
  assert.deepEqual(planPrepare({ platforms: 'darwin-x64' }).llvm_shards, eight);
  assert.deepEqual(planPrepare().stdlib_shards, eight);
  for (const arch of ['x64', 'arm64'])
    assert.equal(jobs[`stdlib-shard-${arch}`].strategy.matrix.shard, '${{ fromJSON(needs.plan.outputs.stdlib_shards) }}');
});

test('seed discovery skips ineligible runs and fails closed on invalid explicit provenance', () => {
  const options = { repo: OWNER, workflow: 'release', requiredArtifacts: RELEASE_SEEDS };
  for (const fixture of [
    { info: { path: CI_PATH } }, { info: { conclusion: 'failure' } },
    { info: { head_branch: 'feature' } }, { info: { head_repository: { full_name: 'other/fork' } } },
    { info: { head_sha: 'bad' } }, { info: { event: 'pull_request' } },
    { names: RELEASE_SEEDS.slice(1) }, { pins: '{}' },
  ]) {
    const gh = seedFixture('release', fixture.names ?? RELEASE_SEEDS, fixture);
    assert.equal(resolveSeedRun({ ...options, gh }), null);
    assert.throws(() => resolveSeedRun({ ...options, gh, requested: '90' }), /prior green master/);
  }
  const gh = seedFixture('release', RELEASE_SEEDS);
  for (const currentRunId of ['89', '90'])
    assert.equal(resolveSeedRun({ ...options, currentRunId, gh }), null);
  assert.throws(() => resolveSeedRun({ ...options, gh: () => { throw Error('API failure'); } }), /API failure/);
});

test('Release skips other pins, fast builds, resumes, subsets and overrides', () => {
  const options = { repo: OWNER, workflow: 'release', requiredArtifacts: RELEASE_SEEDS };
  const newer = [{ id: 91, head_sha: SHA_C }];
  for (const tag of ['[fast]', '[resume: enabled]', '[subset: platforms]', '[override: prepare]', '[override: seed]']) {
    assert.ok(workflow('release')['run-name'].includes(tag));
    newer.push({ id: 92 + newer.length, display_title: 'Release ' + tag });
  }
  const gh = seedFixture('release', RELEASE_SEEDS, { newer });
  assert.deepEqual(resolveSeedRun({ ...options, gh }), { runId: '90', sha: SHA_A });
  for (const { id } of newer)
    assert.throws(() => resolveSeedRun({ ...options, gh, requested: String(id) }), /prior green master/);
});

test('seed downloads use the selected run and the repository token', () => {
  for (const [file, job, name, run] of [
    ['prepare', 'bootstrap-x64', 'ci-sdk-${{ env.PLATFORM }}', 'env.SEED_RUN_ID'],
    ['prepare', 'bootstrap-arm64', 'ci-sdk-${{ env.PLATFORM }}', 'env.SEED_RUN_ID'],
  ]) {
    const doc = workflow(file);
    assert.equal(doc.permissions.actions, 'read');
    const step = doc.jobs[job].steps.find(s => s.uses === 'actions/download-artifact@v8.0.2' && s.with.name === name);
    assert.equal(step.if, "env.BOOTSTRAP_MODE == 'seed'");
    assert.equal(step.with['github-token'], '${{ github.token }}');
    assert.equal(step.with['run-id'], '${{ ' + run + ' }}');
  }
  const release = workflow('release');
  assert.equal(release.permissions.actions, 'read');
  for (const [name, seedExpr] of [
    ['host-sdk-linux-x64', "'linux-x64'"],
    ['host-sdk-linux-aarch64', "'linux-aarch64'"],
    ['host-sdk-windows-x64', "'linux-x64'"],
    ['host-sdk-core-darwin', 'matrix.seed_platform'],
  ]) {
    const job = release.jobs[name];
    assert.match(job.with.sdk_artifact, new RegExp(`format\\('\\{0\\}\\{1\\}', needs\\.plan\\.outputs\\.core_input_artifact_prefix, ${seedExpr.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\)`), name);
    assert.match(job.with.sdk_run_id, /needs\.plan\.outputs\.core_input_run_id \|\| github\.run_id/, name);
  }
  for (const job of Object.entries(workflow('release-host-sdk').jobs)
    .filter(([, job]) => job.needs).map(([, job]) => job)) {
    const sdk = job.steps.find(s => s.env?.ARTIFACTS === '${{ inputs.sdk_run_id }} ${{ inputs.sdk_artifact }}');
    assert.ok(sdk, 'parallel sdk download-start step');
    assert.equal(sdk.env.GH_TOKEN, '${{ github.token }}');
    assert.equal(sdk.run, 'node build/ci.mjs download-start --name sdk');
    assert.ok(job.steps.some(s => s.run?.includes('node build/ci.mjs download-wait --name sdk')));
  }
});

test('all seed publish modes consume only the two old Linux compilers and rebuild every target', () => {
  const gh = seedFixture('release', RELEASE_SEEDS);
  for (const mode of Object.keys(RELEASE_MODES).filter(mode => mode.startsWith('publish-'))) {
    for (const seedRunId of ['', '90']) {
      const inputs = { mode, seedRunId, prepareRunId: '100' };
      const plan = resolveReleasePlan(inputs, { repo: OWNER, sha: SHA_B, gh });
      assert.equal(plan.ci_run_id, '42');
      assert.equal(plan.bootstrap_mode, 'seed');
      assert.equal(plan.incremental, false);
      assert.equal(plan.run_stage2, false);
      assert.equal(plan.core_input_run_id, '90');
      assert.deepEqual([plan.linux_sdk_artifact, plan.linux_sdk_run_id], ['host-sdk-linux-x64', '90']);
      assert.deepEqual(plan.core_matrix.include, CORE_HOSTS);
      assert.deepEqual(plan.extras_matrix.include, EXTRAS_HOSTS);
      assert.deepEqual(
        plan.cross_matrix.include,
        CROSS_STD_BUILDS.flatMap((build) => build.targets.map((target) => ({ ...build, targets: [target] }))),
      );
      assert.equal(plan.cross_stage2_artifact_prefix, 'host-sdk-core-');
      assert.equal(plan.cross_stage2_run_id, '');
      assert.deepEqual(plan.required_artifacts['90'], [...RELEASE_SEEDS].sort());
      assert.ok(Object.values(plan.cross_run_ids).every(id => id === ''));
      assert.deepEqual(plan.package_matrix, computeReleasePlan({ bootstrap: 'full' }).package_matrix);
      assert.match(formatGithubOutputs(plan), /^seed_run_id=90$/m);
      assert.throws(() => resolveReleasePlan(inputs, { repo: OWNER, sha: SHA_C, gh }), /no successful CI/);
    }
  }
  const release = workflow('release').jobs;
  for (const pkgJob of ['package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64']) {
    assert.match(release[pkgJob].steps.find(s => s.run?.includes('package-sdk.mjs')).run, /--verify-relocated/, pkgJob);
  }
  // Linux cannot run the relocated Darwin SDKs: smoke-darwin-{arm64,x64} do, and publishing requires both.
  assert.doesNotMatch(release['package-darwin'].steps.find(s => s.run?.includes('package-sdk.mjs')).run, /--verify-relocated/);
  for (const job of [
    'package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64',
    'package-darwin-native', 'package-darwin', 'package-darwin-x64', 'smoke-darwin-arm64', 'smoke-darwin-x64',
  ]) {
    assert.ok(release.publish.needs.includes(job), job);
    assert.match(release.publish.if, new RegExp(`needs\\.${job}\\.result == 'success'`), job);
  }
});

test('Cross-built hosts stage verified Linux tools before final std and stage 3', () => {
  const inputs = { platforms: 'windows-x64', seedRunId: '90' };
  const plan = computeReleasePlan({ ...inputs, prepareRunId: '100' });
  assert.deepEqual(plan.required_artifacts['100'], ['native-base-linux-x64', 'native-base-windows-x64']);
  assert.deepEqual(computeReleasePlan(inputs).prepare_artifacts, plan.required_artifacts['100']);
  assert.deepEqual(plan.core_matrix.include.map(row => row.seed_platform), ['linux-x64']);
  assert.deepEqual(workflow('release').jobs['host-sdk-windows-x64'].needs, ['plan', 'stage2-linux']);
  const jobs = workflow('release-host-sdk').jobs;
  for (const [job, builds] of [['stdlib-shard', ['Build final stdlib shard']], ['host-sdk-core', ['Build final std', 'Build stage 3']]]) {
    const { steps } = jobs[job];
    const download = steps.find(step => step.env?.ARTIFACTS === '${{ inputs.prepare_run_id }} native-base-linux-x64');
    assert.equal(download.if, "(inputs.bootstrap_mode == 'seed' || inputs.incremental) && inputs.platform != inputs.seed_platform");
    assert.equal(download.env.GH_TOKEN, '${{ github.token }}');
    assert.equal(download.run, 'node build/ci.mjs download-start --name linux-base --dir "$RUNNER_TEMP/linux-base"');
    const stage = steps.find(step => step.run?.includes('--native "$RUNNER_TEMP/linux-base/native"'));
    assert.equal(stage.if, download.if);
    assert.deepEqual(stage.run.split('\n'), [
      'node build/ci.mjs download-wait --name linux-base',
      'node build/ci.mjs unpack-base --archive "$RUNNER_TEMP/linux-base/native-base.tar" --dir "$RUNNER_TEMP/linux-base" --verify',
      'node build/ci.mjs native-seed --dir ../stage2 --native "$RUNNER_TEMP/linux-base/native" --platform linux-x64',
      '[[ ! -d "$RUNNER_TEMP/linux-base/host" ]] || mv "$RUNNER_TEMP/linux-base/host" ../linux-host',
      'rm -rf "$RUNNER_TEMP/linux-base"',
    ]);
    assert.ok(steps.indexOf(download) < steps.indexOf(stage));
    for (const name of builds) assert.ok(steps.indexOf(stage) < steps.findIndex(step => step.name === name));
  }
});

test('Intel-only builds consume a Linux SDK without a current core', () => {
  const inputs = { platforms: 'darwin-x64', prepareRunId: '100' };
  const plan = computeReleasePlan({ ...inputs, seedRunId: '90' });
  assert.deepEqual(plan.required_artifacts['100'], ['native-base-darwin-x64', 'native-base-linux-x64']);
  assert.deepEqual(plan.required_artifacts['90'], ['host-sdk-linux-x64']);
  assert.deepEqual(plan.core_matrix.include, []);
  assert.equal(plan.run_extras, false);
  assert.equal(plan.run_stage2, false);
  for (const [resume, artifact] of [['stage2=22', 'stage2-sdk-linux-x64'], ['core=22', 'host-sdk-core-linux-x64']]) {
    const resumed = computeReleasePlan({ ...inputs, resume });
    assert.equal(resumed.run_core, false);
    assert.deepEqual([resumed.linux_sdk_artifact, resumed.linux_sdk_run_id], [artifact, '22']);
    assert.ok(resumed.required_artifacts['22'].includes(artifact));
    // resume=core reuses the previous Intel core and rebuilds only the Intel extras.
    assert.equal(resumed.run_extras_darwin_x64, true);
    assert.equal(resumed.run_darwin_x64, resume.startsWith('stage2='));
  }
  const jobs = workflow('release').jobs;
  const intel = jobs['host-sdk-darwin-x64'];
  assert.deepEqual(intel.needs, ['plan', 'stage2-linux', 'apple-sdks-probe', 'apple-sdks-pack']);
  const core = workflow('release-host-sdk').jobs['host-sdk-core'];
  assert.equal(core.steps.find(step => step.run?.includes('unpack-sdk')).if, undefined);
  assert.equal(core.steps.find(step => step.run?.includes('build-extras.mjs')), undefined);
  for (const [half, only] of [['stdx', '--only stdx'], ['tools', '--only stdx,tools --stdx-subset minimal']]) {
    const build = jobs[`host-sdk-extras-${half}-darwin-x64`].steps.find(step => step.run?.includes('build-extras.mjs'));
    assert.ok(build.run.includes(`build-extras.mjs ${only} --platform "$PLATFORM" `), half);
    assert.match(build.run, /--host-sdk \.\.\/linux-sdk/);
  }
});

test('Release validates seed selectors and refuses to emit unresolved seed plans', () => {
  for (const inputs of [
    { bootstrap: 'fast' }, { bootstrap: 'auto' }, { bootstrap: '' }, { seedRunId: 'latest' },
    { seedRunId: '0' }, { bootstrap: 'full', seedRunId: '90' },
    { seedRunId: '90', resume: 'stage2=1' }, { mode: 'fast', bootstrap: 'full', resume: 'seed=1' },
  ]) assert.throws(() => computeReleasePlan(inputs), /bootstrap|seed_run_id/);
  assert.throws(() => formatGithubOutputs(computeReleasePlan({ prepareRunId: '100' })), /unresolved seed/);
  const gh = fakeGh({ runs: { 100: prepareRun() }, artifacts: { 100: computeReleasePlan().prepare_artifacts } });
  for (const bootstrap of ['seed', 'full']) {
    const plan = resolveReleasePlan({ bootstrap, prepareRunId: '100' }, { repo: OWNER, gh });
    assert.equal(plan.bootstrap_mode, 'full');
    assert.equal(plan.run_stage2, true);
    assert.equal(plan.seed, null);
  }
  assert.equal(gh.calls.filter(args => args.some(arg => arg.includes('release.yml'))).length, 1);
});

test('native seed uses the selected AST, schema and tools and verifies object generation', t => {
  const root = tmp('native-seed-');
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const sdk = path.join(root, 'seed');
  const native = path.join(root, 'native');
  const put = (file, text) => {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, text, { mode: 0o755 });
  };
  const compiler = path.join(sdk, 'bin/cjc');
  put(compiler, `#!/bin/sh
set -eu
if [ "$1" = --version ]; then exit 0; fi
test "$(cat "$1")" = 'main() {}'
test "$(cat "$CANGJIE_HOME/third_party/llvm/bin/opt")" = current
test "$3" = --output-type=obj
test "$4" = -O2
test "$5" = -o
pwd > "$CANGJIE_HOME/probe-dir"
echo object > "$6"
`);
  const files = ['schema/StdAstFormat.fbs', 'include/flatbuffers/ast.h',
    'third_party/flatbuffers/bin/flatc', 'third_party/llvm/bin/opt', 'runtime/lib/tuple/libboundscheck.so'];
  for (const file of files) put(path.join(native, file), 'current');
  put(path.join(native, 'libcangjie-ast-support.a'), 'current');
  put(path.join(sdk, 'third_party/llvm/bin/obsolete'), 'seed');
  put(path.join(sdk, 'runtime/lib/tuple/libboundscheck.so'), 'seed');
  const host = { tuple: 'tuple', key: 'linux-x64', shared: '.so' };
  prepareNativeSeed(sdk, native, host);
  const probeDir = () => fs.readFileSync(path.join(sdk, 'probe-dir'), 'utf8').trim();
  assert.equal(fs.existsSync(probeDir()), false);
  for (const file of [...files, 'lib/tuple/libcangjie-ast-support.a'])
    assert.equal(fs.readFileSync(path.join(sdk, file), 'utf8'), 'current');
  assert.equal(fs.existsSync(path.join(sdk, 'third_party/llvm/bin/obsolete')), false);
  for (const [code, error] of [[17, /exited 17/], [0, /produced no object/]]) {
    put(compiler, `#!/bin/sh
[ "$1" = --version ] && exit 0
pwd > "$CANGJIE_HOME/probe-dir"
exit ${code}
`);
    assert.throws(() => prepareNativeSeed(sdk, native, host), error);
    assert.equal(fs.existsSync(probeDir()), false);
  }
});

// Release Verify #51553637260: the native base ships the pinned compiler's schema,
// which lacks the fields stdx.chir reads from this compiler's CHIR.
test("native seed installs the checkout's StdxChirFormat.fbs over the native base's older copy", t => {
  const root = tmp('native-seed-schema-');
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const sdk = path.join(root, 'seed');
  const native = path.join(root, 'native');
  const put = (file, text) => {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, text, { mode: 0o755 });
  };
  const chir = 'schema/StdxChirFormat.fbs';
  const older = 'enum FuncKind: uint8 { DEFAULT }\n';
  put(path.join(sdk, 'bin/cjc'), '#!/bin/sh\n[ "$1" = --version ] || echo object > "$6"\n');
  for (const file of ['libcangjie-ast-support.a', 'schema/StdAstFormat.fbs', 'include/flatbuffers/ast.h',
    'third_party/flatbuffers/bin/flatc', 'third_party/llvm/bin/opt']) put(path.join(native, file), 'native');
  for (const dir of [sdk, native]) put(path.join(dir, chir), older);

  prepareNativeSeed(sdk, native, { tuple: 'tuple', key: 'linux-x64' });

  const installed = fs.readFileSync(path.join(sdk, chir), 'utf8');
  for (const field of [/^\s*NATIVE_ENTRY\b/m, /^\s*cffiWrapperKind:/m, /^\s*alignment:/m]) assert.match(installed, field);
  assert.equal(installed, fs.readFileSync(path.join(repo, chir), 'utf8'));
  const attributes = 'schema/chir-attributes.txt';
  assert.equal(fs.readFileSync(path.join(sdk, attributes), 'utf8'), fs.readFileSync(path.join(repo, attributes), 'utf8'));
  // The AST schema still pairs with the native base's AST library.
  assert.equal(fs.readFileSync(path.join(sdk, 'schema/StdAstFormat.fbs'), 'utf8'), 'native');
  assert.equal(fs.readFileSync(path.join(native, chir), 'utf8'), older);
});

// Release Verify #51553637260: the Windows runner's C:\mingw64 is on PATH, so its
// lib directory became the MinGW sysroot and hid the SDK's own import libraries
// from the SDK's crt2.o (undefined symbol: _XcptFilter).
test('MinGW links search the bundled CRT libraries before a MinGW found on PATH', () => {
  const source = fs.readFileSync(path.join(repo, 'packages/driver/src/MinGW_CJNATIVE.cj'), 'utf8');
  const body = source.match(/func AddSystemLibraryPaths\(\): Unit \{\n([\s\S]*?)\n    \}/)?.[1];
  assert.ok(body, 'AddSystemLibraryPaths not found');
  const bundled = body.indexOf('AddLibraryPath(mingwLibPath)');
  assert.notEqual(bundled, -1, 'the bundled MinGW library directory is not a system library path');
  for (const later of ['AddLibraryPaths(ComputeLibPaths())', 'super.AddSystemLibraryPaths()']) {
    assert.notEqual(body.indexOf(later), -1, later);
    assert.ok(bundled < body.indexOf(later), `bundled libraries must precede ${later}`);
  }
  // The startup objects always come from the bundle, so its libraries must win.
  assert.match(source, /JoinPath\(mingwLibPath, crtObjName\)/);
});

test('source-built Intel cjbind cache depends on the source and both Darwin SDK pins', () => {
  const pins = loadPins();
  const intel = cjbindCacheRef('darwin-x64', pins);
  const arm = cjbindCacheRef('darwin-arm64', pins);
  assert.ok(intel.includes(pins.toolchains.cjbind['darwin-x64-source'].sha));
  assert.ok(intel.includes(pins.hostSdk.platforms['darwin-x64'].sha256));
  assert.ok(intel.includes(pins.hostSdk.platforms['darwin-arm64'].sha256));
  const changedArm = structuredClone(pins);
  changedArm.hostSdk.platforms['darwin-arm64'].sha256 = '0'.repeat(64);
  assert.notEqual(cjbindCacheRef('darwin-x64', changedArm), intel);
  pins.hostSdk.platforms['darwin-x64'].sha256 = '0'.repeat(64);
  assert.notEqual(cjbindCacheRef('darwin-x64', pins), intel);
  assert.equal(cjbindCacheRef('darwin-arm64', pins), arm);
});

test('Release guards every native base and SDK handoff', () => {
  const release = workflow('release');
  const verifiedBase = /node build\/ci\.mjs unpack-base --dir \.\.\/base --verify --github-output "\$GITHUB_OUTPUT"/;
  const nonDarwinExtrasJobs = [
    'host-sdk-extras-stdx-linux-x64', 'host-sdk-extras-tools-linux-x64',
    'host-sdk-extras-stdx-linux-aarch64', 'host-sdk-extras-tools-linux-aarch64',
    'host-sdk-extras-stdx-windows-x64', 'host-sdk-extras-tools-windows-x64',
  ];
  const expectations = {
    'stage2-linux': [verifiedBase],
    ...Object.fromEntries(nonDarwinExtrasJobs.map(name => [name, [verifiedBase, /unpack-sdk --archives host-sdk-core\.tar --dir \.\.\/host-sdk --verify if-present/]])),
    ...Object.fromEntries(['host-sdk-extras-stdx-darwin', 'host-sdk-extras-stdx-darwin-x64', 'host-sdk-extras-tools-darwin', 'host-sdk-extras-tools-darwin-x64'].map(name => [name, [verifiedBase,
      /unpack-sdk --archives core\/host-sdk-core\.tar --dir \.\.\/host-sdk --verify if-present/,
      /unpack-sdk --archives "\$archives" --dir \.\.\/linux-sdk --verify required --fast-seed "\$INCREMENTAL"/]])),
    'cross-std-linux': [/unpack-sdk --archives stage2\.tar,host-sdk-core\.tar,host-sdk\.tar --dir \.\.\/stage2 --verify required --github-output/],
    'cross-std-darwin': [/unpack-sdk --archives stage2\.tar,host-sdk-core\.tar,host-sdk\.tar --dir \.\.\/stage2 --verify required --github-output/],
  };
  for (const [jobName, patterns] of Object.entries(expectations)) {
    const baseStep = release.jobs[jobName].steps.find(s => s.id === 'base');
    assert.ok(baseStep, `missing base step in ${jobName}`);
    const commands = release.jobs[jobName].steps.map(step => step.run).join('\n');
    for (const pattern of patterns) assert.match(commands, pattern, jobName);
  }
  for (const pkgJob of ['package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64']) {
    const pkgUnpack = release.jobs[pkgJob].steps.find(s => s.name === 'Unpack host and required target libraries');
    assert.match(pkgUnpack.run, /unpack-sdk --archives host-sdk\.tar --dir \.\.\/host --verify if-present/, pkgJob);
  }
  const host = workflow('release-host-sdk');
  assert.equal(host.env.INCREMENTAL, '${{ inputs.incremental }}');
  for (const name of ['stdlib-shard', 'host-sdk-core']) {
    const commands = host.jobs[name].steps.map(step => step.run).join('\n');
    assert.match(commands, /unpack-base --dir \.\.\/base --verify\b/);
    assert.match(commands, /unpack-sdk --archives stage2\.tar,host-sdk\.tar,ci-sdk\.tar\.gz,release-sdk\.tar\.gz --dir \.\.\/stage2 --verify required --fast-seed "\$INCREMENTAL"/);
  }
  // No Release job may unpack a native base without verification or opt out of SDK verification.
  for (const [jobName, job] of Object.entries({ ...release.jobs, ...host.jobs })) {
    for (const step of job.steps ?? []) {
      const run = step.run ?? '';
      if (/ci\.mjs unpack-base/.test(run)) assert.match(run, /unpack-base[^\n]*--verify\b/, jobName);
      assert.doesNotMatch(run, /setup\.mjs unpack --archive (?:native-base|stage2|host-sdk)(?:\.tar|\s|$)/, jobName);
      // Only the jobs that consume the mode=fast seed may relax SDK ref checks, and only via INCREMENTAL.
      if (/--fast-seed/.test(run)) {
        assert.ok(['stdlib-shard', 'host-sdk-core'].includes(jobName) || /^host-sdk-extras-(stdx|tools)-darwin(-x64)?$/.test(jobName), `${jobName} must not pass --fast-seed`);
        assert.match(run, /--fast-seed "\$INCREMENTAL"/, jobName);
      }
    }
  }
  for (const jobName of [
    'host-sdk-extras-linux-x64', 'host-sdk-extras-linux-aarch64', 'host-sdk-extras-windows-x64',
    'host-sdk-extras-darwin', 'host-sdk-extras-darwin-x64',
    'cross-std-linux', 'cross-std-darwin',
    'package-windows-native', 'package-windows-cross', 'package-linux-x64', 'package-linux-aarch64',
    'package-darwin-native', 'package-darwin', 'package-darwin-x64',
  ]) {
    assert.doesNotMatch(JSON.stringify(release.jobs[jobName]), /fast-seed/, jobName);
  }
  // Every host ships its native-base refs in .host, and no job may force another Node architecture.
  const pack = host.jobs['host-sdk-core'].steps.find(s => /setup\.mjs pack --archive host-sdk-core\.tar/.test(s.run ?? ''));
  assert.match(pack.run, /mkdir -p \.\.\/host-sdk\/\.host\ncp \.\.\/base\/\*\.ref \.\.\/host-sdk\/\.host\/\nnode build\/setup\.mjs pack/);
  assert.equal(pack.if, undefined);
  for (const [name, job] of Object.entries({ ...release.jobs, ...host.jobs }))
    for (const step of job.steps ?? []) assert.equal(step.with?.architecture, undefined, name);
});

test('verifyNativeBaseRefs accepts matching refs and rejects either stale pin', t => {
  const baseDir = tmp('native-refs-');
  t.after(() => fs.rmSync(baseDir, { recursive: true, force: true }));
  for (const [file, value] of Object.entries(goodRefs)) fs.writeFileSync(path.join(baseDir, file), value);
  assert.deepEqual(verifyNativeBaseRefs({ baseDir, pins }), { llvm: SHA_A, runtime: SHA_B });
  for (const key of ['llvm', 'runtime']) {
    const file = path.join(baseDir, key + '.ref');
    fs.writeFileSync(file, SHA_C);
    assert.throws(() => verifyNativeBaseRefs({ baseDir, pins }), /does not match build\/pins\.json/);
    fs.writeFileSync(file, pins.repos[key].sha);
  }
});

test('verifyNativeBaseRefs rejects symlinked ref files', { skip: process.platform === 'win32' }, t => {
  const baseDir = tmp('native-refs-');
  t.after(() => fs.rmSync(baseDir, { recursive: true, force: true }));
  fs.writeFileSync(path.join(baseDir, 'outside.ref'), SHA_A);
  fs.symlinkSync('outside.ref', path.join(baseDir, 'llvm.ref'));
  assert.throws(() => verifyNativeBaseRefs({ baseDir, pins }), /missing or invalid llvm\.ref/);
});

// ---------------------------------------------------------------- CI/Release speed engineering
test('componentPinHash isolates LLVM, runtime, stdlib, extras and cross cache keys', () => {
  const base = loadPins();
  const initial = Object.fromEntries(
    PIN_HASH_COMPONENTS.map((comp) => [comp, componentPinHash(comp, 'darwin-x64', base)]),
  );
  for (const hash of Object.values(initial)) assert.match(hash, /^[0-9a-f]{32}$/);

  const hostPythonBump = structuredClone(base);
  hostPythonBump.toolchains.python['linux-x64'].sha256 = '0'.repeat(64);
  assert.notEqual(componentPinHash('llvm', 'darwin-x64', hostPythonBump), initial.llvm);

  // The legacy pin is artifact metadata, not a std or cross SDK source.
  const rtBump = structuredClone(base);
  rtBump.repos.runtime.sha = SHA_B;
  assert.equal(componentPinHash('llvm', 'darwin-x64', rtBump), initial.llvm, 'runtime bump must not invalidate llvm');
  assert.equal(componentPinHash('extras', 'darwin-x64', rtBump), initial.extras, 'runtime bump must not invalidate extras');
  assert.notEqual(componentPinHash('runtime', 'darwin-x64', rtBump), initial.runtime, 'runtime bump must invalidate runtime');
  for (const component of ['stdlib', 'cross'])
    assert.equal(componentPinHash(component, 'darwin-x64', rtBump), initial[component]);

  const stdBump = structuredClone(base);
  stdBump.repos.std.sha = SHA_B;
  for (const component of PIN_HASH_COMPONENTS)
    assert.equal(componentPinHash(component, 'darwin-x64', stdBump) !== initial[component],
      ['stdlib', 'cross'].includes(component), component);

  // The final std overlays compiler AST support and the FlatBuffers schema.
  for (const repo of ['compiler', 'flatbuffers']) {
    const bump = structuredClone(base);
    bump.repos[repo].sha = SHA_B;
    assert.notEqual(componentPinHash('stdlib', 'darwin-x64', bump), initial.stdlib, `${repo} bump must invalidate stdlib`);
    assert.equal(componentPinHash('runtime', 'darwin-x64', bump), initial.runtime);
  }

  // Mutating tools.sha or stdx.sha MUST NOT invalidate llvm, runtime, stdlib, or cross.
  const toolsBump = structuredClone(base);
  toolsBump.repos.tools.sha = SHA_C;
  toolsBump.repos.stdx.sha = SHA_A;
  assert.equal(componentPinHash('llvm', 'darwin-x64', toolsBump), initial.llvm);
  assert.equal(componentPinHash('runtime', 'darwin-x64', toolsBump), initial.runtime);
  assert.equal(componentPinHash('stdlib', 'darwin-x64', toolsBump), initial.stdlib);
  assert.equal(componentPinHash('cross', 'darwin-x64', toolsBump), initial.cross);
  assert.notEqual(componentPinHash('extras', 'darwin-x64', toolsBump), initial.extras);

  // Mutating llvm.sha MUST invalidate llvm, cross and stdlib (final std is LLVM code-generated),
  // and MUST NOT invalidate runtime/extras.
  const llvmBump = structuredClone(base);
  llvmBump.repos.llvm.sha = SHA_A;
  assert.notEqual(componentPinHash('llvm', 'darwin-x64', llvmBump), initial.llvm);
  assert.notEqual(componentPinHash('cross', 'darwin-x64', llvmBump), initial.cross);
  assert.equal(componentPinHash('runtime', 'darwin-x64', llvmBump), initial.runtime);
  assert.notEqual(componentPinHash('stdlib', 'darwin-x64', llvmBump), initial.stdlib);
  assert.equal(componentPinHash('extras', 'darwin-x64', llvmBump), initial.extras);

  // Extras must include cjbind, cmakeMacos (darwin), and windowsLlvmMingw (windows); cross must include cmakeMacos (darwin).
  const cjbindBump = structuredClone(base);
  cjbindBump.toolchains.cjbind['darwin-x64-source'].sha = SHA_B;
  assert.notEqual(componentPinHash('extras', 'darwin-x64', cjbindBump), initial.extras);
  assert.equal(componentPinHash('llvm', 'darwin-x64', cjbindBump), initial.llvm);

  const cmakeBump = structuredClone(base);
  cmakeBump.toolchains.cmakeMacos.sha256 = '0'.repeat(64);
  assert.notEqual(componentPinHash('extras', 'darwin-x64', cmakeBump), initial.extras);
  assert.notEqual(componentPinHash('cross', 'darwin-x64', cmakeBump), initial.cross);
  assert.equal(componentPinHash('extras', 'linux-x64', cmakeBump), componentPinHash('extras', 'linux-x64', base));
  assert.equal(componentPinHash('cross', 'linux-x64', cmakeBump), componentPinHash('cross', 'linux-x64', base));

  const winMingwBump = structuredClone(base);
  winMingwBump.toolchains.windowsLlvmMingw.sha256 = 'f'.repeat(64);
  assert.notEqual(componentPinHash('extras', 'windows-x64', winMingwBump), componentPinHash('extras', 'windows-x64', base));
  assert.equal(componentPinHash('extras', 'linux-x64', winMingwBump), componentPinHash('extras', 'linux-x64', base));

  assert.throws(() => componentPinHash('bogus', 'linux-x64', base), /unknown pin-hash component/);
});

test('CI_TEST_SHARDS partitions every cjpm.toml test-member and compiler_unittest @Test class without overlap', () => {
  const rootToml = fs.readFileSync(path.join(repo, 'cjpm.toml'), 'utf8');
  const testMembersBlock = /test-members\s*=\s*\[([\s\S]*?)\]/.exec(rootToml)?.[1] ?? '';
  const memberDirs = [...testMembersBlock.matchAll(/"([^"]+)"/g)].map((m) => m[1]);
  assert.ok(memberDirs.length >= 20, 'expected workspace test-members');
  const expectedModules = memberDirs.map((dir) => {
    const manifest = fs.readFileSync(path.join(repo, dir, 'cjpm.toml'), 'utf8');
    const name = /\bname\s*=\s*"([^"]+)"/.exec(manifest)[1];
    const org = /\borganization\s*=\s*"([^"]+)"/.exec(manifest)?.[1];
    return org ? `${org}::${name}` : name;
  });

  const shardModules = CI_TEST_SHARDS.flatMap((s) => s.modules ?? []);
  assert.equal(new Set(shardModules).size, shardModules.length, 'duplicate module across CI_TEST_SHARDS');
  assert.deepEqual([...shardModules].sort(), [...expectedModules].sort(), 'CI_TEST_SHARDS must cover every test-member');
  // compiler_unittest is split by @Test class; a new class must be assigned or this fails.
  const unitShards = CI_TEST_SHARDS.filter((s) => s.member === 'packages/compiler_unittest');
  assert.ok(unitShards.length >= 2, 'compiler_unittest must be split across shards');
  const testClasses = new Set();
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(file);
      else if (file.endsWith('.cj')) {
        for (const m of fs.readFileSync(file, 'utf8').matchAll(/^@Test\b[^\n]*\n(?:[^\n]*\n)*?[^\n]*?\bclass\s+(\w+)/gm)) testClasses.add(m[1]);
      }
    }
  };
  walk(path.join(repo, 'packages/compiler_unittest/src'));
  assert.ok(testClasses.size >= 50, 'expected compiler_unittest @Test classes');
  const shardClasses = unitShards.flatMap((s) => s.classes ?? []);
  assert.equal(new Set(shardClasses).size, shardClasses.length, 'duplicate @Test class across compiler-unittest shards');
  assert.deepEqual([...shardClasses].sort(), [...testClasses].sort(), 'every compiler_unittest @Test class needs exactly one shard');

  assert.deepEqual(
    packageTestCommands('frontend', '/rep', '/tgt', { incremental: true, jobCount: 4 }),
    [['test', '--module', CI_TEST_SHARDS[0].modules.join(' '), '--report-path=/rep/frontend', '--parallel', '4', '--incremental', '-j', '4', '--no-color', '--report-format=xml', '--target-dir', '/tgt']],
  );
  assert.deepEqual(
    packageTestCommands('compiler-unittest-2', '/rep', '/tgt', { incremental: true, jobCount: 4 }),
    [['test', '-m', 'packages/compiler_unittest', '--filter=' + unitShards[1].classes.map((c) => c + '.*').join(','), '--report-path=/rep/compiler-unittest-2', '--parallel', '4', '--incremental', '-j', '4', '--no-color', '--report-format=xml', '--target-dir', '/tgt']],
  );
  assert.deepEqual(CI_TEST_SHARDS.map((s) => s.shard), ['frontend', 'frontend-parse', 'sema', 'chir', 'codegen', 'backend-frontend', 'backend', 'compiler-unittest-1', 'compiler-unittest-2']);
  assert.deepEqual(CI_TEST_SHARDS.find((s) => s.shard === 'codegen').modules, ['cjcj::codegen', 'cjcj::meta_transformation'],
    'codegen (the heaviest backend test package) runs apart from the driver/cjc leg');
  assert.deepEqual(CI_TEST_SHARDS.find((s) => s.shard === 'sema').modules, ['cjcj::sema'], 'sema runs alone');
  assert.equal(CI_TEST_SHARDS[0].shard, 'frontend');
  assert.ok(CI_TEST_SHARDS.find((s) => s.shard === 'backend').modules.includes('cjc'), 'ci.yml saves sccache from the backend shard');
  assert.throws(() => packageTestCommands('nope', '/rep', '/tgt'), /unknown --shard/);
});

test('package test shards pass a bounded cjpm test --parallel only where opted in', () => {
  assert.equal(CI_TEST_WORKER_LIMIT, 4);
  assert.deepEqual(testWorkerArgs(4, 4), ['--parallel', '4']);
  assert.deepEqual(testWorkerArgs(4, '2'), ['--parallel', '2'], 'the job count bounds the workers');
  assert.deepEqual(testWorkerArgs(4, 64), ['--parallel', String(CI_TEST_WORKER_LIMIT)], 'never above the CI limit');
  assert.deepEqual(testWorkerArgs(64, 64), ['--parallel', String(CI_TEST_WORKER_LIMIT)]);
  assert.deepEqual(testWorkerArgs(4, 1), [], 'a single worker leaves the flag out');
  assert.deepEqual(testWorkerArgs(undefined, 16), [], 'shards without testWorkers stay in one process');
  assert.deepEqual(testWorkerArgs(1, 16), []);

  const parallelShards = CI_TEST_SHARDS.filter((s) => s.testWorkers).map((s) => s.shard);
  assert.deepEqual(parallelShards, ['frontend', 'frontend-parse', 'sema', 'chir', 'codegen', 'compiler-unittest-1', 'compiler-unittest-2']);
  for (const spec of CI_TEST_SHARDS) {
    if (spec.testWorkers !== undefined) {
      assert.ok(Number.isInteger(spec.testWorkers) && spec.testWorkers > 1 && spec.testWorkers <= CI_TEST_WORKER_LIMIT, spec.shard);
    }
    const [argv, ...rest] = packageTestCommands(spec.shard, '/rep', '/tgt', { jobCount: 8 });
    assert.equal(rest.length, 0, spec.shard);
    const at = argv.indexOf('--parallel');
    if (spec.testWorkers) {
      assert.equal(argv[at + 1], String(Math.min(spec.testWorkers, CI_TEST_WORKER_LIMIT)), spec.shard);
      assert.equal(argv.filter((a) => a === '--parallel').length, 1, spec.shard);
    } else {
      assert.equal(at, -1, `${spec.shard} must not run test classes in parallel`);
    }
    assert.ok(!packageTestCommands(spec.shard, '/rep', '/tgt', { jobCount: 1 })[0].includes('--parallel'), spec.shard);
  }
  assert.ok(!CI_TEST_SHARDS.find((s) => s.shard === 'backend').testWorkers, 'backend (driver, cjc) stays in one process');
  assert.deepEqual(
    packageTestCommands('sema', '/rep', '/tgt', { jobCount: 4 }),
    [['test', '--module', 'cjcj::sema', '--report-path=/rep/sema', '--parallel', '4', '-j', '4', '--no-color', '--report-format=xml', '--target-dir', '/tgt']],
  );
  assert.deepEqual(
    packageTestCommands('backend', '/rep', '/tgt', { jobCount: 4 }),
    [['test', '--module', CI_TEST_SHARDS.find((s) => s.shard === 'backend').modules.join(' '), '--report-path=/rep/backend', '-j', '4', '--no-color', '--report-format=xml', '--target-dir', '/tgt']],
  );
  for (const argv of packageTestCommands('all', '/rep', '/tgt', { jobCount: 16 })) {
    assert.ok(!argv.includes('--parallel'), 'local all-package runs keep the serial default');
  }
});

test('setup.mjs lean cross and ci dependency modes exclude heavy unrelated packages', () => {
  const prepare22 = linuxDepsForMode('prepare', true);
  assert.ok(!prepare22.some(pkg => /^(clang|llvm|lld)-(18|19)$/.test(pkg)));
  const cross24 = linuxDepsForMode('cross', false);
  assert.ok(cross24.includes('ninja-build') && cross24.includes('cmake') && cross24.includes('libtinfo6'));
  for (const heavy of ['libopenmpi-dev', 'libcups2-dev', 'gdb', 'lldb', 'clang-15', 'vim', 'mingw-w64-x86-64-dev']) {
    assert.ok(!cross24.includes(heavy), `cross mode must not install ${heavy}`);
  }
  const ci22 = linuxDepsForMode('ci', true);
  assert.ok(ci22.includes('mingw-w64-x86-64-dev') && ci22.includes('libtinfo5'));
  assert.ok(!ci22.includes('libopenmpi-dev') && !ci22.includes('lldb'));

  const full24 = linuxDepsForMode('full', false);
  assert.ok(full24.includes('cmake') && full24.includes('clang-15') && full24.includes('mingw-w64-x86-64-dev'));
  for (const bloat of ['libopenmpi-dev', 'libcups2-dev', 'nfs-common', 'vim', 'lldb', 'rpm', 'gdb', 'strace', 'texinfo']) {
    assert.ok(!full24.includes(bloat), `full mode must not install legacy bloat ${bloat}`);
  }
  const uris = parseAptPrintUris(
    "'http://archive.ubuntu.com/ubuntu/pool/main/n/ninja-build/ninja-build_1.11.1-2_amd64.deb' ninja-build_1.11.1-2_amd64.deb 12345 SHA256:abc\n" +
      "'mirror+file:/etc/apt/apt-mirrors.txt/pool/main/b/binutils/binutils_2.42_amd64.deb' binutils_2.42_amd64.deb 999 SHA256:def\n" +
      "Reading package lists...\n",
    () => '# comment\nhttp://azure.archive.ubuntu.com/ubuntu/ priority:1\n',
  );
  assert.deepEqual(uris, [
    {
      url: 'http://archive.ubuntu.com/ubuntu/pool/main/n/ninja-build/ninja-build_1.11.1-2_amd64.deb',
      file: 'ninja-build_1.11.1-2_amd64.deb',
    },
    {
      url: 'http://azure.archive.ubuntu.com/ubuntu/pool/main/b/binutils/binutils_2.42_amd64.deb',
      file: 'binutils_2.42_amd64.deb',
    },
  ]);

  const macPrepare = darwinDepsForMode('prepare', 'x64');
  const macRelease = darwinDepsForMode('full', 'x64');
  assert.ok(macPrepare.includes('llvm@16') && macPrepare.includes('uv'));
  assert.ok(!macRelease.includes('llvm@16') && !macRelease.includes('uv') && !macRelease.includes('googletest'));
  assert.ok(macRelease.includes('ninja') && macRelease.includes('openssl@3'));
});

test('runToolsWithConcurrency runs cjpm first, bounds parallelism, and waits for active peers on error', async () => {
  const order = [];
  let active = 0;
  let maxActive = 0;
  await runToolsWithConcurrency(
    [['cjfmt', []], ['cjpm', []], ['hle', []], ['cjcov', []], ['cjcompat', []]],
    async (name) => {
      order.push(`start:${name}`);
      active++;
      maxActive = Math.max(maxActive, active);
      await new Promise((r) => setTimeout(r, 15));
      active--;
      order.push(`end:${name}`);
    },
    2,
  );
  assert.equal(order[0], 'start:cjpm');
  assert.equal(order[1], 'end:cjpm', 'cjpm must finish before dependent tools start');
  assert.equal(maxActive, 2);

  // Heaviest-first (LPT) scheduling puts cjlint/lsp/cjcompat ahead of light tools to cut makespan.
  assert.deepEqual(
    orderToolsForConcurrency([['cjcov', []], ['cjfmt', []], ['cjlint', []], ['lsp', []], ['cjcompat', []]]).map(([n]) => n),
    ['cjlint', 'lsp', 'cjcompat', 'cjfmt', 'cjcov'],
  );
  const started = [];
  await runToolsWithConcurrency(
    [['cjcov', []], ['cjpm', []], ['cjfmt', []], ['cjlint', []], ['lsp', []]],
    async (name) => { started.push(name); },
    2,
  );
  assert.deepEqual(started, ['cjpm', 'cjlint', 'lsp', 'cjfmt', 'cjcov']);

  const settled = [];
  await assert.rejects(
    () => runToolsWithConcurrency(
      [['hle', []], ['cjcov', []]],
      async (name) => {
        await new Promise((r) => setTimeout(r, name === 'hle' ? 5 : 20));
        settled.push(name);
        throw Error(`fail:${name}`);
      },
      2,
    ),
    AggregateError,
  );
  assert.deepEqual(settled.sort(), ['cjcov', 'hle'], 'waits for all active tools before rejecting');
});

test('Release full bootstrap reuses exact-commit clean full-bootstrap Prepare ci-sdk artifacts and fails closed otherwise', () => {
  const pinsText = fs.readFileSync(path.join(repo, 'build/pins.json'), 'utf8');
  const fullPlan = computeReleasePlan({ mode: 'verify', bootstrap: 'full', prepareRunId: '100', prepareCiSdks: ['linux-x64', 'linux-aarch64'] });
  assert.deepEqual(fullPlan.prepare_ci_sdks, ['linux-aarch64', 'linux-x64']);
  assert.deepEqual(fullPlan.stage2_matrix.include, [], 'the reused Linux SDKs also cross-build Darwin');
  assert.ok(fullPlan.prepare_artifacts.includes('ci-sdk-linux-x64'));
  assert.ok(fullPlan.prepare_artifacts.includes('ci-sdk-linux-aarch64'));
  assert.equal(fullPlan.cross_stage2_artifact_prefix, 'host-sdk-core-');

  // A Darwin-only subset is cross-built by the reused linux-x64 SDK; unrelated ones are filtered out.
  const darwinOnly = computeReleasePlan({
    mode: 'verify', bootstrap: 'full', prepareRunId: '100', platforms: 'darwin-x64', prepareCiSdks: ['linux-x64', 'linux-aarch64'],
  });
  assert.deepEqual(darwinOnly.prepare_ci_sdks, ['linux-x64']);
  assert.deepEqual(darwinOnly.stage2_matrix.include, []);

  const allArtifacts = [
    ...computeReleasePlan({ bootstrap: 'full', prepareRunId: '100' }).prepare_artifacts,
    'ci-sdk-linux-x64',
    'ci-sdk-linux-aarch64',
  ];
  const fullBootstrapJobs = [
    { name: 'ci-sdk', conclusion: 'success', steps: [{ name: 'Build stage 2', conclusion: 'success' }] },
    { name: 'ci-sdk-arm64', conclusion: 'success', steps: [{ name: 'Build stage 2', conclusion: 'success' }] },
  ];
  const seededJobs = [
    { name: 'ci-sdk', conclusion: 'success', steps: [{ name: 'Build stage 2', conclusion: 'skipped' }] },
    { name: 'ci-sdk-arm64', conclusion: 'success', steps: [{ name: 'Build stage 2', conclusion: 'skipped' }] },
  ];
  const ghFull = fakeGh({
    runs: { 100: prepareRun(SHA_A) },
    lists: { 'prepare.yml': [[100, SHA_A, 'success']] },
    pins: { [SHA_A]: pinsText },
    artifacts: { 100: allArtifacts },
    jobs: { 100: fullBootstrapJobs },
  });
  // Exact commit match + clean master + full stage2 step succeeded -> skips Linux x64 and arm64 stage2!
  const matched = resolveReleasePlan({ mode: 'verify', bootstrap: 'full', prepareRunId: '100' }, { repo: OWNER, sha: SHA_A, pinsText, gh: ghFull });
  assert.deepEqual(matched.prepare_ci_sdks, ['linux-aarch64', 'linux-x64']);
  assert.deepEqual(matched.stage2_matrix.include, []);

  // Seeded Prepare (Build stage 2 skipped) -> fail closed, keep full stage2!
  const ghSeeded = fakeGh({
    runs: { 100: prepareRun(SHA_A) },
    lists: { 'prepare.yml': [[100, SHA_A, 'success']] },
    pins: { [SHA_A]: pinsText },
    artifacts: { 100: allArtifacts },
    jobs: { 100: seededJobs },
  });
  const seededRejected = resolveReleasePlan({ mode: 'verify', bootstrap: 'full', prepareRunId: '100' }, { repo: OWNER, sha: SHA_A, pinsText, gh: ghSeeded });
  assert.deepEqual(seededRejected.prepare_ci_sdks, []);
  assert.deepEqual(seededRejected.stage2_matrix.include.map((h) => h.platform), ['linux-x64', 'linux-aarch64']);

  // source_refs override Prepare -> fail closed, keep full stage2!
  const ghOverride = fakeGh({
    runs: { 100: { ...prepareRun(SHA_A), display_title: 'Prepare [override: runtime=' + SHA_C + ']' } },
    lists: { 'prepare.yml': [[100, SHA_A, 'success']] },
    pins: { [SHA_A]: pinsText },
    artifacts: { 100: allArtifacts },
    jobs: { 100: fullBootstrapJobs },
  });
  const overrideRejected = resolveReleasePlan({ mode: 'verify', bootstrap: 'full', prepareRunId: '100' }, { repo: OWNER, sha: SHA_A, pinsText, gh: ghOverride });
  assert.deepEqual(overrideRejected.prepare_ci_sdks, []);
  assert.deepEqual(overrideRejected.stage2_matrix.include.map((h) => h.platform), ['linux-x64', 'linux-aarch64']);

  // Commit differs with no compare entry (API 404) -> fail closed, keep full stage2 for all 3 native hosts!
  const mismatched = resolveReleasePlan({ mode: 'verify', bootstrap: 'full', prepareRunId: '100' }, { repo: OWNER, sha: SHA_B, pinsText, gh: ghFull });
  assert.deepEqual(mismatched.prepare_ci_sdks, []);
  assert.deepEqual(mismatched.stage2_matrix.include.map((h) => h.platform), ['linux-x64', 'linux-aarch64']);

  const readme = { filename: 'README.md', status: 'modified' };
  const ahead = { status: 'ahead', ahead_by: 1, behind_by: 0, files: [readme] };
  const comparePlan = (comparison) => {
    const gh = fakeGh({
      runs: { 100: prepareRun(SHA_A) },
      lists: { 'prepare.yml': [[100, SHA_A, 'success']] },
      pins: { [SHA_A]: pinsText },
      artifacts: { 100: allArtifacts },
      jobs: { 100: fullBootstrapJobs },
      compares: { [`${SHA_A}...${SHA_B}`]: comparison },
    });
    return resolveReleasePlan({ mode: 'verify', bootstrap: 'full', prepareRunId: '100' }, { repo: OWNER, sha: SHA_B, pinsText, gh });
  };
  const docs = comparePlan(ahead);
  assert.deepEqual(docs.prepare_ci_sdks, ['linux-aarch64', 'linux-x64']);
  assert.deepEqual(docs.stage2_matrix.include, []);

  // git diff --name-status 63133fd873 44add09ba0 (all modified).
  const recipe = [
    '.github/workflows/release.yml', 'build/build-compiler.mjs', 'build/build-stdlib.mjs',
    'build/ci/runs.mjs', 'build/lib/budget.mjs', 'build/release-plan.mjs',
    'tests/sdk_build/build_stdlib_options.test.mjs', 'tests/sdk_build/ci_modules.test.mjs',
    'tests/sdk_build/stages.test.mjs',
  ].map((filename) => ({ filename, status: 'modified' }));
  const changed = comparePlan({ ...ahead, files: recipe });
  assert.deepEqual(changed.prepare_ci_sdks, [], '63133fd873..44add09ba0 changed bootstrap recipes');
  assert.deepEqual(changed.stage2_matrix.include.map((h) => h.platform), ['linux-x64', 'linux-aarch64']);

  // Docs/tests-only commits after a green Prepare: only paths no build reads (allowlist).
  const inert = [
    { filename: 'README.md', status: 'modified' },
    { filename: 'docs/WASIP2.md', status: 'added' },
    { filename: 'tests/README.md', status: 'modified' },
    { filename: 'tests/closure_adapter_fastpath/main.cj', status: 'removed' },
    { filename: 'tests/sdk_build/stages.test.mjs', status: 'modified' },
  ];
  const inertPlan = comparePlan({ ...ahead, ahead_by: 3, files: inert });
  assert.deepEqual(inertPlan.prepare_ci_sdks, ['linux-aarch64', 'linux-x64']);
  assert.deepEqual(inertPlan.stage2_matrix.include, []);

  // git diff --name-status 27e0de2df9 7e54db31c2: a compiler source edit rides along with
  // test and workflow edits, so Release #50053229825 correctly rebuilt stage 2.
  const chirFix = [
    '.github/workflows/release-host-sdk.yml', 'packages/chir/src/opt/ArenaClosureConversion.cj',
    'packages/chir/src/tests/ArenaClosureConversion_test.cj',
    'tests/sdk_build/build_stdlib_options.test.mjs', 'tests/sdk_build/stages.test.mjs',
  ].map((filename) => ({ filename, status: 'modified' }));
  assert.deepEqual(comparePlan({ ...ahead, files: chirFix }).prepare_ci_sdks, []);

  // Ahead commit touching any path outside the allowlist -> fail closed!
  for (const sensitive of [
    { filename: '.github/workflows/ci.yml' },
    { filename: '.github/actions/sccache/action.yml' },
    { filename: 'tests/integration/macro_same_runtime/use.cj' },
    { filename: 'tests/fixtures/a.cpp' },
    { filename: 'tests/gates/objc_preamble_unit.py' },
    { filename: 'tests/soundness/check_invariants.py' },
    { filename: 'packages/std/README.md' },
    { filename: 'build/notes.md' },
    { filename: 'schema/a.json' },
    { filename: 'docs/new.md', status: 'copied' },
    { filename: 'tests/a.cj', status: 'renamed', previous_filename: 'tests/b.cj' },
    // Each recipe file alone (a lone tests/sdk_build edit is inert and covered above).
    ...recipe.filter(({ filename }) => !filename.startsWith('tests/')),
    { filename: '.github/workflows/prepare.yml' },
    { filename: 'new-input' },
    { ...readme, previous_filename: 'build/setup.mjs' },
    { ...readme, status: 'renamed' },
    { filename: 'packages/chir/src/Foo.cj' },
    { filename: 'runtime_shim/cjc_llvm_backend.cpp' },
    { filename: 'build/pins.json' },
    { filename: 'cjpm.toml' },
    { filename: 'cjpm.lock' },
    { filename: 'docs/moved.md', previous_filename: 'packages/basic/src/Version.cj' },
  ]) {
    const blocked = comparePlan({ ...ahead, files: [{ status: 'modified', ...sensitive }] });
    assert.deepEqual(blocked.prepare_ci_sdks, [], `must fail closed on ${JSON.stringify(sensitive)}`);
    assert.deepEqual(blocked.stage2_matrix.include.map((h) => h.platform), ['linux-x64', 'linux-aarch64']);
  }

  // Diverged, behind, truncated (>=300 files), or invalid SHA -> sameCompilerTree fails closed.
  assert.equal(sameCompilerTree({ repo: OWNER, baseSha: SHA_A, headSha: SHA_A, gh: () => { throw Error('should not call gh'); } }), true);
  assert.equal(sameCompilerTree({ repo: OWNER, baseSha: 'not-a-sha', headSha: SHA_B, gh: () => '{}' }), false);
  for (const badCompare of [
    { ...ahead, status: 'identical' },
    { ...ahead, behind_by: undefined },
    { ...ahead, ahead_by: 0 },
    { ...ahead, files: [] },
    { ...ahead, files: [readme, recipe[0]] },
    { ...ahead, files: [...inert, { filename: 'build/ci.mjs', status: 'modified' }] },
    { ...ahead, ahead_by: 1, behind_by: 0, files: Array.from({ length: 300 }, (_, i) => ({ filename: `docs/f${i}.md`, status: 'added' })) },
    { ...ahead, files: [{ filename: 'docs/a.md' }] },
    { status: 'diverged', behind_by: 1, files: [{ filename: 'build/ci.mjs' }] },
    { status: 'ahead', behind_by: 1, files: [{ filename: 'build/ci.mjs' }] },
    { status: 'behind', behind_by: 2, files: [] },
    { status: 'ahead', behind_by: 0, files: Array.from({ length: 300 }, (_, i) => ({ filename: `docs/f${i}.md` })) },
    { status: 'ahead', behind_by: 0, files: [{}] },
  ]) {
    const ghBad = fakeGh({ compares: { [`${SHA_A}...${SHA_B}`]: badCompare } });
    assert.equal(sameCompilerTree({ repo: OWNER, baseSha: SHA_A, headSha: SHA_B, gh: ghBad }), false);
  }
});

test('ci.yml fast incremental path, sharded package-tests isolation, final-std keys, and build-llvm.mjs disable flags are wired', () => {
  const ci = workflow('ci');
  const packageBuild = ci.jobs['package-tests-build'];
  assert.ok(packageBuild, 'missing cold package-tests build-once job');
  assert.deepEqual(ci.jobs['package-tests'].needs, ['plan', 'package-tests-build']);
  assert.ok(packageBuild.steps.some((s) => s.run?.includes('--stage installed') && s.run?.includes('--incremental')));
  assert.ok(packageBuild.steps.some((s) => s.uses?.startsWith('actions/upload-artifact@') && s.with?.name?.includes('ci-package-tests-build')));
  // Warm path: the build-once job only looks the target cache up; each shard restores it itself.
  const packageBuildLookup = packageBuild.steps.find((s) => s.id === 'target_cache');
  assert.equal(packageBuildLookup.with['lookup-only'], true);
  assert.ok(!packageBuild.steps.some((s) => s.run?.includes('ci-target-cache.tar')), 'build-once job must not unpack or repack the target cache');
  assert.ok(packageBuild.steps.find((s) => s.id === 'mode').run.includes('steps.target_cache.outputs.cache-matched-key'));
  // Cold path: ship only the installed compiler. test-sdk.mjs never reads ../current.target, and
  // build-and-smoke already saves the same linux-x64 target cache key on master.
  assert.ok(!packageBuild.steps.some((s) => s.uses?.startsWith('actions/cache/save@')), 'build-once job duplicates the build-and-smoke target cache save');
  const packageUpload = packageBuild.steps.find((s) => s.uses?.startsWith('actions/upload-artifact@'));
  assert.equal(packageUpload.with.path, 'package-tests-current.tar\npackage-tests-shim.tar');
  const sharedUnpack = ci.jobs['package-tests'].steps.find((s) => s.name === 'Unpack the shared compiler');
  assert.ok(sharedUnpack && !sharedUnpack.run.includes('current.target') && sharedUnpack.run.includes('package-tests-shim.tar'));
  assert.equal(ci.jobs['package-tests'].strategy.matrix, '${{ fromJSON(needs.plan.outputs.test_shards) }}');
  assert.ok(ci.jobs['build-and-smoke'].steps.some((s) => s.run?.includes('--stage installed') && s.run?.includes('--incremental')));
  assert.ok(ci.jobs['build-and-smoke'].steps.some((s) => s.uses === 'actions/cache/save@v6.1.0' && s.if?.includes("github.ref == 'refs/heads/master'")));
  const ciSdkUpload = ci.jobs['build-and-smoke'].steps.find((s) => s.uses?.startsWith('actions/upload-artifact@') && s.with?.name === 'ci-sdk-${{ matrix.platform }}');
  assert.ok(ciSdkUpload, 'push CI must publish the rebuilt SDK for incremental Release reuse');
  assert.match(ciSdkUpload.if, /env\.FAST_CI == 'true'/);
  assert.match(ci.jobs['build-and-smoke'].steps.find((s) => s.name?.includes('Package the incremental CI SDK')).run, /package-sdk\.mjs --profile ci/);
  const pkgTargetCache = ci.jobs['package-tests'].steps.find((s) => s.id === 'target_cache');
  assert.ok(!pkgTargetCache.with.key.endsWith('-'), 'package-tests target_cache primary key must not end with trailing dash');
  const pkgTestStep = ci.jobs['package-tests'].steps.find((s) => s.run?.includes('test-sdk.mjs --sdk ../current --mode packages'));
  assert.ok(pkgTestStep, 'missing package-tests run step');
  const testSdkLine = pkgTestStep.run.split('\n').find((line) => line.includes('test-sdk.mjs'));
  assert.ok(!testSdkLine.includes('--target-dir') && !testSdkLine.includes('--incremental'),
    'test-sdk.mjs must compile shard tests in an isolated target dir under the newly-built compiler');

  const rel = workflow('release');
  const stage2Cache = rel.jobs['stage2-linux'].steps.find((s) => s.id === 'stage2_cache');
  assert.equal(stage2Cache.uses, 'actions/cache/restore@v6.1.0');
  // A full bootstrap rerun may reuse stage 2, but only for the same commit, version and native base.
  assert.equal(stage2Cache.if, "(needs.plan.outputs.bootstrap_mode == 'full' || needs.plan.outputs.bootstrap_mode == 'incremental')");
  assert.equal(stage2Cache.with['restore-keys'], undefined);
  for (const input of ['matrix.platform', 'github.sha', 'inputs.version', 'steps.base.outputs.refs', "hashFiles('build/pins.json', 'llvm_passes/**')", 'steps.base_tree.outputs.hash'])
    assert.ok(stage2Cache.with.key.includes(input), input);
  // actions/cache also prefix-matches the primary key: end with a fixed-length digest, never the version.
  assert.ok(stage2Cache.with.key.endsWith('-${{ steps.base_tree.outputs.hash }}'));
  // Prepare's stage2-v1 archives carry no *.ref files, which `unpack-sdk --verify required` rejects.
  assert.ok(stage2Cache.with.key.startsWith('release-stage2-v2-'));
  const stage2Steps = rel.jobs['stage2-linux'].steps;
  assert.ok(stage2Steps.findIndex((s) => s.id === 'base_tree') > stage2Steps.findIndex((s) => s.id === 'base'));
  const stage2Save = stage2Steps.findIndex((s) => s.uses?.startsWith('actions/cache/save@'));
  assert.equal(stage2Steps[stage2Save].if, `${stage2Cache.if} && steps.stage2_cache.outputs.cache-hit != 'true'`);
  assert.equal(stage2Steps[stage2Save].with.key, '${{ steps.stage2_cache.outputs.cache-primary-key }}');
  assert.ok(stage2Save > stage2Steps.findIndex((s) => s.name === 'Smoke test stage 2'), 'only a smoke-tested stage 2 is saved');
  assert.match(rel.jobs['stage2-linux'].steps.find((s) => s.name === 'Build stage 2').if, /stage2_cache/);
  const stdCache = workflow('release-host-sdk').jobs['host-sdk-core'].steps.find(s => s.id === 'std_cache');
  assert.match(stdCache.if, /needs\.stdlib-cache-probe\.outputs\.key/);
  assert.equal(stdCache.with.key, '${{ needs.stdlib-cache-probe.outputs.key }}');
  assert.ok(!stdCache.with.key.includes("'runtime_shim/**'"));
  for (const jobName of ['cross-std-linux', 'cross-std-darwin']) {
    assert.match(rel.jobs[jobName].steps.find((s) => s.run?.includes('setup.mjs deps')).run, /--mode cross/);
  }

  const buildLlvm = fs.readFileSync(path.join(repo, 'build/build-llvm.mjs'), 'utf8');
  for (const flag of [
    '-DCLANG_ENABLE_STATIC_ANALYZER=OFF', '-DCLANG_ENABLE_ARCMT=OFF', '-DLLVM_ENABLE_BINDINGS=OFF',
    '-DLLVM_ENABLE_OCAMLDOC=OFF',
    '-DLLVM_INCLUDE_TESTS=OFF', '-DLLDB_INCLUDE_TESTS=OFF', '-DLLDB_ENABLE_LIBEDIT=OFF',
    '-DLLDB_ENABLE_CURSES=OFF', '-DLLDB_ENABLE_LZMA=OFF',
  ]) {
    assert.ok(buildLlvm.includes(flag), `build-llvm.mjs missing ${flag}`);
  }
});

test('Release host extras restores an exact SDK cache before provisioning and skips duplicate stdx/tools compiles', () => {
  const { jobs } = workflow('release');
  const stdxKeyRe = /host-extras-stdx-v1-\$PLATFORM-\$final_std_hash-\$frontend_cjo_hash-\$STDX_SHA-\$EXTRAS_SHA-\$VERSION-\$RECIPE/;
  const toolsKeyRe = /host-extras-tools-v1-\$PLATFORM-\$final_std_hash-\$frontend_cjo_hash-\$STDX_SHA-\$TOOLS_SHA-\$EXTRAS_SHA-\$VERSION-\$RECIPE/;
  for (const [name, keyRe, archive] of [
    ['host-sdk-extras-stdx-linux-x64', stdxKeyRe, 'extras-stdx-overlay.tar'],
    ['host-sdk-extras-tools-linux-x64', toolsKeyRe, 'extras-tools-overlay.tar'],
    ['host-sdk-extras-stdx-linux-aarch64', stdxKeyRe, 'extras-stdx-overlay.tar'],
    ['host-sdk-extras-tools-linux-aarch64', toolsKeyRe, 'extras-tools-overlay.tar'],
    ['host-sdk-extras-stdx-windows-x64', stdxKeyRe, 'extras-stdx-overlay.tar'],
    ['host-sdk-extras-tools-windows-x64', toolsKeyRe, 'extras-tools-overlay.tar'],
    ['host-sdk-extras-stdx-darwin', stdxKeyRe, 'extras-stdx-overlay.tar'],
    ['host-sdk-extras-tools-darwin', toolsKeyRe, 'extras-tools-overlay.tar'],
    ['host-sdk-extras-stdx-darwin-x64', stdxKeyRe, 'extras-stdx-overlay.tar'],
    ['host-sdk-extras-tools-darwin-x64', toolsKeyRe, 'extras-tools-overlay.tar'],
  ]) {
    const steps = jobs[name].steps;
    const pinHash = steps.find((step) => step.id === 'pin_hash');
    const key = steps.find((step) => step.id === 'extras_cache_key');
    const restore = steps.find((step) => step.id === 'extras_cache');
    const build = steps.find((step) => /build-extras\.mjs/.test(step.run ?? ''));
    const pack = steps.find((step) => /setup\.mjs pack --pax --extras-/.test(step.run ?? ''));
    const save = steps.find((step) => step.uses === 'actions/cache/save@v6.1.0' && step.with.path === archive);
    assert.ok(pinHash && key && restore && build && pack && save, name);
    assert.match(pinHash.run, /--repo-shas stdx/, name);
    assert.equal(key.env.STDX_SHA, '${{ steps.pin_hash.outputs.stdx_sha }}', name);
    if (!name.startsWith('host-sdk-extras-stdx-')) {
      assert.match(pinHash.run, /--repo-shas stdx,tools/, name);
      assert.equal(key.env.TOOLS_SHA, '${{ steps.pin_hash.outputs.tools_sha }}', name);
    }
    assert.match(key.run, keyRe);
    assert.match(key.env.RECIPE, /build-extras\.mjs/);
    assert.match(key.env.RECIPE, /build\/extras/);
    assert.equal(restore.uses, 'actions/cache/restore@v6.1.0');
    assert.equal(restore.with.path, archive);
    assert.equal(restore.with.key, '${{ steps.extras_cache_key.outputs.key }}');
    assert.equal(build.if, "steps.extras_cache.outputs.cache-hit != 'true'");
    assert.equal(pack.if, build.if);
    assert.equal(save.if, "steps.extras_cache.outputs.cache-hit != 'true' && success()");
    assert.equal(save.with.path, restore.with.path);
    assert.equal(save.with.key, restore.with.key);
    // Cache-first probing: source clones, build deps, native-windows-tools, java/lombok and
    // non-Prepare native-base/Apple SDK/linux-sdk downloads must run only AFTER an overlay cache miss.
    const restoreIdx = steps.indexOf(restore);
    const missGate = "steps.extras_cache.outputs.cache-hit != 'true'";
    for (const [idx, step] of steps.entries()) {
      const heavy = /setup\.mjs (?:sources|deps|lombok|unpack-apple-sdks)|ci\.mjs download-(?:start|wait)/.test(step.run ?? '')
        || step.uses === './.github/actions/native-windows-tools'
        || step.uses?.startsWith('actions/setup-java@')
        || (step.id === 'base');
      if (heavy) {
        assert.ok(idx > restoreIdx, `${name}: ${step.name ?? step.uses} must run after extras_cache restore`);
        assert.ok(step.if?.includes(missGate), `${name}: ${step.name ?? step.uses} must skip on an extras cache hit`);
      }
    }
  }
  // pin-hash --repo-shas exposes exact pinned SHAs without cloning and rejects unknown repos.
  const pins = loadPins();
  const out = cli(['pin-hash', '--platform', 'linux-x64', '--components', 'extras', '--repo-shas', 'stdx,tools']);
  assert.equal(out.status, 0, out.stderr);
  assert.match(out.stdout, new RegExp(`^stdx_sha=${pins.repos.stdx.sha}$`, 'm'));
  assert.match(out.stdout, new RegExp(`^tools_sha=${pins.repos.tools.sha}$`, 'm'));
  assert.equal(cli(['pin-hash', '--components', 'extras', '--repo-shas', 'nonexistent']).status, 1);
});

test('every CI, Prepare and Release job has a bounded timeout-minutes', () => {
  // A hung toolchain step (or a stuck macOS runner) must not hold a runner for GitHub's 6h default.
  for (const name of ['ci', 'prepare', 'release', 'release-host-sdk']) {
    for (const [jobName, job] of Object.entries(workflow(name).jobs)) {
      if (job.uses) {
        assert.equal(job.uses, './.github/workflows/release-host-sdk.yml');
        continue;
      }
      const timeout = job['timeout-minutes'];
      const conditional = /^\$\{\{ inputs\.platform == '[\w-]+' && (\d+) \|\| (\d+) \}\}$/.exec(timeout);
      const values = conditional ? conditional.slice(1).map(Number) : [timeout];
      assert.ok(values.every(t => Number.isInteger(t) && t >= 10 && t <= 300),
        `${name}.yml ${jobName}: timeout-minutes=${timeout}`);
    }
  }
  assert.ok(workflow('ci').jobs['build-and-smoke']['timeout-minutes'] < workflow('prepare').jobs['native-base-linux-x64']['timeout-minutes']);
  assert.ok(workflow('release').jobs.publish['timeout-minutes'] <= 30);
});

test('native cache keys isolate legacy runtime metadata and compiler bounds inputs', () => {
  // runtime_core drops only repos.runtime.sha from the runtime pin slice.
  const pins = JSON.parse(fs.readFileSync(path.join(repo, 'build/pins.json'), 'utf8'));
  const bumped = structuredClone(pins); bumped.repos.runtime.sha = '1'.repeat(40);
  assert.equal(componentPinHash('runtime_core', 'linux-x64', bumped), componentPinHash('runtime_core', 'linux-x64', pins));
  assert.notEqual(componentPinHash('runtime', 'linux-x64', bumped), componentPinHash('runtime', 'linux-x64', pins));
  const bounds = structuredClone(pins); bounds.repos.bounds.sha = '2'.repeat(40);
  assert.notEqual(componentPinHash('llvm', 'linux-x64', bounds), componentPinHash('llvm', 'linux-x64', pins));
  for (const component of ['runtime', 'runtime_core', 'stdlib', 'cross'])
    assert.equal(componentPinHash(component, 'linux-x64', bounds), componentPinHash(component, 'linux-x64', pins), component);
});

test('Release stage2 reuse gate: same-SHA seed-built Prepare ci-sdk only on the seed->full fallback', async () => {
  const { prepareCiSdkReuse } = await import(new URL('../../build/release-plan.mjs', import.meta.url));
  const sha = SHA_A;
  const prepInfo = { conclusion: 'success', head_branch: 'master', head_sha: sha, display_title: 'Prepare' };
  const artifacts = new Set(['ci-sdk-linux-x64', 'ci-sdk-linux-aarch64']);
  const step = (name, conclusion = 'success') => ({ name, conclusion });
  const seedJob = (name, smoke = 'success') => ({ name, conclusion: 'success', steps: [step('Unpack the compiler seed'), step('Build stage 2', 'skipped'), step('Package and smoke test the CI SDK', smoke)] });
  const seedJobs = [seedJob('ci-sdk'), seedJob('ci-sdk-arm64')];
  const fullJobs = [{ name: 'ci-sdk', conclusion: 'success', steps: [step('Build stage 2')] }];
  const gate = (over = {}) => prepareCiSdkReuse({ prepInfo, sha, artifacts, jobs: seedJobs, sameTree: true, seedFallback: true, pinsMatch: true, ...over });

  // Green: exact SHA + matching pins + smoke-tested ci-sdk on the seed->full fallback path.
  assert.deepEqual(gate(), { platforms: ['linux-aarch64', 'linux-x64'].filter((p) => CI_SDK_PLATFORMS.includes(p)).sort((a, b) => CI_SDK_PLATFORMS.indexOf(a) - CI_SDK_PLATFORMS.indexOf(b)), kind: 'same-sha-seed' });
  // Red: every ABI-safety precondition is required.
  const none = { platforms: [], kind: null };
  assert.deepEqual(gate({ seedFallback: false }), none, 'explicit bootstrap=full never takes a seed-built compiler');
  assert.deepEqual(gate({ pinsMatch: false }), none, 'pins must match the checkout');
  assert.deepEqual(gate({ sha: SHA_B }), none, 'README-only diffs are not enough for a seed-built SDK');
  assert.deepEqual(gate({ prepInfo: { ...prepInfo, conclusion: 'failure' } }), none);
  assert.deepEqual(gate({ prepInfo: { ...prepInfo, head_branch: 'feature' } }), none);
  assert.deepEqual(gate({ prepInfo: { ...prepInfo, display_title: `Prepare [override: runtime=${SHA_C}]` } }), none);
  assert.deepEqual(gate({ artifacts: new Set() }), none);
  assert.deepEqual(gate({ jobs: [seedJob('ci-sdk', 'failure'), seedJob('ci-sdk-arm64', 'skipped')] }), none);
  assert.deepEqual(gate({ jobs: [{ ...seedJob('ci-sdk'), conclusion: 'cancelled' }] }), none);
  // Full-bootstrap Prepare keeps its existing (tree-equal) rule regardless of the fallback.
  assert.deepEqual(gate({ jobs: fullJobs, seedFallback: false, pinsMatch: false, sha: SHA_B }), { platforms: ['linux-x64'], kind: 'full-bootstrap' });
  assert.deepEqual(gate({ jobs: fullJobs, sameTree: false, seedFallback: false }), none);
  // resolveReleasePlan wires the fallback flag and the auto-pins-match reason into the gate.
  const src = fs.readFileSync(path.join(repo, 'build/release-plan.mjs'), 'utf8');
  assert.match(src, /seedFallback = !seed;/);
});

test('Release seed->full fallback reuses an exact-SHA seed-built Prepare ci-sdk end to end', async () => {
  const { computeReleasePlan: plan0, resolveReleasePlan: resolve } = await import(new URL('../../build/release-plan.mjs', import.meta.url));
  const pinsText = fs.readFileSync(path.join(repo, 'build/pins.json'), 'utf8');
  const artifacts = [...new Set([...plan0({ mode: 'verify' }).prepare_artifacts, 'ci-sdk-linux-x64', 'ci-sdk-linux-aarch64'])];
  const smoke = (name) => ({ name, conclusion: 'success', steps: [
    { name: 'Unpack the compiler seed', conclusion: 'success' },
    { name: 'Build stage 2', conclusion: 'skipped' },
    { name: 'Package and smoke test the CI SDK', conclusion: 'success' },
  ] });
  const gh = fakeGh({
    runs: { 100: prepareRun(SHA_A) },
    lists: { 'prepare.yml': [[100, SHA_A, 'success']], 'release.yml': [] },
    pins: { [SHA_A]: pinsText },
    artifacts: { 100: artifacts },
    jobs: { 100: [smoke('ci-sdk'), smoke('ci-sdk-arm64')] },
  });
  const logs = [];
  // Default bootstrap=seed with no eligible Release seed -> full, and the exact-SHA Prepare ci-sdk is reused.
  const reused = resolve({ mode: 'verify' }, { repo: OWNER, sha: SHA_A, pinsText, gh, log: (l) => logs.push(l) });
  assert.equal(reused.bootstrap_mode, 'full');
  assert.deepEqual(reused.prepare_ci_sdks, ['linux-aarch64', 'linux-x64']);
  assert.ok(!reused.stage2_matrix.include.some((h) => h.platform.startsWith('linux-')), JSON.stringify(reused.stage2_matrix));
  assert.ok(logs.some((l) => /Reusing exact-commit smoke-tested same-SHA seed-built Prepare ci-sdk artifacts/.test(l)), logs.join('\n'));
  // Explicit bootstrap=full never takes a seed-built SDK; another commit never reuses it.
  for (const [inputs, sha] of [[{ mode: 'verify', bootstrap: 'full' }, SHA_A], [{ mode: 'verify' }, SHA_B]]) {
    const p = resolve(inputs, { repo: OWNER, sha, pinsText, gh });
    assert.deepEqual(p.prepare_ci_sdks ?? [], []);
    assert.ok(p.stage2_matrix.include.some((h) => h.platform === 'linux-x64'));
  }
});

test('Release uses same-SHA, same-version Prepare cores for extras and cross stdlib', () => {
  const inputs = { mode: 'verify', bootstrap: 'full', version: '0.0.2', platforms: 'linux-x64' };
  const nativeArtifacts = computeReleasePlan(inputs).prepare_artifacts;
  const pinsText = JSON.stringify(loadPins());
  const step = name => ({ name, conclusion: 'success' });
  const jobs = [
    { name: 'bootstrap-x64', conclusion: 'success', steps: [step('Select the full bootstrap compiler')] },
    { name: 'ci-sdk-x64', conclusion: 'success', steps: [
      step('Archive host SDK core (0.0.2)'), step('Package and smoke test the CI SDK'),
    ] },
  ];
  const gh = fakeGh({
    runs: { 100: prepareRun(SHA_A) },
    lists: { 'prepare.yml': [[100, SHA_A, 'success']] },
    pins: { [SHA_A]: pinsText },
    artifacts: { 100: [...nativeArtifacts, 'host-sdk-core-linux-x64'] },
    jobs: { 100: jobs },
  });
  const plan = (overrides = {}, sha = SHA_A) =>
    resolveReleasePlan({ ...inputs, ...overrides }, { repo: OWNER, sha, pinsText, gh });
  const reused = plan();
  assert.deepEqual(reused.prepare_host_cores, ['linux-x64']);
  assert.deepEqual(reused.core_matrix.include, []);
  assert.deepEqual(reused.stage2_matrix.include, []);
  assert.equal(reused.cross_stage2_artifact_prefix, 'host-sdk-core-');
  assert.equal(reused.cross_needs_core, true);
  assert.ok(reused.required_artifacts['100'].includes('host-sdk-core-linux-x64'));

  for (const rebuilt of [plan({ version: '0.0.3' }), plan({}, SHA_B)]) {
    assert.deepEqual(rebuilt.prepare_host_cores, []);
    assert.deepEqual(rebuilt.core_matrix.include.map(row => row.platform), ['linux-x64']);
  }
  jobs[0].steps.length = 0;
  assert.deepEqual(plan().prepare_host_cores, [], 'explicit full bootstrap requires full Prepare provenance');
});

test('the frontend CI shard no longer compiles sema or chir, which have their own shards', () => {
  // Map cjpm module name -> direct dependency names, from [dependencies] and [test-dependencies].
  const deps = new Map();
  for (const dir of fs.readdirSync(path.join(repo, 'packages'))) {
    const file = path.join(repo, 'packages', dir, 'cjpm.toml');
    if (!fs.existsSync(file)) continue;
    const text = fs.readFileSync(file, 'utf8');
    const name = /^\s*name\s*=\s*"([^"]+)"/m.exec(text)?.[1];
    if (!name) continue;
    const found = new Set();
    let inDeps = false;
    for (const line of text.split('\n')) {
      const header = /^\s*\[([^\]]+)\]/.exec(line);
      if (header) inDeps = header[1] === 'dependencies' || header[1] === 'test-dependencies';
      else if (inDeps) {
        const key = /^\s*"?cjcj::([\w]+)"?\s*=/.exec(line);
        if (key) found.add(key[1]);
      }
    }
    deps.set(name, found);
  }
  const closure = (roots) => {
    const seen = new Set();
    const stack = [...roots];
    while (stack.length) {
      const name = stack.pop();
      if (seen.has(name)) continue;
      seen.add(name);
      stack.push(...(deps.get(name) ?? []));
    }
    return seen;
  };
  assert.ok(deps.get('meta_transformation')?.has('chir'), 'fixture: meta_transformation depends on chir');
  const frontend = CI_TEST_SHARDS.find((s) => s.shard === 'frontend').modules.map((m) => m.replace(/^cjcj::/, ''));
  const built = closure(frontend);
  for (const heavy of ['sema', 'chir'])
    assert.ok(!built.has(heavy), `frontend shard must not build ${heavy} (pulled in by ${frontend.filter((m) => closure([m]).has(heavy)).join(', ')})`);
});

test('every upload-artifact step survives "Re-run failed jobs" without an HTTP 409', () => {
  for (const name of ['prepare', 'ci', 'release', 'release-host-sdk']) {
    let uploads = 0;
    for (const [id, job] of Object.entries(workflow(name).jobs))
      for (const step of job.steps ?? []) {
        if (!step.uses?.startsWith('actions/upload-artifact@')) continue;
        uploads++;
        const perAttempt = String(step.with?.name ?? '').includes('github.run_attempt');
        assert.ok(perAttempt || String(step.with?.overwrite) === 'true', `${name}.yml ${id} uploads ${step.with?.name} without overwrite`);
      }
    assert.ok(uploads > 0, name + '.yml uploads artifacts');
  }
  // A host-sdk-core rerun on a later attempt must still find the shards stdlib-shard
  // uploaded on the attempt that succeeded, so neither side may key them by attempt.
  const steps = Object.values(workflow('release-host-sdk').jobs).flatMap((job) => job.steps ?? []);
  const upload = steps.find((s) => s.uses?.startsWith('actions/upload-artifact@') && s.with?.name?.startsWith('final-std-shard-'));
  const download = steps.find((s) => s.uses?.startsWith('actions/download-artifact@') && s.with?.pattern?.startsWith('final-std-shard-'));
  assert.equal(upload.with.name, 'final-std-shard-${{ inputs.platform }}-${{ matrix.shard }}');
  assert.equal(String(upload.with.overwrite), 'true');
  assert.equal(download.with.pattern, 'final-std-shard-${{ inputs.platform }}-*');
});

test('an explicit CJCJ_HEAP_SIZE no longer serializes Java interop or the SDK tools', () => {
  const steps = ['stdx', 'tools', 'java-interop'];
  assert.equal(javaRunsBesideStdx(steps, '3', undefined), true);
  assert.equal(javaRunsBesideStdx(steps, '1', undefined), false, 'a single compiler slot cannot be shared');
  assert.equal(javaRunsBesideStdx(steps, '3', '4'), false, 'an explicit --jobs keeps the plain order');
  assert.equal(javaRunsBesideStdx(['stdx', 'tools'], '3', undefined), false);
  assert.equal(sdkToolConcurrency(true, '4', undefined), 2);
  assert.equal(sdkToolConcurrency(true, '1', undefined), 1);
  assert.equal(sdkToolConcurrency(true, '4', '8'), 1);
  assert.equal(sdkToolConcurrency(false, '4', undefined), 1);
  const extras = fs.readFileSync(path.join(repo, 'build/build-extras.mjs'), 'utf8');
  assert.doesNotMatch(extras, /process\.env\.(?:cjHeapSize|CJCJ_HEAP_SIZE)/, 'the heap ceiling must not decide concurrency');
  assert.match(extras, /const parallelJava = javaRunsBesideStdx\(steps, budget\.jobs, options\.jobs\);/);
  assert.match(extras, /const toolConcurrency = sdkToolConcurrency\(canSpawnAsync, toolBudget\.jobs, options\.jobs\);/);
});

test('sccache action exports CJPM_CJC_WRAPPER directly and package tests strip CJCJ_COMMIT', () => {
  const sccacheAction = fs.readFileSync(path.join(repo, '.github/actions/sccache/action.yml'), 'utf8');
  assert.match(sccacheAction, /echo "CJPM_CJC_WRAPPER=\$SCCACHE_PATH"/);
  const env = packageTestEnvironment({ CJPM_CJC_WRAPPER: '/opt/sccache/bin/sccache', CJCJ_COMMIT: 'abc', PATH: '/bin' });
  assert.equal(env.CJPM_CJC_WRAPPER, '/opt/sccache/bin/sccache');
  assert.equal(env.CJCJ_COMMIT, undefined, 'a per-commit CJC* variable would defeat sccache across commits');
  assert.equal(env.PATH, '/bin');
  const testSdk = fs.readFileSync(path.join(repo, 'build/test-sdk.mjs'), 'utf8');
  assert.match(testSdk, /run\(cjpm, argv, \{ cwd: tree, env: packageTestEnvironment\(env\) \}\)/);
  for (const argv of packageTestCommands('all', '/reports', '/target'))
    assert.ok(!argv.includes('--opt-level'), 'cjpm test rejects --opt-level at the pinned cjcj-tools');
});

test('Release reuses only full Prepare stage 2 uploads stamped for the target sources', () => {
  const inputs = {mode: 'verify', bootstrap: 'full', prepareRunId: '100', version: '0.0.8'};
  const native = computeReleasePlan(inputs).prepare_artifacts;
  const fingerprint = sha => (sha === SHA_C ? '0' : '1').repeat(64);
  const stage2 = CI_SDK_PLATFORMS.map(p => 'prepare-stage2-' + p);
  const pinsText = JSON.stringify(loadPins());
  function resolve({overrides = {}, prep = {}, uploads = stage2, stamp = fingerprint(SHA_A),
    full = 'success', upload = 'success', result = 'success', hash = fingerprint} = {}) {
    const jobs = ['x64', 'arm64'].map(arch => ({name: 'bootstrap-' + arch, conclusion: result, steps: [
      {name: 'Select the full bootstrap compiler', conclusion: full},
      {name: 'Stage 2 source_fingerprint=' + stamp, conclusion: upload},
    ]}));
    const gh = fakeGh({
      runs: {100: {...prepareRun(SHA_A), display_title: 'Prepare', status: 'completed',
        event: 'workflow_dispatch', head_repository: {full_name: OWNER}, ...prep}},
      artifacts: {100: [...native, ...uploads, 'ci-sdk-linux-x64', 'ci-sdk-linux-aarch64']},
      jobs: {100: jobs}, pins: {[SHA_A]: pinsText},
      lists: {'prepare.yml': [[100, SHA_A, 'success', 'workflow_dispatch', PREPARE_PATH, 'Prepare']],
        'ci.yml': [[42, SHA_A, 'success', 'push', CI_PATH, 'CI']]},
    });
    return resolveReleasePlan({...inputs, ...overrides}, {repo: OWNER, sha: SHA_B, pinsText, gh, fingerprint: hash});
  }
  for (const overrides of [{}, {prepareRunId: 'auto'}, {mode: 'publish-release'}]) {
    const plan = resolve({overrides});
    assert.equal(plan.run_stage2, false);
    assert.deepEqual(plan.prepare_stage2, CI_SDK_PLATFORMS);
    assert.deepEqual(plan.stage2_matrix.include, []);
    assert.equal(plan.linux_sdk_artifact, 'prepare-stage2-linux-x64');
    assert.equal(plan.linux_sdk_run_id, '100');
    assert.equal(plan.cross_stage2_artifact_prefix, 'prepare-stage2-');
    assert.equal(plan.cross_stage2_run_id, '100');
    assert.equal(plan.cross_needs_core, false);
    for (const name of stage2) assert.ok(plan.required_artifacts['100'].includes(name));
    if (overrides.mode) assert.equal(plan.ci_run_id, '42');
  }
  const partial = resolve({uploads: stage2.slice(0, 1)});
  assert.deepEqual(partial.stage2_matrix.include.map(row => row.platform), ['linux-aarch64']);
  assert.equal(partial.cross_stage2_run_id, '100');
  for (const bad of [
    {uploads: []}, {stamp: 'f'.repeat(64)}, {upload: 'skipped'}, {result: 'failure'}, {full: 'skipped'},
    {prep: {head_sha: SHA_C}}, {prep: {head_branch: 'topic'}}, {prep: {display_title: 'Prepare [override: runtime=x]'}},
    {prep: {event: 'pull_request'}}, {prep: {head_repository: undefined}},
    {prep: {status: 'in_progress'}}, {hash: () => { throw Error('missing Git tree'); }},
  ]) {
    const plan = resolve(bad);
    assert.deepEqual(plan.prepare_stage2, []);
    assert.deepEqual(plan.stage2_matrix.include.map(row => row.platform), CI_SDK_PLATFORMS, JSON.stringify(bad));
    assert.equal(plan.cross_stage2_run_id, '');
  }
  const overrides = {resume: 'stage2=100'};
  const resumed = resolve({overrides});
  assert.equal(resumed.core_input_artifact_prefix, 'prepare-stage2-');
  assert.equal(resumed.core_input_run_id, '100');
  assert.throws(() => resolve({overrides, stamp: '0'.repeat(64)}), /resume.stage2/);
});

test('Prepare uploads stage 2 once with Release refs and fingerprint metadata for each Linux lane', () => {
  const prepare = workflow('prepare').jobs;
  assert.equal(prepare.plan.outputs.source_fingerprint, '${{ steps.source.outputs.source_fingerprint }}');
  for (const arch of ['x64', 'arm64']) {
    const {steps} = prepare['bootstrap-' + arch];
    const uploads = steps.filter(s => s.with?.path === 'stage2.tar' && s.uses?.startsWith('actions/upload-artifact'));
    assert.equal(uploads.length, 1);
    assert.equal(uploads[0].name, 'Stage 2 source_fingerprint=${{ needs.plan.outputs.source_fingerprint }}');
    assert.equal(uploads[0].with.name, 'prepare-stage2-${{ env.PLATFORM }}');
    assert.match(steps.find(s => s.name === 'Archive the stage 2 SDK').run, /cp .*\{llvm,runtime\}\.ref .*stage2/);
    assert.match(steps.find(s => s.id === 'stage2_cache').with.key, /^stage2-v2-/);
  }
  const jobs = workflow('release').jobs;
  for (const job of ['host-sdk-linux-x64', 'host-sdk-linux-aarch64', 'host-sdk-windows-x64', 'host-sdk-core-darwin']) {
    assert.match(jobs[job].with.sdk_artifact, /prepare_stage2.*prepare-stage2-/);
    assert.match(jobs[job].with.sdk_run_id, /prepare_stage2.*prepare_run_id/);
  }
});

test('every workflow build-runtime and build-extras invocation isolates cjpm from rebuilt runtimes', () => {
  // Published hostSdk cjpm binaries can differ in runtime symbol exports from the runtime under
  // construction (e.g. removed POSIX/libc forwarding stubs). Any workflow step running cjpm against
  // a stage2/host-sdk-core tree must supply a self-consistent --host-sdk or --cjpm-sdk.
  const workflows = {
    release: workflow('release').jobs,
    'release-host-sdk': workflow('release-host-sdk').jobs,
    prepare: workflow('prepare').jobs,
    ci: workflow('ci').jobs,
  };
  let runtimeCalls = 0;
  let extrasCalls = 0;
  for (const [wf, jobs] of Object.entries(workflows)) {
    for (const [jobName, job] of Object.entries(jobs)) {
      const steps = job.steps ?? [];
      for (const step of steps) {
        const lines = String(step.run ?? '').split('\n').map((l) => l.trim());
        for (const line of lines) {
          if (/\bnode build\/build-runtime\.mjs\b/.test(line)) {
            runtimeCalls++;
            // Only ci.yml FAST_CI runs build-runtime before installing the new runtime into an
            // unmodified Prepare CI SDK whose cjpm and runtime already match.
            const isFastCiSeeded = wf === 'ci' && jobName === 'build-and-smoke'
              && step.name === 'Build and smoke test this checkout (fast incremental)';
            if (!isFastCiSeeded) {
              assert.match(line, /--host-sdk\s+\S+/, `${wf}/${jobName}/${step.name}: missing --host-sdk on build-runtime`);
            }
          }
          if (/\bnode build\/build-extras\.mjs\b/.test(line)) {
            extrasCalls++;
            // Darwin cross-builds use --host-sdk ../linux-sdk for the Linux cjc compiler, so they
            // must separately pass --cjpm-sdk ../linux-host for the self-consistent Linux cjpm.
            if (/--host-sdk\s+\.\.\/linux-sdk\b/.test(line)) {
              assert.match(line, /--cjpm-sdk\s+\.\.\/linux-host\b/,
                `${wf}/${jobName}/${step.name}: Darwin cross build-extras must isolate cjpm via --cjpm-sdk ../linux-host`);
            } else {
              assert.match(line, /--(?:host|cjpm)-sdk\s+\S+/,
                `${wf}/${jobName}/${step.name}: missing --host-sdk or --cjpm-sdk on build-extras`);
            }
          }
        }
      }
    }
  }
  assert.ok(runtimeCalls >= 10, `expected >= 10 workflow build-runtime calls, saw ${runtimeCalls}`);
  assert.ok(extrasCalls >= 10, `expected >= 10 workflow build-extras calls, saw ${extrasCalls}`);

  // Verify each of the four cross/host release sites stages the host SDK before invoking cjpm.
  const release = workflows.release;
  for (const jobName of ['cjpm-host', 'cjpm-host-from-core']) {
    const text = release[jobName].steps.map((s) => s.run ?? '').join('\n');
    assert.match(text, /setup\.mjs host-sdk --platform "\$PLATFORM" --out \.\.\/seed-host/, jobName);
    assert.match(text, /build-extras\.mjs --only cjpm --sdk \.\.\/cjpm-host --host-sdk \.\.\/seed-host --sources \.\.\/src/, jobName);
  }
  for (const jobName of ['cross-std-linux', 'cross-std-darwin', 'cross-std-linux-from-core', 'cross-std-darwin-from-core']) {
    const steps = release[jobName].steps;
    const hostIdx = steps.findIndex((s) => /setup\.mjs host-sdk --platform "\$PLATFORM" --out \.\.\/seed-host/.test(s.run ?? ''));
    const buildIdx = steps.findIndex((s) => /build-runtime\.mjs\b/.test(s.run ?? ''));
    assert.ok(hostIdx >= 0 && hostIdx < buildIdx, `${jobName}: stage ../seed-host before build-runtime`);
    assert.equal(steps[hostIdx].if, "steps.cross_cache_restore.outputs.cache-hit != 'true'", jobName);
    assert.match(steps[buildIdx].run, /build-runtime\.mjs --sdk \.\.\/stage2 --host-sdk \.\.\/seed-host --cross "\$TARGET"/, jobName);
  }
  const hostCore = workflows['release-host-sdk']['host-sdk-core'].steps;
  const stage3 = hostCore.find((s) => s.name === 'Build stage 3');
  const rebuildRt = hostCore.find((s) => s.name === 'Rebuild pure-Cangjie runtime for the host SDK');
  assert.doesNotMatch(stage3.run, /rm -rf[^\n]*\.\.\/linux-host/, 'keep ../linux-host alive until after post-stage3 runtime rebuild');
  assert.match(rebuildRt.run, /host_sdk=\.\.\/base\/host[\s\S]*host_sdk=\.\.\/linux-host[\s\S]*build-runtime\.mjs[^\n]*--host-sdk "\$host_sdk"/);
});

test('browser-wasm-sdk workflow fails closed on upstream jobs and requires matching release tag and repository', () => {
  const { jobs } = workflow('browser-wasm-sdk');
  assert.match(jobs['package-browser-sdk'].if, /needs\.verify-browser-sdk\.result == 'success'/);
  assert.doesNotMatch(jobs['package-browser-sdk'].if, /!cancelled\(\)/);
  assert.match(jobs['publish-browser-sdk'].if, /needs\.package-browser-sdk\.result == 'success'/);
  assert.doesNotMatch(jobs['publish-browser-sdk'].if, /!cancelled\(\)/);
  assert.equal(jobs['publish-browser-sdk'].env.GH_REPO, '${{ github.repository }}');
  const uploadRun = jobs['publish-browser-sdk'].steps.map((s) => s.run ?? '').join('\n');
  assert.match(uploadRun, /\[\[ "\$RELEASE_TAG" == "v\$\{VERSION\}" \]\]/);
  assert.match(uploadRun, /gh release upload "\$RELEASE_TAG"[^\n]*--repo "\$GH_REPO"/);
});
