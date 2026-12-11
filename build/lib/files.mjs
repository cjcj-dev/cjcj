/**
 * File-system helpers: directory creation/removal, tree copies that preserve
 * symlinks verbatim, hashing, archive extraction and ELF detection.
 */

import childProcess from 'node:child_process';
import { createHash } from 'node:crypto';
import sync from 'node:fs';
import path from 'node:path';
import { run } from './process.mjs';

export const ensureDir = (dir) => sync.mkdirSync(dir, { recursive: true });

export const rmrf = (dir) => {
  const st = sync.lstatSync(dir, { throwIfNoEntry: false });
  if (!st) return;
  if (st.isSymbolicLink()) sync.unlinkSync(dir);
  else sync.rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
};

export function copyTree(src, dst, options = {}) {
  ensureDir(path.dirname(dst));
  sync.cpSync(src, dst, { recursive: true, force: true, verbatimSymlinks: true, ...options });
}

export function copySource(src, dst) {
  copyTree(src, dst, { filter: (file) => path.basename(file) !== '.git' });
}

export async function sha256File(file) {
  const hash = createHash('sha256');
  for await (const bytes of sync.createReadStream(file)) hash.update(bytes);
  return hash.digest('hex');
}

export function tar() {
  if (process.platform === 'win32') return path.join(process.env.SystemRoot, 'System32', 'tar.exe');
  return process.platform === 'darwin' && childProcess.spawnSync('gtar', ['--version']).status === 0
    ? 'gtar'
    : 'tar';
}

export function extractArchive(archive, dest, args = []) {
  ensureDir(dest);
  run(tar(), ['-xf', archive, '-C', dest, ...args]);
}

export function extractSdkArchive(archive, dest) {
  extractArchive(archive, dest);
}

export function isElfBinary(file) {
  const fd = sync.openSync(file, 'r');
  try {
    const magic = Buffer.alloc(4);
    return (
      sync.readSync(fd, magic, 0, 4, 0) === 4 &&
      magic[0] === 0x7f &&
      magic[1] === 0x45 &&
      magic[2] === 0x4c &&
      magic[3] === 0x46
    );
  } finally {
    sync.closeSync(fd);
  }
}
