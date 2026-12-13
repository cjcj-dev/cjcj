// Unit and contract tests for build/ci/* and build/ci.mjs: the Node modules that
// own every runner table, matrix, dispatch default and inline script the
// workflows used to carry.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { repo } from '../../build/common.mjs';
import { versionNeeds } from './fixtures/elf.mjs';
import {
  ALL_PLATFORMS,
  CI_HOSTS,
  CI_PREPARE_ARTIFACTS,
  CI_SDK_PLATFORM,
  CORE_HOSTS,
  CROSS_STD_TARGETS,
  DISPATCH_DEFAULTS,
  NATIVE_HOSTS,
  PREPARE_BOOTSTRAPS,
  RELEASE_BOOTSTRAPS,
  RELEASE_SEEDS,
  RELEASE_MODES,
  RESUME_KEYS,
} from '../../build/ci/config.mjs';
import {
  formatOutputs,
  isPlatformSubset,
  parsePlatforms,
  parseReleaseMode,
  parseResume,
  parseReuseLlvm,
  parseSourceRefs,
  planCi,
  planPrepare,
} from '../../build/ci/plans.mjs';
import { canonicalJson, isOverrideRun, resolveCiAttestation, resolvePrepareRun, resolvePreparePlan, resolveSeedRun } from '../../build/ci/runs.mjs';
import { overlayPlan, readRefs, sdkRefDir, unpackBase, unpackSeed, unpackSdk } from '../../build/ci/artifacts.mjs';
import { parseChecks, smokePrograms, smokeSdk } from '../../build/ci/smoke.mjs';
import { checkPins, pinOutputs, readPins } from '../../build/ci/pins.mjs';
import { resolveSccachePath, sccacheReport, summarizeSccacheStats } from '../../build/ci/sccache.mjs';
import { SUBCOMMANDS, parseBool } from '../../build/ci.mjs';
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
function fakeGh({ runs = {}, lists = {}, artifacts = {}, pins = {} } = {}) {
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
    if ((m = url.match(/^repos\/o\/r\/actions\/workflows\/([a-z]+\.yml)\/runs\?(.*)$/))) {
      assert.match(m[2], /&status=success&per_page=\d+$/);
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
  assert.deepEqual(planPrepare({}).native_matrix.include, [
    { platform: 'linux-aarch64', runner: 'ubuntu-22.04-arm' },
    { platform: 'darwin-arm64', runner: 'macos-15' },
    { platform: 'darwin-x64', runner: 'macos-15' },
    { platform: 'windows-x64', runner: 'windows-2025' },
  ]);
  // darwin-x64 has its own Rosetta job; the other four are native hosts.
  assert.deepEqual(NATIVE_HOSTS.map((h) => h.platform), ['linux-x64', 'linux-aarch64', 'darwin-arm64', 'windows-x64']);
  assert.deepEqual(CORE_HOSTS.find((h) => h.platform === 'windows-x64'), { platform: 'windows-x64', runner: 'ubuntu-24.04', seed_platform: 'linux-x64' });
  assert.equal(NATIVE_HOSTS.find((h) => h.platform === 'windows-x64').runner, 'windows-2025');
  assert.equal(CROSS_STD_TARGETS.length, 7);
  assert.deepEqual(
    CROSS_STD_TARGETS.filter((target) => target.host === 'linux-x64')
      .map(({ target, runner }) => [target, runner]),
    [
      ['android-aarch64', 'ubuntu-24.04'],
      ['ohos-aarch64', 'ubuntu-24.04'],
      ['ohos-x86_64', 'ubuntu-24.04'],
      ['wasm32-wasi', 'ubuntu-24.04'],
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

  assert.equal(parseReuseLlvm(''), 'auto');
  assert.equal(parseReuseLlvm('none'), 'none');
  assert.equal(parseReuseLlvm('123'), '123');
  assert.throws(() => parseReuseLlvm('latest'), /invalid reuse_llvm 'latest'/);
});

test('planPrepare gates the CI SDK and forwards source refs', () => {
  const plan = planPrepare({ platforms: 'darwin-x64', sourceRefs: `runtime=${SHA_B}`, reuseLlvm: 'none' });
  assert.deepEqual(plan, {
    bootstrap_mode: 'auto',
    linux_runner: 'ubuntu-22.04',
    build_other: true,
    native_matrix: { include: [{ platform: 'darwin-x64', runner: 'macos-15' }] },
    build_ci_sdk: false,
    llvm_ref: '',
    runtime_ref: SHA_B,
    reuse_llvm: 'none',
  });
  assert.equal(planPrepare({ platforms: 'linux-x64' }).build_ci_sdk, true);
  assert.equal(
    formatOutputs(plan, ['build_ci_sdk', 'native_matrix']),
    'build_ci_sdk=false\nnative_matrix={"include":[{"platform":"darwin-x64","runner":"macos-15"}]}\n',
  );
  assert.throws(() => formatOutputs(plan, ['nope']), /missing output 'nope'/);
  assert.throws(() => formatOutputs({ x: 'a\nb' }), /single-line/);
});

test('pins helpers export tool versions and validate the pins schema', () => {
  const pins = readPins();
  assert.deepEqual(pinOutputs(pins), { node: pins.toolchains.node, sccache: pins.toolchains.sccache });
  assert.deepEqual(checkPins(pins, ALL_PLATFORMS), []);
  const broken = structuredClone(pins);
  delete broken.repos.llvm;
  assert.ok(checkPins(broken, ALL_PLATFORMS).some((problem) => /llvm/.test(problem)));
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
  assert.ok(gh.calls.some((args) => args.some((arg) => /prepare\.yml\/runs\?branch=master&status=success/.test(arg))));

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
  const pinsBySha = { [SHA_A]: pinsText, [SHA_B]: '{"repos":{}}', [SHA_C]: pinsText };
  let gh = fakeGh({ lists, pins: pinsBySha, artifacts: { 500: darwinOnly, 400: all, 300: all, 200: all } });
  assert.deepEqual(
    resolvePrepareRun({ repo: OWNER, requested: '', preferPins: true, pinsText, requiredArtifacts: all, gh }),
    { runId: '300', reason: 'auto-pins-match' },
  );
  // Pins bumped before Prepare reran: fall back to the newest complete run instead of failing.
  gh = fakeGh({ lists, pins: { ...pinsBySha, [SHA_A]: '{"repos":{"x":1}}' }, artifacts: { 500: darwinOnly, 400: all, 300: all, 200: all } });
  const logs = [];
  assert.deepEqual(
    resolvePrepareRun({ repo: OWNER, requested: 'auto', preferPins: true, pinsText, requiredArtifacts: all, gh, log: (l) => logs.push(l) }),
    { runId: '400', reason: 'auto-latest' },
  );
  assert.match(logs[0], /^PREPARE_AUTO run_id=400 .*newest complete run/);
  // Unreadable pins are a non-match, not an error.
  gh = fakeGh({ lists, pins: {}, artifacts: { 500: darwinOnly, 400: all, 300: all, 200: all } });
  assert.deepEqual(resolvePrepareRun({ repo: OWNER, requested: '', preferPins: true, pinsText, requiredArtifacts: all, gh }), { runId: '400', reason: 'auto-latest' });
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
  const dir = tmp('ci-unpack-seed-');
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
    assert.equal(fs.readFileSync(outputFile, 'utf8'), 'save=true\n');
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
    let result = cli(['plan-prepare', '--github-output', output], { INPUT_PLATFORMS: 'darwin-x64', INPUT_REUSE_LLVM: '' });
    assert.equal(result.status, 0, result.stderr);
    const lines = fs.readFileSync(output, 'utf8').trim().split('\n');
    assert.deepEqual(lines, [
      'bootstrap_mode=full',
      'linux_runner=ubuntu-22.04',
      'build_other=true',
      'native_matrix={"include":[{"platform":"darwin-x64","runner":"macos-15"}]}',
      'build_ci_sdk=false',
      'llvm_ref=',
      'runtime_ref=',
      'reuse_llvm=auto',
      'seed=null',
    ]);

    result = cli(['pins', '--github-output', output]);
    assert.equal(result.status, 0, result.stderr);
    const tools = readPins().toolchains;
    assert.match(result.stdout, new RegExp(`^node=${tools.node}\nsccache=${tools.sccache}\n$`));

    result = cli(['check-pins']);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /build\/pins.json OK/);

    for (const [args, env, message] of [
      [[], {}, /^::error::usage: node build\/ci.mjs <pins\|/m],
      [['bogus'], {}, /^::error::usage:/m],
      [['plan-ci', 'extra'], {}, /unexpected positional arguments: extra/],
      [['plan-prepare'], { INPUT_REUSE_LLVM: 'latest' }, /::error::invalid reuse_llvm 'latest'/],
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
    for (const [, sub] of String(step.run ?? '').matchAll(/node build\/ci\.mjs ([a-z-]+)/g)) {
      assert.ok(Object.hasOwn(SUBCOMMANDS, sub), `${file}: unknown build/ci.mjs ${sub}`);
      used.add(sub);
    }
  }
  assert.deepEqual([...used].sort(), Object.keys(SUBCOMMANDS).sort(), 'every subcommand is used by a workflow');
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
  assert.ok(Object.keys(release).length <= 7);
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
  assert.deepEqual(Object.keys(setup.inputs).sort(), ['architecture', 'rosetta', 'swap']);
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

const cleanReleaseTitle = (mode = 'verify', id = 90, sha = SHA_A) =>
  `Release [clean-v1:${mode}:${id}:${sha}]`;

function seedFixture(workflow, names, { info = {}, newer = [], mutate = () => {} } = {}) {
  const run = {
    id: 90, head_sha: SHA_A, head_branch: 'master', head_repository: { full_name: OWNER },
    display_title: workflow === 'release' ? cleanReleaseTitle() : 'Prepare',
    path: `.github/workflows/${workflow}.yml`, event: 'workflow_dispatch', conclusion: 'success', ...info,
  };
  const candidates = [...newer.map(fields => ({ ...run, ...fields })), run];
  const api = fakeGh({
    runs: { ...Object.fromEntries(candidates.map(row => [row.id, row])), 100: prepareRun() },
    lists: {
      [workflow + '.yml']: candidates.map(row =>
        [row.id, row.head_sha, row.conclusion, row.event, row.path, row.display_title, row.head_branch]),
      'ci.yml': [[42, SHA_B, 'success', 'push', CI_PATH, 'CI']],
    },
    artifacts: { ...Object.fromEntries(candidates.map(row => [row.id, names])), 100: computeReleasePlan().prepare_artifacts },
  });
  return (args) => {
    if (args.includes('--slurp')) {
      assert.ok(args.includes('--paginate'));
      const candidate = candidates.find(row => args.includes(`repos/o/r/actions/runs/${row.id}/artifacts?per_page=100`));
      assert.ok(candidate);
      const firstId = candidate === run ? 800 : 900;
      const records = names.map((name, index) => ({
        name, id: firstId + index, digest: 'sha256:' + 'a'.repeat(64), expired: false,
        workflow_run: { id: candidate.id, head_sha: candidate.head_sha, head_branch: 'master' },
      }));
      mutate(records);
      return JSON.stringify([{ artifacts: records.slice(0, 1) }, { artifacts: records.slice(1) }]);
    }
    return api(args);
  };
}

test('Prepare partitions hosts and gates all four cold stages on the resolved mode', () => {
  const jobs = workflow('prepare').jobs;
  assert.deepEqual(jobs['ci-sdk'].needs, ['plan', 'native-base-linux-x64']);
  assert.deepEqual(jobs['native-base-linux-x64'].steps, jobs['native-base-other'].steps);
  assert.equal(jobs['native-base-other'].if, "needs.plan.outputs.build_other == 'true'");
  assert.equal(jobs['native-base-linux-x64'].if, jobs['ci-sdk'].if);
  for (const platforms of ['all', ...ALL_PLATFORMS, 'windows-x64,linux-x64']) {
    const plan = planPrepare({ platforms });
    const other = parsePlatforms(platforms).filter(p => p !== 'linux-x64');
    assert.deepEqual(plan.native_matrix.include.map(row => row.platform), other);
    assert.equal(plan.build_other, other.length > 0);
    assert.equal(plan.build_ci_sdk, parsePlatforms(platforms).includes('linux-x64'));
  }
  const stages = jobs['ci-sdk'].steps.filter(step => step.run?.includes('--stage '));
  assert.equal(stages.length, 6);
  for (const step of stages.slice(0, 4)) assert.equal(step.if, "needs.plan.outputs.bootstrap_mode == 'full'");
  for (const step of stages.slice(4)) assert.equal(step.if, undefined);
  assert.equal(jobs['ci-sdk'].steps.find(s => s.run?.includes('unpack-seed')).if, "needs.plan.outputs.bootstrap_mode == 'seed'");
});

test('Prepare auto and required seeds select a verified prior run, full bypasses discovery', () => {
  const name = 'ci-sdk-linux-x64';
  const gh = seedFixture('prepare', [name]);
  for (const bootstrapMode of ['auto', 'seed']) {
    const plan = resolvePreparePlan(planPrepare({ bootstrapMode }), { repo: OWNER, gh });
    assert.equal(plan.bootstrap_mode, 'seed');
    assert.equal(plan.seed.sha, SHA_A);
    assert.equal(plan.seed.artifacts[name].id, '800');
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

test('seed discovery skips ineligible runs and fails closed on invalid explicit provenance', () => {
  const options = { repo: OWNER, workflow: 'release', requiredArtifacts: RELEASE_SEEDS };
  for (const fixture of [
    { info: { path: CI_PATH } }, { info: { conclusion: 'failure' } },
    { info: { head_branch: 'feature' } }, { info: { head_repository: { full_name: 'other/fork' } } },
    { info: { head_sha: 'bad' } }, { info: { event: 'pull_request' } },
    { mutate: rows => rows.pop() }, { mutate: rows => rows.push(rows[0]) },
    { mutate: rows => { rows[0].digest = ''; } }, { mutate: rows => { rows[0].expired = true; } },
    { mutate: rows => { rows[0].workflow_run.head_sha = SHA_C; } },
    { mutate: rows => { rows[0].workflow_run.id = 80; } },
  ]) {
    const gh = seedFixture('release', RELEASE_SEEDS, fixture);
    assert.equal(resolveSeedRun({ ...options, gh }), null);
    assert.throws(() => resolveSeedRun({ ...options, gh, requested: '90' }), /prior green master/);
  }
  const gh = seedFixture('release', RELEASE_SEEDS);
  for (const currentRunId of ['89', '90'])
    assert.equal(resolveSeedRun({ ...options, currentRunId, gh }), null);
  assert.throws(() => resolveSeedRun({ ...options, gh: () => { throw Error('API failure'); } }), /API failure/);
});

function publishWithSeed(gh, seedRunId = '') {
  return resolveReleasePlan({ mode: 'publish-release', prepareRunId: '100', seedRunId },
    { repo: OWNER, sha: SHA_B, currentRunId: '101', gh });
}

test('Release provenance: auto skips a newer legacy run and selects the next clean producer', () => {
  const gh = seedFixture('release', RELEASE_SEEDS, {
    newer: [{ id: 91, head_sha: SHA_C, display_title: 'Release' }],
  });
  const plan = publishWithSeed(gh);
  assert.equal(plan.seed_run_id, '90');
  assert.equal(plan.seed.sha, SHA_A);
  assert.equal(plan.core_input_run_id, '90');
  assert.equal(plan.seed.artifacts[RELEASE_SEEDS[0]].id, '800');
});

test('Release provenance: auto falls back to full bootstrap when only legacy runs exist', () => {
  const gh = seedFixture('release', RELEASE_SEEDS, { info: { display_title: 'Release' } });
  const plan = publishWithSeed(gh);
  assert.equal(plan.bootstrap_mode, 'full');
  assert.equal(plan.seed, null);
  assert.equal(plan.seed_run_id, '');
  assert.equal(plan.run_stage2, true);
  assert.equal(plan.core_input_artifact_prefix, 'stage2-sdk-');
  assert.equal(plan.required_artifacts['90'], undefined);
});

test('Release provenance: explicit legacy ID is rejected even with valid artifacts', () => {
  const gh = seedFixture('release', RELEASE_SEEDS, { info: { display_title: 'Release' } });
  assert.throws(() => publishWithSeed(gh, '90'), /seed_run_id 90 must be a prior green master release/);
});

for (const [selector, id] of [['auto', ''], ['explicit', '90']]) {
  test(`Release provenance: ${selector} pins all three artifacts from a clean producer to its run and SHA`, () => {
    for (const [mode, spec] of Object.entries(RELEASE_MODES)) {
      if (mode !== 'verify' && !spec.publish) continue;
      const gh = seedFixture('release', RELEASE_SEEDS, { info: { display_title: cleanReleaseTitle(mode) } });
      const plan = publishWithSeed(gh, id);
      assert.equal(plan.bootstrap_mode, 'seed', mode);
      assert.equal(plan.run_stage2, false);
      assert.equal(plan.seed.runId, '90');
      assert.equal(plan.seed.sha, SHA_A);
      assert.deepEqual(plan.seed.artifacts, Object.fromEntries(RELEASE_SEEDS.map((name, index) =>
        [name, { id: String(800 + index), digest: 'sha256:' + 'a'.repeat(64) }])));
    }
  });
}

test('Release provenance: auto rechecks the run details even when the list advertises a clean producer', () => {
  const api = seedFixture('release', RELEASE_SEEDS);
  const gh = args => {
    const response = api(args);
    if (!args.includes('repos/o/r/actions/runs/90')) return response;
    return JSON.stringify({ ...JSON.parse(response), display_title: 'Release' });
  };
  assert.equal(publishWithSeed(gh).bootstrap_mode, 'full');
});

test('Release provenance: auto and explicit reject missing, mismatched or ambiguous clean markers', () => {
  for (const display_title of [
    undefined, '', cleanReleaseTitle('fast'), cleanReleaseTitle('unknown'),
    cleanReleaseTitle('verify', 91), cleanReleaseTitle('verify', 90, SHA_C),
    cleanReleaseTitle() + ' [fast]', cleanReleaseTitle() + ' [resume: enabled]',
    cleanReleaseTitle() + ' [subset: platforms]', cleanReleaseTitle() + ' [override: prepare]',
  ]) {
    const gh = seedFixture('release', RELEASE_SEEDS, { info: { display_title } });
    assert.equal(publishWithSeed(gh).bootstrap_mode, 'full', String(display_title));
    assert.throws(() => publishWithSeed(gh, '90'), /seed_run_id 90 must be a prior green master release/);
  }
});

test('Release run-name tags disqualify fast, resumed, filtered and overridden seeds', () => {
  const title = workflow('release')['run-name'];
  const clean = [
    "Release ${{ (inputs.mode == 'verify' || startsWith(inputs.mode, 'publish-'))",
    "inputs.resume == ''", "inputs.platforms == ''", "inputs.prepare_run_id == 'auto'", "inputs.seed_run_id == ''",
    "format('[clean-v1:{0}:{1}:{2}]', inputs.mode, github.run_id, github.sha) || '' }}",
  ].join(' && ');
  assert.ok(title.replace(/\s+/g, ' ').startsWith(clean), title);
  const options = { repo: OWNER, workflow: 'release', requiredArtifacts: RELEASE_SEEDS };
  for (const [condition, tag] of [
    ["inputs.mode == 'fast'", '[fast]'],
    ["inputs.resume != ''", '[resume: enabled]'],
    ["inputs.platforms != ''", '[subset: platforms]'],
    ["inputs.prepare_run_id != 'auto'", '[override: prepare]'],
    ["inputs.seed_run_id != ''", '[override: seed]'],
  ]) {
    assert.ok(title.includes(`${condition} && '${tag}'`));
    const gh = seedFixture('release', RELEASE_SEEDS, { info: { display_title: 'Release ' + tag } });
    assert.equal(resolveSeedRun({ ...options, gh }), null);
    assert.throws(() => resolveSeedRun({ ...options, gh, requested: '90' }), /prior green master/);
  }
});

test('all seed publish modes consume only three old compilers and rebuild every target', () => {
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
      assert.equal(plan.darwin_x64_stage2_run_id, '');
      assert.equal(plan.darwin_x64_stage2_artifact, 'host-sdk-core-darwin-arm64');
      assert.deepEqual(plan.core_matrix.include, CORE_HOSTS);
      assert.deepEqual(plan.extras_matrix.include, NATIVE_HOSTS);
      assert.deepEqual(plan.cross_matrix.include, CROSS_STD_TARGETS);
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
  assert.match(release.package.steps.find(s => s.run?.includes('package-sdk.mjs')).run, /--verify-relocated/);
  assert.match(release.publish.if, /needs.package.result == 'success'/);
  const steps = release['host-sdk-core'].steps;
  const seed = steps.find(step => step.run?.includes('unpack-seed'));
  assert.equal(seed.if, "needs.plan.outputs.bootstrap_mode == 'seed'");
  assert.equal(seed.env.SEED, '${{ needs.plan.outputs.seed }}');
  assert.equal(steps.find(step => step.run?.includes('--fast-seed')).if, "needs.plan.outputs.bootstrap_mode != 'seed'");
});

test('Windows-only seed builds stage verified Linux tools before final std and stage 3', () => {
  const inputs = { platforms: 'windows-x64', seedRunId: '90' };
  const plan = computeReleasePlan({ ...inputs, prepareRunId: '100' });
  assert.deepEqual(plan.required_artifacts['100'], ['native-base-linux-x64', 'native-base-windows-x64']);
  assert.deepEqual(computeReleasePlan(inputs).prepare_artifacts, plan.required_artifacts['100']);
  assert.deepEqual(plan.core_matrix.include.map(row => row.seed_platform), ['linux-x64']);
  const core = workflow('release').jobs['host-sdk-core'];
  assert.deepEqual(core.needs, ['plan', 'stage2']);
  const download = core.steps.find(step => step.with?.name === 'native-base-linux-x64');
  assert.equal(download.if, "needs.plan.outputs.bootstrap_mode == 'seed' && matrix.platform == 'windows-x64'");
  assert.equal(download.with['run-id'], '${{ needs.plan.outputs.prepare_run_id }}');
  assert.equal(download.with.path, '../linux-base');
  const stage = core.steps.find(step => step.run?.includes('--native ../linux-base/native'));
  assert.equal(stage.if, download.if);
  assert.deepEqual(stage.run.split('\n'), [
    'node build/ci.mjs unpack-base --archive ../linux-base/native-base.tar --dir ../linux-base --verify',
    'node build/ci.mjs native-seed --dir ../stage2 --native ../linux-base/native --platform linux-x64',
    'rm -rf ../linux-base',
  ]);
  assert.ok(core.steps.indexOf(download) < core.steps.indexOf(stage));
  for (const name of ['Build final std', 'Build stage 3'])
    assert.ok(core.steps.indexOf(stage) < core.steps.findIndex(step => step.name === name));
});

test('Intel-only seed builds get current ARM64 core for final std, stage 3 and stdx', () => {
  const inputs = { platforms: 'darwin-x64', prepareRunId: '100' };
  const plan = computeReleasePlan({ ...inputs, seedRunId: '90' });
  assert.deepEqual(plan.required_artifacts['100'], ['native-base-darwin-arm64', 'native-base-darwin-x64']);
  assert.deepEqual(plan.core_matrix.include.map(row => row.platform), ['darwin-arm64']);
  assert.equal(plan.run_extras, false);
  assert.equal(plan.run_stage2, false);
  assert.equal(plan.darwin_x64_stage2_artifact, 'host-sdk-core-darwin-arm64');
  assert.equal(plan.darwin_x64_stage2_run_id, '');
  for (const [resume, artifact] of [['stage2=22', 'stage2-sdk-darwin-arm64'], ['core=22', 'host-sdk-core-darwin-arm64']]) {
    const resumed = computeReleasePlan({ ...inputs, resume });
    assert.equal(resumed.run_core, false);
    assert.equal(resumed.darwin_x64_stage2_artifact, artifact);
    assert.equal(resumed.darwin_x64_stage2_run_id, '22');
  }
  const jobs = workflow('release').jobs;
  const intel = jobs['host-sdk-darwin-x64'];
  assert.equal(intel.if, jobs['cross-std'].if.replace('run_cross', 'run_darwin_x64'));
  assert.ok(!intel.steps.some(step => step.run?.includes('unpack-seed')));
  const unpack = intel.steps.find(step => step.run?.includes('unpack-sdk'));
  assert.equal(unpack.if, undefined);
  assert.ok(unpack.run.includes('--verify required --match-base ../base'));
  const build = intel.steps.find(step => step.run?.includes('--only stdx'));
  assert.match(build.run, /--only stdx .*--host-sdk \.\.\/stage2/);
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

test('seed download stops after four transient errors or one permanent HTTP error', async t => {
  const root = tmp('retry-seed-');
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const seed = { artifacts: { sdk: { id: '800', digest: 'sha256:' + 'a'.repeat(64) } } };
  for (const [status, expected] of [[503, [1000, 2000, 4000]], [404, []]]) {
    const delays = [];
    let attempts = 0;
    const download = () => {
      attempts++;
      throw Error('gh: HTTP ' + status);
    };
    await assert.rejects(unpackSeed({
      repo: OWNER, dir: path.join(root, 'sdk'), name: 'sdk', seed, download, sleep: ms => delays.push(ms),
    }), /gh: HTTP/);
    assert.deepEqual(delays, expected);
    assert.equal(attempts, expected.length + 1);
    assert.deepEqual(fs.readdirSync(root), []);
  }
});

test('seed installer hashes the downloaded ZIP before extracting either SDK layout', async t => {
  const { createHash } = await import('node:crypto');
  const root = tmp('seed-zip-');
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  for (const [name, file, compiler] of [
    ['ci-sdk-linux-x64', 'ci-sdk.tar.gz', 'cangjie/bin/cjc'],
    ['host-sdk-linux-x64', 'host-sdk.tar', 'bin/cjc'],
  ]) {
    makeTar(root, file, { [compiler]: 'seed compiler' });
    const zip = spawnSync('zip', ['-q', '-', file], { cwd: root });
    assert.equal(zip.status, 0);
    const digest = 'sha256:' + createHash('sha256').update(zip.stdout).digest('hex');
    const seed = { runId: '90', sha: SHA_A, artifacts: { [name]: { id: '800', digest } } };
    const dir = path.join(root, name);
    const download = (cmd, args, { stdio }) => {
      assert.equal(cmd, 'gh');
      assert.deepEqual(args, ['api', 'repos/o/r/actions/artifacts/800/zip']);
      fs.writeFileSync(stdio[1], zip.stdout);
    };
    const delays = [];
    const flaky = (cmd, args, opts) => {
      if (delays.length) return download(cmd, args, opts);
      fs.writeFileSync(opts.stdio[1], Buffer.alloc(zip.stdout.length + 100));
      throw Error('connection reset');
    };
    await unpackSeed({ repo: OWNER, name, dir, seed, download: flaky, sleep: ms => delays.push(ms) });
    assert.deepEqual(delays, [1000]);
    assert.equal(fs.readFileSync(path.join(dir, 'bin/cjc'), 'utf8'), 'seed compiler');
    seed.artifacts[name].digest = 'sha256:' + '0'.repeat(64);
    await assert.rejects(unpackSeed({ repo: OWNER, name, dir, seed, download, sleep: assert.fail }), /digest mismatch/);
    assert.equal(fs.readFileSync(path.join(dir, 'bin/cjc'), 'utf8'), 'seed compiler');
  }
});

test('seed loader checks all three ABI ceilings on cjc and optional host runtime libraries', async t => {
  const { seedNeedsPrivateLoader } = await import('../../build/ci/seed.mjs');
  const sdk = tmp('loader-');
  t.after(() => fs.rmSync(sdk, { recursive: true, force: true }));
  const runtime = path.join(sdk, 'runtime/lib/linux_x86_64_cjnative');
  fs.mkdirSync(runtime, { recursive: true });
  const check = readelf => seedNeedsPrivateLoader(sdk, 'linux_x86_64_cjnative', readelf);
  const baseline = versionNeeds('GLIBC_2.35', 'GLIBCXX_3.4.30', 'CXXABI_1.3.13');
  assert.equal(check(file => {
    assert.equal(file, path.join(sdk, 'bin/cjc'));
    return baseline;
  }), false);
  for (const name of ['libcangjie-runtime.so', 'libboundscheck.so'])
    fs.writeFileSync(path.join(runtime, name), '');
  for (const name of ['cjc', 'libcangjie-runtime.so', 'libboundscheck.so']) {
    for (const need of ['GLIBC_2.36', 'GLIBCXX_3.4.31', 'CXXABI_1.3.14'])
      assert.equal(check(file => path.basename(file) === name ? versionNeeds(need) : baseline), true, name + need);
  }
  assert.equal(check(() => baseline), false);
});

test('native seed uses the selected AST, schema and tools and isolates newer Linux loaders', async t => {
  const { needsPrivateLoader, prepareNativeSeed } = await import('../../build/ci/seed.mjs');
  const versions = "Version needs section '.gnu.version_r' contains 1 entry:\n" +
    '  0x0000: Version: 1  File: libc.so.6  Cnt: 1\n' +
    '  0x0010: Name: GLIBC_2.38  Flags: none  Version: 3\n';
  assert.equal(needsPrivateLoader(versions, '2.35'), true);
  assert.equal(needsPrivateLoader(versions, '2.39'), false);
  assert.equal(needsPrivateLoader(versions.replace('2.38', '2.35'), '2.35'), false);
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
    'third_party/flatbuffers/bin/flatc', 'third_party/llvm/bin/opt'];
  for (const file of files) put(path.join(native, file), 'current');
  put(path.join(native, 'libcangjie-ast-support.a'), 'current');
  put(path.join(sdk, 'third_party/llvm/bin/obsolete'), 'seed');
  const host = { os: 'darwin', tuple: 'tuple', key: 'linux-x64' };
  await prepareNativeSeed(sdk, native, host);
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
    await assert.rejects(prepareNativeSeed(sdk, native, host), error);
    assert.equal(fs.existsSync(probeDir()), false);
  }
});

test('a rejected LLVM cache hit falls back to the prior Prepare archive in the same workspace', t => {
  const root = tmp('llvm-fallback-');
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const cwd = path.join(root, 'workspace');
  const base = path.join(root, 'base');
  const prior = path.join(root, 'prior-native-base');
  for (const dir of [cwd, base, prior]) fs.mkdirSync(dir);
  fs.mkdirSync(path.join(cwd, 'build'));
  fs.copyFileSync(path.join(repo, 'build/setup.mjs'), path.join(cwd, 'build/setup.mjs'));
  fs.symlinkSync(path.join(repo, 'build/common.mjs'), path.join(cwd, 'build/common.mjs'));
  const opt = 'native/third_party/llvm/bin/opt';
  const fingerprint = 'a'.repeat(64);
  fs.writeFileSync(path.join(base, 'llvm-inputs.sha256'), fingerprint);
  makeTar(cwd, 'llvm-native.tar', { 'llvm-inputs.sha256': 'b'.repeat(64), [opt]: 'stale' });
  makeTar(prior, 'native-base.tar', { 'llvm-inputs.sha256': fingerprint, [opt]: 'current' });
  const steps = workflow('prepare').jobs['native-base-linux-x64'].steps;
  const run = id => {
    const output = path.join(root, id);
    const step = steps.find(step => step.id === id);
    const result = spawnSync('bash', ['-ec', step.run], {
      cwd, encoding: 'utf8', env: { ...process.env, PLATFORM: 'linux-x64', GITHUB_OUTPUT: output },
    });
    assert.equal(result.status, 0, result.stderr);
    return fs.readFileSync(output, 'utf8').trim();
  };
  assert.equal(run('cached_llvm'), 'reused=false');
  assert.equal(fs.existsSync(path.join(base, opt)), false);
  assert.equal(run('llvm_reuse'), 'reused=true');
  assert.equal(fs.readFileSync(path.join(base, opt), 'utf8'), 'current');
});

test('exact LLVM and cjbind caches are platform scoped and use only their own inputs', () => {
  const steps = workflow('prepare').jobs['native-base-other'].steps;
  const restore = steps.find(s => s.id === 'llvm_cache');
  const save = steps.find(s => s.uses?.includes('cache/save'));
  assert.deepEqual(restore.with, save.with);
  assert.equal(restore.if, "needs.plan.outputs.reuse_llvm == 'auto'");
  assert.equal(restore.with.key, 'llvm-native-v1-${{ env.PLATFORM }}-${{ steps.keys.outputs.fingerprint }}');
  assert.equal(restore.with['restore-keys'], undefined);
  assert.equal(steps.find(s => s.id === 'cjbind').with.key,
    'cjbind-v1-${{ env.PLATFORM }}-${{ steps.keys.outputs.cjbind_ref }}');
  assert.equal(steps.find(s => s.run?.includes('setup.mjs cjbind')).if, "steps.cjbind.outputs.cache-hit != 'true'");
});
