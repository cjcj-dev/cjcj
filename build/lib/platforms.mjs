/**
 * Host platform, cross-target and release-target metadata, plus predicates for
 * emulated and cross-built hosts.
 */

import sync from 'node:fs';
import path from 'node:path';
import { runCapture } from '../common.mjs';

// Keep the SDK link name in one place. CI and downstream SDK builds can select
// another LLVM minor with LLVM_VERSION without changing platform metadata.
function discoverLlvmVersion() {
  const explicit = (process.env.LLVM_VERSION || '').trim().replace(/^v/, '');
  if (explicit) return explicit;
  const candidates = [
    process.env.CJCJ_LLVM_LIBRARY_DIR,
    process.env.CANGJIE_HOME && path.join(process.env.CANGJIE_HOME, 'third_party/llvm/lib'),
  ].filter(Boolean);
  for (const directory of candidates) {
    try {
      const soname = sync.readdirSync(directory).find((name) => /^libLLVM\.so\.\d+\.\d+$/.test(name));
      if (soname) return soname.slice('libLLVM.so.'.length);
    } catch {}
  }
  return '23.1';
}

const LLVM_VERSION = discoverLlvmVersion();

// Release order: key (hyphen), platform (underscore), node os/arch, runner, target triple.
const hosts = [
  ['linux-x64', 'linux_x86_64', 'linux', 'x64', 'ubuntu-22.04', 'x86_64-unknown-linux-gnu'],
  ['linux-aarch64', 'linux_aarch64', 'linux', 'arm64', 'ubuntu-22.04-arm', 'aarch64-unknown-linux-gnu'],
  ['darwin-arm64', 'darwin_aarch64', 'darwin', 'arm64', 'macos-15', 'aarch64-apple-darwin'],
  ['darwin-x64', 'darwin_x86_64', 'darwin', 'x64', 'macos-15', 'x86_64-apple-darwin'],
  ['windows-x64', 'windows_x86_64', 'win32', 'x64', 'windows-2025', 'x86_64-w64-mingw32'],
];

export const PLATFORMS = Object.fromEntries(
  hosts.map(([key, platform, os, arch, runner, triple]) => [
    key,
    {
      key,
      platform,
      os,
      arch,
      runner,
      triple,
      tuple: platform + '_cjnative',
      exe: os === 'win32' ? '.exe' : '',
      shared: { win32: '.dll', darwin: '.dylib', linux: '.so' }[os],
      loader: { win32: 'PATH', darwin: 'DYLD_FALLBACK_LIBRARY_PATH', linux: 'LD_LIBRARY_PATH' }[os],
      llvmDirectory: os === 'win32' ? 'bin' : 'lib',
      llvmVersion: LLVM_VERSION,
      llvmLibrary: { win32: `libLLVM-${LLVM_VERSION}.dll`, darwin: 'libLLVM.dylib', linux: `libLLVM.so.${LLVM_VERSION}` }[os],
      llvmFoundationLibrary: os === 'win32' ? `libLLVM-Foundation-${LLVM_VERSION}.dll` : null,
      llvmPassesPlugin: 'libcjcj-llvm-passes-plugin' + { win32: '.dll', darwin: '.dylib', linux: '.so' }[os],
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
  'wasm32-wasip2': 'wasm32_wasip2_cjnative',
  'wasm32-wasip3': 'wasm32_wasip3_cjnative',
  'wasm32-js': 'wasm32_js_cjnative',
  'ohos-aarch64': 'linux_ohos_aarch64_cjnative',
  'ohos-x86_64': 'linux_ohos_x86_64_cjnative',
  'linux-x64': 'linux_x86_64_cjnative',
};

export const WASM_TARGETS = Object.freeze(['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js']);

export const RELEASE_TARGETS = [
  ['linux-x64', 'linux-x64', 'windows-x64'],
  ['linux-arm64', 'linux-aarch64', 'windows-x64'],
  ['win32-x64', 'windows-x64'],
  ['darwin-arm64', 'darwin-arm64'],
  ['darwin-x64', 'darwin-x64'],
  ['linux-x64-android', 'linux-x64', 'android-aarch64'],
  ['darwin-arm64-android', 'darwin-arm64', 'android-aarch64'],
  ['win32-x64-android', 'windows-x64', 'android-aarch64', 'linux-x64'],
  ['linux-x64-wasm', 'linux-x64', ...WASM_TARGETS],
  ['darwin-arm64-wasm', 'darwin-arm64', ...WASM_TARGETS],
  ['win32-x64-wasm', 'windows-x64', ...WASM_TARGETS],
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
  archiveKey: key.replace(/^linux-arm64(?=-|$)/, 'linux-aarch64').replace(/^win32-x64(?=-|$)/, 'windows-x64'),
  runner: PLATFORMS[host].runner,
}));

export const darwinX64OnArm = (platform) =>
  platform.key === 'darwin-x64' && process.platform === 'darwin' && process.arch === 'arm64';

export const darwinOnLinux = (platform) =>
  platform.os === 'darwin' && process.platform === 'linux';

export const winX64OnLinux = (platform) =>
  platform.key === 'windows-x64' && process.platform === 'linux' && process.arch === 'x64';

// Release hosts whose stdlib, compiler and SDK extras Linux x64 cross-compiles.
export const crossHostOnLinux = (platform) =>
  winX64OnLinux(platform) || (darwinOnLinux(platform) && process.arch === 'x64');

export const homebrewPrefix = () =>
  sync.existsSync('/opt/homebrew/bin/brew') ? '/opt/homebrew' : '/usr/local';

export function checkDarwinArch(file, arch, { thin = false, lipo } = {}) {
  const tool = lipo || (process.platform === 'linux' ? 'llvm-lipo' : 'lipo');
  const archs = runCapture(tool, ['-archs', file]).trim();
  if (!(thin ? archs === arch : archs.split(/\s+/).includes(arch)))
    throw Error(file + ': expected ' + (thin ? 'only ' : '') + arch + ', got ' + archs);
}

export const checkDarwinX64 = (file, options) => checkDarwinArch(file, 'x86_64', options);
