import fs from 'node:fs';
import path from 'node:path';
import { runCapture } from './process.mjs';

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
  } = {},
) {
  const root = path.resolve(rootDir);
  const skipped = new Set(skipDirNames);
  const counts = new Map();
  const violations = [];
  let totalGlibcEntries = 0;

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
      if (!entry.isFile() || !isExecutableOrSharedElf(file)) continue;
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
  return { scannedElfs, totalGlibcEntries };
}
