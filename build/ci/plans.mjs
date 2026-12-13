/**
 * Pure workflow_dispatch input parsers and job-matrix planners for ci.yml and
 * prepare.yml (release.yml's planner lives in ../release-plan.mjs and reuses
 * the parsers here). Every parser fails closed with an actionable message.
 */

import {
  ALL_PLATFORMS,
  CI_HOSTS,
  CI_SDK_PLATFORM,
  PREPARE_BOOTSTRAPS,
  RELEASE_BOOTSTRAPS,
  RELEASE_MODES,
  RESUME_KEYS,
  REUSE_LLVM_MODES,
  SOURCE_REF_KEYS,
  prepareRunner,
} from './config.mjs';

export const RUN_ID_RE = /^[1-9][0-9]*$/;
const SHA_RE = /^[0-9a-f]{40}$/;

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

/** Prepare `reuse_llvm`: auto | none | <prior Prepare run id>. */
export function parseReuseLlvm(raw) {
  const value = String(raw ?? '').trim() || 'auto';
  if (REUSE_LLVM_MODES.includes(value) || RUN_ID_RE.test(value)) return value;
  throw Error(`invalid reuse_llvm '${value}' (expected ${REUSE_LLVM_MODES.join(', ')} or a numeric Prepare run id)`);
}

/** prepare.yml: native-base matrix, CI SDK gate, source overrides and LLVM reuse policy. */
export function planPrepare(inputs = {}) {
  const platforms = parsePlatforms(inputs.platforms);
  const refs = parseSourceRefs(inputs.sourceRefs);
  const other = platforms.filter((platform) => platform !== CI_SDK_PLATFORM);
  return {
    bootstrap_mode: parseBootstrap(inputs.bootstrapMode, 'prepare'),
    linux_runner: prepareRunner(CI_SDK_PLATFORM),
    build_other: other.length > 0,
    native_matrix: { include: other.map((platform) => ({ platform, runner: prepareRunner(platform) })) },
    build_ci_sdk: platforms.includes(CI_SDK_PLATFORM),
    llvm_ref: refs.llvm ?? '',
    runtime_ref: refs.runtime ?? '',
    reuse_llvm: parseReuseLlvm(inputs.reuseLlvm),
  };
}

/** ci.yml: build-and-smoke matrix. */
export function planCi() {
  return { build_matrix: { include: CI_HOSTS.map((host) => ({ ...host })) } };
}

/** Serializes a plan to GITHUB_OUTPUT lines (objects as compact JSON). */
export function formatOutputs(plan, keys = Object.keys(plan)) {
  return (
    keys
      .map((key) => {
        if (!(key in plan)) throw Error(`plan is missing output '${key}'`);
        const value = plan[key];
        const text = typeof value === 'object' ? JSON.stringify(value) : String(value);
        if (/[\r\n]/.test(text)) throw Error(`output '${key}' must be single-line`);
        return `${key}=${text}`;
      })
      .join('\n') + '\n'
  );
}
