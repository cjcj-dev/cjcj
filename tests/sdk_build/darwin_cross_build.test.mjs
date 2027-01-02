import { runtimeFixture } from './fixtures/pure-runtime.mjs';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { buildSupport, shimTargetArgs, shimTool, supportArchive } from '../../build/compiler/support.mjs';
import {
  darwinCrossConfig, darwinLinkerFlags, darwinPackagingExec, darwinToolchain, iosCrossConfig, iosSdkRoot, verifyIosRuntime,
} from '../../build/lib/darwin-cross.mjs';
import { crossHostOnLinux, sdkPlatform } from '../../build/lib/platforms.mjs';
import {
  darwinCrossDepsForMode, darwinNodeSha256, darwinOpensslPlan, linuxDepsForMode, needsDarwinCrossTools,
} from '../../build/setup.mjs';

const linux = { skip: process.platform !== 'linux' };
const linuxX64 = { skip: process.platform !== 'linux' || process.arch !== 'x64' };
const targets = [
  { key: 'darwin-arm64', arch: 'arm64', python: 'darwin-aarch64', triple: 'aarch64-apple-darwin' },
  { key: 'darwin-x64', arch: 'x86_64', python: 'darwin-x86_64', triple: 'x86_64-apple-darwin' },
];

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-darwin-cross-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function put(file, content = 'fixture', mode) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content, { mode });
}

// Runs a build script on a simulated Linux x64 host with every subprocess recorded.
function onLinux(dir, script, args, { respond = '', arch = 'arm64', env = {}, signed = true } = {}) {
  const log = dir + '/calls';
  put(log, '');
  put(dir + '/MacOSX.sdk/SDKSettings.json', '{}');
  put(dir + '/compiler-rt/libclang_rt.osx.a');
  put(dir + '/host.mjs', `
import fs from 'node:fs';
import cp from 'node:child_process';
const exists = fs.existsSync;
Object.defineProperty(process, 'arch', { value: 'x64' });
Object.defineProperty(process, 'platform', { value: 'linux' });
fs.existsSync = (file) => /^\\/usr\\/bin\\/.*-19$/.test(file) || exists(file);
globalThis.fetch = async () => new Response('archive');
const put = (file, text) => {
  fs.mkdirSync(file.slice(0, file.lastIndexOf('/')), { recursive: true });
  fs.writeFileSync(file, text);
};
cp.spawnSync = (cmd, args, opts) => {
  const env = opts?.env ?? process.env;
  fs.appendFileSync(${JSON.stringify(log)}, JSON.stringify({ cmd, args, cwd: opts?.cwd, env }) + '\\n');
  if (cmd === 'git' && args.includes('rev-parse')) return { status: 0, stdout: '12345' };
  ${respond}
  if (cmd === '/usr/bin/llvm-lipo-19') {
    if (args.some((a) => a.endsWith('.a'))) return { status: 139, stderr: 'llvm-lipo cannot inspect .a archive' };
    return { status: 0, stdout: '${arch}' };
  }
  if (cmd === '/usr/bin/llvm-otool-19')
    return { status: 0, stdout: ${signed} ? ' cmd LC_CODE_SIGNATURE' : '' };
  return { status: 0, stdout: '' };
};
`);
  const child = spawnSync(process.execPath,
    ['--import', dir + '/host.mjs', path.join(repo, script), ...args], {
      cwd: repo, encoding: 'utf8',
      env: {
        ...process.env, cjHeapSize: '', CJCJ_HEAP_SIZE: '', GITHUB_ENV: '', LDFLAGS: '',
        MACOS_SDK_ROOT: dir + '/MacOSX.sdk', MACOS_SDK_VERSION: '15.5', ...env,
      },
    });
  const calls = fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse);
  return { child, calls };
}

const option = (args, name, count = 1) => args.slice(args.indexOf(name) + 1, args.indexOf(name) + 1 + count);
const signedFiles = (calls) => calls.filter((c) => c.cmd === 'rcodesign').map((c) => c.args[1]);

function sdkInputs(dir, tuple) {
  const input = (name) => dir + '/' + name;
  const [parent, native, rt, src, out] = ['stage2', 'native', 'runtime', 'src', 'out'].map(input);
  for (const rel of ['bin/cjc', 'LICENSE', 'Open_Source_Software_Notice.docx',
    'third_party/llvm/bin/llvm-ar']) put(parent + '/' + rel, 'linux');
  put(native + '/lib/' + tuple + '/builtins');
  put(rt + '/lib/' + tuple + '/thread');
  put(rt + '/runtime/lib/' + tuple + '/runtime');
  return { parent, native, rt, src, out };
}

test('Linux x64 is a cross host for Windows and both Darwin platforms', linuxX64, () => {
  const cross = (key) => crossHostOnLinux(sdkPlatform(key));
  assert.deepEqual(['windows-x64', 'darwin-arm64', 'darwin-x64', 'linux-x64', 'linux-aarch64'].filter(cross),
    ['windows-x64', 'darwin-arm64', 'darwin-x64']);
});

test('the shim selects a Darwin target only from complete cross settings', linux, () => {
  const env = { CJCJ_TARGET_OS: 'darwin', CJCJ_TARGET_ARCH: 'arm64', CJCJ_TARGET_SYSROOT: '/sdk' };
  assert.deepEqual(shimTargetArgs(env, 'linux'), ['--target=arm64-apple-macos12.0', '-isysroot', '/sdk']);
  assert.deepEqual(shimTargetArgs({ ...env, CJCJ_TARGET_ARCH: 'x86_64' }, 'linux')[0], '--target=x86_64-apple-macos12.0');
  assert.deepEqual(shimTargetArgs({ ...env, CJCJ_TARGET_ARCH: 'x86_64' }, 'darwin'), ['-arch', 'x86_64']);
  assert.deepEqual(shimTargetArgs(env, 'darwin'), []);
  assert.deepEqual(shimTargetArgs({ CJCJ_TARGET_OS: 'win32' }, 'linux'), []);
  assert.throws(() => shimTargetArgs({ ...env, CJCJ_TARGET_SYSROOT: '' }, 'linux'), /CJCJ_TARGET_SYSROOT/);
  assert.throws(() => shimTargetArgs({ ...env, CJCJ_TARGET_ARCH: 'x64' }, 'linux'), /CJCJ_TARGET_ARCH/);
  // GNU ar and nm on PATH must never be used for Mach-O.
  assert.throws(() => shimTool('ar', env, 'clang', false), /AR must name llvm-ar/);
  assert.equal(shimTool('nm', { ...env, NM: '/llvm-nm' }, 'clang', false), '/llvm-nm');
});

test('a real clang and llvm-ar produce a Mach-O support archive', {
  skip: !['clang', 'llvm-ar', 'llvm-nm', 'llvm-lipo'].every((tool) => fs.existsSync(`/usr/bin/${tool}-19`)),
}, (t) => {
  for (const { arch } of targets) {
    const dir = fixture(t);
    put(dir + '/runtime_shim/cjselfhost_support.c', 'int CJSelfhostProbe(void) { return 42; }\n');
    fs.mkdirSync(dir + '/sdk');
    const env = {
      PATH: process.env.PATH, CJCJ_TARGET_OS: 'darwin', CJCJ_TARGET_ARCH: arch, CJCJ_TARGET_SYSROOT: dir + '/sdk',
      AR: '/usr/bin/llvm-ar-19', NM: '/usr/bin/llvm-nm-19',
    };
    buildSupport(dir, env, { cc: '/usr/bin/clang-19', archArgs: shimTargetArgs(env) });
    const read = (tool, ...args) => spawnSync(`/usr/bin/${tool}-19`, args, { cwd: dir, encoding: 'utf8' }).stdout;
    assert.equal(read('llvm-lipo', '-archs', 'runtime_shim/cjselfhost_support.o').trim(), arch);
    assert.match(read('llvm-nm', supportArchive), /T _CJSelfhostProbe/);
    // Only a Linux target takes cjc_runtime_config.o as an archive member.
    assert.equal(read('llvm-ar', 't', supportArchive).trim(), 'cjselfhost_support.o');
  }
});

for (const { key, arch, python, triple } of targets) {
  const { tuple } = sdkPlatform(key);
  const arm = arch === 'arm64';

  test('Linux builds and signs the final stdlib for ' + key, linux, (t) => {
    const dir = fixture(t);
    const { parent, native, rt, src, out } = sdkInputs(dir, tuple);
    put(src + '/pcre2/p');
    put(src + '/std/build.py');
    const dylibs = ['lib/libstdFFI.dylib', ...['core', 'unittest.testmacro', 'unittest.mock.mockmacro', 'deriving']
      .map((n) => `runtime/lib/${tuple}/libcangjie-std-${n}.dylib`)];
    const files = [...dylibs, `lib/${tuple}/libcangjie-std-core.a`, ...['core', 'ast', 'unittest.testmacro',
      'unittest.mock.mockmacro', 'deriving'].map((n) => `modules/${tuple}/std/std.${n}.cjo`)];
    const { child, calls } = onLinux(dir, 'build/build-stdlib.mjs', ['--platform', key, '--stage', 'final-stdlib',
      '--sdk', parent, '--out', out, '--runtime', rt, '--native', native,
      '--sources', src], { arch, respond: `
  if (args.includes('install')) for (const rel of ${JSON.stringify(files)}) put(args.at(-1) + '/' + rel, 'std');` });
    assert.equal(child.status, 0, child.stderr);
    const { args, env } = calls.find((c) => c.args.includes('build.py') && c.args.includes('build'));
    assert.deepEqual(args.slice(args.indexOf('--target'), args.indexOf('--target') + 6), ['--target', python,
      '--target-toolchain', '/usr/lib/llvm-19/bin', '--target-sysroot', dir + '/MacOSX.sdk']);
    assert.ok(!args.some((arg) => /homebrew|\/usr\/local\/opt/.test(arg)));
    assert.ok(args.some((arg) => arg.endsWith('/build/build-libs-' + triple + '/lib')));
    assert.equal(env.SDKROOT, dir + '/MacOSX.sdk');
    assert.equal(env.LDFLAGS, `-fuse-ld=lld ${dir}/compiler-rt/libclang_rt.osx.a`);
    assert.equal(env.PATH.split(':')[0], out + '.work/darwin-tools-bin');
    assert.ok(env.LD_LIBRARY_PATH.includes('linux_x86_64_cjnative'), 'the compiler runs on Linux');
    // The recipe strips after the link, so every arm64 image is signed again.
    const signed = signedFiles(calls).map((f) => f.replace(/^.*\/install-[^/]*\//, ''));
    assert.deepEqual(signed.sort(), arm ? [...dylibs].sort() : []);
    for (const rel of files) assert.ok(fs.existsSync(out + '/' + rel), rel);
  });

  test('Linux links stage 3 in one phase for ' + key, linux, (t) => {
    for (const signed of arm ? [true, false] : [true]) {
      const dir = fixture(t);
      const { parent, native, out } = sdkInputs(dir, tuple);
      const [std, source, host] = [dir + '/std', dir + '/source', dir + '/linux-host'];
      const release = `${out}.target/${triple}/release`;
      const manifest = fs.readFileSync(repo + '/packages/cjc/cjpm.toml', 'utf8');
      put(source + '/packages/cjc/cjpm.toml', manifest);
      put(source + '/cjpm.toml', 'compile-option = "-O2"\n');
      put(source + '/packages/chir/src/Enums.cj', fs.readFileSync(repo + '/packages/chir/src/Enums.cj'));
      put(source + '/schema/StdxChirFormat.fbs');
      put(source + '/schema/chir-attributes.txt');
      put(host + '/tools/bin/cjpm', '#!/bin/sh\necho "--opt-level --override-compile-option --override-link-option"\n', 0o755);
      put(native + '/third_party/llvm/lib/libLLVM.dylib');
      put(native + '/third_party/llvm/lib/libcjcj-llvm-passes.a');
      for (const rel of ['lib/' + tuple, 'runtime/lib/' + tuple, 'modules/' + tuple])
        put(`${std}/${rel}/current`);
      const { child, calls } = onLinux(dir, 'build/build-compiler.mjs', ['--platform', key, '--stage', 'stage3',
        '--sdk', parent, '--native', native, '--std', std, '--source', source, '--out', out, '--host-sdk', host],
      { arch, signed, respond: `
  if (args[0]?.endsWith('build_shim.mjs')) {
    for (const name of ['cjselfhost_llvmshim', 'cjc_llvm_backend', 'cjc_runtime_config', 'cjc_heap_defaults', 'cjc_mimalloc'])
      put(opts.cwd + '/runtime_shim/' + name + '.o', 'macho');
    put(opts.cwd + '/runtime_shim/libcjselfhost_support.a', 'macho-archive');
  }
  if (cmd.endsWith('/cjpm') && args[0] === 'build') {
    fs.copyFileSync(opts.cwd + '/packages/cjc/cjpm.toml', ${JSON.stringify(dir + '/during')});
    put(${JSON.stringify(release)} + '/bin/cjc', 'macho');
    put(${JSON.stringify(release)} + '/driver.cjo', 'macho');
  }` });
      assert.equal(child.status, signed ? 0 : 1, child.stderr);
      if (!signed) {
        assert.match(child.stderr, /missing arm64 signature: .*\/bin\/cjc/);
        continue;
      }
      assert.equal(fs.readFileSync(source + '/packages/cjc/cjpm.toml', 'utf8'), manifest);
      assert.equal(fs.readFileSync(dir + '/during', 'utf8'), manifest);
      const build = calls.find((c) => c.cmd === host + '/tools/bin/cjpm' && c.args[0] === 'build');
      const flags = option(build.args, '--override-link-option')[0].split(/\s+/);
      assert.ok(flags.includes(native + '/third_party/llvm/lib/libLLVM.dylib'));
      assert.ok(flags.includes('@executable_path/../runtime/lib/' + tuple));
      const shim = calls.find((c) => c.args[0]?.endsWith('build_shim.mjs')).env;
      assert.deepEqual([shim.CJCJ_TARGET_OS, shim.CJCJ_TARGET_ARCH, shim.CJCJ_TARGET_SYSROOT, shim.CC, shim.AR, shim.NM],
        ['darwin', arch, dir + '/MacOSX.sdk', '/usr/bin/clang-19', '/usr/bin/llvm-ar-19', '/usr/bin/llvm-nm-19']);
      // CANGJIE_HOME is the Linux SDK, whose passes archive is ELF.
      assert.equal(shim.CJCJ_LLVM_PASSES_LIB, native + '/third_party/llvm/lib/libcjcj-llvm-passes.a');
      assert.deepEqual(option(build.args, '--target'), [triple]);
      assert.equal(build.env.SDKROOT, dir + '/MacOSX.sdk');
      assert.equal(fs.readFileSync(out + '/bin/cjc', 'utf8'), 'macho');
      assert.equal(fs.readFileSync(out + '/share/cjcj/runtime_shim/libcjselfhost_support.a', 'utf8'), 'macho-archive');
      assert.equal(calls.some((c) => c.cmd.endsWith('/flatc')), false);
      assert.equal(fs.existsSync(out + '/include/flatbuffers/StdxChirFormat_generated.h'), false);
      for (const rel of ['bin/cjc', ...['cjselfhost_llvmshim', 'cjc_llvm_backend', 'cjc_runtime_config', 'cjc_heap_defaults', 'cjc_mimalloc'].map((n) => 'share/cjcj/runtime_shim/' + n + '.o')])
        assert.ok(calls.some((c) => c.cmd.endsWith('llvm-lipo-19') && c.args[1] === out + '/' + rel), rel);
      assert.equal(calls.some((c) => c.cmd.endsWith('llvm-lipo-19') && c.args.some((a) => a.endsWith('.a'))), false, 'llvm-lipo must never inspect .a archives');
      // ld64.lld already signed cjc and nothing changed it afterwards.
      assert.deepEqual(signedFiles(calls), []);
      assert.ok(!calls.some((c) => ['lipo', 'otool', 'codesign', 'xcrun', 'install_name_tool'].includes(c.cmd)));
    }
  });

  test('Linux builds stdx and all six tools for ' + key, linux, (t) => {
    const dir = fixture(t);
    const { parent, src, out, native } = sdkInputs(dir, tuple);
    const ssl = dir + '/openssl/lib';
    const tools = ['cjpm', 'cjfmt', 'hle', 'cjcov', 'cjtrace-recover', 'cjcompat'];
    put(ssl + '/libcrypto.3.dylib');
    for (const rel of ['lib', 'modules', 'runtime/lib']) put(`${out}/${rel}/${tuple}/marker`, 'macho');
    put(out + '/share/cjcj/cjo/codegen@cjcj/libcodegen@cjcj.a');
    put(out + '/third_party/llvm/lib/libcjcj-llvm-passes.a', 'macho');
    put(src + '/tools/packages/hle/src/dtsparser/package.json', '{}');
    put(dir + '/cjbind');
    put(dir + '/node', 'official node');
    const args = ['--platform', key, '--only', 'stdx,tools', '--sdk', out, '--host-sdk', parent, '--sources', src,
      '--cjbind', dir + '/cjbind', '--target-node', dir + '/node', '--jobs', '1'];
    const respond = `
  if (args.includes('build.py') && args.includes('install'))
    for (const name of ['libstdx.syntax', 'libstdx.chir', 'libstdx.plugin.manager', 'lib-macro_stdx.chir.to_string_macro', 'lib-macro_stdx.plugin'])
      put(args.at(-1) + '/${tuple}/dynamic/stdx/' + name + '.dylib', 'macho');
  if (args.includes('build.py') && args.includes('install') && ${JSON.stringify(arm)})
    put(args.at(-1) + '/${tuple}/static/stdx/lib-macro_stdx.plugin.dylib', 'macho');
  if (args[1] === 'install' && args.includes('--tool'))
    put(args[args.indexOf('--prefix') + 1] + '/bin/' + args[args.indexOf('--tool') + 1], 'macho');
  if (args[0]?.endsWith('build.mjs') && args[1] === 'build' && env.CMAKE_TOOLCHAIN_FILE)
    fs.copyFileSync(env.CMAKE_TOOLCHAIN_FILE, ${JSON.stringify(dir + '/toolchain')});`;
    fs.cpSync(out, dir + '/core', { recursive: true });
    const missing = onLinux(dir, 'build/build-extras.mjs', args, { arch, respond, env: { CJCJ_NATIVE_OPENSSL_LIB: '' } });
    assert.equal(missing.child.status, 1);
    assert.match(missing.child.stderr, /darwin-openssl first/);
    const { child, calls } = onLinux(dir, 'build/build-extras.mjs', args, { arch, respond, env: { CJCJ_NATIVE_OPENSSL_LIB: ssl } });
    assert.equal(child.status, 0, child.stderr);
    const stdx = calls.find((c) => c.args.includes('build.py') && c.args.includes('build'));
    assert.deepEqual(option(stdx.args, '--target'), [python]);
    assert.deepEqual(option(stdx.args, '--target-toolchain'), ['/usr/lib/llvm-19/bin']);
    assert.ok(stdx.args.includes('--target-lib=' + ssl));
    assert.equal(stdx.env.CMAKE_TOOLCHAIN_FILE, undefined);
    assert.equal(stdx.env.LDFLAGS, `-fuse-ld=lld ${dir}/compiler-rt/libclang_rt.osx.a`);
    assert.doesNotMatch(`${stdx.env.CFLAGS} ${stdx.env.CXXFLAGS}`, /libclang_rt/);
    assert.equal(calls.some((c) => c.cmd === 'git' && ['init', 'apply'].includes(c.args[0])), false);
    const builds = calls.filter((c) => c.args[0]?.endsWith('/tools/build.mjs') && c.args[1] === 'build');
    assert.deepEqual(builds.map((c) => option(c.args, '--tool')[0]), tools);
    for (const { env } of builds) {
      assert.equal(env.CJCJ_DARWIN_TOOL_TARGET, triple);
      assert.equal(env.SDKROOT, dir + '/MacOSX.sdk');
      assert.notEqual(env.CANGJIE_HOME, out, 'the Darwin SDK has no compiler that runs on Linux');
      assert.ok(!env.PATH.split(':').includes(out + '/bin'));
    }
    // cjcompat force-loads the frontend archive, so the backend's Mach-O passes must be inside it.
    const ar = calls.filter((c) => c.cmd === builds[0].env.CANGJIE_HOME + '/third_party/llvm/bin/llvm-ar');
    assert.deepEqual(ar.map((c) => [c.args[0], c.args[2]]), [
      ['rs', out + '/share/cjcj/runtime_shim/cjc_llvm_backend.o'],
      ['qLs', out + '/third_party/llvm/lib/libcjcj-llvm-passes.a'],
    ]);
    assert.match(ar[0].args[1], /\/frontend-cjo\/codegen@cjcj\/libcodegen@cjcj\.a$/);
    assert.equal(ar[1].args[1], ar[0].args[1]);
    assert.ok(calls.indexOf(ar[1]) < calls.indexOf(builds[0]));
    const toolchain = fs.readFileSync(dir + '/toolchain', 'utf8');
    assert.ok(toolchain.includes(`set(CMAKE_OSX_ARCHITECTURES ${arch} `) && toolchain.includes(`set(CANGJIE_TRIPLE ${triple})`));
    const signed = signedFiles(calls);
    assert.deepEqual(signed.filter((f) => f.startsWith(out + '/tools/bin/')),
      arm ? tools.map((name) => out + '/tools/bin/' + name) : []);
    const libraries = signed.filter((f) => f.endsWith('.dylib'));
    assert.equal(libraries.filter((f) => f.includes('/dynamic/stdx/')).length, arm ? 5 : 0);
    assert.equal(libraries.filter((f) => f.endsWith('/static/stdx/lib-macro_stdx.plugin.dylib')).length, arm ? 1 : 0);
    const checked = calls.filter((c) => c.cmd === '/usr/bin/llvm-lipo-19').map((c) => c.args[1]);
    for (const name of [...tools, 'node']) assert.ok(checked.includes(out + '/tools/bin/' + name), name);
    assert.equal(fs.readFileSync(out + '/tools/bin/node', 'utf8'), 'official node');
    assert.equal(JSON.parse(fs.readFileSync(out + '.extras/hle-dependencies.json')).platform, sdkPlatform(key).platform);

    // Release builds stdx/ and tools/ in two jobs: together they must leave exactly the files of the build above.
    const files = (root) => fs.readdirSync(root, { recursive: true }).filter((name) => fs.statSync(root + '/' + name).isFile());
    const under = (root, top) => files(root).filter((name) => name.startsWith(top + '/')).sort();
    const cut = args.indexOf('--cjbind');
    const halves = {
      stdx: ['--only', 'stdx', ...args.slice(args.indexOf('--sdk'), cut)],
      tools: ['--only', 'stdx,tools', '--stdx-subset', 'minimal', ...args.slice(args.indexOf('--sdk'))],
    };
    // The stdx job does not fetch the tools sources.
    fs.cpSync(src, dir + '/stdx-src', { recursive: true, filter: (file) => file !== src + '/tools' });
    for (const [half, rest] of Object.entries(halves)) {
      const sdk = `${dir}/half-${half}`;
      const inputs = { [out]: sdk, ...(half === 'stdx' ? { [src]: dir + '/stdx-src' } : {}) };
      fs.cpSync(dir + '/core', sdk, { recursive: true });
      const split = onLinux(dir, 'build/build-extras.mjs', ['--platform', key, ...rest].map((arg) => inputs[arg] ?? arg),
        { arch, respond, env: { CJCJ_NATIVE_OPENSSL_LIB: ssl } });
      assert.equal(split.child.status, 0, split.child.stderr);
      assert.ok(under(out, half).length > 0);
      assert.deepEqual(under(sdk, half), under(out, half), half);
      const signedUnder = (list, root) => list.filter((f) => f.startsWith(`${root}/${half}/`)).map((f) => f.slice(root.length)).sort();
      assert.deepEqual(signedUnder(signedFiles(split.calls), sdk), signedUnder(signed, out), `${half}: signatures`);
      if (arm) assert.ok(signedUnder(signed, out).length > 0, half);
      if (half === 'stdx') assert.deepEqual(under(sdk, 'tools'), [], 'the stdx half must not write tools/');
    }
    // Outside the overlays the full build only adds envsetup.sh, which package-sdk.mjs regenerates.
    const core = new Set(files(dir + '/core'));
    assert.deepEqual(files(out).filter((name) => !core.has(name) && !/^(stdx|tools)\//.test(name)), ['envsetup.sh']);
  });
}

test('Linux forwards --cjpm-sdk to cjtrace-recover and cjfmt on Darwin cross builds', linux, (t) => {
  for (const { key, arch } of targets) {
    const { tuple } = sdkPlatform(key);
    const dir = fixture(t);
    const { parent, src, out } = sdkInputs(dir, tuple);
    const cjpmSdk = dir + '/linux-cjpm-sdk';
    put(cjpmSdk + '/tools/bin/cjpm', 'linux-cjpm');
    for (const rel of ['lib', 'modules', 'runtime/lib']) put(`${out}/${rel}/${tuple}/marker`, 'macho');
    put(out + '/share/cjcj/cjo/codegen@cjcj/libcodegen@cjcj.a');
    put(out + '/third_party/llvm/lib/libcjcj-llvm-passes.a', 'macho');
    put(src + '/tools/packages/hle/src/dtsparser/package.json', '{}');
    put(dir + '/cjbind');
    put(dir + '/node', 'official node');
    const respond = `
  if (args[1] === 'install' && args.includes('--tool'))
    put(args[args.indexOf('--prefix') + 1] + '/bin/' + args[args.indexOf('--tool') + 1], 'macho');`;
    const baseArgs = ['--platform', key, '--only', 'tools', '--sdk', out, '--host-sdk', parent,
      '--sources', src, '--cjbind', dir + '/cjbind', '--target-node', dir + '/node', '--jobs', '1'];

    // Explicit --cjpm-sdk is forwarded to both cjfmt and cjpm-based cjtrace-recover.
    const withCjpmSdk = onLinux(dir, 'build/build-extras.mjs', [...baseArgs, '--cjpm-sdk', cjpmSdk], { arch, respond });
    assert.equal(withCjpmSdk.child.status, 0, withCjpmSdk.child.stderr);
    const buildOf = (calls, name) => calls.find(
      (c) => c.args[0]?.endsWith('/tools/build.mjs') && c.args[1] === 'build' && option(c.args, '--tool')[0] === name,
    );
    for (const name of ['cjfmt', 'cjtrace-recover']) {
      const build = buildOf(withCjpmSdk.calls, name);
      assert.ok(build, `${key}: missing ${name} build`);
      assert.ok(build.args.includes('--cjpm-sdk'), `${key}: ${name} missing --cjpm-sdk flag`);
      assert.deepEqual(option(build.args, '--cjpm-sdk'), [cjpmSdk], `${key}: ${name} must receive --cjpm-sdk`);
    }
    // cjtrace-recover reads CJCJ_DARWIN_TOOL_TARGET and rejects --target <darwin-triple>.
    assert.equal(buildOf(withCjpmSdk.calls, 'cjtrace-recover').args.includes('--target'), false);

    // Without --cjpm-sdk, Darwin cross builds fall back to --host-sdk rather than the target --sdk.
    const fallback = onLinux(dir, 'build/build-extras.mjs', baseArgs, { arch, respond });
    assert.equal(fallback.child.status, 0, fallback.child.stderr);
    for (const name of ['cjfmt', 'cjtrace-recover']) {
      const build = buildOf(fallback.calls, name);
      assert.ok(build.args.includes('--cjpm-sdk'), `${key}: ${name} missing --cjpm-sdk fallback`);
      assert.deepEqual(option(build.args, '--cjpm-sdk'), [parent], `${key}: ${name} must fall back to --host-sdk`);
    }

    // Legacy CMake cjtrace-recover checkouts keep --cangjie-sdk and omit --cjpm-sdk.
    put(src + '/tools/packages/cjtrace-recover/CMakeLists.txt', '# legacy\n');
    const legacy = onLinux(dir, 'build/build-extras.mjs', [...baseArgs, '--cjpm-sdk', cjpmSdk], { arch, respond });
    assert.equal(legacy.child.status, 0, legacy.child.stderr);
    const legacyTrace = buildOf(legacy.calls, 'cjtrace-recover');
    assert.equal(legacyTrace.args.includes('--cjpm-sdk'), false);
    assert.equal(legacyTrace.args.includes('--cangjie-sdk'), true);
  }
});

const iosTargets = [
  ['ios-aarch64', 'iPhoneOS.sdk', 'libclang_rt.ios.a', 'arm64-apple-ios11'],
  ['ios-simulator-aarch64', 'iPhoneSimulator.sdk', 'libclang_rt.iossim.a', 'arm64-apple-ios11-simulator'],
  ['ios-simulator-x86_64', 'iPhoneSimulator.sdk', 'libclang_rt.iossim.a', 'x86_64-apple-ios11-simulator'],
];
const iosSdkVariable = (sdkName) => sdkName === 'iPhoneOS.sdk' ? 'IPHONEOS_SDK_ROOT' : 'IPHONESIMULATOR_SDK_ROOT';
const noMacosSdk = { MACOS_SDK_ROOT: '', MACOS_SDK_VERSION: '', IPHONEOS_SDK_ROOT: '', IPHONESIMULATOR_SDK_ROOT: '' };
const appleTools = ['xcrun', 'otool', 'lipo', 'codesign', 'strip', 'install_name_tool'];

for (const [cross, sdkName, rtName, triple] of iosTargets) {
  test('Linux builds the ' + cross + ' std from the unpacked SDKs', linux, (t) => {
    const dir = fixture(t);
    const tuple = cross.replaceAll('-', '_') + '_cjnative';
    const { parent, rt, src, out } = sdkInputs(dir, tuple);
    for (const rel of ['pcre2/p', 'std/build.py']) put(src + '/' + rel);
    put(`${dir}/${sdkName}/SDKSettings.json`, '{}');
    const files = [`modules/${tuple}/std/std.core.cjo`, `modules/${tuple}/std/std.ast.cjo`,
      `lib/${tuple}/libcangjie-std-core.a`, `runtime/lib/${tuple}/libcangjie-std-core.dylib`];
    const args = ['--platform', 'linux-x64', '--cross', cross, '--sdk', parent, '--runtime', rt, '--sources', src,
      '--out', out];
    const respond = `
  if (args.includes('install')) for (const rel of ${JSON.stringify(files)}) put(args.at(-1) + '/' + rel, 'std');`;
    const missing = onLinux(dir, 'build/build-stdlib.mjs', args, { respond });
    assert.match(missing.child.stderr, /Missing iOS compiler-rt/);
    put(dir + '/compiler-rt/' + rtName);
    // The archived SDKs beside MacOSX.sdk, or only the SDK of this target.
    const alone = { ...noMacosSdk, [iosSdkVariable(sdkName)]: dir + '/' + sdkName };
    for (const env of [{}, alone]) {
      fs.rmSync(out, { recursive: true, force: true });
      const { child, calls } = onLinux(dir, 'build/build-stdlib.mjs', args, { respond, env });
      assert.equal(child.status, 0, child.stderr);
      assert.ok(!calls.some((c) => appleTools.includes(c.cmd)));
      assert.ok(!calls.some((c) => c.cmd === 'cmake'), 'cross stdlib no longer builds C++ cangjie-ast-support via CMake');
      const build = calls.find((c) => c.args.includes('build.py') && c.args.includes('build'));
      assert.deepEqual(option(build.args, '--target'), [cross]);
      assert.deepEqual(option(build.args, '--target-toolchain'), ['/usr/lib/llvm-19/bin']);
      assert.deepEqual(option(build.args, '--target-sysroot'), [dir + '/' + sdkName]);
      assert.ok(build.args.includes('--target-lib=' + dir + '/compiler-rt'));
      assert.equal(build.env.SDKROOT, dir + '/' + sdkName);
      assert.equal(build.env.MACOSX_DEPLOYMENT_TARGET, undefined, 'conflicts with an iOS target');
    }
  });

  test('Linux builds and checks the ' + cross + ' runtime with LLVM tools', linux, (t) => {
    const dir = fixture(t), sdk = dir + '/' + sdkName;
    const rt = runtimeFixture(dir, cross);
    const tuple = cross.replaceAll('-', '_') + '_cjnative';
    const library = dir + '/out/runtime/lib/' + tuple + '/libcangjie-runtime.dylib';
    const arch = triple.split('-')[0];
    put(sdk + '/SDKSettings.json', '{}');
    const respond = rt.respond + `
      if (cmd === '/usr/bin/llvm-otool-19') return { status: 0, stdout: ${JSON.stringify(iosLoads(cross))} };`;
    for (const sdks of [{}, { ...noMacosSdk, [iosSdkVariable(sdkName)]: sdk }]) {
      const { child, calls } = onLinux(dir, 'build/build-runtime.mjs', rt.args,
        { arch, respond, env: { MACOSX_DEPLOYMENT_TARGET: '12.0', ...sdks } });
      assert.equal(child.status, 0, child.stderr);
      assert.ok(!calls.some(c => appleTools.includes(c.cmd) || c.cmd === 'rcodesign' || c.args.includes('build.py')));
      const build = calls.find(c => c.cmd === 'cmake' && c.args.includes('-S'));
      assert.equal(build.env.SDKROOT, sdk);
      assert.equal(build.env.MACOSX_DEPLOYMENT_TARGET, undefined);
      assert.equal(build.env.CANGJIE_HOME, rt.sdk);
      for (const flag of ['-DCJCJ_TARGET_PLATFORM=' + cross, '-DCJCJ_AR=/usr/bin/llvm-ar-19',
        '-DCJCJ_NM=/usr/bin/llvm-nm-19', '-D_cjcj_clang=/usr/bin/clang-19', '-DCJCJ_BUILD_NATIVE=ON']) assert.ok(build.args.includes(flag), flag);
      assert.deepEqual(calls.slice(-2).map(c => [c.cmd, ...c.args]),
        [['/usr/bin/llvm-lipo-19', '-archs', library], ['/usr/bin/llvm-otool-19', '-l', library]]);
      assert.ok(fs.existsSync(dir + '/out/modules/' + tuple + '/rt_obj.cjo'));
    }
  });
}

// `llvm-otool -l` of dylibs linked by ld64.lld for the iOS 11 minimum of the runtime.
function iosLoads(cross, { name = '@rpath/libcangjie-runtime.dylib', platform = 7, signed = true } = {}) {
  const commands = [`cmd LC_ID_DYLIB\n  cmdsize 64\n  name ${name} (offset 24)`];
  if (cross !== 'ios-simulator-aarch64') commands.push('cmd LC_VERSION_MIN_IPHONEOS\n  cmdsize 16\n  version 11.0\n  sdk 11.0');
  else {
    commands.push(`cmd LC_BUILD_VERSION\n  cmdsize 32\n  platform ${platform}\n  sdk 14.0\n  minos 14.0\n  ntools 1`);
    if (signed) commands.push('cmd LC_CODE_SIGNATURE\n  cmdsize 16');
  }
  return commands.map((command, i) => `Load command ${i}\n      ${command}\n`).join('');
}

test('Linux rejects an iOS runtime for another architecture, platform or install name', linux, (t) => {
  const cross = 'ios-simulator-aarch64';
  for (const [arch, loads, error] of [
    ['x86_64', {}, /expected only arm64, got x86_64/],
    ['arm64', { name: '/tmp/libcangjie-runtime.dylib' }, /wrong iOS runtime install name/],
    ['arm64', { platform: 1 }, /expected iOS simulator LC_BUILD_VERSION/],
    ['arm64', { platform: 2 }, /expected iOS simulator LC_BUILD_VERSION/],
    ['arm64', { signed: false }, /missing LC_CODE_SIGNATURE/],
  ]) {
    const dir = fixture(t);
    put(dir + '/iPhoneSimulator.sdk/SDKSettings.json', '{}');
    const rt = runtimeFixture(dir, cross);
    const { child } = onLinux(dir, 'build/build-runtime.mjs', rt.args, { arch, respond: rt.respond + `
  if (cmd === '/usr/bin/llvm-otool-19') return { status: 0, stdout: ${JSON.stringify(iosLoads(cross, loads))} };` });
    assert.equal(child.status, 1);
    assert.match(child.stderr, error);
  }
});

test('real iOS images pass only as their own target', {
  skip: !['llvm-lipo-19', 'llvm-otool-19', 'clang-20', 'ld64.lld-20'].every((tool) => fs.existsSync('/usr/bin/' + tool)),
}, (t) => {
  const dir = fixture(t);
  put(dir + '/runtime.c', 'int CJ_MCC_HandleReturnSafepoint(void) { return 0; }\n');
  const images = [...iosTargets.map(([, , , triple]) => triple), 'arm64-apple-macos12.0'];
  for (const triple of images) {
    const link = spawnSync('clang-20', ['-target', triple, '-fuse-ld=lld', '-nostdlib', '-dynamiclib',
      '-Wl,-install_name,@rpath/libcangjie-runtime.dylib', 'runtime.c', '-o', triple], { cwd: dir, encoding: 'utf8' });
    assert.equal(link.status, 0, link.stderr);
  }
  for (const [, , , target] of iosTargets) {
    const config = { appleArch: target.split('-')[0], simulator: target.endsWith('-simulator'),
      lipo: '/usr/bin/llvm-lipo-19', otool: '/usr/bin/llvm-otool-19' };
    for (const image of images) {
      const check = () => verifyIosRuntime(dir + '/' + image, config);
      if (image === target) check();
      else assert.throws(check, undefined, image + ' is not ' + target);
    }
  }
});

test('Apple SDK packing fails unless Xcode has the macOS and both iOS compiler-rt archives', linux, (t) => {
  const names = ['libclang_rt.osx.a', 'libclang_rt.ios.a', 'libclang_rt.iossim.a'];
  for (const present of [[], ...names.map((name) => names.filter((other) => other !== name)), names]) {
    const dir = fixture(t), cache = dir + '/cache';
    for (const sdk of ['macosx', 'iphoneos', 'iphonesimulator']) put(`${dir}/${sdk}/SDKSettings.json`, '{"Version":"18.3"}');
    for (const name of present) put(dir + '/clang/lib/darwin/' + name);
    const { child, calls } = onLinux(dir, 'build/setup.mjs', ['apple-sdks', '--dir', cache], { respond: `
  if (cmd === 'xcrun') return { status: 0, stdout: ${JSON.stringify(dir + '/')} + (args[0] === 'clang' ? 'clang' : args[1]) };
  if (cmd === 'zstd') put(args.at(-1) + '.zst', 'archive');` });
    const complete = present.length === names.length;
    assert.equal(child.status, complete ? 0 : 1, child.stderr);
    assert.equal(fs.existsSync(cache + '/apple-sdks.tar.zst'), complete);
    assert.equal(calls.some((c) => c.cmd === 'tar' && c.args.includes('compiler-rt')), complete);
    for (const name of names) assert.equal(child.stderr.includes(name), !present.includes(name), name);
    assert.ok(!fs.readdirSync(cache).some((name) => name.startsWith('stage-')));
  }
});

test('Apple SDK unpacking rejects a cached archive without every compiler-rt archive', linux, (t) => {
  const names = ['libclang_rt.osx.a', 'libclang_rt.ios.a', 'libclang_rt.iossim.a'];
  for (const missing of [...names, null]) {
    const dir = fixture(t), cache = dir + '/cache', github = dir + '/github';
    const files = names.filter((name) => name !== missing).map((name) => 'compiler-rt/' + name);
    // An archive left by an earlier unpack must not hide that the cached one lacks it.
    for (const name of names) put(cache + '/compiler-rt/' + name, 'stale');
    const { child } = onLinux(dir, 'build/setup.mjs', ['unpack-apple-sdks', '--dir', cache], {
      env: { GITHUB_ENV: github }, respond: `
  if (cmd === 'tar') {
    put('${cache}/sdk-versions.json', '{"macosx":"15.3","iphoneos":"18.3","iphonesimulator":"18.3"}');
    for (const sdk of ['MacOSX', 'iPhoneOS', 'iPhoneSimulator']) put('${cache}/' + sdk + '.sdk/SDKSettings.json', '{}');
    for (const file of ${JSON.stringify(files)}) put('${cache}/' + file, 'rt');
  }` });
    assert.equal(child.status, missing ? 1 : 0, child.stderr);
    assert.equal(fs.existsSync(github), !missing, 'a rejected archive must not export the SDK');
    if (missing) assert.ok(child.stderr.includes('no compiler-rt: ' + missing) && child.stderr.includes('cache key'));
  }
});

test('a Darwin cross build fails without the macOS compiler-rt, an iOS one does not need it', linux, (t) => {
  const dir = fixture(t);
  const env = { MACOS_SDK_ROOT: dir + '/MacOSX.sdk', MACOS_SDK_VERSION: '15.5', IPHONEOS_SDK_ROOT: dir + '/iPhoneOS.sdk' };
  for (const sdk of ['MacOSX', 'iPhoneOS']) put(`${dir}/${sdk}.sdk/SDKSettings.json`, '{}');
  const exists = fs.existsSync;
  t.mock.method(fs, 'existsSync', (file) => /^\/usr\/bin\/.*-19$/.test(file) || exists(file));
  for (const { key } of targets)
    assert.throws(() => darwinCrossConfig(sdkPlatform(key), dir + '/work', env),
      (error) => error.message.includes(dir + '/compiler-rt/libclang_rt.osx.a') && /unpack-apple-sdks/.test(error.message));
  assert.equal(iosCrossConfig('ios-aarch64', dir + '/work', env).compilerRt, undefined);
  put(dir + '/compiler-rt/libclang_rt.osx.a');
  for (const { key } of targets)
    assert.equal(darwinCrossConfig(sdkPlatform(key), dir + '/work', env).compilerRt, dir + '/compiler-rt/libclang_rt.osx.a');
});

const toolchainConfig = { cc: '/clang', cxx: '/clang++', triple: 'arm64-apple-macos12.0', sdk: '/s/MacOSX.sdk',
  appleArch: 'arm64', processor: 'aarch64', compilerRt: '/s/compiler-rt/libclang_rt.osx.a' };

test('the Darwin toolchain names the macOS compiler-rt only in linker flags and embeds DarwinRPath without repos.compiler', () => {
  const content = darwinToolchain(toolchainConfig);
  const lines = content.split('\n').filter((line) => line.includes('libclang_rt'));
  for (const kind of ['EXE', 'SHARED', 'MODULE'])
    assert.ok(lines.includes(`set(CMAKE_${kind}_LINKER_FLAGS_INIT "${darwinLinkerFlags(toolchainConfig)}")`), kind);
  // clang -c -Werror rejects the archive as an unused input; llvm-ar would add it to static libraries.
  for (const line of lines) assert.match(line, /CMAKE_(EXE|SHARED|MODULE)_LINKER_FLAGS/);
  // Embedded DarwinRPath override: zero reference to external compiler toolchain files.
  assert.match(content, /set\(CMAKE_SHARED_LIBRARY_RUNTIME_C_FLAG "-Wl,-rpath,"\)/);
  assert.match(content, /CMAKE_USER_MAKE_RULES_OVERRIDE_C/);
  assert.doesNotMatch(content, /CANGJIE_BUILD_CJC|DarwinRPath\.cmake|darwin_aarch64_toolchain/);
});

test('the embedded DarwinRPath rule enables @rpath flags on a Linux host in real CMake', {
  skip: process.platform !== 'linux' || spawnSync('cmake', ['--version']).status !== 0 || !fs.existsSync('/usr/bin/clang'),
}, (t) => {
  const dir = fixture(t);
  const cfg = {
    ...toolchainConfig,
    cc: '/usr/bin/clang',
    cxx: '/usr/bin/clang++',
    ar: '/usr/bin/ar',
    ranlib: '/usr/bin/ranlib',
    linker: '/usr/bin/ld',
    lipo: '/usr/bin/true',
    installName: '/usr/bin/true',
    strip: '/usr/bin/strip',
    nm: '/usr/bin/nm',
  };
  put(dir + '/toolchain.cmake', darwinToolchain(cfg) + 'set(CMAKE_C_COMPILER_WORKS 1)\nset(CMAKE_CXX_COMPILER_WORKS 1)\n');
  put(dir + '/CMakeLists.txt', `cmake_minimum_required(VERSION 3.20)
project(rpath_probe LANGUAGES C CXX)
message(STATUS "C_RPATH=\${CMAKE_SHARED_LIBRARY_RUNTIME_C_FLAG}")
message(STATUS "CXX_RPATH=\${CMAKE_SHARED_LIBRARY_RUNTIME_CXX_FLAG}")
message(STATUS "EXE_CXX_RPATH=\${CMAKE_EXECUTABLE_RUNTIME_CXX_FLAG}")
`);
  const r = spawnSync('cmake', ['-S', dir, '-B', dir + '/build', '-DCMAKE_TOOLCHAIN_FILE=' + dir + '/toolchain.cmake'], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /-- C_RPATH=-Wl,-rpath,/);
  assert.match(r.stdout, /-- CXX_RPATH=-Wl,-rpath,/);
  assert.match(r.stdout, /-- EXE_CXX_RPATH=-Wl,-rpath,/);
});

test('CMake adds each Darwin linker flag once whatever a parent project passes', {
  skip: spawnSync('cmake', ['--version']).status !== 0,
}, (t) => {
  const dir = fixture(t);
  const { compilerRt } = toolchainConfig;
  put(dir + '/toolchain.cmake', darwinToolchain(toolchainConfig));
  put(dir + '/print.cmake', `include("${dir}/toolchain.cmake")
foreach(kind EXE SHARED MODULE)
  message(STATUS "\${kind}=\${CMAKE_\${kind}_LINKER_FLAGS}=\${CMAKE_\${kind}_LINKER_FLAGS_INIT}")
endforeach()
`);
  // '-fuse-ld=lld' is what the compiler passes to its nested LLVM and LLDB projects.
  for (const parent of [undefined, '', '-fuse-ld=lld', '-Wl,-x -fuse-ld=lld', '-Wl,-x', compilerRt, darwinLinkerFlags(toolchainConfig)]) {
    const defines = parent === undefined ? [] :
      ['EXE', 'SHARED', 'MODULE'].map((kind) => `-DCMAKE_${kind}_LINKER_FLAGS:STRING=${parent}`);
    const { status, stdout, stderr } = spawnSync('cmake', [...defines, '-P', dir + '/print.cmake'], { encoding: 'utf8' });
    assert.equal(status, 0, stderr);
    for (const kind of ['EXE', 'SHARED', 'MODULE']) {
      const [, flags, init] = stdout.match(new RegExp(`-- ${kind}=(.*)=(-fuse-ld=lld .*)$`, 'm'));
      assert.equal(init, '-fuse-ld=lld ' + compilerRt);
      const words = flags.split(' ').filter(Boolean);
      if (parent === undefined) assert.deepEqual(words, [], 'CMake uses _INIT');
      else for (const flag of ['-fuse-ld=lld', compilerRt])
        assert.equal(words.filter((word) => word === flag).length, 1, `${kind} '${parent}': ${flags}`);
    }
  }
});

test('a real Darwin link needs the macOS compiler-rt that the linker flags add', {
  skip: !['clang-19', 'llvm-ar-19', 'llvm-lipo-19', 'llvm-nm-19', 'ld64.lld-20'].every((tool) => fs.existsSync('/usr/bin/' + tool)),
}, (t) => {
  const dir = fixture(t);
  const tool = (cmd, args) => spawnSync(cmd, args, { cwd: dir, encoding: 'utf8' });
  const ok = (cmd, args) => { const result = tool(cmd, args); assert.equal(result.status, 0, result.stderr); return result.stdout; };
  // Stand-ins for Xcode's builtins: hidden, like the real ones.
  put(dir + '/rt.c', `#pragma GCC visibility push(hidden)
unsigned model[4] __asm__("___cpu_model");
int init(void) __asm__("___cpu_indicator_init");
int init(void) { return 0; }
__int128 divide(__int128 a, __int128 b) __asm__("___divti3");
__int128 divide(__int128 a, __int128 b) { return a ^ b; }
`);
  put(dir + '/use.c', `#ifdef __x86_64__
int simd(void) { __builtin_cpu_init(); return __builtin_cpu_supports("avx2"); }
#endif
__int128 quotient(__int128 a, __int128 b) { return a / b; }
`);
  const target = (arch) => ['--target=' + arch + '-apple-macos12.0', '-Wall', '-Werror'];
  for (const { arch } of targets) {
    ok('clang-19', [...target(arch), '-c', 'rt.c', '-o', arch + '.o']);
    ok('llvm-ar-19', ['--format=darwin', 'rcs', arch + '.a', arch + '.o']);
  }
  const compilerRt = dir + '/compiler-rt/libclang_rt.osx.a';
  fs.mkdirSync(path.dirname(compilerRt));
  ok('llvm-lipo-19', ['-create', 'arm64.a', 'x86_64.a', '-output', compilerRt]);
  const flags = darwinLinkerFlags({ compilerRt }).split(' ');
  for (const { arch } of targets) {
    ok('clang-19', [...target(arch), '-c', 'use.c', '-o', 'use.o']);
    const compile = tool('clang-19', [...target(arch), '-c', 'use.c', compilerRt, '-o', 'junk.o']);
    assert.match(compile.stderr, /input unused/, 'the archive cannot go into compile flags');
    // CMake puts the linker flags before the objects.
    const link = (args) => tool('clang-19', [...target(arch), '-nostdlib', '-dynamiclib', '-Wl,-undefined,error',
      '--ld-path=/usr/bin/ld64.lld-20', ...args, 'use.o', '-o', arch + '.dylib']);
    const without = link(['-fuse-ld=lld']);
    assert.notEqual(without.status, 0);
    for (const symbol of ['__divti3', ...(arch === 'x86_64' ? ['__cpu_model', '__cpu_indicator_init'] : [])])
      assert.ok(without.stderr.includes('undefined symbol: ' + symbol), without.stderr);
    const linked = link(flags);
    assert.equal(linked.status, 0, linked.stderr);
    assert.doesNotMatch(ok('llvm-nm-19', ['-gU', arch + '.dylib']), /___(cpu|div)/, 'the builtins stay private');
  }
});

test('an iOS SDK comes from its own variable or from beside the macOS SDK', (t) => {
  const dir = fixture(t);
  put(dir + '/iPhoneOS.sdk/SDKSettings.json');
  assert.equal(iosSdkRoot('iphoneos', { MACOS_SDK_ROOT: dir + '/MacOSX.sdk' }), dir + '/iPhoneOS.sdk');
  assert.equal(iosSdkRoot('iphonesimulator', { IPHONESIMULATOR_SDK_ROOT: dir }), dir);
  assert.throws(() => iosSdkRoot('iphonesimulator', { MACOS_SDK_ROOT: dir + '/MacOSX.sdk' }), /unpack-apple-sdks/);
  assert.throws(() => iosSdkRoot('iphoneos', {}), /unpack-apple-sdks/);
});

test('darwin-openssl configures, installs and checks a target OpenSSL', linux, (t) => {
  for (const { key, arch } of targets) {
    const dir = fixture(t);
    const [out, github] = [dir + '/ssl', dir + '/github'];
    const keg = arch === 'arm64' ? '/opt/homebrew/opt/openssl@3' : '/usr/local/opt/openssl@3';
    const { child, calls } = onLinux(dir, 'build/setup.mjs', ['darwin-openssl', '--platform', key, '--out', out], {
      arch, env: { GITHUB_ENV: github, CC: 'ambient-gcc', CFLAGS: '-march=native' }, respond: `
  if (cmd === 'tar') fs.mkdirSync(args[args.indexOf('-C') + 1], { recursive: true });
  if (cmd === 'make' && args[0] === 'install_dev') {
    const root = args[1].slice('DESTDIR='.length) + '${keg}';
    put(root + '/include/openssl/ssl.h', 'h');
    for (const name of ['crypto', 'ssl']) put(root + '/lib/lib' + name + '.3.dylib', 'macho');
  }` });
    assert.equal(child.status, 0, child.stderr);
    const { args, env } = calls.find((c) => c.cmd === './Configure');
    assert.equal(args[0], `darwin64-${arch}-cc`);
    assert.ok(args.includes('--prefix=' + keg));
    assert.ok(args.includes(`CC=/usr/bin/clang-19 --target=${arch}-apple-macos12.0 -isysroot ${dir}/MacOSX.sdk`));
    assert.equal(env.CC, undefined);
    assert.equal(env.CFLAGS, undefined);
    for (const rel of ['include/openssl/ssl.h', 'lib/libcrypto.3.dylib', 'lib/libssl.3.dylib'])
      assert.ok(fs.existsSync(out + '/' + rel), rel);
    assert.equal(fs.readFileSync(github, 'utf8'), 'CJCJ_NATIVE_OPENSSL_LIB=' + out + '/lib\n');
  }
});

test('the OpenSSL install names match the Homebrew kegs users have', () => {
  const config = { cc: 'clang-19', ar: 'llvm-ar-19', ranlib: 'llvm-ranlib-19', triple: 'T', sdk: '/sdk', compilerRt: '/rt.a' };
  for (const [key, brew] of [['darwin-arm64', '/opt/homebrew'], ['darwin-x64', '/usr/local']]) {
    const { configure, installed, make } = darwinOpensslPlan(sdkPlatform(key), config, '/stage');
    assert.ok(configure.includes('--prefix=' + brew + '/opt/openssl@3') && configure.includes('shared'));
    assert.ok(configure.includes('AR=llvm-ar-19') && configure.includes('LDFLAGS=-fuse-ld=lld /rt.a'));
    assert.equal(configure.filter((arg) => arg.includes('/rt.a')).length, 1);
    assert.equal(installed, '/stage' + brew + '/opt/openssl@3');
    assert.deepEqual(make.at(-1), ['install_dev', 'DESTDIR=/stage']);
  }
});

test('Darwin Node checksums are pinned for both architectures', () => {
  for (const arch of ['arm64', 'x64']) assert.match(darwinNodeSha256(arch), /^[a-f0-9]{64}$/);
  assert.notEqual(darwinNodeSha256('arm64'), darwinNodeSha256('x64'));
  assert.equal(darwinNodeSha256('arm64', { node: '99.0.0', nodeDarwinArm64Sha256: 'pin' }), 'pin');
  // A Node bump without a new arm64 checksum must fail the download, not reuse the old one.
  assert.equal(darwinNodeSha256('arm64', { node: '99.0.0' }), undefined);
});

test('Linux jobs install the Darwin tools for Darwin hosts and iOS targets', linux, () => {
  const [mac, host] = [sdkPlatform('darwin-arm64'), sdkPlatform('linux-x64')];
  assert.equal(needsDarwinCrossTools(mac), true);
  assert.equal(needsDarwinCrossTools(host), false);
  assert.equal(needsDarwinCrossTools(host, 'android-aarch64'), false);
  assert.equal(needsDarwinCrossTools(host, 'ios-aarch64,ios-simulator-x86_64'), true);
  const darwin = ['clang-19', 'lld-19', 'llvm-19', 'zstd', 'cmake'];
  assert.deepEqual(darwinCrossDepsForMode('prepare', false, darwin), darwin);
  for (const mode of ['full', 'cross', 'ci']) {
    const packages = darwinCrossDepsForMode(mode, false, darwin);
    for (const name of [...linuxDepsForMode(mode, false), ...darwin]) assert.ok(packages.includes(name), mode + ' ' + name);
    assert.equal(new Set(packages).size, packages.length);
  }
});

test('packaging a Darwin SDK on Linux strips and signs without Apple tools', (t) => {
  const file = fixture(t) + '/cjc';
  put(file, 'macho');
  fs.chmodSync(file, 0o550);
  const calls = [];
  const exec = darwinPackagingExec((cmd, args) => {
    assert.ok(fs.statSync(file).mode & 0o200, 'writable while a tool edits it');
    calls.push([cmd, ...args]);
  }, (tool) => tool.endsWith('-18'));
  exec('strip', ['-x', file]);
  exec('codesign', ['-s', '-', '-f', file]);
  assert.deepEqual(calls, [['/usr/bin/llvm-strip-18', '-x', file], ['rcodesign', 'sign', file]]);
  assert.equal(fs.statSync(file).mode & 0o777, 0o550);
  assert.throws(() => exec('otool', [file]), /no Linux equivalent for otool/);
  assert.throws(() => darwinPackagingExec(() => {}, () => false), /requires clang, lld and llvm/);
});

test('a relocation test of a Darwin SDK is refused on Linux before any work', linux, (t) => {
  const dir = fixture(t);
  const { child, calls } = onLinux(dir, 'build/package-sdk.mjs', ['--platform', 'darwin-arm64', '--version', '1.2.3',
    '--sdk', dir + '/sdk', '--out', dir + '/dist', '--verify-relocated']);
  assert.equal(child.status, 1);
  assert.match(child.stderr, /needs a macOS host/);
  assert.deepEqual(calls, []);
});
