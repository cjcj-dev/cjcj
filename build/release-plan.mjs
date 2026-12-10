#!/usr/bin/env node
import fs from 'node:fs';
import { RELEASE_TARGETS, main, parseCliArgs, runCapture } from './common.mjs';

export const NATIVE_HOSTS = [
  { platform: 'linux-x64', runner: 'ubuntu-24.04' },
  { platform: 'linux-aarch64', runner: 'ubuntu-24.04-arm' },
  { platform: 'darwin-arm64', runner: 'macos-15' },
  { platform: 'windows-x64', runner: 'windows-2025' },
];

// Core (final-std + stage3) builds windows-x64 on ubuntu-24.04 using linux-x64's
// stage2/seed SDK and llvm-mingw-20261020, eliminating 4 Windows bootstrap passes.
export const CORE_HOSTS = [
  { platform: 'linux-x64', runner: 'ubuntu-24.04', seed_platform: 'linux-x64' },
  { platform: 'linux-aarch64', runner: 'ubuntu-24.04-arm', seed_platform: 'linux-aarch64' },
  { platform: 'darwin-arm64', runner: 'macos-15', seed_platform: 'darwin-arm64' },
  { platform: 'windows-x64', runner: 'ubuntu-24.04', seed_platform: 'linux-x64' },
];

export const ALL_PLATFORMS = [
  'linux-x64',
  'linux-aarch64',
  'darwin-arm64',
  'darwin-x64',
  'windows-x64',
];

export const CROSS_STD_TARGETS = [
  { target: 'android-aarch64', host: 'linux-x64', runner: 'ubuntu-24.04', kind: 'android-ndk' },
  { target: 'ohos-aarch64', host: 'linux-x64', runner: 'ubuntu-24.04', kind: 'ohos' },
  { target: 'ohos-x86_64', host: 'linux-x64', runner: 'ubuntu-24.04', kind: 'ohos' },
  { target: 'wasm32-wasi', host: 'linux-x64', runner: 'ubuntu-24.04', kind: 'wasi' },
  { target: 'ios-aarch64', host: 'darwin-arm64', runner: 'macos-15', kind: 'xcode-ios' },
  { target: 'ios-simulator-aarch64', host: 'darwin-arm64', runner: 'macos-15', kind: 'xcode-ios' },
  { target: 'ios-simulator-x86_64', host: 'darwin-arm64', runner: 'macos-15', kind: 'xcode-ios' },
];

const REUSE_KEYS = new Set(['stage2', 'core', 'host', 'cross']);
const RUN_ID_RE = /^[0-9]+$/;

export function parseBool(value, defaultValue = false) {
  if (value === undefined || value === null || value === '') return defaultValue;
  if (typeof value === 'boolean') return value;
  const s = String(value).trim().toLowerCase();
  if (s === 'true') return true;
  if (s === 'false') return false;
  throw Error(`invalid boolean value: ${value}`);
}

export function parsePlatforms(raw) {
  const trimmed = String(raw ?? '').trim();
  if (!trimmed || trimmed.toLowerCase() === 'all') return [...ALL_PLATFORMS];
  const seen = new Set();
  for (const token of trimmed.split(',')) {
    const p = token.trim();
    if (!p) continue;
    if (!ALL_PLATFORMS.includes(p)) {
      throw Error(`unknown platform '${p}' (expected one of: ${ALL_PLATFORMS.join(', ')})`);
    }
    seen.add(p);
  }
  if (!seen.size) return [...ALL_PLATFORMS];
  return ALL_PLATFORMS.filter((p) => seen.has(p));
}

export function parseReuse(raw) {
  const trimmed = String(raw ?? '').trim();
  const out = {};
  if (!trimmed) return out;
  for (const token of trimmed.split(',')) {
    const part = token.trim();
    if (!part) continue;
    const eq = part.indexOf('=');
    if (eq <= 0 || eq === part.length - 1) {
      throw Error(`invalid reuse token '${part}' (expected stage2|core|host|cross=<run_id>)`);
    }
    const key = part.slice(0, eq).trim();
    const id = part.slice(eq + 1).trim();
    if (!REUSE_KEYS.has(key)) {
      throw Error(`unknown reuse key '${key}' (expected stage2, core, host, or cross)`);
    }
    if (!RUN_ID_RE.test(id)) {
      throw Error(`invalid run id '${id}' for reuse.${key}`);
    }
    if (key in out) throw Error(`duplicate reuse key '${key}'`);
    out[key] = id;
  }
  return out;
}

export function computeReleasePlan(rawInputs = {}) {
  const dryRun = parseBool(rawInputs.dryRun, true);
  const prepareRunId = String(rawInputs.prepareRunId ?? '').trim();
  if (!RUN_ID_RE.test(prepareRunId)) {
    throw Error(`invalid prepare_run_id: '${prepareRunId}'`);
  }

  const rawPlatforms = String(rawInputs.platforms ?? '').trim();
  const bootstrapMode = String(rawInputs.bootstrapMode ?? 'full').trim() || 'full';
  const seedRunId = String(rawInputs.seedRunId ?? '').trim();
  const rawReuse = String(rawInputs.reuse ?? '').trim();

  if (!['full', 'fast'].includes(bootstrapMode)) {
    throw Error(`invalid bootstrap_mode '${bootstrapMode}' (expected full or fast)`);
  }
  const selectedPlatforms = parsePlatforms(rawPlatforms);
  const reuse = parseReuse(rawReuse);

  const isFilteredPlatforms = rawPlatforms !== '' && rawPlatforms.toLowerCase() !== 'all';

  if (!dryRun) {
    if (isFilteredPlatforms) throw Error('platforms filter is forbidden when dry_run=false');
    if (bootstrapMode !== 'full')
      throw Error('bootstrap_mode=fast is forbidden when dry_run=false');
    if (seedRunId !== '') throw Error('seed_run_id is forbidden when dry_run=false');
    if (Object.keys(reuse).length > 0) throw Error('reuse is forbidden when dry_run=false');
  }

  if (bootstrapMode === 'fast') {
    if (!RUN_ID_RE.test(seedRunId)) {
      throw Error('bootstrap_mode=fast requires a numeric seed_run_id');
    }
    if (reuse.stage2) {
      throw Error('reuse.stage2 is forbidden when bootstrap_mode=fast (fast mode skips stage2)');
    }
  } else if (seedRunId !== '') {
    throw Error('seed_run_id is only allowed when bootstrap_mode=fast');
  }

  const selectedSet = new Set(selectedPlatforms);
  const nativeSelected = NATIVE_HOSTS.filter((h) => selectedSet.has(h.platform));
  const wantDarwinX64 = selectedSet.has('darwin-x64');

  // Determine which cross-std targets to build in this run.
  const crossTargets = reuse.cross ? [] : CROSS_STD_TARGETS.filter((c) => selectedSet.has(c.host));
  const crossBuiltSet = new Set(crossTargets.map((c) => c.target));

  // Determine which native hosts need extras (producing host-sdk + cross-std-{linux,windows}-x64).
  const extrasHosts = reuse.host ? [] : nativeSelected;
  const extrasBuiltSet = new Set(extrasHosts.map((h) => h.platform));

  // Determine which native hosts need core (final-std + stage3).
  const coreHostNames = new Set(reuse.core || reuse.host ? [] : extrasHosts.map((h) => h.platform));
  if (bootstrapMode === 'fast' && !reuse.core && !reuse.host) {
    for (const c of crossTargets) coreHostNames.add(c.host);
  }
  const coreHosts = CORE_HOSTS.filter((h) => coreHostNames.has(h.platform));

  const runDarwinX64 = wantDarwinX64 && !reuse.host;

  // Resolve input artifact + run ID for darwin-x64 and cross-std cleanly across all reuse modes.
  let darwinX64Stage2Artifact = 'stage2-sdk-darwin-arm64';
  let darwinX64Stage2RunId = '';
  if (runDarwinX64) {
    if (bootstrapMode === 'fast') {
      darwinX64Stage2Artifact = 'host-sdk-darwin-arm64';
      darwinX64Stage2RunId = seedRunId;
    } else if (reuse.stage2) {
      darwinX64Stage2Artifact = 'stage2-sdk-darwin-arm64';
      darwinX64Stage2RunId = reuse.stage2;
    } else if (reuse.core) {
      darwinX64Stage2Artifact = 'host-sdk-core-darwin-arm64';
      darwinX64Stage2RunId = reuse.core;
    }
  }

  let crossStage2ArtifactPrefix = bootstrapMode === 'fast' ? 'host-sdk-core-' : 'stage2-sdk-';
  let crossStage2RunId = '';
  if (crossTargets.length > 0) {
    if (reuse.stage2) {
      crossStage2ArtifactPrefix = 'stage2-sdk-';
      crossStage2RunId = reuse.stage2;
    } else if (reuse.core) {
      crossStage2ArtifactPrefix = 'host-sdk-core-';
      crossStage2RunId = reuse.core;
    } else if (reuse.host) {
      crossStage2ArtifactPrefix = 'host-sdk-';
      crossStage2RunId = reuse.host;
    }
  }

  // Determine which native hosts need stage2 (full mode only, when a current-run consumer needs stage2-sdk-*).
  // windows-x64 is cross-compiled from linux-x64 stage2, so stage2 never runs on windows-2025.
  const stage2HostNames = new Set();
  if (bootstrapMode === 'full' && !reuse.stage2) {
    if (!reuse.core && !reuse.host) {
      for (const h of coreHosts) stage2HostNames.add(h.seed_platform);
    }
    if (
      runDarwinX64 &&
      darwinX64Stage2RunId === '' &&
      darwinX64Stage2Artifact === 'stage2-sdk-darwin-arm64'
    ) {
      stage2HostNames.add('darwin-arm64');
    }
    if (
      crossTargets.length > 0 &&
      crossStage2RunId === '' &&
      crossStage2ArtifactPrefix === 'stage2-sdk-'
    ) {
      for (const c of crossTargets) stage2HostNames.add(c.host);
    }
  }
  const stage2Hosts = NATIVE_HOSTS.filter((h) => stage2HostNames.has(h.platform));

  // Resolve where each cross overlay comes from for packaging.
  // Empty string "" means produced by the current workflow run.
  const overlaySource = (target) => {
    if (target === 'linux-x64' || target === 'windows-x64') {
      if (extrasBuiltSet.has(target)) return '';
      if (reuse.host) return reuse.host;
      if (reuse.cross) return reuse.cross;
      if (bootstrapMode === 'fast') return seedRunId;
      return null;
    }
    if (crossBuiltSet.has(target)) return '';
    if (reuse.cross) return reuse.cross;
    if (bootstrapMode === 'fast') return seedRunId;
    return null;
  };

  const crossRunIds = {};
  const packageTargets = [];
  for (const t of RELEASE_TARGETS) {
    if (!selectedSet.has(t.host)) continue;
    const resolved = [];
    let ok = true;
    for (const dep of t.cross) {
      const src = overlaySource(dep);
      if (src === null) {
        ok = false;
        break;
      }
      resolved.push([dep, src]);
    }
    if (ok) {
      for (const [dep, src] of resolved) crossRunIds[dep] = src;
      packageTargets.push(t);
    }
  }

  if (!dryRun && packageTargets.length !== RELEASE_TARGETS.length) {
    throw Error(
      `dry_run=false requires all ${RELEASE_TARGETS.length} release targets, got ${packageTargets.length}`,
    );
  }

  // Track artifacts produced by this run and verify every consumer has a real producer (fail-closed invariant).
  const producedThisRun = new Set();
  for (const h of stage2Hosts) producedThisRun.add(`stage2-sdk-${h.platform}`);
  for (const h of coreHosts) producedThisRun.add(`host-sdk-core-${h.platform}`);
  for (const h of extrasHosts) {
    producedThisRun.add(`host-sdk-${h.platform}`);
    if (h.platform === 'linux-x64') producedThisRun.add('cross-std-linux-x64');
    if (h.platform === 'windows-x64') producedThisRun.add('cross-std-windows-x64');
  }
  if (runDarwinX64) producedThisRun.add('host-sdk-darwin-x64');
  for (const c of crossTargets) producedThisRun.add(`cross-std-${c.target}`);

  const requiredArtifacts = new Map();
  const requireInput = (runId, name, consumer) => {
    if (!runId) {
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

  // Native bases & runtime tests needed from prepare_run_id
  const preparePlatforms = new Set([
    ...stage2Hosts.map((h) => h.platform),
    ...coreHosts.map((h) => h.platform),
    ...extrasHosts.map((h) => h.platform),
    ...(runDarwinX64 ? ['darwin-x64'] : []),
  ]);
  for (const p of preparePlatforms) requireInput(prepareRunId, `native-base-${p}`, 'prepare');
  for (const t of packageTargets) {
    if (t.host === 'linux-x64' || t.host === 'linux-aarch64') {
      requireInput(prepareRunId, `runtime-tests-${t.host}`, `package(${t.key})`);
    }
  }

  const coreInputArtifactPrefix = bootstrapMode === 'fast' ? 'host-sdk-' : 'stage2-sdk-';
  const coreInputRunId = bootstrapMode === 'fast' ? seedRunId : reuse.stage2 || '';
  for (const h of coreHosts) {
    requireInput(
      coreInputRunId,
      `${coreInputArtifactPrefix}${h.seed_platform}`,
      `host-sdk-core(${h.platform})`,
    );
  }
  for (const h of extrasHosts) {
    requireInput(reuse.core || '', `host-sdk-core-${h.platform}`, `host-sdk-extras(${h.platform})`);
  }
  if (runDarwinX64) {
    requireInput(darwinX64Stage2RunId, darwinX64Stage2Artifact, 'host-sdk-darwin-x64');
  }
  for (const c of crossTargets) {
    requireInput(
      crossStage2RunId,
      `${crossStage2ArtifactPrefix}${c.host}`,
      `cross-std(${c.target})`,
    );
  }
  for (const t of packageTargets) {
    requireInput(reuse.host || '', `host-sdk-${t.host}`, `package(${t.key})`);
    for (const dep of t.cross) {
      requireInput(crossRunIds[dep], `cross-std-${dep}`, `package(${t.key})`);
    }
  }

  const incremental = dryRun && bootstrapMode === 'fast';
  const publishAllowed = !dryRun;

  return {
    dry_run: dryRun,
    publish_allowed: publishAllowed,
    bootstrap_mode: bootstrapMode,
    incremental,
    prepare_run_id: prepareRunId,
    seed_run_id: seedRunId,
    stage2_run_id: reuse.stage2 || '',
    core_run_id: reuse.core || '',
    host_run_id: reuse.host || '',
    cross_run_id: reuse.cross || '',
    core_input_artifact_prefix: coreInputArtifactPrefix,
    core_input_run_id: coreInputRunId,
    darwin_x64_stage2_artifact: darwinX64Stage2Artifact,
    darwin_x64_stage2_run_id: darwinX64Stage2RunId,
    cross_stage2_artifact_prefix: crossStage2ArtifactPrefix,
    cross_stage2_run_id: crossStage2RunId,
    run_stage2: stage2Hosts.length > 0,
    run_core: coreHosts.length > 0,
    run_extras: extrasHosts.length > 0,
    run_darwin_x64: runDarwinX64,
    run_cross: crossTargets.length > 0,
    run_package: packageTargets.length > 0,
    stage2_matrix: { include: stage2Hosts },
    core_matrix: { include: coreHosts },
    extras_matrix: { include: extrasHosts },
    cross_matrix: { include: crossTargets },
    package_matrix: { include: packageTargets },
    cross_run_ids: crossRunIds,
    required_artifacts: Object.fromEntries(
      [...requiredArtifacts.entries()].map(([id, set]) => [id, [...set].sort()]),
    ),
  };
}

function listRunArtifacts(repoSlug, runId) {
  const names = new Set();
  const out = runCapture('gh', [
    'api',
    '--paginate',
    `repos/${repoSlug}/actions/runs/${runId}/artifacts`,
    '--jq',
    '.artifacts[] | select(.expired == false) | .name',
  ]);
  for (const line of out.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (trimmed) names.add(trimmed);
  }
  return names;
}

function validateReferencedRuns(plan, repoSlug) {
  const checkWorkflow = (runId, expectedPath, requireSuccess, label) => {
    const info = JSON.parse(runCapture('gh', ['api', `repos/${repoSlug}/actions/runs/${runId}`]));
    if (info.path !== expectedPath) {
      throw Error(`${label} run ${runId} is '${info.path}', expected '${expectedPath}'`);
    }
    if (requireSuccess && info.conclusion !== 'success') {
      throw Error(`${label} run ${runId} conclusion is '${info.conclusion}', expected 'success'`);
    }
  };

  checkWorkflow(plan.prepare_run_id, '.github/workflows/prepare.yml', true, 'prepare_run_id');
  if (plan.seed_run_id) {
    checkWorkflow(plan.seed_run_id, '.github/workflows/release.yml', true, 'seed_run_id');
  }
  const seenReleaseRuns = new Set([plan.seed_run_id].filter(Boolean));
  for (const [label, id] of [
    ['reuse.stage2', plan.stage2_run_id],
    ['reuse.core', plan.core_run_id],
    ['reuse.host', plan.host_run_id],
    ['reuse.cross', plan.cross_run_id],
  ]) {
    if (!id || seenReleaseRuns.has(id)) continue;
    seenReleaseRuns.add(id);
    checkWorkflow(id, '.github/workflows/release.yml', false, label);
  }

  for (const [runId, needed] of Object.entries(plan.required_artifacts)) {
    if (!needed.length) continue;
    const available = listRunArtifacts(repoSlug, runId);
    const missing = needed.filter((name) => !available.has(name));
    if (missing.length) {
      throw Error(`run ${runId} is missing required non-expired artifacts: ${missing.join(', ')}`);
    }
  }
}

export function formatGithubOutputs(plan) {
  const scalar = (v) => (typeof v === 'object' ? JSON.stringify(v) : String(v));
  const keys = [
    'publish_allowed',
    'bootstrap_mode',
    'incremental',
    'prepare_run_id',
    'seed_run_id',
    'stage2_run_id',
    'core_run_id',
    'host_run_id',
    'cross_run_id',
    'core_input_artifact_prefix',
    'core_input_run_id',
    'darwin_x64_stage2_artifact',
    'darwin_x64_stage2_run_id',
    'cross_stage2_artifact_prefix',
    'cross_stage2_run_id',
    'run_stage2',
    'run_core',
    'run_extras',
    'run_darwin_x64',
    'run_cross',
    'run_package',
    'stage2_matrix',
    'core_matrix',
    'extras_matrix',
    'cross_matrix',
    'package_matrix',
    'cross_run_ids',
  ];
  return keys.map((k) => `${k}=${scalar(plan[k])}`).join('\n') + '\n';
}

if (main(import.meta.url)) {
  const a = parseCliArgs();
  const plan = computeReleasePlan({
    dryRun: a['dry-run'] ?? process.env.INPUT_DRY_RUN ?? 'true',
    prepareRunId: a['prepare-run-id'] ?? process.env.INPUT_PREPARE_RUN_ID ?? '',
    platforms: a.platforms ?? process.env.INPUT_PLATFORMS ?? '',
    bootstrapMode: a['bootstrap-mode'] ?? process.env.INPUT_BOOTSTRAP_MODE ?? 'full',
    seedRunId: a['seed-run-id'] ?? process.env.INPUT_SEED_RUN_ID ?? '',
    reuse: a.reuse ?? process.env.INPUT_REUSE ?? '',
  });
  if (!a['skip-api-check']) {
    const repoSlug = a.repo || process.env.GITHUB_REPOSITORY;
    if (!repoSlug) throw Error('GITHUB_REPOSITORY or --repo is required for API validation');
    validateReferencedRuns(plan, repoSlug);
  }
  if (a['github-output']) {
    fs.appendFileSync(a['github-output'], formatGithubOutputs(plan));
  } else {
    process.stdout.write(JSON.stringify(plan, null, 2) + '\n');
  }
}
