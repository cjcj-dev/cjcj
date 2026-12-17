/**
 * Hand-off of an LLVM shard's sccache objects to the native-base fan-in job without tar.
 *
 * A shard snapshots the sccache disk cache it restored (`snapshot`), compiles its slice,
 * then copies only the files that appeared since (`collect`) into a directory that
 * actions/upload-artifact uploads as is. The assemble job downloads every shard of its
 * platform with merge-multiple into one directory and `seed`s them into SCCACHE_DIR
 * before its sccache server starts.
 *
 * Plain node:fs on both sides: no `tar -f D:\...` (GNU tar in Git Bash reads `D:` as a
 * remote host), no BSD/GNU find or tar differences between macOS and Linux, and Windows
 * drive paths are only ever handed to Node. Manifest entries are always `/`-separated
 * relative paths, so the files are the same on every OS.
 */

import fs from 'node:fs';
import path from 'node:path';

/** Every regular file below `dir` as a sorted, `/`-separated relative path ([] if absent). */
export function listCacheFiles(dir) {
  const out = [];
  const walk = (abs, rel) => {
    let entries;
    try {
      entries = fs.readdirSync(abs, { withFileTypes: true });
    } catch (error) {
      if (error.code === 'ENOENT' && !rel) return;
      throw error;
    }
    for (const entry of entries) {
      const childRel = rel ? `${rel}/${entry.name}` : entry.name;
      const childAbs = path.join(abs, entry.name);
      if (entry.isDirectory()) walk(childAbs, childRel);
      else if (entry.isFile()) out.push(childRel);
    }
  };
  walk(dir, '');
  return out.sort();
}

/** Normalizes a manifest line (tolerates CRLF and `\` separators). */
export const manifestEntry = (line) => String(line).replace(/\r$/, '').replaceAll('\\', '/').replace(/^\.\//, '');

function safeRelative(rel) {
  const parts = rel.split('/');
  if (!rel || path.isAbsolute(rel) || /^[A-Za-z]:/.test(rel) || parts.some((part) => part === '..' || part === '')) {
    throw Error(`unsafe sccache cache entry '${rel}'`);
  }
  return parts;
}

/** Records the files currently in the cache dir; returns their count. */
export function snapshotCache(dir, manifest) {
  const files = listCacheFiles(dir);
  fs.mkdirSync(path.dirname(path.resolve(manifest)), { recursive: true });
  fs.writeFileSync(manifest, files.map((file) => file + '\n').join(''));
  return files.length;
}

/** Copies the files not in the manifest to `out`, keeping the cache layout. */
export function collectNewCacheFiles(dir, manifest, out) {
  const known = new Set(fs.readFileSync(manifest, 'utf8').split('\n').map(manifestEntry).filter(Boolean));
  let files = 0;
  let bytes = 0;
  for (const rel of listCacheFiles(dir)) {
    if (known.has(rel)) continue;
    const parts = safeRelative(rel);
    const target = path.join(out, ...parts);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.copyFileSync(path.join(dir, ...parts), target);
    files++;
    bytes += fs.statSync(target).size;
  }
  return { files, bytes };
}

/**
 * Moves the merged shard objects into the sccache dir. Entries are content-addressed, so a
 * file that already exists (restored cache or another shard) is identical and kept.
 */
export function seedCache(from, dir) {
  let seeded = 0;
  let skipped = 0;
  for (const rel of listCacheFiles(from)) {
    const parts = safeRelative(rel);
    const source = path.join(from, ...parts);
    const target = path.join(dir, ...parts);
    if (fs.existsSync(target)) {
      skipped++;
      continue;
    }
    fs.mkdirSync(path.dirname(target), { recursive: true });
    try {
      fs.renameSync(source, target);
    } catch (error) {
      if (error.code !== 'EXDEV') throw error;
      fs.copyFileSync(source, target);
    }
    seeded++;
  }
  fs.mkdirSync(dir, { recursive: true });
  return { seeded, skipped };
}
