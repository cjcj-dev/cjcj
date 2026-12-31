import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { AUTO_SCAN_LIMIT, MAX_UNACQUIRED_ATTEMPTS, rerunUnacquired, resolveSeedRun } from '../../build/ci/runs.mjs';
import { APPLE_SDKS_PACK_RUNNER, DARWIN_SMOKE_ARM64_RUNNER, DARWIN_SMOKE_X64_RUNNER } from '../../build/ci/config.mjs';
import { planPrepare } from '../../build/ci/plans.mjs';
import { computeReleasePlan } from '../../build/release-plan.mjs';
import { installRosetta, ROSETTA_INSTALL_ATTEMPTS } from '../../build/setup.mjs';

function yaml(file) {
  const result = spawnSync('/usr/bin/python3', [
    '-c', 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))',
  ], { input: fs.readFileSync(path.join(repo, file)), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

const prepare = yaml('.github/workflows/prepare.yml');
const release = yaml('.github/workflows/release.yml');
const hostSdk = yaml('.github/workflows/release-host-sdk.yml');
const plans = ['seed', 'full'].map((bootstrap) => computeReleasePlan({ bootstrap }));
const SDK_CACHE = { path: '.apple-sdks/apple-sdks.tar.zst', key: 'apple-sdks-v2-macos15' };

/** Every runner label a Release job can request, with matrices and reusable workflows resolved. */
function releaseRunners(plan) {
  const runners = {};
  for (const [name, job] of Object.entries(release.jobs)) {
    const matrix = /plan\.outputs\.(\w+)/.exec(job.strategy?.matrix ?? '')?.[1];
    const resolve = (label) => {
      if (label !== '${{ matrix.runner }}') return [label];
      return plan[matrix].include.map(({ runner }) => runner);
    };
    if (job.uses) for (const [inner, { 'runs-on': label }] of Object.entries(hostSdk.jobs))
      runners[`${name}/${inner}`] = resolve(label === '${{ inputs.runner }}' ? job.with.runner : label);
    else runners[name] = resolve(job['runs-on']);
  }
  return runners;
}

test('apple-sdks-pack avoids the arm64 macOS pool while smoke-darwin splits arm64 on macos-26 and x64 on macos-15-intel', () => {
  assert.equal(APPLE_SDKS_PACK_RUNNER, 'macos-15-intel');
  assert.equal(DARWIN_SMOKE_ARM64_RUNNER, 'macos-26');
  assert.equal(DARWIN_SMOKE_X64_RUNNER, 'macos-15-intel');
  for (const [name, workflow] of Object.entries({ prepare, release })) {
    const { 'runs-on': runner, steps } = workflow.jobs['apple-sdks-pack'];
    assert.equal(runner, APPLE_SDKS_PACK_RUNNER, name);
    assert.ok(workflow.jobs['apple-sdks-pack']['timeout-minutes'] <= 20, `${name}: packing takes about 7 minutes`);
    const zstd = steps.findIndex((s) => s.run === 'command -v zstd || brew install zstd');
    const pack = steps.findIndex((s) => s.run === 'node build/setup.mjs apple-sdks');
    assert.ok(zstd >= 0 && zstd < pack, `${name} ensures zstd before packing`);
    assert.equal(steps[zstd].if, steps[pack].if, name);
    assert.equal(steps[zstd].env?.HOMEBREW_NO_AUTO_UPDATE, '1', name);
    assert.equal(steps[zstd].env?.HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK, '1', name);
    // An Intel host cannot execute the arm64 bootstrap SDK, so cjbind has to build natively.
    for (const { run = '' } of steps) assert.doesNotMatch(run, /darwin-arm64|--build-sdk/, name);
  }
  assert.equal(release.jobs['smoke-darwin'], undefined);
  assert.equal(release.jobs['smoke-darwin-arm64']['runs-on'], DARWIN_SMOKE_ARM64_RUNNER);
  assert.equal(release.jobs['smoke-darwin-x64']['runs-on'], DARWIN_SMOKE_X64_RUNNER);
});

test('Intel Apple SDK jobs avoid building uv with Homebrew and Prepare sets it up only for cjbind', () => {
  for (const [name, workflow] of Object.entries({ prepare, release })) {
    for (const { run = '' } of workflow.jobs['apple-sdks-pack'].steps)
      assert.doesNotMatch(run, /\bbrew\s+install\b[^\n]*\buv\b/, name);
  }
  const { steps } = prepare.jobs['apple-sdks-pack'];
  const uv = steps.findIndex(s => s.uses?.startsWith('astral-sh/setup-uv@'));
  const build = steps.findIndex(s => s.run?.includes('setup.mjs cjbind --platform darwin-x64'));
  assert.ok(uv >= 0 && uv < build, 'prebuilt uv must be on PATH before cjbind');
  assert.match(steps[uv].if, /cjbind_key != '' && .*cjbind_hit != 'true'/);
  assert.equal(steps[uv].if, steps[build].if);
});

test('Prepare reserves macOS only to fill missing Apple inputs', () => {
  const plan = planPrepare({});
  const mac = Object.entries(prepare.jobs).filter(([, job]) => {
    const runner = job['runs-on'];
    const key = /needs\.plan\.outputs\.(\w+_runner)/.exec(runner)?.[1];
    return /^macos-/.test(key ? plan[key] : runner);
  });
  assert.deepEqual(mac.map(([name]) => name), ['apple-sdks-pack']);
  const probe = prepare.jobs['apple-sdks-probe'], pack = prepare.jobs['apple-sdks-pack'];
  assert.equal(probe['runs-on'], 'ubuntu-24.04');
  assert.equal(pack['runs-on'], APPLE_SDKS_PACK_RUNNER);
  assert.equal(pack.needs, 'apple-sdks-probe');
  assert.equal(pack.if, "needs.apple-sdks-probe.outputs.hit != 'true'");
  assert.match(probe.if, /build_darwin_arm64.*\|\|.*build_darwin_x64/);
  const cache = { path: '.apple-sdks/apple-sdks.tar.zst', key: 'apple-sdks-v2-macos15' };
  const lookup = probe.steps.find(s => s.id === 'sdks');
  assert.equal(lookup.uses, 'actions/cache/restore@v6.1.0');
  assert.deepEqual(lookup.with, { ...cache, 'lookup-only': true });
  assert.ok(pack.steps.some(s => s.run === 'node build/setup.mjs apple-sdks'));
  assert.deepEqual(pack.steps.find(s => s.uses === 'actions/cache/save@v6.1.0').with, cache);
  for (const arch of ['arm64', 'x64']) {
    for (const kind of ['llvm-shard', 'native-base']) {
      const job = prepare.jobs[`${kind}-darwin-${arch}`];
      assert.ok(job.needs.includes('apple-sdks-probe') && job.needs.includes('apple-sdks-pack'));
      assert.match(job.if, /always\(\) && !cancelled\(\)/);
      assert.match(job.if, /needs.apple-sdks-probe.outputs.hit == 'true' \|\| needs.apple-sdks-pack.result == 'success'/);
      const restore = job.steps.find(s => s.with?.key === cache.key);
      assert.equal(restore.uses, 'actions/cache/restore@v6.1.0');
      assert.deepEqual(restore.with, { ...cache, 'fail-on-cache-miss': true });
      assert.match(restore.if, /startsWith\(env.PLATFORM, 'darwin-'\)/);
      assert.equal(job.steps[job.steps.indexOf(restore) + 1].run, 'node build/setup.mjs unpack-apple-sdks');
      if (kind === 'llvm-shard') assert.equal(job.strategy.matrix.shard, '${{ fromJSON(needs.plan.outputs.llvm_shards) }}');
      else assert.match(job.steps.find(s => s.with?.path === 'runtime-tests.tar').if, /env.PLATFORM, 'linux-'/);
    }
  }
});

test('Release reserves macOS only for smoke-darwin-{arm64,x64}, plus apple-sdks-pack on a cold cache', () => {
  for (const plan of [...plans, computeReleasePlan({ mode: 'fast', resume: 'seed=1' }), computeReleasePlan({ resume: 'core=1' })]) {
    const runners = releaseRunners(plan);
    for (const [name, labels] of Object.entries(runners))
      for (const label of labels) assert.match(label, /^(ubuntu-2[24]\.04(-arm)?|windows-2025|macos-15-intel|macos-26)$/, name);
    const mac = Object.keys(runners).filter((name) => runners[name].some((label) => label.startsWith('macos-')));
    assert.deepEqual(mac, ['apple-sdks-pack', 'smoke-darwin-arm64', 'smoke-darwin-x64']);
    // One runner each, no matrix.
    assert.deepEqual(runners['apple-sdks-pack'], [APPLE_SDKS_PACK_RUNNER]);
    assert.deepEqual(runners['smoke-darwin-arm64'], [DARWIN_SMOKE_ARM64_RUNNER]);
    assert.deepEqual(runners['smoke-darwin-x64'], [DARWIN_SMOKE_X64_RUNNER]);
    assert.ok(plan.stage2_matrix.include.every(({ platform }) => platform.startsWith('linux-')));
    // Darwin shards, core, extras, iOS and packages are all planned on Linux.
    for (const matrix of ['core_darwin_matrix', 'extras_darwin_matrix', 'cross_darwin_matrix', 'package_darwin_native_matrix', 'package_darwin_matrix', 'package_darwin_x64_matrix'])
      for (const { runner } of plan[matrix].include) assert.equal(runner, 'ubuntu-24.04', matrix);
  }
  assert.equal(release.jobs['stage2-darwin'], undefined);
  assert.deepEqual(Object.keys(hostSdk.jobs), ['stdlib-cache-probe', 'stdlib-shard', 'host-sdk-core']);
  for (const name of ['host-sdk-core-darwin', 'host-sdk-darwin-x64'])
    assert.equal(release.jobs[name].with.stdlib_shards, '[1,2,3,4]', name);
  // The former macOS runner cap no longer throttles these matrices.
  for (const name of ['cross-std-darwin', 'cross-std-darwin-from-core', 'package-darwin-native', 'package-darwin'])
    assert.equal(release.jobs[name].strategy['max-parallel'], undefined, name);
});

test('Release shares the Apple SDK cache entry with Prepare and restores it in every Darwin build', () => {
  const probe = release.jobs['apple-sdks-probe'], pack = release.jobs['apple-sdks-pack'];
  assert.equal(probe['runs-on'], 'ubuntu-24.04');
  assert.equal(probe.outputs.hit, '${{ steps.sdks.outputs.cache-hit }}');
  assert.deepEqual(probe.steps.map((s) => s.with), [{ ...SDK_CACHE, 'lookup-only': true }]);
  assert.deepEqual(probe.steps[0].with, prepare.jobs['apple-sdks-probe'].steps.find((s) => s.id === 'sdks').with);
  assert.equal(pack.needs, 'apple-sdks-probe');
  assert.equal(pack.if, "needs.apple-sdks-probe.outputs.hit != 'true'");
  assert.ok(pack.steps.some((s) => s.run === 'node build/setup.mjs apple-sdks'));
  assert.deepEqual(pack.steps.find((s) => s.uses === 'actions/cache/save@v6.1.0').with, SDK_CACHE);
  const ready = /needs\.apple-sdks-probe\.result == 'success' && \(needs\.apple-sdks-probe\.outputs\.hit == 'true' \|\| needs\.apple-sdks-pack\.result == 'success'\)/;
  // The extras assemble jobs only unpack and repack overlays.
  const assemble = ['host-sdk-extras-darwin', 'host-sdk-extras-darwin-x64'];
  const darwin = Object.keys(release.jobs).filter((name) =>
    /darwin/.test(name) && !/non-darwin|smoke/.test(name) && !assemble.includes(name));
  assert.equal(darwin.length, 11);
  for (const name of darwin) {
    const job = release.jobs[name];
    assert.match(job.if, ready, name);
    const groups = job.uses ? [hostSdk.jobs['stdlib-shard'].steps, hostSdk.jobs['host-sdk-core'].steps] : [job.steps];
    for (const steps of groups) {
      const at = steps.findIndex((s) => s.with?.key === SDK_CACHE.key);
      assert.equal(steps[at]?.uses, 'actions/cache/restore@v6.1.0', name);
      assert.deepEqual(steps[at].with, { ...SDK_CACHE, 'fail-on-cache-miss': true }, name);
      assert.equal(steps[at + 1].run, 'node build/setup.mjs unpack-apple-sdks', name);
      assert.equal(steps[at + 1].if, steps[at].if, name);
      // setup.mjs reads the exported SDK roots, so nothing may build or install before this.
      const build = steps.findIndex((s) => /build\/(build-|package-sdk|setup\.mjs deps)/.test(s.run ?? ''));
      assert.ok(at < build, name);
    }
  }
  const crossSteps = release.jobs['cross-std-darwin'].steps;
  assert.equal(crossSteps.find((s) => s.with?.key === SDK_CACHE.key).if, "matrix.kind == 'xcode-ios'");
  assert.match(crossSteps.find((s) => s.name === 'Install cross SDK').if, /&& matrix\.kind != 'xcode-ios'$/, 'no Xcode on Linux');
  assert.match(crossSteps.find((s) => s.name === 'Install build dependencies').run, /--target "\$TARGET"$/);
});

test('every downstream Release job propagates failures through always() && !cancelled()', () => {
  for (const [name, job] of Object.entries(release.jobs)) {
    if (['plan', 'stage2-linux', 'apple-sdks-probe', 'apple-sdks-pack'].includes(name)) continue;
    assert.match(job.if, /^\$\{\{ always\(\) && !cancelled\(\) && needs\.plan\.result == 'success' && /, name);
    // Each need must be judged by its result; a bare 'skipped' is accepted only when the plan skipped it.
    for (const need of [job.needs].flat().filter((n) => n !== 'plan'))
      assert.ok(job.if.includes(`needs.${need}.result == 'success'`), `${name} ignores ${need}`);
    const skips = job.if.match(/needs\.[\w-]+\.result == 'skipped'/g) ?? [];
    const planned = job.if.match(/\(needs\.plan\.outputs\.\w+ != '(?:true)?' && needs\.[\w-]+\.result == 'skipped'\)/g) ?? [];
    assert.equal(skips.length, planned.length, name);
  }
  for (const name of ['stdlib-shard', 'host-sdk-core']) assert.match(hostSdk.jobs[name].if, /always\(\) && !cancelled\(\)/, name);
});

test('smoke-darwin-arm64 (macos-26) and smoke-darwin-x64 (macos-15-intel) run both packaged Darwin SDKs natively in parallel and gate publish', () => {
  assert.equal(release.jobs['smoke-darwin'], undefined);
  const smokeArm64 = release.jobs['smoke-darwin-arm64'];
  const smokeX64 = release.jobs['smoke-darwin-x64'];
  assert.equal(smokeArm64['runs-on'], DARWIN_SMOKE_ARM64_RUNNER);
  assert.equal(smokeX64['runs-on'], DARWIN_SMOKE_X64_RUNNER);
  assert.equal(smokeArm64.strategy, undefined);
  assert.equal(smokeX64.strategy, undefined);
  assert.ok(smokeArm64['timeout-minutes'] <= 15, 'arm64 smoke takes under 5 minutes');
  assert.ok(smokeX64['timeout-minutes'] <= 15, 'x64 smoke takes under 5 minutes');
  assert.deepEqual(smokeArm64.needs, ['plan', 'package-darwin-native', 'package-darwin']);
  assert.deepEqual(smokeX64.needs, ['plan', 'package-darwin-x64']);
  assert.deepEqual(release.jobs['package-darwin-native'].needs, ['plan', 'host-sdk-extras-darwin', 'apple-sdks-probe', 'apple-sdks-pack']);
  assert.deepEqual(release.jobs['package-darwin-native'].steps, release.jobs['package-darwin'].steps);
  for (const need of ['package-darwin-native', 'package-darwin', 'package-darwin-x64'])
    assert.ok(release.jobs.publish.needs.includes(need), need);
  assert.match(smokeArm64.if, /needs\.plan\.outputs\.run_smoke_darwin_arm64 == 'true'/);
  assert.match(smokeX64.if, /needs\.plan\.outputs\.run_smoke_darwin_x64 == 'true'/);
  assert.ok(!smokeArm64.steps.some((s) => s['continue-on-error']));
  assert.ok(!smokeX64.steps.some((s) => s['continue-on-error']));

  const arm64Downloads = smokeArm64.steps.filter((s) => s.uses?.startsWith('actions/download-artifact@')).map((s) => s.with.name);
  assert.deepEqual(arm64Downloads, ['pkg-darwin-arm64',
    'pkg-${{ fromJSON(needs.plan.outputs.package_darwin_matrix).include[0].archiveKey }}']);
  const x64Downloads = smokeX64.steps.filter((s) => s.uses?.startsWith('actions/download-artifact@')).map((s) => s.with.name);
  assert.deepEqual(x64Downloads, ['pkg-darwin-x64']);

  const stepOf = (job, name) => job.steps.find((s) => s.name === name);
  const wasm = stepOf(smokeArm64, 'Test the darwin-arm64 Wasm SDK');
  assert.equal(wasm.if, "env.RUN_WASM == 'true'");
  assert.match(wasm.run, /codesign --verify "\$sdk\/tools\/wasm\/wasm-tools"/);
  assert.match(wasm.run, /codesign --verify "\$sdk\/tools\/wasm\/p3\/wasm-tools"/);
  assert.match(wasm.run, /--cross wasm32-wasi,wasm32-wasip2,wasm32-wasip3,wasm32-js/);

  const arm = stepOf(smokeArm64, 'Test the darwin-arm64 SDK');
  const x64 = stepOf(smokeX64, 'Test the darwin-x64 SDK');
  for (const [step, platform] of [[arm, 'darwin-arm64'], [x64, 'darwin-x64']]) {
    const sdk = `"$RUNNER_TEMP/smoke/${platform}`;
    const lines = step.run.split('\n');
    assert.ok(lines.includes(`node build/ci.mjs stage3-smoke --sdk ${sdk}/cangjie" --platform ${platform} --require-run`), platform);
    assert.ok(lines.includes(`node build/test-sdk.mjs --mode installed --platform ${platform} --sdk ${sdk}/cangjie" --stdx-dir ${sdk}-stdx"`), platform);
  }
  assert.equal(arm.if, "env.RUN_ARM64 == 'true'");
  // darwin-x64 now runs natively on macos-15-intel with no Rosetta 2 or separate x64 node download.
  for (const { run = '' } of smokeX64.steps) assert.doesNotMatch(run, /rosetta|darwin-x64-node/);
  assert.match(stepOf(smokeArm64, 'Extract the darwin-arm64 SDK and check the system debugserver').run, /envsetup\.sh.*-x "\$\{LLDB_DEBUGSERVER_PATH:-\}"/);
  assert.match(stepOf(smokeX64, 'Extract the darwin-x64 SDK and check the system debugserver').run, /envsetup\.sh.*-x "\$\{LLDB_DEBUGSERVER_PATH:-\}"/);

  assert.ok(!release.jobs.publish.needs.includes('smoke-darwin'));
  for (const [job, flag] of [['smoke-darwin-arm64', 'run_smoke_darwin_arm64'], ['smoke-darwin-x64', 'run_smoke_darwin_x64']]) {
    assert.ok(release.jobs.publish.needs.includes(job), job);
    assert.match(
      release.jobs.publish.if,
      new RegExp(`needs\\.${job}\\.result == 'success' \\|\\| \\(needs\\.plan\\.outputs\\.${flag} != 'true' && needs\\.${job}\\.result == 'skipped'\\)`),
      job,
    );
  }
  for (const [platforms, expArm64, expX64] of [
    ['', true, true],
    ['darwin-arm64', true, false],
    ['darwin-x64', false, true],
    ['linux-x64,windows-x64', false, false],
  ]) {
    const plan = computeReleasePlan({ platforms });
    assert.equal(plan.run_smoke_darwin_arm64, expArm64, `${platforms} arm64`);
    assert.equal(plan.run_smoke_darwin_x64, expX64, `${platforms} x64`);
    assert.equal(plan.run_smoke_darwin, expArm64 || expX64, `${platforms} combined`);
    assert.equal(plan.run_apple_sdks, expArm64 || expX64, `${platforms} apple sdks`);
  }
  assert.throws(() => computeReleasePlan({ mode: 'publish-release', platforms: 'linux-x64' }), /forbidden/, 'publishing always smokes Darwin');
});

test('Release concurrency serialises publishes per version but isolates verify/fast runs', () => {
  const group = release.concurrency.group;
  assert.equal(release.concurrency['cancel-in-progress'], false);
  const parts = [...group.matchAll(/\$\{\{(.*?)\}\}/g)].map((m) => m[1].trim());
  assert.deepEqual(group.replace(/\$\{\{.*?\}\}/g, '#'), 'release-##');
  // Evaluate the GitHub expressions; their &&, ||, ! and string literals behave like JS here.
  const evaluate = (expr, inputs, github) => new Function(
    'inputs', 'github', 'startsWith', 'format', `return (${expr});`,
  )(inputs, github,
    (s, prefix) => String(s).toLowerCase().startsWith(String(prefix).toLowerCase()),
    (fmt, ...args) => fmt.replace(/\{(\d+)\}/g, (_, i) => String(args[i])));
  const groupOf = (mode, ref, version = '0.0.2') =>
    'release-' + parts.map((expr) => evaluate(expr, { mode, version }, { ref })).join('');
  const modes = (release.on ?? release[true]).workflow_dispatch.inputs.mode.options;
  const publish = modes.filter((mode) => mode.startsWith('publish-'));
  assert.ok(publish.length >= 2 && modes.includes('verify') && modes.includes('fast'));
  const master = 'refs/heads/master', branch = 'refs/heads/feat/x';
  for (const mode of publish) {
    assert.equal(groupOf(mode, master), 'release-0.0.2', mode);
    assert.equal(groupOf(mode, branch), 'release-0.0.2', `${mode} must not depend on the ref`);
  }
  assert.notEqual(groupOf('publish-release', master, '0.0.2'), groupOf('publish-release', master, '0.0.3'));
  for (const mode of modes.filter((m) => !m.startsWith('publish-'))) {
    for (const ref of [master, branch])
      assert.ok(!publish.some((p) => groupOf(p, master) === groupOf(mode, ref)), `${mode}@${ref} collides with publish`);
  }
  assert.notEqual(groupOf('verify', branch), groupOf('verify', master));
  assert.notEqual(groupOf('verify', branch), groupOf('fast', branch));
  assert.equal(groupOf('verify', branch), groupOf('verify', branch), 'same-ref verify runs still queue');
});

test('Rosetta install retries transient softwareupdate failures with bounded backoff', () => {
  assert.equal(ROSETTA_INSTALL_ATTEMPTS, 3);
  const harness = (failures) => {
    const calls = [], sleeps = [], logs = [];
    const exec = (cmd, args) => {
      calls.push([cmd, ...args]);
      if (calls.length <= failures) throw Error(`softwareupdate exited 1 (try ${calls.length})`);
    };
    return { calls, sleeps, logs, options: { exec, sleep: (ms) => sleeps.push(ms), log: (m) => logs.push(m) } };
  };
  const install = ['softwareupdate', '--install-rosetta', '--agree-to-license'];

  const ok = harness(0);
  assert.equal(installRosetta(ok.options), 1);
  assert.deepEqual(ok.calls, [install]);
  assert.deepEqual(ok.sleeps, []);

  const flaky = harness(2);
  assert.equal(installRosetta(flaky.options), 3);
  assert.deepEqual(flaky.calls, [install, install, install]);
  assert.deepEqual(flaky.sleeps, [15_000, 30_000], 'linear backoff between attempts');
  assert.equal(flaky.logs.length, 2);
  assert.match(flaky.logs[0], /attempt 1\/3/);

  const down = harness(Infinity);
  assert.throws(() => installRosetta(down.options), /try 3/);
  assert.equal(down.calls.length, ROSETTA_INSTALL_ATTEMPTS, 'retries are bounded');
  assert.deepEqual(down.sleeps, [15_000, 30_000], 'no sleep after the final failure');

  const once = harness(Infinity);
  assert.throws(() => installRosetta({ ...once.options, attempts: 1 }), /try 1/);
  assert.deepEqual(once.sleeps, []);
});

test('auto run discovery scans 100 runs in one bounded API page', () => {
  assert.equal(AUTO_SCAN_LIMIT, 100, 'GitHub REST per_page maximum');
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    return '';
  };
  assert.equal(resolveSeedRun({
    repo: 'o/r', workflow: 'release', requiredArtifacts: ['seed'], gh, pinsText: '{}',
  }), null);
  assert.equal(calls.length, 1);
  const url = calls[0].find((arg) => arg.startsWith('repos/'));
  assert.match(url, /^repos\/o\/r\/actions\/workflows\/release\.yml\/runs\?/);
  assert.equal(new URL(url, 'https://api.github.com/').searchParams.get('per_page'), '100');
  assert.ok(!calls[0].includes('--paginate'), 'listing must stay a single bounded request');
});

// The annotations are the ones GitHub left on real jobs of these runs.
const NOT_ACQUIRED = 'The job was not acquired by Runner of type hosted even after multiple attempts';
const CAPACITY = 'Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.';

function rerun(jobs, { attempt = 1, run = {}, annotations = {} } = {}) {
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    const url = args.find((arg) => arg.startsWith('repos/')) ?? '';
    if (url === 'repos/o/r/actions/runs/7') {
      return JSON.stringify({
        path: '.github/workflows/release.yml',
        status: 'completed',
        conclusion: 'failure',
        run_attempt: attempt,
        ...run,
      });
    }
    if (url.includes('/jobs?')) return jobs.map((job) => JSON.stringify(job)).join('\n');
    const check = /\/check-runs\/(\d+)\/annotations$/.exec(url);
    if (check) return (annotations[check[1]] ?? []).join('\n');
    if (args[0] === 'run' && args[1] === 'rerun') return '';
    throw Error(`unexpected gh ${args.join(' ')}`);
  };
  const error = rerunUnacquired({ repo: 'o/r', runId: '7', attempt, gh });
  return { error, calls, reruns: calls.filter(([command]) => command === 'run') };
}
const done = { id: 1, name: 'plan', conclusion: 'success', steps: [{ name: 'x', conclusion: 'success' }] };
const skipped = { id: 2, name: 'publish', conclusion: 'skipped', steps: [] };
const queuedOut = (id, name, extra = {}) => ({ id, name, conclusion: 'cancelled', steps: [], ...extra });

test('a run is rerun when all it lacks is a hosted runner', () => {
  // Release #51388430605, attempt 1: smoke-darwin was the only one of 73 jobs that did not pass.
  const jobs = [done, queuedOut(158826866999, 'smoke-darwin'), skipped];
  const annotations = { 158826866999: [CAPACITY, NOT_ACQUIRED] };
  const expected = [['run', 'rerun', '7', '--failed', '--repo', 'o/r']];
  assert.deepEqual(rerun(jobs, { annotations }).reruns, expected);
  assert.equal(rerun(jobs, { annotations }).error, null);
  assert.deepEqual(rerun(jobs, { annotations, run: { path: '.github/workflows/prepare.yml', conclusion: 'cancelled' } }).reruns, expected);
  assert.deepEqual(rerun(jobs, { annotations, attempt: MAX_UNACQUIRED_ATTEMPTS - 1 }).reruns, expected);
  const capped = rerun(jobs, { annotations, attempt: MAX_UNACQUIRED_ATTEMPTS });
  assert.match(capped.error, /attempt 3 of at most 3/);
  assert.deepEqual(capped.reruns, [], 'reruns are bounded');
  const overCap = rerun(jobs, { annotations, attempt: MAX_UNACQUIRED_ATTEMPTS + 1 });
  assert.match(overCap.error, /attempt 4 of at most 3/);
  assert.deepEqual(overCap.reruns, []);
  assert.throws(() => rerun(jobs, { annotations, attempt: NaN }), /invalid run attempt/);
  assert.throws(() => rerun(jobs, { annotations, run: { run_attempt: undefined } }), /invalid run_attempt/);
  assert.throws(() => rerunUnacquired({ repo: '', runId: '7', attempt: 1 }), /GITHUB_REPOSITORY/);
});

test('stale or out-of-state workflow_run events never bypass the three-attempt cap', { skip: process.platform === 'win32' }, (t) => {
  const jobs = [done, queuedOut(158826866999, 'smoke-darwin', { run_attempt: 3 }), skipped];
  const annotations = { 158826866999: [CAPACITY, NOT_ACQUIRED] };
  for (const [options, reason] of [
    // Replaying attempt 1 or 2 after attempt 3 cancelled with NOT_ACQUIRED must never start attempt 4.
    [{ attempt: 1, run: { run_attempt: 3, conclusion: 'cancelled' }, annotations }, /stale event for attempt 1 \(current attempt is 3\)/],
    [{ attempt: 2, run: { run_attempt: 3, conclusion: 'failure' }, annotations }, /stale event for attempt 2 \(current attempt is 3\)/],
    // Replaying attempt 1 while attempt 2 is queued/running or after it succeeded.
    [{ attempt: 1, run: { run_attempt: 2, status: 'in_progress', conclusion: null }, annotations }, /stale event for attempt 1 \(current attempt is 2\)/],
    [{ attempt: 1, run: { run_attempt: 2, status: 'completed', conclusion: 'success' }, annotations }, /stale event for attempt 1 \(current attempt is 2\)/],
    // Target run is no longer in a completed red state even on the same attempt number.
    [{ attempt: 1, run: { status: 'in_progress', conclusion: null }, annotations }, /run status is 'in_progress', expected 'completed'/],
    [{ attempt: 1, run: { status: 'queued', conclusion: null }, annotations }, /run status is 'queued', expected 'completed'/],
    [{ attempt: 1, run: { status: 'completed', conclusion: 'success' }, annotations }, /run conclusion is 'success'/],
    [{ attempt: 1, run: { path: '.github/workflows/ci.yml' }, annotations }, /not eligible for unacquired reruns/],
    // Mid-query race: runInfo saw attempt 2, but filter=latest already lists an attempt-3 job.
    [{ attempt: 2, run: { run_attempt: 2 }, annotations }, /jobs moved past attempt 2/],
  ]) {
    const result = rerun(jobs, options);
    assert.match(result.error, reason);
    assert.deepEqual(result.reruns, []);
  }

  // End-to-end CLI check through `node build/ci.mjs rerun-unacquired`: attempts 1 -> 2 -> 3 stop at 3,
  // and replaying stale RUN_ATTEMPT=1 or RUN_ATTEMPT=2 afterwards refuses to trigger a 4th attempt.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-rerun-cap-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const stateFile = path.join(dir, 'state.json');
  fs.writeFileSync(stateFile, JSON.stringify({ run_attempt: 1, reruns: 0 }));
  fs.writeFileSync(
    path.join(dir, 'gh'),
    `#!${process.execPath}\n` +
      `const fs = require('node:fs');\n` +
      `const state = JSON.parse(fs.readFileSync(${JSON.stringify(stateFile)}, 'utf8'));\n` +
      `const args = process.argv.slice(2);\n` +
      `const url = args.find((a) => a.startsWith('repos/')) ?? '';\n` +
      `if (url === 'repos/o/r/actions/runs/7') {\n` +
      `  process.stdout.write(JSON.stringify({ path: '.github/workflows/release.yml', status: 'completed', conclusion: 'cancelled', run_attempt: state.run_attempt }));\n` +
      `} else if (url.includes('/jobs?')) {\n` +
      `  process.stdout.write(JSON.stringify({ id: 8, run_attempt: state.run_attempt, name: 'smoke-darwin', conclusion: 'cancelled', steps: [] }) + '\\n');\n` +
      `} else if (url === 'repos/o/r/check-runs/8/annotations') {\n` +
      `  process.stdout.write(${JSON.stringify(NOT_ACQUIRED + '\n')});\n` +
      `} else if (args[0] === 'run' && args[1] === 'rerun') {\n` +
      `  state.reruns += 1;\n` +
      `  state.run_attempt += 1;\n` +
      `  fs.writeFileSync(${JSON.stringify(stateFile)}, JSON.stringify(state));\n` +
      `} else {\n` +
      `  process.stderr.write('unexpected gh ' + args.join(' ') + '\\n');\n` +
      `  process.exit(2);\n` +
      `}\n`,
    { mode: 0o755 },
  );
  const runCli = (eventAttempt) => {
    const res = spawnSync(process.execPath, [path.join(repo, 'build/ci.mjs'), 'rerun-unacquired'], {
      encoding: 'utf8',
      env: {
        ...process.env,
        PATH: `${dir}:${process.env.PATH}`,
        GITHUB_REPOSITORY: 'o/r',
        RUN_ID: '7',
        RUN_ATTEMPT: String(eventAttempt),
      },
    });
    assert.equal(res.status, 0, res.stderr);
    return res.stdout;
  };
  const readState = () => JSON.parse(fs.readFileSync(stateFile, 'utf8'));

  assert.match(runCli(1), /run 7: rerunning the jobs that never got a runner/);
  assert.deepEqual(readState(), { run_attempt: 2, reruns: 1 });
  assert.match(runCli(1), /not rerun: stale event for attempt 1 \(current attempt is 2\)/);
  assert.deepEqual(readState(), { run_attempt: 2, reruns: 1 });

  assert.match(runCli(2), /run 7: rerunning the jobs that never got a runner/);
  assert.deepEqual(readState(), { run_attempt: 3, reruns: 2 });

  assert.match(runCli(3), /not rerun: attempt 3 of at most 3/);
  assert.match(runCli(1), /not rerun: stale event for attempt 1 \(current attempt is 3\)/);
  assert.match(runCli(2), /not rerun: stale event for attempt 2 \(current attempt is 3\)/);
  assert.deepEqual(readState(), { run_attempt: 3, reruns: 2 }, 'never exceeds 3 total attempts');
});

test('real failures and cancellations by a person are never rerun', () => {
  const smoke = queuedOut(8, 'smoke-darwin');
  const annotations = { 8: [NOT_ACQUIRED] };
  const failure = { id: 9, name: 'cross-std-linux', conclusion: 'failure', steps: done.steps };
  const stopped = { id: 10, name: 'stdlib-shard', conclusion: 'cancelled', steps: done.steps };
  for (const [jobs, options, reason] of [
    // Release #51278312228: smoke-darwin queued out, but other jobs of the run had failed.
    [[done, smoke, failure], { annotations }, /failed on a runner: cross-std-linux/],
    [[done, smoke, stopped], { annotations }, /failed on a runner: stdlib-shard/],
    // Job 158305945158 of Release #51243834390: cancelled with the run before it had a runner.
    // It looks the same in the job list but has no annotation.
    [[done, smoke], {}, /cancelled for another reason: smoke-darwin/],
    [[done, smoke], { annotations: { 8: [CAPACITY] } }, /cancelled for another reason/],
    [[done, smoke, queuedOut(11, 'apple-sdks-pack')], { annotations }, /cancelled for another reason: apple-sdks-pack/],
    [[done, skipped], {}, /no failed job listed/],
    // Prepare #50127611622: only cache warmers queued out, and native-base-darwin-arm64 needs them.
    [[done, queuedOut(8, 'llvm-shard-darwin-arm64 (1)')], { annotations }, /only optional cache warmers/],
  ]) {
    const { error, reruns } = rerun(jobs, options);
    assert.match(error, reason);
    assert.deepEqual(reruns, []);
  }
});

test('the rerun workflow watches the workflows with macOS jobs, off macOS and with minimal permissions', () => {
  const workflow = yaml('.github/workflows/rerun-unacquired.yml');
  assert.deepEqual(workflow.on, { workflow_run: { workflows: [prepare.name, release.name], types: ['completed'] } });
  assert.deepEqual(workflow.concurrency, {
    group: 'rerun-unacquired-${{ github.event.workflow_run.id }}',
    'cancel-in-progress': false,
  });
  assert.deepEqual(workflow.permissions, { contents: 'read', checks: 'read', actions: 'write' });
  const { if: condition, 'runs-on': runner, 'timeout-minutes': timeout, steps } = workflow.jobs.rerun;
  // Attempt 1 of Release #51388430605 ended as failure although its only bad job was cancelled.
  assert.equal(condition, ['failure', 'cancelled'].map((end) => `github.event.workflow_run.conclusion == '${end}'`).join(' || '));
  assert.match(runner, /^ubuntu-/);
  assert.ok(timeout <= 10);
  // The token can write: only the default branch's own code may run, never the triggering head.
  assert.equal(steps.find((s) => s.uses?.startsWith('actions/checkout@')).with, undefined);
  const { env, run } = steps.at(-1);
  assert.equal(run, 'node build/ci.mjs rerun-unacquired');
  assert.equal(env.RUN_ID, '${{ github.event.workflow_run.id }}');
  assert.equal(env.RUN_ATTEMPT, '${{ github.event.workflow_run.run_attempt }}');
});
