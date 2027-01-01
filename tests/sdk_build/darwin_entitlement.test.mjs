import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { installCompilerBinaries } from '../../build/build-compiler.mjs';
import { sdkPlatform } from '../../build/lib/platforms.mjs';
import {
  DARWIN_ENTITLEMENT_PATH,
  assertCleanSdkLayout,
  assertDarwinEntitlement,
  installDarwinEntitlement,
  stagePackagedSdk,
} from '../../build/package/layout.mjs';

const TEMPLATE = path.join(repo, 'build/templates/entitlement.plist');
const DARWIN_HOSTS = ['darwin-arm64', 'darwin-x64'];
const NON_DARWIN_HOSTS = ['linux-x64', 'linux-aarch64', 'windows-x64'];

function fixture(t, prefix = 'darwin-entitlement-') {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function put(file, content = '') {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content);
}

test('canonical entitlement.plist is a valid XML 1.0 plist enabling get-task-allow', (t) => {
  const raw = fs.readFileSync(TEMPLATE, 'utf8');
  assert.ok(raw.startsWith('<?xml version="1.0" encoding="UTF-8"?>\n'));
  const sdk = fixture(t);
  for (const key of DARWIN_HOSTS) {
    const platform = sdkPlatform(key);
    const installed = installDarwinEntitlement(sdk, platform);
    assert.equal(installed, path.join(sdk, DARWIN_ENTITLEMENT_PATH));
    assert.equal(fs.readFileSync(installed, 'utf8'), raw);
    assert.equal(assertDarwinEntitlement(sdk, platform), installed);
  }
  const py = spawnSync('python3', [
    '-c',
    [
      'import json, plistlib, sys, xml.etree.ElementTree as ET',
      'data = open(sys.argv[1], "rb").read()',
      'ET.fromstring(data)',
      'print(json.dumps(plistlib.loads(data)))',
    ].join('; '),
    TEMPLATE,
  ], { encoding: 'utf8' });
  if (py.error?.code !== 'ENOENT') {
    assert.equal(py.status, 0, py.stderr);
    assert.deepEqual(JSON.parse(py.stdout), { 'com.apple.security.get-task-allow': true });
  }
});

test('assertDarwinEntitlement and assertCleanSdkLayout fail closed on missing or invalid plists', (t) => {
  const valid = fs.readFileSync(TEMPLATE, 'utf8');
  for (const key of DARWIN_HOSTS) {
    const platform = sdkPlatform(key);
    const sdk = fixture(t);
    assert.throws(
      () => assertDarwinEntitlement(sdk, platform),
      /missing Darwin debug entitlement: lib\/entitlement\.plist/,
    );
    assert.throws(
      () => assertCleanSdkLayout(sdk, { platform }),
      /missing Darwin debug entitlement: lib\/entitlement\.plist/,
    );

    const plist = path.join(sdk, DARWIN_ENTITLEMENT_PATH);
    put(plist, '');
    assert.throws(() => assertDarwinEntitlement(sdk, platform), /missing Darwin debug entitlement/);

    // Leading XML comment before <?xml?> is invalid XML 1.0 and rejected by strict plist parsers.
    put(plist, '<!-- header -->\n' + valid);
    assert.throws(() => assertDarwinEntitlement(sdk, platform), /invalid Darwin debug entitlement XML prologue/);

    put(plist, valid.replace(/<!DOCTYPE[^>]+>\n/, ''));
    assert.throws(() => assertDarwinEntitlement(sdk, platform), /invalid Darwin debug entitlement DOCTYPE/);

    put(plist, '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><array/></plist>\n');
    assert.throws(() => assertDarwinEntitlement(sdk, platform), /invalid Darwin debug entitlement plist structure/);

    put(plist, valid.replace('<true/>', '<false/>'));
    assert.throws(() => assertDarwinEntitlement(sdk, platform), /must enable com\.apple\.security\.get-task-allow/);

    put(plist, valid);
    assert.equal(assertDarwinEntitlement(sdk, platform), plist);
    assert.doesNotThrow(() => assertCleanSdkLayout(sdk, { platform }));
  }

  // Non-Darwin platforms neither install nor require lib/entitlement.plist.
  const nonDarwin = fixture(t);
  for (const key of NON_DARWIN_HOSTS) {
    const platform = sdkPlatform(key);
    assert.equal(installDarwinEntitlement(nonDarwin, platform), null);
    assert.equal(assertDarwinEntitlement(nonDarwin, platform), null);
    assert.doesNotThrow(() => assertCleanSdkLayout(nonDarwin, { platform }));
    assert.equal(fs.existsSync(path.join(nonDarwin, DARWIN_ENTITLEMENT_PATH)), false);
  }
});

test('stagePackagedSdk installs canonical lib/entitlement.plist on Darwin only', (t) => {
  const canonical = fs.readFileSync(TEMPLATE, 'utf8');
  for (const key of DARWIN_HOSTS) {
    const dir = fixture(t);
    const source = path.join(dir, 'host-sdk');
    const dest = path.join(dir, 'staged');
    const platform = sdkPlatform(key);
    put(path.join(source, 'LICENSE'), 'license');
    put(path.join(source, 'bin/cjc'), 'cjc');
    put(path.join(source, 'lib/entitlement.plist'), 'stale-invalid-content');
    stagePackagedSdk(source, dest, platform);
    const installed = path.join(dest, DARWIN_ENTITLEMENT_PATH);
    assert.equal(fs.readFileSync(installed, 'utf8'), canonical, key);
    assert.doesNotThrow(() => assertCleanSdkLayout(dest, { platform }));

    // Removing the staged entitlement fails closed in layout verification.
    fs.unlinkSync(installed);
    assert.throws(
      () => assertCleanSdkLayout(dest, { platform }),
      /missing Darwin debug entitlement: lib\/entitlement\.plist/,
    );
  }

  for (const key of NON_DARWIN_HOSTS) {
    const dir = fixture(t);
    const source = path.join(dir, 'host-sdk');
    const dest = path.join(dir, 'staged');
    const platform = sdkPlatform(key);
    put(path.join(source, 'LICENSE'), 'license');
    put(path.join(source, 'bin/cjc' + platform.exe), 'cjc');
    stagePackagedSdk(source, dest, platform);
    assert.equal(fs.existsSync(path.join(dest, DARWIN_ENTITLEMENT_PATH)), false, key);
  }
});

test('installCompilerBinaries stages lib/entitlement.plist for Darwin SDK builds only', (t) => {
  const canonical = fs.readFileSync(TEMPLATE, 'utf8');
  for (const key of DARWIN_HOSTS) {
    const dir = fixture(t);
    const out = path.join(dir, 'sdk');
    const product = path.join(dir, 'cjc');
    put(product, 'cjc-binary');
    const platform = sdkPlatform(key);
    installCompilerBinaries(out, product, platform, { stage1: false });
    const installed = path.join(out, DARWIN_ENTITLEMENT_PATH);
    assert.equal(fs.readFileSync(installed, 'utf8'), canonical, key);
    assert.equal(assertDarwinEntitlement(out, platform), installed);
  }
  const linuxDir = fixture(t);
  const linuxOut = path.join(linuxDir, 'sdk');
  const linuxProduct = path.join(linuxDir, 'cjc');
  put(linuxProduct, 'not-elf');
  installCompilerBinaries(linuxOut, linuxProduct, sdkPlatform('linux-x64'), { stage1: false });
  assert.equal(fs.existsSync(path.join(linuxOut, DARWIN_ENTITLEMENT_PATH)), false);
});

test('package-sdk ships lib/entitlement.plist inside Darwin release tarballs and wires fail-closed verification', (t) => {
  const canonical = fs.readFileSync(TEMPLATE, 'utf8');
  const packageSdkSource = fs.readFileSync(path.join(repo, 'build/package-sdk.mjs'), 'utf8');
  assert.match(packageSdkSource, /assertCleanSdkLayout\(sdk,\s*\{\s*selfHostHandoffs:\s*ci,\s*platform\s*\}\)/);
  const testSdkSource = fs.readFileSync(path.join(repo, 'build/test-sdk.mjs'), 'utf8');
  assert.match(testSdkSource, /assertDarwinEntitlement\(sdk,\s*platform\)/);

  // Skip real tar/packaging subprocess check on Windows hosts.
  if (process.platform === 'win32') return;
  for (const key of DARWIN_HOSTS) {
    const dir = fixture(t);
    const source = path.join(dir, 'host-sdk');
    const dist = path.join(dir, 'dist');
    const platform = sdkPlatform(key);
    put(path.join(source, 'LICENSE'), 'license\n');
    put(path.join(source, 'bin/cjc'), 'non-macho-stub\n');
    put(path.join(source, 'third_party/llvm/bin/lldb'), 'lldb-stub\n');
    put(path.join(source, 'lib', platform.tuple, 'libcangjie-std-core.a'), '!<arch>\n');
    // Pre-create a fake llvm-strip-19 so darwinPackagingExec resolves without needing host llvm-19.
    const result = spawnSync(
      process.execPath,
      [
        path.join(repo, 'build/package-sdk.mjs'),
        '--sdk',
        source,
        '--platform',
        key,
        '--version',
        '1.0.0',
        '--out',
        dist,
      ],
      { encoding: 'utf8' },
    );
    // On Linux hosts without llvm-18/19 installed, darwinPackagingExec requires llvm-strip;
    // when available (or on macOS), verify the packed tarball directly carries the canonical plist.
    if (result.status !== 0 && /Darwin cross build requires clang, lld and llvm/.test(result.stderr)) {
      t.skip('host lacks llvm-18/19 for darwinPackagingExec');
      return;
    }
    assert.equal(result.status, 0, result.stderr);
    const archive = path.join(dist, `cjcj-1.0.0-${key}.tar.gz`);
    const extracted = spawnSync('tar', ['-xOf', archive, 'cangjie/' + DARWIN_ENTITLEMENT_PATH], {
      encoding: 'utf8',
    });
    assert.equal(extracted.status, 0, extracted.stderr);
    assert.equal(extracted.stdout, canonical, key);
  }
});
