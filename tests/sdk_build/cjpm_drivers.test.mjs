import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { loadPins, repo } from '../../build/common.mjs';
import { nativeStdx } from '../../build/build-extras.mjs';
import { ABI_EXPORTS } from '../../build/build-runtime.mjs';
import { prepareCjpmBuild } from '../../build/lib/cjpm.mjs';
import { checkPins } from '../../build/ci.mjs';
import { ALL_PLATFORMS } from '../../build/ci/config.mjs';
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
  put('sdk/bin/cjc', '#!/bin/sh\n[ "$1" = --version ] && echo "Cangjie Compiler: 9.8.7 (cjnative)" && exit 0\nexit 97\n');
  put('sdk/tools/bin/cjpm', '#!/bin/sh\nexit 98\n');
  put('seed/tools/bin/cjpm', `#!${process.execPath}
const fs = require('node:fs'), path = require('node:path'), env = process.env;
const args = process.argv.slice(2);
if (args.includes('--help')) {
  console.log('wasm32-wasip2 and wasm32-wasip3');
  process.exit(0);
}
const arg = flag => args.includes(flag) ? args[args.indexOf(flag) + 1] : undefined;
const target = arg('--target-dir'), member = arg('--member'), tuple = env.CJCJ_TARGET_TUPLE;
const root = env.CJCJ_INSTALL_PREFIX;
const cwd = path.basename(process.cwd());
fs.appendFileSync(env.LOG, JSON.stringify({cwd, args, member, target, root, env}) + '\\n');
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
  assert.equal(args.includes('--opt-level'), false);
  assert.equal(env.CJPM_CJC, args[2]);
  assert.equal(env.CJPM_SDK_ROOT, sdk);
  assert.equal(env.CANGJIE_HOME, cwd === 'cjcj-runtime' ? dir + '/seed' : sdk);
  assert.equal(path.basename(env.CJPM_MANIFEST_DIR), cwd);
  assert.deepEqual([env.NUM_JOBS, env.PROFILE, env.DEBUG], ['3', 'release', 'false']);
  assert.equal(env.HOST, 'x86_64-unknown-linux-gnu');
  assert.ok(path.isAbsolute(target) && env.OUT_DIR.startsWith(target + path.sep));
}

test('cjcjLibs is pinned and fetched at its commit', linux, t => {
  const { dir, run, put, read } = fixture(t);
  assert.deepEqual(checkPins(loadPins(), ALL_PLATFORMS), []);
  assert.deepEqual(loadPins().repos.cjcjLibs, {
    url: 'https://github.com/cjcj-dev/cjcj-libs.git', sha: '0a8d31cfae0551cb95497a6cec3ba06964e06d20',
  });
  assert.equal(repoCheckoutDir(dir, 'cjcjLibs'), dir + '/cjcj-libs');
  const args = ['sources', '--out', 'src', '--repos', 'cjcjLibs'];
  put('bin/git', '#!/bin/sh\necho "$@" >> "$LOG"\n');
  ok(run('setup', args));
  const log = read('calls');
  assert.ok(log.includes(dir + '/src/cjcj-libs config remote.origin.url https://github.com/cjcj-dev/cjcj-libs.git'));
  assert.ok(log.includes('fetch --depth=1 origin 0a8d31cfae0551cb95497a6cec3ba06964e06d20'));
  const sha = 'a'.repeat(40);
  ok(run('setup', [...args, '--override', 'cjcjLibs=' + sha]));
  assert.ok(read('calls').includes('fetch --depth=1 origin ' + sha));
});

test('setup fetches the standalone std and stdx pins into sibling checkout roots', linux, t => {
  const { dir, run, put, read } = fixture(t);
  put('bin/git', '#!/bin/sh\necho "$@" >> "$LOG"\n');
  ok(run('setup', ['sources', '--out', 'src', '--repos', 'std,stdx']));
  const log = read('calls');
  assert.deepEqual(fs.readdirSync(dir + '/src').sort(), ['std', 'stdx']);
  for (const name of ['std', 'stdx']) {
    const root = dir + '/src/' + name;
    assert.ok(log.includes(`${root} config remote.origin.url https://github.com/cjcj-dev/cjcj-${name}.git`));
    assert.ok(log.includes(`${root} -c http.version=HTTP/1.1 fetch --depth=1 origin ${loadPins().repos[name].sha}`));
    assert.ok(log.includes(`${root} checkout --detach FETCH_HEAD`));
  }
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
    if (cwd === 'stdx') emit(path.join(env.STDX_TARGET_DIR, tuple, 'static/stdx/stdx.encoding.json.cjo'));
    else emit(target + '/release/bin/cjpm');
  `);
  put('src/stdx/cjpm.toml');
  put('src/stdx/package.json', '{"version": "1"}');
  put('src/tools/cjpm.toml');
  put('src/tools/packages/cjpm/config/cangjie-repo.toml', 'repo config');
  ok(build('extras', '--only', 'cjpm'));
  const stages = calls();
  assert.deepEqual(stages.map(c => c.cwd), ['stdx', 'tools']);
  for (const stage of stages) checkInvocation(dir, stage);
  const [stdx, tools] = stages;
  assert.equal(stdx.env.STDX_TARGET, stdx.env.HOST);
  assert.equal(stdx.env.STDX_TARGET_DIR, stdx.target);
  assert.match(stdx.env.CC, /clang$/);
  // On Linux OpenSSL comes from the system. A prefix would hide its multiarch headers.
  assert.equal(stdx.env.OPENSSL_ROOT_DIR, process.env.OPENSSL_ROOT_DIR);
  assert.deepEqual(JSON.parse(read('sdk/stdx/' + tuple + '/package.json')),
    { cjc_version: '9.8.7', version: '9.8.7.1', description: '' });
  assert.equal(stdx.env.TARGET, stdx.env.HOST);
  const stdxOverride = stdx.args[stdx.args.indexOf('--override-compile-option') + 1];
  assert.equal(stdxOverride, '--cfg local_mode_api=off');
  assert.equal(stdx.args.some(arg => arg.includes('local_mode_api=on')), false);
  assert.notEqual(stdx.target, tools.target);
  assert.equal(tools.member, 'packages/cjpm');
  assert.equal(tools.env.CANGJIE_STDX_PATH, dir + '/sdk/stdx/' + tuple + '/static/stdx');
  assert.equal(read('sdk/tools/bin/cjpm'), 'tools');
  assert.equal(read('sdk/tools/config/cangjie-repo.toml'), 'repo config');
});

test('native stdx passes local_mode_api=on for full SDK builds and off for --only cjpm', linux, t => {
  const { build, put, calls } = fixture(t, `
    if (cwd === 'stdx') {
      emit(path.join(env.STDX_TARGET_DIR, tuple, 'static/stdx/stdx.encoding.json.cjo'));
      emit(path.join(env.STDX_TARGET_DIR, tuple, 'dynamic/stdx/libstdx.encoding.json.so'));
    } else {
      emit(target + '/release/bin/cjpm');
    }
  `);
  put('src/stdx/cjpm.toml');
  put('src/stdx/package.json', '{"version": "1"}');
  put('src/tools/cjpm.toml');
  put('src/tools/packages/cjpm/config/cangjie-repo.toml', 'repo config');

  ok(build('extras', '--only', 'stdx'));
  ok(build('extras', '--only', 'cjpm'));

  const stdxCalls = calls().filter(c => c.cwd === 'stdx');
  assert.equal(stdxCalls.length, 2);
  const [fullStdx, cjpmStdx] = stdxCalls;
  assert.equal(fullStdx.args[fullStdx.args.indexOf('--override-compile-option') + 1], '--cfg local_mode_api=on');
  assert.equal(fullStdx.args.some(arg => arg.includes('local_mode_api=off')), false);
  assert.equal(cjpmStdx.args[cjpmStdx.args.indexOf('--override-compile-option') + 1], '--cfg local_mode_api=off');
  assert.equal(cjpmStdx.args.some(arg => arg.includes('local_mode_api=on')), false);
});

test('a native build failure never invokes the legacy producer', linux, t => {
  const { build, put, calls, dir } = fixture(t, 'process.exit(42);');
  put('src/stdx/cjpm.toml');
  put('src/stdx/package.json', '{"version": "1"}');
  put('src/stdx/build.py', 'open("ran", "w").close()');
  const result = build('extras', '--only', 'stdx');
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /exited 42/);
  assert.equal(calls().length, 1);
  assert.equal(fs.existsSync(dir + '/src/stdx/ran'), false);
});

for (const guest of ['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js'])
test(`${guest} stdx probes the pinned cjpm, stages and links the target tuple`, linux, t => {
  const { build, put, calls, dir, read } = fixture(t, `
    if (cwd === 'guest_probe') {
      emit(path.join(target, env.TARGET.replace(/^wasm32-wasi/, 'wasm32-unknown-wasi'), 'release/guest_probe/guest_probe.cjo'));
    } else for (const file of ${JSON.stringify(WASM_STDX_FILES)})
      if (file !== 'package.json') emit(path.join(env.STDX_TARGET_DIR, tuple, file));
  `);
  const guestTuple = guest.replace('-', '_') + '_cjnative';
  put(`sdk/stdx/${guestTuple}/static/stdx/obsolete.a`);
  put('sdk/bin/cjc', `#!${process.execPath}
    const fs = require('node:fs');
    const args = process.argv.slice(2);
    if (args[0] === '--version') console.log('9.8.7');
    else {
      const required = [
        '--target=${guest}',
        '-lstdx.encoding.json',
        '-lstdx.serialization.serialization',
        '-lstdx.syntax',
        '-lstdx.compress.zlib',
      ];
      if (!required.every(a => args.includes(a))) process.exit(7);
      const source = fs.readFileSync(args[1], 'utf8');
      if (!/^import std\\.ast\\.\\*$/m.test(source) || !/^import stdx\\.syntax\\.\\*$/m.test(source) ||
          !source.includes('parseText(') || /\\bstd\\.fs\\b/.test(source)) process.exit(8);
      fs.writeFileSync(args[args.indexOf('-o') + 1], 'linked');
    }
  `);
  put('src/stdx/cjpm.toml');
  put('src/stdx/package.json', '{"version": "1"}');
  put(`sdk/modules/${guestTuple}/std/std.core.cjo`);
  put('sdk/third_party/wasi-sysroot/include/wasi/api.h');
  put('sdk/third_party/wasi-sysroot/include/wasm32-wasip2/cjcj_network.h');
  for (const name of ['clang', 'clang++', 'llvm-ar', 'llvm-ranlib']) put('sdk/third_party/llvm/bin/' + name);
  ok(build('extras', '--only', 'stdx', '--target', guest, '--cjpm-sdk', 'seed'));
  const [probe, call] = calls();
  assert.equal(probe.cwd, 'guest_probe');
  assert.equal(probe.args[probe.args.indexOf('--target') + 1], guest);
  checkInvocation(dir, call);
  assert.equal(call.env.TARGET, guest);
  assert.equal(call.args[call.args.indexOf('--target') + 1], guest);
  assert.equal(call.args[call.args.indexOf('--override-compile-option') + 1], '--cfg local_mode_api=off');
  assert.equal(call.args.some(arg => arg.includes('local_mode_api=on')), false);
  const llvm = dir + '/sdk/third_party/llvm/bin/';
  assert.deepEqual([call.env.STDX_TARGET, call.env.STDX_CC, call.env.STDX_CXX, call.env.STDX_AR, call.env.STDX_SYSROOT],
    [guest, llvm + 'clang', llvm + 'clang++', llvm + 'llvm-ar', dir + '/sdk/third_party/wasi-sysroot']);
  for (const file of WASM_STDX_FILES) assert.ok(read(`sdk/stdx/${guestTuple}/` + file));
  assert.ok(!fs.existsSync(`${dir}/sdk/stdx/${guestTuple}/static/stdx/obsolete.a`));
});

test('component builds never forward --target to a Preview 1 seed', linux, t => {
  const { dir, put } = fixture(t);
  put('seed/tools/bin/cjpm', '#!/bin/sh\n[ "$2" = --help ] || exit 99\necho wasm32-wasi\n');
  for (const key of ['wasm32-wasip2', 'wasm32-wasip3']) {
    const options = { sdk: dir + '/sdk', 'host-sdk': dir + '/seed' };
    const prepare = () => prepareCjpmBuild({ options, cwd: dir, sdk: options.sdk, key, tuple,
      targetDir: dir + '/out', env: { CANGJIE_BUILD_JOBS: '1' } });
    assert.throws(prepare, /requires --cjpm-sdk/);
    options['cjpm-sdk'] = dir + '/seed';
    assert.throws(prepare, /does not advertise/);
  }
});

test('stage1 hooks compile and execute on seed; the runtime still uses stage1 cjc', linux, t => {
  const { dir, put } = fixture(t);
  const sdk = dir + '/sdk';
  put('sdk/third_party/llvm/bin/llvm-ar');
  for (const seed of [dir + '/seed', sdk]) {
    put(path.basename(seed) + '/bin/cjc', '#!/bin/sh\necho "$CANGJIE_HOME:$LD_LIBRARY_PATH"\n');
    put(path.basename(seed) + '/tools/bin/cjpm', '#!/bin/sh\ncjc > observed\n');
    const build = prepareCjpmBuild({ options: { sdk, 'host-sdk': seed }, cwd: dir, sdk, key: 'linux-x64', tuple,
      passTarget: false, targetDir: dir + '/out', env: { CANGJIE_BUILD_JOBS: '1', PATH: sdk + '/bin:/usr/bin',
        CANGJIE_HOME: sdk, CJCJ_CJPM_SDK: '/stale', LD_LIBRARY_PATH: '/stale', CJPM_CFG_WINDOWS: '1', DEP_STALE: '1', AR: '/usr/bin/ar' } });
    build.run();
    const { env } = build.command.opts;
    assert.equal(fs.readFileSync(dir + '/observed', 'utf8').trim(), `${seed}:${env.LD_LIBRARY_PATH}`);
    assert.equal(env.LD_LIBRARY_PATH.split(':')[0], seed + '/runtime/lib/' + tuple);
    assert.equal(env.PATH.split(':')[0], seed + '/bin');
    assert.equal(env.CJPM_CJC, sdk + '/bin/cjc');
    assert.equal(env.CJPM_SDK_ROOT, sdk);
    assert.equal(env.CJC, env.CJPM_CJC);
    assert.equal(env.AR, sdk + '/third_party/llvm/bin/llvm-ar');
    assert.equal(env.CJPM_AR, env.AR);
    assert.equal(env.DEP_STALE, undefined);
    assert.equal(env.CJPM_CFG_WINDOWS, undefined);
  }
  for (const workflow of ['prepare', 'ci', 'release']) {
    const yaml = fs.readFileSync(`${repo}/.github/workflows/${workflow}.yml`, 'utf8');
    assert.match(yaml, /--dir \.\.\/seed [^\n]*[\s\S]*build-runtime\.mjs [^\n]*--sdk \.\.\/stage1 --host-sdk \.\.\/seed /);
  }
});

test('cjpm runtime builds and verifies separate Wasm thread profiles', linux, t => {
  const { build, put, calls, dir, read } = fixture(t, `
    emit('lib/' + tuple + '/libcangjie-runtime.a', env.CJW_THREADS);
    emit('runtime/include/Cangjie.h', env.CJW_THREADS);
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
    // build.cj reads the profile from the environment. cjpm gets no target or profile options.
    for (const option of ['--freestanding', '--wasm-threads', '--target']) assert.equal(call.args.includes(option), false, option);
    assert.equal(call.env.CJCJ_TARGET_PLATFORM, 'wasm32-js');
    const threaded = call.env.CJW_THREADS === 'ON';
    const prefix = threaded ? 'out/install-ON/' : 'out/';
    for (const file of ['runtime/include/Cangjie.h', 'modules/wasm32_js_cjnative/rt_wasm.cjo', 'runtime/lib/wasm32_js_cjnative/libcangjie-runtime.a'])
      assert.equal(read(prefix + file), call.env.CJW_THREADS);
  }
  put('sdk/third_party/llvm/bin/llvm-nm', '#!/bin/sh\necho "0 T _Zbad"\n');
  assert.match(build('runtime', '--cross', 'wasm32-js', '--out', 'bad').stderr, /C\+\+ mangled/);
});

test('cjpm runtime cross builds pass the target tools and install the build script tuple', linux, t => {
  const { build, put, calls, dir, read } = fixture(t, `
    const installed = tuple.replace('linux_', '');
    for (const name of ['runtime.a', 'thread.a', 'aio.a']) emit('lib/' + installed + '/libcangjie-' + name);
    for (const name of ['cjstart.o', 'cjNativeStartAndEnd.o', 'cjpgo.o']) emit('lib/' + installed + '/' + name);
    emit('runtime/lib/' + installed + '/libcangjie-runtime.so');
    emit('runtime/include/Cangjie.h', 'public ABI');
    emit('runtime/include/private.h');
    emit('modules/' + installed + '/rt_obj.cjo');
  `);
  put('src/cjcj-runtime/cjpm.toml');
  put('src/cjcj-runtime/packages/rt_obj/object_header.cj');
  put('sdk/third_party/llvm/bin/llvm-nm', '#!/bin/sh\n' + ABI_EXPORTS.map(name => 'echo "0 T ' + name + '"\n').join(''));
  const reader = 'ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-readobj';
  put(reader, '#!/bin/sh\necho "Machine: EM_AARCH64 (0xB7)"\n');
  const run = () => spawnSync(process.execPath, [repo + '/build/build-runtime.mjs', '--sources', 'src', '--sdk', 'sdk',
    '--host-sdk', 'seed', '--jobs', '3', '--cross', 'android-aarch64', '--out', 'out'],
  { cwd: dir, env: { ...process.env, LOG: dir + '/calls', ANDROID_NDK_ROOT: dir + '/ndk', CJCJ_SYSROOT: '/stale',
    CC: '/stale/clang', CFLAGS: '-m32', CJCJ_TARGET_TRIPLE: 'x86_64-unknown-linux-gnu' }, encoding: 'utf8' });
  ok(run());
  const [call] = calls();
  checkInvocation(dir, call);
  assert.equal(call.args.includes('--target'), false);
  assert.equal(call.env.CJCJ_TARGET_PLATFORM, 'android-aarch64');
  assert.equal(call.env.CJCJ_TARGET_TRIPLE, 'aarch64-linux-android23');
  for (const key of ['CJCJ_SYSROOT', 'CC', 'CFLAGS']) assert.equal(call.env[key], undefined);
  assert.equal(call.env.CJCJ_CLANG, dir + '/out.work/target-clang');
  assert.ok(read('out/runtime/lib/' + call.env.CJCJ_TARGET_TUPLE + '/libcangjie-runtime.so'));
  assert.equal(read('out/runtime/include/Cangjie.h'), 'public ABI');
  assert.deepEqual(fs.readdirSync(dir + '/out/runtime/include'), ['Cangjie.h']);
  put(reader, '#!/bin/sh\necho "Machine: EM_X86_64"\n');
  assert.match(run().stderr, /expected EM_AARCH64/);
  fs.unlinkSync(path.join(dir, reader));
  put(reader.replace('readobj', 'readelf'), '#!/bin/sh\necho "Machine: AArch64"\n');
  ok(run());
});

function stdFixture(t) {
  const f = fixture(t, `
    for (const file of ['cjpm.toml', 'build.cj', 'libs/std/core/core.cj']) fs.accessSync(file);
    emit('modules/' + tuple + '/std/std.core.cjo');
    emit('modules/' + tuple + '/std/std.ast.cjo');
    emit('lib/' + tuple + '/libcangjie-std-core.a');
    emit('runtime/lib/' + tuple + '/libcangjie-std-core.so');
  `);
  f.put('src/std/cjpm.toml', '[package]\nname = "std"\nsrc-dir = "libs/std"\n');
  f.put('src/std/build.cj');
  f.put('src/std/libs/std/core/core.cj', 'package std.core');
  f.put('src/std/build.py', 'import sys\nopen("ran", "a").write(" ".join(sys.argv[1:]) + "\\n")\nsys.exit(7)\n');
  f.put('src/pcre2/deps/sljit/sljit_src/sljitLir.c');
  f.put('runtime/lib/' + tuple + '/input.a');
  f.put('runtime/runtime/lib/' + tuple + '/libcangjie-runtime.so');
  for (const mod of ['rt_obj', 'rt_api', 'rt_net']) {
    f.put(`runtime/modules/${tuple}/${mod}.cjo`, 'other');
    f.put(`sdk/modules/${tuple}/${mod}.cjo`, 'sdk');
  }
  for (const lib of ['runtime', 'aio', 'thread']) f.put(`sdk/lib/${tuple}/libcangjie-${lib}.a`);
  f.put(`sdk/runtime/lib/${tuple}/libcangjie-runtime.so`, 'sdk');
  f.std = (out, ...args) => f.build('stdlib', '--out', out, '--runtime', 'runtime', ...args);
  return f;
}

test('a stdlib cjpm manifest alone leaves every host stage and shard on build.py', linux, t => {
  const { dir, std, read } = stdFixture(t);
  for (const [out, ...args] of [
    ['boot', '--stage', 'bootstrap-stdlib'],
    ['rebuild', '--stage', 'bootstrap-stdlib-rebuild'],
    ['final', '--stage', 'final-stdlib'],
    ['shard', '--stage', 'final-stdlib', '--package-shard', '1/2'],
  ]) {
    const ran = dir + '/src/std/ran';
    fs.rmSync(ran, { force: true });
    assert.notEqual(std(out, ...args).status, 0);
    assert.match(read('src/std/ran'), /^clean/, out);
    assert.ok(fs.existsSync(dir + '/src/std/third_party/pcre2/pcre2/deps'));
    assert.equal(fs.existsSync(dir + '/calls'), false, out);
  }
});

test('stdlib requires a standalone std checkout before staging CMake dependencies', linux, t => {
  const { dir, std } = stdFixture(t);
  fs.renameSync(dir + '/src/std', dir + '/src/other');
  for (const args of [[], ['--package-shard', '1/2']]) {
    assert.match(std('out', '--stage', 'final-stdlib', ...args).stderr, /missing cjcj-std checkout at .*\/src\/std/);
    assert.deepEqual(fs.readdirSync(dir + '/src').sort(), ['other', 'pcre2']);
  }
});

test('--stdlib-cjpm builds the linux-x64 std with the patched cjpm and reports what it lacks', linux, t => {
  const { dir, std, calls, read } = stdFixture(t);
  const result = std('out', '--stage', 'final-stdlib', '--stdlib-cjpm', '--cjpm-sdk', 'seed', '--local-mode-api');
  ok(result);
  assert.match(result.stderr, /did not build lib\/libstdFFI\.so, .*libstd\.core\.bc/);
  const [call] = calls();
  checkInvocation(dir, call);
  for (const option of ['--override-compile-option', '--runtime-abi', '--member', '--target'])
    assert.equal(call.args.includes(option), false, option);
  assert.deepEqual([
    'CANGJIE_STDLIB_OUTPUT', 'CANGJIE_STDLIB_TARGET_DIR', 'CANGJIE_PCRE2_SOURCE_DIR',
    'CANGJIE_PCRE2_JIT', 'CANGJIE_LOCAL_MODE_API', 'CANGJIE_ARKTS_INTEROP',
  ].map(key => call.env[key]), [call.root, call.target, dir + '/src/pcre2', 'on', 'on', 'off']);
  assert.equal(call.cwd, 'std');
  assert.equal(read('out/modules/' + tuple + '/std/std.core.cjo'), 'std');
  assert.equal(read(`sdk/modules/${tuple}/rt_api.cjo`), 'sdk');
  assert.equal(read(`out/modules/${tuple}/rt_api.cjo`), 'sdk');
  assert.equal(read(`out/runtime/lib/${tuple}/libcangjie-runtime.so`), 'sdk');
  assert.equal(fs.existsSync(dir + '/src/std/ran'), false);
});

test('--stdlib-cjpm rejects targets, stages and shards that still need build.py', linux, t => {
  const { dir, std } = stdFixture(t);
  const final = ['--stage', 'final-stdlib'];
  const cjpm = ['--cjpm-sdk', 'seed'];
  for (const [args, message] of [
    [[...final], /--cjpm-sdk must name/],
    [['--stage', 'bootstrap-stdlib', ...cjpm], /only --stage final-stdlib/],
    [[...final, ...cjpm, '--package-shard', '1/2'], /package shards need build\.py/],
    [['--cross', 'wasm32-wasi', ...cjpm], /--cross wasm32-wasi needs build\.py/],
  ]) assert.match(std('bad', '--stdlib-cjpm', ...args).stderr, message);
  fs.rmSync(dir + '/src/std/cjpm.toml');
  assert.match(std('bad', '--stdlib-cjpm', ...final, ...cjpm).stderr, /no cjpm\.toml/);
  assert.equal(fs.existsSync(dir + '/calls'), false);
});

test('tools workspace installs release binaries and data with SDK public names', linux, t => {
  const { dir, put, build, read, calls } = fixture(t, `
    for (const name of ['cjpm','cjfmt','hle','cjcov','cjtrace_recover','cjcompat','cangjie_lsp','cjhead','cjlint','cjprof'])
      emit(target + '/release/bin/' + name, name);
  `);
  put('src/tools/cjpm.toml', '[workspace]\n');
  for (const file of ['cjpm/config/cangjie-repo.toml', 'cjfmt/config/cangjie-format.toml', 'cjlint/config/rules.json',
    ...['LICENSE', 'COPYRIGHT', 'COPYRIGHT_EN', 'user_guide.md'].map(name => 'cjhead/doc/' + name),
    'cjtrace-recover/doc/LICENSE', 'cjtrace-recover/doc/COPYRIGHT']) put('src/tools/packages/' + file, file);
  // Only cjprof still goes through build.mjs, for its Java bridge.
  put('src/tools/build.mjs', `import fs from 'node:fs';
    import path from 'node:path';
    const args = process.argv.slice(2), prefix = args[args.indexOf('--prefix') + 1];
    if (args[args.indexOf('--tool') + 1] !== 'cjprof') process.exit(1);
    if (args[0] === 'install') for (const file of ['bin/cjprof', 'share/java/cjprof.jar']) {
      fs.mkdirSync(path.dirname(prefix + '/' + file), { recursive: true });
      fs.writeFileSync(prefix + '/' + file, 'build.mjs');
    }
  `);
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
  assert.equal(stages[0].env.CANGJIE_FRONTEND_PATH, dir + '/sdk/share/cjcj/cjo');
  assert.equal(stages[0].env.CANGJIE_FRONTEND_SHIM_PATH, dir + '/sdk/share/cjcj/runtime_shim');
  assert.equal(read('sdk/tools/bin/LSPServer'), 'cangjie_lsp');
  assert.equal(read('sdk/tools/bin/cjtrace-recover'), 'cjtrace_recover');
  assert.equal(read('sdk/tools/bin/cjprof'), 'build.mjs');
  for (const file of ['config/cangjie-repo.toml', 'config/cangjie-format.toml', 'config/rules.json',
    'share/cjhead/user_guide.md', 'share/cjtrace-recover/LICENSE', 'share/java/cjprof.jar',
    'dtsparser/package.json', 'dtsparser/node_modules/.bin/cjbind']) assert.ok(read('sdk/tools/' + file), file);
});

