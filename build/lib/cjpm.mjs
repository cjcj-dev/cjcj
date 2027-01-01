import fs from 'node:fs';
import path from 'node:path';
import { ensureDir, rmrf, run } from '../common.mjs';
import { cleanSdkEnvironment } from './environment.mjs';
import { sdkPlatform, WASM_TARGETS } from './platforms.mjs';

export function hasCjpmManifest(dir) {
  return fs.statSync(path.join(dir, 'cjpm.toml'), { throwIfNoEntry: false })?.isFile() ?? false;
}

const mobileTriples = {
  'android-aarch64': 'aarch64-linux-android23',
  'ohos-aarch64': 'aarch64-linux-ohos',
  'ohos-x86_64': 'x86_64-linux-ohos',
  'ios-aarch64': 'arm64-apple-ios11',
  'ios-simulator-aarch64': 'arm64-apple-ios11-simulator',
  'ios-simulator-x86_64': 'x86_64-apple-ios11-simulator',
};

export function targetTriple(key) {
  return WASM_TARGETS.includes(key) ? key : mobileTriples[key] ?? sdkPlatform(key).triple;
}

// The package manager and build scripts run on the host. Only the compiler
// and imports come from the SDK under construction (possibly a private overlay).
// `passTarget: false` is for packages whose own module is a host stub and whose
// build script picks the target from CJCJ_TARGET_PLATFORM.
export function prepareCjpmBuild({
  options, cwd, sdk, key, tuple, targetDir, env, args = [], passTarget = true,
}) {
  const host = sdkPlatform();
  const seed = path.resolve(options['cjpm-sdk'] || env.CJCJ_CJPM_SDK ||
    options['host-sdk'] || options['seed-sdk'] || options.sdk);
  const cmd = path.join(seed, 'tools/bin/cjpm' + host.exe);
  const cjc = path.join(sdk, 'bin/cjc' + host.exe);
  const target = targetTriple(key);
  const cross = passTarget && target !== host.triple;
  const jobs = String(env.CANGJIE_BUILD_JOBS);
  const prefix = path.join(targetDir, 'sdk');
  const release = path.join(targetDir, ...(cross ? [target] : []), 'release');
  // Never consume stale staged files from a previous stage, target or shard.
  rmrf(targetDir);
  ensureDir(prefix);
  // OUT_DIR is the workspace default. cjpm owns each package's private
  // OUT_DIR, manifest metadata, CJPM_CFG_* and DEP_* variables. The explicit
  // install prefix stays stable even across multiple --member invocations.
  const buildEnv = {
    ...cleanSdkEnvironment(sdk, host.key, env, seed),
    CJCJ_INSTALL_PREFIX: prefix,
    CJCJ_TARGET_PLATFORM: key,
    CJCJ_TARGET_TUPLE: tuple,
    OUT_DIR: prefix,
    HOST: host.triple,
    TARGET: target,
    NUM_JOBS: jobs,
    PROFILE: 'release',
    DEBUG: 'false',
    CJPM_TARGET_DIR: targetDir,
    CJPM_MANIFEST_DIR: cwd,
    CJPM_CJC: cjc,
    CJPM_SDK_ROOT: sdk,
  };
  const ar = path.join(sdk, 'third_party/llvm/bin/llvm-ar' + host.exe);
  if (env.AR || fs.existsSync(ar)) buildEnv.CJPM_AR = env.AR || ar;
  const command = {
    cmd,
    // Each cjpm.toml owns its optimization level. --opt-level would override it for every package.
    args: ['build', '--cjc', cjc, '--target-dir', targetDir, '--jobs', jobs,
      ...(cross ? ['--target', target] : []), ...args],
    opts: { cwd, env: buildEnv },
  };
  return {
    command, prefix, release, targetDir,
    run: (...extra) => run(cmd, [...command.args, ...extra], command.opts),
  };
}
