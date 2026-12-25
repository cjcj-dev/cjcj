#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import {
  copySource,
  copyTree,
  ensureDir,
  extractArchive,
  loadPins,
  parseCliArgs,
  repo,
  rmrf,
  run,
  runCapture,
} from './common.mjs';
import { jobs } from './lib/budget.mjs';
import { darwinCompilerRtArgs, darwinCrossConfig, darwinToolchain, finalizeDarwinBinary } from './lib/darwin-cross.mjs';
import { downloadFile } from './lib/download.mjs';
import { verifyLinuxElfGlibcCeiling } from './lib/elf-glibc.mjs';
import {
  nativeBuildEnvironment,
  pathEnvironment,
  requireWindowsToolchain,
  resolveHostPython,
  resolveLinuxLlvmCompilers,
} from './lib/environment.mjs';
import { checkDarwinArch, darwinOnLinux, darwinX64OnArm, sdkPlatform, winX64OnLinux } from './lib/platforms.mjs';
import {
  batchNinjaTargets,
  externalProjectConfigureStamp,
  linksSharedLibrary,
  llvmHostTools,
  llvmShardBuildTargets,
  llvmShardWeights,
  needsExternalProjectBuild,
  objectGroupUnits,
  parseLlvmShardSpec,
  parseNinjaLibraryTargets,
  parseNinjaObjectTargets,
  partitionLlvmTargets,
  prebuiltHostToolsDir,
  rejectCostlyUnits,
  shardObjects,
} from './lib/llvm-shards.mjs';
import {
  configureWindowsCpythonSccache,
  copyWindowsCpython,
  installCjdb,
  verifyLinuxLldbRpath,
  verifyX64BuiltinsFloat16Abi,
  windowsCpythonReady,
  windowsCpythonStampPath,
  writeWindowsCpythonStamp,
} from './lib/sdk-install.mjs';
import {
  materializeSymlinks,
  windowsCrossConfig,
  windowsCrossPath,
  windowsCrossToolchain,
} from './lib/windows-cross.mjs';

const options = parseCliArgs();
const hostToolsOnly = options['host-tools-only'] === true || options['host-tools-only'] === 'true';
// Native CI and release builds do not consume ARM32 code generation. Keep it
// available for an explicit ARM32 recipe without making every LLVM build pay
// for that backend.
const arm32 = options.arm32 === true || /^(1|true|yes|on)$/i.test(String(
  options.arm32 ?? process.env.CJCJ_ENABLE_ARM32 ?? '',
));
// --llvm-shard i/K: Prepare's distributed cold-LLVM fan-out. Configure exactly like the
// full build, compile one disjoint slice of the LLVM static libraries through sccache, stop.
// (A Windows shard only swaps in the host Python interpreter, see shardWithoutCpython.)
const shard = options['llvm-shard'] === undefined ? null : parseLlvmShardSpec(options['llvm-shard']);
const platform = sdkPlatform(options.platform);
const win = platform.os === 'win32';
const mac = platform.os === 'darwin';
const linuxCrossDarwin = darwinOnLinux(platform);
const darwinCross = linuxCrossDarwin || darwinX64OnArm(platform);
const linuxCrossWindows = winX64OnLinux(platform);
const darwinLldbFlags = [
  '-DLLDB_USE_SYSTEM_DEBUGSERVER=ON',
  '-DLLDB_SKIP_DSYM=ON',
  '-DLLDB_SKIP_STRIP=ON',
];
// A Windows LLVM shard never needs the source-built CPython. The compiler's
// third_party/CMakeLists.txt hands LLVM_BUILD_ARG (the Python3_* arguments) to the cjnative
// child only for NOT WIN32, so the LLVM objects a shard compiles see no CPython path. The
// only consumer of CPython's headers, import library and EXT_SUFFIX is LLDB, whose
// ExternalProject is DEPENDS cjnative (third_party/cmake/BuildCJDB.cmake) and is therefore
// never configured by a shard. The outer configure only needs some Python 3 interpreter
// (BuildCJDB.cmake: find_package(Python3 COMPONENTS Interpreter)), so the host one serves.
// Linux and macOS keep unpacking their prebuilt Python: it is a download, not a build.
const shardWithoutCpython = win && shard !== null;
// Optional cache directory for the Windows CPython build (prepare.yml restores and saves it
// with actions/cache, keyed by `node build/ci.mjs cpython-key`). It mirrors <work>: python/
// plus the identity stamp. <work>/python itself stays where it was, so LLDB's compile
// commands, and their sccache keys, do not depend on whether the cache hit.
const cpythonCache = win && !linuxCrossWindows && process.env.CJCJ_WINDOWS_CPYTHON_CACHE
  ? path.resolve(process.env.CJCJ_WINDOWS_CPYTHON_CACHE)
  : null;
// cjcj-llvm links the vendored mimalloc privately into opt/llc/lld on Unix; libLLVM and MinGW stay untouched.
const useMimalloc = !win && process.env.CJCJ_DISABLE_MIMALLOC !== '1';
const mimallocDir = path.join(repo, 'runtime_shim/third_party/mimalloc');
const mimallocStatic = path.join(mimallocDir, 'src', 'static.c');
if (useMimalloc && mimallocDir.includes(';'))
  throw Error('mimalloc source path must not contain ";": ' + mimallocDir);
// The CMake configure call rewrites '\' to '/' for Windows paths, which would silently change a Unix path.
if (useMimalloc && mimallocDir.includes('\\'))
  throw Error('mimalloc source path must not contain "\\" on Unix: ' + mimallocDir);
if (useMimalloc && !fs.existsSync(mimallocStatic))
  throw Error('missing vendored mimalloc source: ' + mimallocStatic);
const sources = path.resolve(options.sources);
const out = path.resolve(options.out);
const work = path.resolve(options.work || out + '.build');
const compiler = sources + '/compiler';
const llvm = sources + '/llvm';
const runtime = sources + '/runtime';
const jobsCount = options.jobs || jobs;
if (hostToolsOnly) {
  const hostEnv = { ...nativeBuildEnvironment(platform), CMAKE_BUILD_PARALLEL_LEVEL: jobsCount };
  const hostLaunch = [
    '-DCMAKE_C_COMPILER_LAUNCHER=' + (hostEnv.CMAKE_C_COMPILER_LAUNCHER || ''),
    '-DCMAKE_CXX_COMPILER_LAUNCHER=' + (hostEnv.CMAKE_CXX_COMPILER_LAUNCHER || ''),
  ];
  const nativeBuild = work + '/host-tablegen';
  ensureDir(work);
  run('cmake', [
    '-G', 'Ninja', '-S', llvm + '/llvm', '-B', nativeBuild,
    '-DCMAKE_BUILD_TYPE=Release',
    '-DCMAKE_C_COMPILER=/usr/bin/clang',
    '-DCMAKE_CXX_COMPILER=/usr/bin/clang++',
    '-DLLVM_ENABLE_PROJECTS=clang;lldb',
    '-DLLVM_TARGETS_TO_BUILD=AArch64;X86',
    '-DLLVM_INCLUDE_TESTS=OFF',
    '-DCLANG_INCLUDE_TESTS=OFF',
    '-DLLDB_INCLUDE_TESTS=OFF',
    '-DLLDB_ENABLE_PYTHON=OFF',
    '-DLLDB_ENABLE_LIBEDIT=OFF',
    '-DLLDB_ENABLE_CURSES=OFF',
    '-DLLDB_ENABLE_LZMA=OFF',
    '-DLLDB_ENABLE_LIBXML2=OFF',
    '-DCANGJIE_ROOT=' + compiler,
    '-DCANGJIE_RUNTIME_SOURCE_DIR=' + runtime,
    ...hostLaunch,
  ], { env: hostEnv });
  const tools = llvmHostTools(false);
  run('cmake', ['--build', nativeBuild, '--target', ...tools, '-j', jobsCount], { env: hostEnv });
  ensureDir(out);
  for (const name of tools) copyTree(nativeBuild + '/bin/' + name, out + '/' + name);
  console.log(`HOST-TOOLS ready in ${out}: ${tools.join(', ')}`);
  process.exit(0);
}
const darwin = linuxCrossDarwin ? darwinCrossConfig(platform, work) : null;
const windowsCross = linuxCrossWindows
  ? windowsCrossConfig(options['windows-toolchain'] || requireWindowsToolchain('the Windows LLVM build'))
  : null;
// The compiler checkout under --sources supplies CMake toolchains, LLDB/CJDB targets
// and cangjie-ast-support. Stdlib and extras builds that take --include use
// its C++ definition of AttributeInfo in include/cangjie/CHIR/IR/AttributeInfo.h.
// The shim uses LLVM headers directly and requires no CANGJIE_CPP_SRC override.
const build = work + '/compiler';
const native = out + '/third_party/llvm';
const llvmBuild = build + '/third_party/cjnative-prefix/src/cjnative-build';
const sha = runCapture('git', ['-C', llvm, 'rev-parse', 'HEAD']).trim();
const pins = loadPins().toolchains;
const python = work + '/python';
const hostPython = darwinCross || linuxCrossWindows ? work + '/host-python' : python;
const xml = work + '/xml2';
await stageThirdPartyInputs();
const mingw = windowsCross?.mingw ?? (win ? requireWindowsToolchain('the Windows LLVM build') : null);
// Only a Windows host may put llvm-mingw first on PATH; see windowsCrossPath for a Linux host.
const bin = win && !linuxCrossWindows ? path.join(mingw, 'bin') : null;
function hostCompiler(name) {
  if (linuxCrossWindows) return name === 'clang' ? windowsCross.cc : windowsCross.cxx;
  if (win) return `${bin}/${name}.exe`;
  if (linuxCrossDarwin) return name === 'clang' ? darwin.cc : darwin.cxx;
  if (mac) return `/usr/bin/${name}`;
  return name;
}
// System directory holding libedit when it can be bundled from the host.
function systemLibeditDirectory() {
  if (win || linuxCrossDarwin) return null;
  if (mac) return '/usr/lib';
  for (const [cmd, args] of [
    ['clang', ['-print-file-name=libedit.so']],
    ['cc', ['-print-file-name=libedit.so']],
    ['pkg-config', ['--variable=libdir', 'libedit']],
  ]) {
    try {
      const out = runCapture(cmd, args).trim();
      if (!out || out === 'libedit.so') continue;
      const dir = out.endsWith('.so') || out.includes('.so.') ? path.dirname(out) : out;
      if (dir && fs.existsSync(dir)) return dir;
    } catch {}
  }
  const fallback = [
    '/usr/lib/' + (platform.arch === 'arm64' ? 'aarch64' : 'x86_64') + '-linux-gnu',
    '/usr/lib64',
    '/usr/lib',
  ].find((dir) => fs.existsSync(dir));
  return fallback || '/usr/lib';
}
function pythonLibrarySuffix() {
  if (win) return '/libs/python311.lib';
  if (mac) return '/lib/libpython3.11.dylib';
  return '/lib/libpython3.11.so';
}
function compilerRtBuiltins() {
  if (mac) return ['libclang_rt.osx.a'];
  if (platform.arch === 'x64') return ['libclang_rt-builtins.a'];
  return [];
}
const pyExe = shardWithoutCpython
  ? await resolveHostPython()
  : hostPython + (win && !linuxCrossWindows ? '/python.exe' : '/bin/python3');
const libeditDirectory = systemLibeditDirectory();
const env = {
  ...nativeBuildEnvironment(platform),
  TARGET_PYTHON_PATH: hostPython,
  CMAKE_BUILD_PARALLEL_LEVEL: jobsCount,
};
if (linuxCrossWindows) env.PATH = windowsCrossPath(windowsCross, work, env.PATH);
env.PATH = [bin, darwin?.bin, darwin && darwin.prefix + '/bin', hostPython + (bin ? '' : '/bin'), env.PATH]
  .filter(Boolean).join(path.delimiter);
if (!win || linuxCrossWindows) env[linuxCrossDarwin || linuxCrossWindows ? 'LD_LIBRARY_PATH' : platform.loader] =
  [hostPython + '/lib', libeditDirectory].filter(Boolean).join(':');
const linuxNativeCompilers =
  !linuxCrossWindows && !win && !linuxCrossDarwin && !mac
    ? resolveLinuxLlvmCompilers(platform, env)
    : null;
const cc = linuxNativeCompilers ? linuxNativeCompilers.cc : hostCompiler('clang');
const cxx = linuxNativeCompilers ? linuxNativeCompilers.cxx : hostCompiler('clang++');
if (linuxCrossDarwin) {
  const lib = python + pythonLibrarySuffix();
  const id = runCapture(darwin.otool, ['-D', lib]).trim().split('\n').at(-1);
  if (id !== '@rpath/libpython3.11.dylib')
    finalizeDarwinBinary(lib, darwin, ['-id', '@rpath/libpython3.11.dylib']);
}

function darwinPythonSuffix() {
  const config = python + '/lib/python3.11/_sysconfigdata__darwin_darwin.py';
  const data = fs.existsSync(config) ? fs.readFileSync(config, 'utf8') : '';
  return /['"]EXT_SUFFIX['"]\s*:\s*['"](\.[\w.-]+-darwin\.so)['"]/.exec(data)?.[1]
    ?? '.cpython-311-darwin.so';
}

// EXT_SUFFIX only reaches LLDB's configure, which a shard never runs (see shardWithoutCpython).
const conf = linuxCrossDarwin ? darwinPythonSuffix() : shardWithoutCpython
  ? ''
  : linuxCrossWindows ? '.cp311-win_amd64.pyd'
  : runCapture(
      pyExe,
      [
        '-I',
        '-c',
        'import sys,sysconfig,ssl,_ctypes; assert sys.version_info[:2]==(3,11); print(sysconfig.get_config_var("EXT_SUFFIX"))',
      ],
      { env },
    ).trim();
const pyArgs = [
  '-DPython3_EXECUTABLE=' + pyExe,
  '-DPython3_INCLUDE_DIR=' + python + (win ? '/include' : '/include/python3.11'),
  '-DPython3_LIBRARY=' + python + pythonLibrarySuffix(),
  ...(linuxCrossDarwin ? [
    '-DPython3_INCLUDE_DIRS=' + python + '/include/python3.11',
    '-DPython3_LIBRARIES=' + python + pythonLibrarySuffix(),
  ] : []),
  // Without the plural names LLDB's FindPythonAndSwig searches for a target interpreter to run.
  ...(linuxCrossWindows ? [
    '-DPython3_INCLUDE_DIRS=' + python + '/include',
    '-DPython3_LIBRARIES=' + python + pythonLibrarySuffix(),
  ] : []),
];
const launch = [
  '-DCMAKE_C_COMPILER_LAUNCHER=' + (env.CMAKE_C_COMPILER_LAUNCHER || ''),
  '-DCMAKE_CXX_COMPILER_LAUNCHER=' + (env.CMAKE_CXX_COMPILER_LAUNCHER || ''),
];
const ar = linuxCrossWindows
  ? ['-DCMAKE_AR=' + windowsCross.ar, '-DCMAKE_RANLIB=' + windowsCross.ranlib]
  : win
  ? ['-DCMAKE_AR=' + bin + '/llvm-ar.exe', '-DCMAKE_RANLIB=' + bin + '/llvm-ranlib.exe']
  : [];
const llvmTarget = buildAndInstallLlvm();
if (shard) {
  console.log(`LLVM-SHARD ${shard.index}/${shard.count} done; the assemble job installs and verifies`);
  process.exit(0);
}
buildAndInstallCangjiePasses(llvmTarget);
if (darwin?.appleArch === 'arm64') signInstalledMachO(out);
bundlePythonAndLldb();
// Internal self-host handoff that build-compiler.mjs links into cjc (CJCJ_LLVM_SHIM_O); it must
// match SELF_HOST_LLVM_SHIM in build/package/layout.mjs.
const shimDirectory = native + '/runtime_shim';
const object = shimDirectory + '/cjselfhost_llvmshim.o';
buildLlvmShim();
// Linux cannot run the .exe tools of this build; llvm-mingw has host builds of the same readers.
const tool = (name) => linuxCrossWindows
  ? windowsCross.bin + '/' + name
  : llvmBuild + '/bin/' + name + platform.exe;
const nm = (...args) => runCapture(darwin?.nm ?? (darwinCross ? 'llvm-nm' : tool('llvm-nm')), args, { env });
const library = native + '/' + platform.llvmDirectory + '/' + platform.llvmLibrary;
// Linux ships the versioned ELF soname selected by LLVM_VERSION.
if (platform.os === 'linux' && !library.endsWith('/' + platform.llvmLibrary))
  throw Error('unexpected LLVM shared library name: ' + library);
verifyNativeBinaries();
verifyShimExports();
verifyInstalledLibraries();

// Copy the bounds/flatbuffers sources into the compiler tree and unpack libxml2 and Python.
async function stageThirdPartyInputs() {
  ensureDir(work);
  for (const name of ['bounds', 'flatbuffers'])
    copySource(
      sources + '/' + name,
      compiler + '/third_party/' + (name === 'bounds' ? 'boundscheck' : name),
    );
  async function unpack(pin, dest, strip, args = []) {
    const archive = work + '/' + path.basename(new URL(pin.url).pathname);
    await downloadFile(pin.url, archive, pin);
    extractArchive(archive, dest, [...(strip ? ['--strip-components=1'] : []), ...args]);
  }
  await unpack(pins.libxml2, xml, true);
  const pyPin = pins.python[linuxCrossWindows ? 'windows-x64-pbs' : win ? 'windows-x64-source' : platform.key];
  if (shardWithoutCpython) {
    console.log('LLVM-SHARD: skipping the Windows CPython build; only LLDB (never built by a shard) uses it');
  } else if (linuxCrossWindows) {
    // MSBuild needs Windows, so bundle the prebuilt CPython. LLDB's configure and SWIG steps run
    // the Linux build of the same minor version.
    await unpack(pyPin, python, true);
    const hostPin = pins.python['linux-x64'];
    await unpack(hostPin, hostPython, true,
      ['bin', 'lib', 'include', 'share'].map((dir) => hostPin.prefix + '/' + dir));
  } else if (win && windowsCpythonReady(work, pyPin)) {
    // Left by an earlier build in this --work.
    console.log('Reusing the Windows CPython ' + pyPin.version + ' build in ' + python);
  } else if (win && cpythonCache && copyWindowsCpython(cpythonCache, work, pyPin)) {
    console.log('Restored the Windows CPython ' + pyPin.version + ' build from ' + cpythonCache);
  } else if (win) {
    // Never build on top of a partial or foreign prefix: the stamp is written only below.
    rmrf(windowsCpythonStampPath(work));
    rmrf(python);
    const cwd = work + '/cpython';
    const env = pathEnvironment(process.env, platform);
    const selected = {
      PYTHON: await resolveHostPython(),
      MSBUILD: runCapture('where.exe', ['msbuild.exe']).trim().split(/\r?\n/)[0],
      IncludeTkinter: 'false',
      IncludeCTypes: 'true',
      IncludeSSL: 'true',
      IncludeLibffi: 'true',
      IncludeExternals: 'true',
    };
    const clear = new Set([
      'PYTHONHOME',
      'PYTHONPATH',
      'VIRTUAL_ENV',
      ...Object.keys(selected).map((key) => key.toUpperCase()),
    ]);
    for (const key of Object.keys(env)) if (clear.has(key.toUpperCase())) delete env[key];
    Object.assign(env, selected);
    const opts = { cwd, env, windowsVerbatimArguments: true };
    await unpack(pyPin, cwd, true);
    const cacheFlags = configureWindowsCpythonSccache(env.SCCACHE_PATH, work, cwd);
    const msbuild = env.MSBUILD;
    const version = runCapture(msbuild, ['-nologo', '-version'], { cwd, env }).trim();
    const toolset =
      Number(version.split('.')[0]) >= 18
        ? runCapture(
            msbuild,
            [
              'PCbuild/pythoncore.vcxproj',
              '-nologo',
              '-p:Configuration=Release',
              '-p:Platform=x64',
              '-getProperty:DefaultPlatformToolset',
            ],
            { cwd, env },
          ).trim()
        : null;
    if (toolset && !/^v\d+$/.test(toolset)) throw Error('invalid VS toolset ' + toolset);
    for (const batch of [
      'call PCbuild\\get_externals.bat --no-tkinter',
      'call PCbuild\\build.bat -p x64 -c Release -e --no-tkinter -M /m:' +
        jobsCount +
        ' "/p:KillPython=false"' +
        (toolset ? ' "/p:PlatformToolset=' + toolset + '"' : '') +
        (cacheFlags.length ? ' ' + cacheFlags.join(' ') : ''),
    ])
      run(process.env.ComSpec || 'cmd.exe', ['/d', '/s', '/c', batch], opts);
    run(
      cwd + '/PCbuild/amd64/python.exe',
      [
        '-B',
        cwd + '/PC/layout',
        '--source',
        cwd,
        '--build',
        cwd + '/PCbuild/amd64',
        '--arch',
        'amd64',
        '--copy',
        python,
        '--temp',
        work + '/layout-temp',
        '--include-dev',
        '--include-stable',
      ],
      { cwd, env },
    );
    writeWindowsCpythonStamp(work, pyPin);
    // Snapshot the fresh layout before anything runs it (no __pycache__) for the cache save.
    if (cpythonCache && !copyWindowsCpython(work, cpythonCache, pyPin))
      console.log('::warning::not caching the Windows CPython build: ' + python + ' lacks an expected file');
  } else {
    await unpack(
      pyPin,
      python,
      !!pyPin.prefix,
      ['bin', 'lib', 'include', 'share'].map((dir) => (pyPin.prefix || '.') + '/' + dir),
    );
    if (darwinCross) {
      const hostPin = pins.python[linuxCrossDarwin ? 'linux-x64' : 'darwin-arm64'];
      await unpack(hostPin, hostPython, true, [
        ...['bin', 'lib', 'include', 'share'].map((dir) => hostPin.prefix + '/' + dir),
      ]);
    }
  }
}

function buildHostTablegens() {
  const nativeBuild = work + '/host-tablegen';
  run('cmake', [
    '-G', 'Ninja', '-S', llvm + '/llvm', '-B', nativeBuild,
    '-DCMAKE_BUILD_TYPE=Release',
    ...(linuxCrossDarwin || linuxCrossWindows ? [] : ['-DCMAKE_OSX_ARCHITECTURES=arm64', ...darwinLldbFlags]),
    '-DCMAKE_C_COMPILER=' + (linuxCrossWindows ? '/usr/bin/clang' : cc),
    '-DCMAKE_CXX_COMPILER=' + (linuxCrossWindows ? '/usr/bin/clang++' : cxx),
    '-DLLVM_ENABLE_PROJECTS=' + (shard ? 'clang' : 'clang;lldb'),
    '-DLLVM_TARGETS_TO_BUILD=AArch64;X86',
    '-DLLVM_INCLUDE_TESTS=OFF',
    '-DCLANG_INCLUDE_TESTS=OFF',
    '-DLLDB_INCLUDE_TESTS=OFF',
    '-DLLDB_ENABLE_PYTHON=OFF',
    '-DLLDB_ENABLE_LIBEDIT=OFF',
    '-DLLDB_ENABLE_CURSES=OFF',
    '-DLLDB_ENABLE_LZMA=OFF',
    '-DLLDB_ENABLE_LIBXML2=OFF',
    '-DCANGJIE_ROOT=' + compiler,
    '-DCANGJIE_RUNTIME_SOURCE_DIR=' + runtime,
    ...launch,
  ], { env });
  run('cmake', [
    '--build', nativeBuild, '--target', ...llvmHostTools(shard !== null),
    '-j', jobsCount,
  ], { env });
  return nativeBuild + '/bin';
}

// Configure, build and install the cjnative LLVM toolchain (clang, lld, lldb and tools).
function buildAndInstallLlvm() {
  const triple = 'x86_64-apple-darwin';
  let toolchain =
    compiler + '/cmake/' + (win ? 'mingw_x86_64' : platform.platform) + '_toolchain.cmake';
  const targetArgs = linuxCrossDarwin ? [
    '-DLLVM_HOST_TRIPLE=' + platform.triple,
    '-DLLVM_DEFAULT_TARGET_TRIPLE=' + platform.triple,
  ] : darwinCross
    ? [
        '-DCMAKE_OSX_ARCHITECTURES=x86_64',
        '-DCMAKE_APPLE_SILICON_PROCESSOR=x86_64',
        '-DLLVM_HOST_TRIPLE=' + triple,
        '-DLLVM_DEFAULT_TARGET_TRIPLE=' + triple,
        '-DCMAKE_SYSTEM_PROCESSOR=x86_64',
      ]
    : [];
  if (linuxCrossDarwin) {
    const wrapper = work + '/linux_cross_darwin_' + platform.arch + '_toolchain.cmake';
    fs.writeFileSync(wrapper, darwinToolchain(darwin, toolchain));
    toolchain = wrapper;
  } else if (linuxCrossWindows) {
    const wrapper = work + '/linux_cross_windows_x64_toolchain.cmake';
    fs.writeFileSync(wrapper, windowsCrossToolchain(windowsCross, toolchain));
    toolchain = wrapper;
  } else if (darwinCross) {
    // Keep the target architecture in the target toolchain. The compiler CMake
    // tree will build a second, host-native flatc for its schema generators.
    const wrapper = work + '/darwin_x86_64_cross_toolchain.cmake';
    fs.writeFileSync(
      wrapper,
      'set(CMAKE_OSX_ARCHITECTURES "x86_64" CACHE STRING "" FORCE)\ninclude("' +
        toolchain +
        '")\n',
    );
    toolchain = wrapper;
  }
  const prebuiltTools = darwinCross || linuxCrossWindows
    ? prebuiltHostToolsDir(options['host-tools'] || process.env.CJCJ_HOST_TABLEGEN_DIR, shard !== null)
    : null;
  if (prebuiltTools) console.log('Reusing prebuilt host tablegen tools from ' + prebuiltTools);
  const hostTablegen = prebuiltTools || (darwinCross || linuxCrossWindows ? buildHostTablegens() : null);
  const childToolchain = linuxCrossDarwin || linuxCrossWindows ? ['-DCMAKE_TOOLCHAIN_FILE=' + toolchain] : [];
  const child = [
    ...targetArgs,
    ...childToolchain,
    ...(linuxCrossDarwin ? [
      ...darwinCompilerRtArgs(darwin),
      '-DCROSS_TOOLCHAIN_FLAGS_LLVM_NATIVE=-Wno-dev|-Wno-deprecated',
    ] : []),
    ...(hostTablegen ? [
      '-DLLVM_TABLEGEN=' + hostTablegen + '/llvm-tblgen',
      '-DCLANG_TABLEGEN=' + hostTablegen + '/clang-tblgen',
      // Without this LLVM configures and builds a second, nested NATIVE/ tree for llvm-config.
      '-DLLVM_NATIVE_TOOL_DIR=' + hostTablegen,
    ] : []),
    // Tool aliases must be copies: a Windows SDK archive cannot carry Unix symlinks.
    ...(linuxCrossWindows ? ['-DLLVM_USE_SYMLINKS=OFF'] : []),
    ...launch,
    '-DLLVM_PARALLEL_LINK_JOBS=1',
    '-DLLVM_TARGETS_TO_BUILD=' + (arm32 ? 'ARM|AArch64|X86|WebAssembly' : 'AArch64|X86|WebAssembly'),
    '-DCLANG_ENABLE_STATIC_ANALYZER=OFF',
    '-DCLANG_ENABLE_ARCMT=OFF',
    // libLLVM must not depend on the system libxml2 (verifyNativeBinaries rejects it).
    '-DLLVM_ENABLE_LIBXML2=OFF',
    '-DLLVM_ENABLE_BINDINGS=OFF',
    '-DLLVM_ENABLE_OCAMLDOC=OFF',
    '-DLLVM_INCLUDE_TESTS=OFF',
    '-DLLVM_INCLUDE_EXAMPLES=OFF',
    '-DLLVM_INCLUDE_BENCHMARKS=OFF',
    '-DLLVM_INCLUDE_DOCS=OFF',
    // FileCheck, not, count, llvm-lit, llvm-locstats: only the (disabled) tests use them.
    '-DLLVM_INCLUDE_UTILS=OFF',
    '-DLLVM_BUILD_UTILS=OFF',
    '-DCLANG_INCLUDE_TESTS=OFF',
    '-DCLANG_INCLUDE_DOCS=OFF',
    ...unusedToolFlags(),
    '-DCJ_LLVM_COMMIT=' + sha,
    '-DCANGJIE_RUNTIME_SOURCE_DIR=' + runtime,
    ...(win ? ['-DCOMPILER_RT_INCLUDE_TESTS=OFF', '-DLLVM_SPLIT_LLVM_DYLIB=ON'] : []),
    // An empty value clears a CJ_MIMALLOC_SOURCE_DIR cached by an earlier enabled build in the same --work.
    ...(win ? [] : ['-DCJ_MIMALLOC_SOURCE_DIR=' + (useMimalloc ? mimallocDir : '')]),
  ];
  const lldb = [
    ...targetArgs,
    ...childToolchain,
    ...(mac ? [
      ...darwinLldbFlags,
      '-DLLDB_ENABLE_PYTHON=ON',
      // Link the interpreter into liblldb and resolve its Python dependency
      // via the sibling SDK prefix without probing host Python at runtime.
      '-DLLDB_ENABLE_DYNAMIC_SCRIPTINTERPRETERS=OFF',
    ] : []),
    ...(linuxCrossDarwin ? [
      '-DLLDB_ENABLE_SWIG=ON',
      // Untyped values become absolute FILEPATHs when LLDB calls find_library.
      '-DSECURITY_FRAMEWORK:STRING=-framework Security',
      '-DCMAKE_INSTALL_RPATH=@loader_path/../lib|@loader_path/../../python/lib',
    ] : []),
    ...(linuxCrossWindows ? [
      '-DLLVM_USE_SYMLINKS=OFF',
      '-DLLDB_ENABLE_SWIG=ON',
      '-DLLDB_ENABLE_PYTHON=ON',
      '-DLLDB_ENABLE_DYNAMIC_SCRIPTINTERPRETERS=OFF',
      // LLDB derives these from the interpreter it finds, which is the Linux one here.
      '-DLLDB_PYTHON_RUNTIME_LIBRARY_FILENAME=python311.dll',
      '-DLLDB_PYTHON_EXE_RELATIVE_PATH=python.exe',
    ] : []),
    ...ar,
    ...pyArgs,
    ...launch,
    '-DLLVM_PARALLEL_LINK_JOBS=1',
    '-DLLDB_INCLUDE_TESTS=OFF',
    '-DLLDB_ENABLE_LIBEDIT=OFF',
    '-DLLDB_ENABLE_CURSES=OFF',
    '-DLLDB_ENABLE_LZMA=OFF',
    '-DLLDB_EMBED_PYTHON_HOME=ON',
    '-DLLDB_PYTHON_HOME=../../python',
    '-DLLDB_PYTHON_EXT_SUFFIX=' + conf,
    '-DClang_DIR=' + llvmBuild + '/lib/cmake/clang',
    '-DLLVM_TABLEGEN=' + (hostTablegen || llvmBuild + '/bin') + '/llvm-tblgen' + (linuxCrossWindows ? '' : platform.exe),
    ...(hostTablegen ? ['-DLLDB_TABLEGEN_EXE=' + hostTablegen + '/lldb-tblgen'] : []),
    '-DLIBXML2_INCLUDE_DIR=' + build + '/third_party/xml2/include/libxml2',
    '-DLIBXML2_LIBRARY=' +
      build +
      '/third_party/xml2/lib/libxml2' +
      (win ? '.dll.a' : platform.shared),
  ];
  const args = [
    '-G',
    'Ninja',
    '-S',
    compiler,
    '-B',
    build,
    '-DCMAKE_BUILD_TYPE=Release',
    '-DCMAKE_TOOLCHAIN_FILE=' + toolchain,
    '-DCMAKE_C_COMPILER=' + cc,
    '-DCMAKE_CXX_COMPILER=' + cxx,
    ...launch,
    ...ar,
    '-DCANGJIE_BUILD_CJC=ON',
    '-DCANGJIE_BUILD_STD_SUPPORT=ON',
    '-DCANGJIE_BUILD_CJDB=ON',
    '-DCANGJIE_BUILD_TESTS=OFF',
    ...(darwinCross || linuxCrossWindows ? ['-DCANGJIE_SKIP_BUILD_CLANG_RT=OFF'] : []),
    '-DCJCJ_NATIVE_NODE=' + process.execPath,
    '-DCJ_LLVM_COMMIT=' + sha,
    '-DCANGJIE_CJNATIVE_SOURCE_DIR=' + llvm,
    '-DCANGJIE_RUNTIME_SOURCE_DIR=' + runtime,
    '-DCANGJIE_XML2_SOURCE_DIR=' + xml,
    '-DCANGJIE_LLVM_BUILD_TYPE=Release',
    '-DCANGJIE_CJDB_BUILD_TYPE=Release',
    '-DCANGJIE_LLVM_BUILD_ARGS=' + child.join(';'),
    '-DCJCJ_LLDB_ARGS=' + lldb.join(';'),
    '-DLLVM_BUILD_ARG=' + pyArgs.join(';'),
    pyArgs[0],
    '-DCMAKE_PREFIX_PATH=' +
      [python, build + '/third_party/xml2', ...(!win ? ['/usr'] : [])].join(';'),
    ...(win
      ? [
          '-DCANGJIE_TOOLCHAIN_RUNTIME_FILES=' +
            ['libc++.dll', 'libunwind.dll']
              .map((tool) => mingw + '/x86_64-w64-mingw32/bin/' + tool)
              .join(';'),
        ]
      : []),
    '-DCANGJIE_LINK_JOB_POOL=1',
    '-DCMAKE_INSTALL_PREFIX=' + out,
  ];
  const cmake = (...args) => run('cmake', args, { env });
  cmake(...args.map((arg) => arg.replaceAll('\\', '/')));
  if (shard) {
    warmLlvmShard();
    return { toolchain, targetArgs };
  }
  cmake(
    '--build',
    build,
    '--target',
    'lldb',
    'cangjie-ast-support',
    ...(win ? [] : ['cjdb', 'lldb-cangjie-lsp', 'lldb-cangjie-frontend']),
    '-j',
    jobsCount,
  );
  cmake('--build', build, '-j', jobsCount);
  cmake('--install', build);
  for (const component of ['clang', 'clang-resource-headers', 'llvm-headers'])
    cmake('--install', llvmBuild, '--prefix', native, '--component', component);
  for (const name of ['llvm-ar', 'llvm-ranlib', 'llvm-nm', 'wasm-ld'])
    if (!fs.existsSync(native + '/bin/' + name + platform.exe))
      copyTree(
        fs.realpathSync(llvmBuild + '/bin/' + (name === 'wasm-ld' ? 'lld' : name) + platform.exe),
        native + '/bin/' + name + platform.exe,
      );
  return { toolchain, targetArgs };
}

// Build the passes with the same toolchain, compilers, archiver and target flags as LLVM, so
// Darwin x64 cross builds and Windows MinGW builds produce libcjcj-llvm-passes.a and the
// libcjcj-llvm-passes-plugin module for the target rather than the build host.
function buildAndInstallCangjiePasses({ toolchain, targetArgs }) {
  const source = fs.existsSync(sources + '/llvm_passes')
    ? sources + '/llvm_passes'
    : repo + '/llvm_passes';
  if (!fs.existsSync(source + '/CMakeLists.txt'))
    throw Error('missing llvm_passes CMake project: ' + source);
  const passBuild = work + '/cjcj-llvm-passes';
  run('cmake', [
    '-G', 'Ninja', '-S', source, '-B', passBuild,
    '-DCMAKE_BUILD_TYPE=Release',
    '-DLLVM_DIR=' + llvmBuild + '/lib/cmake/llvm',
    '-DCMAKE_PREFIX_PATH=' + llvmBuild,
    '-DCMAKE_INSTALL_PREFIX=' + native,
    '-DCMAKE_TOOLCHAIN_FILE=' + toolchain,
    '-DCMAKE_C_COMPILER=' + cc,
    '-DCMAKE_CXX_COMPILER=' + cxx,
    ...targetArgs,
    ...ar,
    ...launch,
  ].map((arg) => arg.replaceAll('\\', '/')), { env });
  run('cmake', ['--build', passBuild, '--parallel', jobsCount], { env });
  run('cmake', ['--install', passBuild], { env });
}

// Shard mode: drive the outer build to the cjnative ExternalProject's configure step (found
// in the generated ninja graph, not guessed), then compile this shard's LLVM objects and its part of
// cangjie-compiler's own objects.
function warmLlvmShard() {
  const stamp = externalProjectConfigureStamp(runCapture('ninja', ['-C', build, '-t', 'targets', 'all'], { env }), 'cjnative');
  run('cmake', ['--build', build, '--target', stamp, '-j', String(jobsCount)], { env });
  const listing = runCapture('ninja', ['-C', llvmBuild, '-t', 'targets', 'all'], { env });
  const libraries = parseNinjaLibraryTargets(listing);
  const objectTargets = parseNinjaObjectTargets(listing);
  // lld's objects wait for the linked libLLVM, so one lld library in a shard made that shard compile
  // nearly all of LLVM again. native-base, which links libLLVM anyway, compiles those few objects.
  const units = rejectCostlyUnits([...libraries, ...objectGroupUnits(libraries, objectTargets)], (some) =>
    linksSharedLibrary(ninjaCommands(llvmBuild, some.map((unit) => llvmShardBuildTargets([unit], objectTargets)[0]))));
  const shards = partitionLlvmTargets(units, shard.count, objectTargets);
  const mine = shards[shard.index - 1];
  // Object targets, not archives: an archive target would also build every library it links.
  const targets = llvmShardBuildTargets(mine, objectTargets);
  console.log(
    `LLVM-SHARD ${shard.index}/${shard.count}: ${mine.length} of ${units.length} libraries and object groups, ` +
      `${targets.length} targets (objects per shard: ${llvmShardWeights(shards, objectTargets).join(' ')})`,
  );
  for (const batch of batchNinjaTargets(targets))
    run('cmake', ['--build', llvmBuild, '--target', ...batch, '-j', String(jobsCount)], { env });
  warmCompilerObjects();
}

// cangjie-compiler's parser, sema, CHIR and support objects do not include LLVM headers. The targets
// that do (CodeGen, Driver, Macro, ...) depend on the finished cjnative project and stay in native-base.
function warmCompilerObjects() {
  const groups = parseNinjaObjectTargets(runCapture('ninja', ['-C', build, '-t', 'targets', 'all'], { env }));
  const objects = [...groups.values()]
    .filter((group) => !needsExternalProjectBuild(ninjaCommands(build, [group[0]]), 'cjnative'))
    .flat();
  const targets = shardObjects(objects, shard);
  console.log(`LLVM-SHARD ${shard.index}/${shard.count}: ${targets.length} of ${objects.length} cangjie-compiler objects`);
  for (const batch of batchNinjaTargets(targets))
    run('cmake', ['--build', build, '--target', ...batch, '-j', String(jobsCount)], { env });
}

function ninjaCommands(directory, targets) {
  return runCapture('ninja', ['-C', directory, '-t', 'commands', ...targets], { env });
}

// LLVM/Clang command-line tools that nothing installs or runs. The default `all` target would
// otherwise compile them (LLVM_BUILD_TOOLS stays ON so the kept tools keep their install rules).
// Kept: everything cangjie-compiler's LLVM_BIN_INSTALL_PATTERN ships (opt, llc, lld, lli, llvm-ar,
// llvm-as, llvm-dis, llvm-link, llvm-lto, llvm-lto2, llvm-cov, llvm-profdata, llvm-profgen,
// llvm-objcopy, llvm-objdump, llvm-symbolizer), llvm-nm/llvm-config for compile_rtlib and the checks
// below, libLLVM/libLTO/libRemarks, and the clang driver with libclang/libclang-cpp.
// llvm-readobj stays on Windows for the libLLVM COFF export check. llvm-dwarfdump can go because
// LLVM_INCLUDE_UTILS=OFF drops its only dependent, utils/llvm-locstats.
// LLVM_TOOL_<NAME>_BUILD=OFF skips the tool's subdirectory on every platform.
function unusedToolFlags() {
  const llvmTools = [
    'bugpoint',
    'bugpoint-passes',
    'dsymutil',
    'dxil-dis',
    'llubi',
    'llvm-as-fuzzer',
    'llvm-bcanalyzer',
    'llvm-c-test',
    'llvm-cas',
    'llvm-cas-fuzzer',
    'llvm-cat',
    'llvm-cfi-verify',
    'llvm-cgdata',
    'llvm-ctxprof-util',
    'llvm-cvtres',
    'llvm-cxxdump',
    'llvm-cxxfilt',
    'llvm-cxxmap',
    'llvm-debuginfo-analyzer',
    'llvm-debuginfod',
    'llvm-debuginfod-find',
    'llvm-diff',
    'llvm-dis-fuzzer',
    'llvm-dlang-demangle-fuzzer',
    'llvm-dwarfdump',
    'llvm-dwarfutil',
    'llvm-dwp',
    'llvm-exegesis',
    'llvm-extract',
    'llvm-gpu-loader',
    'llvm-gsymutil',
    'llvm-ifs',
    'llvm-ir2vec',
    'llvm-isel-fuzzer',
    'llvm-itanium-demangle-fuzzer',
    'llvm-jitlink',
    'llvm-libtool-darwin',
    'llvm-lipo',
    'llvm-mc',
    'llvm-mc-assemble-fuzzer',
    'llvm-mc-disassemble-fuzzer',
    'llvm-mca',
    'llvm-microsoft-demangle-fuzzer',
    'llvm-ml',
    'llvm-modextract',
    'llvm-mt',
    'llvm-offload-binary',
    'llvm-offload-wrapper',
    'llvm-opt-fuzzer',
    'llvm-opt-report',
    'llvm-pdbutil',
    'llvm-rc',
    ...(win ? [] : ['llvm-readobj']),
    'llvm-readtapi',
    'llvm-reduce',
    'llvm-remark-size-diff',
    'llvm-remarkutil',
    'llvm-rtdyld',
    'llvm-rust-demangle-fuzzer',
    'llvm-sim',
    'llvm-size',
    'llvm-special-case-list-fuzzer',
    'llvm-split',
    'llvm-stress',
    'llvm-strings',
    'llvm-tapi-diff',
    'llvm-tli-checker',
    'llvm-undname',
    'llvm-xray',
    'llvm-yaml-numeric-parser-fuzzer',
    'llvm-yaml-parser-fuzzer',
    'obj2yaml',
    'sancov',
    'sanstats',
    'split-file',
    'verify-uselistorder',
    'vfabi-demangle-fuzzer',
    'yaml2obj',
  ];
  const clangTools = [
    'amdgpu-arch',
    'apinotes-test',
    'c-index-test',
    'clang-check',
    'clang-diff',
    'clang-extdef-mapping',
    'clang-format',
    'clang-format-vs',
    'clang-fuzzer',
    'clang-import-test',
    'clang-installapi',
    'clang-linker-wrapper',
    'clang-nvlink-wrapper',
    'clang-offload-bundler',
    'clang-offload-packager',
    'clang-offload-wrapper',
    'clang-refactor',
    'clang-rename',
    'clang-repl',
    'clang-scan-deps',
    'clang-ssaf-analyzer',
    'clang-ssaf-format',
    'clang-ssaf-linker',
    'clang-sycl-linker',
    'diagtool',
    'offload-arch',
  ];
  const off = (project) => (name) =>
    '-D' + project + '_TOOL_' + name.toUpperCase().replaceAll('-', '_') + '_BUILD=OFF';
  return [...llvmTools.map(off('LLVM')), ...clangTools.map(off('CLANG'))];
}

// CMake install rules in the child projects can edit rpaths or strip binaries.
// A stale signature still has LC_CODE_SIGNATURE, so sign every installed thin
// Mach-O executable, dylib and bundle after those rules have finished.
function signInstalledMachO(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      if (file !== out + '/third_party/python') signInstalledMachO(file);
    } else if (entry.isFile() && (/\.(dylib|so)$/.test(file) || (fs.statSync(file).mode & 0o111))) {
      const header = Buffer.alloc(16);
      const fd = fs.openSync(file, 'r');
      try {
        fs.readSync(fd, header);
      } finally {
        fs.closeSync(fd);
      }
      if (header.readUInt32LE(0) === 0xfeedfacf && [2, 6, 8].includes(header.readUInt32LE(12)))
        finalizeDarwinBinary(file, darwin);
    }
  }
}

// Bundle Python, the LLDB Python bindings, cjdb and libedit next to LLVM and fix their library
// references.
function bundlePythonAndLldb() {
  const pyOut = out + '/third_party/python';
  // python-build-standalone's Windows archive ships debug symbols that the SDK does not need.
  copyTree(python, pyOut, linuxCrossWindows ? { filter: (file) => !/\.pdb$/i.test(file) } : {});
  installCjdb(out, platform);
  const site = win ? 'Lib/site-packages' : 'lib/python3.11/site-packages';
  const lldbPackage = pyOut + '/' + site + '/lldb';
  const installed = [
    native + '/' + site,
    native + '/lib/python3.11/site-packages',
    build + '/third_party/lldb-build/' + site,
  ]
    .map((searchDir) => searchDir + '/lldb')
    .find((candidate) => fs.existsSync(candidate));
  if (!installed) throw Error('missing LLDB Python module lldb');
  copyTree(installed, lldbPackage);
  // Unix LLDB installs relative links to its library and argument dumper. The
  // Python prefix is a sibling of LLVM, so rebase those links after the move. LLVM 23
  // keeps the library link (_lldb) in the native/ subpackage, so visit every directory.
  if (!win) {
    const built = build + '/third_party/lldb-build';
    for (const entry of fs.readdirSync(lldbPackage, { recursive: true, withFileTypes: true })) {
      if (!entry.isSymbolicLink()) continue;
      const file = path.join(entry.parentPath, entry.name);
      const name = path.basename(fs.readlinkSync(file));
      const locations = [
        native + '/lib/' + name,
        native + '/bin/' + name,
        pyOut + '/' + site + '/' + name,
      ];
      if (name === 'lldb-argdumper' && !fs.existsSync(native + '/bin/' + name)) {
        copyTree(built + '/bin/' + name, native + '/bin/' + name);
        if (linuxCrossDarwin) finalizeDarwinBinary(native + '/bin/' + name, darwin);
      }
      const target = locations.find((location) => fs.existsSync(location));
      if (target) {
        fs.unlinkSync(file);
        fs.symlinkSync(path.relative(entry.parentPath, target), file);
      }
      fs.accessSync(file);
    }
  }
  // LLDB chose links over copies because the build host is Unix. Cover the whole output tree.
  if (linuxCrossWindows)
    materializeSymlinks(out, [native + '/bin', build + '/third_party/lldb-build/bin', llvmBuild + '/bin']);
  if (libeditDirectory)
    for (const name of fs
      .readdirSync(libeditDirectory)
      .filter((name) => (mac ? /^libedit.*\.dylib$/.test(name) : /^libedit\.so(\.|$)/.test(name))))
      copyTree(path.join(libeditDirectory, name), native + '/lib/' + name);
  if (mac) {
    const lib = pyOut + '/lib/libpython3.11.dylib';
    if (!linuxCrossDarwin) run('install_name_tool', ['-id', '@rpath/libpython3.11.dylib', lib]);
    for (const file of [
      native + '/bin/lldb',
      ...fs
        .readdirSync(native + '/lib')
        .filter((name) => /^liblldb.*\.dylib$/.test(name))
        .map((name) => native + '/lib/' + name),
    ]) {
      for (const line of runCapture(darwin?.otool ?? 'otool', ['-L', file]).split('\n').slice(1)) {
        const dep = line.trim().split(' (')[0];
        if (linuxCrossDarwin && dep === '@rpath/libpython3.11.dylib') continue;
        if (/3\.11/.test(dep) && /\/(Python3?|libpython3\.11.*\.dylib)$/.test(dep)) {
          const changes = ['-change', dep, '@loader_path/' + path.relative(path.dirname(file), lib)];
          if (linuxCrossDarwin) finalizeDarwinBinary(file, darwin, changes);
          else run('install_name_tool', [...changes, file]);
        }
      }
    }
  }
}

// Compile against the LLVM source headers and the configuration generated by CMake.
function buildLlvmShim() {
  ensureDir(shimDirectory);
  const clean = { ...process.env };
  for (const key of [
    'CPATH',
    'CPLUS_INCLUDE_PATH',
    'C_INCLUDE_PATH',
    'OBJC_INCLUDE_PATH',
    'LD_LIBRARY_PATH',
    'DYLD_LIBRARY_PATH',
    'DYLD_FALLBACK_LIBRARY_PATH',
  ])
    delete clean[key];
  const launcher = env.CMAKE_CXX_COMPILER_LAUNCHER;
  run(
    launcher || cxx,
    [
      ...(launcher ? [cxx] : []),
      ...(linuxCrossDarwin ? ['--target=' + darwin.triple, '-isysroot', darwin.sdk, '-stdlib=libc++']
        : darwinCross ? ['-arch', 'x86_64'] : []),
      '-std=c++17',
      '-O2',
      ...(!win ? ['-fPIC'] : []),
      '-fno-rtti',
      '-fno-exceptions',
      ...(/^LLVM_ENABLE_ASSERTIONS:BOOL=ON$/m.test(
        fs.readFileSync(llvmBuild + '/CMakeCache.txt', 'utf8'),
      )
        ? []
        : ['-DNDEBUG']),
      '-I' + llvm + '/llvm/include',
      '-I' + llvmBuild + '/include',
      '-c',
      repo + '/runtime_shim/cjselfhost_llvmshim.cpp',
      '-o',
      object,
    ],
    { env: clean },
  );
}

// Check architectures, exported symbols and the mimalloc linkage of the installed binaries.
function verifyNativeBinaries() {
  // The driver loads the pass plugin for opt and LTO; the archive is a CI-only self-host handoff.
  const passesPlugin = native + '/lib/' + platform.llvmPassesPlugin;
  for (const file of [passesPlugin, native + '/lib/libcjcj-llvm-passes.a']) fs.accessSync(file);
  // The SDK ships flatc for downstream schema generation, including StdxChirFormat.
  if (darwinCross)
    for (const file of [
      out + '/third_party/flatbuffers/bin/flatc',
      library,
      native + '/lib/liblldb.dylib',
      native + '/bin/llc',
      native + '/lib/libxml2.dylib',
      passesPlugin,
      object,
    ])
      checkDarwinArch(file, darwin?.appleArch ?? 'x86_64', { thin: true, lipo: darwin?.lipo });
  // Xcode's dyld_info reads both Mach-O export trie load commands and excludes private externals.
  // Its export rows start with an offset or [re-export], followed by the exported name.
  const dynamicSymbolArgs = ['--dynamic', '--defined-only', '--extern-only'];
  const symbols = linuxCrossDarwin
    ? runCapture(darwin.objdump, ['--macho', '--exports-trie', library])
    : mac
    ? runCapture('dyld_info', ['-exports', library])
    : runCapture(
        tool(win ? 'llvm-readobj' : 'llvm-nm'),
        win ? ['--coff-exports', library] : [...dynamicSymbolArgs, library],
      );
  const dyldExports = mac
    ? new Set(
        Array.from(
          symbols.matchAll(/^[ \t]*(?:0x[\da-fA-F]+|\[re-export\])[ \t]+(\S+)/gm),
          (match) => match[1],
        ),
      )
    : null;
  const hasTargetExport = (sym) => {
    if (mac) return dyldExports.has('_' + sym);
    // llvm-readobj --coff-exports prints one Name field per export.
    if (win) return new RegExp('^[ \\t]*Name:[ \\t]+' + sym + '[ \\t]*\\r?$', 'm').test(symbols);
    return symbols.includes(sym);
  };
  for (const [target, sym] of [
    ['X86', 'LLVMInitializeX86TargetInfo'],
    ['WebAssembly', 'LLVMInitializeWebAssemblyTargetInfo'],
  ]) {
    if (!hasTargetExport(sym)) throw Error('missing libLLVM ' + target + ' target export');
  }
  // llvm-nm lines end in "<type> <name>". ELF names may carry a @VER/@@VER suffix; Mach-O prefixes
  // C names with '_'. Any defined (non-U) entry with exactly that name matches.
  const hasMimalloc = (text) =>
    text.split(/\r?\n/).some((line) => {
      const field = line.trim().split(/\s+/);
      if (field.length < 2 || field.at(-2) === 'U') return false;
      const name = field.at(-1);
      return mac ? name === '_mi_malloc' : name.replace(/@.*$/, '') === 'mi_malloc';
    });
  if (mac ? dyldExports.has('_mi_malloc') : !win && hasMimalloc(symbols))
    throw Error('libLLVM must not export mimalloc symbol mi_malloc: ' + library);
  if (useMimalloc) {
    const tools = ['opt', 'llc', 'lld'].map((name) => native + '/bin/' + name + platform.exe);
    for (const file of tools) fs.accessSync(file);
    // CJMimalloc.cmake exports the Linux tool symbols in .dynsym, which survives release stripping.
    // Mach-O tools can keep mimalloc as a private external or local symbol, so scan all defined symbols.
    if (fs.existsSync(llvm + '/llvm/cmake/modules/CJMimalloc.cmake'))
      for (const file of tools)
        if (
          !hasMimalloc(
            nm(...(mac ? ['--defined-only', file] : [...dynamicSymbolArgs, file])),
          )
        )
          throw Error('mimalloc is not linked into ' + file);
  }
}

// Every symbol the shim declares must be defined by the compiled shim object.
function verifyShimExports() {
  const exports = nm('--defined-only', '--extern-only', object);
  const defined = new Set(
    exports
      .trim()
      .split(/\r?\n/)
      .map((line) => line.trim().split(/\s+/).at(-1).replace(/^_/, '')),
  );
  const declarations = fs
    .readFileSync(repo + '/runtime_shim/cjselfhost_llvmshim.cpp', 'utf8')
    .matchAll(/^[ \t]*extern "C" [^\n(]*?\b((?:LLVM|CJC)\w+)\s*\(/gm);
  for (const name of new Set([
    'LLVMSelfhostInitTargetComponent',
    'LLVMSelfhostArrayType64',
    'LLVMGlobalObjectAddStringAttribute',
    ...Array.from(declarations, (match) => match[1]),
  ]))
    if (!defined.has(name)) throw Error('missing shim export ' + name);
}

// Reject a libxml2 dependency on Linux, verify LLDB RPATH/launch, and require compiler-rt archives.
function verifyInstalledLibraries() {
  if (platform.os === 'linux') {
    for (const file of [library, ...['llc', 'opt', 'lld'].map((tool) => native + '/bin/' + tool)])
      if (/NEEDED.*libxml2/.test(runCapture('readelf', ['-d', file])))
        throw Error('unexpected libxml2 dependency: ' + file);
    verifyLinuxElfGlibcCeiling(out, { hostTuple: platform.tuple, requireAnchors: [library] });
    verifyLinuxLldbRpath(out, platform);
    if (process.platform === 'linux' && process.arch === platform.arch) {
      const clean = { ...process.env };
      delete clean.LD_LIBRARY_PATH;
      run(native + '/bin/lldb', ['--version'], { env: clean });
    }
  }
  for (const name of [
    ...compilerRtBuiltins(),
    'libclang_rt-profile.a',
    ...(win ? [] : ['libclang_rt.fuzzer_no_main.a']),
  ])
    fs.accessSync(out + '/lib/' + platform.tuple + '/' + name);
  verifyX64BuiltinsFloat16Abi(out, platform, { objdump: tool('llvm-objdump'), env });
}
