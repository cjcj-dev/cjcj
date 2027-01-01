/**
 * bootstrap=seed from a published cjcj GitHub Release (v0.0.3+).
 *
 * Instead of stage1 -> bootstrap-stdlib -> rebuild -> stage2, Release downloads the
 * previous release's host SDK archives (`cjcj-<version>-<platform>.tar.gz`), verifies
 * each against its published `<archive>.sha256` checksum file, and
 * re-uploads them as current-run `seed-sdk-<platform>` artifacts holding
 * RELEASE_SEED_ARCHIVE. host-sdk-core (final-stdlib + stage3) consumes them exactly like
 * a run seed. Only the RELEASE_SEEDS platforms are fetched: windows-x64 and darwin-x64
 * cross-build from the linux-x64 and darwin-arm64 seeds, so all five hosts are covered.
 */

import fs from 'node:fs';
import path from 'node:path';
import { sha256File } from '../common.mjs';
import { RELEASE_TARGETS } from '../lib/platforms.mjs';
import { sdkArchiveNames } from '../package/layout.mjs';
import { DEFAULT_SEED_RELEASE } from './config.mjs';

/** Archive name unpack-sdk recognises as a published (packaged, ref-less) release seed. */
export const RELEASE_SEED_ARCHIVE = 'release-sdk.tar.gz';
export const SEED_SDK_ARTIFACT_PREFIX = 'seed-sdk-';

const VERSION_RE = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$/;
const REPO_RE = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;

/** '' for empty input; otherwise a validated `X.Y.Z[-pre]` with an optional leading 'v' removed. */
export function parseSeedVersion(raw) {
  const text = String(raw ?? '').trim();
  if (!text) return '';
  const version = text.replace(/^v/, '');
  if (!VERSION_RE.test(version)) throw Error(`invalid seed_version '${text}' (expected X.Y.Z or vX.Y.Z)`);
  return version;
}

/** Compares only the numeric X.Y.Z core; prerelease suffixes are ignored. */
function compareCoreVersions(a, b) {
  const pa = VERSION_RE.exec(a);
  const pb = VERSION_RE.exec(b);
  if (!pa || !pb) throw Error(`cannot compare versions '${a}' and '${b}'`);
  for (let i = 1; i <= 3; i++) {
    const diff = Number(pa[i]) - Number(pb[i]);
    if (diff) return Math.sign(diff);
  }
  return 0;
}

/** Semver 2.0.0 precedence (numeric core; dot-separated prerelease identifiers). */
export function compareVersions(a, b) {
  const core = compareCoreVersions(a, b);
  if (core) return core;
  const pa = VERSION_RE.exec(a);
  const pb = VERSION_RE.exec(b);
  if (pa[4] === pb[4]) return 0;
  if (!pa[4]) return 1;
  if (!pb[4]) return -1;
  const ia = pa[4].split('.');
  const ib = pb[4].split('.');
  for (let i = 0; i < Math.min(ia.length, ib.length); i++) {
    if (ia[i] === ib[i]) continue;
    const numA = /^\d+$/.test(ia[i]);
    const numB = /^\d+$/.test(ib[i]);
    if (numA && numB) return Math.sign(Number(ia[i]) - Number(ib[i]));
    if (numA !== numB) return numA ? -1 : 1;
    return ia[i] < ib[i] ? -1 : 1;
  }
  return Math.sign(ia.length - ib.length);
}

/** DEFAULT_SEED_RELEASE.version when it is strictly older than `version`, else '' (no release seed). */
export function defaultSeedVersion(version, pin = DEFAULT_SEED_RELEASE.version) {
  try {
    const current = parseSeedVersion(version);
    const seed = parseSeedVersion(pin);
    return current && seed && compareVersions(seed, current) < 0 ? seed : '';
  } catch {
    return '';
  }
}

export const seedReleaseTag = (version) => 'v' + parseSeedVersion(version);

/** LLVM major this checkout builds and links the compiler against (libLLVM.so.23.1). */
export const TARGET_LLVM_MAJOR = 23;

/**
 * LLVM major linked by published releases, newest first: a release uses the first entry whose X.Y.Z
 * core it is not older than. A prerelease links the same LLVM as its release, so 0.0.4-rc.1 is LLVM 23.
 */
const RELEASE_LLVM_MAJORS = Object.freeze([
  { since: '0.0.4', major: 23 },
  { since: '0.0.0', major: 15 },
]);

export function seedLlvmMajor(version) {
  const seed = parseSeedVersion(version);
  const entry = seed && RELEASE_LLVM_MAJORS.find(({ since }) => compareCoreVersions(seed, since) >= 0);
  return entry ? entry.major : RELEASE_LLVM_MAJORS.at(-1).major;
}

/**
 * '' when the published release can seed this checkout, otherwise an actionable reason. native-seed
 * overlays the current LLVM onto the seed SDK, so a seed compiler linked against another libLLVM
 * major cannot start.
 */
export function seedLlvmIncompatibility(version, target = TARGET_LLVM_MAJOR) {
  const major = seedLlvmMajor(version);
  if (major === target) return '';
  const oldest = RELEASE_LLVM_MAJORS.findLast((entry) => entry.major === target)?.since;
  return `release ${seedReleaseTag(version)} links libLLVM.so.${major} but this checkout builds LLVM ${target}; `
    + (oldest ? `use a seed_version >= ${oldest}, ` : 'use ')
    + 'a seed_run_id of a Release run with matching pins, or bootstrap=full';
}

/** The release target that ships `platform`'s own host SDK archive. */
function hostTarget(platform) {
  const target = RELEASE_TARGETS.find((entry) => entry.host === platform && entry.archiveKey === platform);
  if (!target) throw Error(`no published host SDK archive for platform '${platform}'`);
  return target;
}

/** `{ archive, checksums }` asset names published for `platform`'s host SDK. */
export function seedReleaseAssets(version, platform) {
  const [archive, ...checksums] = sdkArchiveNames(parseSeedVersion(version), hostTarget(platform));
  return { archive, checksums };
}

export function seedReleaseUrl({ repo = DEFAULT_SEED_RELEASE.repo, version, name }) {
  if (!REPO_RE.test(repo)) throw Error(`invalid seed release repo '${repo}'`);
  return `https://github.com/${repo}/releases/download/${seedReleaseTag(version)}/${name}`;
}

/**
 * Returns the sha256 recorded for `archive` in a `sha256sum`-format checksum file. Fails
 * closed on malformed lines, a missing entry, or conflicting entries for the archive.
 */
export function checksumFor(text, archive) {
  const found = new Set();
  for (const raw of String(text).split('\n')) {
    const line = raw.replace(/\r$/, '');
    if (!line.trim()) continue;
    const match = /^([0-9a-f]{64}) [ *](.+)$/.exec(line);
    if (!match) throw Error(`malformed checksum line '${line}'`);
    if (match[2] === archive) found.add(match[1]);
  }
  if (!found.size) throw Error(`checksum file has no entry for ${archive}`);
  if (found.size > 1) throw Error(`checksum file has conflicting entries for ${archive}`);
  return [...found][0];
}

/** Planner gate: the release links this checkout's LLVM major, exists, is published (not a draft) and carries every seed archive and checksum. */
export function seedReleaseAvailable({ repo = DEFAULT_SEED_RELEASE.repo, version, platforms, gh }) {
  const incompatible = seedLlvmIncompatibility(version);
  if (incompatible) return { ok: false, reason: incompatible };
  let info;
  try {
    info = JSON.parse(gh(['api', `repos/${repo}/releases/tags/${seedReleaseTag(version)}`]));
  } catch {
    return { ok: false, reason: `release ${seedReleaseTag(version)} not found in ${repo}` };
  }
  if (info.draft) return { ok: false, reason: `release ${seedReleaseTag(version)} is a draft` };
  const names = new Set((info.assets ?? []).map((asset) => asset.name));
  const missing = platforms.flatMap((platform) => {
    const { archive, checksums } = seedReleaseAssets(version, platform);
    return [archive, ...checksums].filter((name) => !names.has(name));
  });
  if (missing.length) return { ok: false, reason: `release ${seedReleaseTag(version)} is missing ${missing.join(', ')}` };
  return { ok: true, reason: '' };
}

/**
 * Downloads and verifies the published tarball or Windows ZIP under `<out>/<platform>/`.
 * Every published checksum file must agree with the archive's sha256 (at least one is required).
 * `download(url, dest)` is injectable for tests.
 */
export async function fetchReleaseSeed({ repo = DEFAULT_SEED_RELEASE.repo, version, platforms, out, download, log = () => {} }) {
  if (!out) throw Error('fetch-release-seed requires --out');
  if (!platforms?.length) throw Error('fetch-release-seed requires at least one platform');
  const incompatible = seedLlvmIncompatibility(version);
  if (incompatible) throw Error(`refusing to fetch the release seed: ${incompatible}`);
  return Promise.all(
    platforms.map(async (platform) => {
      const { archive, checksums } = seedReleaseAssets(version, platform);
      const dir = path.join(out, platform);
      fs.mkdirSync(dir, { recursive: true });
      const archivePath = path.join(dir, archive);
      const checksumFiles = checksums.map((name) => ({ name, file: path.join(dir, name) }));
      await Promise.all([
        download(seedReleaseUrl({ repo, version, name: archive }), archivePath),
        ...checksumFiles.map(({ name, file }) => download(seedReleaseUrl({ repo, version, name }), file)),
      ]);
      const actual = await sha256File(archivePath);
      let verified = 0;
      for (const { name, file } of checksumFiles) {
        const expected = checksumFor(fs.readFileSync(file, 'utf8'), archive);
        if (expected !== actual) throw Error(`sha256 mismatch for ${archive} (${name}): expected ${expected}, got ${actual}`);
        fs.rmSync(file, { force: true });
        verified++;
      }
      if (!verified) throw Error(`no checksum file verified ${archive}`);
      const dest = path.join(dir, archive.endsWith('.zip') ? 'release-sdk.zip' : RELEASE_SEED_ARCHIVE);
      fs.renameSync(archivePath, dest);
      log(`seed ${platform}: ${archive} sha256=${actual} (verified by ${checksums.join(', ')})`);
      return { platform, archive, sha256: actual, path: dest };
    }),
  );
}
