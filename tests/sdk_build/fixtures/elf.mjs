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
