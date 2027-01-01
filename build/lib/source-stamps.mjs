// Source timestamp normalization for cjpm --incremental target caches.
//
// The host cjpm used by CI rebuilds a package only when one of its sources is
// newer than the timestamp it recorded at the last build (newer cjpm releases
// compare for equality instead). A fresh checkout gives every file the checkout
// time, so a restored target cache is rebuilt from scratch; setting files to
// arbitrary older times would instead hide real edits. This module records the
// content and the mtime of every source each cached build was compiled from.
// On the next build it restores the recorded mtime for content-identical
// package directories and forces every other source to the current time, which
// is correct under both comparison rules. It fails closed: without a matching
// manifest every source gets the current time, which means a full rebuild.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

export const SOURCE_MANIFEST = 'cjcj-source-manifest.json';
export const MANIFEST_VERSION = 2;

function sha256(data) {
  return crypto.createHash('sha256').update(data).digest('hex');
}

function toPosix(rel) {
  return rel.split(path.sep).join('/');
}

function walk(root, accept, out = []) {
  let entries;
  try {
    entries = fs.readdirSync(root, { withFileTypes: true });
  } catch {
    return out;
  }
  for (const entry of entries) {
    const full = path.join(root, entry.name);
    if (entry.isDirectory()) walk(full, accept, out);
    else if (entry.isFile() && accept(entry.name)) out.push(full);
  }
  return out;
}

// Lists the .cj sources cjpm compiles: tracked and untracked-but-not-ignored
// files, so build outputs and target directories inside the tree are skipped.
export function listCangjieSources(root) {
  const result = spawnSync('git', ['-C', root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', '*.cj'], {
    encoding: 'utf8', maxBuffer: 256 * 1024 * 1024,
  });
  if (result.status !== 0) throw Error('git ls-files failed in ' + root + ': ' + (result.stderr || ''));
  const files = [...new Set(result.stdout.split('\0').filter(Boolean))];
  return files.filter((rel) => {
    try {
      return fs.lstatSync(path.join(root, rel)).isFile();
    } catch {
      return false;
    }
  }).sort();
}

export function hashSources(root, files = listCangjieSources(root)) {
  const hashes = {};
  for (const rel of files) hashes[toPosix(rel)] = { hash: sha256(fs.readFileSync(path.join(root, rel))) };
  return hashes;
}

// Digest of every input cjpm does not track itself: the compiler binaries,
// the imported standard library interfaces, the package manifests and the
// caller's build description. Any difference disables reuse entirely.
export function buildFingerprint({ root, toolDirs = [], interfaceDirs = [], description = {} }) {
  const hash = crypto.createHash('sha256');
  hash.update(JSON.stringify({ version: MANIFEST_VERSION, description }));
  const add = (label, file, base) => {
    hash.update(label + '\0' + toPosix(path.relative(base, file)) + '\0');
    hash.update(fs.readFileSync(file));
    hash.update('\0');
  };
  for (const dir of toolDirs) for (const file of walk(dir, () => true).sort()) add('tool', file, dir);
  for (const dir of interfaceDirs)
    for (const file of walk(dir, (name) => name.endsWith('.cjo')).sort()) add('interface', file, dir);
  for (const rel of listManifestFiles(root)) add('manifest', path.join(root, rel), root);
  return hash.digest('hex');
}

// The cjpm manifests buildFingerprint() covers, relative to root and sorted: every tracked or
// untracked-but-not-ignored cjpm.toml / cjpm.lock that exists.
export function listManifestFiles(root) {
  const manifests = spawnSync('git', ['-C', root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--',
    'cjpm.toml', '*/cjpm.toml', 'cjpm.lock', '*/cjpm.lock'], { encoding: 'utf8' });
  if (manifests.status !== 0) throw Error('git ls-files failed in ' + root);
  return [...new Set(manifests.stdout.split('\0').filter(Boolean))].sort()
    .filter((rel) => fs.existsSync(path.join(root, rel)));
}

// Digest of exactly the manifests buildFingerprint() hashes. A target cache recorded under
// other manifests fails the fingerprint and rebuilds every package, so CI keys its
// incremental target caches by this value: such a cache is never selected (ci.yml).
export function manifestDigest(root) {
  const hash = crypto.createHash('sha256');
  for (const rel of listManifestFiles(root)) {
    hash.update(toPosix(rel) + '\0');
    hash.update(fs.readFileSync(path.join(root, rel)));
    hash.update('\0');
  }
  return hash.digest('hex');
}

export function readManifest(targetDir) {
  try {
    const data = JSON.parse(fs.readFileSync(path.join(targetDir, SOURCE_MANIFEST), 'utf8'));
    if (data?.version !== MANIFEST_VERSION || typeof data.fingerprint !== 'string' || typeof data.sources !== 'object')
      return null;
    for (const entry of Object.values(data.sources))
      if (typeof entry?.hash !== 'string' || !Number.isFinite(entry.mtime) || entry.mtime <= 0) return null;
    return data;
  } catch {
    return null;
  }
}

// Decides the timestamp for each current source. A directory with any added,
// removed or edited source is treated as changed as a whole, because cjpm
// compiles per package directory.
export function planSourceStamps(previous, current) {
  const changedDirs = new Set();
  for (const [rel, digest] of Object.entries(current))
    if (previous[rel] !== digest) changedDirs.add(path.posix.dirname(rel));
  for (const rel of Object.keys(previous))
    if (!(rel in current)) changedDirs.add(path.posix.dirname(rel));
  const unchanged = [], changed = [];
  for (const rel of Object.keys(current).sort())
    (changedDirs.has(path.posix.dirname(rel)) ? changed : unchanged).push(rel);
  return { unchanged, changed };
}

// The mtime for changed sources: the current time, but never at or before the
// newest mtime the previous manifest recorded, whatever its fingerprint.
export function changedSourceStamp(now, previous) {
  let latest = -Infinity;
  for (const entry of Object.values(previous?.sources ?? {}))
    if (Number.isFinite(entry?.mtime) && entry.mtime > latest) latest = entry.mtime;
  return Math.max(now, latest + 1);
}

// Call before cjpm runs. Removes the previous manifest so an interrupted build
// can never be paired with it, and returns the state to commit after success.
export function prepareSourceStamps({ root, targetDir, fingerprint, now = Date.now() / 1000, log = console.log }) {
  const previous = readManifest(targetDir);
  fs.rmSync(path.join(targetDir, SOURCE_MANIFEST), { force: true });
  let sources;
  try {
    sources = hashSources(root);
    if (typeof fingerprint === 'function') fingerprint = fingerprint();
  } catch (error) {
    log('Incremental sources: cannot record source state (' + error.message + '); rebuilding every package');
    return { reused: false, failed: true, unchanged: 0, changed: 0, commit: () => {} };
  }
  const digests = Object.fromEntries(Object.entries(sources).map(([rel, entry]) => [rel, entry.hash]));
  const mtimes = {};
  let stats = { reused: false, unchanged: 0, changed: Object.keys(sources).length };
  let plan = { unchanged: [], changed: Object.keys(sources).sort() };
  if (previous && previous.fingerprint === fingerprint) {
    const recorded = Object.fromEntries(Object.entries(previous.sources).map(([rel, entry]) => [rel, entry?.hash]));
    plan = planSourceStamps(recorded, digests);
    stats = { reused: true, unchanged: plan.unchanged.length, changed: plan.changed.length };
    log(`Incremental sources: ${stats.unchanged} unchanged, ${stats.changed} changed since the cached build`);
  } else {
    log(previous ? 'Incremental sources: compiler, stdlib or manifests changed; rebuilding every package'
      : 'Incremental sources: no reusable source manifest; rebuilding every package');
  }
  // Old cjpm rebuilds only when a source is strictly newer than what it recorded,
  // and the recorded times came from another runner whose clock may run ahead of
  // this one. Stamp changed sources strictly after every recorded time.
  const stamp = changedSourceStamp(now, previous);
  for (const rel of plan.unchanged) mtimes[rel] = previous.sources[rel].mtime;
  for (const rel of plan.changed) mtimes[rel] = stamp;
  for (const [rel, seconds] of Object.entries(mtimes)) fs.utimesSync(path.join(root, rel), seconds, seconds);
  const recorded = Object.fromEntries(Object.keys(sources).map((rel) => [rel, { hash: digests[rel], mtime: mtimes[rel] }]));
  return { ...stats, failed: false, commit: () => writeManifest(targetDir, fingerprint, recorded) };
}

export function writeManifest(targetDir, fingerprint, sources) {
  fs.mkdirSync(targetDir, { recursive: true });
  fs.writeFileSync(path.join(targetDir, SOURCE_MANIFEST),
    JSON.stringify({ version: MANIFEST_VERSION, fingerprint, sources }) + '\n');
}
