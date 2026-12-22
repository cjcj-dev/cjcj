import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { AUTO_SCAN_LIMIT, resolveSeedRun } from '../../build/ci/runs.mjs';
import { planPrepare } from '../../build/ci/plans.mjs';
import { computeReleasePlan } from '../../build/release-plan.mjs';
import { installRosetta, ROSETTA_INSTALL_ATTEMPTS } from '../../build/setup.mjs';

// GitHub caps concurrent hosted macOS runners at five per account; a job asking for a sixth can
// be cancelled ("The job was not acquired by Runner of type hosted").
const MACOS_CAP = 5;

function yaml(file) {
  const result = spawnSync('/usr/bin/python3', [
    '-c', 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))',
  ], { input: fs.readFileSync(path.join(repo, file)), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

const prepare = yaml('.github/workflows/prepare.yml');
const release = yaml('.github/workflows/release.yml');
const plans = ['seed', 'full'].map((bootstrap) => computeReleasePlan({ bootstrap }));

/** Concurrent legs of a matrix job: its leg count, bounded by strategy.max-parallel. */
const concurrentLegs = (job, legs) => Math.min(legs, job.strategy?.['max-parallel'] ?? Infinity);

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
  assert.equal(pack['runs-on'], 'macos-15');
  assert.equal(pack.needs, 'apple-sdks-probe');
  assert.equal(pack.if, "needs.apple-sdks-probe.outputs.hit != 'true'");
  assert.match(probe.if, /build_darwin_arm64.*\|\|.*build_darwin_x64/);
  const cache = { path: '.apple-sdks/apple-sdks.tar.zst', key: 'apple-sdks-v1-macos15' };
  const lookup = probe.steps.find(s => s.id === 'sdks');
  assert.equal(lookup.uses, 'actions/cache/restore@v6.1.0');
  assert.deepEqual(lookup.with, { ...cache, 'lookup-only': true });
  assert.ok(pack.steps.some(s => s.run === 'node build/setup.mjs apple-sdks'));
  assert.deepEqual(pack.steps.find(s => s.uses === 'actions/cache/save@v6.1.0').with, cache);
  assert.ok(pack.steps.some(s => s.run?.includes('setup.mjs cjbind --platform darwin-x64')));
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
      if (kind === 'llvm-shard') assert.deepEqual(job.strategy.matrix.shard, [1, 2, 3, 4]);
      else assert.match(job.steps.find(s => s.with?.path === 'runtime-tests.tar').if, /env.PLATFORM, 'linux-'/);
    }
  }
});

test('package-darwin max-parallel keeps Release packaging within the hosted macOS cap', () => {
  const job = release.jobs['package-darwin'];
  const x64StdlibShards = JSON.parse(release.jobs['host-sdk-darwin-x64'].with.stdlib_shards).length;
  assert.ok(!job.needs.includes('host-sdk-darwin-x64'), 'update the overlap model below if this changes');
  const maxParallel = job.strategy['max-parallel'];
  assert.ok(Number.isInteger(maxParallel) && maxParallel >= 1 && maxParallel <= MACOS_CAP,
    `package-darwin max-parallel must be 1..${MACOS_CAP}, got ${maxParallel}`);
  assert.equal(job.strategy['fail-fast'], false);
  for (const plan of plans) {
    const arm = plan.package_darwin_matrix.include;
    const x64 = plan.package_darwin_x64_matrix.include;
    assert.ok([...arm, ...x64].every(({ runner }) => runner === 'macos-15'));
    assert.equal(arm.length, 2, 'darwin-arm64 packages batch into native + cross (2 legs = 1 wave)');
    assert.ok(maxParallel <= arm.length, `max-parallel (${maxParallel}) must not exceed leg count (${arm.length})`);
    // package-darwin does not wait for host-sdk-darwin-x64, so its legs can overlap the
    // darwin-x64 lane (1 runner per phase); 2 + 1 = 3 <= 5 leaves headroom against allocation timeouts.
    const peak = concurrentLegs(job, arm.length) + Math.max(x64StdlibShards, 1, x64.length);
    assert.ok(peak <= MACOS_CAP, `package phase asks for ${peak} macOS runners`);
  }
});

test('Release Darwin stdlib phase (split cross-std + both host stdlib fan-outs) stays within the cap', () => {
  const shards = (name) => JSON.parse(release.jobs[name].with.stdlib_shards).length;
  const crossJob = release.jobs['cross-std-darwin'];
  const crossFromCore = release.jobs['cross-std-darwin-from-core'];
  assert.equal(crossJob.strategy['max-parallel'], 3);
  assert.equal(crossFromCore.strategy['max-parallel'], 3);
  assert.equal(release.jobs['host-sdk-darwin-x64'].with.runner, 'macos-15');
  for (const plan of plans) {
    const core = plan.core_darwin_matrix.include;
    const cross = plan.cross_darwin_matrix.include;
    assert.ok([...core, ...cross].every(({ runner }) => runner === 'macos-15'));
    // cross-std-darwin waits for host-sdk-core-darwin, so its legs never overlap the stdlib shards.
    assert.ok(crossJob.needs.includes('host-sdk-core-darwin'));
    const stdlibPeak = core.length * shards('host-sdk-core-darwin') + shards('host-sdk-darwin-x64');
    assert.ok(stdlibPeak <= MACOS_CAP, `stdlib phase asks for ${stdlibPeak} macOS runners`);
    // Afterwards all 3 iOS cross legs overlap host-sdk-extras-darwin (1) and darwin-x64 lane (1): 3 + 1 + 1 = 5.
    const x64Lane = Math.max(shards('host-sdk-darwin-x64'), 1);
    const crossPeak = concurrentLegs(crossJob, cross.length) + core.length + x64Lane;
    assert.ok(crossPeak <= MACOS_CAP, `cross phase asks for ${crossPeak} macOS runners`);
  }
});

test('darwin-arm64 stdlib builds in four shards and Darwin staticlibs run on Linux', () => {
  assert.equal(release.jobs['host-sdk-core-darwin'].with.stdlib_shards, '[1,2,3,4]');
  assert.equal(release.jobs['host-sdk-darwin-x64'].with.stdlib_shards, '[1]');
  const hostSdk = yaml('.github/workflows/release-host-sdk.yml');
  const job = hostSdk.jobs['darwin-staticlibs'];
  assert.equal(job['runs-on'], 'ubuntu-24.04', 'phase staticlibs must not take a macOS runner');
  assert.match(job.if, /startsWith\(inputs\.platform, 'darwin-'\)/);
  assert.match(job.if, /inputs\.linux_sdk_artifact != ''/);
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

test('darwin-x64 lane (stdlib shards -> core -> extras -> package) never exceeds its modelled runner count', () => {
  const jobs = release.jobs;
  const x64StdlibShards = JSON.parse(jobs['host-sdk-darwin-x64'].with.stdlib_shards).length;
  // Each phase strictly waits for the previous one, so the lane peak is the widest single phase.
  assert.deepEqual(jobs['host-sdk-extras-darwin-x64'].needs, ['plan', 'host-sdk-darwin-x64']);
  assert.deepEqual(jobs['package-darwin-x64'].needs, ['plan', 'host-sdk-extras-darwin-x64']);
  assert.equal(jobs['host-sdk-extras-darwin-x64'].strategy, undefined, 'one Intel extras runner');
  assert.equal(jobs['host-sdk-extras-darwin-x64']['runs-on'], 'macos-15');
  for (const plan of plans) {
    const phases = {
      stdlibShards: x64StdlibShards,
      core: plan.run_darwin_x64 ? 1 : 0,
      extras: plan.run_extras_darwin_x64 ? 1 : 0,
      package: concurrentLegs(jobs['package-darwin-x64'], plan.package_darwin_x64_matrix.include.length),
    };
    const lanePeak = Math.max(...Object.values(phases));
    // The Darwin stdlib-phase and package-darwin cap checks above budget the x64 lane as its shard count.
    assert.equal(lanePeak, x64StdlibShards, JSON.stringify(phases));
    const armPeak = concurrentLegs(jobs['package-darwin'], plan.package_darwin_matrix.include.length);
    assert.ok(armPeak + lanePeak <= MACOS_CAP, `package-darwin ${armPeak} + darwin-x64 lane ${lanePeak} > ${MACOS_CAP}`);
  }
});
