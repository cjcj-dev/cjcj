#!/usr/bin/env node
import crypto from 'node:crypto';
import fs from 'node:fs';
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import path from 'node:path';
import os from 'node:os';
import {
  appendGithubEnv,
  appendGithubPath,
  copyTree,
  ensureDir,
  extractArchive,
  loadPins,
  main,
  overlayDarwinStdTuple,
  parseCliArgs,
  rmrf,
  run,
  runCapture,
  tar,
  withDarwinWorkSdk,
  zstdPackCommand,
  zstdSupported,
} from './common.mjs';
import { HOST_TRIPLES } from './compiler/link-options.mjs';
import { jobs } from './lib/budget.mjs';
import {
  checkDarwinSignature,
  darwinClangArgs,
  darwinCrossConfig,
  darwinLinkerFlags,
  darwinLlvmVersion,
  darwinTools,
} from './lib/darwin-cross.mjs';
import { downloadFile, gitFetchCommit } from './lib/download.mjs';
import { cleanSdkEnvironment, pathEnvironment, resolveHostPython } from './lib/environment.mjs';
import { checkDarwinArch, checkDarwinX64, darwinOnLinux, darwinX64OnArm, sdkPlatform, winX64OnLinux } from './lib/platforms.mjs';

const { toolchains, hostSdk, crossSdks, repos: pinnedRepos } = loadPins();
// Before the first pin, opt in with --repos cjcjLibs --override cjcjLibs=<commit>.
const repos = {
  cjcjLibs: { url: 'https://github.com/cjcj-dev/cjcj-libs.git' },
  ...pinnedRepos,
};

export function cjbindCacheRef(platform, pins = { toolchains, hostSdk }) {
  const { cjbind } = pins.toolchains;
  if (platform === 'darwin-x64')
    return `${cjbind['darwin-x64-source'].sha}-${pins.hostSdk.platforms[platform].sha256}-${pins.hostSdk.platforms['darwin-arm64'].sha256}`;
  return cjbind[platform].sha256;
}

async function unpack(pin, dir, strip = false) {
  const file = path.join(dir + '.downloads', path.basename(new URL(pin.url).pathname));
  await downloadFile(pin.url, file, pin);
  extractArchive(file, dir, strip ? ['--strip-components=1'] : []);
  return file;
}

// The driver uses 1.217 for encoding. Only the finished P3 component needs an
// async-aware validator. Keep both host tools out of the Linux guest archives.
export async function installWasmTools(sdk, platform, work, { p3 = false } = {}) {
  const key = p3 ? 'wasmToolsP3' : 'wasmTools';
  const pin = crossSdks.wasip2[key][platform.key];
  const stage = path.join(work, key);
  await unpack(pin, stage, true);
  const dir = path.join(sdk, 'tools/wasm', p3 ? 'p3' : '');
  const name = 'wasm-tools' + platform.exe;
  const file = path.join(dir, name);
  copyTree(path.join(stage, name), file);
  for (const license of fs.readdirSync(stage).filter(name => name.startsWith('LICENSE-')))
    copyTree(path.join(stage, license), path.join(dir, license));
  if (!platform.exe) fs.chmodSync(file, 0o755);
  // Upstream arm64 images are signed. Preserve their bytes after extraction.
  if (platform.key === 'darwin-arm64') {
    const tools = darwinOnLinux(platform)
      ? darwinTools(darwinLlvmVersion(v => fs.existsSync(darwinTools(v).otool)))
      : { otool: 'otool', lipo: 'lipo' };
    checkDarwinArch(file, 'arm64', { thin: true, lipo: tools.lipo });
    checkDarwinSignature(file, { appleArch: 'arm64', otool: tools.otool });
  }
}

export const ROSETTA_INSTALL_ATTEMPTS = 3;
const sleepSync = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

// softwareupdate downloads Rosetta from Apple's CDN, which fails transiently on hosted runners.
// Retry a bounded number of times with linear backoff, then surface the last error.
export function installRosetta({
  exec = run,
  attempts = ROSETTA_INSTALL_ATTEMPTS,
  backoffMs = (attempt) => 15_000 * attempt,
  sleep = sleepSync,
  log = console.error,
} = {}) {
  for (let attempt = 1; ; attempt++) {
    try {
      exec('softwareupdate', ['--install-rosetta', '--agree-to-license']);
      return attempt;
    } catch (error) {
      if (attempt >= attempts) throw error;
      const delay = backoffMs(attempt);
      log(`softwareupdate --install-rosetta failed (attempt ${attempt}/${attempts}), retrying in ${delay / 1000}s: ${error.message}`);
      sleep(delay);
    }
  }
}

export function ensureRosetta(platform) {
  if (process.platform !== 'darwin' || !darwinX64OnArm(platform)) return;
  const probe = () => run('arch', ['-x86_64', '/usr/bin/true']);
  try {
    probe();
  } catch {
    installRosetta();
    probe();
  }
}
const LINUX_APT_RETRIES = [
  '-o',
  'Acquire::Retries=3',
  '-o',
  'Acquire::http::Timeout=30',
  '-o',
  'Acquire::https::Timeout=30',
];

export function linuxDepsForMode(mode, isUbuntu22) {
  const tinfo = isUbuntu22 ? ['libtinfo5'] : ['libtinfo6'];
  const ncurses = isUbuntu22 ? ['libncurses5-dev'] : ['libncurses-dev'];
  if (mode === 'ci') {
    return [
      'clang',
      'lld',
      'binutils',
      'coreutils',
      'patchelf',
      'mingw-w64-x86-64-dev',
      ...tinfo,
    ];
  }
  if (mode === 'cross') {
    return [
      'cmake',
      'ninja-build',
      'make',
      'clang',
      'lld',
      'patchelf',
      'binutils',
      'coreutils',
      ...tinfo,
    ];
  }
  if (mode === 'prepare') {
    return [
      'clang',
      'clang-15',
      'libclang-15-dev',
      'lld',
      'cmake',
      'ninja-build',
      'make',
      'coreutils',
      'swig',
      'libedit-dev',
      'libffi-dev',
      'zlib1g-dev',
      'libssl-dev',
      'python3-dev',
      'gdb',
      'patchelf',
      'binutils',
      ...tinfo,
      ...ncurses,
    ];
  }
  // Lean full mode for release stage2/core/extras: excludes legacy unrelated packages
  // (openmpi, X11/cups, nfs-common, vim, lldb, rpm, gdb, etc.) that bloated apt-get.
  return [
    'clang',
    'clang-15',
    'lld',
    'cmake',
    'ninja-build',
    'make',
    'coreutils',
    'patchelf',
    'binutils',
    'build-essential',
    'zlib1g-dev',
    'libssl-dev',
    'libcurl4-openssl-dev',
    'python3-dev',
    // Linux SDK smoke runs the MinGW constructor regression alongside the POSIX checks.
    'mingw-w64-x86-64-dev',
    ...tinfo,
    ...ncurses,
  ];
}

export function resolveAptMirrorUri(url, readMirrorFile = (file) => fs.readFileSync(file, 'utf8')) {
  const mirrorPrefix = 'mirror+file:';
  if (!url.startsWith(mirrorPrefix)) return url;
  const rest = url.slice(mirrorPrefix.length);
  const split = rest.indexOf('/pool/');
  if (split <= 0) return null;
  const mirrorFile = rest.slice(0, split);
  const relPath = rest.slice(split);
  try {
    const first = readMirrorFile(mirrorFile)
      .split(/\r?\n/)
      .map((line) => line.trim())
      .find((line) => /^https?:\/\//i.test(line));
    if (!first) return null;
    const base = first.split(/\s+/)[0].replace(/\/+$/, '');
    return `${base}${relPath}`;
  } catch {
    return null;
  }
}

export function parseAptPrintUris(stdout, readMirrorFile) {
  const entries = [];
  for (const line of String(stdout || '').split(/\r?\n/)) {
    const match = /^'([^']+)'\s+(\S+)\s+\d+\s+/.exec(line.trim());
    if (!match) continue;
    const resolved = resolveAptMirrorUri(match[1], readMirrorFile);
    if (resolved && /^https?:\/\//i.test(resolved)) {
      entries.push({ url: resolved, file: match[2] });
    }
  }
  return entries;
}

function commandExists(name) {
  const pathEnv = process.env.PATH || '';
  for (const dir of pathEnv.split(path.delimiter).filter(Boolean)) {
    const full = path.join(dir, name);
    try {
      fs.accessSync(full, fs.constants.X_OK);
      return true;
    } catch {}
  }
  return false;
}

function prefetchAptPackagesWithAria2(packages) {
  if (!commandExists('aria2c')) return;
  try {
    const raw = runCapture('apt-get', [
      'install',
      '-y',
      '--no-install-recommends',
      '--print-uris',
      ...packages,
    ]);
    const uris = parseAptPrintUris(raw);
    if (!uris.length) return;
    const listFile = path.join(os.tmpdir(), `cjcj-apt-uris-${process.pid}.txt`);
    const body = uris.map(({ url, file }) => `${url}\n  out=${file}\n`).join('');
    fs.writeFileSync(listFile, body);
    try {
      run('sudo', [
        'aria2c',
        '-j', '16',
        '-x', '4',
        '-s', '4',
        '--min-split-size=1M',
        '--connect-timeout=15',
        '--timeout=30',
        '--max-tries=3',
        '--auto-file-renaming=false',
        '--allow-overwrite=true',
        '--summary-interval=0',
        '--console-log-level=warn',
        '-d', '/var/cache/apt/archives',
        '-i', listFile,
      ]);
    } finally {
      fs.rmSync(listFile, { force: true });
    }
  } catch (error) {
    console.warn(`[deps] aria2c parallel prefetch fell back to apt-get: ${error.message}`);
  }
}

export function darwinDepsForMode(mode, arch) {
  if (mode === 'prepare') {
    return [
      'ninja',
      'llvm@16',
      'openssl@3',
      'bison',
      'googletest',
      'gnu-tar',
      'swig',
      'coreutils',
      ...(arch === 'x64' ? ['uv'] : []),
    ];
  }
  // Release, cross-std and CI jobs consume the prepared LLVM/cjbind artifacts and do not
  // need Homebrew's 1.4 GiB llvm@16 bottle, bison, googletest, swig or uv.
  return ['ninja', 'openssl@3', 'gnu-tar', 'coreutils'];
}

function darwinCrossPackages() {
  const packages = (v) => ['clang-' + v, 'lld-' + v, 'llvm-' + v];
  const version = darwinLlvmVersion((v) =>
    spawnSync('apt-get', ['-s', 'install', '--no-install-recommends', ...packages(v)],
      { stdio: 'ignore' }).status === 0);
  console.log('Darwin cross build using LLVM ' + version);
  return { version, packages: [...packages(version), 'zstd', 'build-essential', 'cmake',
    'ninja-build', 'swig', 'python3-dev', 'libssl-dev', 'zlib1g-dev', 'libedit-dev', 'libffi-dev'] };
}

async function installDarwinSigner() {
  const dir = path.join(process.env.RUNNER_TEMP || os.tmpdir(), 'apple-codesign-0.29.0');
  await unpack({
    url: 'https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign/0.29.0/apple-codesign-0.29.0-x86_64-unknown-linux-musl.tar.gz',
    sha256: 'dbe85cedd8ee4217b64e9a0e4c2aef92ab8bcaaa41f20bde99781ff02e600002',
  }, dir, true);
  run(path.join(dir, 'rcodesign'), ['--version']);
  appendGithubPath(dir);
}

/** Linux jobs that produce Mach-O: Darwin hosts, and the iOS targets named by `deps --target`. */
export const needsDarwinCrossTools = (platform, targets = '') =>
  darwinOnLinux(platform) ||
  (platform.os === 'linux' && String(targets).split(',').some((target) => target.startsWith('ios-')));

/** Prepare replaces the native package list; other modes also run Linux compilers and tools. */
export function darwinCrossDepsForMode(mode, isUbuntu22, darwinPackages) {
  if (mode === 'prepare') return darwinPackages;
  return [...new Set([...linuxDepsForMode(mode, isUbuntu22), ...darwinPackages])];
}

// Host tools of a Linux-hosted Windows build. llvm-mingw itself comes from `windows-cross-toolchain`.
const windowsCrossPackages = [
  'clang', 'lld', 'cmake', 'ninja-build', 'make', 'coreutils', 'binutils', 'build-essential',
  'swig', 'unzip', 'python3-dev',
];

/** Prepare replaces the native package list; other modes also run Linux compilers and tools. */
export function windowsCrossDepsForMode(mode, isUbuntu22) {
  if (mode === 'prepare') return [...windowsCrossPackages];
  return [...new Set([...linuxDepsForMode(mode, isUbuntu22), ...windowsCrossPackages])];
}

async function deps(platform, mode, targets) {
  if (!['full', 'prepare', 'cross', 'ci'].includes(mode))
    throw Error('expected prepare, full, cross, or ci');
  const cross = needsDarwinCrossTools(platform, targets);
  const windowsCross = winX64OnLinux(platform);
  if (platform.os === 'linux' || cross || windowsCross) {
    const old = /^VERSION_ID="?22\.04"?$/m.test(fs.readFileSync('/etc/os-release', 'utf8'));
    run('sudo', ['apt-get', 'update', '-qq', ...LINUX_APT_RETRIES]);
    const darwin = cross ? darwinCrossPackages() : null;
    const packages = darwin ? darwinCrossDepsForMode(mode, old, darwin.packages)
      : windowsCross ? windowsCrossDepsForMode(mode, old) : linuxDepsForMode(mode, old);
    const installer = commandExists('apt-fast') ? 'apt-fast' : 'apt-get';
    if (installer === 'apt-get') prefetchAptPackagesWithAria2(packages);
    run('sudo', [
      'env',
      'DEBIAN_FRONTEND=noninteractive',
      installer,
      'install',
      '-y',
      '--no-install-recommends',
      ...LINUX_APT_RETRIES,
      ...packages,
    ]);
    if (darwin) {
      for (const tool of Object.values(darwinTools(darwin.version))) fs.accessSync(tool, fs.constants.X_OK);
      await installDarwinSigner();
    }
  } else if (platform.os === 'darwin') {
    const pkgs = darwinDepsForMode(mode, platform.arch);
    const pyDeps = runCapture('brew', ['deps', '--formula', '--union', ...pkgs])
      .split(/\s+/)
      .filter((formula) => /^python@\d+\.\d+$/.test(formula));
    run('brew', ['install', '--skip-link', ...new Set(['python@3.11', ...pyDeps])]);
    run('brew', ['install', ...pkgs]);
    appendGithubPath(runCapture('brew', ['--prefix', 'python@3.11']).trim() + '/libexec/bin');
    const dir = path.join(
      process.env.RUNNER_TEMP || os.tmpdir(),
      'cmake-' + toolchains.cmakeMacos.version,
    );
    await unpack(toolchains.cmakeMacos, dir, true);
    appendGithubPath(path.join(dir, 'CMake.app/Contents/bin'));
  } else {
    if (!runCapture('git', ['--version']).includes('.windows.'))
      throw Error('Git for Windows is required');
    for (const tool of ['cmake', 'ninja', 'clang']) run(tool, ['--version']);
  }
}
async function mingw(out) {
  const pin = toolchains.linuxCrossMingw;
  const src = out + '.src';
  const target = out + '/x86_64-w64-mingw32';
  await unpack(pin, src, true);
  gitFetchCommit(pin.llvmProjectUrl, pin.llvmProjectSha, src + '/llvm-project');
  run('git', ['clone', '--depth=1', pin.mingwW64Url, src + '/mingw-w64']);
  const env = { ...pathEnvironment(), TOOLCHAIN_ARCHS: 'x86_64', MAKEFLAGS: '-j' + jobs };
  for (const [script, ...args] of [
    ['build-llvm', '--disable-lldb'],
    ['strip-llvm'],
    ['install-wrappers'],
    ['build-mingw-w64', '--with-default-msvcrt=msvcrt'],
    ['build-mingw-w64-tools'],
    ['build-compiler-rt'],
    ['build-libcxx'],
    ['build-mingw-w64-libraries'],
  ]) {
    run('./' + script + '.sh', [out, ...args], {
      cwd: src,
      env: script === 'build-llvm' ? { ...env, LLVM_CMAKEFLAGS: '-DLLVM_USE_LINKER=lld' } : env,
    });
  }
  for (const lib of ['libssp', 'libssp_nonshared'])
    if (!fs.existsSync(target + '/lib/' + lib + '.a'))
      copyTree(target + '/lib/libmingwex.a', target + '/lib/' + lib + '.a');
  const ssl = out + '.openssl';
  await unpack({ url: pin.opensslUrl }, ssl, true);
  const opts = { cwd: ssl, env: { ...env, PATH: out + '/bin:' + env.PATH } };
  run(
    './Configure',
    ['mingw64', '--prefix=' + target, '--cross-compile-prefix=x86_64-w64-mingw32-', '--libdir=lib'],
    opts,
  );
  run('make', ['-j' + jobs], opts);
  run('make', ['install'], opts);
  appendGithubEnv('MINGW_PATH', out);
}
// stdx records the install names of these dylibs, so they must be where users have them:
// Homebrew's keg, which a native Darwin build links too. DESTDIR keeps the prefix off this host.
export function darwinOpensslPlan(platform, config, stage) {
  const brew = platform.arch === 'arm64' ? '/opt/homebrew' : '/usr/local';
  const prefix = brew + '/opt/openssl@3';
  return {
    installed: stage + prefix,
    configure: [
      platform.arch === 'arm64' ? 'darwin64-arm64-cc' : 'darwin64-x86_64-cc',
      'shared',
      'no-tests',
      '--prefix=' + prefix,
      '--openssldir=' + brew + '/etc/openssl@3',
      '--libdir=lib',
      'CC=' + [config.cc, ...darwinClangArgs(config)].join(' '),
      'AR=' + config.ar,
      'RANLIB=' + config.ranlib,
      'LDFLAGS=' + darwinLinkerFlags(config),
    ],
    // Only libraries and headers: the openssl program and the docs are not used.
    make: [['-j' + jobs, 'build_libs'], ['install_dev', 'DESTDIR=' + stage]],
  };
}

async function darwinOpenssl(platform, out) {
  if (!darwinOnLinux(platform)) throw Error('darwin-openssl needs a Linux host and a Darwin --platform');
  const config = darwinCrossConfig(platform, out + '.work');
  const src = out + '.src';
  const stage = out + '.stage';
  await unpack({ url: toolchains.linuxCrossMingw.opensslUrl }, src, true);
  rmrf(stage);
  const { configure, installed, make } = darwinOpensslPlan(platform, config, stage);
  const env = pathEnvironment();
  for (const key of ['CC', 'CXX', 'AR', 'RANLIB', 'CFLAGS', 'LDFLAGS', 'CROSS_COMPILE']) delete env[key];
  const opts = { cwd: src, env };
  run('./Configure', configure, opts);
  for (const args of make) run('make', args, opts);
  for (const dir of ['include', 'lib']) copyTree(path.join(installed, dir), path.join(out, dir));
  for (const name of ['libcrypto.3.dylib', 'libssl.3.dylib']) {
    const file = path.join(out, 'lib', name);
    checkDarwinArch(file, config.appleArch, { thin: true, lipo: config.lipo });
    checkDarwinSignature(file, config);
  }
  appendGithubEnv('CJCJ_NATIVE_OPENSSL_LIB', path.join(out, 'lib'));
}
async function staticLibs(out) {
  const pin = toolchains.staticLibs;
  const ncursesDir = out + '/ncurses-' + pin.ncursesVersion;
  const libeditTarball = out + '/' + pin.libeditTarball;
  const cc = [process.env.CMAKE_C_COMPILER_LAUNCHER, 'clang'].filter(Boolean).join(' ');
  for (const [url, cwd, args, extra, install] of [
    [
      pin.ncursesUrl,
      ncursesDir + '.src',
      [
        '--prefix=/usr',
        '--libdir=/usr/lib',
        '--with-termlib',
        '--with-terminfo-dirs=/etc/terminfo:/lib/terminfo:/usr/share/terminfo',
        '--disable-widec',
        '--disable-overwrite',
        '--disable-root-environ',
      ],
      {
        CFLAGS: '-fPIC -fstack-protector-strong -Wl,-z,relro,-z,now,-z,noexecstack',
        CXXFLAGS: '-fstack-protector-strong -Wl,-z,relro,-z,now,-z,noexecstack',
        CXX: [process.env.CMAKE_CXX_COMPILER_LAUNCHER, 'clang++'].filter(Boolean).join(' '),
      },
      ['DESTDIR=' + ncursesDir],
    ],
    [
      pin.libeditUrl,
      libeditTarball + '.src',
      ['--with-pic', '--enable-shared=no', '--prefix=' + libeditTarball],
      {
        CPPFLAGS: '-I' + ncursesDir + '/usr/include -I' + ncursesDir + '/usr/include/ncurses',
        LDFLAGS: '-L' + ncursesDir + '/usr/lib',
      },
      [],
    ],
  ]) {
    await unpack({ url }, cwd, true);
    const opts = { cwd, env: { ...process.env, CC: cc, ...extra } };
    run('./configure', args, opts);
    run('make', ['-j' + jobs], opts);
    run('make', ['install', ...install], opts);
  }
  appendGithubEnv(
    'CMAKE_PREFIX_PATH',
    [libeditTarball, ncursesDir + '/usr', process.env.CMAKE_PREFIX_PATH].filter(Boolean).join(':'),
  );
}
async function crossSdk(kind, out, sdk) {
  if (kind === 'wasip2') {
    const { setupWasiP2 } = await import('./wasip2/setup.mjs');
    return setupWasiP2(out, sdk, unpack);
  }
  if (kind === 'mingw') return mingw(out);
  if (kind === 'wasi') {
    await unpack(crossSdks.wasiSysroot, out);
    fs.accessSync(out + '/wasi-sysroot/lib/wasm32-wasi/libc.a');
    appendGithubEnv('CJCJ_WASI_SYSROOT', out + '/wasi-sysroot');
  } else if (kind === 'android-ndk') {
    const home = process.env.ANDROID_HOME;
    const ver = crossSdks.androidNdk.version;
    const manager = path.join(home, 'cmdline-tools/latest/bin/sdkmanager');
    if (process.platform === 'win32')
      run(
        process.env.ComSpec || 'cmd.exe',
        ['/d', '/s', '/c', '""' + manager + '.bat" "ndk;' + ver + '""'],
        { windowsVerbatimArguments: true },
      );
    else run(manager, ['ndk;' + ver]);
    appendGithubEnv('ANDROID_NDK_ROOT', path.join(home, 'ndk', ver));
  } else if (kind === 'xcode-ios') {
    const dev = '/Applications/Xcode.app/Contents/Developer';
    run('sudo', ['xcode-select', '--switch', dev]);
    appendGithubEnv('DEVELOPER_DIR', dev);
  } else if (kind === 'ohos') {
    const host = process.platform === 'win32' ? 'windows' : process.platform;
    const pin = crossSdks.ohos[host];
    const archive = path.join(out, pin.archive);
    await downloadFile(pin.url, archive, pin);
    run(await resolveHostPython(), ['-I', '-c', ohosExtract, archive, out, host]);
    const sdk = path.join(out, 'sdk');
    run(path.join(sdk, 'native/llvm/bin/clang' + sdkPlatform().exe), ['--version']);
    appendGithubEnv('OHOS_SDK_HOME', sdk);
  } else throw Error('unknown cross SDK ' + kind);
}
/** Content hash over sorted relative paths and file bytes (portable across hosts). */
export function treeHash(root, rels) {
  const hash = crypto.createHash('sha256');
  const walk = (rel) => {
    const abs = path.join(root, rel);
    if (!fs.existsSync(abs)) return hash.update('missing:' + rel + '\0');
    const stat = fs.statSync(abs);
    if (stat.isDirectory()) {
      for (const name of fs.readdirSync(abs).sort()) walk(rel === '.' ? name : rel + '/' + name);
      return;
    }
    hash.update('file:' + rel + '\0');
    hash.update(fs.readFileSync(abs));
  };
  for (const rel of rels) walk(rel);
  return hash.digest('hex').slice(0, 32);
}

const appleSdks = { macosx: 'MacOSX.sdk', iphoneos: 'iPhoneOS.sdk', iphonesimulator: 'iPhoneSimulator.sdk' };

const appleCompilerRt = ['libclang_rt.osx.a', 'libclang_rt.ios.a', 'libclang_rt.iossim.a'];

function packAppleSdks(dir) {
  ensureDir(dir);
  const stage = fs.mkdtempSync(path.join(dir, 'stage-'));
  const versions = {};
  const excludes = ['/usr/lib/swift', '/usr/share', '/usr/bin', '/usr/libexec',
    '*.swiftmodule', '*.swiftinterface', '*.swiftdoc', '*.abi.json', '*.docc',
    'Documentation', '**/Resources/*'];
  try {
    for (const [sdk, name] of Object.entries(appleSdks)) {
      const root = fs.realpathSync(runCapture('xcrun', ['--sdk', sdk, '--show-sdk-path']).trim());
      const { Version } = JSON.parse(fs.readFileSync(path.join(root, 'SDKSettings.json'), 'utf8'));
      if (!/^\d+(\.\d+)*$/.test(Version)) throw Error('invalid SDK version for ' + sdk);
      versions[sdk] = String(Version);
      // Follow the SDK alias itself but preserve relative framework symlinks inside it.
      run('rsync', ['-a', '--include=SDKSettings.*', ...excludes.map((p) => '--exclude=' + p),
        root + '/', path.join(stage, name) + '/']);
    }
    // No Linux package has Xcode's builtins, which macOS links and every iOS std dylib need.
    const builtins = path.join(runCapture('xcrun', ['clang', '-print-resource-dir']).trim(), 'lib/darwin');
    const missing = appleCompilerRt.filter((name) => !fs.existsSync(path.join(builtins, name)));
    if (missing.length) throw Error('Xcode has no compiler-rt in ' + builtins + ': ' + missing.join(', '));
    for (const name of appleCompilerRt) copyTree(path.join(builtins, name), path.join(stage, 'compiler-rt', name));
    fs.writeFileSync(path.join(stage, 'sdk-versions.json'), JSON.stringify(versions, null, 2) + '\n');
    const archive = path.join(stage, 'apple-sdks.tar');
    run('tar', ['--no-xattrs', '--no-mac-metadata', '-cf', archive, '-C', stage,
      'compiler-rt', 'sdk-versions.json', ...Object.values(appleSdks)], { env: { ...process.env, COPYFILE_DISABLE: '1' } });
    run('zstd', ['-T0', '-9', archive]);
    fs.renameSync(archive + '.zst', path.join(dir, 'apple-sdks.tar.zst'));
    fs.copyFileSync(path.join(stage, 'sdk-versions.json'), path.join(dir, 'sdk-versions.json'));
  } finally {
    rmrf(stage);
  }
}

function unpackAppleSdks(dir) {
  for (const name of [...Object.values(appleSdks), 'compiler-rt', 'sdk-versions.json']) rmrf(path.join(dir, name));
  extractArchive(path.join(dir, 'apple-sdks.tar.zst'), dir);
  const versions = JSON.parse(fs.readFileSync(path.join(dir, 'sdk-versions.json'), 'utf8'));
  for (const [sdk, name] of Object.entries(appleSdks)) {
    if (!/^\d+(\.\d+)*$/.test(versions[sdk])) throw Error('invalid cached SDK version for ' + sdk);
    fs.accessSync(path.join(dir, name, 'SDKSettings.json'));
  }
  const missing = appleCompilerRt.filter((name) => !fs.existsSync(path.join(dir, 'compiler-rt', name)));
  if (missing.length)
    throw Error('The Apple SDK archive has no compiler-rt: ' + missing.join(', ') +
      '. Delete its cache entry or change the cache key, then pack it again');
  appendGithubEnv('MACOS_SDK_ROOT', path.join(dir, appleSdks.macosx));
  appendGithubEnv('MACOS_SDK_VERSION', versions.macosx);
}

// From https://nodejs.org/dist/v24.22.1/SHASUMS256.txt; toolchains.nodeDarwinArm64Sha256 overrides it.
const nodeDarwinArm64 = { '24.22.1': '89c682593d76cd44233fa53b1563264e7de9cbb189cad169135c5b4fadfbc0a7' };

export const darwinNodeSha256 = (arch, pins = toolchains) =>
  arch === 'arm64' ? pins.nodeDarwinArm64Sha256 || nodeDarwinArm64[pins.node] : pins.nodeDarwinX64Sha256;

// Ubuntu installs only versioned names such as llvm-lipo-19.
function hostLipo() {
  if (process.platform !== 'linux') return undefined;
  return darwinTools(darwinLlvmVersion((v) => fs.existsSync(darwinTools(v).lipo))).lipo;
}

// Canonical checkout directory under `--out` for each pinned repo.
// `cjcjRuntime` checks out to `cjcj-runtime` so CJCJ_RUNTIME_DIR matches
// CjcjSelfhost.cmake's relative layout (`../../cjcj-runtime`).
export const REPO_CHECKOUT_DIRS = Object.freeze({
  cjcjRuntime: 'cjcj-runtime',
  cjcjLibs: 'cjcj-libs',
});

export function repoCheckoutDir(out, name) {
  return path.join(out, REPO_CHECKOUT_DIRS[name] || name);
}

async function setup(options) {
  const [sub, dest] = options._;
  const platform = sdkPlatform(options.platform);
  if (sub === 'apple-sdks') return packAppleSdks(path.resolve(options.dir || '.apple-sdks'));
  if (sub === 'unpack-apple-sdks') return unpackAppleSdks(path.resolve(options.dir || '.apple-sdks'));
  if (sub === 'pack') {
    const windows = options['windows-overlay'];
    const overlay = windows || options['linux-overlay'];
    const tuple = sdkPlatform(windows ? 'windows-x64' : 'linux-x64').tuple;
    let members = overlay
      ? ['modules/', 'lib/', 'runtime/lib/'].map((dir) => dir + tuple)
      : ['.'];
    if (options['extras-overlay'] || options['extras-stdx-overlay'] || options['extras-tools-overlay']) {
      // Only the outputs build-extras.mjs adds on top of a host SDK: never bin/cjc or std.
      const { javaInteropFiles } = await import('./extras/components.mjs');
      const candidates = options['extras-tools-overlay']
        ? ['tools']
        : options['extras-stdx-overlay']
          ? ['stdx', ...javaInteropFiles(platform.tuple)]
          : ['stdx', 'tools', ...javaInteropFiles(platform.tuple)];
      members = candidates.filter((m) =>
        fs.existsSync(path.join(options.dir, m)),
      );
      if (!members.length) throw Error('no extras overlay outputs under ' + options.dir);
    }
    if (windows) members.push('lib/libstdFFI.dll', 'lib/libstdFFI.dll.a');
    // -h follows links on both GNU tar and the Windows system bsdtar.
    // --format=pax preserves sub-second mtimes for incremental cache archives.
    // --zstd compresses under the same name; extractArchive recognises it by content.
    const args = [
      ...(options.pax ? ['--format=pax'] : []),
      ...(overlay || options.dereference ? ['-h'] : []),
    ];
    const contents = ['-C', options.dir, ...members];
    if (options.zstd && zstdSupported())
      return run(...zstdPackCommand(options.archive, [...args, ...contents]));
    return run(tar(), [...args, '-cf', options.archive, ...contents]);
  }
  if (sub === 'unpack') return extractArchive(options.archive, options.dir);
  if (sub === 'tree-hash') return console.log(treeHash(options.dir, String(options.paths || '.').split(',')));
  if (sub === 'swap') {
    const file = '/mnt/cjcj-bootstrap.swap';
    if (runCapture('swapon', ['--noheadings', '--show=NAME']).trim().split(/\s+/).includes(file))
      return;
    run('sudo', ['fallocate', '-l', '12G', file]);
    run('sudo', ['chmod', '600', file]);
    run('sudo', ['mkswap', file]);
    run('sudo', ['swapon', file]);
    return;
  }
  if (sub === 'rosetta') return ensureRosetta(platform);
  if (sub === 'deps') return deps(platform, options.mode || 'full', options.target);
  if (sub === 'cjbind-ref') return console.log(cjbindCacheRef(platform.key));
  if (sub === 'verify-native-base') {
    const { verifyNativeBaseRefs } = await import('./ci/artifacts.mjs');
    verifyNativeBaseRefs({ baseDir: options.base });
    return;
  }
  const out = path.resolve(options.out || dest);
  ensureDir(out);
  if (sub === 'sources') {
    const overrides = Object.fromEntries((options.override || []).map((pair) => pair.split('=')));
    const keys = [...new Set(options.repos.split(','))];
    for (const name of keys) {
      if (!Object.hasOwn(repos, name)) throw Error('unknown repo ' + name);
      if (!repos[name].sha && !overrides[name])
        throw Error(`${name} is not pinned yet. Supply --override ${name}=<40-hex commit>`);
    }
    for (const name of Object.keys(overrides))
      if (!keys.includes(name)) throw Error('unused source override ' + name);
    // Each checkout owns a distinct directory. Keep the synchronous Git retry
    // and Windows sparse checkout logic in the single-repo command.
    if (options.parallel && keys.length > 1) {
      let failure;
      async function fetchNext() {
        while (!failure && keys.length) {
          const name = keys.shift();
          const args = [process.argv[1], 'sources', '--out', out, '--repos', name];
          if (overrides[name]) args.push('--override', `${name}=${overrides[name]}`);
          try {
            const child = spawn(process.execPath, args, { stdio: 'inherit' });
            const [code, signal] = await once(child, 'close');
            if (code !== 0) throw Error(`fetch ${name} failed (${signal ?? code})`);
          } catch (error) {
            failure ??= error;
          }
        }
      }
      await Promise.all([fetchNext(), fetchNext(), fetchNext()]);
      if (failure) throw failure;
      return;
    }
    for (const name of keys) {
      const pin = repos[name];
      if (!pin || typeof pin.url !== 'string' || !/^https?:\/\//.test(pin.url))
        throw Error(`invalid repo pin url for ${name}: ${pin?.url}`);
      gitFetchCommit(pin.url, overrides[name] || pin.sha, repoCheckoutDir(out, name), {
        sparseNoZoneId: name === 'flatbuffers',
      });
    }
  } else if (sub === 'lombok') {
    const pin = toolchains.lombok;
    await downloadFile(pin.url, path.join(out, pin.file), pin);
  } else if (sub === 'host-sdk') {
    await unpack(hostSdk.platforms[platform.key], out, true);
    fs.accessSync(out + '/bin/cjc' + platform.exe);
  } else if (sub === 'windows-toolchain') {
    await unpack(toolchains.windowsLlvmMingw, out, true);
    for (const file of [
      'bin/clang.exe',
      'bin/clang++.exe',
      'bin/llvm-readobj.exe',
      'x86_64-w64-mingw32/bin/libc++.dll',
      'x86_64-w64-mingw32/bin/libunwind.dll',
      'x86_64-w64-mingw32/lib/libc++.dll.a',
      'x86_64-w64-mingw32/lib/libunwind.dll.a',
    ])
      fs.accessSync(path.join(out, file));
    appendGithubEnv('CJCJ_WINDOWS_TOOLCHAIN', out);
    appendGithubPath(path.join(out, 'bin'));
  } else if (sub === 'windows-cross-toolchain') {
    await unpack(toolchains.linuxWindowsLlvmMingw, out, true);
    for (const file of [
      'bin/x86_64-w64-mingw32-clang',
      'bin/x86_64-w64-mingw32-clang++',
      'bin/x86_64-w64-mingw32-gcc',
      'bin/x86_64-w64-mingw32-g++',
      'bin/llvm-readobj',
      'bin/llvm-ar',
      'bin/llvm-ranlib',
      'bin/llvm-objcopy',
      'x86_64-w64-mingw32/bin/libc++.dll',
      'x86_64-w64-mingw32/bin/libunwind.dll',
      'x86_64-w64-mingw32/lib/libc++.dll.a',
      'x86_64-w64-mingw32/lib/libunwind.dll.a',
    ])
      fs.accessSync(path.join(out, file));
    appendGithubEnv('CJCJ_WINDOWS_TOOLCHAIN', out);
    appendGithubPath(path.join(out, 'bin'));
  } else if (sub === 'cross-sdk') await crossSdk(options.kind, out, options.sdk);
  else if (sub === 'static-libs') await staticLibs(out);
  else if (sub === 'darwin-openssl') await darwinOpenssl(platform, out);
  else if (sub === 'darwin-x64-node' || sub === 'darwin-arm64-node') {
    const arch = sub.split('-')[1];
    const stem = 'node-v' + toolchains.node + '-darwin-' + arch;
    const archive = stem + '.tar.gz';
    const url = 'https://nodejs.org/dist/v' + toolchains.node + '/';
    const sha256 = darwinNodeSha256(arch);
    if (!/^[a-f0-9]{64}$/.test(sha256 || '')) throw Error('missing checksum for ' + archive);
    const file = path.join(out + '.downloads', archive);
    await downloadFile(url + archive, file, { sha256 });
    extractArchive(file, out, ['--strip-components=2', stem + '/bin/node']);
    checkDarwinArch(path.join(out, 'node'), arch === 'arm64' ? 'arm64' : 'x86_64', { thin: true, lipo: hostLipo() });
  } else if (sub === 'cjbind') {
    const file = path.join(out, 'cjbind' + platform.exe);
    if (platform.key === 'darwin-x64') {
      const pin = toolchains.cjbind['darwin-x64-source'];
      const src = out + '.src';
      gitFetchCommit(pin.url, pin.sha, src);
      const sdk = path.resolve(options['host-sdk']);
      const cross = darwinX64OnArm(platform);
      const triple = HOST_TRIPLES[platform.platform];
      function buildCjbind(buildSdk) {
        const opts = {
          cwd: src,
          env: cleanSdkEnvironment(buildSdk, cross ? 'darwin-arm64' : platform.key),
        };
        const uv = ['run', '--python', '3.13'];
        for (let attempt = 1; ; attempt++) {
          try {
            run('uv', [...uv, './scripts/download.py'], opts);
            break;
          } catch (err) {
            if (attempt >= 3) throw err;
            console.warn(`cjbind download.py attempt ${attempt} failed (${err.message}); retrying...`);
          }
        }
        run('uv', [
          ...uv, './scripts/cjpm.py', '--static', 'build', '--cfg_verbose', '-V',
          ...(cross ? ['--target', triple] : []),
        ], opts);
        const release = path.join(src, 'target', ...(cross ? [triple] : []), 'release/bin/cjbind_cli');
        copyTree(release, file);
        checkDarwinX64(file, { thin: true });
      }
      if (cross) {
        if (!options['build-sdk']) throw Error('darwin-x64 cjbind on Apple Silicon requires --build-sdk');
        await withDarwinWorkSdk(path.resolve(options['build-sdk']), out + '.arm64-', (buildSdk) => {
          overlayDarwinStdTuple(sdk, buildSdk, platform.tuple);
          buildCjbind(buildSdk);
        });
      } else buildCjbind(sdk);
    } else {
      const pin = toolchains.cjbind[platform.key];
      await downloadFile(pin.url, file, pin);
    }
    fs.chmodSync(file, 0o755);
  } else throw Error('unknown setup command ' + sub);
}

const ohosExtract = String.raw`import sys, os, shutil, stat, tarfile, zipfile
from pathlib import Path
archive, root = map(Path, sys.argv[1:3])
native_zip = root / 'native.zip'
wanted = sys.argv[3]
matches = []
with tarfile.open(archive, 'r|gz') as bundle:
    for member in bundle:
        name = Path(member.name).name
        if member.isfile() and name.startswith('native-') and name.endswith('.zip') and wanted in name:
            matches.append(member.name)
            with bundle.extractfile(member) as source, native_zip.open('wb') as target:
                shutil.copyfileobj(source, target)
if len(matches) != 1:
    raise ValueError(f'expected one native {wanted} package, found {matches}')
print(f'OHOS_NATIVE_PACKAGE={matches[0]}', flush=True)
sdk = root / 'sdk'
sdk.mkdir(exist_ok=True)
links = {}
with zipfile.ZipFile(native_zip) as bundle:
    for item in bundle.infolist():
        destination = (sdk / item.filename).resolve()
        if not destination.is_relative_to(sdk.resolve()):
            raise ValueError(f'archive member escapes SDK: {item.filename}')
        mode = item.external_attr >> 16
        if stat.S_ISLNK(mode):
            links[destination] = (destination.parent / bundle.read(item).decode('utf-8')).resolve()
            continue
        bundle.extract(item, sdk)
        if mode and os.name != 'nt':
            destination.chmod(mode & 0o777)
# zipfile.extract writes Unix link payloads as ordinary text files (clang
# becomes the eight bytes "clang-15"). Materialize aliases as physical
# copies, including chains such as clang++ -> clang -> clang-15.
visiting = set()

def materialize(destination):
    if destination not in links:
        return
    if destination in visiting:
        raise ValueError(f'cyclic SDK alias: {destination}')
    visiting.add(destination)
    target = links[destination]
    if not target.is_relative_to(sdk.resolve()):
        raise ValueError(f'SDK alias escapes root: {destination} -> {target}')
    materialize(target)
    destination.parent.mkdir(parents=True, exist_ok=True)
    if target.is_dir():
        shutil.copytree(target, destination)
    else:
        shutil.copy2(target, destination)
    visiting.remove(destination)
    del links[destination]

for destination in list(links):
    materialize(destination)
`;
if (main(import.meta.url)) await setup(parseCliArgs());
