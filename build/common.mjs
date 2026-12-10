#!/usr/bin/env node
import fs from 'node:fs/promises';
import sync from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import childProcess from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { pipeline } from 'node:stream/promises';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';

export const repo = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
export const loadPins = () =>
  JSON.parse(sync.readFileSync(new URL('pins.json', import.meta.url), 'utf8'));
export const main = (url) =>
  process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(url);
export const jobs = String(os.availableParallelism());
export function parseCliArgs(argv = process.argv.slice(2)) {
  const opts = { _: [] };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (!arg.startsWith('--')) {
      opts._.push(arg);
      continue;
    }
    const [key, inline] = arg.slice(2).split(/=(.*)/s);
    const value = inline ?? (argv[i + 1] && !argv[i + 1].startsWith('--') ? argv[++i] : true);
    if (['override', 'cross-dir'].includes(key)) (opts[key] ??= []).push(value);
    else if (Object.hasOwn(opts, key)) throw Error('duplicate --' + key);
    else opts[key] = value;
  }
  return opts;
}
function execute(cmd, args, opts, capture) {
  const result = childProcess.spawnSync(cmd, args, {
    stdio: capture ? ['ignore', 'pipe', 'inherit'] : 'inherit',
    encoding: 'utf8',
    maxBuffer: 256 * 1024 * 1024,
    ...opts,
  });
  if (result.error) throw result.error;
  if (result.status !== 0)
    throw Error([cmd, ...args].join(' ') + ' exited ' + (result.signal || result.status));
  return result.stdout;
}
export const run = (cmd, args = [], opts = {}) => execute(cmd, args, opts, false);
export const runCapture = (cmd, args = [], opts = {}) => execute(cmd, args, opts, true);
export const ensureDir = (dir) => sync.mkdirSync(dir, { recursive: true });
export const rmrf = (dir) => {
  const st = sync.lstatSync(dir, { throwIfNoEntry: false });
  if (!st) return;
  if (st.isSymbolicLink()) sync.unlinkSync(dir);
  else sync.rmSync(dir, { recursive: true, force: true });
};
export function requireCompilerInclude(includeDir) {
  if (typeof includeDir !== 'string' || !includeDir)
    throw Error('--include requires a compiler include directory');
  const include = path.resolve(includeDir);
  const header = path.join(include, 'cangjie/CHIR/IR/AttributeInfo.h');
  const source = sync.readFileSync(header, 'utf8').replace(/\/\*[\s\S]*?\*\/|\/\/[^\n]*/g, ' ');
  if (!/\bclass\s+AttributeInfo\s*\{/.test(source))
    throw Error(
      `--include requires the C++ compiler header defining class AttributeInfo: ${header}; use the native compiler include directory`,
    );
  return include;
}
export function copyTree(src, dst, options = {}) {
  ensureDir(path.dirname(dst));
  sync.cpSync(src, dst, { recursive: true, force: true, verbatimSymlinks: true, ...options });
}
export function copySource(src, dst) {
  copyTree(src, dst, { filter: (file) => path.basename(file) !== '.git' });
}
export async function sha256File(file) {
  const hash = createHash('sha256');
  for await (const bytes of sync.createReadStream(file)) hash.update(bytes);
  return hash.digest('hex');
}
const retryableDownloadStatuses = new Set([408, 429, 500, 502, 503, 504]);
const retryBackoff = (attempt) => 2000 * 2 ** (attempt - 1);

function retryAfterDelay(header) {
  if (!header) return;
  const seconds = /^\d+$/.test(header);
  if (!seconds && !/^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)/i.test(header)) return;
  const ms = seconds ? Number(header) * 1000 : Date.parse(header) - Date.now();
  if (!Number.isNaN(ms)) return Math.max(1000, Math.min(120000, ms));
}

export async function downloadFile(
  url,
  dest,
  { size, sha256, fetchImpl = fetch, sleepImpl = delay, maxAttempts = 6 } = {},
) {
  const valid = async (file) =>
    (size == null || (await fs.stat(file)).size === size) &&
    (!sha256 || (await sha256File(file)) === sha256);
  if (sync.existsSync(dest) && (size != null || sha256) && (await valid(dest))) return dest;
  ensureDir(path.dirname(dest));
  const tmp = dest + '.part-' + randomUUID();
  for (let attempt = 1; ; attempt++) {
    let retry = true;
    let wait = retryBackoff(attempt);
    try {
      const res = await fetchImpl(url, {
        signal: AbortSignal.timeout(30 * 60 * 1000),
        headers: { 'User-Agent': 'cjcj-build/0.0.2' },
      });
      if (!res.ok) {
        retry = retryableDownloadStatuses.has(res.status);
        if (retry) wait = retryAfterDelay(res.headers.get('Retry-After')) ?? wait;
        await res.body?.cancel().catch(() => {});
        throw Error(url + ': HTTP ' + res.status);
      }
      await pipeline(res.body, sync.createWriteStream(tmp));
      if (!(await valid(tmp))) throw Error('size or sha256 mismatch: ' + url);
      await fs.rename(tmp, dest);
      return dest;
    } catch (error) {
      rmrf(tmp);
      if (!retry || attempt >= maxAttempts) throw error;
      await sleepImpl(wait);
    }
  }
}
export function tar() {
  if (process.platform === 'win32') return path.join(process.env.SystemRoot, 'System32', 'tar.exe');
  return process.platform === 'darwin' && childProcess.spawnSync('gtar', ['--version']).status === 0
    ? 'gtar'
    : 'tar';
}
export function extractArchive(archive, dest, args = []) {
  ensureDir(dest);
  run(tar(), ['-xf', archive, '-C', dest, ...args]);
}
export function extractSdkArchive(archive, dest) {
  extractArchive(archive, dest);
}
export function gitFetchCommit(url, sha, dest, { sparseNoZoneId = false } = {}) {
  if (!/^[0-9a-f]{40}$/.test(sha)) throw Error('expected full source commit: ' + sha);
  ensureDir(dest);
  const git = (...args) => run('git', ['-C', dest, ...args]);
  git('init', '-q');
  git('config', 'remote.origin.url', url);
  if (sparseNoZoneId && process.platform === 'win32') {
    git('config', 'core.sparseCheckout', 'true');
    sync.writeFileSync(path.join(dest, '.git/info/sparse-checkout'), '/*\n!*:Zone.Identifier\n');
  }
  for (let attempt = 1; ; attempt++) {
    try {
      git('-c', 'http.version=HTTP/1.1', 'fetch', '--depth=1', 'origin', sha);
      break;
    } catch (error) {
      if (attempt === 3) throw error;
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, retryBackoff(attempt));
    }
  }
  git(
    ...(sparseNoZoneId && process.platform === 'win32' ? ['-c', 'core.protectNTFS=false'] : []),
    'checkout',
    '--detach',
    'FETCH_HEAD',
  );
}
function github(file, value) {
  if (/[\r\n]/.test(value)) throw Error('multiline GitHub environment entry');
  if (process.env[file]) sync.appendFileSync(process.env[file], value + '\n');
}
export const appendGithubEnv = (key, value) => github('GITHUB_ENV', key + '=' + value);
export const appendGithubPath = (dir) => github('GITHUB_PATH', dir);
const hosts = [
  ['linux-x64', 'linux_x86_64', 'linux', 'x64', 'ubuntu-24.04'],
  ['linux-aarch64', 'linux_aarch64', 'linux', 'arm64', 'ubuntu-24.04-arm'],
  ['darwin-arm64', 'darwin_aarch64', 'darwin', 'arm64', 'macos-15'],
  ['darwin-x64', 'darwin_x86_64', 'darwin', 'x64', 'macos-15'],
  ['windows-x64', 'windows_x86_64', 'win32', 'x64', 'windows-2025'],
];
export const PLATFORMS = Object.fromEntries(
  hosts.map(([key, platform, os, arch, runner]) => [
    key,
    {
      key,
      platform,
      os,
      arch,
      runner,
      tuple: platform + '_cjnative',
      exe: os === 'win32' ? '.exe' : '',
      shared: { win32: '.dll', darwin: '.dylib', linux: '.so' }[os],
      loader: { win32: 'PATH', darwin: 'DYLD_FALLBACK_LIBRARY_PATH', linux: 'LD_LIBRARY_PATH' }[os],
      llvmDirectory: os === 'win32' ? 'bin' : 'lib',
      llvmLibrary: { win32: 'libLLVM-15.dll', darwin: 'libLLVM.dylib', linux: 'libLLVM-15.so' }[os],
      llvmFoundationLibrary: os === 'win32' ? 'libLLVM-Foundation-15.dll' : null,
      linker: os === 'darwin' ? 'ld64.lld' : 'ld.lld',
    },
  ]),
);
export function sdkPlatform(name) {
  const host = Object.values(PLATFORMS).find((platform) =>
    name
      ? platform.platform === name || platform.key === name
      : platform.os === process.platform && platform.arch === process.arch,
  );
  if (!host) throw Error('unsupported native platform: ' + name);
  return host;
}
export const crossTuples = {
  'windows-x64': 'windows_x86_64_cjnative',
  'android-aarch64': 'linux_android_aarch64_cjnative',
  'ios-aarch64': 'ios_aarch64_cjnative',
  'ios-simulator-aarch64': 'ios_simulator_aarch64_cjnative',
  'ios-simulator-x86_64': 'ios_simulator_x86_64_cjnative',
  'wasm32-wasi': 'wasm32_wasi_cjnative',
  'wasm32-js': 'wasm32_js_cjnative',
  'ohos-aarch64': 'linux_ohos_aarch64_cjnative',
  'ohos-x86_64': 'linux_ohos_x86_64_cjnative',
  'linux-x64': 'linux_x86_64_cjnative',
};
export const RELEASE_TARGETS = [
  ['linux-x64', 'linux-x64', 'windows-x64'],
  ['linux-arm64', 'linux-aarch64', 'windows-x64'],
  ['win32-x64', 'windows-x64'],
  ['darwin-arm64', 'darwin-arm64'],
  ['darwin-x64', 'darwin-x64'],
  ['linux-x64-android', 'linux-x64', 'android-aarch64'],
  ['darwin-arm64-android', 'darwin-arm64', 'android-aarch64'],
  ['win32-x64-android', 'windows-x64', 'android-aarch64', 'linux-x64'],
  ['linux-x64-wasm', 'linux-x64', 'wasm32-wasi'],
  ['darwin-arm64-wasm', 'darwin-arm64', 'wasm32-wasi'],
  ['win32-x64-wasm', 'windows-x64', 'wasm32-wasi'],
  ['linux-x64-ohos', 'linux-x64', 'ohos-aarch64', 'ohos-x86_64', 'windows-x64'],
  ['darwin-arm64-ohos', 'darwin-arm64', 'ohos-aarch64'],
  [
    'darwin-arm64-ios',
    'darwin-arm64',
    'ios-aarch64',
    'ios-simulator-aarch64',
    'ios-simulator-x86_64',
  ],
  ['win32-x64-ohos', 'windows-x64', 'ohos-aarch64', 'ohos-x86_64'],
].map(([key, host, ...cross]) => ({
  key,
  host,
  cross,
  archiveKey: { 'linux-arm64': 'linux-aarch64', 'win32-x64': 'windows-x64' }[key] || key,
  runner: PLATFORMS[host].runner,
}));

export function pathEnvironment(base = process.env, native = sdkPlatform()) {
  const env = { ...base };
  if (native.os === 'win32') {
    // A plain object copied from process.env loses Windows' case folding.
    const keys = Object.keys(env).filter((key) => key.toUpperCase() === 'PATH');
    const value = env.PATH ?? env[keys[0]];
    for (const key of keys) delete env[key];
    if (value !== undefined) env.PATH = value;
  }
  return env;
}
// Native shim compilers need host tools and headers even after SDK envsetup.
export function shimCompileEnvironment(base, os = process.platform) {
  const env = pathEnvironment(base, { os });
  const paths = os === 'win32' ? path.win32 : path.posix;
  for (const key of [
    'LD_LIBRARY_PATH',
    'DYLD_LIBRARY_PATH',
    'DYLD_FALLBACK_LIBRARY_PATH',
    'CPATH',
    'CPLUS_INCLUDE_PATH',
    'C_INCLUDE_PATH',
    'OBJC_INCLUDE_PATH',
  ])
    delete env[key];
  const normalize = (dir) => {
    const absolute = paths.resolve(dir);
    return os === 'win32' ? absolute.replaceAll('\\', '/').toLowerCase() : absolute;
  };
  const sdk = env.CANGJIE_HOME && normalize(env.CANGJIE_HOME);
  if (env.PATH !== undefined)
    env.PATH = env.PATH.split(paths.delimiter)
      .filter((dir) => {
        const entry = normalize(dir);
        return (
          !(sdk && (entry === sdk || entry.startsWith(sdk + '/'))) &&
          !entry.endsWith('/third_party/llvm/bin')
        );
      })
      .join(paths.delimiter);
  return env;
}

export function shimCxx(env, os = process.platform) {
  if (env.CXX) return env.CXX;
  if (os === 'darwin') return '/usr/bin/clang++';
  if (
    os === 'linux' &&
    childProcess.spawnSync('clang++-15', ['--version'], { env, stdio: 'ignore' }).status === 0
  )
    return 'clang++-15';
  return 'clang++';
}

// xcrun follows the active Xcode selection. An explicit caller SDK always wins.
const macosSdkRoots = new Map();
function macosSdkRoot(env) {
  const selection = env.DEVELOPER_DIR || '';
  if (!macosSdkRoots.has(selection)) {
    const root = childProcess
      .execFileSync('xcrun', ['--sdk', 'macosx', '--show-sdk-path'], { encoding: 'utf8', env })
      .trim();
    if (!root) throw new Error('xcrun returned an empty macOS SDK path');
    macosSdkRoots.set(selection, root);
  }
  return macosSdkRoots.get(selection);
}

export function sdkEnvironment(sdk, platform, base = process.env, runtimeRoot = sdk) {
  const native = sdkPlatform(platform);
  const delimiter = native.os === 'win32' ? ';' : ':';
  base = pathEnvironment(base, native);
  if (native.os === 'darwin' && process.platform === 'darwin' && !base.SDKROOT)
    base.SDKROOT = macosSdkRoot(base);
  const tools = [sdk + '/bin', sdk + '/tools/bin', sdk + '/third_party/llvm/bin'];
  const libraries = [
    runtimeRoot + '/runtime/lib/' + native.tuple,
    runtimeRoot + '/lib/' + native.tuple,
    ...(native.os === 'linux'
      ? []
      : [
          sdk + '/third_party/llvm/' + native.llvmDirectory,
          sdk + '/third_party/python' + (native.os === 'win32' ? '' : '/lib'),
        ]),
    sdk + '/tools/lib',
    ...(native.os === 'win32' ? [sdk + '/stdx/' + native.tuple + '/dynamic/stdx'] : []),
  ];
  return {
    ...base,
    CANGJIE_HOME: sdk,
    PATH: [...tools, ...(native.loader === 'PATH' ? libraries : []), base.PATH]
      .filter(Boolean)
      .join(delimiter),
    ...(native.loader === 'PATH'
      ? {}
      : { [native.loader]: [...libraries, base[native.loader]].filter(Boolean).join(delimiter) }),
  };
}

export const darwinX64OnArm = (platform) =>
  platform.key === 'darwin-x64' && process.arch === 'arm64';
export const winX64OnLinux = (platform) =>
  platform.key === 'windows-x64' && process.platform === 'linux' && process.arch === 'x64';
export const homebrewPrefix = () =>
  sync.existsSync('/opt/homebrew/bin/brew') ? '/opt/homebrew' : '/usr/local';
export function checkDarwinX64(file, { thin = false } = {}) {
  const archs = runCapture('lipo', ['-archs', file]).trim();
  if (!(thin ? archs === 'x86_64' : archs.split(/\s+/).includes('x86_64')))
    throw Error(file + ': expected ' + (thin ? 'only ' : '') + 'x86_64, got ' + archs);
}

function appendMacBinutils(clean, native) {
  if (native.os !== 'darwin') return;
  // Use keg-only tools such as llvm-ranlib only after the SDK and host tools.
  const keg = homebrewPrefix() + '/opt/llvm@16/bin';
  const hostPath = clean.PATH ? clean.PATH.split(':').filter((dir) => dir !== keg) : [];
  clean.PATH = [...hostPath, keg].join(':');
}

export function nativeBuildEnvironment(native, base = process.env) {
  const env = pathEnvironment(base, native);
  if (native.os === 'darwin') {
    // runtime/build.py selects clang by name. Keep the selected CMake on PATH.
    env.CC = '/usr/bin/clang';
    env.CXX = '/usr/bin/clang++';
    appendMacBinutils(env, native);
  }
  return env;
}

const MiB = 1024 ** 2;
const GiB = 1024 * MiB;
const explicitHeap = (env) => env.cjHeapSize?.trim() || env.CJCJ_HEAP_SIZE?.trim();
export function compilerHeap(
  native,
  env = process.env,
  totalMemory = os.totalmem(),
  bootstrap = false,
) {
  const explicit = explicitHeap(env);
  // The bootstrap runtime falls back to 256 MB if the requested heap exceeds RAM.
  const large = !bootstrap && totalMemory > 20 * GiB;
  // Leave room for native compiler allocations on small self-hosted-compiler workers.
  const ratio = bootstrap ? 0.94 : large ? 0.8 : 0.75;
  const mb = Math.max(4, Math.min(large ? 49152 : 15360, Math.floor((totalMemory * ratio) / MiB)));
  return {
    cjHeapSize: explicit || `${mb}MB`,
    ...(native.os === 'linux' ? { cjHeapSwap: (env.cjHeapSwap || '').trim() || 'on' } : {}),
  };
}

// requestedJobs is the CPU limit; explicitJobs is a caller's --jobs override.
export function parallelCompilerBudget(
  native,
  requestedJobs,
  env = process.env,
  totalMemory = os.totalmem(),
  explicitJobs,
) {
  const { cjHeapSize } = compilerHeap(native, env, totalMemory);
  if (explicitJobs !== undefined || explicitHeap(env))
    return { jobs: String(explicitJobs ?? requestedJobs), cjHeapSize };
  const budget = Math.floor((totalMemory * 0.75) / MiB);
  const count = Math.max(
    1,
    Math.min(requestedJobs, Math.floor(budget / (totalMemory < 12 * GiB ? 2560 : 4096))),
  );
  return {
    jobs: String(count),
    cjHeapSize: Math.min(parseInt(cjHeapSize), Math.floor(budget / count)) + 'MB',
  };
}

export function compilerStageBudget(
  stage,
  native,
  explicitJobs,
  env = process.env,
  totalMemory = os.totalmem(),
  cpus = jobs,
) {
  const { cjHeapSize } = compilerHeap(
    native,
    env,
    totalMemory,
    stage === 'stage0' || stage === 'stage2',
  );
  if ((stage !== 'stage2' && stage !== 'stage3') || explicitJobs !== undefined)
    return { jobs: String(explicitJobs ?? cpus), cjHeapSize };
  if (totalMemory <= 20 * GiB) return { jobs: '1', cjHeapSize };
  const budget = Math.floor((totalMemory * 0.75) / MiB);
  // An arbitrary caller heap (including runtime-specific units) is safe to honor serially.
  if (explicitHeap(env)) return { jobs: '1', cjHeapSize };
  const count = Math.max(1, Math.min(cpus, Math.floor(budget / 12288)));
  return {
    jobs: String(count),
    cjHeapSize: Math.min(parseInt(cjHeapSize), Math.floor(budget / count)) + 'MB',
  };
}

// Copy the host SDK and overlay only target resources, keeping host binaries intact.
export async function withDarwinWorkSdk(parent, prefix, build) {
  ensureDir(path.dirname(prefix));
  const sdk = sync.mkdtempSync(prefix);
  try {
    copyTree(parent, sdk, { mode: sync.constants.COPYFILE_FICLONE });
    return await build(sdk);
  } finally {
    rmrf(sdk);
  }
}
export function overlayDarwinStdTuple(source, sdk, tuple) {
  for (const dir of ['lib/' + tuple, 'runtime/lib/' + tuple, 'modules/' + tuple])
    copyTree(path.join(source, dir), path.join(sdk, dir));
}
export const darwinStdTargetArgs = (env) => [
  '--target',
  'darwin-x86_64',
  '--target-toolchain',
  '/usr/bin',
  '--target-sysroot',
  env.SDKROOT,
];

// Installed consumers must not inherit an earlier SDK's module/library search
// path. Keep unrelated build controls (including jobserver descriptors) intact.
export function cleanSdkEnvironment(sdk, platform, base = process.env, runtimeRoot = sdk) {
  const native = sdkPlatform(platform);
  const clean = pathEnvironment(base, native);
  for (const key of [
    'CANGJIE_HOME',
    'CANGJIE_PATH',
    'LIBRARY_PATH',
    'LD_LIBRARY_PATH',
    'LD_PRELOAD',
    'LD_AUDIT',
    'DYLD_LIBRARY_PATH',
    'DYLD_FALLBACK_LIBRARY_PATH',
    'DYLD_INSERT_LIBRARIES',
    'CPATH',
    'C_INCLUDE_PATH',
    'CPLUS_INCLUDE_PATH',
  ])
    delete clean[key];
  if (base.CANGJIE_HOME) {
    const delimiter = sdkPlatform(platform).os === 'win32' ? ';' : ':';
    const key = (dir) => (native.os === 'win32' ? dir.replaceAll('\\', '/').toLowerCase() : dir);
    const previous = key(base.CANGJIE_HOME).replace(/\/+$/, '');
    clean.PATH = (clean.PATH || '')
      .split(delimiter)
      .filter((dir) => key(dir) !== previous && !key(dir).startsWith(previous + '/'))
      .join(delimiter);
  }
  appendMacBinutils(clean, native);
  return sdkEnvironment(sdk, platform, { ...clean, ...compilerHeap(native, base) }, runtimeRoot);
}

export async function resolveHostPython(sdk, env = process.env) {
  const roots = [];
  for (const root of new Set([sdk, env.CANGJIE_HOME].filter(Boolean))) {
    roots.push(path.resolve(root));
    try {
      roots.push(await fs.realpath(root));
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
  }
  const inSdk = (file) =>
    roots.some((root) => {
      const rel = path.relative(root, file);
      return rel !== '..' && !rel.startsWith('..' + path.sep) && !path.isAbsolute(rel);
    });
  const search = pathEnvironment(env).PATH ?? '';
  const names =
    process.platform === 'win32' ? ['python3.exe', 'python.exe'] : ['python3', 'python'];
  for (const dir of search.split(path.delimiter)) {
    if (!path.isAbsolute(dir) || inSdk(dir)) continue;
    for (const name of names) {
      const file = path.join(dir, name);
      try {
        if (inSdk(await fs.realpath(dir)) || inSdk(await fs.realpath(file))) continue;
        if (!(await fs.stat(file)).isFile()) continue;
        await fs.access(file, fs.constants.X_OK);
        return file;
      } catch (error) {
        if (!['ENOENT', 'ENOTDIR', 'EACCES'].includes(error.code)) throw error;
      }
    }
  }
  throw new Error('Host Python 3 executable not found outside the SDK on PATH');
}

export const WINDOWS_DUPLICATE_LLVM_TOOL_DLLS = Object.freeze([
  'libLLVM-15.dll',
  'libLLVM-Foundation-15.dll',
  'libclang.dll',
  'libclang-cpp.dll',
  'libLTO.dll',
  'liblldb.dll',
]);

export function isElfBinary(file) {
  const fd = sync.openSync(file, 'r');
  try {
    const magic = Buffer.alloc(4);
    return (
      sync.readSync(fd, magic, 0, 4, 0) === 4 &&
      magic[0] === 0x7f &&
      magic[1] === 0x45 &&
      magic[2] === 0x4c &&
      magic[3] === 0x46
    );
  } finally {
    sync.closeSync(fd);
  }
}

export function installCjdb(
  sdk,
  platform,
  { readelfCapture = runCapture, patchelfRun = run } = {},
) {
  const lldb = path.join(sdk, 'third_party/llvm/bin/lldb' + platform.exe);
  sync.accessSync(lldb);
  const toolsBin = path.join(sdk, 'tools/bin');
  ensureDir(toolsBin);
  const cjdb = path.join(toolsBin, 'cjdb' + platform.exe);
  if (platform.os === 'win32') {
    const xmlInTools = path.join(toolsBin, 'libxml2.dll');
    const xmlInLlvm = path.join(sdk, 'third_party/llvm/bin/libxml2.dll');
    if (sync.existsSync(xmlInTools)) {
      if (!sync.existsSync(xmlInLlvm)) copyTree(xmlInTools, xmlInLlvm);
      rmrf(xmlInTools);
    }
    for (const dll of WINDOWS_DUPLICATE_LLVM_TOOL_DLLS) rmrf(path.join(toolsBin, dll));
    rmrf(cjdb);
    copyTree(lldb, cjdb);
  } else {
    rmrf(cjdb);
    sync.symlinkSync('../../third_party/llvm/bin/lldb', cjdb);
    if (platform.os === 'linux') {
      const pyLib = path.join(sdk, 'third_party/python/lib');
      const llvmLib = path.join(sdk, 'third_party/llvm/lib');
      if (sync.existsSync(pyLib) && sync.existsSync(llvmLib)) {
        for (const entry of sync.readdirSync(pyLib)) {
          if (!/^libpython3\.11\.so(?:\.\d+)*$/.test(entry)) continue;
          const link = path.join(llvmLib, entry);
          rmrf(link);
          sync.symlinkSync('../../python/lib/' + entry, link);
        }
      }
      // tools/lib/libcangjie-frontend.so is dlopen'd by lldb and links libLLVM-15.so
      // without DT_RPATH; give any LLVM-linked shared library in tools/lib/ a
      // relocatable $ORIGIN DT_RPATH so it never falls back to system libLLVM-15.so.
      const toolsLib = path.join(sdk, 'tools/lib');
      if (sync.existsSync(toolsLib)) {
        const rpath = [
          '$ORIGIN',
          '$ORIGIN/../../runtime/lib/' + platform.tuple,
          '$ORIGIN/../../third_party/llvm/lib',
        ].join(':');
        for (const entry of sync.readdirSync(toolsLib, { withFileTypes: true })) {
          if (!entry.isFile() || !/\.so(?:\.\d+)*$/.test(entry.name)) continue;
          const full = path.join(toolsLib, entry.name);
          if (!isElfBinary(full)) continue;
          const dynamic = readelfCapture('readelf', ['-d', full]);
          if (!/\(NEEDED\).*libLLVM/.test(dynamic)) continue;
          const currentRpath = dynamic.match(/\(RPATH\).*\[([^\]]+)\]/)?.[1];
          if (currentRpath === rpath && !dynamic.includes('(RUNPATH)')) continue;
          patchelfRun('patchelf', ['--force-rpath', '--set-rpath', rpath, full]);
        }
      }
    }
  }
}

export function patchEnvsetupContent(ext, content, platform) {
  if (platform.os === 'linux') {
    if (ext !== 'sh' || content.includes('${CANGJIE_HOME}/lib/linux${hw_arch}_cjnative:'))
      return content;
    const target =
      'export LD_LIBRARY_PATH="${CANGJIE_HOME}/runtime/lib/linux${hw_arch}_cjnative:${CANGJIE_HOME}/tools/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"';
    if (!content.includes(target)) throw Error('unexpected Linux envsetup.sh template');
    return content.replace(
      target,
      'export LD_LIBRARY_PATH="${CANGJIE_HOME}/runtime/lib/linux${hw_arch}_cjnative:${CANGJIE_HOME}/lib/linux${hw_arch}_cjnative:${CANGJIE_HOME}/tools/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"',
    );
  }
  if (platform.os === 'darwin') {
    if (ext !== 'sh' || content.includes('third_party/llvm/lib')) return content;
    const target =
      'export DYLD_FALLBACK_LIBRARY_PATH="${CANGJIE_HOME}/runtime/lib/darwin_${hw_arch}_cjnative:${CANGJIE_HOME}/tools/lib${DYLD_FALLBACK_LIBRARY_PATH:+:${DYLD_FALLBACK_LIBRARY_PATH}}"';
    if (!content.includes(target)) throw Error('unexpected Darwin envsetup.sh template');
    return content.replace(
      target,
      `export DYLD_FALLBACK_LIBRARY_PATH="\${CANGJIE_HOME}/runtime/lib/${platform.tuple}:\${CANGJIE_HOME}/lib/${platform.tuple}:\${CANGJIE_HOME}/third_party/llvm/lib:\${CANGJIE_HOME}/third_party/python/lib:\${CANGJIE_HOME}/tools/lib\${DYLD_FALLBACK_LIBRARY_PATH:+:\${DYLD_FALLBACK_LIBRARY_PATH}}"`,
    );
  }
  if (ext === 'sh') {
    if (content.includes('third_party/llvm/bin')) return content;
    const target =
      'export PATH="${CANGJIE_HOME}/bin:${CANGJIE_HOME}/tools/bin:${CANGJIE_HOME}/tools/lib:${CANGJIE_HOME}/runtime/lib/windows_x86_64_cjnative:${CANGJIE_HOME}/third_party/llvm/lldb/lib:${PATH}:${HOME}/.cjpm/bin"';
    if (!content.includes(target)) throw Error('unexpected Windows envsetup.sh template');
    return content.replace(
      target,
      'export PATH="${CANGJIE_HOME}/bin:${CANGJIE_HOME}/tools/bin:${CANGJIE_HOME}/tools/lib:${CANGJIE_HOME}/runtime/lib/windows_x86_64_cjnative:${CANGJIE_HOME}/lib/windows_x86_64_cjnative:${CANGJIE_HOME}/third_party/llvm/bin:${CANGJIE_HOME}/third_party/python:${CANGJIE_HOME}/stdx/windows_x86_64_cjnative/dynamic/stdx:${PATH}:${HOME}/.cjpm/bin"',
    );
  }
  if (ext === 'bat') {
    if (content.includes('third_party\\llvm\\bin')) return content;
    const target =
      'set "PATH=%CANGJIE_HOME%runtime\\lib\\windows_x86_64_cjnative;%CANGJIE_HOME%bin;%CANGJIE_HOME%tools\\bin;%CANGJIE_HOME%tools\\lib;%PATH%;%USERPROFILE%\\.cjpm\\bin"';
    if (!content.includes(target)) throw Error('unexpected Windows envsetup.bat template');
    return content.replace(
      target,
      'set "PATH=%CANGJIE_HOME%runtime\\lib\\windows_x86_64_cjnative;%CANGJIE_HOME%lib\\windows_x86_64_cjnative;%CANGJIE_HOME%third_party\\llvm\\bin;%CANGJIE_HOME%third_party\\python;%CANGJIE_HOME%stdx\\windows_x86_64_cjnative\\dynamic\\stdx;%CANGJIE_HOME%bin;%CANGJIE_HOME%tools\\bin;%CANGJIE_HOME%tools\\lib;%PATH%;%USERPROFILE%\\.cjpm\\bin"',
    );
  }
  if (ext === 'ps1') {
    if (content.includes('third_party\\llvm\\bin')) return content;
    const target = '$env:Path = $env:CANGJIE_HOME + "\\tools\\lib;" + $env:Path';
    if (!content.includes(target)) throw Error('unexpected Windows envsetup.ps1 template');
    const eol = content.includes('\r\n') ? '\r\n' : '\n';
    return content.replace(
      target,
      [
        target,
        '$env:Path = $env:CANGJIE_HOME + "\\third_party\\llvm\\bin;" + $env:Path',
        '$env:Path = $env:CANGJIE_HOME + "\\third_party\\python;" + $env:Path',
        '$env:Path = $env:CANGJIE_HOME + "\\stdx\\windows_x86_64_cjnative\\dynamic\\stdx;" + $env:Path',
      ].join(eol),
    );
  }
  throw Error('unsupported envsetup extension: ' + ext);
}

export function installEnvsetup(sdk, compilerSource, platform) {
  const base = path.resolve(
    compilerSource,
    'utils/envsetup/llvm_' + (platform.os === 'win32' ? 'windows_x86_64' : platform.os),
  );
  for (const ext of platform.os === 'win32' ? ['sh', 'bat', 'ps1'] : ['sh']) {
    const src = base + '.' + ext;
    const dst = path.join(sdk, 'envsetup.' + ext);
    const patched = patchEnvsetupContent(ext, sync.readFileSync(src, 'utf8'), platform);
    sync.writeFileSync(dst, patched);
    sync.chmodSync(dst, sync.statSync(src).mode);
  }
}
