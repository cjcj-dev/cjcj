import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { ALL_PLATFORMS, DEFAULT_SEED_RELEASE, RELEASE_SEEDS } from '../../build/ci/config.mjs';
import { RELEASE_SEED_ARCHIVE as ARTIFACTS_RELEASE_SEED, SDK_ARCHIVES, stageSeedRuntime, unpackSdk } from '../../build/ci/artifacts.mjs';
import {
  RELEASE_SEED_ARCHIVE, SEED_SDK_ARTIFACT_PREFIX, checksumFor, compareVersions, defaultSeedVersion,
  fetchReleaseSeed, parseSeedVersion, seedReleaseAssets, seedLlvmIncompatibility, seedLlvmMajor, seedReleaseAvailable, seedReleaseTag, seedReleaseUrl,
  TARGET_LLVM_MAJOR,
} from '../../build/ci/release-seed.mjs';
import { OUTPUT_KEYS, computeReleasePlan, formatGithubOutputs, resolveReleasePlan } from '../../build/release-plan.mjs';

const tmp = (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-release-seed-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
};
const sha = (data) => crypto.createHash('sha256').update(data).digest('hex');
const SEED_PLATFORMS = RELEASE_SEEDS.map((name) => name.replace(/^host-sdk-/, '')).sort();

test('seed versions parse strictly and compare by semver precedence', () => {
  assert.equal(parseSeedVersion(''), '');
  assert.equal(parseSeedVersion(' v0.0.4 '), '0.0.4');
  assert.equal(parseSeedVersion('1.2.3-rc.1'), '1.2.3-rc.1');
  for (const bad of ['latest', '0.2', 'v', '1.2.3.4', '../0.0.4', '0.0.4 ']) {
    if (bad.trim() === '0.0.4') continue;
    assert.throws(() => parseSeedVersion(bad), /invalid seed_version/);
  }
  assert.equal(compareVersions('0.0.4', '0.0.5'), -1);
  assert.equal(compareVersions('0.0.10', '0.0.9'), 1);
  assert.equal(compareVersions('0.1.0-rc.1', '0.1.0'), -1);
  assert.equal(compareVersions('0.0.11-rc.10', '0.0.11-rc.2'), 1);
  assert.equal(compareVersions('0.0.11-rc.2', '0.0.11-rc.10'), -1);
  assert.equal(compareVersions('0.0.11-1', '0.0.11-alpha'), -1);
  assert.equal(compareVersions('0.0.11-alpha', '0.0.11-alpha.1'), -1);
  assert.equal(compareVersions('0.0.4', '0.0.4'), 0);
  assert.equal(seedReleaseTag('0.0.4'), 'v0.0.4');
});

test('the default seed pin only applies to strictly newer versions', () => {
  assert.equal(DEFAULT_SEED_RELEASE.version, '0.0.7');
  assert.equal(seedLlvmIncompatibility(DEFAULT_SEED_RELEASE.version), '');
  assert.equal(DEFAULT_SEED_RELEASE.repo, 'cjcj-dev/cjcj');
  assert.equal(defaultSeedVersion('0.0.8'), '0.0.7');
  assert.equal(defaultSeedVersion('0.0.7'), '', 'never seed a release from itself');
  assert.equal(defaultSeedVersion('0.0.5'), '');
  assert.equal(defaultSeedVersion('0.0.5', '0.0.4'), '0.0.4');
  assert.equal(defaultSeedVersion('0.1.0', '0.0.4'), '0.0.4');
  assert.equal(defaultSeedVersion('0.0.4', '0.0.4'), '', 'never seed a release from itself');
  assert.equal(defaultSeedVersion('0.0.1', '0.0.4'), '');
  assert.equal(defaultSeedVersion('', '0.0.4'), '');
  assert.equal(defaultSeedVersion('garbage', '0.0.4'), '');
});

test('seed assets use the published archive and checksum names for every seed host', () => {
  assert.deepEqual(SEED_PLATFORMS, ['linux-aarch64', 'linux-x64']);
  for (const platform of SEED_PLATFORMS) {
    const { archive, checksums } = seedReleaseAssets('v0.0.4', platform);
    assert.equal(archive, `cjcj-0.0.4-${platform}.tar.gz`);
    assert.deepEqual(checksums, [`${archive}.sha256`]);
  }
  assert.equal(seedReleaseAssets('0.0.4', 'windows-x64').archive, 'cjcj-0.0.4-windows-x64.zip');
  assert.throws(() => seedReleaseAssets('0.0.4', 'android-aarch64'), /no published host SDK/);
  assert.equal(
    seedReleaseUrl({ version: '0.0.4', name: 'cjcj-0.0.4-linux-x64.tar.gz' }),
    'https://github.com/cjcj-dev/cjcj/releases/download/v0.0.4/cjcj-0.0.4-linux-x64.tar.gz',
  );
  assert.throws(() => seedReleaseUrl({ repo: 'evil/../x y', version: '0.0.4', name: 'a' }), /invalid seed release repo/);
});

test('checksumFor parses sha256sum lines strictly, including the file name', () => {
  const hash = 'a'.repeat(64);
  assert.equal(checksumFor(`${hash}  x.tar.gz\n`, 'x.tar.gz'), hash);
  assert.equal(checksumFor(`${hash} *x.tar.gz\r\n`, 'x.tar.gz'), hash);
  assert.throws(() => checksumFor(`${hash}  y.tar.gz\n`, 'x.tar.gz'), /no entry for x\.tar\.gz/);
  assert.throws(() => checksumFor(`${hash}  x.tar.gz.evil\n`, 'x.tar.gz'), /no entry/);
  assert.throws(() => checksumFor('not a checksum\n', 'x.tar.gz'), /malformed/);
  assert.throws(() => checksumFor(`${hash.toUpperCase()}  x.tar.gz\n`, 'x.tar.gz'), /malformed/);
  assert.throws(() => checksumFor(`${hash}  x.tar.gz\n${'b'.repeat(64)}  x.tar.gz\n`, 'x.tar.gz'), /conflicting/);
  assert.throws(() => checksumFor('', 'x.tar.gz'), /no entry/);
});

function fakeRelease(files) {
  const urls = [];
  const download = async (url, dest) => {
    urls.push(url);
    const name = url.split('/').pop();
    if (!(name in files)) throw Error(`404 ${name}`);
    fs.writeFileSync(dest, files[name]);
    return dest;
  };
  return { urls, download };
}

function publishedFiles(version, platforms, mutate = {}) {
  const files = {};
  for (const platform of platforms) {
    const { archive, checksums } = seedReleaseAssets(version, platform);
    const body = `sdk ${platform}`;
    files[archive] = body;
    for (const name of checksums) files[name] = `${sha(body)}  ${archive}\n`;
  }
  return { ...files, ...mutate };
}

test('fetchReleaseSeed downloads, verifies every checksum file and stages release-sdk.tar.gz', async (t) => {
  const out = tmp(t);
  const { urls, download } = fakeRelease(publishedFiles('0.0.4', SEED_PLATFORMS));
  const logs = [];
  const results = await fetchReleaseSeed({ version: 'v0.0.4', platforms: SEED_PLATFORMS, out, download, log: (l) => logs.push(l) });
  assert.equal(results.length, SEED_PLATFORMS.length);
  for (const { platform, path: file, sha256 } of results) {
    assert.equal(file, path.join(out, platform, RELEASE_SEED_ARCHIVE));
    assert.equal(fs.readFileSync(file, 'utf8'), `sdk ${platform}`);
    assert.equal(sha256, sha(`sdk ${platform}`));
    assert.deepEqual(fs.readdirSync(path.join(out, platform)), [RELEASE_SEED_ARCHIVE]);
  }
  assert.equal(urls.length, 2 * SEED_PLATFORMS.length);
  assert.ok(urls.every((url) => url.startsWith('https://github.com/cjcj-dev/cjcj/releases/download/v0.0.4/')));
  assert.equal(logs.length, SEED_PLATFORMS.length);
});

test('fetchReleaseSeed downloads seed archives and checksums in parallel across platforms', async (t) => {
  const out = tmp(t);
  const files = publishedFiles('0.0.5', SEED_PLATFORMS);
  let inFlight = 0;
  let maxInFlight = 0;
  const download = async (url, dest) => {
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    await new Promise((resolve) => setTimeout(resolve, 20));
    const name = url.split('/').pop();
    fs.writeFileSync(dest, files[name]);
    inFlight--;
    return dest;
  };
  const results = await fetchReleaseSeed({ version: '0.0.5', platforms: SEED_PLATFORMS, out, download });
  assert.deepEqual(results.map((r) => r.platform), SEED_PLATFORMS);
  assert.ok(maxInFlight >= SEED_PLATFORMS.length, `expected concurrent seed downloads across platforms, got maxInFlight=${maxInFlight}`);
});

test('fetchReleaseSeed fails closed on a tampered archive, wrong file name or missing checksum file', async (t) => {
  const version = '0.0.4';
  const [platform] = SEED_PLATFORMS;
  const { archive, checksums } = seedReleaseAssets(version, platform);
  const cases = [
    [{ [archive]: 'tampered' }, /sha256 mismatch/],
    [{ [checksums[0]]: `${sha(`sdk ${platform}`)}  other.tar.gz\n` }, /no entry for/],
    [{ [checksums[0]]: `${'0'.repeat(64)}  ${archive}\n` }, /sha256 mismatch/],
  ];
  for (const [mutate, error] of cases) {
    const { download } = fakeRelease(publishedFiles(version, [platform], mutate));
    await assert.rejects(fetchReleaseSeed({ version, platforms: [platform], out: tmp(t), download }), error);
  }
  const files = publishedFiles(version, [platform]);
  delete files[checksums[0]];
  await assert.rejects(
    fetchReleaseSeed({ version, platforms: [platform], out: tmp(t), download: fakeRelease(files).download }),
    /404/,
  );
  await assert.rejects(fetchReleaseSeed({ version, platforms: [], out: tmp(t), download: async () => {} }), /at least one platform/);
});

const releaseApi = (assets, { draft = false } = {}) => (args) => {
  if (args[0] === 'api' && args[1] === 'repos/cjcj-dev/cjcj/releases/tags/v0.0.4') {
    return JSON.stringify({ draft, assets: assets.map((name) => ({ name })) });
  }
  throw Error(`unexpected gh ${args.join(' ')}`);
};
const allAssets = (platforms = SEED_PLATFORMS) =>
  platforms.flatMap((p) => { const { archive, checksums } = seedReleaseAssets('0.0.4', p); return [archive, ...checksums]; });

test('seedReleaseAvailable requires a published release with every seed archive and checksum', () => {
  assert.deepEqual(seedReleaseAvailable({ version: '0.0.4', platforms: SEED_PLATFORMS, gh: releaseApi(allAssets()) }), { ok: true, reason: '' });
  assert.match(seedReleaseAvailable({ version: '0.0.4', platforms: SEED_PLATFORMS, gh: releaseApi(allAssets(), { draft: true }) }).reason, /draft/);
  assert.match(seedReleaseAvailable({ version: '0.0.4', platforms: SEED_PLATFORMS, gh: releaseApi(allAssets().slice(1)) }).reason, /missing cjcj-0\.0\.4-linux-aarch64\.tar\.gz/);
  assert.match(seedReleaseAvailable({ version: '0.0.4', platforms: SEED_PLATFORMS, gh: () => { throw Error('404'); } }).reason, /not found/);
});

const SEED_INPUTS = { version: '0.0.5', seedVersion: '0.0.4', prepareRunId: '100' };

test('a release seed skips stage2 on all five hosts and feeds current-run seed-sdk-* artifacts to core', () => {
  const plan = computeReleasePlan(SEED_INPUTS);
  assert.equal(plan.bootstrap_mode, 'seed');
  assert.equal(plan.seed_version, '0.0.4');
  assert.equal(plan.seed_run_id, '');
  assert.deepEqual(plan.seed_release_platforms, SEED_PLATFORMS);
  assert.equal(plan.run_stage2, false);
  assert.deepEqual(plan.stage2_matrix.include, []);
  assert.deepEqual(plan.core_matrix.include.map((h) => h.platform).sort(), ALL_PLATFORMS.filter((p) => p !== 'darwin-x64').sort());
  assert.equal(plan.run_darwin_x64, true);
  assert.equal(plan.core_input_artifact_prefix, SEED_SDK_ARTIFACT_PREFIX);
  assert.equal(plan.core_input_run_id, '');
  assert.equal(plan.linux_sdk_artifact, 'seed-sdk-linux-x64');
  assert.equal(plan.linux_sdk_run_id, '');
  assert.equal(plan.incremental, false);
  for (const names of Object.values(plan.required_artifacts))
    assert.ok(names.every((name) => !name.startsWith('seed-sdk-') && !name.startsWith('host-sdk-')), names.join(','));
  assert.equal(plan.package_matrix.include.length > 0, true);
});

test('platform subsets fetch only the seeds their core hosts need', () => {
  assert.deepEqual(computeReleasePlan({ ...SEED_INPUTS, platforms: 'windows-x64' }).seed_release_platforms, ['linux-x64']);
  assert.deepEqual(computeReleasePlan({ ...SEED_INPUTS, platforms: 'darwin-x64' }).seed_release_platforms, ['linux-x64']);
  assert.deepEqual(computeReleasePlan({ ...SEED_INPUTS, platforms: 'linux-aarch64' }).seed_release_platforms, ['linux-aarch64']);
});

test('full, incremental, fast and explicit seed_run_id plans ignore seed_version', () => {
  const strip = ({ seed_version, seed_release_platforms, ...rest }) => rest;
  for (const inputs of [
    { prepareRunId: '100', bootstrap: 'full' },
    { prepareRunId: '100', bootstrap: 'incremental', ciRunId: '55' },
    { prepareRunId: '100', mode: 'fast', bootstrap: 'seed', resume: 'seed=77' },
    { prepareRunId: '100', seedRunId: '90' },
    { prepareRunId: '100', resume: 'stage2=12' },
  ]) {
    const without = computeReleasePlan({ ...inputs, version: '0.0.5' });
    const withSeed = computeReleasePlan({ ...inputs, version: '0.0.5', seedVersion: '0.0.4' });
    assert.deepEqual(withSeed, without, JSON.stringify(inputs));
    assert.equal(withSeed.seed_version, '');
    assert.deepEqual(strip(withSeed), strip(without));
  }
  assert.equal(computeReleasePlan({ prepareRunId: '100', seedRunId: '90', version: '0.0.5', seedVersion: '0.0.4' }).seed_run_id, '90');
});

test('a release seed must predate the version being built and be well-formed', () => {
  assert.throws(() => computeReleasePlan({ ...SEED_INPUTS, seedVersion: '0.0.5' }), /must be older than version/);
  assert.throws(() => computeReleasePlan({ ...SEED_INPUTS, seedVersion: '0.1.0' }), /must be older/);
  assert.throws(() => computeReleasePlan({ ...SEED_INPUTS, seedVersion: 'latest' }), /invalid seed_version/);
  for (const mode of ['publish-release', 'publish-prerelease']) {
    const plan = computeReleasePlan({ ...SEED_INPUTS, mode });
    assert.equal(plan.seed_version, '0.0.4', `${mode} may bootstrap from a checksum-verified release`);
    assert.equal(plan.run_stage2, false);
  }
});

test('release seed outputs are emitted only after the planner verified the release', () => {
  assert.ok(OUTPUT_KEYS.includes('seed_version') && OUTPUT_KEYS.includes('seed_release_platforms'));
  const plan = computeReleasePlan(SEED_INPUTS);
  assert.throws(() => formatGithubOutputs({ ...plan, seed: null }), /unverified release seed/);
  assert.throws(() => formatGithubOutputs({ ...plan, seed: { source: 'release', version: '0.0.1', runId: '' } }), /unverified/);
  const out = formatGithubOutputs({ ...plan, seed: { source: 'release', version: '0.0.4', tag: 'v0.0.4', runId: '' } });
  assert.match(out, /^seed_version=0\.0\.4$/m);
  assert.match(out, /^seed_release_platforms=\["linux-aarch64","linux-x64"\]$/m);
  assert.match(out, /^core_input_artifact_prefix=seed-sdk-$/m);
  assert.match(out, /^seed_run_id=$/m);
});

const ghFor = ({ release = true } = {}) => (args) => {
  const joined = args.join(' ');
  if (joined === 'api repos/cjcj-dev/cjcj/releases/tags/v0.0.4') {
    if (!release) throw Error('HTTP 404');
    return JSON.stringify({ draft: false, assets: allAssets().map((name) => ({ name })) });
  }
  if (/actions\/runs\/100$/.test(joined)) {
    return JSON.stringify({ id: 100, path: '.github/workflows/prepare.yml', conclusion: 'success', head_branch: 'master', head_sha: 'f'.repeat(40), display_title: 'Prepare' });
  }
  if (/actions\/runs\/100\/artifacts/.test(joined)) {
    return [...ALL_PLATFORMS.map((p) => `native-base-${p}`), 'runtime-tests-linux-x64', 'runtime-tests-linux-aarch64'].join('\n');
  }
  if (/actions\/runs\/100\/jobs/.test(joined)) return '';
  if (/actions\/workflows\/release\.yml\/runs/.test(joined) || /actions\/runs\?/.test(joined)) return '';
  throw Error(`unexpected gh ${joined}`);
};

test('resolveReleasePlan verifies the release seed and never looks up a seed run', () => {
  const calls = [];
  const gh = (args) => { calls.push(args.join(' ')); return ghFor()(args); };
  const logs = [];
  const plan = resolveReleasePlan({ ...SEED_INPUTS, seedVersionExplicit: true }, { repo: 'cjcj-dev/cjcj', gh, log: (l) => logs.push(l) });
  assert.deepEqual(plan.seed, { source: 'release', version: '0.0.4', tag: 'v0.0.4', runId: '' });
  assert.equal(plan.bootstrap_mode, 'seed');
  assert.ok(!calls.some((call) => /workflows\/release\.yml/.test(call)), calls.join('\n'));
  assert.ok(logs.some((line) => /seed_version=0\.0\.4/.test(line)));
  assert.match(formatGithubOutputs(plan), /^seed_version=0\.0\.4$/m);
});

test('an explicit but unpublished seed_version fails; the default pin falls back to the run-seed chain', () => {
  const gh = ghFor({ release: false });
  assert.throws(
    () => resolveReleasePlan({ ...SEED_INPUTS, seedVersionExplicit: true }, { repo: 'cjcj-dev/cjcj', gh }),
    /seed_version 0\.0\.4 is unusable: release v0\.0\.4 not found/,
  );
  const logs = [];
  let plan;
  try {
    plan = resolveReleasePlan({ ...SEED_INPUTS }, { repo: 'cjcj-dev/cjcj', gh, pinsText: '{}', log: (l) => logs.push(l) });
  } catch (error) {
    // The fake API has no Release runs; reaching the run-seed resolver proves the fallback.
    assert.doesNotMatch(String(error), /seed_version/);
  }
  assert.ok(logs.some((line) => /Default seed release unusable/.test(line)), logs.join('\n'));
  if (plan) assert.equal(plan.seed_version, '');
});

test('unpack-sdk treats the release seed as a packaged, ref-less SDK even under --match-base', (t) => {
  assert.equal(ARTIFACTS_RELEASE_SEED, RELEASE_SEED_ARCHIVE);
  assert.ok(SDK_ARCHIVES.includes(RELEASE_SEED_ARCHIVE));
  const work = tmp(t);
  const src = path.join(work, 'src', 'cangjie', 'bin');
  fs.mkdirSync(src, { recursive: true });
  fs.writeFileSync(path.join(src, 'cjc'), 'cjc');
  const archive = path.join(work, RELEASE_SEED_ARCHIVE);
  const tar = (args) => { const r = require_spawn('tar', args); assert.equal(r.status, 0, String(r.stderr)); };
  tar(['-czf', archive, '-C', path.join(work, 'src'), 'cangjie']);
  const dir = path.join(work, 'sdk');
  const result = unpackSdk({ archives: ['stage2.tar', archive], dir, verify: 'required', matchBase: path.join(work, 'missing-base') });
  assert.equal(result.seeded, true);
  assert.equal(result.refs, '');
  assert.equal(fs.readFileSync(path.join(dir, 'bin', 'cjc'), 'utf8'), 'cjc');
  assert.equal(fs.existsSync(archive), false);
});

import { spawnSync as require_spawn } from 'node:child_process';

test('release.yml fetches, verifies and uploads seed-sdk-* in the plan job; release-host-sdk accepts them', () => {
  const release = fs.readFileSync(path.join(repo, '.github/workflows/release.yml'), 'utf8');
  const host = fs.readFileSync(path.join(repo, '.github/workflows/release-host-sdk.yml'), 'utf8');
  assert.match(release, /node build\/ci\.mjs fetch-release-seed --version "\$SEED_VERSION" --platforms "\$SEED_PLATFORMS" --out "\$RUNNER_TEMP\/seed-sdk"/);
  for (const platform of SEED_PLATFORMS) {
    assert.match(release, new RegExp(`name: seed-sdk-${platform}\\n\\s+path: \\$\\{\\{ runner\\.temp \\}\\}/seed-sdk/${platform}/release-sdk\\.tar\\.gz`));
  }
  assert.match(release, /seed_version: \$\{\{ steps\.plan\.outputs\.seed_version \}\}/);
  assert.match(release, /INPUT_SEED_VERSION: \$\{\{ vars\.CJCJ_SEED_VERSION \}\}/);
  // stdlib cache identity and the shared stage 2/seed SDK unpack step.
  assert.equal((host.match(/release-sdk\.tar\.gz/g) || []).length, 2);
});

test('the seed LLVM major guard follows the pinned LLVM and rejects releases before 0.0.4', () => {
  const pins = JSON.parse(fs.readFileSync(path.join(repo, 'build/pins.json'), 'utf8'));
  assert.equal(TARGET_LLVM_MAJOR, pins.crossSdks.wasiSysroot.llvmMajor);
  assert.match(fs.readFileSync(path.join(repo, 'build/compiler/pgo.mjs'), 'utf8'), new RegExp(`const LLVM_MAJOR = ${TARGET_LLVM_MAJOR}\\b`));
  for (const [version, major] of [
    ['0.0.1', 15], ['0.0.2-platformmatrix-rc1', 15], ['0.0.2', 15], ['0.0.3-rc.1', 15], ['0.0.3', 15], ['v0.0.3', 15],
    ['0.0.4-rc.1', 23], ['v0.0.4-rc.1', 23], ['0.0.4-alpha.1', 23], ['0.0.4', 23], ['0.0.5', 23], ['0.0.10', 23], ['1.0.0', 23],
  ]) {
    assert.equal(seedLlvmMajor(version), major, version);
    const reason = seedLlvmIncompatibility(version);
    if (major === TARGET_LLVM_MAJOR) assert.equal(reason, '', version);
    else assert.match(reason, /libLLVM\.so\.15 but this checkout builds LLVM 23; use a seed_version >= 0\.0\.4, a seed_run_id .* or bootstrap=full/, version);
  }
});

test('a 0.0.4 prerelease seed passes the LLVM guard but must still be published', () => {
  const calls = [];
  const gh = (args) => { calls.push(args.join(' ')); throw Error('HTTP 404'); };
  const check = seedReleaseAvailable({ version: '0.0.4-rc.1', platforms: SEED_PLATFORMS, gh });
  assert.deepEqual(check, { ok: false, reason: 'release v0.0.4-rc.1 not found in cjcj-dev/cjcj' });
  assert.deepEqual(calls, ['api repos/cjcj-dev/cjcj/releases/tags/v0.0.4-rc.1']);
  for (const version of ['0.0.4-rc.2', '0.0.4'])
    assert.equal(computeReleasePlan({ ...SEED_INPUTS, version, seedVersion: '0.0.4-rc.1' }).seed_version, '0.0.4-rc.1', version);
});

test('an LLVM-incompatible seed is rejected before any GitHub call, download or plan output', async (t) => {
  const never = () => assert.fail('must be rejected first');
  const old = { version: '0.0.3', platforms: SEED_PLATFORMS };
  const check = seedReleaseAvailable({ ...old, gh: never });
  assert.equal(check.ok, false);
  assert.match(check.reason, /libLLVM\.so\.15/);
  const out = tmp(t);
  await assert.rejects(fetchReleaseSeed({ ...old, out, download: never }), /refusing to fetch the release seed: .*libLLVM\.so\.15/);
  assert.deepEqual(fs.readdirSync(out), []);
  const plan = computeReleasePlan({ ...SEED_INPUTS, seedVersion: '0.0.3' });
  assert.throws(() => formatGithubOutputs({ ...plan, seed: { source: 'release', version: '0.0.3', tag: 'v0.0.3', runId: '' } }),
    /refusing to emit an incompatible release seed plan: .*libLLVM\.so\.15/);
});

test('an explicit LLVM-incompatible seed_version fails the plan; as the default pin it falls back to a run seed', () => {
  const calls = [], logs = [];
  const gh = (args) => { calls.push(args.join(' ')); return ghFor()(args); };
  const options = { repo: 'cjcj-dev/cjcj', gh, pinsText: '{}', log: (l) => logs.push(l) };
  const inputs = { ...SEED_INPUTS, seedVersion: '0.0.3' };
  assert.throws(() => resolveReleasePlan({ ...inputs, seedVersionExplicit: true }, options), /seed_version 0\.0\.3 is unusable: .*libLLVM\.so\.15.*bootstrap=full/);
  let plan;
  try {
    plan = resolveReleasePlan(inputs, options);
  } catch (error) {
    assert.doesNotMatch(String(error), /seed_version/);
  }
  assert.ok(logs.some((line) => /Default seed release unusable .*libLLVM\.so\.15/.test(line)), logs.join('\n'));
  if (plan) assert.equal(plan.seed_version, '');
  assert.ok(!calls.some((call) => /releases\/tags/.test(call)), calls.join('\n'));
});

test('0.0.7 seeds Stage 1 and cannot bypass the 0.0.8 runtime bootstrap', () => {
  for (const version of ['0.0.8-rc.1', '0.0.8', '0.1.0']) {
    const plan = computeReleasePlan({ ...SEED_INPUTS, version, seedVersion: '0.0.7' });
    assert.equal(plan.bootstrap_mode, 'full');
    assert.equal(plan.run_stage2, true);
    assert.equal(plan.seed_version, '');
    assert.deepEqual(plan.stage2_matrix.include.map(job => job.platform).sort(), SEED_PLATFORMS);
  }
});

test('verified Windows ZIP seed unpacks on Linux and stages only native runtime inputs', { skip: process.platform !== 'linux' }, async t => {
  const dir = tmp(t), sdk = path.join(dir, 'sdk'), dest = path.join(dir, 'base/runtime');
  const tuple = 'windows_x86_64_cjnative';
  const lib = 'lib/' + tuple + '/';
  const dll = 'runtime/' + lib + 'libcangjie-runtime.dll';
  const required = [dll, dll + '.a', 'runtime/include/Cangjie.h',
    ...['libcangjie-runtime.a', 'libcangjie-thread.a', 'libcangjie-aio.a',
      'cjstart.o', 'cjstartdllentry.o'].map(name => lib + name)];
  const excluded = [lib + 'libboundscheck-static.a', 'runtime/' + lib + 'libboundscheck.dll',
    'lib/other/cjstart.o', lib + 'libcangjie-std-core.a', 'runtime/' + lib + 'libcangjie-std-core.dll'];
  for (const rel of [...required, ...excluded]) {
    const file = path.join(dir, 'cangjie', rel);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, rel);
  }
  execFileSync('zip', ['-qr', 'sdk.zip', 'cangjie'], { cwd: dir });
  const { archive, checksums } = seedReleaseAssets('0.0.7', 'windows-x64');
  const data = fs.readFileSync(path.join(dir, 'sdk.zip'));
  const { download } = fakeRelease({ [archive]: data, [checksums[0]]: sha(data) + '  ' + archive });
  const [verified] = await fetchReleaseSeed({ version: '0.0.7', platforms: ['windows-x64'], out: dir, download });
  assert.equal(path.basename(verified.path), 'release-sdk.zip');
  assert.equal(unpackSdk({ archives: [verified.path], dir: sdk }).seeded, true);
  stageSeedRuntime({ sdk, platform: 'windows-x64', dir: dest });
  for (const rel of required)
    assert.equal(fs.readFileSync(path.join(dest, rel.replace('runtime/include/', 'include/')), 'utf8'), rel);
  for (const rel of excluded) assert.equal(fs.existsSync(path.join(dest, rel)), false, rel);
  fs.unlinkSync(path.join(sdk, lib, 'cjstart.o'));
  assert.throws(() => stageSeedRuntime({ sdk, platform: 'windows-x64', dir: dest }), /cjstart\.o/);
});
