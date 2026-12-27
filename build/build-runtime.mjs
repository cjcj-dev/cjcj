#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import {
  compilerInvocation,
  copyTree,
  ensureDir,
  loadPins,
  main,
  parseCliArgs,
  run,
  runCapture,
} from './common.mjs';
import { jobs } from './lib/budget.mjs';
import {
  darwinCrossConfig,
  darwinLinkerFlags,
  finalizeDarwinBinary,
  iosCrossConfig,
  iosOnLinux,
  setIosCrossEnvironment,
  verifyDarwinRuntime,
  verifyIosRuntime,
} from './lib/darwin-cross.mjs';
import { verifyLinuxElfGlibcCeiling } from './lib/elf-glibc.mjs';
import { nativeBuildEnvironment, requireWindowsToolchain, resolveHostPython } from './lib/environment.mjs';
import { checkDarwinX64, crossTuples, darwinOnLinux, darwinX64OnArm, sdkPlatform, winX64OnLinux } from './lib/platforms.mjs';
import { verifyWindowsRuntime, windowsCrossConfig } from './lib/windows-cross.mjs';
import { ensureRosetta, repoCheckoutDir } from './setup.mjs';

const LEGACY_SELFHOST_ENV_VARS = Object.freeze(['CJW_SELFHOST_CJC', 'CJCJ_SELFHOST_CJC']);

/**
 * Resolves the standalone `cjcj-runtime` checkout directory (`CJCJ_RUNTIME_DIR`).
 * Fails closed when the checkout is missing or lacks `packages/rt_obj/object_header.cj`.
 */
export function resolveCjcjRuntimeDir(sources, explicitDir) {
  let candidate;
  if (explicitDir) {
    candidate = path.resolve(explicitDir);
  } else {
    const canonical = repoCheckoutDir(sources, 'cjcjRuntime');
    const legacyName = path.join(sources, 'cjcjRuntime');
    candidate = fs.existsSync(canonical) ? canonical : fs.existsSync(legacyName) ? legacyName : canonical;
  }
  const sentinel = path.join(candidate, 'packages/rt_obj/object_header.cj');
  if (!fs.existsSync(candidate) || !fs.existsSync(sentinel)) {
    throw Error(
      `CJCJ_SELFHOST_RUNTIME=ON requires a valid cjcj-runtime checkout at ${candidate} (missing packages/rt_obj/object_header.cj)`,
    );
  }
  return candidate;
}

/**
 * Configures pure-Cangjie selfhost runtime environment variables for native builds.
 *  - Stage-0 (no `--sdk`): CJCJ_SELFHOST_RUNTIME=OFF (before any v0.0.8 cjc exists).
 *  - Non-Linux hosts (darwin-arm64, darwin-x64, windows-x64) and cross targets:
 *    always CJCJ_SELFHOST_RUNTIME=OFF until their cutover.
 *  - Native Linux (linux-x64, linux-aarch64) with `--sdk`:
 *    CJCJ_SELFHOST_RUNTIME=ON, standard CANGJIE_HOME=<sdk>, CJCJ_RUNTIME_DIR=<cjcj-runtime>
 *    (fail-closed on missing/broken cjcj-runtime; zero legacy CJW_* / CJCJ_SELFHOST_CJC vars).
 */
export function configureSelfhostRuntimeEnv({
  platform,
  cross,
  sdk,
  sources,
  cjcjRuntime,
  selfhostRuntime,
  env,
}) {
  for (const key of LEGACY_SELFHOST_ENV_VARS) delete env[key];
  const explicitOff = selfhostRuntime === false || String(selfhostRuntime ?? '').toUpperCase() === 'OFF' || selfhostRuntime === 'false';
  const linuxNative = !cross && platform.os === 'linux';
  if (!linuxNative || !sdk || explicitOff) {
    env.CJCJ_SELFHOST_RUNTIME = 'OFF';
    delete env.CJCJ_RUNTIME_DIR;
    return { active: false, cjcjRuntimeDir: null };
  }
  const resolvedSdk = path.resolve(sdk);
  const cjcjRuntimeDir = resolveCjcjRuntimeDir(sources, cjcjRuntime);
  env.CANGJIE_HOME = resolvedSdk;
  env.CJCJ_SELFHOST_RUNTIME = 'ON';
  env.CJCJ_RUNTIME_DIR = cjcjRuntimeDir;
  return { active: true, cjcjRuntimeDir };
}

/**
 * Stages freestanding pure-Cangjie `rt_*.cjo` modules produced by CjcjSelfhost.cmake
 * from the runtime CMake build tree into `<out>/modules/<tuple>/`.
 */
export function stageSelfhostModules(buildDir, outDir, tuple) {
  const candidates = [
    path.join(buildDir, 'runtime-staging/modules'),
    path.join(buildDir, 'cjcj_selfhost/modules'),
  ];
  const srcDir = candidates.find((dir) => fs.existsSync(path.join(dir, 'rt_obj.cjo')));
  if (!srcDir) {
    throw Error(`selfhost runtime build did not stage rt_obj.cjo under ${candidates.join(' or ')}`);
  }
  const cjos = fs.readdirSync(srcDir).filter((name) => /^rt_.*\.cjo$/.test(name)).sort();
  if (!cjos.includes('rt_obj.cjo')) {
    throw Error(`selfhost runtime modules directory ${srcDir} is missing rt_obj.cjo`);
  }
  const destDir = path.join(outDir, 'modules', tuple);
  ensureDir(destDir);
  for (const name of cjos) copyTree(path.join(srcDir, name), path.join(destDir, name));
  return cjos;
}

/**
 * Installs pure-Cangjie `libcangjie-runtime.{so,a}` and `modules/<tuple>/rt_*.cjo`
 * from a selfhost runtime output tree into an existing Linux SDK directory.
 */
export function installSelfhostRuntimeIntoSdk(runtimeOut, sdkDir, tuple) {
  const soSrc = path.join(runtimeOut, 'runtime/lib', tuple, 'libcangjie-runtime.so');
  const aSrc = path.join(runtimeOut, 'lib', tuple, 'libcangjie-runtime.a');
  const modSrc = path.join(runtimeOut, 'modules', tuple);
  if (!fs.existsSync(soSrc)) throw Error(`missing selfhost shared runtime: ${soSrc}`);
  if (!fs.existsSync(aSrc)) throw Error(`missing selfhost static runtime: ${aSrc}`);
  if (!fs.existsSync(path.join(modSrc, 'rt_obj.cjo'))) {
    throw Error(`missing selfhost runtime modules under ${modSrc}`);
  }
  copyTree(soSrc, path.join(sdkDir, 'runtime/lib', tuple, 'libcangjie-runtime.so'));
  copyTree(aSrc, path.join(sdkDir, 'lib', tuple, 'libcangjie-runtime.a'));
  const modDest = path.join(sdkDir, 'modules', tuple);
  ensureDir(modDest);
  const cjos = fs.readdirSync(modSrc).filter((name) => /^rt_.*\.cjo$/.test(name)).sort();
  for (const name of cjos) copyTree(path.join(modSrc, name), path.join(modDest, name));
  return { so: soSrc, archive: aSrc, modules: cjos };
}

async function runBuildRuntime(options) {
const platform = sdkPlatform(options.platform);
const cross = options.cross;
const tuple = cross ? crossTuples[cross] : platform.tuple;
if (!tuple) throw Error('unknown cross target: ' + cross);
const sources = path.resolve(options.sources);
const cwd = path.join(sources, 'runtime/runtime');
const out = path.resolve(options.out);
const build = cwd + '/CMakebuild';
const work = out + '.work';
ensureDir(work);
const version = loadPins().runtimeVersion;
const env = {
  ...nativeBuildEnvironment(platform),
  RUNTIME_VERSION: version,
  CANGJIE_BUILD_JOBS: options.jobs || jobs,
};
const darwinCross = !cross && darwinX64OnArm(platform);
const linuxCrossDarwin = !cross && darwinOnLinux(platform);
const darwin = linuxCrossDarwin ? darwinCrossConfig(platform, work) : null;
// CJCJ_NATIVE_LLVM_BIN selects the native MSYS2 build; only the native-windows-tools action sets it.
const linuxCrossWindows = !cross && winX64OnLinux(platform) && !env.CJCJ_NATIVE_LLVM_BIN;
const windowsCross = linuxCrossWindows
  ? windowsCrossConfig(options['windows-toolchain'] || requireWindowsToolchain('the Windows runtime build'))
  : null;
const opts = { cwd, env };
const python = await resolveHostPython(options.sdk, env);
if (darwinCross) {
  env.CMAKE_OSX_ARCHITECTURES = 'x86_64';
  env.CMAKE_APPLE_SILICON_PROCESSOR = 'x86_64';
}

function buildWasmRuntime() {
  const bin = path.resolve(options.sdk, 'third_party/llvm/bin');
  env.LD_LIBRARY_PATH = [path.resolve(options.sdk, 'third_party/llvm/lib'), env.LD_LIBRARY_PATH]
    .filter(Boolean)
    .join(':');
  const archive = '/runtime/lib/' + tuple + '/libcangjie-runtime.a';
  const hasThreadRuntime = fs.existsSync(cwd + '/src/wasm/CjWasmThreads.c');
  const threads =
    !['wasm32-wasip2', 'wasm32-wasip3'].includes(cross) && hasThreadRuntime && fs.existsSync(env.CJCJ_WASI_SYSROOT + '/lib/wasm32-wasi-threads/libc.a');
  for (const mode of threads ? ['OFF', 'ON'] : ['OFF']) {
    const buildDir = work + '/build-' + mode;
    const prefix = mode === 'ON' ? out + '/install-ON' : out;
    run(
      'cmake',
      [
        '-G',
        'Ninja',
        '-S',
        cwd + '/src/wasm',
        '-B',
        buildDir,
        '-DCMAKE_C_COMPILER=' + bin + '/clang',
        '-DCMAKE_AR=' + bin + '/llvm-ar',
        '-DCMAKE_RANLIB=' + bin + '/llvm-ranlib',
        '-DWASI_SYSROOT=' + env.CJCJ_WASI_SYSROOT,
        '-DCANGJIE_HOME=' + path.resolve(options.sdk),
        ...(cross === 'wasm32-wasip2' ? ['-DCJW_WASIP2=ON'] : []),
        ...(cross === 'wasm32-wasip3' ? ['-DCJW_WASIP3=ON'] : []),
        ...(hasThreadRuntime ? ['-DCJW_THREADS=' + mode] : []),
        '-DCMAKE_INSTALL_PREFIX=' + prefix,
      ],
      opts,
    );
    run('cmake', ['--build', buildDir], opts);
    run('cmake', ['--install', buildDir], opts);
    run(bin + '/llvm-ar', ['s', prefix + archive], opts);
  }
}

function buildNativeRuntime() {
  const windows = (cross || platform.key) === 'windows-x64';
  const ios = cross?.startsWith('ios-');
  const iosCross = iosOnLinux(cross, env) ? iosCrossConfig(cross, work, env) : null;
  const ohos = cross?.startsWith('ohos-');
  const target = linuxCrossDarwin ? 'darwin-' + darwin.processor
    : windows ? 'windows-x86_64' : cross || 'native';
  const args = [
    'build',
    '--target',
    target,
    '--build-type',
    'release',
    '--prefix',
    cwd + '/output/common',
    '-v',
    version,
  ];
  // build.py takes no CMake variables; the runtime's CMake files read these from the environment.
  // Stage-0 (Prepare, no --sdk) and non-Linux hosts stay CJCJ_SELFHOST_RUNTIME=OFF;
  // native Linux with --sdk enables CJCJ_SELFHOST_RUNTIME=ON with standard CANGJIE_HOME + CJCJ_RUNTIME_DIR.
  const selfhost = configureSelfhostRuntimeEnv({
    platform,
    cross,
    sdk: options.sdk,
    sources,
    cjcjRuntime: options['cjcj-runtime'],
    selfhostRuntime: options['selfhost-runtime'],
    env,
  });
  const arch = tuple.includes('aarch64') ? 'aarch64' : 'x86_64';
  let suffix = '.so';
  if (windows) suffix = '.dll';
  else if (ios || (!cross && platform.os === 'darwin')) suffix = '.dylib';
  const toolchain = path.join(work, 'runtime.cmake');
  let cmake = '';
  if (linuxCrossDarwin) {
    args.push('--target-sysroot', darwin.sdk, '--target-toolchain', darwin.prefix);
    // build.py selects macos_<arch>.cmake for explicit Darwin targets and
    // forwards the CMAKE_* environment variables to the nested cjthread build.
    Object.assign(env, {
      PATH: darwin.bin + ':' + darwin.prefix + '/bin:' + env.PATH,
      SDKROOT: darwin.sdk, MACOSX_DEPLOYMENT_TARGET: '12.0',
      CC: darwin.cc, CXX: darwin.cxx, LD: darwin.linker, LDFLAGS: darwinLinkerFlags(darwin),
      AR: darwin.ar, RANLIB: darwin.ranlib, STRIP: darwin.strip,
      CMAKE_C_COMPILER: darwin.cc, CMAKE_CXX_COMPILER: darwin.cxx,
      CMAKE_LINKER: darwin.linker, CMAKE_AR: darwin.ar, CMAKE_RANLIB: darwin.ranlib,
      CMAKE_STRIP: darwin.strip, CMAKE_INSTALL_NAME_TOOL: darwin.installName,
    });
    if (env.SCCACHE_PATH)
      env.CMAKE_C_COMPILER_LAUNCHER = env.CMAKE_CXX_COMPILER_LAUNCHER = env.SCCACHE_PATH;
  } else if (linuxCrossWindows) {
    // Same contract as --cross windows-x64: build.py and the runtime's CMake files name plain
    // `clang`, which must be llvm-mingw's here, so its bin directory leads PATH.
    // build.py appends /bin to --target-toolchain itself.
    args.push('--target-toolchain', windowsCross.mingw);
    const tools = {
      CMAKE_AR: windowsCross.ar, CMAKE_RANLIB: windowsCross.ranlib, CMAKE_STRIP: windowsCross.strip,
      CMAKE_RC_COMPILER: windowsCross.windres, WINDOWS_EXPORT_READOBJ: windowsCross.readobj,
    };
    Object.assign(env, tools, {
      PATH: windowsCross.bin + ':' + env.PATH,
      CMAKE_PREFIX_PATH: windowsCross.sysroot,
      CC: windowsCross.cc, CXX: windowsCross.cxx, LDFLAGS: '-fuse-ld=lld',
      AR: windowsCross.ar, RANLIB: windowsCross.ranlib, STRIP: windowsCross.strip,
      CMAKE_C_COMPILER: windowsCross.cc, CMAKE_CXX_COMPILER: windowsCross.cxx,
    });
    if (env.SCCACHE_PATH)
      env.CMAKE_C_COMPILER_LAUNCHER = env.CMAKE_CXX_COMPILER_LAUNCHER = env.SCCACHE_PATH;
    // CMake itself ignores these environment variables, so also name the tools in the toolchain file.
    for (const [name, tool] of Object.entries(tools))
      cmake += `set(${name} "${tool}" CACHE FILEPATH "" FORCE)\n`;
  } else if (!cross) {
    if (windows) cmake += 'cmake_minimum_required(VERSION 3.29)\nset(CMAKE_LINKER_TYPE LLD)\n';
    if (platform.os === 'darwin')
      cmake +=
        'set(CMAKE_C_COMPILER /usr/bin/clang CACHE FILEPATH "" FORCE)\nset(CMAKE_CXX_COMPILER /usr/bin/clang++ CACHE FILEPATH "" FORCE)\n';
    if (darwinCross) cmake += 'set(CMAKE_OSX_ARCHITECTURES "x86_64" CACHE STRING "" FORCE)\n';
    if (!selfhost.active) {
      env.GC_UNIT_GATE_LANGUAGE_TESTS = platform.os === 'linux' ? 'defer' : 'all';
      env.GC_UNIT_GATE_STATUS = build + '/gc-unit.status';
      if (platform.os === 'linux') {
        // Stage-0 bootstrap runs the C++ gc_unit gate which links internal C++ symbols;
        // Release/CI selfhost ON builds skip this branch and keep closed local_export.map.
        if (!options['local-export'])
          cmake += 'set(GLOBAL_EXPORT_FLAG "1" CACHE STRING "" FORCE)\n';
        run('gdb', ['--version']);
        run('timeout', ['--version']);
      }
    }
    if (platform.os === 'darwin')
      env.SDKROOT = runCapture('xcrun', ['--sdk', 'macosx', '--show-sdk-path']).trim();
    if (windows) {
      env.MSYSTEM = 'MINGW64';
      env.MSYS2_PATH_TYPE = 'inherit';
      env.CHERE_INVOKING = '1';
      env.CMAKE_GENERATOR = 'Unix Makefiles';
      args.push('--target-toolchain', path.dirname(env.CJCJ_NATIVE_LLVM_BIN));
    }
  } else if (windows) {
    args.push('--target-toolchain', env.MINGW_PATH + '/bin');
    Object.assign(env, {
      CMAKE_PREFIX_PATH: env.MINGW_PATH + '/x86_64-w64-mingw32',
      LDFLAGS: '-fuse-ld=lld',
      PATH: env.MINGW_PATH + '/bin:' + env.PATH,
    });
  } else if (iosCross) {
    // build.py appends /bin to the toolchain of an iOS target, and prepends it to PATH.
    args.push('--target-sysroot', iosCross.sdk, '--target-toolchain', iosCross.prefix);
    const tools = {
      CMAKE_LINKER: iosCross.linker, CMAKE_AR: iosCross.ar, CMAKE_RANLIB: iosCross.ranlib,
      CMAKE_STRIP: iosCross.strip, CMAKE_INSTALL_NAME_TOOL: iosCross.installName,
    };
    setIosCrossEnvironment(iosCross, env);
    Object.assign(env, tools, {
      CC: iosCross.cc, CXX: iosCross.cxx, LD: iosCross.linker, LDFLAGS: '-fuse-ld=lld',
      AR: iosCross.ar, RANLIB: iosCross.ranlib, STRIP: iosCross.strip,
      CMAKE_C_COMPILER: iosCross.cc, CMAKE_CXX_COMPILER: iosCross.cxx,
    });
    if (env.SCCACHE_PATH)
      env.CMAKE_C_COMPILER_LAUNCHER = env.CMAKE_CXX_COMPILER_LAUNCHER = env.SCCACHE_PATH;
    // CMake itself ignores these environment variables, so also name the tools in the toolchain file.
    for (const [name, tool] of Object.entries(tools))
      cmake += `set(${name} "${tool}" CACHE FILEPATH "" FORCE)\n`;
  } else if (ios) {
    const sdk = cross.includes('simulator') ? 'iphonesimulator' : 'iphoneos';
    env.SDKROOT = runCapture('xcrun', ['--sdk', sdk, '--show-sdk-path']).trim();
    args.push(
      '--target-sysroot',
      env.SDKROOT,
      '--target-toolchain',
      path.dirname(path.dirname(runCapture('xcrun', ['--sdk', sdk, '--find', 'clang']).trim())),
    );
  } else if (ohos) {
    args.push('--ohos-public-sdk', env.OHOS_SDK_HOME + '/native');
    if (options['local-export']) cmake += 'set(GLOBAL_EXPORT_FLAG "0" CACHE STRING "" FORCE)\n';
  } else args.push('--target-toolchain', path.join(env.ANDROID_NDK_ROOT, 'toolchains'));
  // The runtime's auto-discovery prefers ccache. Use the job's selected cache.
  if (!linuxCrossDarwin && env.SCCACHE_PATH)
    for (const key of [
      'CANGJIE_COMPILER_CACHE',
      'CMAKE_C_COMPILER_LAUNCHER',
      'CMAKE_CXX_COMPILER_LAUNCHER',
    ])
      cmake += 'set(' + key + ' "$ENV{SCCACHE_PATH}" CACHE STRING "" FORCE)\n';
  if (!linuxCrossDarwin && (!cross || cmake)) {
    fs.writeFileSync(toolchain, cmake);
    env.CMAKE_TOOLCHAIN_FILE = toolchain.replaceAll('\\', '/');
  }
  function buildPy(args) {
    if (!cross && windows && !linuxCrossWindows) {
      run(
        env.MSYS2_BASH,
        [
          '--login',
          '-c',
          'set -eu; export PATH="/mingw64/bin:/usr/bin:$PATH"; [[ "$(git --version)" == *.windows.* ]]; cd "$1"; shift; exec "$@"',
          'build-runtime',
          cwd.replaceAll('\\', '/'),
          python.replaceAll('\\', '/'),
          'build.py',
          ...args.map((arg) => arg.replaceAll('\\', '/')),
        ],
        opts,
      );
    } else {
      // Apple Silicon still uses the native entry for its Intel build.
      const entry = darwinCross && args[0] === 'build' ? [
        '-c',
        'import platform, runpy, sys\n' +
          'platform.machine = lambda: "x86_64"\n' +
          'sys.argv.pop(0)\n' +
          'runpy.run_path(sys.argv[0], run_name="__main__")',
      ] : [];
      run(python, ['-I', ...entry, 'build.py', ...args], opts);
    }
  }
  if (cross || linuxCrossDarwin || linuxCrossWindows || selfhost.active) buildPy(['clean']);
  buildPy(args);
  buildPy(['install', '--prefix', out]);
  if (selfhost.active) {
    stageSelfhostModules(build, out, tuple);
    if (options['install-into-sdk']) {
      installSelfhostRuntimeIntoSdk(out, path.resolve(options['install-into-sdk']), tuple);
    }
  }
  const lib = out + '/runtime/lib/' + tuple;
  if (iosCross) verifyIosRuntime(lib + '/libcangjie-runtime.dylib', iosCross);
  else if (ios)
    for (const name of ['libcangjie-runtime']) {
      const file = lib + '/' + name + suffix;
      const info = runCapture('otool', ['-l', file]);
      if (
        !info.includes('@rpath/' + name + suffix) ||
        !/LC_BUILD_VERSION|LC_VERSION_MIN_IPHONEOS/.test(info) ||
        runCapture('lipo', ['-archs', file]).trim() !== (arch === 'aarch64' ? 'arm64' : 'x86_64')
      )
        throw Error('wrong iOS library ' + file);
    }
  if (!cross) {
    if (windows)
      copyTree(cwd + '/src/windows_x86_64_exports.def', out + '/windows_x86_64_exports.def');
    for (const name of ['libcangjie-thread.a', 'libcangjie-aio.a']) {
      const dest = out + '/lib/' + tuple + '/' + name;
      if (!fs.existsSync(dest)) throw Error('missing ' + name);
    }
    if (linuxCrossDarwin) {
      // Sign after all strip and install steps, then verify without dlopen.
      const file = lib + '/libcangjie-runtime.dylib';
      finalizeDarwinBinary(file, darwin);
      verifyDarwinRuntime(file, darwin);
      return;
    }
    if (linuxCrossWindows) {
      // Linux cannot load the DLL, so check its headers, exports and imports instead.
      verifyWindowsRuntime(lib + '/libcangjie-runtime.dll', windowsCross);
      return;
    }
    if (darwinCross)
      checkDarwinX64(lib + '/libcangjie-runtime' + suffix, { thin: true });
    const probe = work + '/load' + platform.exe;
    fs.writeFileSync(
      work + '/load.cpp',
      [
        '#ifdef _WIN32',
        '#include <windows.h>',
        'int main(int n,char**v){auto h=LoadLibraryA(v[1]);return !(h&&GetProcAddress(h,v[2]));}',
        '#else',
        '#include <dlfcn.h>',
        '#include <cstdio>',
        'int main(int n,char**v){auto h=dlopen(v[1],RTLD_NOW);if(!h){puts(dlerror());return 1;}return !dlsym(h,v[2]);}',
        '#endif',
      ].join('\n'),
    );
    const probeCompileFlags = [];
    const probeLinkFlags = [];
    if (windows) probeLinkFlags.push('-static');
    else if (platform.os === 'linux') probeLinkFlags.push('-ldl');
    else {
      if (darwinCross) probeCompileFlags.push('-arch', 'x86_64');
      probeCompileFlags.push('-isysroot', env.SDKROOT);
    }
    const cxx = windows ? path.join(env.CJCJ_NATIVE_LLVM_BIN, 'clang++.exe') : env.CXX || 'c++';
    const source = work + '/load.cpp';
    const launcher = env.CMAKE_CXX_COMPILER_LAUNCHER;
    let input = source;
    if (launcher) {
      input = work + '/load.o';
      run(...compilerInvocation(cxx, [...probeCompileFlags, '-c', source, '-o', input], launcher));
    }
    run(cxx, [input, '-o', probe, ...probeCompileFlags, ...probeLinkFlags]);
    if (darwinCross) ensureRosetta(platform);
    for (const [name, sym] of [['libcangjie-runtime', 'CJ_MCC_HandleReturnSafepoint']])
      run(probe, [lib + '/' + name + suffix, sym], {
        env: {
          ...env,
          [platform.loader]: [lib, ...(windows ? [env.CJCJ_NATIVE_LLVM_BIN, env.PATH] : [])].join(
            path.delimiter,
          ),
        },
      });
    if (platform.os === 'linux')
      verifyLinuxElfGlibcCeiling(out, {
        hostTuple: tuple,
        requireAnchors: ['runtime/lib/' + tuple + '/libcangjie-runtime.so'],
      });
  }
}

// Keep inputs for the deferred Linux language tests outside the SDK archive.
// The C++ result and its optional gtest executable must come from this build.
function stageLanguageInputs() {
  const dest = path.resolve(options['language-inputs'], 'runtime');
  const status = build + '/gc-unit.status';
  const fields = new Map(
    fs
      .readFileSync(status, 'utf8')
      .trim()
      .split(/\r?\n/)
      .map((field) => [field.split('=')[0], field.slice(field.indexOf('=') + 1)]),
  );
  if (
    fields.get('GATE') !== 'PASS' ||
    fields.get('CPP_SUITE') !== 'PASS' ||
    fields.get('LANGUAGE_TESTS') !== 'LANGUAGE_DEFERRED'
  )
    throw Error('native C++ suite did not complete: ' + status);
  for (const rel of [
    'tests/gc_unit',
    'tests/perf_vs_official',
    'src',
    'include',
    'build/resolve_runtime_headers.py',
    'build/resolve_runtime_headers.mjs',
    'CMakebuild/compile_commands.json',
    'CMakebuild/gc-unit.status',
  ])
    copyTree(cwd + '/' + rel, dest + '/' + rel, {
      filter: (file) => !['__pycache__', 'build_standalone', '.git'].includes(path.basename(file)),
    });
  copyTree(build + '/runtime-staging/include', out + '/include');
  if (fields.get('SEGMENTED_ARRAY_MANAGED_CAN_RUN') === '1')
    copyTree(fields.get('EVIDENCE_DIR') + '/cj_gc_unit', dest + '/CMakebuild/cj_gc_unit');
}

if (['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js'].includes(cross)) buildWasmRuntime();
else buildNativeRuntime();
if (!cross && platform.os === 'linux' && options['language-inputs']) stageLanguageInputs();
}

if (main(import.meta.url)) await runBuildRuntime(parseCliArgs());
