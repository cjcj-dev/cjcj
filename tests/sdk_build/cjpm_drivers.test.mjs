import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { loadPins, repo } from '../../build/common.mjs';
import { nativeStdx } from '../../build/build-extras.mjs';
import { checkPins } from '../../build/ci.mjs';
import { ALL_PLATFORMS } from '../../build/ci/config.mjs';
import { stdlibMembers } from '../../build/ci/stdlib-shards.mjs';
import { repoCheckoutDir } from '../../build/setup.mjs';
import { CANGJIE_PASSES_ARCHIVE, WASM_STDX_FILES } from '../../build/package/layout.mjs';

const tuple = 'linux_x86_64_cjnative';
const linux = { skip: process.platform !== 'linux' || process.arch !== 'x64' };

function fixture(t, producer = '') {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjpm drivers '));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  function put(file, text = 'fixture') {
    const dest = path.join(dir, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, text, { mode: 0o755 });
  }
  put('sdk/bin/cjc', '#!/bin/sh\nexit 97\n');
  put('sdk/tools/bin/cjpm', '#!/bin/sh\nexit 98\n');
  put('seed/tools/bin/cjpm', `#!${process.execPath}
const fs = require('node:fs'), path = require('node:path'), env = process.env;
const args = process.argv.slice(2);
const arg = flag => args.includes(flag) ? args[args.indexOf(flag) + 1] : undefined;
const target = arg('--target-dir'), member = arg('--member'), tuple = env.CJCJ_TARGET_TUPLE;
const root = env.CJCJ_INSTALL_PREFIX;
const cwd = path.basename(process.cwd());
fs.appendFileSync(env.LOG, JSON.stringify({cwd, args, member, target, root, env: Object.fromEntries(
  ['OUT_DIR','HOST','TARGET','NUM_JOBS','OPT_LEVEL','DEBUG','PROFILE','CANGJIE_HOME','CJPM_SDK_ROOT',
    'CJPM_CJC','CJPM_MANIFEST_DIR','CJW_THREADS','CANGJIE_STDX_PATH','CJCJ_STDX_SUBSET',
    'CJCJ_PCRE2_SOURCE','CJCJ_STDLIB_LTO_BC'].map(key => [key, env[key]])
)}) + '\\n');
if (!fs.statSync(env.OUT_DIR).isDirectory()) process.exit(99);
function emit(file, data = cwd) {
  const dest = path.resolve(root, file);
  fs.mkdirSync(path.dirname(dest), { recursive: true });
  fs.writeFileSync(dest, data);
}
${producer}`);
  const env = { ...process.env, LOG: dir + '/calls', PATH: dir + '/bin:' + process.env.PATH };
  const run = (script, args) => spawnSync(process.execPath, [repo + '/build/' + script + '.mjs', ...args],
    { cwd: dir, env, encoding: 'utf8' });
  const build = (name, ...args) => run('build-' + name, [
    '--sources', 'src', '--sdk', 'sdk', '--host-sdk', 'seed', '--jobs', '3', ...args,
  ]);
  const read = file => fs.readFileSync(path.join(dir, file), 'utf8');
  const calls = () => read('calls').trim().split('\n').map(JSON.parse);
  return { dir, put, run, build, calls, read };
}

function ok(result) {
  assert.equal(result.status, 0, result.stderr + result.stdout);
}

function checkInvocation(dir, { cwd, args, target, env }, sdk = dir + '/sdk') {
  assert.deepEqual(args.slice(0, 3), ['build', '--cjc', sdk + '/bin/cjc']);
  assert.equal(args[args.indexOf('--jobs') + 1], '3');
  assert.equal(env.CJPM_CJC, args[2]);
  assert.equal(env.CJPM_SDK_ROOT, sdk);
  assert.equal(env.CANGJIE_HOME, sdk);
  assert.equal(path.basename(env.CJPM_MANIFEST_DIR), cwd);
  assert.deepEqual([env.NUM_JOBS, env.PROFILE, env.DEBUG], ['3', 'release', 'false']);
  assert.equal(env.HOST, 'x86_64-unknown-linux-gnu');
  assert.ok(path.isAbsolute(target) && env.OUT_DIR.startsWith(target + path.sep));
}

test('cjcjLibs is pinned and fetched at its commit', linux, t => {
  const { dir, run, put, read } = fixture(t);
  assert.deepEqual(checkPins(loadPins(), ALL_PLATFORMS), []);
  assert.deepEqual(loadPins().repos.cjcjLibs, {
    url: 'https://github.com/cjcj-dev/cjcj-libs.git', sha: 'c9c72385abd9c3afd14e7c7ffc4033d354c9a2fa',
  });
  assert.equal(repoCheckoutDir(dir, 'cjcjLibs'), dir + '/cjcj-libs');
  const args = ['sources', '--out', 'src', '--repos', 'cjcjLibs'];
  put('bin/git', '#!/bin/sh\necho "$@" >> "$LOG"\n');
  ok(run('setup', args));
  const log = read('calls');
  assert.ok(log.includes(dir + '/src/cjcj-libs config remote.origin.url https://github.com/cjcj-dev/cjcj-libs.git'));
  assert.ok(log.includes('fetch --depth=1 origin c9c72385abd9c3afd14e7c7ffc4033d354c9a2fa'));
  const sha = 'a'.repeat(40);
  ok(run('setup', [...args, '--override', 'cjcjLibs=' + sha]));
  assert.ok(read('calls').includes('fetch --depth=1 origin ' + sha));
});

test('stdx distinguishes the legacy Python bridge from native manifests without patching', t => {
  const { dir, put, read } = fixture(t);
  assert.equal(nativeStdx(dir), false);
  put('cjpm.toml', '[package]\nname = "stdx"\n');
  put('build.cj', 'execute(python, "cjpm_build.py", "build")');
  assert.equal(nativeStdx(dir), false);
  put('build.cj', 'main() { println("cjpm::rerun-if-changed=src") }');
  put('build.py');
  assert.equal(nativeStdx(dir), true);
  assert.equal(read('build.cj'), 'main() { println("cjpm::rerun-if-changed=src") }');
});

test('cjpm-only extras use seed cjpm for stdx and the selected tools member', linux, t => {
  const { dir, build, put, read, calls } = fixture(t, `
    if (cwd === 'stdx') emit(tuple + '/static/stdx/stdx.encoding.json.cjo');
    else emit(target + '/release/bin/cjpm');
  `);
  put('src/stdx/cjpm.toml');
  put('src/tools/cjpm.toml');
  put('src/tools/packages/cjpm/config/cangjie-repo.toml', 'repo config');
  put('include/cangjie/CHIR/IR/AttributeInfo.h', 'class AttributeInfo {};');
  ok(build('extras', '--only', 'cjpm', '--include', 'include'));
  const stages = calls();
  assert.deepEqual(stages.map(c => c.cwd), ['stdx', 'tools']);
  for (const stage of stages) checkInvocation(dir, stage);
  const [stdx, tools] = stages;
  assert.equal(stdx.env.CJCJ_STDX_SUBSET, 'minimal');
  assert.equal(stdx.env.TARGET, stdx.env.HOST);
  assert.ok(stdx.args.some(arg => arg.includes('local_mode_api=on')));
  assert.notEqual(stdx.target, tools.target);
  assert.equal(tools.member, 'packages/cjpm');
  assert.equal(tools.env.CANGJIE_STDX_PATH, dir + '/sdk/stdx/' + tuple + '/static/stdx');
  assert.equal(read('sdk/tools/bin/cjpm'), 'tools');
  assert.equal(read('sdk/tools/config/cangjie-repo.toml'), 'repo config');
});

test('a native build failure never invokes the legacy producer', linux, t => {
  const { build, put, calls, dir } = fixture(t, 'process.exit(42);');
  put('src/stdx/cjpm.toml');
  put('src/stdx/build.py', 'open("ran", "w").close()');
  put('include/cangjie/CHIR/IR/AttributeInfo.h', 'class AttributeInfo {};');
  const result = build('extras', '--only', 'stdx', '--include', 'include');
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /exited 42/);
  assert.equal(calls().length, 1);
  assert.equal(fs.existsSync(dir + '/src/stdx/ran'), false);
});

test('Wasm stdx uses the host compiler with the target tuple and static install', linux, t => {
  const { build, put, calls, dir, read } = fixture(t, `
    for (const file of ${JSON.stringify(WASM_STDX_FILES)}) emit(tuple + '/' + file);
  `);
  put('src/stdx/cjpm.toml');
  put('sdk/modules/wasm32_wasi_cjnative/std/std.core.cjo');
  put('sdk/third_party/wasi-sysroot/include/wasi/api.h');
  for (const name of ['clang', 'clang++', 'llvm-ar', 'llvm-ranlib']) put('sdk/third_party/llvm/bin/' + name);
  ok(build('extras', '--only', 'stdx', '--target', 'wasm32-wasi'));
  const [call] = calls();
  checkInvocation(dir, call);
  assert.equal(call.env.TARGET, 'wasm32-wasi');
  assert.equal(call.args[call.args.indexOf('--target') + 1], 'wasm32-wasi');
  assert.ok(call.args.some(arg => arg.includes('local_mode_api=off')));
  assert.equal(read('sdk/stdx/wasm32_wasi_cjnative/' + WASM_STDX_FILES[0]), 'stdx');
});

test('cjpm runtime builds and verifies separate Wasm thread profiles', linux, t => {
  const { build, put, calls, dir, read } = fixture(t, `
    emit('lib/' + tuple + '/libcangjie-runtime.a', env.CJW_THREADS);
    emit('modules/' + tuple + '/rt_wasm.cjo', env.CJW_THREADS);
  `);
  put('src/cjcj-runtime/cjpm.toml');
  put('src/cjcj-runtime/packages/rt_obj/object_header.cj');
  put('sdk/third_party/llvm/bin/llvm-nm', '#!/bin/sh\necho "0 T runtime"\n');
  ok(build('runtime', '--cross', 'wasm32-js', '--out', 'out'));
  const stages = calls();
  assert.deepEqual(stages.map(c => c.env.CJW_THREADS), ['OFF', 'ON']);
  assert.notEqual(stages[0].root, stages[1].root);
  for (const call of stages) {
    checkInvocation(dir, call);
    assert.equal(call.env.TARGET, 'wasm32-js');
    assert.ok(call.args.includes('--freestanding'));
    const threaded = call.env.CJW_THREADS === 'ON';
    assert.equal(call.args.includes('--wasm-threads'), threaded);
    const prefix = threaded ? 'out/install-ON/' : 'out/';
    for (const file of ['modules/wasm32_js_cjnative/rt_wasm.cjo', 'runtime/lib/wasm32_js_cjnative/libcangjie-runtime.a'])
      assert.equal(read(prefix + file), call.env.CJW_THREADS);
  }
  put('sdk/third_party/llvm/bin/llvm-nm', '#!/bin/sh\necho "0 T _Zbad"\n');
  assert.match(build('runtime', '--cross', 'wasm32-js', '--out', 'bad').stderr, /C\+\+ mangled/);
});

function stdFixture(t) {
  const f = fixture(t, `
    // A dependency built by another member is not part of its shard.
    for (const name of member ? ['core', member.split('/').pop()] : ['core', 'io', 'unittest']) {
      const modules = 'modules/' + tuple + '/std/';
      emit(modules + 'std.' + name + '.cjo', member || 'workspace');
      emit(modules + 'libstd.' + name + '.bc');
      emit('lib/' + tuple + '/libcangjie-std-' + name + '.a');
      emit('runtime/lib/' + tuple + '/libcangjie-std-' + name + '.so');
      if (name === 'core') emit('lib/libstdFFI.so');
    }
  `);
  f.put('src/runtime/stdlib/cjpm.toml', `[workspace]
    members = [
      "libs/std/core", # shared dependency
      'libs/std/io',
      "libs/std/unittest",
    ]
    test-members = ["libs/std/unittest"]
  `);
  for (const file of ['lib/' + tuple + '/libcangjie-ast-support.a', 'schema/StdAstFormat.fbs',
    'include/flatbuffers/StdAstFormat_generated.h', 'third_party/flatbuffers/bin/flatc']) f.put('sdk/' + file);
  f.put('runtime/lib/' + tuple + '/input.a');
  f.put('runtime/runtime/lib/' + tuple + '/libcangjie-runtime.so');
  f.std = (out, ...args) => f.build('stdlib', '--out', out, '--stage', 'final-stdlib', '--runtime', 'runtime', ...args);
  return f;
}

test('bootstrap stdlib targets the stage compiler with disposable options', linux, t => {
  const { dir, build, calls, read } = stdFixture(t);
  ok(build('stdlib', '--stage', 'bootstrap-stdlib-rebuild', '--runtime', 'runtime', '--out', 'boot'));
  const [call] = calls();
  checkInvocation(dir, call);
  assert.ok(call.args.includes('--runtime-abi=legacy-c'));
  assert.equal(call.env.OPT_LEVEL, '1');
  assert.equal(call.env.CJCJ_STDLIB_LTO_BC, 'off');
  assert.equal(call.env.CJCJ_PCRE2_SOURCE, dir + '/src/pcre2');
  assert.equal(read('boot/modules/' + tuple + '/std/std.core.cjo'), 'workspace');
});

test('native stdlib shards partition workspace members, discard dependencies and rebuild missing packages', linux, t => {
  const { dir, std, read, calls } = stdFixture(t);
  const modules = 'modules/' + tuple + '/std/';
  const list = stdlibMembers(dir + '/src/runtime/stdlib');
  assert.deepEqual([...list.keys()], ['std.core', 'std.io', 'std.unittest']);
  for (const shard of ['0/2', '3/2', '1/4', 'bad'])
    assert.match(std('invalid', '--package-shard', shard).stderr, /invalid --package-shard/);
  for (const i of [1, 2]) {
    ok(std('shard' + i, '--package-shard', i + '/2', '--local-mode-api'));
    fs.cpSync(dir + '/shard' + i, dir + '/merged', { recursive: true });
  }
  const stages = calls();
  assert.deepEqual(stages.map(c => c.member), ['libs/std/unittest', 'libs/std/io', 'libs/std/core']);
  for (const call of stages) {
    checkInvocation(dir, call);
    assert.equal(call.args.includes('--runtime-abi=legacy-c'), false);
    assert.ok(call.args.some(arg => arg.includes('local_mode_api=on')));
  }
  assert.equal(fs.existsSync(dir + '/shard1/' + modules + 'std.core.cjo'), false);
  assert.notEqual(stages[0].target, stages[1].target);
  fs.truncateSync(dir + '/merged/' + modules + 'std.io.cjo');
  ok(std('final', '--package-shards', 'merged', '--local-mode-api'));
  assert.deepEqual(calls().slice(3).map(c => c.member), ['libs/std/io']);
  for (const name of ['core', 'io', 'unittest']) assert.equal(read('final/' + modules + 'std.' + name + '.cjo'), 'libs/std/' + name);
  ok(std('full', '--package-shard-out', 'export'));
  assert.equal(read('export/' + modules + 'std.core.cjo'), 'workspace');
  assert.equal(read('export/' + modules + 'libstd.io.bc'), 'stdlib');
  assert.equal(read('full/lib/' + tuple + '/input.a'), 'fixture');
});

test('tools workspace installs release binaries and data with SDK public names', linux, t => {
  const { dir, put, build, read, calls } = fixture(t, `
    for (const name of ['cjpm','cjfmt','hle','cjcov','cjtrace-recover','cjcompat','lsp','cjhead','cjlint','cjprof'])
      emit(target + '/release/bin/' + name, name);
    emit('tools/config/cangjie-repo.toml');
    emit('tools/share/java/cjprof.jar');
  `);
  put('src/tools/cjpm.toml', '[workspace]\n');
  put('src/tools/packages/hle/src/dtsparser/package.json', '{}');
  put('sdk/share/cjcj/cjo/codegen@cjcj/libcodegen@cjcj.a');
  put('sdk/' + CANGJIE_PASSES_ARCHIVE);
  for (const name of ['bin/git', 'bin/npm', 'sdk/third_party/llvm/bin/llvm-ar']) put(name, '#!/bin/sh\necho fixture\n');
  put('lombok.jar');
  put('cjbind');
  ok(build('extras', '--only', 'tools', '--cjbind', 'cjbind', '--lombok', 'lombok.jar'));
  const stages = calls();
  assert.equal(stages.length, 1);
  checkInvocation(dir, stages[0]);
  assert.equal(stages[0].member, undefined);
  assert.equal(read('sdk/tools/bin/LSPServer'), 'lsp');
  assert.equal(read('sdk/tools/bin/cjhead'), 'cjhead');
  assert.equal(read('sdk/tools/share/java/cjprof.jar'), 'tools');
});

test('a single std module is invoked once per shard without a workspace-only --member option', linux, t => {
  const { put, std, calls, dir, read } = stdFixture(t);
  put('src/runtime/stdlib/cjpm.toml', '[package]\nname = "std"\nsrc-dir = "libs/std"\n');
  for (const pkg of ['core', 'io', 'unittest', 'interop/arkts'])
    put('src/runtime/stdlib/libs/std/' + pkg + '/source.cj');
  ok(std('slice', '--package-shard', '2/2'));
  assert.deepEqual(calls().map(c => c.member), [undefined]);
  const modules = 'slice/modules/' + tuple + '/std/';
  assert.equal(read(modules + 'std.core.cjo'), 'workspace');
  assert.equal(read(modules + 'std.io.cjo'), 'workspace');
  assert.equal(fs.existsSync(dir + '/' + modules + 'std.unittest.cjo'), false);
});

test('Wasm stdlib installs both profiles from the private cross SDK', linux, t => {
  const { dir, put, build, calls, read } = fixture(t, `
    emit('modules/' + tuple + '/std/std.core.cjo', env.CJW_THREADS);
    emit('lib/' + tuple + '/libcangjie-std-core.a', env.CJW_THREADS);
  `);
  const wasm = 'wasm32_wasi_cjnative';
  put('src/runtime/stdlib/cjpm.toml');
  put('sdk/third_party/llvm/bin/llvm-ar', '#!/bin/sh\nexit 0\n');
  put('sysroot/include/wasi/api.h');
  for (const base of ['runtime/', 'runtime/install-ON/']) {
    put(base + 'runtime/lib/' + wasm + '/libcangjie-runtime.a');
    put(base + 'modules/' + wasm + '/rt_wasm.cjo');
  }
  const result = spawnSync(process.execPath, [repo + '/build/build-stdlib.mjs',
    '--sources', 'src', '--sdk', 'sdk', '--cjpm-sdk', 'seed', '--jobs', '3',
    '--runtime', 'runtime', '--cross', 'wasm32-wasi', '--out', 'cross',
  ], { cwd: dir, env: { ...process.env, LOG: dir + '/calls', CJCJ_WASI_SYSROOT: dir + '/sysroot' }, encoding: 'utf8' });
  ok(result);
  const stages = calls();
  assert.deepEqual(stages.map(c => c.env.CJW_THREADS), ['OFF', 'ON']);
  for (const call of stages) {
    checkInvocation(dir, call, dir + '/cross.work/sdk');
    assert.equal(call.env.TARGET, 'wasm32-wasi');
    const threaded = call.env.CJW_THREADS === 'ON';
    assert.equal(call.args.includes('--wasm-threads'), threaded);
    const base = threaded ? 'cross/install-ON/' : 'cross/';
    assert.equal(read(base + 'lib/' + wasm + '/libcangjie-std-core.a'), call.env.CJW_THREADS);
  }
  assert.match(read('cross/lib/' + wasm + '/wasm-toolchain.id'), /^cjw2-[0-9a-f]{32}\n$/);
});
