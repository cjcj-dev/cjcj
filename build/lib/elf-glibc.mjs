import fs from 'node:fs';
import path from 'node:path';
import { runCapture } from '../common.mjs';

export const LINUX_MAX_GLIBC = '2.35';
export const LINUX_MAX_GLIBCXX = '3.4.30';
export const LINUX_MAX_CXXABI = '1.3.13';

export function compareDottedVersion(a, b) {
  const left = a.split('.').map(BigInt);
  const right = b.split('.').map(BigInt);
  for (let i = 0; i < Math.max(left.length, right.length); i++) {
    const lhs = left[i] ?? 0n;
    const rhs = right[i] ?? 0n;
    if (lhs < rhs) return -1;
    if (lhs > rhs) return 1;
  }
  return 0;
}

export function parseVersionNeeds(readelfOutput) {
  const entries = [];
  let inNeeds = false;
  let library;
  for (const line of readelfOutput.split(/\r?\n/)) {
    if (line.startsWith("Version needs section '.gnu.version_r' ")) {
      inNeeds = true;
      library = undefined;
      continue;
    }
    if (!inNeeds) continue;
    if (!/^\s+\S/.test(line)) {
      inNeeds = false;
      continue;
    }
    const file = /^\s*[\da-fx]+:\s+Version:\s+\d+\s+File:\s+(\S+)/.exec(line);
    if (file) library = file[1];
    const need =
      /^\s*[\da-fx]+:\s+Name:\s+(GLIBC_PRIVATE|GLIBC_ABI_[A-Za-z0-9_]+|(?:GLIBC(?:XX)?|CXXABI)_\d+(?:\.\d+)*)(?=\s|$)/.exec(
        line,
      );
    if (library && need) entries.push({ library, version: need[1] });
  }
  return entries;
}

export function isExecutableOrSharedElf(file) {
  const header = Buffer.alloc(18);
  const fd = fs.openSync(file, 'r');
  try {
    if (fs.readSync(fd, header, 0, header.length, 0) !== header.length ||
        header.readUInt32BE(0) !== 0x7f454c46)
      return false;
    if (header[5] !== 1 && header[5] !== 2) return false;
    const type = header[5] === 1 ? header.readUInt16LE(16) : header.readUInt16BE(16);
    return type === 2 || type === 3; // ET_EXEC or ET_DYN
  } finally {
    fs.closeSync(fd);
  }
}

export function readVersionNeeds(file) {
  return runCapture('readelf', ['-W', '-V', file], { env: { ...process.env, LC_ALL: 'C' } });
}

const AR_MAGIC = '!<arch>\n';
const THIN_AR_MAGIC = '!<thin>\n';

/** True for GNU/BSD `ar` archives (including thin ones, which the scan rejects). */
export function isStaticArchive(file) {
  const magic = Buffer.alloc(8);
  const fd = fs.openSync(file, 'r');
  try {
    if (fs.readSync(fd, magic, 0, magic.length, 0) !== magic.length) return false;
  } finally {
    fs.closeSync(fd);
  }
  const text = magic.toString('latin1');
  return text === AR_MAGIC || text === THIN_AR_MAGIC;
}

function readAt(fd, position, length, what) {
  const buffer = Buffer.alloc(length);
  if (length && fs.readSync(fd, buffer, 0, length, position) !== length)
    throw Error(`truncated ${what} at offset ${position}`);
  return buffer;
}

function memberKind(head) {
  if (head.length >= 4 && head.readUInt32BE(0) === 0x7f454c46) return 'elf';
  // Raw LLVM bitcode ('BC' 0xC0DE) or the bitcode wrapper header (0x0B17C0DE).
  if (head.length >= 4 && (head.readUInt32BE(0) === 0x4243c0de || head.readUInt32LE(0) === 0x0b17c0de))
    return 'bitcode';
  return 'other';
}

/** Undefined symbol names from a relocatable ELF member, read straight from .symtab. */
function elfUndefinedSymbols(fd, base, size) {
  const ident = readAt(fd, base, Math.min(size, 64), 'ELF header');
  const is64 = ident[4] === 2;
  if ((ident[4] !== 1 && !is64) || (ident[5] !== 1 && ident[5] !== 2) || ident.length < (is64 ? 64 : 52))
    throw Error('malformed ELF header');
  const le = ident[5] === 1;
  const u16 = (b, o) => (le ? b.readUInt16LE(o) : b.readUInt16BE(o));
  const u32 = (b, o) => (le ? b.readUInt32LE(o) : b.readUInt32BE(o));
  const word = (b, o) => (is64 ? Number(le ? b.readBigUInt64LE(o) : b.readBigUInt64BE(o)) : u32(b, o));
  const shoff = word(ident, is64 ? 0x28 : 0x20);
  const shentsize = u16(ident, is64 ? 0x3a : 0x2e);
  let shnum = u16(ident, is64 ? 0x3c : 0x30);
  if (!shoff) return [];
  const inMember = (offset, length) => {
    if (!Number.isSafeInteger(offset) || offset < 0 || offset + length > size)
      throw Error('ELF section data lies outside the archive member');
    return base + offset;
  };
  const section = (index) => {
    const header = readAt(fd, inMember(shoff + index * shentsize, shentsize), shentsize, 'ELF section header');
    return {
      type: u32(header, 4),
      offset: word(header, is64 ? 24 : 16),
      size: word(header, is64 ? 32 : 20),
      link: u32(header, is64 ? 40 : 24),
      entsize: word(header, is64 ? 56 : 36),
    };
  };
  if (shentsize < (is64 ? 64 : 40)) throw Error('malformed ELF section header size');
  if (!shnum) shnum = section(0).size; // e_shnum overflow lives in section 0's sh_size
  const symbols = [];
  for (let index = 0; index < shnum; index++) {
    const symtab = section(index);
    if (symtab.type !== 2) continue; // SHT_SYMTAB
    const entsize = symtab.entsize || (is64 ? 24 : 16);
    const table = readAt(fd, inMember(symtab.offset, symtab.size), symtab.size, 'ELF symbol table');
    const strtab = section(symtab.link);
    const strings = readAt(fd, inMember(strtab.offset, strtab.size), strtab.size, 'ELF string table');
    for (let entry = entsize; entry + entsize <= table.length; entry += entsize) {
      const shndx = u16(table, is64 ? entry + 6 : entry + 14);
      if (shndx !== 0) continue; // SHN_UNDEF only
      const nameOffset = u32(table, entry);
      if (!nameOffset) continue;
      if (nameOffset >= strings.length) throw Error('ELF symbol name lies outside its string table');
      const end = strings.indexOf(0, nameOffset);
      symbols.push(strings.toString('latin1', nameOffset, end < 0 ? strings.length : end));
    }
  }
  return symbols;
}

/**
 * Lists the members of an `ar` archive with their kind ('elf', 'bitcode', 'other') and, for
 * ELF members, their undefined symbols. Pure Node, so LLVM bitcode or foreign-format members
 * (e.g. COFF import libraries) never depend on nm/readelf plugins; malformed input throws.
 */
export function readArchiveMembers(file) {
  const fd = fs.openSync(file, 'r');
  try {
    const size = fs.fstatSync(fd).size;
    const magic = readAt(fd, 0, Math.min(size, 8), 'archive magic').toString('latin1');
    if (magic === THIN_AR_MAGIC) throw Error('thin archive members are not embedded and cannot be scanned');
    if (magic !== AR_MAGIC) throw Error('not an ar archive');
    const members = [];
    let longNames = '';
    for (let offset = 8; offset < size; ) {
      if (size - offset === 1) break; // trailing pad byte
      const header = readAt(fd, offset, 60, 'ar member header').toString('latin1');
      if (header.slice(58, 60) !== '`\n') throw Error(`bad ar member header at offset ${offset}`);
      const rawName = header.slice(0, 16).trimEnd();
      const memberSize = Number(header.slice(48, 58).trim());
      if (!/^\d+$/.test(header.slice(48, 58).trim()) || offset + 60 + memberSize > size)
        throw Error(`bad ar member size at offset ${offset}`);
      let dataOffset = offset + 60;
      let dataSize = memberSize;
      let name = rawName;
      if (rawName === '//') {
        longNames = readAt(fd, dataOffset, dataSize, 'ar long-name table').toString('latin1');
        name = null;
      } else if (rawName === '/' || rawName === '/SYM64/') {
        name = null; // GNU symbol index
      } else if (/^\/\d+$/.test(rawName)) {
        const start = Number(rawName.slice(1));
        if (start >= longNames.length) throw Error(`bad ar long-name reference ${rawName}`);
        const end = longNames.indexOf('\n', start);
        name = longNames.slice(start, end < 0 ? undefined : end).replace(/\/$/, '');
      } else if (/^#1\/\d+$/.test(rawName)) {
        const length = Number(rawName.slice(3));
        if (length > dataSize) throw Error(`bad BSD ar name length ${rawName}`);
        name = readAt(fd, dataOffset, length, 'BSD ar name').toString('latin1').replace(/\0+$/, '');
        dataOffset += length;
        dataSize -= length;
      } else {
        name = rawName.replace(/\/$/, '');
      }
      if (name !== null && !name.startsWith('__.SYMDEF')) {
        const kind = memberKind(readAt(fd, dataOffset, Math.min(dataSize, 4), 'ar member'));
        let undefinedSymbols = [];
        if (kind === 'elf') {
          try {
            undefinedSymbols = elfUndefinedSymbols(fd, dataOffset, dataSize);
          } catch (error) {
            throw Error(`member ${name}: ${error.message}`);
          }
        }
        members.push({ name, kind, undefinedSymbols });
      }
      offset += 60 + memberSize + (memberSize % 2);
    }
    return members;
  } finally {
    fs.closeSync(fd);
  }
}

/**
 * Why a static-archive undefined symbol cannot link against glibc `maxGlibc`, or null.
 * Relocatable objects carry versioned references as literal `name@GLIBC_x.y` symbols, and
 * glibc 2.38+ headers redirect strtol/scanf-family calls to unversioned `__isoc23_*`.
 */
export function staticGlibcViolation(symbol, maxGlibc = LINUX_MAX_GLIBC) {
  const at = symbol.indexOf('@');
  const base = at < 0 ? symbol : symbol.slice(0, at);
  if (base.startsWith('__isoc23_')) return 'a glibc 2.38+ C23 redirect';
  const version = /@@?(GLIBC_PRIVATE|GLIBC_ABI_[A-Za-z0-9_]+|GLIBC_\d+(?:\.\d+)*)$/.exec(symbol)?.[1];
  if (!version) return null;
  if (version === 'GLIBC_PRIVATE' || version.startsWith('GLIBC_ABI_')) return `forbidden ${version}`;
  return compareDottedVersion(version.slice('GLIBC_'.length), maxGlibc) > 0 ? `above GLIBC_${maxGlibc}` : null;
}

function isForeignTargetDir(parent, name, hostTuple) {
  if (!hostTuple) return false;
  if (parent === 'third_party' && name === 'wasi-sysroot') return true;
  if (!['modules', 'lib', path.join('runtime', 'lib')].includes(parent)) return false;
  // SDK overlays use _cjnative names, but sysroot-style tuples can appear here too.
  return name !== hostTuple && /_cjnative$|^(?:aarch64|arm|i[3-6]86|x86_64|wasm32)-/.test(name);
}

export function verifyLinuxElfGlibcCeiling(
  rootDir,
  {
    maxGlibc = LINUX_MAX_GLIBC,
    maxGlibcxx = LINUX_MAX_GLIBCXX,
    maxCxxabi = LINUX_MAX_CXXABI,
    hostTuple,
    requireAnchors = [],
    skipDirNames = [],
    readelf = readVersionNeeds,
    readArchive = readArchiveMembers,
  } = {},
) {
  const root = path.resolve(rootDir);
  const skipped = new Set(skipDirNames);
  const counts = new Map();
  const violations = [];
  let totalGlibcEntries = 0;
  let scannedArchives = 0;

  // Static archives stay outside the ELF accounting (anchors, GLIBC entry counts): they only
  // fail on references a glibc-2.35 static link cannot resolve.
  function scanArchive(file) {
    let members;
    try {
      members = readArchive(file);
    } catch (error) {
      violations.push(`${file} could not be scanned as a static archive: ${error.message}`);
      return;
    }
    scannedArchives++;
    for (const { name, kind, undefinedSymbols } of members) {
      if (kind !== 'elf') continue;
      for (const symbol of undefinedSymbols) {
        const reason = staticGlibcViolation(symbol, maxGlibc);
        if (reason) violations.push(`${file}(${name}) references ${symbol}, ${reason}`);
      }
    }
  }

  function walk(relativeDir) {
    const dir = path.join(root, relativeDir);
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      if (entry.isSymbolicLink()) continue;
      const relative = path.join(relativeDir, entry.name);
      if (entry.isDirectory()) {
        if (!skipped.has(entry.name) && !isForeignTargetDir(relativeDir, entry.name, hostTuple))
          walk(relative);
        continue;
      }
      const file = path.join(root, relative);
      if (!entry.isFile()) continue;
      if (isStaticArchive(file)) {
        scanArchive(file);
        continue;
      }
      if (!isExecutableOrSharedElf(file)) continue;
      let glibcEntries = 0;
      for (const { library, version } of parseVersionNeeds(readelf(file))) {
        if (version === 'GLIBC_PRIVATE' || version.startsWith('GLIBC_ABI_')) {
          violations.push(`${file} requires forbidden ${version} from ${library}`);
          continue;
        }
        const [family, required] = version.split('_');
        const ceiling =
          family === 'GLIBC' ? maxGlibc : family === 'GLIBCXX' ? maxGlibcxx : maxCxxabi;
        if (family === 'GLIBC') glibcEntries++;
        if (compareDottedVersion(required, ceiling) > 0)
          violations.push(`${file} requires ${version} from ${library}, above ${family}_${ceiling}`);
      }
      totalGlibcEntries += glibcEntries;
      counts.set(relative, glibcEntries);
    }
  }
  walk('');

  const scannedElfs = counts.size;
  if (!scannedElfs) violations.push(`${root} contains no executable or shared ELFs`);
  if (!totalGlibcEntries) violations.push(`${root} has no GLIBC version requirements`);
  for (const anchor of requireAnchors) {
    const count = counts.get(path.relative(root, path.resolve(root, anchor)));
    if (count === undefined) violations.push(`required anchor ${anchor} was not scanned`);
    else if (!count) violations.push(`required anchor ${anchor} has no GLIBC version requirements`);
  }
  if (violations.length) throw Error('Linux ELF compatibility check failed:\n' + violations.join('\n'));
  return { scannedElfs, totalGlibcEntries, scannedArchives };
}
