/**
 * Artifact unpacking and provenance checks shared by every SDK-consuming job.
 *
 * - unpackBase: extract native-base.tar, optionally verify {llvm,runtime}.ref
 *   against build/pins.json, and return the `refs` pin used by sccache keys.
 * - unpackSdk: extract the first present SDK archive (stage2 / host-sdk-core /
 *   host-sdk), locate its refs (root for stage2, `.host/` for host SDKs),
 *   verify them (required or if-present) and optionally require that they
 *   match an already-unpacked native base.
 * - downloadOverlays: fetch cross-std-<target> artifacts from the planned runs
 *   and extract them under ../overlays/<target> for package --cross-dir.
 */

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { extractArchive, run, sha256File, verifyNativeBaseRefs } from '../common.mjs';

const REF_KEYS = ['llvm', 'runtime'];
export const SDK_ARCHIVES = Object.freeze(['stage2.tar', 'host-sdk-core.tar', 'host-sdk.tar']);
export const VERIFY_POLICIES = Object.freeze(['required', 'if-present', 'none']);
/**
 * mode=fast bootstraps from a prior Release's host-sdk.tar (resume seed). Its `.host/*.ref`
 * legitimately record that release's llvm/runtime, so they are neither verified against
 * build/pins.json nor matched against the native base; `unpack-base --verify` stays the authority.
 */
export const FAST_SEED_ARCHIVE = 'host-sdk.tar';

const lstat = (file) => fs.lstatSync(file, { throwIfNoEntry: false });

const isFile = (file) => {
  try {
    return fs.lstatSync(file).isFile();
  } catch {
    return false;
  }
};

/** Reads `<dir>/{llvm,runtime}.ref` (regular files only) and returns 'llvm.runtime'. */
export function readRefs(dir) {
  return REF_KEYS.map((key) => {
    const file = path.join(dir, `${key}.ref`);
    if (!isFile(file)) throw Error(`missing or invalid ${key}.ref in ${dir}`);
    const value = fs.readFileSync(file, 'utf8').trim();
    if (!/^[0-9a-f]{40}$/.test(value)) throw Error(`${file} does not contain a 40-hex commit SHA`);
    return value;
  }).join('.');
}

/**
 * Where an SDK records its native-base refs: root (stage2) or `.host/` (host SDKs), or null.
 * Fails closed: a symlinked `.host` throws, and any `{llvm,runtime}.ref` entry (regular file,
 * symlink or anything else) selects its directory, so verification rejects symlinked or partial
 * ref sets instead of treating them as "no refs".
 */
export function sdkRefDir(dir) {
  const host = path.join(dir, '.host');
  if (lstat(host)?.isSymbolicLink()) throw Error(`${host} must not be a symlink`);
  for (const candidate of [dir, host]) {
    if (REF_KEYS.some((key) => lstat(path.join(candidate, `${key}.ref`)))) return candidate;
  }
  return null;
}

export function unpackBase({ archive = 'native-base.tar', dir, verify = false, keepArchive = false, pins }) {
  if (!dir) throw Error('unpack-base requires --dir');
  extractArchive(archive, dir);
  if (!keepArchive) fs.rmSync(archive, { force: true });
  if (verify) verifyNativeBaseRefs({ baseDir: dir, ...(pins ? { pins } : {}) });
  return { refs: readRefs(dir) };
}

export function unpackSdk({
  archives = SDK_ARCHIVES,
  dir,
  verify = 'required',
  matchBase = '',
  fastSeed = false,
  keepArchive = false,
  pins,
}) {
  if (!dir) throw Error('unpack-sdk requires --dir');
  if (!VERIFY_POLICIES.includes(verify)) {
    throw Error(`invalid --verify '${verify}' (expected ${VERIFY_POLICIES.join(', ')})`);
  }
  if (typeof fastSeed !== 'boolean') throw Error(`invalid fastSeed '${fastSeed}' (expected a boolean)`);
  const archive = archives.find((name) => isFile(name));
  if (!archive) throw Error(`none of the SDK archives are present: ${archives.join(', ')}`);
  extractArchive(archive, dir);
  if (!keepArchive) fs.rmSync(archive, { force: true });
  const refDir = sdkRefDir(dir);
  // Only a fast-mode seed host-sdk.tar skips ref checks; stage2/host-sdk-core stay strict.
  const seeded = fastSeed && path.basename(archive) === FAST_SEED_ARCHIVE;
  if (seeded) return { archive, refDir: '', refs: '', seeded };
  if (!refDir && verify === 'required') throw Error(`${archive} carries no llvm.ref/runtime.ref (checked ${dir} and ${dir}/.host)`);
  if (refDir && verify !== 'none') verifyNativeBaseRefs({ baseDir: refDir, ...(pins ? { pins } : {}) });
  const refs = refDir ? readRefs(refDir) : '';
  if (matchBase) {
    if (!refs) throw Error(`${archive} carries no refs to match against native base ${matchBase}`);
    const base = readRefs(matchBase);
    if (base !== refs) throw Error(`${archive} refs ${refs} do not match native base ${matchBase} refs ${base}`);
  }
  return { archive, refDir: refDir ?? '', refs, seeded };
}

/** Parses the package job's CROSS (CSV) and CROSS_RUN_IDS (JSON) inputs. */
export function overlayPlan({ cross = '', runIds = '{}', currentRunId = '' }) {
  const ids = typeof runIds === 'string' ? JSON.parse(runIds || '{}') : runIds;
  return String(cross)
    .split(',')
    .map((target) => target.trim())
    .filter(Boolean)
    .map((target) => {
      if (!/^[a-z0-9_-]+$/.test(target)) throw Error(`invalid cross target '${target}'`);
      const runId = String(ids[target] || currentRunId || '');
      if (!/^[1-9][0-9]*$/.test(runId)) throw Error(`no run id for cross-std-${target}`);
      return { target, runId, artifact: `cross-std-${target}` };
    });
}

export function downloadOverlays({
  cross,
  runIds,
  currentRunId = process.env.GITHUB_RUN_ID,
  downloads = '../downloads',
  overlays = '../overlays',
  gh = (args) => run('gh', args),
  extract = extractArchive,
}) {
  const plan = overlayPlan({ cross, runIds, currentRunId });
  for (const { target, runId, artifact } of plan) {
    const dir = path.join(downloads, target);
    gh(['run', 'download', runId, '--name', artifact, '--dir', dir]);
    extract(path.join(dir, 'cross.tar'), path.join(overlays, target));
  }
  return plan;
}

async function downloadSeedZip(url, zip, download, sleep) {
  for (let attempt = 1; ; attempt++) {
    // Truncate any partial response before retrying the same immutable artifact.
    const fd = fs.openSync(zip, 'w');
    try {
      await download('gh', ['api', url], { stdio: ['ignore', fd, 'pipe'] });
      return;
    } catch (error) {
      const status = /HTTP (\d{3})/.exec(error.stderr || error.message)?.[1];
      if (attempt >= 4 || error.code === 'ENOENT' ||
          (status?.startsWith('4') && status !== '408' && status !== '429')) throw error;
    } finally {
      fs.closeSync(fd);
    }
    await sleep(1000 * 2 ** (attempt - 1));
  }
}

/** GitHub's artifact digest covers the ZIP, before download-artifact unpacks it. */
export async function unpackSeed({ repo, seed, name, dir, download = execFileSync, sleep = delay }) {
  const artifact = seed?.artifacts?.[name];
  if (!repo || !dir || !/^[1-9]\d*$/.test(artifact?.id) || !/^sha256:[a-f0-9]{64}$/.test(artifact.digest))
    throw Error(`missing or invalid seed metadata for ${name}`);
  const prepare = name.startsWith('ci-sdk-');
  const work = fs.mkdtempSync(path.resolve(dir) + '.seed-');
  const zip = path.join(work, 'seed.zip');
  const archive = prepare ? 'ci-sdk.tar.gz' : 'host-sdk.tar';
  const root = path.join(work, 'sdk');
  try {
    await downloadSeedZip(`repos/${repo}/actions/artifacts/${artifact.id}/zip`, zip, download, sleep);
    if ('sha256:' + await sha256File(zip) !== artifact.digest)
      throw Error(`seed digest mismatch for ${name} artifact ${artifact.id}`);
    run('unzip', ['-q', zip, archive, '-d', work]);
    fs.unlinkSync(zip);
    extractArchive(path.join(work, archive), root);
    const sdk = prepare ? path.join(root, 'cangjie') : root;
    if (!isFile(path.join(sdk, 'bin/cjc'))) throw Error(`missing seed compiler for ${name}`);
    fs.renameSync(sdk, dir);
    console.log(`Verified ${name} run=${seed.runId} sha=${seed.sha} artifact=${artifact.id}`);
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
}
