import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';

const linux = { skip: process.platform !== 'linux' };
const setup = path.join(repo, 'build/setup.mjs');
const { jobs } = (() => {
  const res = spawnSync('python3', ['-c', 'import json,sys,yaml; print(json.dumps(yaml.safe_load(sys.stdin)))'], {
    input: fs.readFileSync(path.join(repo, '.github/workflows/release.yml')), encoding: 'utf8',
  });
  assert.equal(res.status, 0, res.stderr);
  return JSON.parse(res.stdout);
})();
const lanes = [
  { key: 'darwin-arm64', tuple: 'darwin_aarch64_cjnative', suffix: '-darwin', core: 'host-sdk-core-darwin', run: 'run_extras_darwin' },
  { key: 'darwin-x64', tuple: 'darwin_x86_64_cjnative', suffix: '-darwin-x64', core: 'host-sdk-darwin-x64', run: 'run_extras_darwin_x64' },
];
const job = (half, { suffix }) => jobs[`host-sdk-extras${half && '-' + half}${suffix}`];
const script = ({ steps }) => steps.map((step) => step.run ?? '').join('\n');
const download = ({ steps }, name) => steps.find((s) => s.uses?.startsWith('actions/download-artifact@') && s.with.name === name);
const upload = ({ steps }) => steps.find((s) => s.uses?.startsWith('actions/upload-artifact@'));

function node(...args) {
  const res = spawnSync(process.execPath, args, { cwd: repo, encoding: 'utf8' });
  assert.equal(res.status, 0, res.stderr);
}

// Every entry under root: type, permission bits and content or link target.
function tree(root) {
  const entries = {};
  for (const name of fs.readdirSync(root, { recursive: true }).sort()) {
    const file = path.join(root, name);
    const stat = fs.lstatSync(file);
    const mode = (stat.mode & 0o777).toString(8);
    if (stat.isSymbolicLink()) entries[name] = 'link ' + fs.readlinkSync(file);
    else entries[name] = stat.isDirectory() ? 'dir ' + mode : `file ${mode} ${fs.readFileSync(file, 'utf8')}`;
  }
  return entries;
}

// The layout build-extras.mjs leaves on a Darwin core: stdx/ and tools/ next to files it must not ship.
function builtSdk(dir, tuple) {
  const put = (rel, mode = 0o644) => {
    fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
    fs.writeFileSync(path.join(dir, rel), rel);
    fs.chmodSync(path.join(dir, rel), mode);
  };
  for (const rel of ['bin/cjc', 'envsetup.sh', `lib/${tuple}/libcangjie-std-core.a`]) put(rel, 0o755);
  for (const linkage of ['static', 'dynamic']) {
    put(`stdx/${tuple}/${linkage}/stdx/stdx.net.tls.cjo`);
    put(`stdx/${tuple}/${linkage}/stdx/libstdx.net.tls.${linkage === 'static' ? 'a' : 'dylib'}`, 0o755);
  }
  for (const tool of ['cjpm', 'cjfmt', 'hle', 'cjcov', 'node']) put('tools/bin/' + tool, 0o755);
  put('tools/lib/libcjdemo.1.dylib', 0o755);
  put('tools/config/cangjie-format.toml', 0o600);
  fs.symlinkSync('libcjdemo.1.dylib', path.join(dir, 'tools/lib/libcjdemo.dylib'));
  fs.symlinkSync('stdx.net.tls.cjo', path.join(dir, `stdx/${tuple}/static/stdx/alias.cjo`));
}

test('Darwin stdx and tools overlays are disjoint and together equal the full extras overlay', linux, (t) => {
  for (const { key, tuple } of lanes) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-darwin-extras-'));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const at = (name) => path.join(dir, name);
    builtSdk(at('sdk'), tuple);
    const trees = {};
    for (const flag of ['extras-stdx-overlay', 'extras-tools-overlay', 'extras-overlay']) {
      node(setup, 'pack', '--pax', '--' + flag, '--platform', key, '--archive', at(flag + '.tar'), '--dir', at('sdk'));
      node(setup, 'unpack', '--archive', at(flag + '.tar'), '--dir', at(flag));
      trees[flag] = tree(at(flag));
    }
    const { 'extras-stdx-overlay': stdx, 'extras-tools-overlay': tools, 'extras-overlay': all } = trees;
    assert.deepEqual(Object.keys(stdx).filter((name) => Object.hasOwn(tools, name)), [], `${key}: overlapping entries`);
    assert.deepEqual({ ...stdx, ...tools }, all, `${key}: the halves must add up to the full overlay`);

    // The overlays carry everything built except the core's own files.
    const sdk = tree(at('sdk'));
    const extras = Object.fromEntries(Object.entries(sdk).filter(([name]) => /^(stdx|tools)(\/|$)/.test(name)));
    assert.deepEqual(all, extras, key);
    assert.equal(all['tools/lib/libcjdemo.dylib'], 'link libcjdemo.1.dylib');
    assert.match(all['tools/bin/cjpm'], /^file 755 /);

    // Unpacking both halves over the core restores the SDK, in either order.
    for (const order of [['stdx', 'tools'], ['tools', 'stdx']]) {
      const out = at(order.join('-'));
      for (const rel of ['bin', 'lib', 'envsetup.sh']) fs.cpSync(at('sdk/' + rel), path.join(out, rel), { recursive: true });
      for (const half of order) node(setup, 'unpack', '--archive', at(`extras-${half}-overlay.tar`), '--dir', out);
      assert.deepEqual(tree(out), sdk, `${key}: ${order}`);
    }
  }
});

test('each Darwin half builds, caches and uploads only its own overlay', () => {
  for (const lane of lanes) {
    for (const [half, other, only] of [
      ['stdx', 'tools', '--only stdx '],
      ['tools', 'stdx', '--only stdx,tools --stdx-subset minimal '],
    ]) {
      const current = job(half, lane), run = script(current), name = half + lane.suffix;
      assert.deepEqual(current.needs, ['plan', lane.core, 'apple-sdks-probe', 'apple-sdks-pack'], name);
      assert.ok(current.if.includes(`needs.plan.outputs.${lane.run} == 'true'`), name);
      assert.ok(run.includes(`build-extras.mjs ${only}--platform "$PLATFORM" --sdk ../host-sdk --host-sdk ../linux-sdk `), name);
      assert.ok(run.includes(`pack --pax --extras-${half}-overlay --platform "$PLATFORM" --archive extras-${half}-overlay.tar`), name);
      assert.doesNotMatch(run, new RegExp(`extras-${other}-overlay|--extras-overlay`), name);
      const { with: artifact } = upload(current);
      assert.equal(artifact.name, `extras-${half}-\${{ env.PLATFORM }}`);
      assert.equal(artifact.path, `extras-${half}-overlay.tar`);
      assert.equal(artifact['compression-level'], 0);
      // Both halves link stdx.net.tls, so both need the Darwin OpenSSL.
      assert.match(run, /export CJCJ_NATIVE_OPENSSL_LIB="\$PWD\/\.darwin-openssl\/lib"/, name);
    }
    // Both halves run cjpm via --cjpm-sdk ../linux-host; only tools link cjbind and ship node.
    const toolInputs = /-node"|--target-node|--cjbind|--repos \S*tools|src\/tools/;
    assert.doesNotMatch(script(job('stdx', lane)), toolInputs);
    assert.match(script(job('tools', lane)), toolInputs);
    for (const half of ['stdx', 'tools']) {
      assert.match(script(job(half, lane)), /setup\.mjs host-sdk --platform linux-x64 --out \.\.\/linux-host/, half);
      assert.match(script(job(half, lane)), /--cjpm-sdk \.\.\/linux-host/, half);
    }
  }
});

test('the Darwin extras download their inputs side by side, into the places that unpack them', linux, (t) => {
  const env = {
    NATIVE_BASE: '${{ needs.plan.outputs.prepare_run_id }} native-base-${{ env.PLATFORM }}',
    LINUX_SDK: '${{ needs.plan.outputs.linux_sdk_run_id || github.run_id }} ${{ needs.plan.outputs.linux_sdk_artifact }}',
    LINUX_BASE: '${{ needs.plan.outputs.prepare_run_id }} native-base-linux-x64',
  };
  const runs = [
    { BOOTSTRAP_MODE: 'full', INCREMENTAL: 'false' }, { BOOTSTRAP_MODE: 'seed', INCREMENTAL: 'false' },
    { BOOTSTRAP_MODE: 'full', INCREMENTAL: 'true' },
  ];
  for (const lane of lanes) for (const half of ['stdx', 'tools']) {
    const { steps } = job(half, lane), name = half + lane.suffix;
    const start = steps.find((s) => s.run?.includes('download-start'));
    assert.deepEqual(start.env, { GH_TOKEN: '${{ github.token }}', ...env }, name);
    // The core decides the cache key, so it alone comes before the cache lookup.
    const direct = steps.filter((s) => s.uses?.startsWith('actions/download-artifact@'));
    assert.deepEqual(direct.map((s) => s.with.path), ['core'], name);
    const base = steps.find((s) => s.id === 'base');
    const stage = steps.find((s) => s.run?.includes('native-seed'));
    assert.ok(steps.indexOf(start) < steps.findIndex((s) => s.name === 'Restore Apple SDKs'), name);
    assert.ok(steps.indexOf(base) < steps.indexOf(stage), name);
    // Every archive is waited for in the step that unpacks it, right before it does.
    const order = (run, ...parts) => assert.deepEqual(parts.map((p) => run.indexOf(p)).toSorted((a, b) => a - b), parts.map((p) => {
      assert.ok(run.includes(p), `${name}: ${p}`);
      return run.indexOf(p);
    }), name);
    order(base.run, 'download-wait --name native-base', 'unpack-base --dir ../base', 'download-wait --name linux-sdk', 'unpack-sdk');
    order(stage.run, 'download-wait --name linux-base', 'unpack-base --archive "$RUNNER_TEMP/linux-base/native-base.tar"');
    assert.equal(stage.if, `${start.if} && (env.BOOTSTRAP_MODE == 'seed' || env.INCREMENTAL == 'true')`, name);
  }

  // Run the step itself, with a gh that records what it is asked for.
  const { run } = job('tools', lanes[0]).steps.find((s) => s.run?.includes('download-start'));
  for (const mode of runs) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-darwin-inputs-'));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const at = (...parts) => path.join(dir, ...parts);
    for (const sub of ['bin', 'temp', 'work']) fs.mkdirSync(at(sub));
    // A copy: ci.mjs does nothing when started through a symlink.
    fs.cpSync(path.join(repo, 'build'), at('work/build'), { recursive: true });
    fs.writeFileSync(at('bin/gh'), '#!/bin/sh\n[ "$1 $2 $4 $6" = "run download --name --dir" ] && echo "$3" > "$7/$5"\n', { mode: 0o755 });
    const bash = (text) => spawnSync('bash', ['-e', '-o', 'pipefail', '-c', text], { cwd: at('work'), encoding: 'utf8', timeout: 20_000, env: {
      ...process.env, ...mode, PATH: `${at('bin')}:${path.dirname(process.execPath)}:${process.env.PATH}`, RUNNER_TEMP: at('temp'),
      NATIVE_BASE: '11 native-base-darwin-arm64', LINUX_SDK: '22 stage2-sdk-linux-x64', LINUX_BASE: '11 native-base-linux-x64',
    } });
    const started = bash(run);
    assert.equal(started.status, 0, started.stderr);
    const seeded = mode.BOOTSTRAP_MODE === 'seed' || mode.INCREMENTAL === 'true';
    for (const name of ['native-base', 'linux-sdk', ...(seeded ? ['linux-base'] : [])]) {
      const waited = bash(`node build/ci.mjs download-wait --name ${name}`);
      assert.equal(waited.status, 0, `${name}: ${waited.error ?? waited.stderr}`);
    }
    assert.equal(fs.readFileSync(at('work/native-base-darwin-arm64'), 'utf8'), '11\n');
    assert.equal(fs.readFileSync(at('work/linux-sdk/stage2-sdk-linux-x64'), 'utf8'), '22\n');
    assert.equal(fs.existsSync(at('temp/linux-base')), seeded, JSON.stringify(mode));
    if (seeded) assert.equal(fs.readFileSync(at('temp/linux-base/native-base-linux-x64'), 'utf8'), '11\n');
  }
});

test('one Darwin OpenSSL cache entry per architecture has a single writer', () => {
  for (const lane of lanes) {
    const [stdx, tools] = ['stdx', 'tools'].map((half) => job(half, lane).steps);
    const restore = (steps) => steps.find((s) => s.id === 'openssl_cache');
    const save = (steps) => steps.filter((s) => s.uses?.startsWith('actions/cache/save@') && s.with.path === '.darwin-openssl');
    assert.deepEqual(restore(tools), restore(stdx));
    assert.match(restore(stdx).with.key, /^darwin-openssl-v1-\$\{\{ env\.PLATFORM \}\}-/);
    assert.equal(save(tools).length, 0);
    assert.equal(save(stdx).length, 1);
    assert.deepEqual(save(stdx)[0].with, restore(stdx).with);
    assert.ok(stdx.indexOf(save(stdx)[0]) < stdx.findIndex((s) => s.run?.includes('build-extras.mjs')));
  }
});

test('the Darwin assemble jobs join the core with both overlays and build nothing', () => {
  for (const lane of lanes) {
    const assemble = job('', lane), run = script(assemble);
    const halves = ['stdx', 'tools'].map((half) => `host-sdk-extras-${half}${lane.suffix}`);
    assert.deepEqual(assemble.needs, ['plan', ...halves]);
    for (const half of halves) assert.ok(assemble.if.includes(`needs.${half}.result == 'success'`), half);
    assert.ok(assemble.if.includes(`needs.plan.outputs.${lane.run} == 'true'`));
    assert.equal(assemble['runs-on'], 'ubuntu-24.04');
    assert.doesNotMatch(run, /build-extras|setup\.mjs (deps|sources|unpack-apple-sdks)/);
    // Same core artifact and run as the halves were built against, so resume=core keeps working.
    const core = 'host-sdk-core-${{ env.PLATFORM }}';
    assert.equal(download(assemble, core).with['run-id'], download(job('stdx', lane), core).with['run-id']);
    const order = ['unpack-sdk --archives host-sdk-core.tar --dir ../host-sdk --verify if-present',
      'unpack --archive extras-stdx-overlay.tar --dir ../host-sdk', 'unpack --archive extras-tools-overlay.tar --dir ../host-sdk',
      'pack --archive host-sdk.tar --dir ../host-sdk'].map((text) => run.indexOf(text));
    assert.ok(order[0] >= 0);
    assert.deepEqual(order, [...order].sort((a, b) => a - b));
    for (const half of ['stdx', 'tools']) {
      const artifact = download(assemble, upload(job(half, lane)).with.name);
      assert.ok(artifact, half);
      assert.equal(artifact.with['run-id'], undefined, 'overlays always come from this run');
    }
    // Packaging still waits for one job and reads the same artifact name.
    const pkg = jobs['package' + lane.suffix];
    assert.equal(upload(assemble).with.name, 'host-sdk-${{ env.PLATFORM }}');
    assert.ok(pkg.needs.includes('host-sdk-extras' + lane.suffix));
    assert.ok(!pkg.needs.some((name) => halves.includes(name)));
  }
});
