import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { parseCliArgs, repo } from '../../build/common.mjs';
import { findStaticPgoProfile, pgoBuildOptions } from '../../build/compiler/pgo.mjs';
import { DEFAULT_OUTPUT, parseTrainArgs, runTraining } from '../../build/train-pgo-profile.mjs';
import { STAGE3_PROBE_EXPECTED } from '../../build/ci/smoke.mjs';
import { sdkPlatform } from '../../build/lib/platforms.mjs';

const indexed = Buffer.from('ff6c70726f6669810800000000000001', 'hex');
const platform = sdkPlatform();
const posix = { skip: process.platform === 'win32' };
const linux = { skip: process.platform !== 'linux' };

function put(file, body = '', mode) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, body, { mode });
}

function script(file, code) {
  put(file, '#!/usr/bin/env node\n' + code, 0o755);
}

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'stage3-pgo-test-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = (...parts) => path.join(dir, ...parts);
  const log = file('calls.jsonl');
  const env = { ...process.env, PGO_TEST_LOG: log };
  const cli = (script, args, extraEnv) => spawnSync(
    process.execPath, [path.join(repo, 'build', script + '.mjs'), ...args],
    { cwd: dir, env: { ...env, ...extraEnv }, encoding: 'utf8' },
  );
  const calls = () => fs.existsSync(log)
    ? fs.readFileSync(log, 'utf8').trim().split('\n').map(JSON.parse)
    : [];
  return { file, env, cli, calls };
}

const record = `
const fs = require('node:fs');
const path = require('node:path');
const args = process.argv.slice(2);
const env = process.env;
const log = (kind, extra = {}) => fs.appendFileSync(env.PGO_TEST_LOG, JSON.stringify({ kind, args, ...extra }) + '\\n');
`;

function fakeProfdata(tool) {
  script(tool, record + `
log('profdata');
if (args.includes('--version')) {
  console.log('LLVM version ' + (env.PGO_TEST_LLVM_VERSION ?? '23.1.8'));
} else if (args[0] === 'merge') {
  const dst = args.find(arg => arg.startsWith('-output=')).slice(8);
  switch (env.PGO_TEST_MERGE) {
    case 'failure': console.error('malformed profile'); process.exit(2);
    case 'missing': break;
    case 'empty': fs.writeFileSync(dst, ''); break;
    case 'invalid': fs.writeFileSync(dst, 'not indexed'); break;
    default: fs.writeFileSync(dst, Buffer.from('${indexed.toString('hex')}', 'hex'));
  }
} else if (args[0] === 'show') {
  if (env.PGO_TEST_SHOW === 'invalid') {
    console.error('truncated indexed profile');
    process.exit(1);
  }
  console.log('Instrumentation level: ' + (env.PGO_TEST_SHOW === 'frontend' ? 'Front-end' : 'IR  entry_first = 0'));
  console.log('Total functions: ' + (env.PGO_TEST_SHOW === 'empty' ? '0' : '42'));
  console.log('Maximum function count: ' + (env.PGO_TEST_SHOW === 'uncounted' ? '0' : '12'));
  console.log('Maximum internal block count: 0');
} else {
  process.exit(9);
}
`);
}

function fakeCompiler(cjc) {
  script(cjc, record + `
const pattern = env.LLVM_PROFILE_FILE;
log('cjc', { pattern, home: env.CANGJIE_HOME });
if (env.PGO_TEST_COMPILER === 'failure' && args.includes('--package')) process.exit(3);
if (env.PGO_TEST_RAW !== 'missing') {
  fs.writeFileSync(pattern.replace('%p', process.pid), env.PGO_TEST_RAW === 'empty' ? '' : 'raw counters');
}
const out = args[args.indexOf('-o') + 1];
if (args.includes('--package')) fs.writeFileSync(out, 'archive');
else {
  const program = ${JSON.stringify('#!/usr/bin/env node\nconsole.log(' + JSON.stringify(STAGE3_PROBE_EXPECTED) + ');\n')};
  fs.writeFileSync(out, program, { mode: 0o755 });
}
`);
}

test('PGO build arguments accept separated and inline paths and reject malformed combinations', (t) => {
  const fixtureRoot = fixture(t).file('checkout');
  const pgo = (...args) => pgoBuildOptions(parseCliArgs(args), { repoRoot: fixtureRoot, env: {} });
  assert.equal(pgo('--stage', 'stage3'), null);
  const built = pgo('--stage=stage3', '--pgo-generate', 'raw');
  assert.equal(built.generateDir, path.resolve('raw'));
  assert.equal(built.compileOption, JSON.stringify('--pgo-instr-gen=' + path.resolve('raw/cjc-%p.profraw').split(path.sep).join('/')));
  const used = pgo('--stage=stage3', '--pgo-profile=compiler.profdata');
  assert.equal(used.profileFile, path.resolve('compiler.profdata'));
  assert.equal(used.compileOption, JSON.stringify('--pgo-instr-use=' + path.resolve('compiler.profdata').split(path.sep).join('/')));
  for (const [args, error] of [
    [['--stage=stage2', '--pgo-generate=raw'], /requires --stage stage3/],
    [['--pgo-generate=raw', '--pgo-profile=compiler.profdata'], /mutually exclusive/],
    [['--pgo-generate'], /--pgo-generate requires a path/],
    [['--pgo-profile='], /--pgo-profile requires a path/],
    [['--pgo-profile=compiler.profraw'], /requires a \.profdata file/],
    [['--pgo-generate=one', '--pgo-generate=two'], /duplicate --pgo-generate/],
  ]) {
    assert.throws(() => pgo(...(args[0].startsWith('--stage') ? [] : ['--stage=stage3']), ...args), error);
  }
});

test('stage3 discovers platform static profiles, honors CJCJ_PGO_PROFILE, and supports opt-out', (t) => {
  const root = fixture(t).file('checkout');
  const generic = path.join(root, 'build/profiles/cjc-selfhost.profdata');
  const platformProfile = path.join(root, 'build/profiles/cjc-selfhost-linux-x64.profdata');
  put(generic, 'generic profile');
  put(platformProfile, 'platform profile');
  const options = { stage: 'stage3' };
  const selected = pgoBuildOptions(options, { repoRoot: root, platformKey: 'linux-x64', env: {} });
  assert.equal(selected.profileFile, platformProfile);
  assert.equal(selected.profileDigest, crypto.createHash('sha256').update('platform profile').digest('hex'));
  assert.match(selected.compileOption, /--pgo-instr-use=/);
  const environment = path.join(root, 'env.profdata');
  put(environment, 'environment profile');
  assert.equal(pgoBuildOptions(options, { repoRoot: root, platformKey: 'linux-x64', env: { CJCJ_PGO_PROFILE: environment } }).profileFile, environment);
  const thin = { ...options, thinlto: true };
  assert.equal(pgoBuildOptions(thin, { repoRoot: root, platformKey: 'linux-x64', env: {} }), null);
  assert.equal(pgoBuildOptions(thin, { repoRoot: root, env: { CJCJ_PGO_PROFILE: environment } }).profileFile, environment);
  assert.equal(pgoBuildOptions({ ...thin, 'pgo-generate': root }).generateDir, root);
  assert.equal(pgoBuildOptions({ ...options, 'no-pgo-profile': true }, { repoRoot: root, platformKey: 'linux-x64', env: {} }), null);
  assert.equal(pgoBuildOptions({ stage: 'stage2' }, { repoRoot: root, platformKey: 'linux-x64', env: { CJCJ_PGO_PROFILE: environment } }), null);
  assert.throws(() => pgoBuildOptions({ ...options, 'pgo-profile': environment, 'no-pgo-profile': true }, { repoRoot: root, platformKey: 'linux-x64', env: {} }), /cannot be combined/);
  assert.equal(pgoBuildOptions({ ...options, 'pgo-profile': environment, incremental: true }, { repoRoot: root, platformKey: 'linux-x64', env: {} }).profileDigest,
    crypto.createHash('sha256').update('environment profile').digest('hex'));
});

test('stage3 builds forward gen/use through legacy and modern cjpm, then train and merge with the generated SDK', linux, (t) => {
  const { file, cli, calls } = fixture(t);
  const source = file('source');
  const host = file('host');
  const native = file('native');
  const gen = file('stage3-pgo-gen');
  const rawDir = file('raw');
  const profile = file('compiler profile.profdata');
  const tool = file('native/third_party/llvm/bin/llvm-profdata');
  const manifest = '[workspace]\ncompile-option = "-O2"\n';
  fakeProfdata(tool);
  fakeCompiler(file('fixture-cjc'));
  put(file('bin/git'), '#!/bin/sh\nprintf "fixture\\n"\n', 0o755);
  put(file('host/LICENSE'));
  put(file('host/Open_Source_Software_Notice.docx'));
  put(file('parent/bin/cjc'), 'stage2');
  put(file('std/modules', platform.tuple, 'std.core.cjo'));
  put(file('native/third_party/flatbuffers/bin/flatc'), '#!/bin/sh\nexit 0\n', 0o755);
  put(file('source/cjpm.toml'), manifest);
  put(file('source/packages/cjc/cjpm.toml'), '[package]\nname = "cjc"\n');
  put(file('source/schema/StdxChirFormat.fbs'));
  put(file('source/schema/chir-attributes.txt'));
  put(file('source/packages/chir/src/Enums.cj'), 'public func AttributeIndex(attr: Attribute): Int64 {\ncase Attribute.Debug => 0\n}\n');
  put(file('source/runtime_shim/build_shim.mjs'), `
import fs from 'node:fs';
for (const name of ['cjselfhost_llvmshim', 'cjc_llvm_backend', 'cjc_runtime_config', 'cjc_heap_defaults', 'cjc_mimalloc'])
  fs.writeFileSync('runtime_shim/' + name + '.o', 'fixture');
`);
  script(file('host/tools/bin/cjpm'), record + `
if (args.includes('--help')) {
  if (env.PGO_TEST_CJPM_CLI === '1') console.log('--opt-level --override-compile-option --override-link-option');
} else {
  log('cjpm', { manifest: fs.readFileSync('cjpm.toml', 'utf8'), launcher: env.CJPM_CJC_WRAPPER });
  const bin = path.join(args[args.indexOf('--target-dir') + 1], 'release', 'bin');
  fs.mkdirSync(bin, { recursive: true });
  fs.copyFileSync(env.PGO_TEST_CJC, path.join(bin, 'cjc'));
}
`);
  const build = (out, args, extraEnv) => cli('build-compiler', [
    '--stage', 'stage3', '--sdk', file('parent'), '--host-sdk', host, '--native', native,
    '--std', file('std'), '--source', source, '--out', out, ...args,
  ], { PATH: file('bin') + path.delimiter + process.env.PATH, PGO_TEST_CJC: file('fixture-cjc'), ...extraEnv });

  const instrumented = build(gen, ['--pgo-generate', rawDir], { PGO_TEST_CJPM_CLI: '0' });
  assert.equal(instrumented.status, 0, instrumented.stderr);
  assert.ok(fs.statSync(file('stage3-pgo-gen/bin/cjc')).isFile());
  const legacy = calls().find(({ kind }) => kind === 'cjpm');
  const genFlag = '--pgo-instr-gen=' + path.join(rawDir, 'cjc-%p.profraw');
  assert.ok(legacy.manifest.includes(JSON.stringify(genFlag).replaceAll('"', '\\"')));
  assert.equal(fs.readFileSync(file('source/cjpm.toml'), 'utf8'), manifest);

  put(file('raw/old.profraw'), 'stale profile');
  const trained = cli('ci', ['pgo-train', '--sdk', gen, '--source', source, '--profraw-dir', rawDir, '--out', profile]);
  assert.equal(trained.status, 0, trained.stderr);
  assert.deepEqual(fs.readFileSync(profile), indexed);
  const workloads = calls().filter(({ kind }) => kind === 'cjc');
  assert.equal(workloads.length, 2);
  assert.match(workloads[0].args[0], /probe\.cj$/);
  assert.deepEqual(workloads[1].args.slice(0, 8), [
    '-O2', '--package', file('source/packages/chir/src'), '--module-name', 'cjcj',
    '--import-path', file('stage3-pgo-gen/share/cjcj/cjo'), '--output-type=staticlib',
  ]);
  const session = path.dirname(workloads[0].pattern);
  assert.equal(path.dirname(session), rawDir);
  assert.ok(workloads.every(({ pattern, home }) => pattern === path.join(session, 'cjc-%p.profraw') && home === gen));
  const merge = calls().find(({ args }) => args[0] === 'merge' && !args.includes('--version'));
  assert.deepEqual(merge.args.slice(0, 3), ['merge', '--instr', '--failure-mode=any']);
  assert.match(merge.args[3], /^-output=.*\.pgo-merge-/);
  const raws = fs.readdirSync(session);
  assert.equal(raws.length, 2);
  assert.deepEqual(merge.args.slice(4), raws.map((raw) => path.join(session, raw)).sort());

  const optimized = build(file('stage3'), ['--pgo-profile=' + profile], {
    PGO_TEST_CJPM_CLI: '1', CJPM_CJC_WRAPPER: '/nonexistent-launcher',
  });
  assert.equal(optimized.status, 0, optimized.stderr);
  const modern = calls().filter(({ kind }) => kind === 'cjpm').at(-1);
  assert.equal(modern.args[modern.args.indexOf('--override-compile-option') + 1],
    `--trimpath ${JSON.stringify(source)} ${JSON.stringify('--pgo-instr-use=' + profile)}`);
  assert.equal(modern.manifest, manifest);
  assert.equal(modern.launcher, undefined);

  for (const modern of [false, true]) {
    const thin = build(file('thin-' + modern), ['--thinlto', '--pgo-profile', profile], {
      PGO_TEST_CJPM_CLI: modern ? '1' : '0',
    });
    assert.equal(thin.status, 0, thin.stderr);
    const invocation = calls().filter(c => c.kind === 'cjpm').at(-1);
    const options = modern ? invocation.args[invocation.args.indexOf('--override-compile-option') + 1]
      : JSON.parse(invocation.manifest.split('compile-option = ')[1]);
    assert.ok(options.endsWith(`${JSON.stringify('--pgo-instr-use=' + profile)} "--lto=thin"`), options);
  }

  const beforeDefault = calls().length;
  const normal = build(file('default'), [], { PGO_TEST_CJPM_CLI: '1', CJPM_CJC_WRAPPER: '', CANGJIE_COMPILER_LAUNCHER: '' });
  assert.equal(normal.status, 0, normal.stderr);
  const defaultCalls = calls().slice(beforeDefault);
  assert.deepEqual(defaultCalls.map(({ kind }) => kind), ['cjpm']);
  assert.doesNotMatch(defaultCalls[0].args.join(' '), /--pgo-|--lto/);
  put(file('source/build/profiles/cjc-selfhost.profdata'), indexed);
  const automatic = build(file('automatic'), [], { PGO_TEST_CJPM_CLI: '1' });
  assert.equal(automatic.status, 0, automatic.stderr);
  const autoArgs = calls().filter(c => c.kind === 'cjpm').at(-1).args.join(' ');
  assert.ok(autoArgs.includes('--pgo-instr-use=' + file('source/build/profiles/cjc-selfhost.profdata')));
  assert.doesNotMatch(autoArgs, /--lto/);
});

test('stage3 profile use fails before assembling an SDK with missing, empty or invalid profiles', posix, (t) => {
  const { file, cli } = fixture(t);
  const tool = file('llvm-profdata');
  fakeProfdata(tool);
  put(file('empty.profdata'));
  put(file('invalid.profdata'), 'not indexed');
  put(file('indexed.profdata'), indexed);
  for (const [name, environment, error] of [
    ['missing', {}, /missing or empty PGO profile/],
    ['empty', {}, /missing or empty PGO profile/],
    ['invalid', {}, /invalid PGO profile/],
    ['indexed', { PGO_TEST_SHOW: 'invalid' }, /llvm-profdata show .* failed: truncated indexed profile/],
    ['indexed', { PGO_TEST_LLVM_VERSION: '20.1.2' }, /llvm-profdata from LLVM 23 is required/],
  ]) {
    const out = file('out');
    const result = cli('build-compiler', [
      '--stage=stage3', '--pgo-profile', file(name + '.profdata'), '--llvm-profdata', tool, '--out', out,
    ], environment);
    assert.equal(result.status, 1);
    assert.match(result.stderr, error);
    assert.ok(!fs.existsSync(out));
  }
  const raw = file('raw');
  const result = cli('build-compiler', ['--stage=stage3', '--pgo-generate', raw, '--llvm-profdata', file('missing-tool')]);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /llvm-profdata from LLVM 23 is required/);
  assert.ok(!fs.existsSync(raw));
});

test('pgo-train fails closed for missing tools, failed workloads, and unusable raw or merged data', posix, (t) => {
  const { file, cli, calls } = fixture(t);
  const sdk = file('instrumented');
  const rawDir = file('raw');
  const profile = file('merged.profdata');
  const tool = file('llvm-profdata');
  fakeProfdata(tool);
  fakeCompiler(file('instrumented/bin/cjc'));
  put(file('source/packages/chir/src/input.cj'));
  put(file('instrumented/share/cjcj/cjo/import.cjo'));
  put(profile, 'previous profile');
  const train = (pathToTool, extraEnv) => cli('ci', [
    'pgo-train', '--sdk', sdk, '--source', file('source'), '--profraw-dir', rawDir,
    '--out', profile, '--llvm-profdata', pathToTool,
  ], extraEnv);

  const missingTool = train(file('missing-tool'), {});
  assert.equal(missingTool.status, 1);
  assert.match(missingTool.stderr, /llvm-profdata from LLVM 23 is required/);
  assert.deepEqual(calls(), []);
  assert.ok(!fs.existsSync(rawDir));
  const cross = cli('ci', ['pgo-train', '--sdk', sdk, '--profraw-dir', rawDir, '--out', profile,
    '--platform', 'windows-x64']);
  assert.equal(cross.status, 1);
  assert.match(cross.stderr, /PGO training requires a runnable stage3 compiler/);
  assert.deepEqual(calls(), []);

  for (const [environment, error, merged, inspected] of [
    [{ PGO_TEST_COMPILER: 'failure' }, /exited 3/, false, false],
    [{ PGO_TEST_RAW: 'missing' }, /no \.profraw files produced/, false, false],
    [{ PGO_TEST_RAW: 'empty' }, /missing or empty PGO profile: .*\.profraw/, false, false],
    [{ PGO_TEST_MERGE: 'failure' }, /llvm-profdata merge failed: malformed profile/, true, false],
    [{ PGO_TEST_MERGE: 'missing' }, /missing or empty PGO profile: .*\.profdata/, true, false],
    [{ PGO_TEST_MERGE: 'empty' }, /missing or empty PGO profile: .*\.profdata/, true, false],
    [{ PGO_TEST_MERGE: 'invalid' }, /expected indexed instrumentation data/, true, false],
    [{ PGO_TEST_SHOW: 'frontend' }, /expected IR instrumentation data/, true, true],
    [{ PGO_TEST_SHOW: 'empty' }, /no executed counters/, true, true],
    [{ PGO_TEST_SHOW: 'uncounted' }, /no executed counters/, true, true],
  ]) {
    const before = calls().length;
    const result = train(tool, environment);
    assert.equal(result.status, 1);
    assert.match(result.stderr, error);
    const commands = calls().slice(before).filter(({ kind }) => kind === 'profdata').map(({ args }) => args);
    assert.deepEqual(commands.map((args) => args.includes('--version') ? 'version' : args[0]),
      ['version', ...(merged ? ['merge'] : []), ...(inspected ? ['show'] : [])]);
    assert.equal(fs.readFileSync(profile, 'utf8'), 'previous profile');
    assert.ok(!fs.readdirSync(path.dirname(profile)).some((name) => name.startsWith('.pgo-merge-')));
  }
});

test('static trainer reuses an instrumented SDK, merges fresh profiles and validates before publishing', posix, (t) => {
  const { file, cli, calls } = fixture(t);
  const sdk = file('instrumented');
  const tool = file('instrumented/third_party/llvm/bin/llvm-profdata');
  fakeProfdata(tool);
  fakeCompiler(file('instrumented/bin/cjc'));
  put(file('work/stale.profraw'), 'stale');
  const output = file('profiles/cjc-selfhost.profdata');
  const args = ['--cjc', file('instrumented/bin/cjc'), '--work-dir', file('work'), '--output', output];
  const train = (workloads, env) => cli('train-pgo-profile', [
    ...args, ...workloads.flatMap(w => ['--workload', w]),
  ], env);
  const result = train(['"{cjc}" a.cj -o a', 'cjc b.cj -o b']);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(fs.readFileSync(output), indexed);
  assert.deepEqual(calls().map(c => c.kind), ['profdata', 'cjc', 'cjc', 'profdata', 'profdata']);
  const [version, first, second, merge, show] = calls();
  assert.deepEqual(version.args, ['merge', '--version']);
  assert.equal(first.home, sdk);
  assert.equal(second.home, sdk);
  assert.equal(first.pattern, second.pattern);
  assert.deepEqual(merge.args.slice(0, 4), ['merge', '--instr', '--failure-mode=any', '--sparse']);
  assert.equal(merge.args.length, 7);
  for (const file of merge.args.slice(5)) assert.equal(path.dirname(file), path.dirname(first.pattern));
  assert.deepEqual(show.args, ['show', '--instr', merge.args[4].slice(8)]);
  assert.deepEqual(fs.readdirSync(file('work')), ['stale.profraw']);

  put(output, 'previous');
  for (const [env, message] of [
    [{ PGO_TEST_RAW: 'missing' }, /no \.profraw files/],
    [{ PGO_TEST_SHOW: 'frontend' }, /expected IR instrumentation data/],
    [{ PGO_TEST_SHOW: 'uncounted' }, /no executed counters/],
  ]) {
    const failure = train(['"{cjc}" a.cj -o a'], env);
    assert.equal(failure.status, 1);
    assert.match(failure.stderr, message);
    assert.equal(fs.readFileSync(output, 'utf8'), 'previous');
  }
});

test('static trainer rejects incompatible LLVM before running a build or workload', posix, (t) => {
  const { file, cli, calls } = fixture(t);
  const tool = file('native/third_party/llvm/bin/llvm-profdata');
  fakeProfdata(tool);
  // Do not allow an unrelated llvm-profdata-23 on the host to satisfy the fallback.
  fs.mkdirSync(file('bin'));
  fs.symlinkSync(process.execPath, file('bin/node'));
  for (const flags of [['--llvm-profdata', tool], ['--', '--native=' + file('native')]]) {
    const result = cli('train-pgo-profile', ['--work-dir', file('work'), '--workload', 'false', ...flags],
      { PGO_TEST_LLVM_VERSION: '24.0.0', PATH: file('bin') });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /llvm-profdata from LLVM 23 is required/);
    assert.equal(fs.existsSync(file('work')), false);
  }
  assert.deepEqual(calls().map(c => c.args), [['merge', '--version'], ['merge', '--version']]);
});

test('ThinLTO is restricted to Linux stage3 and takes no value', (t) => {
  const { cli } = fixture(t);
  for (const args of [
    ['--stage', 'stage2', '--thinlto'],
    ['--stage', 'stage3', '--platform', 'windows-x64', '--thinlto'],
    ['--stage', 'stage3', '--thinlto=false'],
  ]) {
    const result = cli('build-compiler', args);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /--thinlto (requires a Linux stage3 build|takes no value)/);
  }
});

test('SDK assembly counts cannot stand in for a training workload', posix, (t) => {
  const { file } = fixture(t);
  const tool = file('llvm-profdata');
  put(tool, '#!/bin/sh\necho "LLVM version 23.1.8"\n', 0o755);
  const opts = parseTrainArgs(['--work-dir', file('work'), '--output', file('test.profdata'),
    '--llvm-profdata', tool, '--workload', 'true']);
  assert.throws(() => runTraining(opts, {
    run(cmd, args) {
      if (cmd === process.execPath) {
        const build = parseCliArgs(args.slice(1));
        put(path.join(build['pgo-generate'], 'plugin.profraw'), 'plugin counts');
      }
    },
  }), /no \.profraw files produced/);
  assert.ok(!fs.existsSync(opts.output));
});

test('ordinary stage3 selects the compact indexed profile shipped by the trainer', () => {
  assert.equal(findStaticPgoProfile(repo), DEFAULT_OUTPUT);
  const options = pgoBuildOptions(parseCliArgs(['--stage', 'stage3']), { repoRoot: repo, env: {} });
  assert.equal(options.profileFile, DEFAULT_OUTPUT);
  assert.equal(JSON.parse(options.compileOption), '--pgo-instr-use=' + DEFAULT_OUTPUT.split(path.sep).join('/'));
  const data = fs.readFileSync(options.profileFile);
  assert.ok(data.length < 5_000_000);
  assert.deepEqual(data.subarray(0, 8), indexed.subarray(0, 8));
});
