import fs from 'node:fs';
import path from 'node:path';
import { copyTree, ensureDir, rmrf, run, runCapture } from '../common.mjs';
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

// cjpm caches host executables beside the sources. Hooks also rewrite source trees
// (stdx package selection, generated std interfaces), independently of --target-dir.
export async function withCjpmSource(source, work, action) {
  ensureDir(work);
  const root = fs.mkdtempSync(path.join(work, 'cjpm-'));
  const cwd = path.join(root, path.basename(source));
  try {
    copyTree(source, cwd, {
      mode: fs.constants.COPYFILE_FICLONE,
      filter: file => !['.git', 'build-script-cache', 'target'].includes(path.relative(source, file)),
    });
    return await action(cwd, root);
  } finally {
    rmrf(root);
  }
}

// The package manager and build scripts run on the host. Only the compiler
// and imports come from the SDK under construction (possibly a private overlay).
// `passTarget: false` is for packages whose own module is a host stub and whose
// build script picks the target from CJCJ_TARGET_PLATFORM.
export function prepareCjpmBuild({
  options, cwd, sdk, key, tuple, targetDir, env, args = [], passTarget = true,
}) {
  const host = sdkPlatform();
  const explicit = options['cjpm-sdk'] || (!passTarget && options['host-sdk']) || env.CJCJ_CJPM_SDK;
  const seed = path.resolve(explicit || options['host-sdk'] || options['seed-sdk'] || options.sdk);
  const cmd = path.join(seed, 'tools/bin/cjpm' + host.exe);
  const cjc = path.join(sdk, 'bin/cjc' + host.exe);
  const target = targetTriple(key);
  const cross = passTarget && target !== host.triple;
  const component = cross && /^wasm32-wasip[23]$/.test(target);
  if (component && !explicit) throw Error(`${target} requires --cjpm-sdk with the pinned host cjpm`);
  const jobs = String(env.CANGJIE_BUILD_JOBS);
  const prefix = path.join(targetDir, 'sdk');
  const release = path.join(targetDir, ...(cross ? [target.replace(/^wasm32-wasi/, 'wasm32-unknown-wasi')] : []), 'release');
  // Never consume stale staged files from a previous stage, target or shard.
  rmrf(targetDir);
  ensureDir(prefix);
  // OUT_DIR is the workspace default. cjpm owns each package's private
  // OUT_DIR, manifest metadata, CJPM_CFG_* and DEP_* variables. The explicit
  // install prefix stays stable even across multiple --member invocations.
  // Stage 1's cjc emits the new ABI but its SDK still contains the old runtime.
  // Resolve the hook's implicit `cjc` and loader from the same, runnable seed.
  const hostSdk = passTarget ? sdk : seed;
  const clean = cleanSdkEnvironment(hostSdk, host.key, env, seed);
  if (!passTarget && host.os === 'darwin') clean.DYLD_LIBRARY_PATH = clean.DYLD_FALLBACK_LIBRARY_PATH;
  for (const key of Object.keys(clean)) {
    if (/^(CJPM_CFG_|DEP_|CJPM_MANIFEST_LINKS$|CJPM_AR$)/i.test(key)) delete clean[key];
  }
  const buildEnv = {
    ...clean,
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
    CJC: cjc,
    CJPM_CJC: cjc,
    CJPM_SDK_ROOT: sdk,
  };
  const sdkAr = path.join(sdk, 'third_party/llvm/bin/llvm-ar' + host.exe);
  const ar = (passTarget ? env.STDX_AR : env.CJCJ_AR) || (fs.existsSync(sdkAr) ? sdkAr : env.AR);
  // Pinned cjpm derives the hook's CJPM_AR from AR, even when CJPM_AR is supplied.
  if (ar) buildEnv.AR = buildEnv.CJPM_AR = ar;
  // Reject a misconfigured Preview 1 seed before sending it a component target.
  // Help is only a negative check; the guest build below verifies actual support.
  if (component && !runCapture(cmd, ['build', '--help'], { cwd, env: buildEnv }).includes(target))
    throw Error(`${cmd} does not advertise ${target}; use --cjpm-sdk with the pinned host cjpm`);
  // Older published seed cjpm binaries (pre-v0.0.11) do not yet accept --cjc.
  // Probe compiled native binaries (ELF/Mach-O/PE) on disk; test scripts and wrappers keep --cjc.
  const isNativeBinary = buf => buf.length >= 4 && (
    (buf[0] === 0x7f && buf[1] === 0x45 && buf[2] === 0x4c && buf[3] === 0x46) || // ELF
    (buf[0] === 0x4d && buf[1] === 0x5a) || // PE/MZ
    (buf[0] === 0xcf && buf[1] === 0xfa && buf[2] === 0xed && buf[3] === 0xfe) || // Mach-O 64 LE
    (buf[0] === 0xfe && buf[1] === 0xed && buf[2] === 0xfa && buf[3] === 0xcf) || // Mach-O 64 BE
    (buf[0] === 0xca && buf[1] === 0xfe && buf[2] === 0xba && buf[3] === 0xbe)    // Mach-O universal
  );
  const cmdBuf = !component && fs.existsSync(cmd) ? fs.readFileSync(cmd) : null;
  const supportsCjc = !cmdBuf || !isNativeBinary(cmdBuf) || cmdBuf.includes('--cjc');
  const command = {
    cmd,
    // Each cjpm.toml owns its optimization level. --opt-level would override it for every package.
    args: ['build', ...(supportsCjc ? ['--cjc', cjc] : []), '--target-dir', targetDir, '--jobs', jobs,
      ...(cross ? ['--target', target] : []), ...args],
    opts: { cwd, env: buildEnv },
  };
  return {
    command, prefix, release, targetDir,
    run: (...extra) => run(cmd, [...command.args, ...extra], command.opts),
  };
}
