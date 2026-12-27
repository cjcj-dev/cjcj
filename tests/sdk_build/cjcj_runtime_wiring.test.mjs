import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { loadPins, repo } from '../../build/common.mjs';
import { checkPins, parseChecks, smokePrograms } from '../../build/ci.mjs';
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
    const env = { CJW_SELFHOST_CJC: '/legacy/cjc', CJCJ_SELFHOST_CJC: '/legacy/cjc' };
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
    assert.equal(env.CJW_SELFHOST_CJC, undefined);
    assert.equal(env.CJCJ_SELFHOST_CJC, undefined);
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

  // Green arm: full install into SDK
  const installed = installSelfhostRuntimeIntoSdk(outDir, sdkDir, tuple);
  assert.equal(installed.modules.length, 11);
  assert.equal(fs.readFileSync(path.join(sdkDir, 'runtime/lib', tuple, 'libcangjie-runtime.so'), 'utf8'), 'ELF-SO');
  assert.equal(fs.readFileSync(path.join(sdkDir, 'lib', tuple, 'libcangjie-runtime.a'), 'utf8'), 'AR-A');
  for (const pkg of pkgs) {
    assert.equal(fs.readFileSync(path.join(sdkDir, 'modules', tuple, `${pkg}.cjo`), 'utf8'), `cjo:${pkg}`);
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

  // Prepare never compiles a Stage-0 runtime; it stages the published seed runtime.
  const prepBuildLine = prepare.split('\n').find((line) => line.includes('node build/build-runtime.mjs'));
  assert.ok(prepBuildLine && prepBuildLine.includes('--sdk'), 'prepare.yml runtime builds require the Stage-2 SDK');
  assert.match(prepare, /Stage the published cjcj seed runtime/);
  assert.doesNotMatch(prepare, /Build the runtime\n/);
  assert.match(prepare, /--repos runtime,cjcjRuntime,bounds,pcre2 .* --parallel/);
  assert.match(prepare, /build\/build-runtime\.mjs --platform "\$PLATFORM" --sdk \.\.\/stage2 --sources \.\.\/src --out \.\.\/selfhost-runtime --install-into-sdk \.\.\/stage2/);
  assert.match(prepare, /build\/ci\.mjs smoke --sdk \.\.\/stage2 --label stage2 --checks hello,macro,runtime-abi/);

  // Stage-2 release.yml fetches cjcjRuntime, rebuilds selfhost runtime into ../stage2, and runs runtime-abi smoke
  assert.match(release, /--repos runtime,cjcjRuntime,bounds,pcre2 .* --parallel/);
  assert.match(release, /build\/build-runtime\.mjs --platform "\$PLATFORM" --sdk \.\.\/stage2 --sources \.\.\/src --out \.\.\/selfhost-runtime --install-into-sdk \.\.\/stage2/);
  assert.match(release, /build\/ci\.mjs smoke --sdk \.\.\/stage2 --label stage2 --checks hello,macro,runtime-abi/);

  assert.match(hostSdk, /Rebuild pure-Cangjie runtime for the host SDK/);

  // ci.yml full bootstrap fetches cjcjRuntime and rebuilds selfhost runtime into ../current
  assert.match(ci, /--repos runtime,cjcjRuntime,bounds,pcre2/);
  assert.match(ci, /build\/build-runtime\.mjs --platform "\$PLATFORM" --sdk \.\.\/current --sources \.\.\/src --out \.\.\/selfhost-runtime --install-into-sdk \.\.\/current/);

  // Zero legacy selfhost compiler variables and no legacy build.py runtime path.
  for (const [name, text] of [['prepare.yml', prepare], ['release.yml', release], ['release-host-sdk.yml', hostSdk], ['ci.yml', ci]]) {
    assert.doesNotMatch(text, /CJW_SELFHOST_CJC|CJCJ_SELFHOST_CJC/, `${name} must not use legacy selfhost cjc env vars`);
    assert.doesNotMatch(text, /build\/runtime\/runtime\/build\.py/, `${name} must not build the C++ runtime`);
  }
});
