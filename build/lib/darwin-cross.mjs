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

export function darwinCrossConfig(platform, work, env = process.env) {
  const { MACOS_SDK_ROOT: sdk, MACOS_SDK_VERSION: sdkVersion } = env;
  if (!sdk || !/^\d+(\.\d+)*$/.test(sdkVersion))
    throw Error('Missing macOS SDK or version. Run node build/setup.mjs unpack-apple-sdks first');
  const version = darwinLlvmVersion((v) => Object.values(darwinTools(v)).every((file) => fs.existsSync(file)));
  const binaries = darwinTools(version);
  const bin = path.join(work, 'darwin-tools-bin');
  ensureDir(bin);
  for (const [name, tool] of Object.entries({
    lipo: binaries.lipo, install_name_tool: binaries.installName, otool: binaries.otool,
    dsymutil: binaries.dsymutil, 'ld64.lld': binaries.linker, libtool: binaries.libtool,
    strip: binaries.strip,
  })) {
    const link = path.join(bin, name);
    fs.rmSync(link, { force: true });
    fs.symlinkSync(tool, link);
  }
  fs.writeFileSync(path.join(bin, 'xcrun'), `#!/bin/sh
if [ "$1" = --sdk ]; then
  [ "$2" = macosx ] || exit 1
  shift 2
fi
case "$1" in
  --show-sdk-path) echo "$MACOS_SDK_ROOT" ;;
  --show-sdk-version) echo "$MACOS_SDK_VERSION" ;;
  --find|-f) command -v "$2" ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
  const appleArch = platform.arch === 'arm64' ? 'arm64' : 'x86_64';
  const processor = appleArch === 'arm64' ? 'aarch64' : 'x86_64';
  return {
    ...binaries, bin, appleArch, processor, sdk, sdkVersion,
    triple: appleArch + '-apple-macos12.0',
    prefix: '/usr/lib/llvm-' + version,
  };
}

// Leave the compiler executable unwrapped so the CMake sccache launchers see real clang.
export function darwinToolchain(config, compilerToolchain) {
  const { cc, cxx, triple, sdk, appleArch, processor } = config;
  const lines = [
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
  if (compilerToolchain) {
    // The compiler's -Werror/-Weffc++ policy and release -s must not
    // override the separate flags of LLVM, LLDB, libxml2 or llvm_passes.
    const rpath = path.join(path.dirname(compilerToolchain), 'modules/DarwinRPath.cmake');
    lines.push('if(CANGJIE_BUILD_CJC)', `  include("${compilerToolchain}")`,
      '  set(STRIP_FLAG "")', `elseif(EXISTS "${rpath}")`,
      `  set(CMAKE_USER_MAKE_RULES_OVERRIDE_C "${rpath}")`, 'endif()');
  }
  for (const kind of ['EXE', 'SHARED', 'MODULE']) {
    const flags = 'CMAKE_' + kind + '_LINKER_FLAGS';
    // ExternalProject can pass an explicit (even empty) cache entry, bypassing _INIT.
    lines.push(`set(${flags}_INIT "-fuse-ld=lld")`,
      `if(DEFINED ${flags} AND NOT ${flags} MATCHES "-fuse-ld=lld")`,
      `  string(APPEND ${flags} " -fuse-ld=lld")`, 'endif()');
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
  const target = fs.realpathSync(file);
  const mode = fs.statSync(target).mode & 0o777;
  if (!(mode & 0o200)) fs.chmodSync(target, mode | 0o200);
  try {
    if (changes.length) run(config.installName, [...changes, target]);
    if (config.appleArch !== 'arm64') return;
    run('rcodesign', ['sign', target]);
    if (!/\bcmd LC_CODE_SIGNATURE\b/.test(runCapture(config.otool, ['-l', target])))
      throw Error('missing arm64 signature after signing ' + target);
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
