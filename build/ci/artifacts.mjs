/**
 * Artifact unpacking and provenance checks shared by every SDK-consuming job.
 *
 * - unpackBase: extract native-base.tar, optionally verify {llvm,runtime}.ref
 *   against build/pins.json, and return the `refs` pin used by sccache keys.
 * - unpackSdk: extract the first present SDK archive (stage2 / host-sdk-core /
 *   host-sdk), locate its refs (root for stage2, `.host/` for host SDKs),
 *   verify them (required or if-present) and optionally require that they
 *   match an already-unpacked native base.
 * - prepareNativeSeed: overlay the selected native inputs and probe code generation.
 * - downloadOverlays: fetch cross-std-<target> artifacts from the planned runs
 *   and extract them under ../overlays/<target> for package --cross-dir.
 */

import childProcess from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { copyTree, ensureDir, extractArchive, extractTarCommand, loadPins, repo, rmrf, run, tar } from '../common.mjs';
import { cleanSdkEnvironment } from '../lib/environment.mjs';
import { sdkPlatform } from '../lib/platforms.mjs';
import { installCjdbRuntime } from '../lib/sdk-install.mjs';

const REF_KEYS = ['llvm', 'runtime'];
export const SDK_ARCHIVES = Object.freeze(['stage2.tar', 'host-sdk-core.tar', 'host-sdk.tar', 'ci-sdk.tar.gz', 'release-sdk.tar.gz', 'release-sdk.zip']);
export const VERIFY_POLICIES = Object.freeze(['required', 'if-present', 'none']);
/**
 * mode=fast bootstraps from a prior Release's host-sdk.tar (resume seed). Its `.host/*.ref`
 * legitimately record that release's llvm/runtime, so they are neither verified against
 * build/pins.json nor matched against the native base; `unpack-base --verify` stays the authority.
 */
export const FAST_SEED_ARCHIVE = 'host-sdk.tar';
/**
 * Packaged CI SDK from a pins-and-commit-matched Prepare run (contains top-level `cangjie/`).
 * Its native base refs are already verified via `unpack-base --verify` in the consuming job.
 */
export const CI_SDK_ARCHIVE = 'ci-sdk.tar.gz';
/**
 * Published cjcj release SDK (bootstrap=seed with seed_version, see ./release-seed.mjs), already
 * sha256-verified against the release's checksum files. It is a packaged SDK (top-level
 * `cangjie/`, no `.host/`), and its llvm/runtime legitimately belong to the older release, so it
 * is never ref-verified or base-matched; `native-seed` overlays the current native inputs.
 */
export const RELEASE_SEED_ARCHIVE = 'release-sdk.tar.gz';

const lstat = (file) => fs.lstatSync(file, { throwIfNoEntry: false });

const isFile = (file) => {
  try {
    return fs.lstatSync(file).isFile();
  } catch {
    return false;
  }
};

export function verifyNativeBaseRefs({ baseDir, pins = loadPins() }) {
  const root = path.resolve(baseDir);
  const actualRefs = {};
  for (const key of REF_KEYS) {
    const expected = pins.repos?.[key]?.sha;
    if (!expected) throw Error('missing expected pin sha for ' + key);
    const refPath = path.join(root, `${key}.ref`);
    const stat = fs.lstatSync(refPath, { throwIfNoEntry: false });
    if (!stat || stat.isSymbolicLink() || !stat.isFile()) {
      throw Error(`missing or invalid ${key}.ref in native base: ${refPath}`);
    }
    const actual = fs.readFileSync(refPath, 'utf8').trim();
    if (actual !== expected) {
      throw Error(
        `prepare_run_id ${key}.ref (${actual}) does not match build/pins.json (${expected}); run Prepare first`,
      );
    }
    actualRefs[key] = actual;
  }
  return actualRefs;
}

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
  compilerSha = '',
  version = '',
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
  const isCiSdk = path.basename(archive) === CI_SDK_ARCHIVE;
  const isReleaseSeed = [RELEASE_SEED_ARCHIVE, 'release-sdk.zip'].includes(path.basename(archive));
  extractArchive(archive, dir, isCiSdk || isReleaseSeed ? ['--strip-components=1'] : []);
  if (!keepArchive) fs.rmSync(archive, { force: true });
  const refDir = sdkRefDir(dir);
  for (const [name, expected] of [['compiler.ref', compilerSha], ['version', version]]) {
    if (expected) {
      const file = path.join(dir, '.host', name);
      if (!isFile(file) || fs.readFileSync(file, 'utf8').trim() !== expected)
        throw Error(`${archive} has mismatched SDK metadata in .host/${name}`);
    }
  }
  // Only a fast-mode seed host-sdk.tar skips ref checks; stage2/host-sdk-core stay strict.
  const seeded = fastSeed && path.basename(archive) === FAST_SEED_ARCHIVE;
  if (seeded) return { archive, refDir: '', refs: '', seeded };
  if (isReleaseSeed) return { archive, refDir: '', refs: '', seeded: true };
  if (isCiSdk && !refDir) return { archive, refDir: '', refs: '', seeded: false };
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

function runAsync(cmd, args = [], opts = {}) {
  return new Promise((resolve, reject) => {
    const child = childProcess.spawn(cmd, args, { stdio: 'inherit', ...opts });
    child.on('error', reject);
    child.on('close', (code, signal) => {
      if (code === 0) resolve();
      else reject(Error([cmd, ...args].join(' ') + ' exited ' + (signal || code)));
    });
  });
}

async function extractArchiveAsync(archive, dest) {
  ensureDir(dest);
  if (process.platform !== 'win32' && /\.zip$/i.test(archive)) {
    extractArchive(archive, dest);
    return;
  }
  await runAsync(...extractTarCommand(archive, dest));
}

export async function downloadOverlays({
  cross,
  runIds,
  currentRunId = process.env.GITHUB_RUN_ID,
  downloads = '../downloads',
  overlays = '../overlays',
  gh = (args) => runAsync('gh', args),
  extract = extractArchiveAsync,
}) {
  const plan = overlayPlan({ cross, runIds, currentRunId });
  await Promise.all(
    plan.map(async ({ target, runId, artifact }) => {
      const dir = path.join(downloads, target);
      await gh(['run', 'download', runId, '--name', artifact, '--dir', dir]);
      await extract(path.join(dir, 'cross.tar'), path.join(overlays, target));
    }),
  );
  return plan;
}

// For native final-stdlib the static AST library, schema, flatc and LLVM tools
// must come from the current native base. Cross stages overlay their own tuple.
// The CHIR schema and attribute list are this compiler's own wire format: the
// native base only has the pinned upstream schema, which lacks fields stdx.chir reads.
export function prepareNativeSeed(sdk, native, host = sdkPlatform()) {
  installCjdbRuntime(native, sdk, host);
  const ast = 'libcangjie-ast-support.a';
  const relative = path.join('lib', host.tuple, ast);
  copyTree(path.join(native, fs.existsSync(path.join(native, ast)) ? ast : relative), path.join(sdk, relative));
  for (const rel of ['schema', 'include/flatbuffers', 'third_party/flatbuffers/bin', 'third_party/llvm']) {
    const dest = path.join(sdk, rel);
    fs.rmSync(dest, { recursive: true, force: true });
    copyTree(path.join(native, rel), dest, { mode: fs.constants.COPYFILE_FICLONE });
  }
  for (const name of ['StdxChirFormat.fbs', 'chir-attributes.txt'])
    copyTree(path.join(repo, 'schema', name), path.join(sdk, 'schema', name));

  // Exercise code generation without linking against the seed's older runtime.
  const compiler = path.resolve(sdk, 'bin/cjc');
  const env = cleanSdkEnvironment(path.resolve(sdk), host.key);
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'native-seed-'));
  try {
    run(compiler, ['--version'], { env, cwd });
    fs.writeFileSync(path.join(cwd, 'probe.cj'), 'main() {}\n');
    run(compiler, ['probe.cj', '--experimental', '--output-type=obj', '-O2', '-o', 'probe.o'], {
      env, cwd, timeout: 120_000,
    });
    const object = fs.statSync(path.join(cwd, 'probe.o'), { throwIfNoEntry: false });
    if (!object?.isFile() || !object.size) throw Error('seed compiler produced no object');
  } finally {
    rmrf(cwd);
  }
}

// Keep the seed's startup objects and linker scripts, excluding its stdlib and cross overlays.
export function stageSeedRuntime({ sdk, platform, dir }) {
  const { tuple, shared } = sdkPlatform(platform);
  const lib = path.join('lib', tuple);
  const dynamic = path.join('runtime', lib);
  const required = [
    path.join(dynamic, 'libcangjie-runtime' + shared),
    ...(shared === '.dll' ? [path.join(dynamic, 'libcangjie-runtime.dll.a')] : []),
    ...['libcangjie-runtime.a', 'libcangjie-thread.a', 'libcangjie-aio.a', 'cjstart.o'].map(name => path.join(lib, name)),
  ];
  for (const file of required) fs.accessSync(path.join(sdk, file));
  const files = new Set(required);
  for (const base of [lib, dynamic]) {
    for (const name of fs.readdirSync(path.join(sdk, base))) {
      if (/^(?:libcangjie-runtime\.dll\.a|cjstartdllentry\.o|cjpgo\.o|discard_eh_frame\.lds)$/.test(name))
        files.add(path.join(base, name));
    }
  }
  for (const file of files) {
    ensureDir(path.dirname(path.join(dir, file)));
    copyTree(path.join(sdk, file), path.join(dir, file));
  }
  const headers = path.join(sdk, 'runtime/include');
  if (fs.existsSync(headers)) copyTree(headers, path.join(dir, 'include'));
}
