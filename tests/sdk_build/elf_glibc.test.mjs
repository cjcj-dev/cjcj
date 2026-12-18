import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { runCapture } from '../../build/common.mjs';
import { spawnSync } from 'node:child_process';
import {
  compareDottedVersion,
  isExecutableOrSharedElf,
  isStaticArchive,
  parseVersionNeeds,
  readArchiveMembers,
  staticGlibcViolation,
  verifyLinuxElfGlibcCeiling,
} from '../../build/lib/elf-glibc.mjs';
import { arArchive, elfHeader, relocatableElf, versionNeeds as needs } from './fixtures/elf.mjs';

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
    scannedArchives: 0,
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

// --- static archives -------------------------------------------------------------------

const BITCODE = Buffer.from([0x42, 0x43, 0xc0, 0xde, 0x35, 0x14, 0, 0]);
const BITCODE_WRAPPER = Buffer.from([0xde, 0xc0, 0x17, 0x0b, 0, 0, 0, 0]);
const COFF_IMPORT = Buffer.from([0, 0, 0xff, 0xff, 0, 0, 0x64, 0x86]);

function archiveFixture(t) {
  const base = fixture(t);
  // The ELF gate still needs one shared ELF with GLIBC needs; archives never satisfy that.
  base.elf('lib/libhost.so');
  const readelf = () => needs('GLIBC_2.17');
  function archive(rel, members) {
    const file = path.join(base.root, rel);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, arArchive(members));
    return file;
  }
  return { ...base, readelf, archive };
}

test('readArchiveMembers reads SHN_UNDEF names from ELF32/ELF64 members in either byte order', (t) => {
  const { root } = fixture(t);
  const file = path.join(root, 'libmix.a');
  fs.writeFileSync(file, arArchive([
    { name: 'a.o', data: relocatableElf(['strtol', 'memcpy@GLIBC_2.14'], { defined: ['cj_main'] }) },
    { name: 'b.o', data: relocatableElf(['fopen'], { elfClass: 1, endian: 2, defined: ['x'] }) },
    { name: 'a-very-long-member-name.o', data: relocatableElf(['qsort'], { elfClass: 1 }) },
    { name: 'big64.o', data: relocatableElf(['abort'], { endian: 2 }) },
    { name: 'lto.o', data: BITCODE },
    { name: 'lto-wrapped.o', data: BITCODE_WRAPPER },
    { name: 'stdFFI.dll', data: COFF_IMPORT },
  ]));
  assert.equal(isStaticArchive(file), true);
  assert.deepEqual(readArchiveMembers(file), [
    { name: 'a.o', kind: 'elf', undefinedSymbols: ['strtol', 'memcpy@GLIBC_2.14'] },
    { name: 'b.o', kind: 'elf', undefinedSymbols: ['fopen'] },
    { name: 'a-very-long-member-name.o', kind: 'elf', undefinedSymbols: ['qsort'] },
    { name: 'big64.o', kind: 'elf', undefinedSymbols: ['abort'] },
    { name: 'lto.o', kind: 'bitcode', undefinedSymbols: [] },
    { name: 'lto-wrapped.o', kind: 'bitcode', undefinedSymbols: [] },
    { name: 'stdFFI.dll', kind: 'other', undefinedSymbols: [] },
  ]);
  const notArchive = path.join(root, 'empty.a');
  fs.writeFileSync(notArchive, '');
  assert.equal(isStaticArchive(notArchive), false);
});

test('staticGlibcViolation rejects __isoc23_* redirects and references versioned above the ceiling', () => {
  for (const ok of ['strtol', 'sscanf', 'memcpy@GLIBC_2.14', 'foo@GLIBC_2.35', 'pthread_create@@GLIBC_2.34',
    'isoc23_strtol', '_ZN3foo8__isoc23_E', 'operator new@GLIBCXX_3.4'])
    assert.equal(staticGlibcViolation(ok), null, ok);
  assert.equal(staticGlibcViolation('__isoc23_strtol'), 'a glibc 2.38+ C23 redirect');
  assert.equal(staticGlibcViolation('__isoc23_sscanf@GLIBC_2.38'), 'a glibc 2.38+ C23 redirect');
  assert.equal(staticGlibcViolation('foo@GLIBC_2.38'), 'above GLIBC_2.35');
  assert.equal(staticGlibcViolation('foo@@GLIBC_2.36'), 'above GLIBC_2.35');
  assert.equal(staticGlibcViolation('foo@GLIBC_PRIVATE'), 'forbidden GLIBC_PRIVATE');
  assert.equal(staticGlibcViolation('foo@GLIBC_2.35', '2.34'), 'above GLIBC_2.34');
});

test('a clean static archive passes the gate without counting toward the ELF anchors', (t) => {
  const { root, readelf, archive } = archiveFixture(t);
  archive(`lib/${hostTuple}/libcangjie-std-core.a`, [
    { name: 'core.o', data: relocatableElf(['strtol', 'memcpy@GLIBC_2.14', 'foo@GLIBC_2.35'], { defined: ['cj'] }) },
    { name: 'core.bc.o', data: BITCODE },
  ]);
  archive('lib/libstdFFI.dll.a', [{ name: 'stdFFI.dll', data: COFF_IMPORT }]);
  assert.deepEqual(verifyLinuxElfGlibcCeiling(root, { hostTuple, readelf }), {
    scannedElfs: 1,
    totalGlibcEntries: 1,
    scannedArchives: 2,
  });
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { readelf, requireAnchors: [`lib/${hostTuple}/libcangjie-std-core.a`] }),
    /required anchor lib\/linux_x86_64_cjnative\/libcangjie-std-core\.a was not scanned/,
  );
  // An archive-only tree still has no executable or shared ELFs.
  fs.rmSync(path.join(root, 'lib/libhost.so'));
  assert.throws(() => verifyLinuxElfGlibcCeiling(root, { readelf }), /contains no executable or shared ELFs/);
});

for (const [symbol, reason] of [
  ['__isoc23_strtol', 'a glibc 2.38+ C23 redirect'],
  ['__isoc23_fscanf', 'a glibc 2.38+ C23 redirect'],
  ['foo@GLIBC_2.38', 'above GLIBC_2.35'],
  ['foo@@GLIBC_2.36', 'above GLIBC_2.35'],
  ['bar@GLIBC_PRIVATE', 'forbidden GLIBC_PRIVATE'],
]) {
  test(`the static-archive gate fails closed on ${symbol} and names the archive member`, (t) => {
    const { root, readelf, archive } = archiveFixture(t);
    const file = archive(`runtime/lib/${hostTuple}/libcangjie-runtime.a`, [
      { name: 'clean.o', data: relocatableElf(['strtol']) },
      { name: 'cangjie-runtime-newer.o', data: relocatableElf(['memcpy', symbol], { defined: ['rt'] }) },
    ]);
    assert.throws(
      () => verifyLinuxElfGlibcCeiling(root, { hostTuple, readelf }),
      (error) => error.message.includes(`${file}(cangjie-runtime-newer.o) references ${symbol}, ${reason}`) &&
        !error.message.includes('clean.o'),
    );
  });
}

test('the static-archive gate skips foreign target dirs and fails closed on unreadable archives', (t) => {
  const { root, readelf, archive } = archiveFixture(t);
  const bad = [{ name: 'x.o', data: relocatableElf(['__isoc23_strtol']) }];
  archive('lib/linux_aarch64_cjnative/libcangjie-std-core.a', bad);
  archive('modules/linux_android_aarch64_cjnative/libforeign.a', bad);
  archive('runtime/lib/aarch64-linux-ohos/libcangjie-runtime.a', bad);
  archive('third_party/wasi-sysroot/lib/libc.a', bad);
  const read = [];
  const readArchive = (file) => (read.push(file), readArchiveMembers(file));
  assert.equal(verifyLinuxElfGlibcCeiling(root, { hostTuple, readelf, readArchive }).scannedArchives, 0);
  assert.deepEqual(read, []);
  assert.throws(() => verifyLinuxElfGlibcCeiling(root, { readelf }), /references __isoc23_strtol/);

  const thin = path.join(root, `lib/${hostTuple}/libthin.a`);
  fs.mkdirSync(path.dirname(thin), { recursive: true });
  fs.writeFileSync(thin, '!<thin>\n');
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { hostTuple, readelf }),
    (error) => error.message.includes(`${thin} could not be scanned as a static archive: thin archive`),
  );
  fs.rmSync(thin);
  const truncated = archive(`lib/${hostTuple}/libtruncated.a`, [{ name: 't.o', data: relocatableElf(['abort']) }]);
  fs.truncateSync(truncated, fs.statSync(truncated).size - 40);
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { hostTuple, readelf }),
    (error) => error.message.includes(`${truncated} could not be scanned as a static archive: bad ar member size`),
  );
});

const hasCc = process.platform === 'linux' && spawnSync('cc', ['--version']).status === 0 &&
  spawnSync('ar', ['--version']).status === 0 && spawnSync('nm', ['--version']).status === 0;
test('the static-archive gate agrees with nm -u on real cc/ar archives', { skip: !hasCc }, (t) => {
  const { root, readelf } = archiveFixture(t);
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'elf-glibc-cc-'));
  t.after(() => fs.rmSync(work, { recursive: true, force: true }));
  const sh = (cmd, args) => {
    const result = spawnSync(cmd, args, { cwd: work, encoding: 'utf8', env: { ...process.env, LC_ALL: 'C' } });
    assert.equal(result.status, 0, `${cmd} ${args.join(' ')}: ${result.stderr}`);
    return result.stdout;
  };
  fs.writeFileSync(path.join(work, 'ok.c'), 'long strtol(const char*, char**, int);\nint ok(void) { return (int)strtol("1", 0, 10); }\n');
  fs.writeFileSync(path.join(work, 'newer.c'), [
    '__asm__(".symver foo_new, foo@GLIBC_2.38");',
    'int foo_new(void); long __isoc23_strtol(const char*, char**, int);',
    'int newer(void) { return foo_new() + (int)__isoc23_strtol("1", 0, 10); }', '',
  ].join('\n'));
  sh('cc', ['-c', '-fPIC', 'ok.c', 'newer.c']);
  const dir = path.join(root, 'lib', hostTuple);
  fs.mkdirSync(dir, { recursive: true });
  const clean = path.join(dir, 'libclean.a');
  const newer = path.join(dir, 'libnewer.a');
  sh('ar', ['rcs', clean, 'ok.o']);
  const nmUndefined = (file) => sh('nm', ['-u', file]).split('\n')
    .map((line) => /^\s+[Uw]\s+(\S+)$/.exec(line)?.[1]).filter(Boolean).sort();
  const ours = (file) => readArchiveMembers(file).flatMap(({ undefinedSymbols }) => undefinedSymbols).sort();
  assert.deepEqual(ours(clean), nmUndefined(clean));
  assert.equal(verifyLinuxElfGlibcCeiling(root, { hostTuple, readelf }).scannedArchives, 1);
  sh('ar', ['rcs', newer, 'ok.o', 'newer.o']);
  assert.deepEqual(ours(newer), nmUndefined(newer));
  assert.throws(
    () => verifyLinuxElfGlibcCeiling(root, { hostTuple, readelf }),
    (error) => error.message.includes(`${newer}(newer.o) references foo@GLIBC_2.38, above GLIBC_2.35`) &&
      error.message.includes(`${newer}(newer.o) references __isoc23_strtol, a glibc 2.38+ C23 redirect`) &&
      !error.message.includes(clean),
  );
});

