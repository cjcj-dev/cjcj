// Source timestamp normalization for cjpm --incremental target caches.
//
// The host cjpm used by CI rebuilds a package only when one of its sources is
// newer than the timestamp it recorded at the last build. A fresh checkout
// gives every file the checkout time, so a restored target cache is rebuilt
// from scratch; setting files to arbitrary older times would instead hide
// real edits. This module records which source content each cached build was
// compiled from and, on the next build, moves only content-identical files to
// a fixed old epoch while forcing every other file to the current time. The
// result fails closed: anything unexpected leaves the checkout timestamps
// (newer than any cached artifact) in place, which means a full rebuild.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

export const SOURCE_MANIFEST = 'cjcj-source-manifest.json';
export const MANIFEST_VERSION = 1;
// 2000-01-01T00:00:00Z: older than any artifact a cached build can contain.
export const UNCHANGED_SOURCE_EPOCH = 946684800;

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
  for (const rel of files) hashes[toPosix(rel)] = sha256(fs.readFileSync(path.join(root, rel)));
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
  const manifests = spawnSync('git', ['-C', root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--',
    'cjpm.toml', '*/cjpm.toml', 'cjpm.lock', '*/cjpm.lock'], { encoding: 'utf8' });
  if (manifests.status !== 0) throw Error('git ls-files failed in ' + root);
  for (const rel of [...new Set(manifests.stdout.split('\0').filter(Boolean))].sort()) {
    const file = path.join(root, rel);
    if (fs.existsSync(file)) add('manifest', file, root);
  }
  return hash.digest('hex');
}

export function readManifest(targetDir) {
  try {
    const data = JSON.parse(fs.readFileSync(path.join(targetDir, SOURCE_MANIFEST), 'utf8'));
    if (data?.version !== MANIFEST_VERSION || typeof data.fingerprint !== 'string' || typeof data.sources !== 'object')
      return null;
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
    return { reused: false, unchanged: 0, changed: 0, commit: () => {} };
  }
  let stats = { reused: false, unchanged: 0, changed: Object.keys(sources).length };
  if (previous && previous.fingerprint === fingerprint) {
    const plan = planSourceStamps(previous.sources, sources);
    for (const rel of plan.unchanged)
      fs.utimesSync(path.join(root, rel), UNCHANGED_SOURCE_EPOCH, UNCHANGED_SOURCE_EPOCH);
    for (const rel of plan.changed) fs.utimesSync(path.join(root, rel), now, now);
    stats = { reused: true, unchanged: plan.unchanged.length, changed: plan.changed.length };
    log(`Incremental sources: ${stats.unchanged} unchanged, ${stats.changed} changed since the cached build`);
  } else {
    log(previous ? 'Incremental sources: compiler, stdlib or manifests changed; rebuilding every package'
      : 'Incremental sources: no reusable source manifest; rebuilding every package');
  }
  return { ...stats, commit: () => writeManifest(targetDir, fingerprint, sources) };
}

export function writeManifest(targetDir, fingerprint, sources) {
  fs.mkdirSync(targetDir, { recursive: true });
  fs.writeFileSync(path.join(targetDir, SOURCE_MANIFEST),
    JSON.stringify({ version: MANIFEST_VERSION, fingerprint, sources }) + '\n');
}
