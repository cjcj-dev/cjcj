#!/usr/bin/env node
/**
 * Release planner: turns the release.yml dispatch inputs (mode, prepare_run_id,
 * platforms, resume) into job matrices, artifact sources and the publish gate.
 *
 * Publishing builds every platform against a green CI attestation or promotes
 * the verified packages of a complete, smoke-tested Release with matching sources.
 */
import fs from 'node:fs';
import { formatOutputs, main, parseCliArgs, runCapture } from './common.mjs';
import { releaseProvenance, verifyReleaseProvenance } from './ci/release-provenance.mjs';
import { sameSource, sourceFingerprint } from './lib/source-fingerprint.mjs';
import { RELEASE_TARGETS } from './lib/platforms.mjs';
import { CI_SDK_PLATFORMS, CORE_HOSTS, CROSS_STD_BUILDS, DARWIN_X64_CORE_HOST, EXTRAS_HOSTS, NATIVE_HOSTS, RELEASE_SEEDS, packageRunner } from './ci/config.mjs';
import { RUN_ID_RE, isPlatformSubset, parseBootstrap, parsePlatforms, parseReleaseMode, parseResume } from './ci/plans.mjs';
import { SEED_SDK_ARTIFACT_PREFIX, compareVersions, defaultSeedVersion, parseSeedVersion, seedLlvmIncompatibility, seedReleaseAvailable, seedReleaseTag } from './ci/release-seed.mjs';
import { assertWorkflowRun, isOverrideRun, listRunArtifacts, listRunJobs, resolveCiAttestation, resolvePrepareRun, resolveSeedRun, runInfo, sameCompilerTree } from './ci/runs.mjs';

const PINS_FILE = new URL('./pins.json', import.meta.url);
const isDarwinPlatform = (platform) => platform.startsWith('darwin-');

/**
 * release.yml's shared cross-std steps upload one cross-std-<target> artifact per
 * matrix.targets[i] slot (consumers download them by name, possibly from another run),
 * so a job can carry at most this many targets. Keep in sync with those upload steps.
 */
export const CROSS_STD_UPLOAD_SLOTS = 3;

/**
 * One cross-std job per target, so independent targets build in parallel instead
 * of back to back in one job. Fails closed when a grouped input would exceed the
 * upload slots instead of silently dropping a target.
 * @param {ReadonlyArray<{targets: ReadonlyArray<string>, host: string}>} builds
 */
export function crossStdJobs(builds) {
  for (const { host, targets } of builds) {
    if (!targets.length)
      throw Error(`cross-std job on ${host} has 0 targets; release.yml uploads 1..${CROSS_STD_UPLOAD_SLOTS} cross-std-<target> artifacts per job`);
  }
  const jobs = builds.flatMap((build) =>
    build.targets.length === 1 ? [build] : build.targets.map((target) => ({ ...build, targets: [target] })),
  );
  for (const { host, targets } of jobs) {
    if (!targets.length || targets.length > CROSS_STD_UPLOAD_SLOTS)
      throw Error(
        `cross-std job on ${host} has ${targets.length} targets (${targets.join(', ')}); ` +
          `release.yml uploads 1..${CROSS_STD_UPLOAD_SLOTS} cross-std-<target> artifacts per job`,
      );
  }
  return jobs;
}

/**
 * @param {object} rawInputs
 * @param {string} [rawInputs.mode] verify | fast | publish-prerelease | publish-release | publish-draft | publish-draft-release
 * @param {string} [rawInputs.bootstrap] seed, incremental or full
 * @param {string} [rawInputs.seedRunId] optional prior green master Release
 * @param {string} [rawInputs.prepareRunId] 'auto' or a numeric Prepare run id
 * @param {string} [rawInputs.platforms] '' / 'all' or a CSV subset (non-publish modes only)
 * @param {string} [rawInputs.resume] CSV of seed|stage2|core|host|cross|ci=<run_id> (non-publish modes only)
 * @param {string} [rawInputs.promoteRunId] green Release run whose pkg-* artifacts to publish (publish modes only)
 */
export function computeReleasePlan(rawInputs = {}) {
  const { mode, publish, prerelease, draft } = parseReleaseMode(rawInputs.mode);
  const bootstrap = parseBootstrap(rawInputs.bootstrap, 'release');
  const incrementalBootstrap = bootstrap === 'incremental';
  const requestedSeed = String(rawInputs.seedRunId ?? '').trim();
  if (requestedSeed && !RUN_ID_RE.test(requestedSeed))
    throw Error(`invalid seed_run_id '${requestedSeed}'`);
  const prepareRunId = String(rawInputs.prepareRunId ?? '').trim() || 'auto';
  if (prepareRunId !== 'auto' && !RUN_ID_RE.test(prepareRunId)) {
    throw Error(`invalid prepare_run_id '${prepareRunId}' (expected 'auto' or a numeric run id)`);
  }

  const rawPlatforms = String(rawInputs.platforms ?? '').trim();
  const selectedPlatforms = parsePlatforms(rawPlatforms);
  const resume = parseResume(rawInputs.resume);
  const requestedCiRun = String(rawInputs.ciRunId ?? resume.ci ?? '').trim();
  if (requestedCiRun && !RUN_ID_RE.test(requestedCiRun))
    throw Error(`invalid ci_run_id '${requestedCiRun}'`);

  const promoteRunId = String(rawInputs.promoteRunId ?? '').trim();
  if (promoteRunId) {
    if (!RUN_ID_RE.test(promoteRunId)) throw Error(`invalid promote_run_id '${promoteRunId}' (expected a numeric run id)`);
    if (!publish) throw Error(`promote_run_id requires a publish-* mode (got mode=${mode})`);
    if (Object.keys(resume).length) throw Error('promote_run_id cannot be combined with resume');
    if (isPlatformSubset(rawPlatforms)) throw Error('promote_run_id cannot be combined with a platforms filter');
    return promotePlan(mode, promoteRunId);
  }

  if (publish) {
    if (isPlatformSubset(rawPlatforms)) throw Error(`platforms filter is forbidden in mode=${mode}`);
    const keys = Object.keys(resume);
    if (keys.length > 0) {
      throw Error(`resume is forbidden in mode=${mode} (got ${keys.join(', ')}); publishing always rebuilds every target`);
    }
    if (incrementalBootstrap) throw Error(`bootstrap=incremental is forbidden in mode=${mode}`);
  }

  // Dev resumes that already supply the compiler don't need a seed lookup.
  const resumed = Boolean(resume.stage2 || resume.core || resume.host);
  const fast = mode === 'fast';
  if (requestedSeed && (bootstrap !== 'seed' || fast || resumed))
    throw Error('seed_run_id requires bootstrap=seed without fast mode or a compiler resume');
  if (fast) {
    if (bootstrap === 'full') throw Error('mode=fast conflicts with bootstrap=full');
    if (!resume.seed) throw Error('mode=fast requires resume seed=<release run id>');
    if (resume.stage2) throw Error('resume.stage2 is forbidden in mode=fast (fast mode skips stage2)');
  } else if (resume.seed) {
    throw Error('resume.seed is only allowed in mode=fast');
  }

  // A published release seed (seed_version) replaces the run-seed lookup; an explicit
  // seed_run_id always wins, and non-seed bootstraps ignore it.
  const seedVersion = parseSeedVersion(rawInputs.seedVersion);
  // Pre-0.0.8 compilers can build Stage 1, but cannot compile the freestanding runtime.
  const legacySeed = !requestedSeed && seedVersion && rawInputs.version &&
    compareVersions(parseSeedVersion(rawInputs.version), '0.0.8-0') >= 0 && compareVersions(seedVersion, '0.0.8-0') < 0;
  const seeded = !fast && !resumed && bootstrap === 'seed' && !legacySeed;
  const bootstrapMode = fast ? 'fast' : incrementalBootstrap ? 'incremental' : seeded ? 'seed' : 'full';
  const releaseSeeded = seeded && !requestedSeed && Boolean(seedVersion);
  if (releaseSeeded && rawInputs.version && compareVersions(seedVersion, parseSeedVersion(rawInputs.version)) >= 0)
    throw Error(`seed_version ${seedVersion} must be older than version ${rawInputs.version}`);
  const seedRunId = seeded ? (releaseSeeded ? '' : requestedSeed || 'auto') : resume.seed || '';
  const seedArtifactPrefix = releaseSeeded ? SEED_SDK_ARTIFACT_PREFIX : 'host-sdk-';
  const incrementalCiRunId = incrementalBootstrap ? requestedCiRun : '';
  const reuse = { stage2: resume.stage2, core: resume.core, host: resume.host, cross: resume.cross };
  for (const key of Object.keys(reuse)) if (!reuse[key]) delete reuse[key];

  const prepareArtifacts = new Set();
  const selectedSet = new Set(selectedPlatforms);
  const nativeSelected = EXTRAS_HOSTS.filter((host) => selectedSet.has(host.platform));
  const wantDarwinX64 = selectedSet.has('darwin-x64');

  // Determine which cross-std targets to build in this run.
  const crossBuilds = reuse.cross
    ? []
    : crossStdJobs(CROSS_STD_BUILDS.filter(({ release_host }) => selectedSet.has(release_host)));
  const crossBuiltSet = new Set(crossBuilds.flatMap(({ targets }) => targets));

  // Determine which native hosts need extras (producing host-sdk + cross-std-{linux,windows}-x64).
  const extrasHosts = reuse.host ? [] : nativeSelected;
  const extrasBuiltSet = new Set(extrasHosts.map((host) => host.platform));

  // Determine which native hosts need core (final-std + stage3).
  const coreHostNames = new Set(
    reuse.core || reuse.host ? [] : extrasHosts.map((host) => host.platform),
  );
  // Seed, fast, incremental and Prepare-SDK runs compile the cross stds with this run's stage 3
  // (its .host refs match the native base). iOS uses the linux-x64 one, so a darwin-only subset
  // pulls in that core too. A cold full bootstrap, or a resume, already has a matching SDK.
  const crossFromCore =
    fast || seeded || incrementalBootstrap ||
    Boolean(rawInputs.prepareCiSdks?.length || rawInputs.prepareHostCores?.length);
  if (crossFromCore && !reuse.stage2 && !reuse.core && !reuse.host)
    for (const { host } of crossBuilds) coreHostNames.add(host);
  // darwin-x64 is split like the native hosts: host-sdk-darwin-x64 builds only the Intel core
  // (final std + stage 3) and host-sdk-extras-darwin-x64 adds stdx and tools. resume=core
  // reuses a previous Intel core and only rebuilds the extras.
  const runDarwinX64 = wantDarwinX64 && !reuse.core && !reuse.host;
  const runExtrasDarwinX64 = wantDarwinX64 && !reuse.host;
  const prepareHostCores = new Set(
    publish || fast || resumed ? [] : CI_SDK_PLATFORMS.filter(
      (platform) => coreHostNames.has(platform) && rawInputs.prepareHostCores?.includes(platform),
    ),
  );
  const coreHosts = CORE_HOSTS.filter((host) => coreHostNames.has(host.platform) && !prepareHostCores.has(host.platform));

  // Compiler SDKs this run takes as input: core seeds, plus the Linux SDK that cross-compiles Darwin.
  const darwinCoreHosts = [
    ...coreHosts.filter((host) => isDarwinPlatform(host.platform)),
    ...(runDarwinX64 ? [DARWIN_X64_CORE_HOST] : []),
  ];
  const runDarwinExtras = runExtrasDarwinX64 || extrasHosts.some((host) => isDarwinPlatform(host.platform));
  const needsLinuxSdk = darwinCoreHosts.length > 0 || runDarwinExtras;
  const coreSeedPlatforms = new Set([
    ...coreHosts.map((host) => host.seed_platform),
    ...(needsLinuxSdk ? [DARWIN_X64_CORE_HOST.seed_platform] : []),
  ]);
  const incrementalCiSdks = incrementalBootstrap
    ? [...new Set((rawInputs.incrementalCiSdks ?? CI_SDK_PLATFORMS)
      .filter((platform) => CI_SDK_PLATFORMS.includes(platform) && coreSeedPlatforms.has(platform)))].sort()
    : [];
  const prepareCiSdks =
    bootstrapMode === 'full' && !reuse.stage2 && !reuse.core && !reuse.host
      ? [...new Set((rawInputs.prepareCiSdks ?? []).filter((p) => CI_SDK_PLATFORMS.includes(p) && coreSeedPlatforms.has(p)))].sort()
      : [];
  const prepareCiSdkSet = new Set(prepareCiSdks);
  const prepareStage2 = new Set(bootstrapMode === 'full' && !resumed
    ? CI_SDK_PLATFORMS.filter(p => rawInputs.prepareStage2?.includes(p) &&
        (coreSeedPlatforms.has(p) || crossBuilds.some(build => build.host === p)))
    : []);

  const stage2Prefix = reuse.stage2 === prepareRunId ? 'prepare-stage2-' : 'stage2-sdk-';
  let crossStage2ArtifactPrefix = crossFromCore ? 'host-sdk-core-' : stage2Prefix;
  let crossStage2RunId = '';
  if (crossBuilds.length > 0) {
    if (crossBuilds.every(({ host }) => prepareStage2.has(host))) {
      crossStage2ArtifactPrefix = 'prepare-stage2-';
      crossStage2RunId = prepareRunId;
    } else if (reuse.stage2) {
      crossStage2ArtifactPrefix = stage2Prefix;
      crossStage2RunId = reuse.stage2;
    } else if (reuse.core) {
      crossStage2ArtifactPrefix = 'host-sdk-core-';
      crossStage2RunId = reuse.core;
    } else if (reuse.host) {
      crossStage2ArtifactPrefix = 'host-sdk-';
      crossStage2RunId = reuse.host;
    }
  }
  // Linux SDK whose cjc cross-compiles Darwin: the final std and stage 3 of both Darwin cores and
  // both Darwin extras. Same choice as sdk_artifact/sdk_run_id of the core matrices in release.yml.
  let linuxSdk = ['', ''];
  if (needsLinuxSdk) {
    if (fast) linuxSdk = ['host-sdk-linux-x64', seedRunId];
    else if (incrementalCiSdks.includes('linux-x64')) linuxSdk = ['ci-sdk-linux-x64', incrementalCiRunId];
    else if (reuse.stage2) linuxSdk = [stage2Prefix + 'linux-x64', reuse.stage2];
    else if (reuse.core) linuxSdk = ['host-sdk-core-linux-x64', reuse.core];
    else if (seeded) linuxSdk = [`${seedArtifactPrefix}linux-x64`, seedRunId];
    else if (prepareStage2.has('linux-x64')) linuxSdk = ['prepare-stage2-linux-x64', prepareRunId];
    else if (prepareCiSdkSet.has('linux-x64')) linuxSdk = ['ci-sdk-linux-x64', prepareRunId];
    else linuxSdk = ['stage2-sdk-linux-x64', ''];
  }
  const [linuxSdkArtifact, linuxSdkRunId] = linuxSdk;
  const crossNeedsCore = crossBuilds.length > 0 && !crossStage2RunId && crossStage2ArtifactPrefix === 'host-sdk-core-';

  // Determine which native hosts need stage2 (full mode only, when a current-run consumer needs stage2-sdk-*).
  // Windows, Darwin and iOS are cross-compiled from linux-x64 stage2, so stage2 only runs on Linux.
  // Platforms already satisfied by exact-commit Prepare ci-sdk-* artifacts skip redundant stage2.
  const stage2HostNames = new Set();
  if ((bootstrapMode === 'full' || bootstrapMode === 'incremental') && !reuse.stage2) {
    if (!reuse.core && !reuse.host) {
      for (const host of coreHosts) {
        if (bootstrapMode === 'incremental') {
          if (!incrementalCiSdks.includes(host.seed_platform)) stage2HostNames.add(host.seed_platform);
        } else if (!prepareStage2.has(host.seed_platform) && !prepareCiSdkSet.has(host.seed_platform)) stage2HostNames.add(host.seed_platform);
      }
    }
    if (linuxSdkArtifact === 'stage2-sdk-linux-x64' && !linuxSdkRunId) stage2HostNames.add('linux-x64');
    if (
      crossBuilds.length > 0 &&
      crossStage2RunId === '' &&
      crossStage2ArtifactPrefix === 'stage2-sdk-'
    ) {
      for (const { host } of crossBuilds) stage2HostNames.add(host);
    }
  }
  const stage2Hosts = NATIVE_HOSTS.filter((host) => stage2HostNames.has(host.platform));

  // Resolve where each cross overlay comes from for packaging.
  // Empty string "" means produced by the current workflow run.
  const overlaySource = (target) => {
    if (target === 'windows-x64') {
      if (coreHostNames.has(target)) return '';
      if (reuse.core) return reuse.core;
      if (reuse.host) return reuse.host;
      if (reuse.cross) return reuse.cross;
      if (fast) return seedRunId;
      return null;
    }
    if (target === 'linux-x64') {
      if (extrasBuiltSet.has(target)) return '';
      if (reuse.host) return reuse.host;
      if (reuse.cross) return reuse.cross;
      if (fast) return seedRunId;
      return null;
    }
    if (crossBuiltSet.has(target)) return '';
    if (reuse.cross) return reuse.cross;
    if (fast) return seedRunId;
    return null;
  };

  const crossRunIds = {};
  const packageTargets = [];
  for (const target of RELEASE_TARGETS) {
    if (!selectedSet.has(target.host)) continue;
    const resolved = [];
    let ok = true;
    for (const dep of target.cross) {
      const src = overlaySource(dep);
      if (src === null) {
        ok = false;
        break;
      }
      resolved.push([dep, src]);
    }
    if (ok) {
      for (const [dep, src] of resolved) crossRunIds[dep] = src;
      packageTargets.push({ ...target, runner: packageRunner(target) });
    }
  }

  if (publish && packageTargets.length !== RELEASE_TARGETS.length) {
    throw Error(
      `mode=${mode} requires all ${RELEASE_TARGETS.length} release targets, got ${packageTargets.length}`,
    );
  }

  // Track artifacts produced by this run and verify every consumer has a real producer (fail-closed invariant).
  const producedThisRun = new Set();
  for (const host of stage2Hosts) producedThisRun.add(`stage2-sdk-${host.platform}`);
  for (const host of coreHosts) {
    producedThisRun.add(`host-sdk-core-${host.platform}`);
    if (host.platform === 'windows-x64') producedThisRun.add('cross-std-windows-x64');
  }
  for (const host of extrasHosts) {
    producedThisRun.add(`host-sdk-${host.platform}`);
    if (host.platform === 'linux-x64') producedThisRun.add('cross-std-linux-x64');
  }
  if (runDarwinX64) producedThisRun.add('host-sdk-core-darwin-x64');
  if (runExtrasDarwinX64) producedThisRun.add('host-sdk-darwin-x64');
  // Release seeds are fetched + checksum-verified by the plan job and re-uploaded in this run.
  const seedReleasePlatforms = releaseSeeded
    ? [...coreSeedPlatforms].sort()
    : [];
  for (const platform of seedReleasePlatforms) producedThisRun.add(`${SEED_SDK_ARTIFACT_PREFIX}${platform}`);
  for (const target of crossBuiltSet) producedThisRun.add(`cross-std-${target}`);

  const requiredArtifacts = new Map();
  const requireInput = (runId, name, consumer) => {
    if (!runId) {
      if (incrementalBootstrap && name.startsWith('ci-sdk-')) return;
      if (!producedThisRun.has(name)) {
        throw Error(
          `plan invariant violated: ${consumer} requires current-run artifact '${name}' which is not produced`,
        );
      }
      return;
    }
    if (!requiredArtifacts.has(runId)) requiredArtifacts.set(runId, new Set());
    requiredArtifacts.get(runId).add(name);
  };
  // Prepare artifacts are tracked separately so 'auto' can be resolved against them.
  const requirePrepare = (name, consumer) => {
    prepareArtifacts.add(name);
    if (prepareRunId !== 'auto') requireInput(prepareRunId, name, consumer);
  };
  const requireCore = (platform, consumer) => {
    const name = `host-sdk-core-${platform}`;
    if (prepareHostCores.has(platform)) requirePrepare(name, consumer);
    else requireInput(reuse.core || '', name, consumer);
  };

  // Native bases & runtime tests needed from prepare_run_id
  const preparePlatforms = new Set([
    ...stage2Hosts.map((host) => host.platform),
    ...coreHosts.map((host) => host.platform),
    // Seed, fast and incremental compilers get this run's native base staged on top.
    ...(seeded || fast || incrementalBootstrap ? coreSeedPlatforms : []),
    ...extrasHosts.map((host) => host.platform),
    ...(runExtrasDarwinX64 ? ['darwin-x64'] : []),
  ]);
  for (const platform of preparePlatforms)
    requirePrepare(`native-base-${platform}`, 'prepare');
  for (const target of packageTargets) {
    if (target.host === 'linux-x64' || target.host === 'linux-aarch64') {
      requirePrepare(`runtime-tests-${target.host}`, `package(${target.key})`);
    }
  }

  const coreInputArtifactPrefix = incrementalBootstrap ? 'ci-sdk-' : fast ? 'host-sdk-' : seeded ? seedArtifactPrefix : stage2Prefix;
  const coreInputRunId = incrementalBootstrap ? incrementalCiRunId : fast || seeded ? seedRunId : reuse.stage2 || '';
  const usedPrepareCiSdks = new Set();
  for (const platform of prepareStage2) requirePrepare(`prepare-stage2-${platform}`, 'stage 2');
  for (const host of coreHosts) {
    if (prepareStage2.has(host.seed_platform)) continue;
    if (prepareCiSdkSet.has(host.seed_platform)) {
      usedPrepareCiSdks.add(host.seed_platform);
      requirePrepare(`ci-sdk-${host.seed_platform}`, `host-sdk-core(${host.platform})`);
    } else if (incrementalBootstrap && !incrementalCiSdks.includes(host.seed_platform)) {
      requireInput('', `stage2-sdk-${host.seed_platform}`, `host-sdk-core(${host.platform})`);
    } else {
      requireInput(
        coreInputRunId,
        `${coreInputArtifactPrefix}${host.seed_platform}`,
        `host-sdk-core(${host.platform})`,
      );
    }
  }
  for (const host of extrasHosts) {
    requireCore(host.platform, `host-sdk-extras(${host.platform})`);
  }
  if (runExtrasDarwinX64)
    requireInput(reuse.core || '', 'host-sdk-core-darwin-x64', 'host-sdk-extras-darwin-x64');
  if (needsLinuxSdk) {
    const consumer = 'darwin cross-build';
    if (prepareCiSdkSet.has('linux-x64')) {
      usedPrepareCiSdks.add('linux-x64');
      requirePrepare(linuxSdkArtifact, consumer);
    } else requireInput(linuxSdkRunId, linuxSdkArtifact, consumer);
  }
  for (const { host, targets } of crossBuilds) {
    const consumer = `cross-std(${targets.join(', ')})`;
    if (crossNeedsCore) requireCore(host, consumer);
    else requireInput(crossStage2RunId, `${crossStage2ArtifactPrefix}${host}`, consumer);
  }
  for (const target of packageTargets) {
    requireInput(reuse.host || '', `host-sdk-${target.host}`, `package(${target.key})`);
    for (const dep of target.cross) {
      requireInput(crossRunIds[dep], `cross-std-${dep}`, `package(${target.key})`);
    }
  }

  const coreDarwinHosts = coreHosts.filter((host) => isDarwinPlatform(host.platform));
  const extrasDarwinHosts = extrasHosts.filter((host) => isDarwinPlatform(host.platform));
  const coreHostSet = new Set(coreHosts.map((host) => host.platform));
  const crossLinuxBuilds = crossBuilds.filter(({ release_host }) => !isDarwinPlatform(release_host));
  const crossDarwinBuilds = crossBuilds.filter(({ release_host }) => isDarwinPlatform(release_host));
  const packageWindowsNativeTargets = packageFamily(packageTargets, 'windows_native');
  const packageWindowsCrossTargets = packageFamily(packageTargets, 'windows_cross');
  const packageLinuxX64Targets = packageFamily(packageTargets, 'linux_x64');
  const packageLinuxAarch64Targets = packageFamily(packageTargets, 'linux_aarch64');
  const packageDarwinTargets = packageFamily(packageTargets, 'darwin');
  const packageDarwinX64Targets = packageFamily(packageTargets, 'darwin_x64');
  const packageDarwinLegRows = packageDarwinLegs(packageDarwinTargets);
  const packageDarwinNative = packageDarwinLegRows.filter((leg) => leg.cross.length === 0);
  const packageDarwinCross = packageDarwinLegRows.filter((leg) => leg.cross.length > 0);
  const runSmokeDarwinArm64 = packageDarwinNative.length > 0 || packageDarwinCross.length > 0;
  const runSmokeDarwinX64 = packageDarwinX64Targets.length > 0;
  const runPackageDarwin = runSmokeDarwinArm64 || runSmokeDarwinX64;

  return {
    mode,
    publish_allowed: publish,
    prerelease: publish && prerelease,
    draft: publish && draft,
    bootstrap_mode: bootstrapMode,
    incremental: fast || incrementalBootstrap,
    seed: null,
    promote_run_id: '',
    prepare_run_id: prepareRunId,
    prepare_artifacts: [...prepareArtifacts].sort(),
    prepare_stage2: [...prepareStage2],
    prepare_ci_sdks: [...usedPrepareCiSdks].sort(),
    prepare_host_cores: [...prepareHostCores],
    ci_run_id: incrementalCiRunId || resume.ci || '',
    incremental_ci_run_id: incrementalCiRunId,
    incremental_ci_sdks: incrementalCiSdks,
    seed_run_id: seedRunId,
    seed_version: releaseSeeded ? seedVersion : '',
    seed_release_platforms: seedReleasePlatforms,
    stage2_run_id: reuse.stage2 || '',
    core_run_id: reuse.core || '',
    host_run_id: reuse.host || '',
    cross_run_id: reuse.cross || '',
    core_input_artifact_prefix: coreInputArtifactPrefix,
    core_input_run_id: coreInputRunId,
    linux_sdk_artifact: linuxSdkArtifact,
    linux_sdk_run_id: linuxSdkRunId,
    cross_stage2_artifact_prefix: crossStage2ArtifactPrefix,
    cross_stage2_run_id: crossStage2RunId,
    cross_needs_core: crossNeedsCore,
    run_stage2: stage2Hosts.length > 0,
    run_apple_sdks: needsLinuxSdk || crossDarwinBuilds.length > 0 || runPackageDarwin,
    run_core: coreHosts.length > 0,
    run_core_linux_x64: coreHostSet.has('linux-x64'),
    run_core_linux_aarch64: coreHostSet.has('linux-aarch64'),
    run_core_windows_x64: coreHostSet.has('windows-x64'),
    run_core_darwin: coreDarwinHosts.length > 0,
    run_extras: extrasHosts.length > 0,
    run_extras_linux_x64: extrasBuiltSet.has('linux-x64'),
    run_extras_linux_aarch64: extrasBuiltSet.has('linux-aarch64'),
    run_extras_windows_x64: extrasBuiltSet.has('windows-x64'),
    run_extras_darwin: extrasDarwinHosts.length > 0,
    run_darwin_x64: runDarwinX64,
    run_extras_darwin_x64: runExtrasDarwinX64,
    run_cross: crossBuilds.length > 0,
    run_cross_linux: crossLinuxBuilds.length > 0,
    run_cross_darwin: crossDarwinBuilds.length > 0,
    run_package: packageTargets.length > 0,
    run_package_windows_native: packageWindowsNativeTargets.length > 0,
    run_package_windows_cross: packageWindowsCrossTargets.length > 0,
    run_package_linux_x64: packageLinuxX64Targets.length > 0,
    run_package_linux_aarch64: packageLinuxAarch64Targets.length > 0,
    run_package_darwin_native: packageDarwinNative.length > 0,
    run_package_darwin: packageDarwinCross.length > 0,
    run_package_darwin_x64: packageDarwinX64Targets.length > 0,
    run_smoke_darwin: runPackageDarwin,
    run_smoke_darwin_arm64: runSmokeDarwinArm64,
    run_smoke_darwin_x64: runSmokeDarwinX64,
    stage2_matrix: { include: stage2Hosts },
    core_matrix: { include: coreHosts },
    core_darwin_matrix: { include: coreDarwinHosts },
    extras_matrix: { include: extrasHosts },
    extras_darwin_matrix: { include: extrasDarwinHosts },
    cross_matrix: { include: crossBuilds },
    cross_linux_matrix: { include: crossLinuxBuilds },
    cross_darwin_matrix: { include: crossDarwinBuilds },
    package_matrix: { include: packageTargets },
    package_windows_native_matrix: { include: packageWindowsNativeTargets },
    package_windows_cross_matrix: { include: packageWindowsCrossTargets },
    package_linux_x64_matrix: { include: packageLinuxX64Targets },
    package_linux_aarch64_matrix: { include: packageLinuxAarch64Targets },
    package_darwin_native_matrix: { include: packageDarwinNative },
    package_darwin_matrix: { include: packageDarwinCross },
    package_darwin_x64_matrix: { include: packageDarwinX64Targets },
    cross_run_ids: crossRunIds,
    required_artifacts: Object.fromEntries(
      [...requiredArtifacts.entries()].map(([id, set]) => [id, [...set].sort()]),
    ),
  };
}

/** The full publish plan with nothing left to build: every run_* flag false and every matrix empty. */
function promotePlan(mode, promoteRunId) {
  const full = computeReleasePlan({ mode, bootstrap: 'full' });
  const idle = Object.entries(full).map(([key, value]) =>
    [key, key.startsWith('run_') ? false : key.endsWith('_matrix') ? { include: [] } : value]);
  return {
    ...Object.fromEntries(idle),
    bootstrap_mode: 'promote',
    promote_run_id: promoteRunId,
    promote_verified: false,
    prepare_run_id: promoteRunId,
    prepare_artifacts: [],
    required_artifacts: {},
    cross_run_ids: {},
  };
}

// The final publish step also verifies the versioned asset set and checksums.
function assertPromotableRun({ repo, runId, mode, sha, version, api }) {
  const fail = (reason) => { throw Error(`promote_run_id run ${runId} ${reason}`); };
  const run = verifyReleaseProvenance({ repo, runId, sha, version, ...api });
  const full = computeReleasePlan({ mode, bootstrap: 'full' });
  const nonDarwinPackages = {
    'package-windows-native': full.package_windows_native_matrix.include,
    'package-windows-cross': full.package_windows_cross_matrix.include,
    'package-linux-x64': full.package_linux_x64_matrix.include,
    'package-linux-aarch64': full.package_linux_aarch64_matrix.include,
  };
  const darwinPackages = {
    'package-darwin-native': full.package_darwin_native_matrix.include,
    'package-darwin': full.package_darwin_matrix.include,
    'package-darwin-x64': full.package_darwin_x64_matrix.include,
  };
  const packages = { ...nonDarwinPackages, ...darwinPackages };
  const jobs = listRunJobs({ repo, runId, ...api });
  // GitHub names a matrix job "<job> (<value>, <value>, ...)", cut to 100 characters, and other jobs "<job>".
  const matchingJobs = (id) => jobs.filter(({ name }) => name === id || name.startsWith(`${id} (`));
  const checkJobs = (id, expected) => {
    const found = matchingJobs(id);
    const bad = found.filter(({ conclusion }) => conclusion !== 'success');
    if (bad.length) fail(`has unsuccessful jobs: ${bad.map((job) => `${job.name}: ${job.conclusion}`).join('; ')}`);
    if (found.length !== expected) fail(`has ${found.length} ${id} jobs, expected ${expected}`);
  };
  const legacyNonDarwin = matchingJobs('package-non-darwin');
  const splitNonDarwinCount = Object.keys(nonDarwinPackages).reduce((n, id) => n + matchingJobs(id).length, 0);
  if (legacyNonDarwin.length > 0 && splitNonDarwinCount === 0) {
    const expectedLegacy = Object.values(nonDarwinPackages).reduce((n, rows) => n + rows.length, 0);
    checkJobs('package-non-darwin', expectedLegacy);
  } else {
    if (legacyNonDarwin.length > 0) checkJobs('package-non-darwin', 0);
    for (const [id, rows] of Object.entries(nonDarwinPackages)) checkJobs(id, rows.length);
  }
  for (const [id, rows] of Object.entries(darwinPackages)) checkJobs(id, rows.length);
  // Linux and Windows execute --verify-relocated inside each packaging job.
  // A green job with a skipped smoke step is not evidence of a smoke test.
  for (const id of ['linux-x64', 'linux-aarch64', 'windows-x64']) {
    const smoke = 'smoke-' + id;
    if (matchingJobs(smoke).length) checkJobs(smoke, 1);
    else {
      const family = id === 'windows-x64' ? 'package-windows-native' : 'package-' + id;
      const rows = legacyNonDarwin.length ? legacyNonDarwin : matchingJobs(family);
      if (!rows.every(job => stepOk(job, 'Package and test relocated SDK'))) fail(`missing successful ${smoke} verification`);
    }
  }
  checkJobs('smoke-darwin', 0);
  for (const arch of ['arm64', 'x64']) {
    const id = 'smoke-darwin-' + arch;
    checkJobs(id, 1);
    if (!stepOk(matchingJobs(id)[0], `Test the darwin-${arch} SDK`)) fail(`missing successful ${id} verification`);
  }

  const available = listRunArtifacts({ repo, runId, ...api });
  const expected = new Set(Object.values(packages).flat().map(row => `pkg-${row.archiveKey}`));
  const missing = [...expected].filter(name => !available.has(name));
  if (missing.length) fail(`is missing non-expired artifacts: ${missing.join(', ')}`);
  // publish merges every pkg-* download into one directory.
  for (const name of available)
    if (name.startsWith('pkg-') && !expected.has(name)) fail(`has unexpected package artifact: ${name}`);
  return run;
}

const stepOk = (job, name) => (job?.steps ?? []).some((step) => step.name === name && step.conclusion === 'success');
const prepareArch = (platform) => platform === 'linux-aarch64' ? 'arm64' : 'x64';
const successfulJob = (jobs, name) => jobs?.find((job) => job.name === name && job.conclusion === 'success');
const prepareSdkJob = (jobs, platform) =>
  successfulJob(jobs, `ci-sdk-${prepareArch(platform)}`) ||
  (platform === 'linux-x64' ? successfulJob(jobs, 'ci-sdk') : undefined);
const fullPrepareBootstrap = (jobs, platform) =>
  stepOk(successfulJob(jobs, `bootstrap-${prepareArch(platform)}`), 'Select the full bootstrap compiler') ||
  stepOk(prepareSdkJob(jobs, platform), 'Build stage 2');

// Only full bootstraps carry a freshly built compiler. Seed jobs upload the
// same tar name for their internal shards, but that compiler can be older.
function verifiedPrepareStage2({ repo, prepInfo, sha, fingerprint, jobs, artifacts }) {
  if (prepInfo.event !== 'workflow_dispatch' || prepInfo.head_repository?.full_name !== repo ||
      prepInfo.status !== 'completed' || prepInfo.display_title !== 'Prepare' ||
      !sameSource(sha, prepInfo.head_sha, fingerprint)) return [];
  const expected = fingerprint(sha);
  if (!/^[a-f0-9]{64}$/.test(expected)) return [];
  return CI_SDK_PLATFORMS.filter(platform => {
    const job = successfulJob(jobs, `bootstrap-${prepareArch(platform)}`);
    return artifacts.has(`prepare-stage2-${platform}`) &&
      stepOk(job, 'Select the full bootstrap compiler') &&
      stepOk(job, `Stage 2 source_fingerprint=${expected}`);
  });
}

/**
 * Pure gate: which Prepare ci-sdk-<platform> artifacts a full-mode Release may reuse instead of
 * rebuilding stage 1, bootstrap stdlib and stage 2. Shared preconditions: green, master, no [override:].
 *   - full-bootstrap: the Prepare job built stage 2 from the official SDK and its compiler tree equals
 *     the release commit (exact SHA, or ahead of it with only docs/tests/root-Markdown changes,
 *     see sameCompilerTree). Always allowed.
 *   - same-sha-seed: only when Release itself fell back from seed to full (no Release seed exists),
 *     Prepare was auto-selected with build/pins.json identical to the checkout, ran on the EXACT release
 *     commit, and the job's packaged CI SDK passed its smoke test. An explicit bootstrap=full request
 *     never accepts a seed-built compiler.
 * @returns {{ platforms: string[], kind: 'full-bootstrap' | 'same-sha-seed' | null }}
 */
export function prepareCiSdkReuse({ prepInfo, sha, artifacts, jobs, sameTree = false, seedFallback = false, pinsMatch = false }) {
  const none = { platforms: [], kind: null };
  if (!prepInfo || !sha || prepInfo.conclusion !== 'success' || prepInfo.head_branch !== 'master' || isOverrideRun(prepInfo)) return none;
  const available = CI_SDK_PLATFORMS.filter((platform) => artifacts?.has(`ci-sdk-${platform}`) && prepareSdkJob(jobs, platform));
  if (sameTree) {
    const platforms = available.filter((platform) => fullPrepareBootstrap(jobs, platform));
    if (platforms.length) return { platforms, kind: 'full-bootstrap' };
  }
  if (seedFallback && pinsMatch && prepInfo.head_sha === sha) {
    const platforms = available.filter((platform) => stepOk(prepareSdkJob(jobs, platform), 'Package and smoke test the CI SDK'));
    if (platforms.length) return { platforms, kind: 'same-sha-seed' };
  }
  return none;
}

/**
 * Resolves every run the plan depends on against the GitHub API and returns the
 * final plan: 'auto' Prepare (pins match + all required artifacts), the CI
 * attestation (mandatory in publish modes, validated when resumed), workflow
 * identity of every resume pointer and presence of every required artifact.
 */
export function resolveReleasePlan(inputs, { repo, sha, pinsText, currentRunId, gh, fingerprint = sourceFingerprint, log = () => {} } = {}) {
  if (!repo) throw Error('GITHUB_REPOSITORY or --repo is required for API validation');
  const api = { gh, fingerprint };
  const explicitSeed = Boolean(inputs.seedRunId);
  let plan = computeReleasePlan(inputs);
  if (plan.promote_run_id) {
    const run = assertPromotableRun({ repo, runId: plan.promote_run_id, mode: plan.mode, sha, version: inputs.version, api });
    log(`promote_run_id=${plan.promote_run_id} built from ${run.head_sha}`);
    if (run.head_sha !== sha) log(`::warning::the release tag will point at ${sha}, but the promoted packages were built from ${run.head_sha}`);
    return { ...plan, promote_verified: true };
  }
  let seed = null;
  let seedFallback = false;
  let prepareReason = '';
  if (plan.bootstrap_mode === 'seed' && plan.seed_version) {
    const check = seedReleaseAvailable({
      version: plan.seed_version, platforms: plan.seed_release_platforms, gh: gh ?? ((args) => runCapture('gh', args)),
    });
    if (check.ok) {
      seed = { source: 'release', version: plan.seed_version, tag: seedReleaseTag(plan.seed_version), runId: '' };
      log(`seed_version=${plan.seed_version} (${seed.tag}: ${plan.seed_release_platforms.join(', ')})`);
    } else if (inputs.seedVersionExplicit) {
      throw Error(`seed_version ${plan.seed_version} is unusable: ${check.reason}`);
    } else {
      log(`Default seed release unusable (${check.reason}); trying a Release run seed`);
      inputs = { ...inputs, seedVersion: '' };
      plan = computeReleasePlan(inputs);
    }
  }
  if (plan.bootstrap_mode === 'seed' && !seed) {
    seed = resolveSeedRun({
      repo, workflow: 'release', currentRunId, pinsText, requiredArtifacts: RELEASE_SEEDS,
      requested: plan.seed_run_id === 'auto' ? '' : plan.seed_run_id,
      ...api,
    });
    log(seed ? `seed_run_id=${seed.runId} sha=${seed.sha}` : 'No eligible Release seed, using full bootstrap');
    inputs = seed ? { ...inputs, seedRunId: seed.runId } : { ...inputs, bootstrap: 'full' };
    seedFallback = !seed;
    plan = computeReleasePlan(inputs);
  }
  if (plan.prepare_run_id === 'auto') {
    const { runId, reason } = resolvePrepareRun({
      repo,
      requested: 'auto',
      publish: plan.publish_allowed,
      matchPins: true,
      pinsText,
      requiredArtifacts: plan.prepare_artifacts,
      log,
      ...api,
    });
    log(`prepare_run_id=${runId} (${reason})`);
    prepareReason = reason;
    plan = computeReleasePlan({ ...inputs, prepareRunId: runId });
  } else {
    resolvePrepareRun({ repo, requested: plan.prepare_run_id, publish: plan.publish_allowed, ...api });
  }

  if (plan.bootstrap_mode === 'incremental') {
    const requestedCi = plan.incremental_ci_run_id || plan.ci_run_id;
    const ciRunId = resolveCiAttestation({
      repo,
      sha,
      requested: requestedCi,
      requiredArtifacts: plan.incremental_ci_sdks.map(platform => `ci-sdk-${platform}`),
      requirePush: true,
      ...api,
    });
    const ciArtifacts = listRunArtifacts({ repo, runId: ciRunId, ...api });
    const available = CI_SDK_PLATFORMS.filter((platform) => ciArtifacts.has(`ci-sdk-${platform}`));
    const missing = plan.incremental_ci_sdks.filter((platform) => !available.includes(platform));
    if (missing.length) {
      throw Error(
        `incremental bootstrap CI run ${ciRunId} is missing ci-sdk artifacts: ${missing.join(', ')}`,
      );
    }
    plan = computeReleasePlan({
      ...inputs,
      prepareRunId: plan.prepare_run_id,
      ciRunId,
      incrementalCiSdks: available,
    });
  }

  // A same-commit, same-version Prepare core can supply Release extras and cross builds.
  // Older Prepare runs can still supply their packaged CI SDK as a bootstrap input.
  const checkCore = !plan.publish_allowed && !plan.incremental && !explicitSeed && inputs.version;
  const resumePrepare = plan.stage2_run_id === plan.prepare_run_id;
  const checkBootstrap = (checkCore || plan.bootstrap_mode === 'full') &&
    !plan.stage2_run_id && !plan.core_run_id && !plan.host_run_id && sha;
  if (resumePrepare || checkBootstrap) {
    try {
      const prepInfo = runInfo({ repo, runId: plan.prepare_run_id, ...api });
      const eligible = prepInfo.path === '.github/workflows/prepare.yml' && prepInfo.conclusion === 'success' &&
        prepInfo.head_branch === 'master' && !isOverrideRun(prepInfo);
      if (eligible) {
        const artifacts = listRunArtifacts({ repo, runId: plan.prepare_run_id, ...api });
        const jobs = listRunJobs({ repo, runId: plan.prepare_run_id, ...api });
        const exactCommit = prepInfo.head_sha === sha;
        const stamped = CI_SDK_PLATFORMS.some(p => artifacts.has(`prepare-stage2-${p}`)) ||
          jobs.some(job => job.steps?.some(step =>
            step.name === 'Identify Prepare sources' || step.name.startsWith('Stage 2 source_fingerprint=')));
        // Old Prepare CI SDKs predate stamped stage2.tar. Never silently substitute
        // one for a missing, expired or mismatched stamped bootstrap.
        const stage2 = stamped && plan.bootstrap_mode === 'full'
          ? verifiedPrepareStage2({ repo, prepInfo, sha, fingerprint, jobs, artifacts })
          : [];
        if (resumePrepare) {
          const required = plan.required_artifacts[plan.prepare_run_id].filter(name => name.startsWith('prepare-stage2-'));
          if (!required.length || required.some(name => !stage2.includes(name.slice('prepare-stage2-'.length))))
            throw Error('resume.stage2 lacks verified Prepare stage 2 artifacts');
        }
        const pinsMatch = prepareReason === 'auto-pins-match';
        const acceptSeed = plan.bootstrap_mode === 'seed' || (seedFallback && pinsMatch);
        const cores = checkCore && exactCommit ? CI_SDK_PLATFORMS.filter((platform) => {
          if (stamped && plan.bootstrap_mode === 'full' && !stage2.includes(platform)) return false;
          const job = prepareSdkJob(jobs, platform);
          return artifacts.has(`host-sdk-core-${platform}`) &&
            stepOk(job, `Archive host SDK core (${inputs.version})`) &&
            stepOk(job, 'Package and smoke test the CI SDK') &&
            (acceptSeed || fullPrepareBootstrap(jobs, platform));
        }) : [];
        const { platforms: reusable, kind } = !stamped && plan.bootstrap_mode === 'full'
          ? prepareCiSdkReuse({
            prepInfo, sha, seedFallback, pinsMatch, artifacts, jobs,
            sameTree: sameCompilerTree({ repo, baseSha: prepInfo.head_sha, headSha: sha, ...api }),
          })
          : { platforms: [] };
        if (reusable.length) {
          const matchKind =
            prepInfo.head_sha === sha
              ? 'exact-commit'
              : `docs/tests-only (${prepInfo.head_sha.slice(0, 12)}..${sha.slice(0, 12)})`;
          const what = kind === 'full-bootstrap' ? 'clean full-bootstrap' : 'smoke-tested same-SHA seed-built';
          log(`Reusing ${matchKind} ${what} Prepare ci-sdk artifacts: ${reusable.join(', ')}`);
        }
        if (cores.length) log(`Reusing same-commit Prepare host SDK cores: ${cores.join(', ')}`);
        if (stage2.length) log(`Verified Prepare stage 2: ${stage2.join(', ')}`);
        if (cores.length || reusable.length || stage2.length)
          plan = computeReleasePlan({ ...inputs, prepareRunId: plan.prepare_run_id, prepareStage2: stage2, prepareCiSdks: reusable, prepareHostCores: cores });
      }
      if (resumePrepare && !eligible) throw Error('resume.stage2 requires a green master Prepare');
    } catch (error) {
      if (resumePrepare) throw error;
      log(`Cannot verify Prepare SDKs, keeping the original plan: ${error.message}`);
    }
  }

  if (plan.publish_allowed || plan.ci_run_id) {
    plan = {
      ...plan,
      ci_run_id: resolveCiAttestation({
        repo,
        sha,
        requested: plan.ci_run_id,
        requirePush: Boolean(plan.publish_allowed),
        ...api,
      }),
    };
    log(`ci_run_id=${plan.ci_run_id}`);
  }

  const seen = new Set(seed ? [seed.runId] : []);
  for (const [label, id, requireSuccess] of [
    ['resume.seed', plan.seed_run_id, true],
    ['resume.stage2', resumePrepare ? '' : plan.stage2_run_id, false],
    ['resume.core', plan.core_run_id, false],
    ['resume.host', plan.host_run_id, false],
    ['resume.cross', plan.cross_run_id, false],
  ]) {
    if (!id || seen.has(id)) continue;
    seen.add(id);
    assertWorkflowRun({ repo, runId: id, workflow: 'release', requireSuccess, label, ...api });
  }

  for (const [runId, needed] of Object.entries(plan.required_artifacts)) {
    if (!needed.length) continue;
    const available = listRunArtifacts({ repo, runId, ...api });
    const missing = needed.filter((name) => !available.has(name));
    if (missing.length) {
      throw Error(`run ${runId} is missing required non-expired artifacts: ${missing.join(', ')}`);
    }
  }
  return { ...plan, seed };
}

/**
 * Release `package` runs as one job per upstream family so each family only
 * waits for the jobs that produce its host SDK and overlays (GitHub `needs` is
 * job-level, so a row cannot wait on a single upstream matrix row):
 *   windows_native  windows-x64 native (no overlays): host-sdk-extras-windows-x64 only
 *   windows_cross   windows-x64 cross targets: extras-windows-x64 + extras-linux-x64 + linux cross-std
 *   linux_x64       linux-x64 targets: extras-linux-x64 + extras-windows-x64 + linux cross-std
 *   linux_aarch64   linux-aarch64 native (windows overlay only): extras-linux-aarch64 + extras-windows-x64
 *   darwin          darwin-arm64: extras-darwin + linux and darwin cross-std. The native package has no
 *                   overlays, so it is a job of its own (package_darwin_native_matrix) that waits only
 *                   for extras-darwin; package_darwin_matrix holds the cross-target packages.
 *   darwin_x64      darwin-x64 (no overlays): host-sdk-extras-darwin-x64
 */
export function packageFamilyOf(target) {
  if (target.host === 'darwin-x64') return 'darwin_x64';
  if (target.host.startsWith('darwin-')) return 'darwin';
  if (target.host === 'windows-x64') return target.cross.length === 0 ? 'windows_native' : 'windows_cross';
  if (target.host === 'linux-aarch64') return 'linux_aarch64';
  return 'linux_x64';
}

function packageFamily(targets, family) {
  return targets.filter((target) => packageFamilyOf(target) === family);
}

/**
 * Batches lightweight darwin-arm64 cross-target packaging (android, ohos, ios, wasm:
 * ~1m work each) into one runner while keeping the native darwin-arm64 package + stdx
 * zip, which smoke-darwin consumes, on its own leg.
 */
export function packageDarwinLegs(targets) {
  const native = targets.filter((target) => target.cross.length === 0);
  const cross = targets.filter((target) => target.cross.length > 0);
  const legs = native.map((target) => ({ ...target, targets: [target.key] }));
  if (cross.length === 1) {
    legs.push({ ...cross[0], targets: [cross[0].key] });
  } else if (cross.length > 1) {
    legs.push({
      key: 'darwin-arm64-cross',
      archiveKey: 'darwin-arm64-cross',
      host: cross[0].host,
      runner: cross[0].runner,
      cross: [...new Set(cross.flatMap((target) => target.cross))],
      targets: cross.map((target) => target.key),
    });
  }
  return legs;
}

export const OUTPUT_KEYS = Object.freeze([
  'mode',
  'publish_allowed',
  'prerelease',
  'draft',
  'bootstrap_mode',
  'incremental',
  'promote_run_id',
  'prepare_run_id',
  'prepare_stage2',
  'prepare_ci_sdks',
  'prepare_host_cores',
  'ci_run_id',
  'incremental_ci_run_id',
  'incremental_ci_sdks',
  'seed_run_id',
  'seed_version',
  'seed_release_platforms',
  'stage2_run_id',
  'core_run_id',
  'host_run_id',
  'cross_run_id',
  'core_input_artifact_prefix',
  'core_input_run_id',
  'linux_sdk_artifact',
  'linux_sdk_run_id',
  'cross_stage2_artifact_prefix',
  'cross_stage2_run_id',
  'cross_needs_core',
  'run_stage2',
  'run_apple_sdks',
  'run_core',
  'run_core_linux_x64',
  'run_core_linux_aarch64',
  'run_core_windows_x64',
  'run_core_darwin',
  'run_extras',
  'run_extras_linux_x64',
  'run_extras_linux_aarch64',
  'run_extras_windows_x64',
  'run_extras_darwin',
  'run_darwin_x64',
  'run_extras_darwin_x64',
  'run_cross',
  'run_cross_linux',
  'run_cross_darwin',
  'run_package',
  'run_package_windows_native',
  'run_package_windows_cross',
  'run_package_linux_x64',
  'run_package_linux_aarch64',
  'run_package_darwin_native',
  'run_package_darwin',
  'run_package_darwin_x64',
  'run_smoke_darwin',
  'run_smoke_darwin_arm64',
  'run_smoke_darwin_x64',
  'stage2_matrix',
  'core_matrix',
  'core_darwin_matrix',
  'extras_matrix',
  'extras_darwin_matrix',
  'cross_matrix',
  'cross_linux_matrix',
  'cross_darwin_matrix',
  'package_matrix',
  'package_windows_native_matrix',
  'package_windows_cross_matrix',
  'package_linux_x64_matrix',
  'package_linux_aarch64_matrix',
  'package_darwin_native_matrix',
  'package_darwin_matrix',
  'package_darwin_x64_matrix',
  'cross_run_ids',
]);

export function formatGithubOutputs(plan) {
  if (!RUN_ID_RE.test(String(plan.prepare_run_id))) {
    throw Error(`refusing to emit unresolved prepare_run_id '${plan.prepare_run_id}'`);
  }
  if (plan.promote_run_id) {
    if (!plan.promote_verified) throw Error('refusing to emit an unverified promote plan');
  } else if (plan.publish_allowed && !RUN_ID_RE.test(String(plan.ci_run_id))) {
    throw Error('refusing to emit a publish plan without a CI attestation run id');
  }
  if (plan.bootstrap_mode === 'incremental' && !RUN_ID_RE.test(String(plan.incremental_ci_run_id))) {
    throw Error('refusing to emit an incremental plan without a CI SDK run id');
  }
  if (plan.bootstrap_mode === 'seed' && plan.seed_version) {
    if (plan.seed?.source !== 'release' || plan.seed.version !== plan.seed_version || plan.seed_run_id)
      throw Error('refusing to emit an unverified release seed plan');
    const incompatible = seedLlvmIncompatibility(plan.seed_version);
    if (incompatible) throw Error(`refusing to emit an incompatible release seed plan: ${incompatible}`);
  } else if (plan.bootstrap_mode === 'seed' && (!plan.seed || plan.seed.runId !== plan.seed_run_id)) {
    throw Error('refusing to emit an unresolved seed plan');
  }
  return formatOutputs(plan, OUTPUT_KEYS);
}

if (main(import.meta.url)) {
  const options = parseCliArgs();
  const inputs = {
    bootstrap: options.bootstrap ?? process.env.INPUT_BOOTSTRAP,
    seedRunId: options['seed-run-id'] ?? process.env.INPUT_SEED_RUN_ID,
    version: options.version ?? process.env.INPUT_VERSION,
    mode: options.mode ?? process.env.INPUT_MODE ?? 'verify',
    prepareRunId: options['prepare-run-id'] ?? process.env.INPUT_PREPARE_RUN_ID ?? 'auto',
    platforms: options.platforms ?? process.env.INPUT_PLATFORMS ?? '',
    resume: options.resume ?? process.env.INPUT_RESUME ?? '',
    promoteRunId: options['promote-run-id'] ?? '',
  };
  // --seed-version / INPUT_SEED_VERSION pins the release seed explicitly (missing => error);
  // otherwise DEFAULT_SEED_RELEASE applies when it predates the version being built.
  const explicitSeedVersion = String(options['seed-version'] ?? process.env.INPUT_SEED_VERSION ?? '').trim();
  inputs.seedVersion = explicitSeedVersion || defaultSeedVersion(inputs.version);
  inputs.seedVersionExplicit = Boolean(explicitSeedVersion);
  let plan;
  if (options['skip-api-check']) {
    plan = computeReleasePlan(inputs);
  } else {
    plan = resolveReleasePlan(inputs, {
      repo: options.repo || process.env.GITHUB_REPOSITORY,
      currentRunId: process.env.GITHUB_RUN_ID,
      sha: options.sha || process.env.GITHUB_SHA,
      pinsText: fs.readFileSync(PINS_FILE, 'utf8'),
      log: (line) => console.error(line),
    });
  }
  if (options.provenance && !plan.promote_run_id) {
    const metadata = releaseProvenance(plan, inputs, {
      runId: process.env.GITHUB_RUN_ID, sha: process.env.GITHUB_SHA, fingerprint: sourceFingerprint,
    });
    fs.writeFileSync(options.provenance, JSON.stringify(metadata) + '\n');
  }
  if (options['github-output']) {
    fs.appendFileSync(options['github-output'], formatGithubOutputs(plan));
  }
  process.stdout.write(JSON.stringify(plan, null, 2) + '\n');
}
