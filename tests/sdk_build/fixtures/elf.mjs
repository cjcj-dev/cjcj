import fs from 'node:fs';
import path from 'node:path';

export function elfHeader(type = 3, endian = 1) {
  const header = Buffer.alloc(18);
  header.writeUInt32BE(0x7f454c46);
  header[4] = 2;
  header[5] = endian;
  if (endian === 1) header.writeUInt16LE(type, 16);
  else header.writeUInt16BE(type, 16);
  return header;
}

export function versionNeeds(...versions) {
  return [
    `Version needs section '.gnu.version_r' contains ${versions.length} entries:`,
    ...versions.flatMap((version, i) => [
      `  ${i}0: Version: 1  File: ${/^(?:GLIBCXX|CXXABI)_/.test(version) ? 'libstdc++.so.6' : 'libc.so.6'}  Cnt: 1`,
      `  0x${i}1:   Name: ${version}  Flags: none  Version: ${i + 2}`,
    ]),
  ].join('\n');
}

export function fixtureNativeTools(dir) {
  const preload = path.join(dir, 'native-tools.mjs');
  fs.writeFileSync(preload, `
import cp from 'node:child_process';
const spawn = cp.spawnSync;
cp.spawnSync = (cmd, args, opts) => {
  if (cmd === 'readelf' && args[0] === '-W' && args[1] === '-V' && opts.env.LC_ALL === 'C') {
    const stdout = args[2].endsWith('too-new.so')
      ? ${JSON.stringify(versionNeeds('GLIBC_2.38'))}
      : ${JSON.stringify(versionNeeds('GLIBC_2.35'))};
    return { status: 0, stdout };
  }
  if (cmd === 'strip' || cmd.endsWith('/llvm-strip')) return { status: 0 };
  return spawn(cmd, args, opts);
};
`);
  return ['--import', preload];
}

/** A relocatable ELF (ET_REL) whose .symtab holds `undefined` (SHN_UNDEF) and `defined` names. */
export function relocatableElf(undefinedSymbols = [], { defined = [], elfClass = 2, endian = 1 } = {}) {
  const is64 = elfClass === 2;
  const le = endian === 1;
  const put = (buffer, bytes, value, offset) => {
    if (bytes === 1) buffer[offset] = value;
    else if (bytes === 2) le ? buffer.writeUInt16LE(value, offset) : buffer.writeUInt16BE(value, offset);
    else if (bytes === 4) le ? buffer.writeUInt32LE(value, offset) : buffer.writeUInt32BE(value, offset);
    else le ? buffer.writeBigUInt64LE(BigInt(value), offset) : buffer.writeBigUInt64BE(BigInt(value), offset);
  };
  const names = [...undefinedSymbols, ...defined];
  const strtab = Buffer.from('\0' + names.map((name) => name + '\0').join(''), 'latin1');
  const symSize = is64 ? 24 : 16;
  const symtab = Buffer.alloc(symSize * (names.length + 1));
  let nameOffset = 1;
  names.forEach((name, i) => {
    const entry = symSize * (i + 1);
    const shndx = i < undefinedSymbols.length ? 0 : 1;
    put(symtab, 4, nameOffset, entry);
    put(symtab, 1, 0x10, entry + (is64 ? 4 : 12)); // STB_GLOBAL, STT_NOTYPE
    put(symtab, 2, shndx, entry + (is64 ? 6 : 14));
    nameOffset += Buffer.byteLength(name, 'latin1') + 1;
  });
  const ehsize = is64 ? 64 : 52;
  const shentsize = is64 ? 64 : 40;
  const strtabOffset = ehsize;
  const symtabOffset = strtabOffset + strtab.length + ((8 - (strtab.length % 8)) % 8);
  const shoff = symtabOffset + symtab.length;
  const header = Buffer.alloc(ehsize);
  header.writeUInt32BE(0x7f454c46);
  header[4] = elfClass;
  header[5] = endian;
  header[6] = 1;
  put(header, 2, 1, 16); // ET_REL
  put(header, 2, is64 ? 62 : 3, 18);
  put(header, 4, 1, 20);
  put(header, is64 ? 8 : 4, shoff, is64 ? 40 : 32);
  put(header, 2, ehsize, is64 ? 52 : 40);
  put(header, 2, shentsize, is64 ? 58 : 46);
  put(header, 2, 3, is64 ? 60 : 48);
  const sections = Buffer.alloc(shentsize * 3);
  const section = (index, type, offset, size, link, entsize) => {
    const base = index * shentsize;
    put(sections, 4, type, base + 4);
    put(sections, is64 ? 8 : 4, offset, base + (is64 ? 24 : 16));
    put(sections, is64 ? 8 : 4, size, base + (is64 ? 32 : 20));
    put(sections, 4, link, base + (is64 ? 40 : 24));
    put(sections, is64 ? 8 : 4, entsize, base + (is64 ? 56 : 36));
  };
  section(1, 2, symtabOffset, symtab.length, 2, symSize); // .symtab -> .strtab
  section(2, 3, strtabOffset, strtab.length, 0, 0); // .strtab
  const image = Buffer.alloc(shoff + sections.length);
  header.copy(image, 0);
  strtab.copy(image, strtabOffset);
  symtab.copy(image, symtabOffset);
  sections.copy(image, shoff);
  return image;
}

/** A GNU `ar` archive; names longer than 15 bytes go through the `//` long-name table. */
export function arArchive(members) {
  const field = (value, width) => String(value).padEnd(width, ' ');
  const header = (name, size) =>
    Buffer.from(field(name, 16) + field(0, 12) + field(0, 6) + field(0, 6) + field(644, 8) + field(size, 10) + '`\n', 'latin1');
  const pad = (data) => (data.length % 2 ? [data, Buffer.from('\n')] : [data]);
  let longNames = '';
  const entries = members.map(({ name, data }) => {
    if (name.length <= 15) return { name: name + '/', data };
    const ref = '/' + longNames.length;
    longNames += name + '/\n';
    return { name: ref, data };
  });
  const parts = [Buffer.from('!<arch>\n', 'latin1')];
  if (longNames) {
    const table = Buffer.from(longNames, 'latin1');
    parts.push(header('//', table.length), ...pad(table));
  }
  for (const { name, data } of entries) parts.push(header(name, data.length), ...pad(data));
  return Buffer.concat(parts);
}
