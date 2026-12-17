import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { PLATFORMS } from '../../build/lib/platforms.mjs';
import { CORE_HOSTS } from '../../build/ci/config.mjs';
import {
  STAGE3_PROBE_EXPECTED,
  STAGE3_PROBE_SOURCE,
  runStage3Probe,
  stage3ProbeSkipReason,
} from '../../build/ci/smoke.mjs';

const LINUX_X64 = { platform: 'linux', arch: 'x64' };

function fakeSdk(t, platform = PLATFORMS['linux-x64']) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-stage3-smoke-test-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const cjc = path.join(dir, 'sdk/bin/cjc' + platform.exe);
  fs.mkdirSync(path.dirname(cjc), { recursive: true });
  fs.writeFileSync(cjc, '');
  fs.mkdirSync(path.join(dir, 'tmp'));
  return { sdk: path.join(dir, 'sdk'), cjc, tmp: path.join(dir, 'tmp') };
}

function recorder(results) {
  const calls = [];
  const spawn = (cmd, args, options) => {
    calls.push({ cmd, args, options });
    return results[calls.length - 1] ?? { status: 0, stdout: '', stderr: '' };
  };
  return { calls, spawn };
}

const ok = (stdout = '') => ({ status: 0, signal: null, stdout, stderr: '' });

test('stage3 probe covers the four bootstrap-sensitive cases', () => {
  assert.match(STAGE3_PROBE_SOURCE, /let bytes: Array<UInt8> = \[/);
  assert.match(STAGE3_PROBE_SOURCE, /bytes\.size/);
  assert.match(STAGE3_PROBE_SOURCE, /let r: Range<Int64> = 0\.\.3/);
  assert.match(STAGE3_PROBE_SOURCE, /where T <: Countable<T>/);
  assert.match(STAGE3_PROBE_SOURCE, /s\.size/);
  assert.match(STAGE3_PROBE_SOURCE, /extend String <: Probe/);
  assert.match(STAGE3_PROBE_SOURCE, /func dispatch\(p: Probe\)/);
  assert.equal(STAGE3_PROBE_EXPECTED, 'array=4,4\nrange=3,3\nstring=7\nextend=70');
});

test('stage3 probe runs only when the host can execute the produced compiler', () => {
  assert.equal(stage3ProbeSkipReason(PLATFORMS['linux-x64'], LINUX_X64), null);
  assert.equal(stage3ProbeSkipReason(PLATFORMS['linux-aarch64'], { platform: 'linux', arch: 'arm64' }), null);
  assert.equal(stage3ProbeSkipReason(PLATFORMS['darwin-arm64'], { platform: 'darwin', arch: 'arm64' }), null);
  assert.equal(stage3ProbeSkipReason(PLATFORMS['windows-x64'], { platform: 'win32', arch: 'x64' }), null);
  assert.match(stage3ProbeSkipReason(PLATFORMS['windows-x64'], LINUX_X64), /cross-target windows-x64 on linux-x64/);
  assert.match(stage3ProbeSkipReason(PLATFORMS['darwin-x64'], { platform: 'darwin', arch: 'arm64' }), /cross-target darwin-x64/);
  // darwin-x64 under Rosetta: release switches Node to x64 before the gate, so the probe runs.
  assert.equal(stage3ProbeSkipReason(PLATFORMS['darwin-x64'], { platform: 'darwin', arch: 'x64' }), null);
});

test('native stage3 compiles and runs the probe with the stage3 cjc', (t) => {
  const { sdk, cjc, tmp } = fakeSdk(t);
  const { calls, spawn } = recorder([ok(), ok(STAGE3_PROBE_EXPECTED.replaceAll('\n', '\r\n') + '\r\n')]);
  const logs = [];
  const result = runStage3Probe({
    sdk, platform: PLATFORMS['linux-x64'], host: LINUX_X64, env: { MARK: '1' }, spawn, tmp, log: (l) => logs.push(l),
  });
  assert.equal(result, 'passed');
  assert.equal(calls.length, 2);
  assert.equal(calls[0].cmd, cjc);
  const [source, flag, binary] = calls[0].args;
  assert.equal(path.basename(source), 'probe.cj');
  assert.equal(flag, '-o');
  assert.equal(calls[1].cmd, binary);
  assert.deepEqual(calls[1].args, []);
  assert.equal(calls[0].options.env.MARK, '1');
  assert.ok(!fs.existsSync(path.dirname(binary)), 'probe work dir is removed on success');
  assert.match(logs.join('\n'), /PASS stage3 bootstrap self-check/);
});

test('cross-target stage3 skips the probe without spawning anything', (t) => {
  for (const [key, host] of [
    ['windows-x64', LINUX_X64],
    ['darwin-x64', { platform: 'darwin', arch: 'arm64' }],
  ]) {
    const { calls, spawn } = recorder([]);
    const logs = [];
    const result = runStage3Probe({
      sdk: '/nonexistent/sdk', platform: PLATFORMS[key], host, spawn, log: (l) => logs.push(l),
    });
    assert.equal(result, 'skipped', key);
    assert.equal(calls.length, 0, key);
    assert.match(logs.join('\n'), /^SKIP stage3 bootstrap self-check: cross-target/, key);
  }
});

test('stage3 probe fails closed on compile, run, output and missing-compiler failures', (t) => {
  const platform = PLATFORMS['linux-x64'];
  const cases = [
    ['compile', [{ status: 1, signal: null, stdout: '', stderr: 'error: generics type arguments do not match' }], /\(compile\).*exited 1\nerror: generics type arguments/s, 1],
    ['spawn error', [{ error: Object.assign(Error('spawn cjc ENOENT'), { code: 'ENOENT' }) }], /\(compile\).*ENOENT/s, 1],
    ['run crash', [ok(), { status: null, signal: 'SIGSEGV', stdout: 'array=4,4\n', stderr: '' }], /\(run\).*exited SIGSEGV\narray=4,4/s, 2],
    ['run status', [ok(), { status: 3, signal: null, stdout: '', stderr: 'An exception has occurred' }], /\(run\).*exited 3/s, 2],
    ['wrong output', [ok(), ok('array=4,4\nrange=0,3\nstring=7\nextend=70\n')], /\(output mismatch\).*expected:\n.*range=3,3.*actual:\n.*range=0,3/s, 2],
  ];
  for (const [name, results, pattern, spawns] of cases) {
    const { sdk, tmp } = fakeSdk(t);
    const { calls, spawn } = recorder(results);
    assert.throws(
      () => runStage3Probe({ sdk, platform, host: LINUX_X64, env: {}, spawn, tmp, log: () => {} }),
      (error) => {
        assert.match(error.message, /^stage3 bootstrap self-check failed/, name);
        assert.match(error.message, pattern, name);
        assert.match(error.message, /probe files kept at /, name);
        return true;
      },
    );
    assert.equal(calls.length, spawns, name);
  }
  const { calls, spawn } = recorder([]);
  assert.throws(
    () => runStage3Probe({ sdk: path.join(os.tmpdir(), 'cjcj-no-such-sdk'), platform, host: LINUX_X64, env: {}, spawn, log: () => {} }),
    /stage3 bootstrap self-check failed \(missing compiler\)/,
  );
  assert.equal(calls.length, 0);
});

// ------------------------------------------------------------ build/ci.mjs stage3-smoke CLI
const HOST_KEY = `${process.platform === 'darwin' ? 'darwin' : 'linux'}-${process.arch === 'arm64' ? (process.platform === 'darwin' ? 'arm64' : 'aarch64') : 'x64'}`;
const CI = path.join(repo, 'build/ci.mjs');
const ci = (args, env) => spawnSync(process.execPath, [CI, 'stage3-smoke', ...args], { encoding: 'utf8', env });

test('ci.mjs stage3-smoke passes a working stage3 and fails closed with ::error:: on a broken one', { skip: process.platform === 'win32' }, (t) => {
  const { sdk, cjc, tmp } = fakeSdk(t, PLATFORMS[HOST_KEY]);
  const good = `#!/bin/sh\nset -eu\nprintf '#!/bin/sh\\nprintf "%s\\\\n"\\n' '${STAGE3_PROBE_EXPECTED.replaceAll('\n', '\\\\n')}' > "$3"\nchmod +x "$3"\n`;
  fs.writeFileSync(cjc, good);
  fs.chmodSync(cjc, 0o755);
  const env = { ...process.env, TMPDIR: tmp, PLATFORM: '' };
  const pass = ci(['--sdk', sdk, '--platform', HOST_KEY, '--require-run'], env);
  assert.equal(pass.status, 0, pass.stderr);
  assert.match(pass.stdout, /PASS stage3 bootstrap self-check/);
  assert.match(pass.stdout, new RegExp(`STAGE3-SMOKE platform=${HOST_KEY} result=passed`));
  assert.deepEqual(fs.readdirSync(tmp), [], 'probe work dir is removed on success');
  // --platform falls back to $PLATFORM like the other ci.mjs subcommands.
  const viaEnv = ci(['--sdk', sdk], { ...env, PLATFORM: HOST_KEY });
  assert.equal(viaEnv.status, 0, viaEnv.stderr);
  assert.match(viaEnv.stdout, /result=passed/);
  fs.writeFileSync(cjc, '#!/bin/sh\necho "internal compiler error" >&2\nexit 2\n');
  const broken = ci(['--sdk', sdk, '--platform', HOST_KEY], env);
  assert.equal(broken.status, 1);
  assert.match(broken.stderr, /^::error::stage3 bootstrap self-check failed \(compile\).*exited 2\ninternal compiler error/s);
  assert.doesNotMatch(broken.stdout, /STAGE3-SMOKE/);
});

test('ci.mjs stage3-smoke rejects bad usage and refuses a silent skip under --require-run', (t) => {
  const { sdk, tmp } = fakeSdk(t);
  const env = { ...process.env, TMPDIR: tmp, PLATFORM: '' };
  const positional = ci(['extra', '--sdk', sdk], env);
  assert.equal(positional.status, 1);
  assert.match(positional.stderr, /^::error::unexpected positional arguments: extra/);
  for (const args of [[], ['--sdk']]) {
    const usage = ci(args, env);
    assert.equal(usage.status, 1, args.join(' '));
    assert.match(usage.stderr, /^::error::usage: node build\/ci\.mjs stage3-smoke --sdk/, args.join(' '));
  }
  const badFlag = ci(['--sdk', sdk, '--require-run', 'maybe'], env);
  assert.equal(badFlag.status, 1);
  assert.match(badFlag.stderr, /^::error::invalid --require-run 'maybe'/);
  // A target this host cannot execute: plain gate skips, --require-run turns the skip into a failure.
  const cross = process.platform === 'win32' ? 'linux-x64' : 'windows-x64';
  const skipped = ci(['--sdk', sdk, '--platform', cross], env);
  assert.equal(skipped.status, 0, skipped.stderr);
  assert.match(skipped.stdout, /SKIP stage3 bootstrap self-check: cross-target/);
  assert.match(skipped.stdout, new RegExp(`STAGE3-SMOKE platform=${cross} result=skipped`));
  const required = ci(['--sdk', sdk, '--platform', cross, '--require-run'], env);
  assert.equal(required.status, 1);
  assert.match(required.stderr, new RegExp(`^::error::stage3 bootstrap self-check did not run for ${cross} .*--require-run`));
});

// ------------------------------------------------------------ workflow gates (pure Node YAML walk)
// PyYAML is not a dependency of these tests: workflows are block-style YAML, so a small reader that
// understands job keys, `steps:` lists, `&anchor`/`*alias` step lists, scalars and `|` blocks suffices.
const indentOf = (line) => line.match(/^ */)[0].length;
function scalar(value) {
  value = value.trim();
  if (/^'.*'$/.test(value)) return value.slice(1, -1).replaceAll("''", "'");
  if (/^".*"$/.test(value)) return JSON.parse(value);
  return value;
}
function parseStep(lines) {
  const step = {};
  for (let i = 0; i < lines.length; i++) {
    const m = lines[i].match(/^ {6}([A-Za-z0-9_-]+):(?: (.*))?$/);
    if (!m) continue;
    const [, key, raw = ''] = m;
    const body = [];
    for (let j = i + 1; j < lines.length && (lines[j].trim() === '' || indentOf(lines[j]) > 6); j++) body.push(lines[j]);
    if (/^[|>][-+]?$/.test(raw.trim())) {
      const pad = Math.min(...body.filter((l) => l.trim()).map(indentOf));
      step[key] = body.map((l) => l.slice(pad)).join('\n').replace(/\n+$/, '');
    } else if (raw.trim() === '') {
      step[key] = {};
      for (const l of body) {
        const kv = l.match(/^ {8}([A-Za-z0-9_-]+): (.*)$/);
        if (kv) step[key][kv[1]] = scalar(kv[2]);
      }
    } else step[key] = scalar(raw);
  }
  return step;
}
function workflowSteps(text) {
  const lines = text.replace(/\r\n/g, '\n').split('\n');
  const start = lines.findIndex((l) => l === 'jobs:');
  assert.ok(start >= 0, 'workflow has a top-level jobs: map');
  const anchors = new Map();
  const jobs = new Map();
  let job = null;
  for (let i = start + 1; i < lines.length && !/^\S/.test(lines[i]); i++) {
    let m;
    if ((m = lines[i].match(/^ {2}([A-Za-z0-9_-]+):\s*$/))) {
      job = m[1];
      continue;
    }
    if (!job || !(m = lines[i].match(/^ {4}steps:(?: +(?:&([\w-]+)|\*([\w-]+)))?\s*$/))) continue;
    if (m[2]) {
      jobs.set(job, { alias: m[2] });
      continue;
    }
    const steps = [];
    let current = null;
    for (i++; i < lines.length; i++) {
      const line = lines[i];
      if (line.trim() !== '' && indentOf(line) < 4) break;
      if (/^ {4}- /.test(line)) steps.push((current = ['      ' + line.slice(6)]));
      else if (line.trim() === '' || indentOf(line) >= 6) current?.push(line);
      else break;
    }
    i--;
    const parsed = steps.map(parseStep);
    if (m[1]) anchors.set(m[1], parsed);
    jobs.set(job, parsed);
  }
  const out = {};
  for (const [name, steps] of jobs) {
    out[name] = Array.isArray(steps) ? steps : anchors.get(steps.alias);
    assert.ok(Array.isArray(out[name]), `${name}: unresolved alias *${steps.alias}`);
  }
  return out;
}

const STAGE3_BUILD = /\bnode build\/build-compiler\.mjs --stage stage3\b/;
const CORE_GATE = 'node build/ci.mjs stage3-smoke --sdk ../host-sdk --platform "$PLATFORM"';
const PREPARE_GATE = CORE_GATE + ' --require-run';
const WINDOWS_GATE = 'node build/ci.mjs stage3-smoke --sdk ../host-sdk --platform windows-x64 --require-run';
const DARWIN_X64_GATE = 'node build/ci.mjs stage3-smoke --sdk ../host-sdk --platform darwin-x64 --require-run';
const NATIVE_WINDOWS_SMOKE = 'node build/ci.mjs smoke --sdk ../host-sdk --platform windows-x64';

/** Validate every stage3 self-check gate of one workflow; returns the sorted `job:kind` list. */
function stage3Gates(file, text) {
  assert.doesNotMatch(text, /build\/ci\/smoke\.mjs/, `${file}: invoke the probe through build/ci.mjs stage3-smoke`);
  const gates = [];
  for (const [job, steps] of Object.entries(workflowSteps(text))) {
    const where = `${file} ${job}`;
    const find = (pred, from = 0) => steps.findIndex((s, i) => i >= from && pred(s));
    const runs = (s) => String(s.run ?? '');
    for (const [index, step] of steps.entries()) {
      if (!STAGE3_BUILD.test(runs(step))) continue;
      assert.match(runs(step), /--out \.\.\/host-sdk\b/, where);
      if (/--stage stage3 --platform darwin-x64\b/.test(runs(step))) {
        // Cross-built on the arm64 runner: gate only after Node is switched to x64 under Rosetta,
        // and before anything is archived for packaging.
        const rosetta = find((s) => /setup-runner$/.test(s.uses ?? '') && s.with?.architecture === 'x64' && s.with?.rosetta === 'true', index + 1);
        assert.ok(rosetta > index, `${where}: x64/Rosetta setup-runner after the darwin-x64 stage3 build`);
        const gate = find((s) => s.run === DARWIN_X64_GATE);
        assert.ok(gate > rosetta, `${where}: darwin-x64 stage3 gate must run after the Rosetta setup-runner`);
        assert.equal(steps[gate].if, step.if, `${where}: run the gate whenever Intel stage3 is built`);
        assert.equal(steps[rosetta].if, step.if, where);
        const pack = find((s) => /setup\.mjs pack --archive host-sdk\.tar\b/.test(runs(s)));
        assert.ok(pack > gate, `${where}: darwin-x64 gate must precede archiving the host SDK`);
        assert.ok(find((s) => /build-extras\.mjs --only tools\b/.test(runs(s))) > gate, `${where}: gate precedes the x64 tools build`);
        gates.push(`${job}:darwin-x64`);
        continue;
      }
      const gate = find((s) => s.name === 'Self-check the stage 3 compiler', index + 1);
      assert.ok(gate > index, `${where}: missing Self-check the stage 3 compiler step`);
      assert.equal(steps[gate].run, file.endsWith('prepare.yml') ? PREPARE_GATE : CORE_GATE, where);
      assert.equal(steps[gate].if, step.if, `${where}: run the gate whenever stage3 is built`);
      assert.ok(gate < find((s) => /setup\.mjs pack --archive host-sdk-core\.tar\b/.test(runs(s)), index + 1), where);
      gates.push(`${job}:core`);
    }
    const smoke = find((s) => runs(s).startsWith(NATIVE_WINDOWS_SMOKE));
    if (smoke >= 0) {
      const gate = find((s) => s.run === WINDOWS_GATE);
      assert.ok(gate >= 0, `${where}: native Windows stage3 gate is missing`);
      assert.equal(steps[gate].if, "matrix.platform == 'windows-x64'", where);
      assert.equal(steps[smoke].if, steps[gate].if, `${where}: gate runs exactly where the native Windows smoke runs`);
      assert.ok(gate < smoke, `${where}: probe the compiler before the macro smoke`);
      const extras = find((s) => /build-extras\.mjs\b/.test(runs(s)));
      const pack = find((s) => /setup\.mjs pack --archive host-sdk\.tar\b/.test(runs(s)));
      assert.ok(extras > gate && pack > gate, `${where}: Windows gate must precede stdx/tools and packaging`);
      gates.push(`${job}:windows-x64`);
    }
  }
  return gates.sort();
}

const WORKFLOWS = ['prepare', 'release', 'release-host-sdk'].map((name) => {
  const file = `.github/workflows/${name}.yml`;
  return { name, file, text: fs.readFileSync(path.join(repo, file), 'utf8') };
});
const text = (name) => WORKFLOWS.find((w) => w.name === name).text;

test('pure-Node workflow reader resolves anchored step lists', () => {
  const release = workflowSteps(text('release'));
  assert.equal(release['host-sdk-extras-darwin'], release['host-sdk-extras-non-darwin'], '*extras_steps');
  const prepare = workflowSteps(text('prepare'));
  assert.equal(prepare['ci-sdk-arm64'], prepare['ci-sdk-x64'], '*ci_sdk_steps');
  const build = prepare['ci-sdk-x64'].find((s) => STAGE3_BUILD.test(s.run ?? ''));
  assert.match(build.run, /--native \.\.\/base\/native --host-sdk \.\.\/base\/host --out \.\.\/host-sdk/);
});

test('Prepare and Release gate all five host platforms on the stage3 bootstrap self-check', () => {
  assert.deepEqual(stage3Gates(WORKFLOWS[0].file, text('prepare')), ['ci-sdk-arm64:core', 'ci-sdk-x64:core']);
  const releaseGates = stage3Gates(WORKFLOWS[1].file, text('release'));
  assert.deepEqual(releaseGates, [
    'host-sdk-extras-darwin:windows-x64',
    'host-sdk-extras-non-darwin:windows-x64',
  ]);
  const coreGates = stage3Gates(WORKFLOWS[2].file, text('release-host-sdk'));
  assert.deepEqual(coreGates, ['host-sdk-core:core', 'host-sdk-core:darwin-x64']);
  // Which platform each gate actually executes on (the core gate SKIPs where the runner cannot run
  // the target compiler, so windows-x64 core on Linux needs the native Windows extras gate).
  const covered = new Set();
  for (const { platform, runner } of CORE_HOSTS) {
    const native = runner === PLATFORMS[platform].runner;
    if (native) covered.add(platform);
    else assert.equal(platform, 'windows-x64', `${platform} core is cross-built on ${runner}`);
  }
  // host-sdk-extras-non-darwin: native Windows runner, --require-run.
  if (releaseGates.includes('host-sdk-extras-non-darwin:windows-x64')) covered.add('windows-x64');
  // host-sdk-darwin-x64: x64 Node under Rosetta, --require-run.
  if (coreGates.includes('host-sdk-core:darwin-x64')) covered.add('darwin-x64');
  assert.deepEqual([...covered].sort(), ['darwin-arm64', 'darwin-x64', 'linux-aarch64', 'linux-x64', 'windows-x64']);
  assert.ok(/^windows/.test(PLATFORMS['windows-x64'].runner), 'extras windows-x64 runs on a native Windows runner');
});

test('stage3 gate checker rejects missing, conditional and misplaced gates', () => {
  const release = text('release');
  const host = text('release-host-sdk');
  const prepare = text('prepare');
  const mutate = (source, from, to) => {
    assert.equal(source.split(from).length - 1, 1, `fixture anchor: ${from}`);
    return source.replace(from, () => to);
  };
  const darwinGate = `    - name: Self-check the Intel stage 3 compiler under Rosetta\n      if: inputs.platform == 'darwin-x64'\n      run: ${DARWIN_X64_GATE}\n`;
  const windowsGate = `    - name: Self-check the native Windows stage 3 compiler\n      if: matrix.platform == 'windows-x64'\n      run: ${WINDOWS_GATE}\n`;
  const coreGate = `    - name: Self-check the stage 3 compiler\n      run: ${CORE_GATE}\n`;
  const rosettaSetup = "    - uses: ./.github/actions/setup-runner\n      if: inputs.platform == 'darwin-x64'\n      with:\n        architecture: x64\n        rosetta: 'true'\n";
  const cases = [
    ['release without the darwin-x64 gate', 'release-host-sdk', mutate(host, darwinGate, ''), /darwin-x64 stage3 gate must run after/],
    ['darwin-x64 gate before Rosetta', 'release-host-sdk', mutate(mutate(host, darwinGate, ''), rosettaSetup, darwinGate + rosettaSetup), /must run after the Rosetta setup-runner/],
    ['release without the Windows gate', 'release', mutate(release, windowsGate, ''), /native Windows stage3 gate is missing/],
    ['Windows gate after the macro smoke', 'release', mutate(mutate(release, windowsGate, ''), '    - name: Compute component pin hashes\n      id: pin_hash\n      run: node build/ci.mjs pin-hash --platform "$PLATFORM" --components extras', windowsGate + '    - name: Compute component pin hashes\n      id: pin_hash\n      run: node build/ci.mjs pin-hash --platform "$PLATFORM" --components extras'), /before the macro smoke/],
    ['conditional core gate', 'release-host-sdk', mutate(host, coreGate.replace('\n      run:', "\n      if: inputs.platform != 'darwin-x64'\n      run:"), coreGate.replace('\n      run:', "\n      if: inputs.skip_gate != true\n      run:")), /run the gate whenever stage3 is built/],
    ['prepare without the core gate', 'prepare', mutate(prepare, coreGate.replace(CORE_GATE, PREPARE_GATE), ''), /Self-check the stage 3 compiler/],
    ['direct smoke.mjs call', 'prepare', mutate(prepare, CORE_GATE, 'node build/ci/smoke.mjs --sdk ../host-sdk --platform "$PLATFORM"'), /through build\/ci\.mjs stage3-smoke/],
  ];
  for (const [name, workflow, mutated, pattern] of cases) {
    assert.throws(() => stage3Gates(`${workflow}.yml`, mutated), pattern, name);
  }
});
