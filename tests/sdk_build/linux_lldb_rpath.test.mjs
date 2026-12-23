import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { sdkPlatform } from '../../build/lib/platforms.mjs';
import {
  assertLinuxLldbRpath,
  parseElfDynamicRpaths,
  verifyLinuxLldbRpath,
} from '../../build/lib/sdk-install.mjs';

const linuxX64 = sdkPlatform('linux-x64');
const darwinArm64 = sdkPlatform('darwin-arm64');

const runpathOutput = (value) =>
  ` 0x0000000000000001 (NEEDED)             Shared library: [libLLVM.so.23.1]\n` +
  ` 0x000000000000001d (RUNPATH)            Library runpath: [${value}]\n`;

const rpathOutput = (value) =>
  ` 0x0000000000000001 (NEEDED)             Shared library: [libLLVM.so.23.1]\n` +
  ` 0x000000000000000f (RPATH)              Library rpath: [${value}]\n`;

const noRpathOutput =
  ' 0x0000000000000001 (NEEDED)             Shared library: [libLLVM.so.23.1]\n';

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'linux-lldb-rpath-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

test('parseElfDynamicRpaths extracts colon-separated entries from RPATH and RUNPATH lines', () => {
  assert.deepEqual(parseElfDynamicRpaths(runpathOutput('$ORIGIN/../lib')), ['$ORIGIN/../lib']);
  assert.deepEqual(
    parseElfDynamicRpaths(runpathOutput('$ORIGIN/../lib:$ORIGIN/../../../../lib')),
    ['$ORIGIN/../lib', '$ORIGIN/../../../../lib'],
  );
  assert.deepEqual(parseElfDynamicRpaths(rpathOutput('$ORIGIN/../lib')), ['$ORIGIN/../lib']);
  assert.deepEqual(parseElfDynamicRpaths(noRpathOutput), []);
});

test('assertLinuxLldbRpath accepts valid unescaped $ORIGIN/../lib RUNPATH and RPATH', () => {
  assert.deepEqual(
    assertLinuxLldbRpath('/sdk/lldb', runpathOutput('$ORIGIN/../lib')),
    ['$ORIGIN/../lib'],
  );
  assert.deepEqual(
    assertLinuxLldbRpath('/sdk/liblldb.so.23.1', runpathOutput('$ORIGIN/../lib:$ORIGIN/../../../../lib')),
    ['$ORIGIN/../lib', '$ORIGIN/../../../../lib'],
  );
  assert.deepEqual(
    assertLinuxLldbRpath('/sdk/lldb', rpathOutput('$ORIGIN/../lib')),
    ['$ORIGIN/../lib'],
  );
});

for (const [label, output, pattern] of [
  [
    'escaped single RUNPATH',
    runpathOutput('\\$ORIGIN/../lib'),
    /backslash-escaped entry \[\\\$ORIGIN\/\.\.\/lib\]/,
  ],
  [
    'escaped multi-entry RUNPATH (first)',
    runpathOutput('\\$ORIGIN/../lib:$ORIGIN/../../../../lib'),
    /backslash-escaped entry \[\\\$ORIGIN\/\.\.\/lib\]/,
  ],
  [
    'escaped multi-entry RUNPATH (second)',
    runpathOutput('$ORIGIN/../lib:\\$ORIGIN/../../../../lib'),
    /backslash-escaped entry \[\\\$ORIGIN\/\.\.\/\.\.\/\.\.\/\.\.\/lib\]/,
  ],
  [
    'missing RPATH/RUNPATH',
    noRpathOutput,
    /missing exact \$ORIGIN\/\.\.\/lib entry \(found: none\)/,
  ],
  [
    'wrong RPATH directory',
    runpathOutput('$ORIGIN/../lib64:/usr/local/lib'),
    /missing exact \$ORIGIN\/\.\.\/lib entry \(found: \[\$ORIGIN\/\.\.\/lib64:\/usr\/local\/lib\]\)/,
  ],
]) {
  test(`assertLinuxLldbRpath rejects ${label}`, () => {
    assert.throws(
      () => assertLinuxLldbRpath('/sdk/third_party/llvm/bin/lldb', output),
      pattern,
    );
  });
}

test('verifyLinuxLldbRpath inspects lldb and deduplicated liblldb.so* realpaths on Linux', (t) => {
  const sdk = fixture(t);
  const binDir = path.join(sdk, 'third_party/llvm/bin');
  const libDir = path.join(sdk, 'third_party/llvm/lib');
  fs.mkdirSync(binDir, { recursive: true });
  fs.mkdirSync(libDir, { recursive: true });
  const lldbBin = path.join(binDir, 'lldb');
  const realLiblldb = path.join(libDir, 'liblldb.so.23.1.0');
  fs.writeFileSync(lldbBin, 'lldb');
  fs.writeFileSync(realLiblldb, 'liblldb');
  fs.writeFileSync(path.join(libDir, 'liblldbIntelFeatures.so'), 'ignored');
  if (process.platform !== 'win32') {
    fs.symlinkSync('liblldb.so.23.1.0', path.join(libDir, 'liblldb.so.23.1'));
    fs.symlinkSync('liblldb.so.23.1', path.join(libDir, 'liblldb.so'));
  }

  const seen = [];
  const checked = verifyLinuxLldbRpath(sdk, linuxX64, {
    readelfCapture: (cmd, args, opts) => {
      assert.equal(cmd, 'readelf');
      assert.deepEqual(args.slice(0, 2), ['-W', '-d']);
      assert.equal(opts.env.LC_ALL, 'C');
      seen.push(args[2]);
      return args[2] === lldbBin
        ? runpathOutput('$ORIGIN/../lib')
        : runpathOutput('$ORIGIN/../lib:$ORIGIN/../../../../lib');
    },
  });
  assert.deepEqual(checked, [lldbBin, fs.realpathSync(realLiblldb)]);
  assert.deepEqual(seen, [lldbBin, fs.realpathSync(realLiblldb)]);

  // Fails closed if liblldb carries the CMP0095 escaped RUNPATH while lldb is clean.
  assert.throws(
    () =>
      verifyLinuxLldbRpath(sdk, linuxX64, {
        readelfCapture: (_cmd, args) =>
          args[2] === lldbBin
            ? runpathOutput('$ORIGIN/../lib')
            : runpathOutput('\\$ORIGIN/../lib:$ORIGIN/../../../../lib'),
      }),
    /liblldb\.so\.23\.1\.0.*backslash-escaped entry/,
  );

  // Fails closed if liblldb.so* is missing.
  for (const name of fs.readdirSync(libDir)) {
    if (name.startsWith('liblldb.so')) fs.rmSync(path.join(libDir, name));
  }
  assert.throws(
    () => verifyLinuxLldbRpath(sdk, linuxX64, { readelfCapture: () => runpathOutput('$ORIGIN/../lib') }),
    /missing liblldb\.so\*/,
  );

  // Non-Linux platforms skip without invoking readelf.
  assert.deepEqual(
    verifyLinuxLldbRpath(sdk, darwinArm64, {
      readelfCapture: () => assert.fail('must not invoke readelf on non-Linux'),
    }),
    [],
  );
});

const hasLinuxToolchain =
  process.platform === 'linux' &&
  spawnSync('cc', ['--version']).status === 0 &&
  spawnSync('readelf', ['--version']).status === 0;

test(
  'verifyLinuxLldbRpath agrees with real GNU readelf on real ELF binaries (red-green)',
  { skip: !hasLinuxToolchain },
  (t) => {
    const work = fixture(t);
    const sdk = path.join(work, 'sdk');
    const binDir = path.join(sdk, 'third_party/llvm/bin');
    const libDir = path.join(sdk, 'third_party/llvm/lib');
    fs.mkdirSync(binDir, { recursive: true });
    fs.mkdirSync(libDir, { recursive: true });
    const srcBin = path.join(work, 'main.c');
    const srcLib = path.join(work, 'lib.c');
    fs.writeFileSync(srcBin, 'int main(void) { return 0; }\n');
    fs.writeFileSync(srcLib, 'int lldb_stub(void) { return 1; }\n');

    const compile = (rpath) => {
      const lib = path.join(libDir, 'liblldb.so.23.1');
      const bin = path.join(binDir, 'lldb');
      for (const args of [
        ['-shared', '-fPIC', srcLib, `-Wl,-rpath,${rpath}`, '-o', lib],
        [srcBin, `-Wl,-rpath,${rpath}`, '-o', bin],
      ]) {
        const res = spawnSync('cc', args, { encoding: 'utf8' });
        assert.equal(res.status, 0, res.stderr);
      }
    };

    // RED: literal \$ORIGIN/../lib fails closed.
    compile('\\$ORIGIN/../lib');
    assert.throws(
      () => verifyLinuxLldbRpath(sdk, linuxX64),
      /backslash-escaped entry \[\\\$ORIGIN\/\.\.\/lib\]/,
    );

    // GREEN: unescaped $ORIGIN/../lib passes.
    compile('$ORIGIN/../lib');
    const checked = verifyLinuxLldbRpath(sdk, linuxX64);
    assert.equal(checked.length, 2);
  },
);
