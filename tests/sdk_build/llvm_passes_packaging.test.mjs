// LLVM 23 packaging: cross-target pass builds, libxml2-free libLLVM, Windows split DLL names
// and the user-SDK split between the pass plugin (shipped) and the static pass archive (CI only).
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const buildLlvm = fs.readFileSync(path.join(repo, 'build/build-llvm.mjs'), 'utf8');
const functionBody = (source, name) => {
  const match = new RegExp(`^([ \\t]*)function ${name}\\(`, 'm').exec(source);
  assert.ok(match, name);
  const indent = match[1];
  const start = match.index;
  const end = source.indexOf(`\n${indent}}\n`, start);
  assert.ok(end > start, name);
  return source.slice(start, end);
};

test('buildAndInstallCangjiePasses forwards the LLVM toolchain and target flags', () => {
  const body = functionBody(buildLlvm, 'buildAndInstallCangjiePasses');
  for (const flag of [
    "'-DCMAKE_TOOLCHAIN_FILE=' + toolchain",
    "'-DCMAKE_C_COMPILER=' + cc",
    "'-DCMAKE_CXX_COMPILER=' + cxx",
    '...targetArgs',
    '...ar',
  ])
    assert.ok(body.includes(flag), flag);
  assert.match(body, /function buildAndInstallCangjiePasses\(\{ toolchain, targetArgs \}\)/);
  assert.match(buildLlvm, /const llvmTarget = buildAndInstallLlvm\(\);/);
  assert.match(buildLlvm, /buildAndInstallCangjiePasses\(llvmTarget\);/);
  const llvm = functionBody(buildLlvm, 'buildAndInstallLlvm');
  // Every exit path hands the same toolchain/targetArgs to the pass build.
  assert.equal(llvm.match(/return \{ toolchain, targetArgs \};/g)?.length, 2);
  assert.ok(!/\n\s*return;\n/.test(llvm));
  // Darwin x64 cross flags are part of targetArgs.
  const cross = functionBody(buildLlvm, 'resolveCrossToolchain');
  assert.match(cross, /'-DCMAKE_OSX_ARCHITECTURES=x86_64'/);
});

test('the pass archive and plugin build without exceptions and RTTI, like LLVM itself', () => {
  // EH tables would leave _Unwind_Resume undefined when cjcompat/cjhead link the archive on Linux.
  const cmake = fs.readFileSync(path.join(repo, 'llvm_passes/CMakeLists.txt'), 'utf8');
  for (const target of ['cjcj-llvm-passes', 'cjcj-llvm-passes-plugin']) {
    const options = cmake.match(new RegExp('^target_compile_options\\(' + target + ' PRIVATE ([^)]*)\\)', 'm'));
    assert.ok(options, target);
    const flags = options[1].trim().split(/\s+/);
    for (const flag of ['-fno-exceptions', '-fno-rtti']) assert.ok(flags.includes(flag), target + ' ' + flag);
  }
});

test('the direct LLVM configure disables libxml2 so libLLVM never NEEDs libxml2.so.2', () => {
  const llvm = functionBody(buildLlvm, 'buildAndInstallLlvm');
  assert.ok(llvm.includes("'-DLLVM_ENABLE_LIBXML2=OFF'"));
  assert.match(buildLlvm, /unexpected libxml2 dependency/);
});

test('verifyNativeBinaries requires the pass plugin and archive, and checks the Darwin x64 plugin', () => {
  const body = functionBody(buildLlvm, 'verifyNativeBinaries');
  assert.ok(body.includes("const passesPlugin = native + '/lib/' + platform.llvmPassesPlugin;"));
  assert.ok(body.includes("for (const file of [passesPlugin, native + '/lib/libcjcj-llvm-passes.a']) fs.accessSync(file);"));
  const darwin = body.slice(body.indexOf('if (darwinCross)'), body.indexOf('checkDarwinArch(file'));
  assert.ok(darwin.includes('passesPlugin,'));
});

test('platform metadata names the LLVM 23.1 libraries and the pass plugin', async () => {
  const saved = { LLVM_VERSION: process.env.LLVM_VERSION, CANGJIE_HOME: process.env.CANGJIE_HOME, CJCJ_LLVM_LIBRARY_DIR: process.env.CJCJ_LLVM_LIBRARY_DIR };
  for (const key of Object.keys(saved)) delete process.env[key];
  try {
    const { sdkPlatform } = await import('../../build/lib/platforms.mjs?llvm23-plugin');
    const win = sdkPlatform('windows-x64');
    const linux = sdkPlatform('linux-x64');
    const mac = sdkPlatform('darwin-arm64');
    assert.equal(win.llvmLibrary, 'libLLVM-23.1.dll');
    assert.equal(win.llvmFoundationLibrary, 'libLLVM-Foundation-23.1.dll');
    assert.equal(linux.llvmLibrary, 'libLLVM.so.23.1');
    assert.equal(linux.llvmFoundationLibrary, null);
    assert.equal(mac.llvmLibrary, 'libLLVM.dylib');
    assert.equal(win.llvmPassesPlugin, 'libcjcj-llvm-passes-plugin.dll');
    assert.equal(linux.llvmPassesPlugin, 'libcjcj-llvm-passes-plugin.so');
    assert.equal(mac.llvmPassesPlugin, 'libcjcj-llvm-passes-plugin.dylib');
  } finally {
    for (const [key, value] of Object.entries(saved)) if (value !== undefined) process.env[key] = value;
  }
  // The Darwin plugin is built with the .dylib suffix the driver loads.
  const cmake = fs.readFileSync(path.join(repo, 'llvm_passes/CMakeLists.txt'), 'utf8');
  assert.match(cmake, /cjcj-llvm-passes-plugin PROPERTY SUFFIX "\.dylib"/);
});

test('sdk-install derives the Windows split libLLVM DLL names from the platform', async () => {
  const { windowsDuplicateLlvmToolDlls } = await import('../../build/lib/sdk-install.mjs');
  const dlls = windowsDuplicateLlvmToolDlls({ llvmLibrary: 'libLLVM-23.1.dll', llvmFoundationLibrary: 'libLLVM-Foundation-23.1.dll' });
  assert.deepEqual(dlls.slice(0, 2), ['libLLVM-23.1.dll', 'libLLVM-Foundation-23.1.dll']);
  assert.ok(dlls.includes('libclang.dll') && dlls.includes('liblldb.dll'));
  const other = windowsDuplicateLlvmToolDlls({ llvmLibrary: 'libLLVM-24.0.dll', llvmFoundationLibrary: 'libLLVM-Foundation-24.0.dll' });
  assert.deepEqual(other.slice(0, 2), ['libLLVM-24.0.dll', 'libLLVM-Foundation-24.0.dll']);
  const source = fs.readFileSync(path.join(repo, 'build/lib/sdk-install.mjs'), 'utf8');
  assert.ok(!/LLVM(-Foundation)?-\d+\.\d+\.dll/.test(source), 'no hardcoded versioned LLVM DLL names');
});

test('user SDKs drop libcjcj-llvm-passes.a but keep the pass plugin; CI SDKs keep both', async () => {
  const layout = await import('../../build/package/layout.mjs');
  assert.ok(layout.SELF_HOST_LLVM_HANDOFFS.includes(layout.CANGJIE_PASSES_ARCHIVE));
  assert.equal(layout.CANGJIE_PASSES_ARCHIVE, 'third_party/llvm/lib/libcjcj-llvm-passes.a');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-passes-layout-'));
  try {
    const source = path.join(root, 'host');
    const lib = path.join(source, 'third_party/llvm/lib');
    fs.mkdirSync(lib, { recursive: true });
    for (const name of ['libcjcj-llvm-passes.a', 'libcjcj-llvm-passes-plugin.so', 'libLLVM.so.23.1'])
      fs.writeFileSync(path.join(lib, name), name);
    const platform = { os: 'linux', exe: '', tuple: 'linux_x86_64_cjnative' };
    const user = path.join(root, 'user');
    layout.stagePackagedSdk(source, user, platform);
    const userLib = path.join(user, 'third_party/llvm/lib');
    assert.ok(fs.existsSync(path.join(userLib, 'libcjcj-llvm-passes-plugin.so')));
    assert.ok(fs.existsSync(path.join(userLib, 'libLLVM.so.23.1')));
    assert.ok(!fs.existsSync(path.join(userLib, 'libcjcj-llvm-passes.a')));
    const ci = path.join(root, 'ci');
    layout.stagePackagedSdk(source, ci, platform, { ci: true });
    assert.ok(fs.existsSync(path.join(ci, 'third_party/llvm/lib/libcjcj-llvm-passes.a')));
    assert.ok(fs.existsSync(path.join(ci, 'third_party/llvm/lib/libcjcj-llvm-passes-plugin.so')));
    // A user SDK that still carries the archive fails the layout check.
    fs.writeFileSync(path.join(userLib, 'libcjcj-llvm-passes.a'), 'x');
    assert.throws(() => layout.assertCleanSdkLayout(user), /forbidden packaged SDK path: third_party\/llvm\/lib\/libcjcj-llvm-passes\.a/);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
