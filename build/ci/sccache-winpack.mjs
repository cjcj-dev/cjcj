/**
 * Single-file transport of the Windows sccache disk cache.
 *
 * actions/cache on Windows archives with the MSYS2 tar of Git for Windows, whose POSIX
 * emulation costs ~15 ms per extracted file: 26566 sccache objects took 393 s to restore after
 * a 6 s download (Prepare #51192585381). .github/actions/sccache therefore caches one
 * uncompressed tar on Windows (actions/cache compresses it with zstd) and this script expands
 * it with the native bsdtar in System32. PATH is never consulted for tar on Windows: it finds
 * the Git or MSYS2 one first.
 *
 *   sccache-winpack.mjs unpack <archive.tar> <dir>
 *   sccache-winpack.mjs pack <dir> <archive.tar> [--max-bytes N] [--min-mtime-ms MS] [--github-output FILE]
 *   sccache-winpack.mjs prune <dir> [--max-bytes N] [--min-mtime-ms MS]
 *
 * A cache is only an accelerator: a missing or corrupt archive and a failed pack warn and exit 0.
 */

import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { main, parseCliArgs } from '../common.mjs';
import { listCacheFiles } from './llvm-shard-cache.mjs';

/** Parses a byte count with an optional binary K/M/G suffix (`1200M`). */
export function parseBytes(text) {
  const match = /^(\d+)([KMG]?)$/i.exec(String(text));
  if (!match) throw Error(`invalid byte count '${text}'`);
  return Number(match[1]) * 1024 ** ['', 'K', 'M', 'G'].indexOf(match[2].toUpperCase());
}

/** The tar to run, or null when Windows lacks its native one. */
export function tarCommand({ platform = process.platform, env = process.env, exists = fs.existsSync } = {}) {
  if (platform !== 'win32') return 'tar';
  const native = path.win32.join(env.SystemRoot || 'C:\\Windows', 'System32', 'tar.exe');
  return exists(native) ? native : null;
}

/** Extraction that keeps existing files: bsdtar -k skips them silently, GNU tar -k fails on them. */
export const extractArgs = (archive, dir, platform = process.platform) =>
  ['-xf', archive, platform === 'linux' ? '--skip-old-files' : '-k', '-C', dir];

function runTar(tar, args) {
  const result = spawnSync(tar, args, { encoding: 'utf8', stdio: ['ignore', 'ignore', 'pipe'] });
  if (result.error) throw result.error;
  if (result.status !== 0) throw Error(`${tar} exited ${result.status ?? result.signal}: ${result.stderr.trim()}`);
}

/** Pure-JS reader for the ustar archives `pack` writes; keeps existing files like extractArgs. */
export function extractUstar(archive, dir) {
  const fd = fs.openSync(archive, 'r');
  try {
    const read = (length) => {
      const buffer = Buffer.alloc(length);
      let offset = 0;
      while (offset < length) {
        const count = fs.readSync(fd, buffer, offset, length - offset, null);
        if (!count) throw Error('truncated tar archive');
        offset += count;
      }
      return buffer;
    };
    for (;;) {
      const header = read(512);
      if (header.every((byte) => byte === 0)) return;
      const text = (start, length) => header.toString('utf8', start, start + length).replace(/\0.*$/s, '');
      const octal = (start, length) => parseInt(text(start, length).trim() || '0', 8);
      const sum = header.reduce((total, byte, index) => total + (index >= 148 && index < 156 ? 32 : byte), 0);
      if (text(257, 5) !== 'ustar' || sum !== octal(148, 8)) throw Error('not a ustar archive');
      const name = (text(345, 155) ? text(345, 155) + '/' : '') + text(0, 100);
      const parts = name.split('/').filter((part) => part && part !== '.');
      if (name.startsWith('/') || parts.some((part) => part === '..' || /[\\:]/.test(part))) throw Error(`unsafe tar entry '${name}'`);
      const type = text(156, 1) || '0';
      const target = path.join(dir, ...parts);
      if (type === '5') {
        fs.mkdirSync(target, { recursive: true });
      } else if (type === '0') {
        const size = octal(124, 12);
        const data = read(Math.ceil(size / 512) * 512).subarray(0, size);
        if (fs.existsSync(target)) continue;
        fs.mkdirSync(path.dirname(target), { recursive: true });
        fs.writeFileSync(target, data);
        fs.utimesSync(target, octal(136, 12), octal(136, 12));
      } else {
        throw Error(`unsupported tar entry type '${type}'`);
      }
    }
  } finally {
    fs.closeSync(fd);
  }
}

/**
 * Verifies the archive ends with the POSIX ustar two-block (1024-byte) NUL end-of-archive marker.
 * GNU tar silently exits 0 when an archive is truncated on a header boundary without the EOF blocks.
 */
function assertCompleteUstar(archive) {
  const { size } = fs.statSync(archive);
  if (size < 1024 || size % 512 !== 0) throw Error(`truncated tar archive (${size} bytes)`);
  const tail = Buffer.alloc(1024);
  const fd = fs.openSync(archive, 'r');
  try {
    let offset = 0;
    while (offset < 1024) {
      const count = fs.readSync(fd, tail, offset, 1024 - offset, size - 1024 + offset);
      if (!count) throw Error('truncated tar archive');
      offset += count;
    }
  } finally {
    fs.closeSync(fd);
  }
  if (!tail.every((byte) => byte === 0)) throw Error('truncated tar archive: missing end-of-archive blocks');
}

/**
 * Expands `archive` into `dir`. Files already in `dir` win and always survive: native-base seeds
 * the LLVM shard objects there before the cache is restored. An unusable archive contributes
 * nothing, not even the entries before the damage. Returns { files, error }.
 */
export function unpackCache(archive, dir, { tar = tarCommand() } = {}) {
  fs.mkdirSync(dir, { recursive: true });
  const before = new Set(listCacheFiles(dir));
  try {
    if (!fs.existsSync(archive)) throw Error(`${archive} does not exist`);
    assertCompleteUstar(archive);
    if (tar) runTar(tar, extractArgs(archive, dir));
    else extractUstar(archive, dir);
    return { files: listCacheFiles(dir).length - before.size, error: null };
  } catch (error) {
    for (const file of listCacheFiles(dir)) if (!before.has(file)) fs.rmSync(path.join(dir, file), { force: true });
    return { files: 0, error };
  }
}

/**
 * Deletes files last modified before `minMtimeMs`, then the oldest ones until the rest fit in
 * `maxBytes`. Archives keep mtimes, so age survives the round trip between runs.
 */
export function pruneCache(dir, { maxBytes = Infinity, minMtimeMs = 0 } = {}) {
  // listCacheFiles sorts by path and the sort is stable: equal mtimes prune in path order.
  const files = listCacheFiles(dir).map((name) => {
    const { size, mtimeMs } = fs.statSync(path.join(dir, name));
    return { name, size, mtimeMs };
  }).sort((a, b) => a.mtimeMs - b.mtimeMs);
  let bytes = files.reduce((total, file) => total + file.size, 0);
  let pruned = 0;
  for (const { name, size, mtimeMs } of files) {
    if (mtimeMs >= minMtimeMs && bytes <= maxBytes) break;
    fs.rmSync(path.join(dir, name), { force: true });
    bytes -= size;
    pruned++;
  }
  return { files: files.length - pruned, bytes, pruned };
}

/**
 * Prunes `dir` and archives it. `archive` exists afterwards only when it is complete, so an
 * empty cache or a failed tar can never be saved. Returns { files, bytes, pruned, error }.
 */
export function packCache(dir, archive, { tar = tarCommand(), ...limits } = {}) {
  const partial = archive + '.tmp';
  let result = { files: 0, bytes: 0, pruned: 0 };
  try {
    fs.rmSync(archive, { force: true });
    result = pruneCache(dir, limits);
    if (!result.files) return { ...result, error: null };
    if (!tar) throw Error('no native tar.exe in System32');
    fs.mkdirSync(path.dirname(archive), { recursive: true });
    runTar(tar, ['-cf', partial, '--format=ustar', '-C', dir, '.']);
    fs.renameSync(partial, archive);
    return { ...result, error: null };
  } catch (error) {
    fs.rmSync(partial, { force: true });
    return { ...result, error };
  }
}

function cli({ _: [command, from, to], ...options }) {
  const started = performance.now();
  const log = (text) => console.log(`sccache-winpack: ${text} in ${((performance.now() - started) / 1000).toFixed(1)}s`);
  const warn = (text, error) => console.log(`::warning::sccache-winpack: ${text}: ${error.message.replace(/\s*[\r\n]+\s*/g, '; ')}`);
  const mib = (bytes) => `${(bytes / 1024 ** 2).toFixed(1)} MiB`;
  const { 'max-bytes': maxBytes, 'min-mtime-ms': minMtimeMs = 0 } = options;
  if (!Number.isFinite(Number(minMtimeMs))) throw Error(`invalid --min-mtime-ms '${minMtimeMs}'`);
  const limits = {
    maxBytes: maxBytes === undefined ? Infinity : parseBytes(maxBytes),
    minMtimeMs: Number(minMtimeMs),
  };
  if (command === 'unpack' && from && to) {
    const { files, error } = unpackCache(path.resolve(from), path.resolve(to));
    if (error) warn('cache archive ignored, nothing restored', error);
    log(`unpacked ${files} files`);
  } else if (command === 'pack' && from && to) {
    const { files, bytes, pruned, error } = packCache(path.resolve(from), path.resolve(to), limits);
    if (error) warn('cache not packed', error);
    const packed = !error && files > 0;
    log(packed ? `packed ${files} files (${mib(bytes)}), pruned ${pruned},` : 'nothing packed');
    if (options['github-output']) fs.appendFileSync(options['github-output'], `packed=${packed}\n`);
  } else if (command === 'prune' && from) {
    const { files, bytes, pruned } = pruneCache(path.resolve(from), limits);
    log(`pruned ${pruned} files, kept ${files} (${mib(bytes)})`);
  } else {
    throw Error('usage: sccache-winpack.mjs unpack <archive> <dir> | pack <dir> <archive> | prune <dir> [--max-bytes N] [--min-mtime-ms MS]');
  }
}

if (main(import.meta.url)) cli(parseCliArgs());
