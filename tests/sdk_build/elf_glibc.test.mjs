import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { runCapture } from '../../build/common.mjs';
import {
  compareDottedVersion,
  isExecutableOrSharedElf,
  parseVersionNeeds,
  verifyLinuxElfGlibcCeiling,
} from '../../build/lib/elf-glibc.mjs';
import { elfHeader, versionNeeds as needs } from './fixtures/elf.mjs';

const hostTuple = 'linux_x86_64_cjnative';

function fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'elf-glibc-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  function elf(rel, type = 3, endian = 1) {
    const file = path.join(root, rel);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, elfHeader(type, endian));
    return file;
  }
  return { root, elf };
}

test('compareDottedVersion uses numeric components and treats trailing zeroes equally', () => {
  const versions = ['2.9', '2.17', '2.34', '2.35', '2.38'];
  for (let i = 1; i < versions.length; i++) {
    assert.equal(compareDottedVersion(versions[i - 1], versions[i]), -1);
    assert.equal(compareDottedVersion(versions[i], versions[i - 1]), 1);
  }
  assert.equal(compareDottedVersion('2.35.0', '2.35'), 0);
  assert.equal(compareDottedVersion('3.4.9', '3.4.30'), -1);
});

test('only .gnu.version_r requirements count and each version keeps its provider', (t) => {
  const { root, elf } = fixture(t);
  elf('lib/libexample.so');
  const output = [
    "Version symbols section '.gnu.version' contains 4 entries:",
    '  000:   2 (GLIBC_2.38)   2 (GLIBC_2.38)',
    "Version definition section '.gnu.version_d' contains 2 entries:",
    '  0x0000: Rev: 1  Flags: none  Index: 2  Cnt: 1  Name: GLIBC_2.38',
    '  0x001c: Rev: 1  Flags: none  Index: 3  Cnt: 1  Name: GLIBC_PRIVATE',
    needs('GLIBC_2.35', 'GLIBCXX_3.4.30'),
    '  0x0050:   Name: GLIBCXX_3.4.29  Flags: none  Version: 8',
    '  0030: Version: 1  File: libgcc_s.so.1  Cnt: 1',
    '  0x0060:   Name: GCC_3.0  Flags: none  Version: 9',
    '',
    "Symbol table '.dynsym' contains 1 entry:",
    '   1: 00000000  0 FUNC GLOBAL DEFAULT UND __something@GLIBC_PRIVATE (2)',
  ];
  const text = output.join('\n');
  assert.deepEqual(parseVersionNeeds(text), [
    { library: 'libc.so.6', version: 'GLIBC_2.35' },
    { library: 'libstdc++.so.6', version: 'GLIBCXX_3.4.30' },
    { library: 'libstdc++.so.6', version: 'GLIBCXX_3.4.29' },
  ]);
  assert.deepEqual(verifyLinuxElfGlibcCeiling(root, { readelf: () => text }), {
    scannedElfs: 1,
    totalGlibcEntries: 1,
  });
});

test('ELF type detection honors endianness and rejects relocatables and short headers', (t) => {
  const { root, elf } = fixture(t);
  assert.equal(isExecutableOrSharedElf(elf('exec', 2)), true);
  assert.equal(isExecutableOrSharedElf(elf('shared', 3, 2)), true);
  assert.equal(isExecutableOrSharedElf(elf('reloc.o', 1)), false);
  assert.equal(isExecutableOrSharedElf(elf('core', 4, 2)), false);
  assert.equal(isExecutableOrSharedElf(elf('invalid-data', 3, 0)), false);
  const short = path.join(root, 'truncated');
  fs.writeFileSync(short, Buffer.from([0x7f, 0x45, 0x4c, 0x46]));
  assert.equal(isExecutableOrSharedElf(short), false);
});

for (const [version, detail] of [
  ['GLIBC_2.38', 'from libc.so.6, above GLIBC_2.35'],
  ['GLIBC_PRIVATE', 'from libc.so.6'],
  ['GLIBC_ABI_DT_RELR', 'from libc.so.6'],
  ['GLIBCXX_3.4.32', 'from libstdc++.so.6, above GLIBCXX_3.4.30'],
  ['CXXABI_1.3.14', 'from libstdc++.so.6, above CXXABI_1.3.13'],
]) {
  test(`the ELF gate rejects ${version} and names the exact file and library`, (t) => {
    const { root, elf } = fixture(t);
    const binary = elf('bin/newer tool');
    const forbidden = version === 'GLIBC_PRIVATE' || version.startsWith('GLIBC_ABI_');
    assert.throws(
      () => verifyLinuxElfGlibcCeiling(root, { readelf: () => needs('GLIBC_2.17', version) }),
      (error) => error.message.includes(`${binary} requires ${forbidden ? 'forbidden ' : ''}${version} ${detail}`),
    );
  });
}

test('the ELF gate requires eligible ELFs, numeric GLIBC entries and each anchor', (t) => {
  const { root, elf } = fixture(t);
  elf('reloc.o', 1);
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { readelf: () => assert.fail('readelf on relocatable') }),
    /no executable or shared ELFs/,
  );
  elf('lib/aux.so');
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { readelf: () => needs('GLIBCXX_3.4.30') }),
    /has no GLIBC version requirements/,
  );
  const requireAnchors = ['bin/cjc'];
  const readelf = () => needs('GLIBC_2.17');
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { requireAnchors, readelf }),
    /required anchor bin\/cjc was not scanned/,
  );
  const anchor = elf('bin/cjc');
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, {
      requireAnchors,
      readelf: (file) => file === anchor ? '' : readelf(),
    }),
    /required anchor bin\/cjc has no GLIBC version requirements/,
  );
  assert.equal(verifyLinuxElfGlibcCeiling(root, { requireAnchors, readelf }).scannedElfs, 2);
});

test('target filtering skips foreign overlays and symlinks while scanning native directories', (t) => {
  const { root, elf } = fixture(t);
  const host = elf(`lib/${hostTuple}/libhost.so`);
  const common = elf('lib/common/libhost.so');
  const skipped = [
    elf('lib/aarch64-linux-ohos/libforeign.so'),
    elf('modules/linux_android_aarch64_cjnative/libforeign.so'),
    elf('runtime/lib/linux_aarch64_cjnative/libforeign.so'),
    elf('third_party/wasi-sysroot/lib/libforeign.so'),
    elf('tools/ignored/libforeign.so'),
  ];
  if (process.platform !== 'win32') {
    fs.symlinkSync(skipped[0], path.join(root, 'alias.so'));
    fs.symlinkSync(path.dirname(skipped[0]), path.join(root, 'alias-dir'));
  }
  const paths = [];
  const readelf = (file) => {
    paths.push(file);
    return needs(file === host || file === common ? 'GLIBC_2.35' : 'GLIBC_2.38');
  };
  const options = { hostTuple, skipDirNames: ['ignored'], readelf };
  assert.equal(verifyLinuxElfGlibcCeiling(root, options).scannedElfs, 2);
  assert.deepEqual(new Set(paths), new Set([host, common]));
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { ...options, maxGlibc: '2.34' }),
    (error) => error.message.includes(`${host} requires GLIBC_2.35`),
  );
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { ...options, hostTuple: undefined }),
    (error) => error.message.includes(`${skipped[0]} requires GLIBC_2.38`),
  );
});

test('the default ELF gate reads real GNU readelf version needs', { skip: process.platform !== 'linux' }, (t) => {
  const { root } = fixture(t);
  const image = path.join(root, 'env');
  fs.copyFileSync('/usr/bin/env', image);
  const out = runCapture('readelf', ['-W', '-V', image], { env: { ...process.env, LC_ALL: 'C' } });
  assert.ok(parseVersionNeeds(out).some(({ library, version }) =>
    library === 'libc.so.6' && /^GLIBC_\d/.test(version)));
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { maxGlibc: '2.0', requireAnchors: ['env'] }),
    (error) => error.message.includes(`${image} requires GLIBC_`),
  );
});
