import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { loadPins, repo } from '../../build/common.mjs';
import { wasip2Files } from '../../build/wasip2/layout.mjs';
import { RELEASE_TARGETS, sdkPlatform } from '../../build/lib/platforms.mjs';
import { installEnvsetup } from '../../build/lib/sdk-install.mjs';
import { assertSdkComponents, javaInteropFiles, releaseTools } from '../../build/extras/components.mjs';
import {
  SELF_HOST_LLVM_HANDOFFS,
  SELF_HOST_LLVM_SHIM,
  STDX_HOSTS,
  WASM_STDX_FILES,
  WASM_STDX_LIBRARIES,
  assertCiRunAttestsCommit,
  assertCleanSdkLayout,
  assertWasmStdxInstall,
  extractZip,
  isStdxHost,
  isWasmStdxPackTarget,
  nativeBinaryKind,
  prunedPythonPath,
  missingCrossOverlay,
  relocatedSelfCompile,
  relocatedTestArgs,
  releaseArchiveSets,
  stripPackagedBinaries,
  stagePackagedSdk,
  verifiedReleaseAssets,
  writeChecksums,
} from '../../build/package/layout.mjs';
import { prependLoaderPath } from '../../build/sdk-checks/packages.mjs';
import { elfHeader, fixtureNativeTools } from './fixtures/elf.mjs';

const tmp = (t, prefix) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
};
const put = (file, content = '') => {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content);
};
const sha256 = (file) => createHash('sha256').update(fs.readFileSync(file)).digest('hex');
const exists = (root, rel) => fs.existsSync(path.join(root, rel));

const PY = 'third_party/python/';
const KEPT_PYTHON = [
  'bin/python3.11',
  'lib/libpython3.11.so.1.0',
  'lib/python3.11/os.py',
  'lib/python3.11/re/__init__.py',
  'lib/python3.11/encodings/__init__.py',
  'lib/python3.11/json/__init__.py',
  'lib/python3.11/ctypes/__init__.py',
  'lib/python3.11/collections/__init__.py',
  'lib/python3.11/lib-dynload/_ctypes.cpython-311-x86_64-linux-gnu.so',
  // LLDB bindings installed by build-llvm.mjs bundlePythonAndLldb (cjdb `script`).
  'lib/python3.11/site-packages/lldb/__init__.py',
  'lib/python3.11/site-packages/six.py',
];
const PRUNED_PYTHON = [
  'bin/pip3',
  'bin/2to3-3.11',
  'bin/idle3',
  'bin/pydoc3',
  'bin/python3.11-config',
  'include/python3.11/Python.h',
  'share/man/man1/python3.11.1',
  'lib/libpython3.11.a',
  'lib/pkgconfig/python3.pc',
  'lib/python3.11/test/test_os.py',
  'lib/python3.11/site-packages/pip/__init__.py',
  'lib/python3.11/site-packages/setuptools/__init__.py',
  'lib/python3.11/site-packages/lldb/__pycache__/x.cpython-311.pyc',
  'lib/python3.11/idlelib/idle.py',
  'lib/python3.11/tkinter/__init__.py',
  'lib/python3.11/turtledemo/__init__.py',
  'lib/python3.11/ensurepip/__init__.py',
  'lib/python3.11/lib2to3/__init__.py',
  'lib/python3.11/pydoc_data/topics.py',
  'lib/python3.11/unittest/__init__.py',
  'lib/python3.11/config-3.11-x86_64-linux-gnu/libpython3.11.a',
  'lib/python3.11/__pycache__/os.cpython-311.pyc',
  'lib/python3.11/encodings/__pycache__/utf_8.cpython-311.pyc',
  'lib/python3.11/stray.pyc',
];

// build-compiler.mjs self-host inputs (CJCJ_LLVM_INCLUDE_DIR, CJCJ_LLVM_SHIM_O).
const SELF_HOST_HANDOFF_FILES = [
  'third_party/llvm/include/llvm/IR/Module.h',
  'third_party/llvm/include/llvm-c/Core.h',
  'third_party/llvm/runtime_shim/cjselfhost_llvmshim.o',
];

// Packaging must not depend on what the downloader contains.
const DOWNLOADER = "const config = require('./cjbind.json');\nverifyDownload(config);\n";

function fakeHostSdk(root) {
  put(root + '/LICENSE', 'license');
  put(root + '/envsetup.sh', 'export CANGJIE_HOME=fixture\n');
  for (const rel of [
    'bin/cjc',
    'runtime/lib/linux_x86_64_cjnative/libcangjie-runtime.so',
    'third_party/llvm/lib/libLLVM.so.23.1',
  ]) put(root + '/' + rel, elfHeader());
  put(root + '/lib/linux_x86_64_cjnative/libclang_rt-builtins.a', '!<arch>\n');
  put(root + '/share/cjcj/cjo/.build-logs/build.log', 'log');
  put(root + '/share/cjcj/cjo/compiler_unittest@cjcj/x.cjo', 'cjo');
  put(root + '/share/cjcj/runtime_shim/cjc_runtime_config.o', 'obj');
  put(root + '/stdx/linux_x86_64_cjnative/static/stdx/stdx.chir.cjo', 'static');
  put(root + '/stdx/linux_x86_64_cjnative/dynamic/stdx/libstdx.chir.so', elfHeader());
  put(root + '/tools/bin/hle', 'hle');
  put(root + '/tools/bin/node', 'node binary');
  for (const name of ['analysis.js', 'package.json'])
    put(root + '/tools/dtsparser/' + name, name);
  put(root + '/tools/dtsparser/download-binary.js', DOWNLOADER);
  put(root + '/tools/dtsparser/node_modules/typescript/package.json', '{}');
  put(root + '/tools/dtsparser/node_modules/.bin/cjbind', 'cjbind');
  put(root + '/tools/dtsparser/dependencies.json', '{}');
  put(root + '/tools/share/java/cjprof.jar', 'jar');
  put(root + '/third_party/llvm/lib/python3.11/site-packages/lldb/__init__.py', 'lldb');
  put(root + '/third_party/llvm/bin/lldb', 'lldb');
  for (const rel of SELF_HOST_HANDOFF_FILES) put(root + '/' + rel, rel);
  for (const rel of [...KEPT_PYTHON, ...PRUNED_PYTHON]) put(root + '/' + PY + rel, rel);
}

test('package-sdk stages an official-layout main SDK and a standalone stdx zip', (t) => {
  const dir = tmp(t, 'pkg-layout-');
  const source = dir + '/host-sdk';
  fakeHostSdk(source);
  const result = spawnSync(
    process.execPath,
    [...fixtureNativeTools(dir), repo + '/build/package-sdk.mjs', '--sdk', source, '--platform', 'linux-x64', '--version', '1.0.0', '--out', dir + '/dist'],
    { encoding: 'utf8' },
  );
  assert.equal(result.status, 0, result.stderr);
  const main = dir + '/dist/cjcj-1.0.0-linux-x64.tar.gz';
  const zip = dir + '/dist/cjcj-stdx-1.0.0-linux-x64.zip';
  for (const archive of [main, zip]) {
    const line = sha256(archive) + '  ' + path.basename(archive) + '\n';
    assert.equal(fs.readFileSync(archive + '.sha256', 'utf8'), line);
  }
  assert.equal(fs.existsSync(dir + '/dist/cjcj-1.0.0-linux-x64.SHA256SUMS'), false);
  assert.equal(fs.existsSync(dir + '/dist/cjcj-stdx-1.0.0-linux-x64.SHA256SUMS'), false);
  fs.mkdirSync(dir + '/fresh');
  assert.equal(spawnSync('tar', ['-xzf', main, '-C', dir + '/fresh']).status, 0);
  const sdk = dir + '/fresh/cangjie';
  for (const rel of ['share', 'stdx', 'tools/bin/node', 'tools/dtsparser/node_modules', ...SELF_HOST_LLVM_HANDOFFS])
    assert.equal(exists(sdk, rel), false, rel + ' must not ship in the main SDK');
  assert.ok(exists(sdk, 'third_party/llvm/lib/libLLVM.so.23.1') && exists(sdk, 'third_party/llvm/bin/lldb'), 'LLVM runtime is kept');
  for (const name of ['analysis.js', 'package.json'])
    assert.equal(fs.readFileSync(sdk + '/tools/dtsparser/' + name, 'utf8'), name);
  assert.equal(fs.readFileSync(sdk + '/tools/dtsparser/download-binary.js', 'utf8'), DOWNLOADER);
  assert.deepEqual(JSON.parse(fs.readFileSync(sdk + '/tools/dtsparser/cjbind.json', 'utf8')).binaryUrls,
    { linux: loadPins().toolchains.cjbind['linux-x64'].url });
  assert.deepEqual(fs.readdirSync(sdk + '/tools/dtsparser').sort(), ['analysis.js', 'cjbind.json', 'download-binary.js', 'package.json']);
  assert.ok(exists(sdk, 'tools/bin/hle'));
  assert.ok(exists(sdk, 'tools/share/java/cjprof.jar'), 'unrelated tools/share content is kept');
  assert.ok(exists(sdk, 'third_party/llvm/lib/python3.11/site-packages/lldb/__init__.py'), 'LLDB Python module is kept');
  for (const rel of KEPT_PYTHON) assert.ok(exists(sdk, PY + rel), 'kept ' + rel);
  for (const rel of PRUNED_PYTHON) assert.equal(exists(sdk, PY + rel), false, 'pruned ' + rel);
  assert.doesNotThrow(() => assertCleanSdkLayout(sdk));
  fs.mkdirSync(dir + '/stdx');
  extractZip(zip, dir + '/stdx');
  assert.deepEqual(fs.readdirSync(dir + '/stdx'), ['linux_x86_64_cjnative']);
  assert.equal(fs.readFileSync(dir + '/stdx/linux_x86_64_cjnative/static/stdx/stdx.chir.cjo', 'utf8'), 'static');
  assert.deepEqual(fs.readFileSync(dir + '/stdx/linux_x86_64_cjnative/dynamic/stdx/libstdx.chir.so'), elfHeader());
  assert.ok(exists(source, 'share/cjcj/cjo') && exists(source, 'stdx'), 'host SDK handoffs stay intact');
  for (const rel of SELF_HOST_HANDOFF_FILES) assert.ok(exists(source, rel), 'host SDK keeps ' + rel);
});

test('stagePackagedSdk copies only the allowlisted install manifest', (t) => {
  const dir = tmp(t, 'pkg-stage-');
  const source = dir + '/host-sdk';
  const dest = dir + '/staged';
  fakeHostSdk(source);
  for (const rel of [
    'internal-scratch/marker',
    'third_party/llvm/include/llvm/IR/Module.h',
    'runtime/include/Cangjie.h',
    'include/cangjie/Cangjie.h',
  ]) put(source + '/' + rel, rel);
  stagePackagedSdk(source, dest, sdkPlatform('linux-x64'));
  for (const rel of [
    'internal-scratch',
    'include',
    'third_party/flatbuffers',
    'third_party/llvm/include',
    'third_party/llvm/runtime_shim',
    'tools/bin/node',
    'tools/dtsparser/node_modules',
    'stdx',
    'share',
  ]) assert.equal(exists(dest, rel), false, rel);
  for (const rel of [
    'LICENSE',
    'envsetup.sh',
    'bin/cjc',
    'runtime/include/Cangjie.h',
    'third_party/llvm/bin/lldb',
    'third_party/llvm/lib/libLLVM.so.23.1',
    'tools/share/java/cjprof.jar',
    'tools/dtsparser/analysis.js',
  ]) assert.equal(exists(dest, rel), true, rel);
});

test('stagePackagedSdk replaces legacy tools/bin/LSPMacroServer with cjc symlink on POSIX and copy on Windows', (t) => {
  const dir = tmp(t, 'pkg-macro-srv-');
  for (const key of ['linux-x64', 'darwin-arm64', 'windows-x64']) {
    const platform = sdkPlatform(key);
    const source = path.join(dir, key + '-src');
    const dest = path.join(dir, key + '-dst');
    put(path.join(source, 'bin/cjc' + platform.exe), 'pure-cjc-' + key);
    put(path.join(source, 'tools/bin/LSPMacroServer' + platform.exe), 'legacy-cpp-macro-server');
    stagePackagedSdk(source, dest, platform);
    const staged = path.join(dest, 'tools/bin/LSPMacroServer' + platform.exe);
    if (platform.os === 'win32') {
      assert.equal(fs.lstatSync(staged).isFile(), true, key);
      assert.equal(fs.readFileSync(staged, 'utf8'), 'pure-cjc-' + key, key);
    } else {
      assert.equal(fs.lstatSync(staged).isSymbolicLink(), true, key);
      assert.equal(fs.readlinkSync(staged), '../../bin/cjc', key);
    }
  }
});

test('stagePackagedSdk refuses to ship hle without its parser', (t) => {
  const dir = tmp(t, 'hle-parser-');
  fakeHostSdk(dir + '/host');
  fs.rmSync(dir + '/host/tools/dtsparser', { recursive: true });
  const stage = () => stagePackagedSdk(dir + '/host', dir + '/sdk', sdkPlatform('linux-x64'));
  assert.throws(stage, /hle parser is missing/);
  fs.rmSync(dir + '/host/tools/bin/hle');
  assert.doesNotThrow(stage);
});

test('HLE postinstall reads the target cjbind pin from cjbind.json and its script ships verbatim', t => {
  const dir = tmp(t, 'hle-download-');
  fakeHostSdk(dir + '/host');
  const { cjbind } = loadPins().toolchains;
  for (const key of ['linux-x64', 'linux-aarch64', 'windows-x64', 'darwin-arm64', 'darwin-x64']) {
    const platform = sdkPlatform(key);
    stagePackagedSdk(dir + '/host', dir + '/sdk', platform);
    const parser = dir + '/sdk/tools/dtsparser/';
    assert.equal(fs.readFileSync(parser + 'download-binary.js', 'utf8'), DOWNLOADER);
    const config = JSON.parse(fs.readFileSync(parser + 'cjbind.json', 'utf8'));
    if (key === 'darwin-x64') {
      assert.deepEqual(config, {
        unsupportedMessage: `No Intel Mac cjbind release. Build ${cjbind['darwin-x64-source'].url} at ${cjbind.version} and pass its path to hle -b.`,
      });
      continue;
    }
    const pin = cjbind[key];
    const asset = key.replace('aarch64', 'arm64') + '-static' + platform.exe;
    assert.equal(pin.url, `https://github.com/cjbind/cjbind/releases/download/${cjbind.version}/cjbind-${asset}`);
    assert.deepEqual(config, {
      releaseTag: cjbind.version,
      binaryUrls: { [platform.os]: pin.url },
      binarySha256: { [platform.os]: pin.sha256 },
      allowedDownloadHosts: ['github.com', 'release-assets.githubusercontent.com'],
    });
  }
});

test('CI SDK requires a working layout for the compiler, std and cjpm and skips standalone stdx', t => {
  const dir = tmp(t, 'pkg-ci-');
  const source = dir + '/host-sdk';
  fakeHostSdk(source);
  fs.rmSync(source + '/tools', { recursive: true });
  const files = [
    'tools/bin/cjpm', 'tools/config/cangjie-repo.toml', 'modules/linux_x86_64_cjnative/std/std.core.cjo',
  ];
  for (const file of files) put(source + '/' + file, file);
  const args = [
    ...fixtureNativeTools(dir), repo + '/build/package-sdk.mjs', '--profile', 'ci', '--sdk', source,
    '--platform', 'linux-x64', '--version', '1.0.0', '--out', dir + '/dist',
  ];
  const pack = (...extra) => spawnSync(process.execPath, [...args, ...extra], { encoding: 'utf8' });
  const result = pack();
  assert.equal(result.status, 0, result.stderr);
  const archive = dir + '/dist/cjcj-1.0.0-linux-x64.tar.gz';
  const contents = spawnSync('tar', ['-tzf', archive], { encoding: 'utf8' });
  assert.equal(contents.status, 0, contents.stderr);
  for (const file of files) assert.ok(contents.stdout.includes('cangjie/' + file + '\n'));
  // ci.yml runs `build-compiler.mjs --stage installed` on this SDK, which reads both handoffs.
  for (const rel of SELF_HOST_HANDOFF_FILES)
    assert.ok(contents.stdout.includes('cangjie/' + rel + '\n'), 'CI SDK keeps ' + rel);
  assert.doesNotMatch(contents.stdout, /stdx|LSPServer|cjlint|cjprof|library-loader/);
  assert.deepEqual(fs.readdirSync(dir + '/dist'), [path.basename(archive)]);
  fs.rmSync(source + '/stdx', { recursive: true });
  assert.equal(pack().status, 0);
  fs.unlinkSync(source + '/tools/bin/cjpm');
  assert.match(pack().stderr, /missing ci SDK component: tools\/bin\/cjpm/);
  for (const extra of [['--target', 'linux-x64'], ['--publish'], ['--verify-relocated']])
    assert.match(pack(...extra).stderr, /--profile ci is only available/);
});

test('Linux SDK archives compress through pigz when it is on PATH and stay plain gzip', t => {
  const dir = tmp(t, 'pkg-pigz-');
  const source = dir + '/host-sdk';
  fakeHostSdk(source);
  fs.rmSync(source + '/tools', { recursive: true });
  for (const file of ['tools/bin/cjpm', 'tools/config/cangjie-repo.toml', 'modules/linux_x86_64_cjnative/std/std.core.cjo'])
    put(source + '/' + file, file);
  // A stand-in pigz that records its arguments and defers to gzip for the bytes.
  const bin = dir + '/pigz-bin', log = dir + '/pigz.log';
  fs.mkdirSync(bin);
  fs.writeFileSync(bin + '/pigz', '#!/bin/sh\necho "$@" >> "' + log + '"\nexec gzip "$@"\n', { mode: 0o755 });
  const result = spawnSync(process.execPath, [
    ...fixtureNativeTools(dir), repo + '/build/package-sdk.mjs', '--profile', 'ci', '--sdk', source,
    '--platform', 'linux-x64', '--version', '1.0.0', '--out', dir + '/dist',
  ], { encoding: 'utf8', env: { ...process.env, PATH: bin + path.delimiter + process.env.PATH } });
  assert.equal(result.status, 0, result.stderr);
  assert.match(fs.readFileSync(log, 'utf8'), /(^|\s)-1(\s|$)/, 'CI profile keeps the fast -1 level under pigz');
  const archive = dir + '/dist/cjcj-1.0.0-linux-x64.tar.gz';
  assert.equal(spawnSync('gzip', ['-t', archive]).status, 0, 'archive must stay a plain gzip stream');
  const contents = spawnSync('tar', ['-tzf', archive], { encoding: 'utf8' });
  assert.equal(contents.status, 0, contents.stderr);
  assert.ok(contents.stdout.includes('cangjie/tools/bin/cjpm\n'));
});

test('every Release host rejects a missing shipped tool or Java component', t => {
  const dir = tmp(t, 'pkg-components-');
  for (const host of STDX_HOSTS) {
    const platform = sdkPlatform(host);
    const sdk = dir + '/' + host;
    const tools = ['cjpm', 'cjfmt', 'cjcov', 'hle', 'cjtrace-recover', 'cjcompat'];
    const files = [
      'bin/cjc' + platform.exe, 'tools/config/cangjie-repo.toml',
      'modules/' + platform.tuple + '/std/std.core.cjo',
    ];
    if (host === 'linux-x64' || host === 'windows-x64') {
      tools.push('LSPServer', 'cjlint', 'cjprof', 'cjhead');
      files.push('tools/share/java/cjprof.jar');
    }
    files.push(...tools.map(tool => 'tools/bin/' + tool + platform.exe));
    if (host === 'linux-x64') {
      files.push('lib/library-loader.jar', 'lib/' + platform.tuple + '/libjava.internalFFI.a');
      for (const name of ['internal', 'lang']) {
        const module = 'modules/' + platform.tuple + '/java.' + name;
        files.push(module + '.cjo', module + '.bc', 'lib/' + platform.tuple + '/libjava.' + name + '.a',
          'runtime/lib/' + platform.tuple + '/libjava.' + name + '.so');
      }
    }
    for (const file of files) put(sdk + '/' + file, file);
    const verify = () => assertSdkComponents(sdk, platform, 'release');
    assert.doesNotThrow(verify);
    for (const file of files) {
      fs.unlinkSync(sdk + '/' + file);
      assert.throws(verify, error => error.message.endsWith(file), host + ' ' + file);
      put(sdk + '/' + file, file);
    }
  }
});

test('package-sdk fails closed when a per-host stdx release target has no stdx install', (t) => {
  const dir = tmp(t, 'pkg-nostdx-');
  const source = dir + '/host-sdk';
  fakeHostSdk(source);
  fs.rmSync(source + '/stdx', { recursive: true });
  const cross = dir + '/cross';
  for (const rel of [
    'modules/windows_x86_64_cjnative/std/std.core.cjo',
    'lib/windows_x86_64_cjnative/libstd.a',
    'runtime/lib/windows_x86_64_cjnative/libcangjie-runtime.dll',
    'lib/libstdFFI.dll',
    'lib/libstdFFI.dll.a',
  ])
    put(cross + '/' + rel, rel);
  const result = spawnSync(
    process.execPath,
    [...fixtureNativeTools(dir), repo + '/build/package-sdk.mjs', '--sdk', source, '--target', 'linux-x64', '--cross-dir', cross, '--version', '1.0.0', '--out', dir + '/dist'],
    { encoding: 'utf8' },
  );
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /stdx install is missing linux_x86_64_cjnative\/static\/stdx/);
});

test('linux-x64-wasm ships all four overlays, both validators and the P1 and JS threaded builds', (t) => {
  const dir = tmp(t, 'pkg-wasm-');
  const sdk = dir + '/host-sdk';
  const host = sdkPlatform('linux-x64');
  fakeHostSdk(sdk);
  const components = [
    'modules/' + host.tuple + '/std/std.core.cjo',
    'tools/config/cangjie-repo.toml',
    ...['cjpm', ...releaseTools(host)].map((tool) => 'tools/bin/' + tool),
    ...javaInteropFiles(host.tuple).filter((rel) => !rel.endsWith('.so')),
    'third_party/llvm/bin/lld',
  ];
  for (const rel of components) put(sdk + '/' + rel, rel);
  for (const rel of javaInteropFiles(host.tuple).filter((rel) => rel.endsWith('.so'))) put(sdk + '/' + rel, elfHeader());
  const js = 'wasm32_js_cjnative';
  const overlays = {
    'wasm32-wasi': ['third_party/wasi-sysroot/lib/wasm32-wasi/libc.a', 'tools/wasm/run_wasi.mjs'],
    'wasm32-wasip2': [...wasip2Files],
    'wasm32-wasip3': [],
    'wasm32-js': ['lib/' + js + '/libc.a', 'install-ON/runtime/lib/' + js + '/libc.a'],
  };
  for (const [target, files] of Object.entries(overlays)) {
    const tuple = target.replace('-', '_') + '_cjnative';
    const component = /wasip[23]$/.test(target);
    if (component) files.push('modules/' + tuple + '/rt_wasm.cjo', 'lib/' + tuple + '/wasm-toolchain.id');
    for (const prefix of component ? [''] : ['', 'install-ON/'])
      files.push(
        prefix + 'modules/' + tuple + '/std/std.core.cjo',
        prefix + 'modules/' + tuple + '/std/std.ast.cjo',
        prefix + 'lib/' + tuple + '/libcangjie-std-core.a',
        prefix + 'lib/' + tuple + '/libcangjie-std-ast.a',
        prefix + 'runtime/lib/' + tuple + '/libcangjie-runtime.a',
      );
    for (const rel of files) put(dir + '/overlays/' + target + '/' + rel, target);
    for (const rel of WASM_STDX_FILES) put(dir + '/overlays/' + target + '/stdx/' + tuple + '/' + rel, target);
  }
  // Supply tiny local archives through the real download, digest and extraction path.
  for (const key of ['wasmTools', 'wasmToolsP3']) {
    put(dir + '/fixture/wasm-tools', key);
    const tar = spawnSync('tar', ['-czf', dir + '/' + key + '.tar.gz', '-C', dir, 'fixture']);
    assert.equal(tar.status, 0);
  }
  // Record the relocated check instead of running it: this fixture SDK has no real compiler.
  put(dir + '/relocated.mjs', `
    import fs from 'node:fs';
    import cp from 'node:child_process';
    import { syncBuiltinESMExports } from 'node:module';
    import { createHash } from 'node:crypto';
    const read = fs.readFileSync;
    const archives = new Map();
    fs.readFileSync = (file, ...args) => {
      const data = read(file, ...args);
      if (!String(file).endsWith('/build/pins.json')) return data;
      const pins = JSON.parse(data);
      for (const key of ['wasmTools', 'wasmToolsP3']) {
        const pin = pins.crossSdks.wasip2[key]['linux-x64'];
        const bytes = read(${JSON.stringify(dir)} + '/' + key + '.tar.gz');
        archives.set(pin.url, bytes);
        pin.sha256 = createHash('sha256').update(bytes).digest('hex');
      }
      return JSON.stringify(pins);
    };
    global.fetch = async url => new Response(archives.get(url));
    const real = cp.spawnSync;
    cp.spawnSync = (cmd, args, opts) => {
      if (!args?.[0]?.endsWith('build/test-sdk.mjs')) return real(cmd, args, opts);
      const stdx = args[args.indexOf('--stdx-dir') + 1];
      fs.writeFileSync(${JSON.stringify(dir + '/relocated.json')},
        JSON.stringify({ args, tuples: fs.readdirSync(stdx).sort(), sdk: fs.readdirSync(args[args.indexOf('--sdk') + 1]) }));
      return { status: 0 };
    };
    syncBuiltinESMExports();
  `);
  const pack = (...extra) =>
    spawnSync(process.execPath, [
      ...fixtureNativeTools(dir), '--import', dir + '/relocated.mjs', repo + '/build/package-sdk.mjs', ...extra,
      '--sdk', sdk, '--target', 'linux-x64-wasm', '--version', '1.0.0', '--out', dir + '/dist',
      ...Object.keys(overlays).flatMap((target) => ['--cross-dir', dir + '/overlays/' + target]),
    ], { encoding: 'utf8' });
  const packed = pack('--verify-relocated');
  assert.equal(packed.status, 0, packed.stderr);
  assert.deepEqual(fs.readdirSync(dir + '/dist').sort(), [
    'cjcj-1.0.0-linux-x64-wasm.tar.gz', 'cjcj-1.0.0-linux-x64-wasm.tar.gz.sha256',
    'cjcj-stdx-1.0.0-wasm.zip', 'cjcj-stdx-1.0.0-wasm.zip.sha256',
  ]);
  const stdxZip = dir + '/dist/cjcj-stdx-1.0.0-wasm.zip';
  assert.equal(
    fs.readFileSync(stdxZip + '.sha256', 'utf8'),
    createHash('sha256').update(fs.readFileSync(stdxZip)).digest('hex') + '  cjcj-stdx-1.0.0-wasm.zip\n',
  );
  const tuples = ['wasm32_js_cjnative', 'wasm32_wasi_cjnative', 'wasm32_wasip2_cjnative', 'wasm32_wasip3_cjnative'];
  fs.mkdirSync(dir + '/stdx');
  extractZip(stdxZip, dir + '/stdx');
  assert.deepEqual(fs.readdirSync(dir + '/stdx').sort(), tuples, 'no host tuple in the wasm zip');
  for (const target of Object.keys(overlays))
    for (const rel of WASM_STDX_FILES)
      assert.equal(fs.readFileSync(`${dir}/stdx/${target.replace('-', '_')}_cjnative/${rel}`, 'utf8'), target, rel);
  const relocated = JSON.parse(fs.readFileSync(dir + '/relocated.json', 'utf8'));
  assert.deepEqual(relocated.tuples, tuples, 'the relocated check gets the extracted wasm zip as --stdx-dir');
  assert.ok(!relocated.sdk.includes('stdx'));
  assert.equal(relocated.args[relocated.args.indexOf('--cross') + 1], 'wasm32-wasi,wasm32-wasip2,wasm32-wasip3,wasm32-js');
  fs.mkdirSync(dir + '/fresh');
  const untar = spawnSync('tar', ['-xzf', dir + '/dist/cjcj-1.0.0-linux-x64-wasm.tar.gz', '-C', dir + '/fresh'], { encoding: 'utf8' });
  assert.equal(untar.status, 0, untar.stderr);
  for (const [target, files] of Object.entries(overlays))
    for (const rel of files) assert.equal(fs.readFileSync(dir + '/fresh/cangjie/' + rel, 'utf8'), target, rel);
  for (const [prefix, expected] of [['', 'wasmTools'], ['p3/', 'wasmToolsP3']]) {
    const file = dir + '/fresh/cangjie/tools/wasm/' + prefix + 'wasm-tools';
    assert.equal(fs.readFileSync(file, 'utf8'), expected);
    fs.accessSync(file, fs.constants.X_OK);
  }
  assert.equal(fs.existsSync(dir + '/fresh/cangjie/stdx'), false, 'stdx never enters the SDK archive');
  for (const target of Object.keys(overlays)) {
    const tuple = target.replace('-', '_') + '_cjnative';
    const stdx = dir + '/overlays/' + target + '/stdx';
    fs.rmSync(dir + '/dist', { recursive: true });
    fs.renameSync(stdx, stdx + '.bak');
    const missing = pack();
    assert.equal(missing.status, 1, target);
    assert.match(missing.stderr, new RegExp('no --cross-dir has the wasm32 stdx stdx/' + tuple + '/static/stdx'));
    assert.deepEqual(fs.readdirSync(dir + '/dist'), [], target + ': nothing is written without its stdx');
    fs.renameSync(stdx + '.bak', stdx);
  }
  fs.rmSync(dir + '/overlays/wasm32-js/install-ON', { recursive: true });
  const rejected = pack();
  assert.equal(rejected.status, 1);
  assert.match(rejected.stderr, /linux-x64-wasm is missing cross overlay files: install-ON\/modules\/wasm32_js_cjnative/);
});

test('Linux packaging rejects an incompatible ELF before writing the SDK archive', (t) => {
  const dir = tmp(t, 'pkg-glibc-');
  const sdk = dir + '/host-sdk';
  fakeHostSdk(sdk);
  put(sdk + '/lib/linux_x86_64_cjnative/too-new.so', elfHeader());
  const result = spawnSync(process.execPath, [
    ...fixtureNativeTools(dir), repo + '/build/package-sdk.mjs',
    '--sdk', sdk, '--platform', 'linux-x64', '--version', '1.0.0', '--out', dir + '/dist',
  ], { encoding: 'utf8' });
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /lib\/linux_x86_64_cjnative\/too-new\.so requires GLIBC_2\.38/);
  assert.deepEqual(fs.readdirSync(dir + '/dist'), []);
});

test('Linux packaging rejects an incompatible standalone stdx ELF before writing any archive', (t) => {
  const dir = tmp(t, 'pkg-stdx-glibc-');
  const sdk = dir + '/host-sdk';
  fakeHostSdk(sdk);
  put(sdk + '/stdx/linux_x86_64_cjnative/dynamic/stdx/too-new.so', elfHeader());
  const result = spawnSync(process.execPath, [
    ...fixtureNativeTools(dir), repo + '/build/package-sdk.mjs',
    '--sdk', sdk, '--platform', 'linux-x64', '--version', '1.0.0', '--out', dir + '/dist',
  ], { encoding: 'utf8' });
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /stdx\/linux_x86_64_cjnative\/dynamic\/stdx\/too-new\.so requires GLIBC_2\.38/);
  assert.deepEqual(fs.readdirSync(dir + '/dist'), []);
});

for (const mode of ['smoke', 'installed']) {
  test(`Linux SDK ${mode} checks the installed runtime anchor`, (t) => {
    const dir = tmp(t, 'sdk-glibc-');
    const sdk = dir + '/host-sdk';
    fakeHostSdk(sdk);
    fs.unlinkSync(sdk + '/runtime/lib/linux_x86_64_cjnative/libcangjie-runtime.so');
    const result = spawnSync(process.execPath, [
      ...fixtureNativeTools(dir), repo + '/build/test-sdk.mjs',
      '--sdk', sdk, '--platform', 'linux-x64', '--mode', mode,
    ], { encoding: 'utf8', env: { ...process.env, TMPDIR: dir, TEMP: dir, TMP: dir } });
    assert.equal(result.status, 1, result.stderr);
    assert.match(result.stderr, /required anchor runtime\/lib\/linux_x86_64_cjnative\/libcangjie-runtime\.so was not scanned/);
  });

  test(`Linux SDK ${mode} fails closed on integer-register Float16 ABI in libclang_rt-builtins.a or stdlib .so`, (t) => {
    for (const variant of ['archive', 'shared']) {
      const dir = tmp(t, `sdk-f16-${variant}-`);
      const sdk = dir + '/host-sdk';
      fakeHostSdk(sdk);
      if (variant === 'archive') {
        put(sdk + '/lib/linux_x86_64_cjnative/libclang_rt-builtins.a', 'BAD_F16_ABI');
      } else {
        put(sdk + '/runtime/lib/linux_x86_64_cjnative/bad-f16.so', elfHeader());
      }
      const result = spawnSync(process.execPath, [
        ...fixtureNativeTools(dir), repo + '/build/test-sdk.mjs',
        '--sdk', sdk, '--platform', 'linux-x64', '--mode', mode,
      ], { encoding: 'utf8', env: { ...process.env, TMPDIR: dir, TEMP: dir, TMP: dir } });
      assert.equal(result.status, 1, `${mode}/${variant}: ${result.stderr}`);
      assert.match(result.stderr, /__extendhfsf2 does not read %xmm0/);
      if (variant === 'shared') assert.match(result.stderr, /bad-f16\.so/);
    }
  });
}

test('Linux packaging fails closed on integer-register Float16 ABI in builtins archive or stdlib .so before writing archives', (t) => {
  for (const variant of ['archive', 'shared']) {
    const dir = tmp(t, `pkg-f16-${variant}-`);
    const sdk = dir + '/host-sdk';
    fakeHostSdk(sdk);
    if (variant === 'archive') {
      put(sdk + '/lib/linux_x86_64_cjnative/libclang_rt-builtins.a', 'BAD_F16_ABI');
    } else {
      put(sdk + '/runtime/lib/linux_x86_64_cjnative/bad-f16.so', elfHeader());
    }
    const result = spawnSync(process.execPath, [
      ...fixtureNativeTools(dir), repo + '/build/package-sdk.mjs',
      '--sdk', sdk, '--platform', 'linux-x64', '--version', '1.0.0', '--out', dir + '/dist',
    ], { encoding: 'utf8' });
    assert.equal(result.status, 1, `${variant}: ${result.stderr}`);
    assert.match(result.stderr, /__extendhfsf2 does not read %xmm0/);
    assert.deepEqual(fs.readdirSync(dir + '/dist'), []);
  }
});

test('assertCleanSdkLayout fails closed for every forbidden packaged SDK path', (t) => {
  const forbidden = [
    'share',
    'share/cjcj',
    'stdx',
    'tools/bin/node',
    'tools/bin/node.exe',
    'tools/dtsparser/node_modules',
    'tools/dtsparser/node_modules/typescript',
    'tools/dtsparser/dependencies.json',
    'third_party/llvm/include',
    'third_party/llvm/include/llvm/IR',
    'third_party/llvm/runtime_shim',
    PY + 'lib/python3.11/test',
    PY + 'lib/python3.11/config-3.11-x86_64-linux-gnu',
    PY + 'lib/python3.11/site-packages/pip',
    PY + 'lib/python3.11/idlelib',
    PY + 'lib/python3.11/ensurepip',
    PY + 'lib/python3.11/tkinter',
    PY + 'lib/python3.11/encodings/__pycache__',
    PY + 'Lib/test',
    PY + 'Lib/site-packages/setuptools',
    PY + 'Lib/tkinter',
    PY + 'Lib/idlelib',
    PY + 'Lib/ensurepip',
    '.host',
    '.compiler-exec',
    '.target-tools',
    'libexec',
    'bin/cjc-stage1',
    'bin/cjc-stage1.exe',
    'bin/cjc.entry',
    'tools/bin/cjpm.entry',
  ];
  for (const rel of forbidden) {
    const sdk = tmp(t, 'clean-');
    put(sdk + '/bin/cjc');
    put(sdk + '/' + PY + 'lib/python3.11/os.py');
    if (/\.(?:entry|exe)$|\/node$|stage1$/.test(rel)) put(sdk + '/' + rel, 'x');
    else fs.mkdirSync(sdk + '/' + rel, { recursive: true });
    assert.throws(() => assertCleanSdkLayout(sdk), /forbidden packaged SDK path|unexpected legacy/, rel);
  }
  const clean = tmp(t, 'clean-ok-');
  for (const rel of [
    'bin/cjc',
    'tools/bin/hle',
    'tools/dtsparser/analysis.js',
    'third_party/llvm/lib/python3.11/site-packages/lldb/__init__.py',
    ...KEPT_PYTHON.map((rel) => PY + rel),
    PY + 'python311.dll',
    PY + 'DLLs/_ctypes.pyd',
    PY + 'Lib/os.py',
  ])
    put(clean + '/' + rel);
  assert.doesNotThrow(() => assertCleanSdkLayout(clean));
});

test('stagePackagedSdk installs the self-host LLVM handoffs into the CI SDK only', (t) => {
  assert.deepEqual(SELF_HOST_LLVM_HANDOFFS, [
    'third_party/llvm/include',
    'third_party/llvm/lib/libcjcj-llvm-passes.a',
    'third_party/llvm/runtime_shim',
  ]);
  const dir = tmp(t, 'pkg-handoffs-');
  const source = dir + '/host-sdk';
  fakeHostSdk(source);
  for (const rel of [
    '.host/marker',
    'internal-scratch/marker',
    'third_party/llvm/include-extra/x.h',
    'third_party/llvm/runtime_shim.txt',
    'third_party/llvm/lib/include/x.h',
    'third_party/llvm/bin/llvm-strip',
    'third_party/other/include/x.h',
    'include/cangjie/Cangjie.h',
  ]) put(source + '/' + rel, rel);
  const user = dir + '/user';
  const ci = dir + '/ci';
  stagePackagedSdk(source, user, sdkPlatform('linux-x64'));
  stagePackagedSdk(source, ci, sdkPlatform('linux-x64'), { ci: true });
  const handoffs = [
    'third_party/llvm/include',
    'third_party/llvm/include/llvm/IR/Module.h',
    'third_party/llvm/include/llvm-c/Core.h',
    'third_party/llvm/runtime_shim',
    'third_party/llvm/runtime_shim/cjselfhost_llvmshim.o',
  ];
  for (const rel of handoffs) {
    assert.equal(exists(user, rel), false, 'user SDK omits ' + rel);
    assert.equal(exists(ci, rel), true, 'CI SDK installs ' + rel);
  }
  for (const rel of [
    'LICENSE',
    'bin/cjc',
    'third_party/llvm/bin/lldb',
    'third_party/llvm/bin/llvm-strip',
    'third_party/llvm/lib/libLLVM.so.23.1',
    'third_party/llvm/lib/python3.11/site-packages/lldb/__init__.py',
    'third_party/llvm/lib/include/x.h',
    'tools/bin/hle',
    'tools/dtsparser/analysis.js',
  ]) {
    assert.equal(exists(user, rel), true, 'user SDK installs ' + rel);
    assert.equal(exists(ci, rel), true, 'CI SDK installs ' + rel);
  }
  // Only the handoffs are added for CI: every unlisted or build-internal path stays out.
  for (const rel of [
    '.host',
    'include',
    'internal-scratch',
    'share',
    'stdx',
    'tools/bin/node',
    'tools/dtsparser/node_modules',
    'third_party/llvm/include-extra',
    'third_party/llvm/runtime_shim.txt',
    'third_party/other',
    PY + 'lib/python3.11/test',
    PY + 'lib/python3.11/site-packages/pip',
  ]) {
    assert.equal(exists(user, rel), false, 'user SDK omits ' + rel);
    assert.equal(exists(ci, rel), false, 'CI SDK omits ' + rel);
  }
  assert.doesNotThrow(() => assertCleanSdkLayout(user));
  assert.throws(() => assertCleanSdkLayout(ci), /forbidden packaged SDK path: third_party\/llvm\/include$/);
  assert.doesNotThrow(() => assertCleanSdkLayout(ci, { selfHostHandoffs: true }));
});

test('assertCleanSdkLayout rejects leaked self-host LLVM handoffs unless the CI profile admits them', (t) => {
  for (const rel of SELF_HOST_HANDOFF_FILES) {
    const sdk = tmp(t, 'handoff-');
    put(sdk + '/bin/cjc');
    put(sdk + '/third_party/llvm/lib/libLLVM.so.23.1');
    put(sdk + '/' + rel, 'x');
    assert.throws(
      () => assertCleanSdkLayout(sdk),
      new RegExp('forbidden packaged SDK path: third_party/llvm/(?:include|runtime_shim)$'),
      rel,
    );
    assert.doesNotThrow(() => assertCleanSdkLayout(sdk, { selfHostHandoffs: true }), rel);
    // The CI exemption does not relax any other rule.
    put(sdk + '/share/cjcj/cjo/x.cjo');
    assert.throws(() => assertCleanSdkLayout(sdk, { selfHostHandoffs: true }), /forbidden packaged SDK path: share$/);
  }
  const clean = tmp(t, 'handoff-clean-');
  put(clean + '/third_party/llvm/lib/libLLVM.so.23.1');
  put(clean + '/third_party/llvm/include-extra/x.h');
  assert.doesNotThrow(() => assertCleanSdkLayout(clean));
});

test('embedded Python pruning is anchored to the Python root on POSIX and Windows', () => {
  for (const rel of PRUNED_PYTHON) assert.equal(prunedPythonPath(PY + rel), true, rel);
  for (const rel of KEPT_PYTHON) assert.equal(prunedPythonPath(PY + rel), false, rel);
  for (const rel of ['Lib/test', 'Lib/site-packages/pip', 'Lib/unittest', 'Lib/lib2to3', 'Lib/encodings/__pycache__', 'libs', 'Scripts', 'tcl', 'Tools', 'Doc', 'include'])
    assert.equal(prunedPythonPath(PY + rel), true, rel);
  for (const rel of ['Lib/site-packages', 'Lib/site-packages/lldb/__init__.py', 'Lib/site-packages/six.py', 'python311.dll', 'python.exe', 'DLLs/_ctypes.pyd', 'Lib/os.py', 'Lib/encodings/utf_8.py', 'Lib/ctypes/__init__.py', 'lib/python3.11/lib-dynload'])
    assert.equal(prunedPythonPath(PY + rel), false, rel);
  for (const rel of ['include/cangjie/Cangjie.h', 'third_party/llvm/lib/python3.11/site-packages/lldb', 'tools/lib/test', 'lib/linux_x86_64_cjnative/test'])
    assert.equal(prunedPythonPath(rel), false, rel);
});

test('envsetup templates expose no stdx paths on any host', (t) => {
  for (const target of RELEASE_TARGETS) {
    const platform = sdkPlatform(target.host);
    const sdk = tmp(t, 'envsetup-');
    installEnvsetup(sdk, platform);
    const scripts = platform.os === 'win32' ? ['sh', 'bat', 'ps1'] : ['sh'];
    assert.deepEqual(fs.readdirSync(sdk).sort(), scripts.map((ext) => 'envsetup.' + ext).sort(), target.key);
    for (const ext of scripts)
      assert.doesNotMatch(fs.readFileSync(sdk + '/envsetup.' + ext, 'utf8'), /stdx/i, target.key + ' ' + ext);
  }
});

test('package-sdk regenerates a stale host envsetup instead of shipping it', (t) => {
  const dir = tmp(t, 'pkg-envsetup-');
  const source = dir + '/host-sdk';
  fakeHostSdk(source);
  // A host SDK assembled before the templates dropped stdx still exports it.
  put(source + '/envsetup.sh', 'export PATH="${CANGJIE_HOME}/stdx/linux_x86_64_cjnative/dynamic/stdx:$PATH"\n');
  const result = spawnSync(
    process.execPath,
    [...fixtureNativeTools(dir), repo + '/build/package-sdk.mjs', '--sdk', source, '--platform', 'linux-x64', '--version', '1.0.0', '--out', dir + '/dist'],
    { encoding: 'utf8' },
  );
  assert.equal(result.status, 0, result.stderr);
  fs.mkdirSync(dir + '/fresh');
  assert.equal(spawnSync('tar', ['-xzf', dir + '/dist/cjcj-1.0.0-linux-x64.tar.gz', '-C', dir + '/fresh']).status, 0);
  const expected = tmp(t, 'envsetup-expected-');
  installEnvsetup(expected, sdkPlatform('linux-x64'));
  assert.equal(
    fs.readFileSync(dir + '/fresh/cangjie/envsetup.sh', 'utf8'),
    fs.readFileSync(expected + '/envsetup.sh', 'utf8'),
  );
});

test('assertWasmStdxInstall names every missing file of every tuple and needs no dynamic stdx', (t) => {
  assert.ok(WASM_STDX_FILES.includes('static/stdx/stdx.syntax.cjo'), 'WASM_STDX_FILES must require stdx.syntax.cjo');
  assert.ok(WASM_STDX_FILES.includes('static/stdx/libstdx.syntax.a'), 'WASM_STDX_FILES must require libstdx.syntax.a');
  assert.ok(WASM_STDX_LIBRARIES.includes('stdx.syntax'), 'WASM_STDX_LIBRARIES must link stdx.syntax');
  const root = tmp(t, 'wasm-stdx-');
  const tuples = ['wasm32_wasi_cjnative', 'wasm32_js_cjnative'];
  for (const tuple of tuples) for (const rel of WASM_STDX_FILES) put(root + '/' + tuple + '/' + rel);
  assertWasmStdxInstall(root, tuples);
  for (const tuple of tuples)
    for (const rel of WASM_STDX_FILES) {
      const file = root + '/' + tuple + '/' + rel;
      fs.renameSync(file, file + '.bak');
      assert.throws(() => assertWasmStdxInstall(root, tuples), (error) => error.message.includes(`is missing ${tuple}/${rel} under`));
      fs.renameSync(file + '.bak', file);
    }
  assert.throws(() => assertWasmStdxInstall(root, []), /no wasm32 stdx tuples/);
});

test('stdx is packed once per host, plus one wasm32 zip, and publish verifies 15 SDK + 6 stdx archives', async (t) => {
  assert.deepEqual(RELEASE_TARGETS.filter(isWasmStdxPackTarget).map((x) => x.key), ['linux-x64-wasm']);
  assert.equal(RELEASE_TARGETS.some((x) => isStdxHost(x) && isWasmStdxPackTarget(x)), false);
  assert.deepEqual([...STDX_HOSTS].sort(), ['darwin-arm64', 'darwin-x64', 'linux-aarch64', 'linux-x64', 'windows-x64']);
  assert.equal(RELEASE_TARGETS.filter(isStdxHost).length, 5);
  assert.equal(isStdxHost(RELEASE_TARGETS.find((x) => x.key === 'linux-arm64')), true);
  assert.equal(isStdxHost(RELEASE_TARGETS.find((x) => x.key === 'win32-x64')), true);
  assert.equal(isStdxHost(RELEASE_TARGETS.find((x) => x.key === 'linux-x64-ohos')), false);
  const sets = releaseArchiveSets('1.0.0');
  assert.equal(sets.length, 21);
  assert.deepEqual(sets.at(-1), ['cjcj-stdx-1.0.0-wasm.zip', 'cjcj-stdx-1.0.0-wasm.zip.sha256']);
  assert.ok(sets.every(([name]) => !name.includes('win32-')), 'all Windows release archives use windows-x64-*');
  assert.equal(sets.filter(([name]) => name.startsWith('cjcj-stdx-')).length, 6);
  assert.ok(sets.every(([name]) => !name.startsWith('cjcj-stdx-') || name.endsWith('.zip')));
  const out = tmp(t, 'publish-');
  for (const set of sets) {
    put(out + '/' + set[0], set[0]);
    await writeChecksums(out, set);
  }
  const assets = await verifiedReleaseAssets(out, '1.0.0');
  assert.equal(assets.length, 42);
  for (const host of [...STDX_HOSTS, 'wasm'])
    assert.ok(assets.includes(path.join(out, 'cjcj-stdx-1.0.0-' + host + '.zip')), host);
  const wasmZip = out + '/cjcj-stdx-1.0.0-wasm.zip';
  fs.renameSync(wasmZip, wasmZip + '.bak');
  await assert.rejects(verifiedReleaseAssets(out, '1.0.0'), /missing release asset: cjcj-stdx-1\.0\.0-wasm\.zip/);
  fs.renameSync(wasmZip + '.bak', wasmZip);
  const stdxZip = out + '/cjcj-stdx-1.0.0-windows-x64.zip';
  fs.renameSync(stdxZip, stdxZip + '.bak');
  await assert.rejects(verifiedReleaseAssets(out, '1.0.0'), /missing release asset: cjcj-stdx-1\.0\.0-windows-x64\.zip/);
  fs.renameSync(stdxZip + '.bak', stdxZip);
  fs.appendFileSync(stdxZip, 'tampered');
  await assert.rejects(verifiedReleaseAssets(out, '1.0.0'), /checksum mismatch: cjcj-stdx-1\.0\.0-windows-x64\.zip\.sha256/);
});

test('relocated verification passes the separately extracted stdx and compiler CJO', () => {
  const args = relocatedTestArgs({
    repo: '/r',
    platform: 'linux-x64',
    sdk: '/fresh/cangjie',
    stdxDir: '/stdx-root',
    compilerCjo: '/hidden/share/cjcj/cjo',
    languageInputs: '/lang',
  });
  assert.equal(args[0], path.join('/r', 'build/test-sdk.mjs'));
  assert.deepEqual(args.slice(args.indexOf('--stdx-dir'), args.indexOf('--stdx-dir') + 2), ['--stdx-dir', '/stdx-root']);
  assert.deepEqual(args.slice(args.indexOf('--compiler-cjo'), args.indexOf('--compiler-cjo') + 2), ['--compiler-cjo', '/hidden/share/cjcj/cjo']);
  assert.ok(!relocatedTestArgs({ repo: '/r', platform: 'linux-x64', sdk: '/s' }).includes('--stdx-dir'));
  const testSdk = fs.readFileSync(path.join(repo, 'build/test-sdk.mjs'), 'utf8');
  assert.match(testSdk, /options\['stdx-dir'\]/);
  assert.match(testSdk, /options\['compiler-cjo'\]/);
  assert.match(
    fs.readFileSync(path.join(repo, 'build/sdk-checks/packages.mjs'), 'utf8'),
    /precompiledStdxMacros\(\{ sdk, stdx, work, platform \}\)/,
  );
});

test('precompiled stdx macros see dynamic/stdx on the loader path while compiling', () => {
  const win = sdkPlatform('windows-x64');
  const stdxDll = 'C:\\stdx\\windows_x86_64_cjnative\\dynamic\\stdx';
  assert.deepEqual(prependLoaderPath({ PATH: 'C:\\sdk\\runtime;C:\\Windows', X: '1' }, win, stdxDll), {
    PATH: stdxDll + ';C:\\sdk\\runtime;C:\\Windows',
    X: '1',
  });
  const linux = sdkPlatform('linux-x64');
  assert.deepEqual(prependLoaderPath({}, linux, '/stdx/dynamic/stdx'), { LD_LIBRARY_PATH: '/stdx/dynamic/stdx' });
  assert.equal(
    prependLoaderPath({ LD_LIBRARY_PATH: '/sdk/runtime' }, linux, '/stdx/dynamic/stdx').LD_LIBRARY_PATH,
    '/stdx/dynamic/stdx:/sdk/runtime',
  );
  const source = fs.readFileSync(path.join(repo, 'build/sdk-checks/packages.mjs'), 'utf8');
  const body = source.slice(source.indexOf('export async function precompiledStdxMacros'), source.indexOf('export async function macroInstall'));
  // One loader environment, with dynamic/stdx first, serves -compile and -run.
  assert.match(body, /const env = prependLoaderPath\(cleanSdkEnvironment\(sdk, platform\), native, libraries\);/);
  assert.match(body, /await run\(name \+ '-compile', \[/);
  assert.doesNotMatch(body, /-compile', \[[^\]]*\], [a-zA-Z]/, '-compile must use the shared env');
  assert.match(body, /await run\(name \+ '-run', \[output\], env, marker\);/);
  assert.doesNotMatch(body, /runEnv/);
});

test('stripPackagedBinaries strips only regular native executables in bin/ and tools/bin/', (t) => {
  const sdk = tmp(t, 'strip-');
  const elf = Buffer.from([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0]);
  const macho = Buffer.from([0xcf, 0xfa, 0xed, 0xfe, 7, 0, 0, 1]);
  const fat = Buffer.from([0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 2]);
  const javaClass = Buffer.from([0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 52]);
  const pe = Buffer.from([0x4d, 0x5a, 0x90, 0, 3, 0, 0, 0]);
  put(sdk + '/bin/cjc', elf);
  put(sdk + '/bin/cjc.sh', '#!/bin/sh\n');
  fs.symlinkSync('cjc', sdk + '/bin/cjc-frontend');
  put(sdk + '/tools/bin/cjpm', elf);
  put(sdk + '/tools/bin/build.mjs', 'export {};\n');
  put(sdk + '/tools/bin/LSPServer', macho);
  put(sdk + '/tools/bin/cjfmt', fat);
  put(sdk + '/tools/bin/Probe.class', javaClass);
  put(sdk + '/bin/libc++.dll', pe);
  put(sdk + '/tools/bin/cjlint.exe', pe);
  put(sdk + '/third_party/llvm/bin/lldb', elf);
  fs.symlinkSync('../../third_party/llvm/bin/lldb', sdk + '/tools/bin/cjdb');
  put(sdk + '/tools/lib/libcjfmt.so', elf);
  assert.deepEqual(
    ['bin/cjc', 'bin/cjc.sh', 'tools/bin/LSPServer', 'tools/bin/cjfmt', 'tools/bin/Probe.class', 'tools/bin/cjlint.exe'].map((rel) => nativeBinaryKind(sdk + '/' + rel)),
    ['elf', null, 'macho', 'macho', null, 'pe'],
  );
  const record = (platform) => {
    const calls = [];
    const stripped = stripPackagedBinaries(sdk, sdkPlatform(platform), { exec: (cmd, args) => calls.push([cmd, ...args]) });
    return { calls, stripped };
  };
  const linux = record('linux-x64');
  assert.deepEqual(linux.stripped, ['bin/cjc', 'tools/bin/cjpm']);
  const llvmStrip = path.join(sdk, 'third_party/llvm/bin/llvm-strip');
  for (const [i, rel] of linux.stripped.entries()) {
    assert.ok(['strip', llvmStrip].includes(linux.calls[i][0]), linux.calls[i][0]);
    assert.deepEqual(linux.calls[i].slice(1), ['--strip-unneeded', path.join(sdk, rel)]);
  }
  const darwin = record('darwin-arm64');
  assert.deepEqual(darwin.stripped, ['tools/bin/LSPServer', 'tools/bin/cjfmt']);
  assert.deepEqual(
    darwin.calls,
    darwin.stripped.flatMap((rel) => [
      ['strip', '-x', path.join(sdk, rel)],
      ['codesign', '-s', '-', '-f', path.join(sdk, rel)],
    ]),
  );
  assert.deepEqual(record('windows-x64'), { calls: [], stripped: [] }, 'PE images stay as linked without llvm-strip.exe');
  put(sdk + '/third_party/llvm/bin/llvm-strip.exe', 'tool');
  const win = record('windows-x64');
  assert.deepEqual(win.stripped, ['tools/bin/cjlint.exe']);
  assert.deepEqual(win.calls, [[llvmStrip + '.exe', '--strip-unneeded', path.join(sdk, 'tools/bin/cjlint.exe')]]);
  assert.ok(fs.lstatSync(sdk + '/bin/cjc-frontend').isSymbolicLink());
});

test('stripPackagedBinaries strips a real Linux executable and keeps it runnable', (t) => {
  if (process.platform !== 'linux') return t.skip('host strip check runs on Linux');
  const sdk = tmp(t, 'strip-real-');
  put(sdk + '/probe.c', 'int main(void) { return 7; }\n');
  fs.mkdirSync(sdk + '/bin');
  const cc = spawnSync('cc', ['-g', sdk + '/probe.c', '-o', sdk + '/bin/probe'], { encoding: 'utf8' });
  if (cc.error?.code === 'ENOENT') return t.skip('no C compiler');
  assert.equal(cc.status, 0, cc.stderr);
  const before = fs.statSync(sdk + '/bin/probe').size;
  assert.deepEqual(stripPackagedBinaries(sdk, sdkPlatform('linux-x64')), ['bin/probe']);
  assert.ok(fs.statSync(sdk + '/bin/probe').size < before);
  assert.equal(spawnSync(sdk + '/bin/probe').status, 7);
});

test('SDK archive command: pigz on Linux and macOS, single-threaded fallback, zip on Windows', async () => {
  const { sdkArchiveCommand } = await import('../../build/package/archive.mjs');
  const at = { archive: '/out/a.tar.gz', dir: '/work', entry: 'cangjie' };
  const tail = ['-C', '/work', 'cangjie'];
  assert.deepEqual(sdkArchiveCommand({ os: 'linux', gzip: '/usr/bin/pigz', ...at }), { tarArgs: ['-I', '/usr/bin/pigz', '-cf', '/out/a.tar.gz', ...tail] });
  assert.deepEqual(sdkArchiveCommand({ os: 'linux', gzip: null, ...at }), { tarArgs: ['-czf', '/out/a.tar.gz', ...tail] });
  // macOS never hands pigz to tar (-I is "files from" in the default bsdtar); tar streams to pigz.
  assert.deepEqual(sdkArchiveCommand({ os: 'darwin', gzip: '/opt/homebrew/bin/pigz', ...at }), { tarArgs: ['-cf', '-', ...tail], compressor: '/opt/homebrew/bin/pigz' });
  assert.deepEqual(sdkArchiveCommand({ os: 'darwin', gzip: null, ...at }), { tarArgs: ['-czf', '/out/a.tar.gz', ...tail] });
  assert.deepEqual(sdkArchiveCommand({ os: 'win32', gzip: null, ...at }), { tarArgs: ['--format', 'zip', '-cf', '/out/a.tar.gz', ...tail] });
  assert.deepEqual(sdkArchiveCommand({ os: 'linux', ci: true, gzip: null, ...at }), { tarArgs: ['-I', 'gzip -1', '-cf', '/out/a.tar.gz', ...tail] });
  assert.deepEqual(sdkArchiveCommand({ os: 'linux', ci: true, gzip: '/p/pigz', ...at }), { tarArgs: ['-I', '/p/pigz -1', '-cf', '/out/a.tar.gz', ...tail] });
});

test('tar piped through pigz writes a plain gzip archive and fails closed on either side', { skip: process.platform === 'win32' }, async t => {
  const { parallelGzip, pipeTarThroughCompressor } = await import('../../build/package/archive.mjs');
  const dir = tmp(t, 'pkg-pipe-');
  put(dir + '/work/cangjie/bin/cjc', 'cjc');
  put(dir + '/work/cangjie/lib/a.txt', 'a');
  const bin = dir + '/bin', log = dir + '/pigz.log';
  fs.mkdirSync(bin);
  // A stand-in pigz that records that it ran and defers to gzip for the bytes.
  fs.writeFileSync(bin + '/pigz', '#!/bin/sh\necho "ran $#" >> "' + log + '"\nexec gzip -c "$@"\n', { mode: 0o755 });
  const pigz = parallelGzip(bin + path.delimiter + '/nonexistent');
  assert.equal(pigz, bin + '/pigz');
  assert.equal(parallelGzip('/nonexistent'), null);

  const archive = dir + '/sdk.tar.gz';
  await pipeTarThroughCompressor('tar', ['-cf', '-', '-C', dir + '/work', 'cangjie'], pigz, archive);
  assert.match(fs.readFileSync(log, 'utf8'), /^ran 0$/m, 'pigz reads tar from stdin with no extra arguments');
  assert.equal(spawnSync('gzip', ['-t', archive]).status, 0, 'archive must stay a plain gzip stream');
  const listing = spawnSync('tar', ['-tzf', archive], { encoding: 'utf8' });
  assert.equal(listing.status, 0, listing.stderr);
  assert.ok(listing.stdout.includes('cangjie/bin/cjc\n'));
  assert.ok(listing.stdout.includes('cangjie/lib/a.txt\n'));

  // tar failing (missing directory) must fail the archive and leave no partial file.
  const broken = dir + '/broken.tar.gz';
  await assert.rejects(pipeTarThroughCompressor('tar', ['-cf', '-', '-C', dir + '/missing', 'cangjie'], pigz, broken), /tar exited/);
  assert.equal(fs.existsSync(broken), false);
  // A failing compressor must fail the archive too.
  fs.writeFileSync(bin + '/badzip', '#!/bin/sh\ncat > /dev/null\nexit 3\n', { mode: 0o755 });
  await assert.rejects(pipeTarThroughCompressor('tar', ['-cf', '-', '-C', dir + '/work', 'cangjie'], bin + '/badzip', broken), /badzip exited 3/);
  assert.equal(fs.existsSync(broken), false);
});

test('only the 5 primary host packages repeat the relocated 15-package compiler self-compile', () => {
  const full = RELEASE_TARGETS.filter(relocatedSelfCompile).map((t) => t.key).sort();
  assert.deepEqual(full, ['darwin-arm64', 'darwin-x64', 'linux-arm64', 'linux-x64', 'win32-x64']);
  assert.equal(RELEASE_TARGETS.length - full.length, 10);
  assert.equal(relocatedSelfCompile(undefined), true, 'an untargeted local pack keeps the full verification');
  for (const target of RELEASE_TARGETS) {
    const args = relocatedTestArgs({
      repo: '/r', platform: target.host, sdk: '/fresh/cangjie', compilerCjo: '/hidden/share/cjcj/cjo',
      selfCompile: relocatedSelfCompile(target), cross: target.cross,
    });
    const primary = relocatedSelfCompile(target);
    assert.equal(args.includes('--repo'), primary, target.key + ' --repo');
    assert.equal(args.includes('--compiler-cjo'), primary, target.key + ' --compiler-cjo');
    assert.deepEqual(args.slice(1, 3), ['--mode', 'installed'], target.key + ' keeps envsetup/hello/cjpm/macro checks');
    if (target.cross.length)
      assert.deepEqual(args.slice(args.indexOf('--cross'), args.indexOf('--cross') + 2), ['--cross', target.cross.join(',')]);
    else assert.ok(!args.includes('--cross'), target.key + ' has no cross overlay');
    if (!primary) assert.ok(target.cross.length, target.key + ' is a cross-overlay package');
  }
  const packageSdk = fs.readFileSync(path.join(repo, 'build/package-sdk.mjs'), 'utf8');
  assert.match(packageSdk, /selfCompile: relocatedSelfCompile\(target\)/);
  assert.match(packageSdk, /cross: targets/);
  const testSdk = fs.readFileSync(path.join(repo, 'build/test-sdk.mjs'), 'utf8');
  assert.match(testSdk, /missingCrossOverlay\(sdk, crossKeys\)/);
  assert.match(testSdk, /if \(options\.repo\) \{/, 'the compiler self-compile stays gated on --repo');
});

test('relocated verification reports every missing cross overlay directory', (t) => {
  const sdk = fs.mkdtempSync(path.join(os.tmpdir(), 'cross-overlay-'));
  t.after(() => fs.rmSync(sdk, { recursive: true, force: true }));
  assert.deepEqual(missingCrossOverlay(sdk, []), []);
  assert.deepEqual(missingCrossOverlay(sdk, ['android-aarch64']), [
    'modules/linux_android_aarch64_cjnative/std/std.core.cjo',
    'lib/linux_android_aarch64_cjnative',
    'runtime/lib/linux_android_aarch64_cjnative',
  ]);
  for (const rel of ['modules/linux_android_aarch64_cjnative/std', 'lib/linux_android_aarch64_cjnative', 'runtime/lib/linux_android_aarch64_cjnative'])
    fs.mkdirSync(path.join(sdk, rel), { recursive: true });
  fs.writeFileSync(path.join(sdk, 'modules/linux_android_aarch64_cjnative/std/std.core.cjo'), 'cjo');
  assert.deepEqual(missingCrossOverlay(sdk, ['android-aarch64']), []);
  assert.throws(() => missingCrossOverlay(sdk, ['plan9-x64']), /unknown cross target plan9-x64/);
});

test('relocated verification requires the threaded build and libc source of each wasm32 target', (t) => {
  const common = (tuple) => [
    'modules/' + tuple + '/std/std.core.cjo',
    'lib/' + tuple,
    'runtime/lib/' + tuple,
    'modules/' + tuple + '/std/std.ast.cjo',
    'lib/' + tuple + '/libcangjie-std-core.a',
    'lib/' + tuple + '/libcangjie-std-ast.a',
    'runtime/lib/' + tuple + '/libcangjie-runtime.a',
    'install-ON/modules/' + tuple + '/std/std.core.cjo',
    'install-ON/modules/' + tuple + '/std/std.ast.cjo',
    'install-ON/lib/' + tuple + '/libcangjie-std-core.a',
    'install-ON/lib/' + tuple + '/libcangjie-std-ast.a',
    'install-ON/runtime/lib/' + tuple + '/libcangjie-runtime.a',
  ];
  const js = 'wasm32_js_cjnative';
  const required = {
    'wasm32-wasi': [...common('wasm32_wasi_cjnative'), 'third_party/wasi-sysroot/lib/wasm32-wasi/libc.a', 'tools/wasm/run_wasi.mjs'],
    'wasm32-js': [...common(js), 'lib/' + js + '/libc.a', 'install-ON/runtime/lib/' + js + '/libc.a'],
  };
  const sdk = fs.mkdtempSync(path.join(os.tmpdir(), 'wasm-overlay-'));
  t.after(() => fs.rmSync(sdk, { recursive: true, force: true }));
  const keys = Object.keys(required);
  assert.deepEqual(missingCrossOverlay(sdk, keys), keys.flatMap((key) => required[key]));
  for (const key of keys) {
    for (const rel of required[key].filter((rel) => path.extname(rel))) {
      fs.mkdirSync(path.join(sdk, path.dirname(rel)), { recursive: true });
      fs.writeFileSync(path.join(sdk, rel), '');
    }
  }
  const p1 = 'third_party/wasi-sysroot/lib/wasm32-wasi/libc.a';
  fs.unlinkSync(path.join(sdk, p1));
  put(path.join(sdk, 'third_party/wasi-sysroot/lib/wasm32-wasip2/libc.a'));
  assert.deepEqual(missingCrossOverlay(sdk, keys), [p1]);
  put(path.join(sdk, p1));
  assert.deepEqual(missingCrossOverlay(sdk, keys), []);
  // One target's files never satisfy the other.
  fs.rmSync(path.join(sdk, 'install-ON/runtime/lib', js), { recursive: true });
  assert.deepEqual(missingCrossOverlay(sdk, keys), [
    'install-ON/runtime/lib/' + js + '/libcangjie-runtime.a',
    'install-ON/runtime/lib/' + js + '/libc.a',
  ]);
});

test('publish --ci-run-id accepts only a green push-triggered ci.yml run on the exact commit', () => {
  const sha = 'a'.repeat(40);
  const run = { path: '.github/workflows/ci.yml', conclusion: 'success', head_sha: sha, event: 'push' };
  assert.doesNotThrow(() => assertCiRunAttestsCommit(run, sha));
  for (const [field, value, detail] of [
    ['event', 'pull_request', "event is 'pull_request', expected 'push'"],
    ['event', 'workflow_dispatch', "event is 'workflow_dispatch', expected 'push'"],
    ['event', undefined, "event is 'undefined', expected 'push'"],
    ['path', '.github/workflows/release.yml', "path is '.github/workflows/release.yml'"],
    ['conclusion', 'failure', "conclusion is 'failure'"],
    ['head_sha', 'b'.repeat(40), `head_sha is '${'b'.repeat(40)}'`],
  ]) {
    assert.throws(
      () => assertCiRunAttestsCommit({ ...run, [field]: value }, sha),
      (error) => error.message === `CI run is not a successful CI check for ${sha}: ${detail}`,
      `${field}=${value}`,
    );
  }
  assert.throws(() => assertCiRunAttestsCommit(null, sha), /CI run is not a successful CI check/);
});

for (const version of ['wasip2', 'wasip3'])
test(version + ' overlay requires the P2 sysroot, adapters and guest bindings, without threads', t => {
  const sdk = tmp(t, version + '-overlay-');
  const tuple = 'wasm32_' + version + '_cjnative';
  const root = 'third_party/wasi-sysroot/';
  const lib = root + 'lib/wasm32-wasip2/';
  const files = [
    'modules/' + tuple + '/std/std.core.cjo', 'modules/' + tuple + '/std/std.ast.cjo',
    'lib/' + tuple + '/libcangjie-std-core.a', 'lib/' + tuple + '/libcangjie-std-ast.a',
    'runtime/lib/' + tuple + '/libcangjie-runtime.a', root + 'include/wasm32-wasip2/cjcj_network.h',
    root + 'share/wasm32-wasip2/wit/network.wit', lib + 'libc.a', lib + 'crt1-command.o',
    root + 'share/wasm32-wasip2/wit/deps/http/handler.wit', root + 'share/wasm32-wasip2/wit/deps/sockets/world.wit',
    lib + 'libcjcj-network.a', lib + 'wasi_snapshot_preview1.command.wasm', lib + 'wasi_snapshot_preview1.reactor.wasm',
  ];
  files.push('modules/' + tuple + '/rt_wasm.cjo', 'lib/' + tuple + '/wasm-toolchain.id');
  const tools = ['tools/wasm/wasm-tools', ...(version === 'wasip3' ? ['tools/wasm/p3/wasm-tools'] : [])];
  const missing = (exe = '') => missingCrossOverlay(sdk, ['wasm32-' + version], { exe });
  put(sdk + '/' + root + 'lib/wasm32-wasip1/libc.a', 'legacy');
  for (const rel of files) put(sdk + '/' + rel, 'p2');
  assert.deepEqual(missing(), tools);
  for (const tool of tools) {
    put(sdk + '/' + tool, 'binary');
    fs.chmodSync(sdk + '/' + tool, 0o755);
  }
  assert.deepEqual(missing(), []);
  assert.deepEqual(missing('.exe'), tools.map(name => name + '.exe'));
  for (const tool of tools) put(sdk + '/' + tool + '.exe', 'binary');
  assert.deepEqual(missing('.exe'), []);
  if (process.platform !== 'win32') {
    fs.chmodSync(sdk + '/' + tools[0], 0o644);
    assert.deepEqual(missing(), [tools[0]]);
    fs.chmodSync(sdk + '/' + tools[0], 0o755);
  }
  for (const rel of files) {
    fs.unlinkSync(sdk + '/' + rel);
    assert.deepEqual(missing(), [rel]);
    put(sdk + '/' + rel, 'p2');
  }
});
