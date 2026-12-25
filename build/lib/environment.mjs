/**
 * Environment construction for native builds, shim compiles and installed SDK
 * consumers. All functions return a fresh object and never mutate their input.
 *
 * The SDK platform (`sdkPlatform(...)`) can differ from the build host
 * (`process.platform`) for cross builds, so path delimiters and loader
 * variables are derived from the SDK platform, not from node:path.
 */

import childProcess from 'node:child_process';
import fs from 'node:fs/promises';
import path from 'node:path';
import { compilerHeap } from './budget.mjs';
import { homebrewPrefix, sdkPlatform } from './platforms.mjs';

/**
 * llvm-mingw toolchain variables in precedence order. build/setup.mjs exports both
 * to GITHUB_ENV (CJCJ_WINDOWS_TOOLCHAIN from its Windows toolchain subcommands,
 * MINGW_PATH from the MinGW library build); every build script resolves them here.
 */
export const WINDOWS_TOOLCHAIN_VARIABLES = Object.freeze(['CJCJ_WINDOWS_TOOLCHAIN', 'MINGW_PATH']);

/** The first non-blank WINDOWS_TOOLCHAIN_VARIABLES value (trimmed), else ''. */
export function windowsToolchain(env = process.env) {
  for (const name of WINDOWS_TOOLCHAIN_VARIABLES) {
    const value = typeof env[name] === 'string' ? env[name].trim() : '';
    if (value) return value;
  }
  return '';
}

/** windowsToolchain(env), failing closed with one message when neither variable is set. */
export function requireWindowsToolchain(purpose, env = process.env) {
  const toolchain = windowsToolchain(env);
  if (!toolchain) throw Error(WINDOWS_TOOLCHAIN_VARIABLES.join(' or ') + ' is required for ' + purpose);
  return toolchain;
}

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

const LINUX_LLVM_CLANG_CANDIDATES = Object.freeze([
  ['clang', 'clang++'],
  ...['21', '20', '19', '18', '17', '16', '15'].map((version) => [
    'clang-' + version,
    'clang++-' + version,
  ]),
]);

const FLOAT16_ABI_PROBE = '_Float16 foo(_Float16 x) { return x; }\n';

/**
 * Select a Linux host Clang/Clang++ pair whose C compiler supports `_Float16`
 * (matching compiler-rt/cmake/builtin-config-ix.cmake COMPILER_RT_HAS_${arch}_FLOAT16).
 *
 * On Ubuntu 22.04, unversioned `clang` is Clang 14, which lacks x86-64 `_Float16`
 * support and silently compiles compiler-rt's __extendhfsf2/__truncsfhf2 with
 * integer-register (`uint16_t`) ABI while LLVM 23 emits SSE2 `xmm0` calls.
 */
export function resolveLinuxLlvmCompilers(
  platform,
  env = process.env,
  { spawnSync = childProcess.spawnSync } = {},
) {
  const tried = [];
  for (const [cc, cxx] of LINUX_LLVM_CLANG_CANDIDATES) {
    tried.push(cc);
    const probe = spawnSync(cc, ['-x', 'c', '-fsyntax-only', '-'], {
      input: FLOAT16_ABI_PROBE,
      encoding: 'utf8',
      env,
    });
    if (probe.status !== 0) continue;
    const cxxCheck = spawnSync(cxx, ['--version'], { env, stdio: 'ignore' });
    if (cxxCheck.status !== 0) continue;
    return { cc, cxx };
  }
  throw Error(
    `Linux ${platform.arch} LLVM/compiler-rt build requires Clang with _Float16 support ` +
      `(Clang >= 15 on x86-64 so libclang_rt-builtins.a matches LLVM 23's SSE2 xmm0 ABI); ` +
      `tried: ${tried.join(', ')}`,
  );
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

function appendMacBinutils(clean, native) {
  if (native.os !== 'darwin') return;
  // Use keg-only tools such as llvm-ranlib only after the SDK and host tools.
  const keg = homebrewPrefix() + '/opt/llvm@16/bin';
  const hostPath = clean.PATH ? clean.PATH.split(':').filter((dir) => dir !== keg) : [];
  clean.PATH = [...hostPath, keg].join(':');
}

export function nativeBuildEnvironment(native, base = process.env) {
  const env = pathEnvironment(base, native);
  if (native.os === 'darwin' && process.platform === 'darwin') {
    // runtime/build.py selects clang by name. Keep the selected CMake on PATH.
    env.CC = '/usr/bin/clang';
    env.CXX = '/usr/bin/clang++';
    appendMacBinutils(env, native);
  }
  return env;
}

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
  return sdkEnvironment(sdk, platform, { ...clean, ...compilerHeap(base) }, runtimeRoot);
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
