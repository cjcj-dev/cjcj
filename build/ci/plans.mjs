/**
 * Pure workflow_dispatch input parsers and job-matrix planners for ci.yml and
 * prepare.yml (release.yml's planner lives in ../release-plan.mjs and reuses
 * the parsers here). Every parser fails closed with an actionable message.
 */

import {
  ALL_PLATFORMS,
  CI_HOSTS,
  CI_SDK_PLATFORM,
  CI_SDK_PLATFORMS,
  CI_TEST_SHARDS,
  PREPARE_BOOTSTRAPS,
  PREPARE_STDLIB_SHARDS,
  RELEASE_BOOTSTRAPS,
  RELEASE_MODES,
  RESUME_KEYS,
  SOURCE_REF_KEYS,
  prepareLlvmShards,
  prepareRunner,
} from './config.mjs';
import { loadPins } from '../common.mjs';

export const RUN_ID_RE = /^[1-9][0-9]*$/;
const SHA_RE = /^[0-9a-f]{40}$/;

/** Parses a boolean dispatch input; empty means false. */
function parseFlag(value, name) {
  const raw = String(value ?? '').trim().toLowerCase();
  if (raw && raw !== 'true' && raw !== 'false') throw Error(`invalid ${name} '${value}' (expected true or false)`);
  return raw === 'true';
}

/** Parses a CSV of `key=value` pairs, rejecting unknown, duplicate and malformed keys. */
export function parseKeyValueCsv(raw, { label, keys, validate, expected }) {
  const out = {};
  const text = String(raw ?? '').trim();
  if (!text) return out;
  for (const token of text.split(',')) {
    const part = token.trim();
    if (!part) continue;
    const eq = part.indexOf('=');
    if (eq <= 0 || eq === part.length - 1) {
      throw Error(`invalid ${label} token '${part}' (expected ${expected})`);
    }
    const key = part.slice(0, eq).trim();
    const value = part.slice(eq + 1).trim();
    if (!keys.includes(key)) throw Error(`unknown ${label} key '${key}' (expected one of: ${keys.join(', ')})`);
    if (key in out) throw Error(`duplicate ${label} key '${key}'`);
    validate(key, value);
    out[key] = value;
  }
  return out;
}

/** '' or 'all' selects every platform; otherwise a CSV subset in canonical order. */
export function parsePlatforms(raw) {
  const trimmed = String(raw ?? '').trim();
  if (!trimmed || trimmed.toLowerCase() === 'all') return [...ALL_PLATFORMS];
  const seen = new Set();
  for (const token of trimmed.split(',')) {
    const name = token.trim();
    if (!name) continue;
    if (!ALL_PLATFORMS.includes(name)) {
      throw Error(`unknown platform '${name}' (expected one of: ${ALL_PLATFORMS.join(', ')})`);
    }
    seen.add(name);
  }
  if (!seen.size) return [...ALL_PLATFORMS];
  return ALL_PLATFORMS.filter((platform) => seen.has(platform));
}

/** True when `raw` selects a strict subset of the platforms. */
export const isPlatformSubset = (raw) => parsePlatforms(raw).length !== ALL_PLATFORMS.length;

/** Release `resume` CSV: seed|stage2|core|host|cross|ci=<run_id>. */
export function parseResume(raw) {
  return parseKeyValueCsv(raw, {
    label: 'resume',
    keys: RESUME_KEYS,
    expected: `${RESUME_KEYS.join('|')}=<run_id>`,
    validate: (key, value) => {
      if (!RUN_ID_RE.test(value)) throw Error(`invalid run id '${value}' for resume.${key}`);
    },
  });
}

export function parseReleaseMode(raw) {
  const mode = String(raw ?? '').trim() || 'verify';
  const spec = Object.hasOwn(RELEASE_MODES, mode) && RELEASE_MODES[mode];
  if (!spec) throw Error(`invalid mode '${mode}' (expected one of: ${Object.keys(RELEASE_MODES).join(', ')})`);
  return { mode, ...spec };
}

export function parseBootstrap(raw, workflow) {
  const prepare = workflow === 'prepare';
  const modes = prepare ? PREPARE_BOOTSTRAPS : RELEASE_BOOTSTRAPS;
  const mode = String(raw ?? modes[0]).trim();
  if (!modes.includes(mode)) throw Error(`invalid ${workflow} bootstrap '${mode}' (expected ${modes.join(', ')})`);
  return mode;
}

/** Prepare `source_refs` CSV: llvm|runtime=<40-hex sha>. */
export function parseSourceRefs(raw) {
  return parseKeyValueCsv(raw, {
    label: 'source_refs',
    keys: SOURCE_REF_KEYS,
    expected: `${SOURCE_REF_KEYS.join('|')}=<40-hex sha>`,
    validate: (key, value) => {
      if (!SHA_RE.test(value)) throw Error(`source_refs.${key} must be a full lowercase 40-hex commit SHA, got '${value}'`);
    },
  });
}

/** Native-base hosts outside the CI SDK pair; Prepare gives each its own LLVM shard fan-out. */
export const SHARDED_OTHER_PLATFORMS = Object.freeze(ALL_PLATFORMS.filter((platform) => !CI_SDK_PLATFORMS.includes(platform)));

/** Prepare platform selection, runner labels and source overrides. */
export function planPrepare(inputs = {}) {
  // ci.mjs plan-prepare forwards the other inputs; this one is read from the same workflow env.
  const nativeOnly = parseFlag(inputs.nativeOnly ?? process.env.INPUT_NATIVE_ONLY, 'native_only');
  const platforms = parsePlatforms(inputs.platforms);
  const refs = parseSourceRefs(inputs.sourceRefs);
  const { repos } = loadPins();
  return {
    bootstrap_mode: parseBootstrap(inputs.bootstrapMode, 'prepare'),
    linux_runner: prepareRunner(CI_SDK_PLATFORM),
    arm64_runner: prepareRunner('linux-aarch64'),
    native_only: nativeOnly,
    // The Linux native lane has its own gates: native_only drops bootstrap, stdlib and CI SDK
    // jobs (build_ci_sdk*) but still builds every selected native base.
    build_linux_x64: platforms.includes('linux-x64'),
    build_linux_aarch64: platforms.includes('linux-aarch64'),
    build_ci_sdk: !nativeOnly && platforms.includes(CI_SDK_PLATFORM),
    build_ci_sdk_arm64: !nativeOnly && platforms.includes('linux-aarch64'),
    stdlib_shards: PREPARE_STDLIB_SHARDS,
    llvm_shards: prepareLlvmShards(platforms.length),
    // Per-platform native-base gates and runners for the non-CI-SDK hosts. Each one has its
    // own probe -> shard -> native-base chain. Only Prepare uses the cross-host overrides.
    ...Object.fromEntries(SHARDED_OTHER_PLATFORMS.flatMap((platform) => {
      const id = platform.replaceAll('-', '_');
      return [[`build_${id}`, platforms.includes(platform)], [`${id}_runner`, prepareRunner(platform)]];
    })),
    // The exact commits a checkout would report, so cache lookups need no llvm or bounds clone.
    llvm_commit: refs.llvm ?? repos.llvm.sha,
    bounds_commit: repos.bounds.sha,
    llvm_ref: refs.llvm ?? '',
    runtime_ref: refs.runtime ?? '',
  };
}

/** ci.yml: build-and-smoke matrix, package-tests shard matrix, and bootstrap mode. */
export function planCi(inputs = {}) {
  return {
    build_matrix: { include: CI_HOSTS.map((host) => ({ ...host })) },
    test_shards: { include: CI_TEST_SHARDS.map(({ shard }) => ({ shard })) },
    full_bootstrap: parseFlag(inputs.fullBootstrap, 'full_bootstrap'),
  };
}
