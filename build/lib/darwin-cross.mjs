import fs from 'node:fs';
import path from 'node:path';
import { ensureDir, run, runCapture } from '../common.mjs';
import { checkDarwinArch } from './platforms.mjs';

const tools = {
  cc: 'clang', cxx: 'clang++', linker: 'ld64.lld', ar: 'llvm-ar', ranlib: 'llvm-ranlib',
  strip: 'llvm-strip', lipo: 'llvm-lipo', installName: 'llvm-install-name-tool',
  otool: 'llvm-otool', nm: 'llvm-nm', objdump: 'llvm-objdump', dsymutil: 'dsymutil',
  libtool: 'llvm-libtool-darwin',
};

// Never mix an older binutils suite with a newer compiler from the runner image.
export function darwinLlvmVersion(available) {
  const version = [19, 18].find(available);
  if (!version) throw Error('Darwin cross build requires clang, lld and llvm 19 or 18');
  return version;
}

export function darwinTools(version) {
  return Object.fromEntries(Object.entries(tools).map(([key, name]) => [key, `/usr/bin/${name}-${version}`]));
}

/** Xcode's macOS compiler-rt, packed beside the SDK by setup.mjs: no Linux clang package ships it. */
export function darwinCompilerRt(sdk) {
  const archive = path.join(path.dirname(sdk), 'compiler-rt', 'libclang_rt.osx.a');
  if (!fs.existsSync(archive))
    throw Error('Missing macOS compiler-rt: ' + archive + '. Run node build/setup.mjs unpack-apple-sdks first');
  return archive;
}

// For link commands only: clang -c reports the archive as an unused input, an error under -Werror.
export const darwinLinkerFlags = ({ compilerRt }) => '-fuse-ld=lld ' + compilerRt;

export function darwinCrossConfig(platform, work, env = process.env, { macosSdk = true } = {}) {
  const { MACOS_SDK_ROOT: sdk, MACOS_SDK_VERSION: sdkVersion } = env;
  if (macosSdk && (!sdk || !/^\d+(\.\d+)*$/.test(sdkVersion)))
    throw Error('Missing macOS SDK or version. Run node build/setup.mjs unpack-apple-sdks first');
  const compilerRt = macosSdk ? darwinCompilerRt(sdk) : undefined;
  const version = darwinLlvmVersion((v) => Object.values(darwinTools(v)).every((file) => fs.existsSync(file)));
  const binaries = darwinTools(version);
  const bin = path.join(work, 'darwin-tools-bin');
  // Recreate the directory: rmSync keeps a dangling link left by a removed LLVM version.
  fs.rmSync(bin, { recursive: true, force: true });
  ensureDir(bin);
  for (const [name, tool] of Object.entries({
    lipo: binaries.lipo, install_name_tool: binaries.installName, otool: binaries.otool,
    dsymutil: binaries.dsymutil, 'ld64.lld': binaries.linker, libtool: binaries.libtool,
    strip: binaries.strip,
  })) {
    const link = path.join(bin, name);
    fs.symlinkSync(tool, link);
  }
  fs.writeFileSync(path.join(bin, 'xcrun'), `#!/bin/sh
if [ "$1" = --sdk ]; then
  [ "$2" = macosx ] || exit 1
  shift 2
fi
case "$1" in
  --show-sdk-path) echo "\${MACOS_SDK_ROOT:?}" ;;
  --show-sdk-version) echo "\${MACOS_SDK_VERSION:?}" ;;
  --find|-f) command -v "$2" ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
  const appleArch = platform.arch === 'arm64' ? 'arm64' : 'x86_64';
  const processor = appleArch === 'arm64' ? 'aarch64' : 'x86_64';
  return {
    ...binaries, bin, appleArch, processor, sdk, sdkVersion, compilerRt,
    triple: appleArch + '-apple-macos12.0',
    prefix: '/usr/lib/llvm-' + version,
  };
}

export const darwinClangArgs = ({ triple, sdk }) => ['--target=' + triple, '-isysroot', sdk];

// cjc reads SDKROOT for -syslibroot. The LLVM directory comes last: the SDK's own
// tools and the host's clang keep priority, and CMake can still find llvm-ar.
export function darwinCrossEnvironment(config, env = process.env) {
  return {
    ...env,
    SDKROOT: config.sdk,
    MACOSX_DEPLOYMENT_TARGET: '12.0',
    PATH: [config.bin, env.PATH, config.prefix + '/bin'].filter(Boolean).join(':'),
  };
}

/** Selects the target of runtime_shim/build_shim.mjs and build/compiler/support.mjs. */
export const darwinShimEnvironment = (config) => ({
  CJCJ_TARGET_OS: 'darwin',
  CJCJ_TARGET_ARCH: config.appleArch,
  CJCJ_TARGET_SYSROOT: config.sdk,
  CC: config.cc,
  CXX: config.cxx,
  AR: config.ar,
  NM: config.nm,
});

/** Target options of the stdlib and stdx build.py; it looks for plain `clang` in the toolchain. */
export const darwinBuildPyArgs = (config) => [
  '--target', 'darwin-' + config.processor,
  '--target-toolchain', config.prefix + '/bin',
  '--target-sysroot', config.sdk,
];

const iosSdks = {
  iphoneos: ['IPHONEOS_SDK_ROOT', 'iPhoneOS.sdk'],
  iphonesimulator: ['IPHONESIMULATOR_SDK_ROOT', 'iPhoneSimulator.sdk'],
};

/** An unpacked iOS SDK: its own variable, or the sibling of MACOS_SDK_ROOT. */
export function iosSdkRoot(id, env = process.env) {
  const [name, dir] = iosSdks[id];
  const root = env[name] || (env.MACOS_SDK_ROOT && path.join(path.dirname(env.MACOS_SDK_ROOT), dir));
  if (!root || !fs.existsSync(root))
    throw Error('Missing ' + dir + '. Run node build/setup.mjs unpack-apple-sdks first');
  return root;
}

/** Only a Mac has xcrun: a Linux host builds iOS targets from the unpacked SDKs. */
export const iosOnLinux = (cross, env = process.env) => Boolean(
  cross?.startsWith('ios-') && process.platform === 'linux' &&
  (env.MACOS_SDK_ROOT || env.IPHONEOS_SDK_ROOT || env.IPHONESIMULATOR_SDK_ROOT));

/** LLVM tools and the SDK of an iOS target. The macOS SDK may be absent. */
export function iosCrossConfig(cross, work, env = process.env) {
  const simulator = cross.includes('simulator');
  const sdk = iosSdkRoot(simulator ? 'iphonesimulator' : 'iphoneos', env);
  const arch = cross.endsWith('-aarch64') ? 'arm64' : 'x64';
  const config = darwinCrossConfig({ arch }, work, env, { macosSdk: false });
  return {
    ...config, simulator, sdk, sdkVersion: undefined,
    triple: config.appleArch + '-apple-ios11' + (simulator ? '-simulator' : ''),
  };
}

/** Updates `env` in place. A macOS deployment target conflicts with an iOS one. */
export function setIosCrossEnvironment(config, env) {
  Object.assign(env, darwinCrossEnvironment(config, env));
  delete env.MACOSX_DEPLOYMENT_TARGET;
}

// Leave the compiler executable unwrapped so the CMake sccache launchers see real clang.
export function darwinToolchain(config) {
  const { cc, cxx, triple, sdk, appleArch, processor } = config;
  const lines = [
    // CMake's Darwin platform checks sw_vers before enabling rpaths. On a Linux
    // host that probe fails even though the target and ld64.lld support @rpath.
    // Re-include this file as CMAKE_USER_MAKE_RULES_OVERRIDE_{C,CXX} after
    // Platform/Darwin.cmake has set CMAKE_SHARED_LIBRARY_SONAME_C_FLAG.
    'if(DEFINED CMAKE_SHARED_LIBRARY_SONAME_C_FLAG)',
    '  if(APPLE AND CMAKE_HOST_SYSTEM_NAME STREQUAL "Linux" AND NOT CMAKE_SHARED_LIBRARY_RUNTIME_C_FLAG)',
    '    set(CMAKE_SHARED_LIBRARY_RUNTIME_C_FLAG "-Wl,-rpath,")',
    '  endif()',
    '  return()',
    'endif()',
    'set(CMAKE_SYSTEM_NAME Darwin)',
    `set(CMAKE_SYSTEM_PROCESSOR ${processor})`,
    `set(CMAKE_OSX_ARCHITECTURES ${appleArch} CACHE STRING "" FORCE)`,
    'set(CMAKE_OSX_DEPLOYMENT_TARGET 12.0)',
    'set(CMAKE_MACOSX_RPATH ON)',
    'set(CMAKE_INSTALL_NAME_DIR "@rpath")',
    'set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)',
    'set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)',
    'set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)',
    'set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)',
    // ONLY also hides CMake's own compiler identification sources. Libraries
    // and headers are still confined to the SDK by the root modes above.
    'set(CMAKE_FIND_FRAMEWORK FIRST)',
    `set(CLANG_TARGET_TRIPLE "${triple}")`,
    'if(NOT CMAKE_USER_MAKE_RULES_OVERRIDE_C)',
    '  set(CMAKE_USER_MAKE_RULES_OVERRIDE_C "${CMAKE_CURRENT_LIST_FILE}")',
    'endif()',
    'if(NOT CMAKE_USER_MAKE_RULES_OVERRIDE_CXX)',
    '  set(CMAKE_USER_MAKE_RULES_OVERRIDE_CXX "${CMAKE_CURRENT_LIST_FILE}")',
    'endif()',
  ];
  for (const name of ['CMAKE_OSX_SYSROOT', 'CMAKE_SYSROOT', 'CMAKE_FIND_ROOT_PATH',
    'CANGJIE_CMAKE_SYSROOT', 'CANGJIE_TARGET_SYSROOT'])
    lines.push(`set(${name} "${sdk}")`);
  for (const [lang, tool] of Object.entries({ C: cc, CXX: cxx, ASM: cc, OBJC: cc, OBJCXX: cxx }))
    lines.push(`set(CMAKE_${lang}_COMPILER ${tool})`, `set(CMAKE_${lang}_COMPILER_TARGET ${triple})`);
  for (const [name, tool] of Object.entries({
    AR: config.ar, RANLIB: config.ranlib, LINKER: config.linker, LIPO: config.lipo,
    INSTALL_NAME_TOOL: config.installName, STRIP: config.strip, NM: config.nm,
  }))
    lines.push(`set(CMAKE_${name} ${tool} CACHE FILEPATH "" FORCE)`);
  for (const kind of ['EXE', 'SHARED', 'MODULE']) {
    const flags = 'CMAKE_' + kind + '_LINKER_FLAGS';
    lines.push(`set(${flags}_INIT "${darwinLinkerFlags(config)}")`);
    // Child configures can pass an explicit (even empty) cache entry, bypassing _INIT. Check each
    // flag so -fuse-ld=lld and libclang_rt.osx.a are each added at most once.
    for (const [flag, pattern] of [['-fuse-ld=lld', '-fuse-ld=lld'], [config.compilerRt, 'libclang_rt[.]osx[.]a']])
      lines.push(`if(DEFINED ${flags} AND NOT ${flags} MATCHES "${pattern}")`,
        `  string(APPEND ${flags} " ${flag}")`, 'endif()');
  }
  return lines.join('\n') + '\n';
}

export function darwinCompilerRtArgs({ sdk, sdkVersion, appleArch, lipo }) {
  return [
    '-DDARWIN_osx_CACHED_SYSROOT=' + sdk,
    // LLVM 23's find_darwin_sdk_dir uses the SDK name, not the arch-list prefix.
    '-DDARWIN_macosx_CACHED_SYSROOT=' + sdk,
    '-DDARWIN_macosx_OVERRIDE_SDK_VERSION=' + sdkVersion,
    '-DDARWIN_osx_ARCHS=' + appleArch,
    '-DDARWIN_osx_BUILTIN_ARCHS=' + appleArch,
    '-DCMAKE_LIPO=' + lipo,
    ...['IOS', 'WATCHOS', 'TVOS', 'MACCATALYST'].map((os) => '-DCOMPILER_RT_ENABLE_' + os + '=OFF'),
    ...['BUILTINS', 'PROFILE', 'LIBFUZZER'].map((lib) => '-DCOMPILER_RT_BUILD_' + lib + '=ON'),
    ...['SANITIZERS', 'XRAY', 'ORC', 'MEMPROF', 'CTX_PROFILE', 'GWP_ASAN']
      .map((lib) => '-DCOMPILER_RT_BUILD_' + lib + '=OFF'),
  ];
}

// Cangjie's install rules ship some tools with mode 0550. Both the editor
// and rcodesign need write access. Preserve the final installed permissions.
export function finalizeDarwinBinary(file, config, changes = []) {
  if (config.appleArch !== 'arm64' && !changes.length) return;
  withWritableFile(file, (target) => {
    if (changes.length) run(config.installName, [...changes, target]);
    if (config.appleArch !== 'arm64') return;
    run('rcodesign', ['sign', target]);
    checkDarwinSignature(target, config);
  });
}

/** Apple Silicon refuses to run an arm64 image without a signature. */
export function checkDarwinSignature(file, config) {
  if (config.appleArch === 'arm64' &&
      !/\bcmd LC_CODE_SIGNATURE\b/.test(runCapture(config.otool, ['-l', file])))
    throw Error('missing arm64 signature: ' + file);
}

/** Finalizes every dylib directly inside `dir` (build recipes strip them after linking). */
export function finalizeDarwinLibraries(dir, config) {
  for (const name of fs.readdirSync(dir).sort())
    if (name.endsWith('.dylib') && fs.lstatSync(path.join(dir, name)).isFile())
      finalizeDarwinBinary(path.join(dir, name), config);
}

/** Runs the Apple tools used by stripPackagedBinaries with their Linux equivalents. */
export function darwinPackagingExec(exec = run, exists = fs.existsSync) {
  const { strip } = darwinTools(darwinLlvmVersion((v) => exists(darwinTools(v).strip)));
  return (cmd, args) => {
    const file = args.at(-1);
    if (cmd === 'strip') return withWritableFile(file, () => exec(strip, args));
    if (cmd === 'codesign') return withWritableFile(file, () => exec('rcodesign', ['sign', file]));
    throw Error('no Linux equivalent for ' + cmd);
  };
}

function withWritableFile(file, action) {
  const target = fs.realpathSync(file);
  const mode = fs.statSync(target).mode & 0o777;
  if (!(mode & 0o200)) fs.chmodSync(target, mode | 0o200);
  try {
    return action(target);
  } finally {
    if (!(mode & 0o200)) fs.chmodSync(target, mode);
  }
}

export function verifyDarwinRuntime(file, config) {
  checkDarwinArch(file, config.appleArch, { thin: true, lipo: config.lipo });
  const loads = runCapture(config.otool, ['-l', file]).split(/Load command \d+/);
  if (!loads.some((cmd) => /cmd LC_ID_DYLIB\b/.test(cmd) &&
    /name @rpath\/libcangjie-runtime\.dylib\s/.test(cmd)))
    throw Error('wrong Darwin runtime install name: ' + file);
  if (!loads.some((cmd) => /cmd LC_BUILD_VERSION\b/.test(cmd) &&
    /platform\s+(?:1|macos)\b/i.test(cmd) && /minos\s+12\.0(?:\.0)?(?:\s|$)/.test(cmd)))
    throw Error('expected macOS 12.0 LC_BUILD_VERSION: ' + file);
  if (config.appleArch === 'arm64' && !loads.some((cmd) => /cmd LC_CODE_SIGNATURE\b/.test(cmd)))
    throw Error('missing LC_CODE_SIGNATURE: ' + file);
  if (!/\bT _CJ_MCC_HandleReturnSafepoint$/m.test(runCapture(config.nm, ['-gU', file])))
    throw Error('missing CJ_MCC_HandleReturnSafepoint export: ' + file);
}

/** Checks an iOS runtime without loading it. */
export function verifyIosRuntime(file, config) {
  checkDarwinArch(file, config.appleArch, { thin: true, lipo: config.lipo });
  const loads = runCapture(config.otool, ['-l', file]).split(/Load command \d+/);
  if (!loads.some((cmd) => /cmd LC_ID_DYLIB\b/.test(cmd) &&
    /name @rpath\/libcangjie-runtime\.dylib\s/.test(cmd)))
    throw Error('wrong iOS runtime install name: ' + file);
  const armSimulator = config.simulator && config.appleArch === 'arm64';
  const platform = config.simulator ? /platform\s+(?:7|iossimulator)\b/i : /platform\s+(?:2|ios)\b/i;
  const builds = loads.filter((cmd) => /cmd LC_BUILD_VERSION\b/.test(cmd));
  // The linker writes LC_VERSION_MIN_IPHONEOS for the iOS 11 minimum, on the x86_64 simulator
  // too. The arm64 simulator starts at iOS 14 and always has LC_BUILD_VERSION.
  const legacy = !armSimulator && loads.some((cmd) => /cmd LC_VERSION_MIN_IPHONEOS\b/.test(cmd));
  if (!(builds.length ? builds.every((cmd) => platform.test(cmd)) : legacy))
    throw Error('expected ' + (config.simulator ? 'iOS simulator' : 'iOS') + ' LC_BUILD_VERSION: ' + file);
  // Xcode signs device libraries when it embeds them in an app.
  if (armSimulator && !loads.some((cmd) => /cmd LC_CODE_SIGNATURE\b/.test(cmd)))
    throw Error('missing LC_CODE_SIGNATURE: ' + file);
}
