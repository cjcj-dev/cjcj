import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { loadPins, repo } from '../../build/common.mjs';
import { checkPins, componentPinHash, parseChecks, smokePrograms } from '../../build/ci.mjs';
import { ALL_PLATFORMS } from '../../build/ci/config.mjs';
import {
  configureSelfhostRuntimeEnv,
  assertNoCxxMangledSymbols,
  assertPureCangjieCompileGuard,
  installSelfhostRuntimeIntoSdk,
  resolveCjcjRuntimeDir,
  stageSelfhostModules,
} from '../../build/build-runtime.mjs';
import { sdkPlatform } from '../../build/lib/platforms.mjs';
import { repoCheckoutDir } from '../../build/setup.mjs';

const fixture = (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-rt-wiring-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
};

const put = (file, body = '') => {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, body);
};

test('pins.json wires cjcjRuntime as a first-class repo and checkPins fails closed on broken pins (R2G)', () => {
  const pins = loadPins();
  assert.equal(pins.repos.cjcjRuntime?.url, 'https://github.com/cjcj-dev/cjcj-runtime.git');
  assert.match(pins.repos.cjcjRuntime?.sha ?? '', /^[0-9a-f]{40}$/);
  assert.deepEqual(checkPins(pins, ALL_PLATFORMS), []);

  // Red arm 1: missing cjcjRuntime repo entry
  const missing = structuredClone(pins);
  delete missing.repos.cjcjRuntime;
  assert.ok(checkPins(missing, ALL_PLATFORMS).some((p) => /cjcjRuntime/.test(p)));

  // Red arm 2: malformed cjcjRuntime SHA
  const badSha = structuredClone(pins);
  badSha.repos.cjcjRuntime.sha = 'not-a-40-hex-sha';
  assert.ok(checkPins(badSha, ALL_PLATFORMS).some((p) => /repos\.cjcjRuntime\.sha/.test(p)));

  // Red arm 3: malformed cjcjRuntime URL
  const badUrl = structuredClone(pins);
  badUrl.repos.cjcjRuntime.url = 'git@github.com:broken/cjcj-runtime.git';
  assert.ok(checkPins(badUrl, ALL_PLATFORMS).some((p) => /repos\.cjcjRuntime\.url/.test(p)));
});

test('setup.mjs maps cjcjRuntime to <out>/cjcj-runtime matching CjcjSelfhost.cmake', () => {
  assert.equal(repoCheckoutDir('/tmp/src', 'cjcjRuntime'), '/tmp/src/cjcj-runtime');
  assert.equal(repoCheckoutDir('/tmp/src', 'runtime'), '/tmp/src/runtime');
});

test('build-runtime enables pure-Cangjie runtime for every host and cross target', (t) => {
  const dir = fixture(t);
  const src = path.join(dir, 'src');
  const sdk = path.join(dir, 'sdk');
  const rtDir = path.join(src, 'cjcj-runtime');
  put(path.join(rtDir, 'packages/rt_obj/object_header.cj'), 'package rt_obj\n');

  for (const key of ['linux-x64', 'linux-aarch64', 'darwin-arm64', 'darwin-x64', 'windows-x64']) {
    const env = {};
    const res = configureSelfhostRuntimeEnv({
      platform: sdkPlatform(key),
      cross: undefined,
      sdk,
      sources: src,
      env,
    });
    assert.deepEqual(res, { active: true, cjcjRuntimeDir: rtDir }, key);
    assert.equal(env.CJCJ_SELFHOST_RUNTIME, 'ON');
    assert.equal(env.CANGJIE_HOME, sdk);
    assert.equal(env.CJCJ_RUNTIME_DIR, rtDir);
  }
  for (const key of ['android-aarch64', 'ohos-aarch64', 'ohos-x86_64', 'ios-aarch64', 'ios-simulator-aarch64', 'ios-simulator-x86_64', 'wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js']) {
    const env = {};
    const res = configureSelfhostRuntimeEnv({
      platform: sdkPlatform('linux-x64'),
      cross: key,
      sdk,
      sources: src,
      env,
    });
    assert.deepEqual(res, { active: true, cjcjRuntimeDir: rtDir }, key);
  }
});

test('broken or missing cjcjRuntime path fails closed on native Linux selfhost build (R2G)', (t) => {
  const dir = fixture(t);
  const src = path.join(dir, 'src');
  const sdk = path.join(dir, 'sdk');
  const out = path.join(dir, 'out');
  fs.mkdirSync(path.join(src, 'runtime/runtime'), { recursive: true });
  fs.mkdirSync(sdk, { recursive: true });

  // Red arm 1: missing cjcj-runtime directory
  assert.throws(
    () => resolveCjcjRuntimeDir(src),
    /pure-Cangjie runtime requires a valid cjcj-runtime checkout.*missing packages\/rt_obj\/object_header\.cj/,
  );

  // Red arm 2: empty/broken cjcj-runtime directory (missing sentinel packages/rt_obj/object_header.cj)
  const brokenRt = path.join(src, 'cjcj-runtime');
  fs.mkdirSync(path.join(brokenRt, 'packages/rt_obj'), { recursive: true });
  assert.throws(
    () => configureSelfhostRuntimeEnv({
      platform: sdkPlatform('linux-x64'),
      cross: undefined,
      sdk,
      sources: src,
      env: {},
    }),
    /pure-Cangjie runtime requires a valid cjcj-runtime checkout/,
  );

  // End-to-end CLI fail-closed check (must exit non-zero before invoking CMake)
  const child = spawnSync(
    process.execPath,
    [path.join(repo, 'build/build-runtime.mjs'), '--platform', 'linux-x64', '--sdk', sdk, '--sources', src, '--out', out],
    { encoding: 'utf8' },
  );
  assert.notEqual(child.status, 0);
  assert.match(child.stderr, /pure-Cangjie runtime requires a valid cjcj-runtime checkout/);

  // Green arm: restoring packages/rt_obj/object_header.cj passes resolution
  put(path.join(brokenRt, 'packages/rt_obj/object_header.cj'), 'package rt_obj\n');
  assert.equal(resolveCjcjRuntimeDir(src), brokenRt);
});

test('stageSelfhostModules and installSelfhostRuntimeIntoSdk install libcangjie-runtime.{so,a} + rt_*.cjo and fail closed when missing', (t) => {
  const dir = fixture(t);
  const buildDir = path.join(dir, 'CMakebuild');
  const outDir = path.join(dir, 'rt-out');
  const sdkDir = path.join(dir, 'sdk');
  const tuple = 'linux_x86_64_cjnative';

  // Red arm: no staged rt_obj.cjo
  assert.throws(() => stageSelfhostModules(buildDir, outDir, tuple), /missing rt_obj\.cjo modules/);

  const pkgs = ['rt_asm', 'rt_sys', 'rt_mem', 'rt_obj', 'rt_loader', 'rt_zgc', 'rt_sched', 'rt_zgc_cycle', 'rt_sync', 'rt_eh', 'rt_api'];
  for (const pkg of pkgs) {
    put(path.join(buildDir, 'runtime-staging/modules', `${pkg}.cjo`), `cjo:${pkg}`);
  }
  const staged = stageSelfhostModules(buildDir, outDir, tuple);
  assert.equal(staged.length, 11);

  // Red arm: missing libcangjie-runtime.so
  assert.throws(() => installSelfhostRuntimeIntoSdk(outDir, sdkDir, tuple), /missing selfhost shared runtime/);
  put(path.join(outDir, 'runtime/lib', tuple, 'libcangjie-runtime.so'), 'ELF-SO');

  // Red arm: missing libcangjie-runtime.a
  assert.throws(() => installSelfhostRuntimeIntoSdk(outDir, sdkDir, tuple), /missing selfhost static runtime/);
  put(path.join(outDir, 'lib', tuple, 'libcangjie-runtime.a'), 'AR-A');
  put(path.join(outDir, 'lib', tuple, 'libcangjie-thread.a'), 'THREAD-A');
  put(path.join(outDir, 'lib', tuple, 'libcangjie-aio.a'), 'AIO-A');
  const header = 'runtime/include/Cangjie.h';
  put(path.join(sdkDir, header), 'seed');
  put(path.join(sdkDir, 'include/Cangjie.h'), 'stale seed legacy header');
  assert.throws(() => installSelfhostRuntimeIntoSdk(outDir, sdkDir, tuple), /missing .*Cangjie\.h/);
  put(path.join(outDir, header), 'public ABI');

  // Green arm: full install into SDK
  const installed = installSelfhostRuntimeIntoSdk(outDir, sdkDir, tuple);
  assert.equal(installed.modules.length, 11);
  assert.equal(fs.readFileSync(path.join(sdkDir, header), 'utf8'), 'public ABI');
  assert.equal(fs.existsSync(path.join(sdkDir, 'include/Cangjie.h')), false,
    'installing the pure runtime must remove any stale legacy include/Cangjie.h duplicate');
  assert.equal(fs.readFileSync(path.join(sdkDir, 'runtime/lib', tuple, 'libcangjie-runtime.so'), 'utf8'), 'ELF-SO');
  assert.equal(fs.readFileSync(path.join(sdkDir, 'lib', tuple, 'libcangjie-runtime.a'), 'utf8'), 'AR-A');
  for (const pkg of pkgs) {
    assert.equal(fs.readFileSync(path.join(sdkDir, 'modules', tuple, `${pkg}.cjo`), 'utf8'), `cjo:${pkg}`);
  }
});

test('build-stdlib and build-compiler preserve freshly built runtime/include over legacy seed include/', () => {
  for (const file of ['build/build-stdlib.mjs', 'build/build-compiler.mjs']) {
    const src = fs.readFileSync(path.join(repo, file), 'utf8');
    const legacyCopy = src.search(/copyTree\((?:runtime|rt) \+ '\/include', out \+ '\/runtime\/include'\)/);
    const runtimeCopy = src.indexOf("['lib', 'runtime']", legacyCopy > 0 ? legacyCopy - 400 : 0);
    assert.ok(legacyCopy > 0 && runtimeCopy > legacyCopy,
      `${file}: legacy runtime/include must be copied BEFORE runtime/ so fresh runtime/include/Cangjie.h wins`);
  }
});

test('zero-C++ guards fail closed on compiled C/C++ input and _Z symbols', (t) => {
  const dir = fixture(t);
  const runtime = path.join(dir, 'cjcj-runtime');
  const build = path.join(dir, 'build');
  put(path.join(runtime, 'packages/rt_obj/object_header.cj'), 'package rt_obj\n');
  put(path.join(build, 'compile_commands.json'), JSON.stringify([{ command: 'clang -c /tmp/runtime/rogue.cpp -o rogue.o' }]));
  assert.throws(() => assertPureCangjieCompileGuard(runtime, build), /compiled forbidden C\/C\+\+ sources/);
  fs.rmSync(path.join(build, 'compile_commands.json'));
  assert.deepEqual(assertPureCangjieCompileGuard(runtime, build).compiledCommands, 0);
  const nm = path.join(dir, 'third_party/llvm/bin/llvm-nm');
  put(nm, '#!/bin/sh\nprintf "000 T _Zbad\\n"\n');
  fs.chmodSync(nm, 0o755);
  const binary = path.join(dir, 'libcangjie-runtime.so');
  put(binary, 'ELF');
  assert.throws(() => assertNoCxxMangledSymbols([binary], dir), /C\+\+ mangled/);
});

test('runtime-abi smoke check is wired in ci.mjs and packaged Linux test-sdk.mjs', () => {
  assert.deepEqual(parseChecks('hello,macro,runtime-abi'), ['hello', 'macro', 'runtime-abi']);
  const programs = smokePrograms('stage2');
  assert.match(programs['runtime-abi'].source, /ClassTypeInfo\.of/);
  assert.equal(programs['runtime-abi'].expect, 'stage2-runtime-abi-ok:SmokeAbiProbe');

  const testSdk = fs.readFileSync(path.join(repo, 'build/test-sdk.mjs'), 'utf8');
  assert.match(testSdk, /--runtime-abi=cangjie/);
});

test('workflows use the published seed for bootstrap and pure-Cangjie runtime after Stage 2', () => {
  const readWf = (name) => fs.readFileSync(path.join(repo, '.github/workflows', name), 'utf8');
  const prepare = readWf('prepare.yml');
  const release = readWf('release.yml');
  const hostSdk = readWf('release-host-sdk.yml');
  const ci = readWf('ci.yml');

  for (const workflow of [ci, release, hostSdk]) assert.doesNotMatch(workflow, /\bbounds\b/i);
  assert.deepEqual(prepare.split('\n').filter(line => /\bbounds\b/i.test(line))
    .map(line => line.match(/--repos (\S+)/)?.[1]),
    ['compiler,llvm,bounds,flatbuffers', 'compiler,llvm,bounds,flatbuffers']);

  // Prepare never compiles a Stage-0 runtime; it stages the published seed runtime.
  const prepBuildLine = prepare.split('\n').find((line) => line.includes('node build/build-runtime.mjs'));
  assert.ok(prepBuildLine && prepBuildLine.includes('--sdk'), 'prepare.yml runtime builds require the Stage-2 SDK');
  assert.match(prepare, /Stage the published cjcj seed runtime/);
  assert.doesNotMatch(prepare, /Build the runtime\n/);
  assert.match(prepare, /--repos std,cjcjRuntime,pcre2 --parallel/);
  assert.match(prepare, /build\/build-runtime\.mjs --platform "\$PLATFORM" --sdk \.\.\/stage2 --host-sdk \.\.\/base\/host --sources \.\.\/src --out \.\.\/selfhost-runtime --install-into-sdk \.\.\/stage2/);
  assert.match(prepare, /build\/ci\.mjs smoke --sdk \.\.\/stage2 --label stage2 --checks hello,macro,runtime-abi/);

  // Stage-2 release.yml fetches cjcjRuntime, rebuilds selfhost runtime into ../stage2, and runs runtime-abi smoke
  assert.match(release, /--repos std,cjcjRuntime,pcre2 --parallel/);
  assert.match(release, /build\/build-runtime\.mjs --platform "\$PLATFORM" --sdk \.\.\/stage2 --host-sdk \.\.\/base\/host --sources \.\.\/src --out \.\.\/selfhost-runtime --install-into-sdk \.\.\/stage2/);
  assert.match(release, /build\/ci\.mjs smoke --sdk \.\.\/stage2 --label stage2 --checks hello,macro,runtime-abi/);

  assert.match(hostSdk, /Rebuild pure-Cangjie runtime for the host SDK/);

  // ci.yml full bootstrap fetches cjcjRuntime and rebuilds selfhost runtime into ../current
  assert.match(ci, /--repos std,cjcjRuntime,pcre2/);
  assert.match(ci, /build\/build-runtime\.mjs --platform "\$PLATFORM" --sdk \.\.\/current --host-sdk \.\.\/base\/host --sources \.\.\/src --out \.\.\/selfhost-runtime --install-into-sdk \.\.\/current/);

  // Zero legacy selfhost compiler variables and no legacy build.py runtime path.
  for (const [name, text] of [['prepare.yml', prepare], ['release.yml', release], ['release-host-sdk.yml', hostSdk], ['ci.yml', ci]]) {
    assert.doesNotMatch(text, /CJW_SELFHOST_CJC|CJCJ_SELFHOST_CJC/, `${name} must not use legacy selfhost cjc env vars`);
    assert.doesNotMatch(text, /build\/runtime\/runtime\/build\.py/, `${name} must not build the C++ runtime`);
  }
});

test('source guard rejects unreferenced files, generated commands and symlinked trees before compilation', t => {
  const root = fixture(t);
  const build = path.join(root, 'build');
  for (const tree of ['packages', 'src']) {
    for (const suffix of ['c', 'cc', 'cpp', 'cxx', 'hpp', 'CPP']) {
      const file = path.join(root, tree, 'tests/nested/unused.' + suffix);
      put(file);
      assert.throws(() => assertPureCangjieCompileGuard(root), /forbidden C\/C\+\+ runtime sources/);
      fs.unlinkSync(file);
    }
  }
  for (const [file, text, expected] of [
    ['compile_commands.json', '[', /cannot parse/],
    ['compile_commands.json', '[{"file":"unused.C"}]', /compiled forbidden/],
    ['compile_commands.json', '[{"arguments":["cc","-include","bad.hpp"]}]', /compiled forbidden/],
    ['build.ninja', '  COMMAND = clang++ -c "../foreign/rogue.cpp"', /compiled forbidden/],
  ]) {
    put(path.join(build, file), text);
    assert.throws(() => assertPureCangjieCompileGuard(root, build), expected);
    fs.unlinkSync(path.join(build, file));
  }
  fs.symlinkSync(build, path.join(root, 'src/link'), 'junction');
  assert.throws(() => assertPureCangjieCompileGuard(root), /unexpected runtime source link/);
});

test('archive and hidden ELF symbols reject C++, bare MCC and imported legacy names', { skip: process.platform === 'win32' }, t => {
  const dir = fixture(t);
  const nm = path.join(dir, 'third_party/llvm/bin/llvm-nm');
  put(nm, '#!/bin/sh\nif [ "$1" = "-D" ]; then echo "T CJ_MCC_Safe"; else cat "$2"; fi\n');
  fs.chmodSync(nm, 0o755);
  for (const ext of ['a', 'so', 'dylib', 'dll', 'dll.a']) {
    const file = path.join(dir, 'libcangjie-runtime.' + ext);
    for (const symbol of ['_Z3foov', '__Z3foov', '?foo@@YAXXZ', 'MCC_Bad', '_MCC_Bad', '__imp_MCC_Bad']) {
      put(file, '0000 T ' + symbol);
      assert.throws(() => assertNoCxxMangledSymbols([file], dir), /legacy symbol|C\+\+ mangled/);
    }
    put(file, 'T CJ_MCC_Safe\nI __imp_CJ_MCC_HandleReturnSafepoint\nT _CN6rt_obj12rtObjIsClassHPu');
    assert.deepEqual(assertNoCxxMangledSymbols([file], dir), [file]);
  }
});

test('bootstrap and release invoke runnable compilers in stage order', () => {
  const read = name => fs.readFileSync(path.join(repo, '.github/workflows', name + '.yml'), 'utf8');
  for (const workflow of ['prepare', 'release', 'ci']) {
    const text = read(workflow);
    const start = text.lastIndexOf('fetch-release-seed --version 0.0.7');
    assert.ok(start > 0, workflow);
    const lines = text.slice(start).split('\n');
    let previous = -1;
    for (const pattern of [
      /unpack-sdk .*--dir \.\.\/seed /,
      /--stage stage1 --host-sdk \.\.\/seed .*--runtime \.\.\/base\/runtime /,
      /build-runtime\.mjs .*--sdk \.\.\/stage1 .*--install-into-sdk \.\.\/stage1-runtime$/,
      /--stage bootstrap-stdlib .*--runtime \.\.\/stage1-runtime /,
      /--stage bootstrap-stdlib-rebuild .*--runtime \.\.\/stage1-runtime /,
      /--stage stage2 --sdk \.\.\/bootstrap-stdlib --std \.\.\/bootstrap-stdlib-rebuild /,
      /build-runtime\.mjs .*--sdk (\.\.\/(?:stage2|current)) .*--install-into-sdk \1$/,
      /smoke .*--checks .*runtime-abi/,
    ]) {
      const index = lines.findIndex(line => pattern.test(line));
      assert.ok(index > previous, workflow + ' ' + pattern);
      previous = index;
    }
  }
  const fast = read('ci').split('(fast incremental)')[1].split('Package the incremental')[0];
  assert.match(fast, /--stage installed[^]*--repos cjcjRuntime[^]*--sdk \.\.\/current .*--install-into-sdk \.\.\/current[^]*--checks runtime-abi/);
  const host = read('release-host-sdk');
  assert.match(host, /--platform "\$PLATFORM" --sdk \.\.\/stage2 .*--install-into-sdk \.\.\/base\/runtime/);
  assert.match(host, /runtime_sdk=\.\.\/host-sdk\n +\[\[ "\$PLATFORM" == linux-\* \]\] \|\| runtime_sdk=\.\.\/stage2\n +host_sdk=\.\.\/base\/host\n +\[\[ "\$PLATFORM" == "\$SEED_PLATFORM" \]\] \|\| host_sdk=\.\.\/linux-host\n +node .*--sdk "\$runtime_sdk" --host-sdk "\$host_sdk" .*--install-into-sdk \.\.\/host-sdk/);
});

test('changing only the pure runtime revision invalidates every runtime-dependent cache', () => {
  const pins = loadPins();
  const changed = structuredClone(pins);
  changed.repos.cjcjRuntime.sha = 'f'.repeat(40);
  for (const key of ['runtime', 'runtime_core', 'stdlib', 'cross'])
    assert.notEqual(componentPinHash(key, 'linux-x64', pins), componentPinHash(key, 'linux-x64', changed), key);
  assert.equal(componentPinHash('llvm', 'linux-x64', pins), componentPinHash('llvm', 'linux-x64', changed));
});

test('Linux rejects foreign SDK executables before starting CMake', { skip: process.platform !== 'linux' }, t => {
  const dir = fixture(t);
  put(path.join(dir, 'cjcj-runtime/packages/rt_obj/object_header.cj'));
  for (const magic of ['4d5a9000', 'cffaedfe', 'cafebabe']) {
    const cjc = path.join(dir, 'bin/cjc');
    put(cjc, Buffer.from(magic, 'hex'));
    fs.chmodSync(cjc, 0o755);
    const result = spawnSync(process.execPath, [path.join(repo, 'build/build-runtime.mjs'),
      '--sdk', dir, '--sources', dir, '--platform', 'windows-x64', '--out', path.join(dir, 'out')], { encoding: 'utf8' });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /runnable Linux --sdk/);
    assert.equal(fs.existsSync(path.join(dir, 'out.work')), false);
  }
});

test('SDK replacement refuses nested or missing support archives before writing any files', t => {
  const dir = fixture(t), src = path.join(dir, 'src'), sdk = path.join(dir, 'sdk');
  const { tuple } = sdkPlatform('linux-x64');
  const shared = 'runtime/lib/' + tuple + '/libcangjie-runtime.so';
  put(path.join(sdk, shared), 'seed');
  put(path.join(src, shared), 'replacement');
  put(path.join(src, 'modules', tuple, 'rt_obj.cjo'));
  put(path.join(src, 'lib', tuple, 'libcangjie-runtime.a'));
  for (const lib of ['thread', 'aio']) {
    const name = 'libcangjie-' + lib + '.a';
    put(path.join(src, 'lib', tuple, 'stale', name));
    assert.throws(() => installSelfhostRuntimeIntoSdk(src, sdk, tuple), new RegExp(name));
    assert.equal(fs.readFileSync(path.join(sdk, shared), 'utf8'), 'seed');
    put(path.join(src, 'lib', tuple, name));
  }
});

test('undefined symbols cannot satisfy a required ELF export or Windows import', { skip: process.platform === 'win32' }, t => {
  const dir = fixture(t);
  const nm = path.join(dir, 'third_party/llvm/bin/llvm-nm');
  put(nm, '#!/bin/sh\ncat "$2"\n');
  fs.chmodSync(nm, 0o755);
  const symbol = 'CJ_MCC_HandleReturnSafepoint';
  for (const [ext, prefix, reason] of [['so', '', /missing export/], ['dll.a', '__imp_', /missing import/]]) {
    const file = path.join(dir, 'runtime.' + ext);
    put(file, 'T unrelated\n U ' + prefix + symbol);
    assert.throws(() => assertNoCxxMangledSymbols([file], dir, [symbol]), reason);
    put(file, 'T unrelated\n U MCC_Bad');
    assert.throws(() => assertNoCxxMangledSymbols([file], dir), /legacy symbol/);
  }
});
