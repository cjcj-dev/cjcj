/**
 * GitHub Actions run resolution for the CI/CD workflows. Every function takes an
 * injectable `gh(args) => stdout` so the policies are unit-testable offline.
 *
 * Policies:
 *  - Prepare 'auto' for Release: newest successful master Prepare run whose
 *    build/pins.json equals this checkout's pins and which still holds every
 *    required non-expired artifact (a platform-filtered Prepare is green but
 *    incomplete, so it is skipped).
 *  - Prepare '' / 'auto' for CI: among master runs holding every CI artifact
 *    (native-base per CI host + the CI SDK), prefer one whose pins match, else
 *    the newest complete one (pins-bump PRs keep building before Prepare reruns).
 *  - Auto and publish never pick a Prepare dispatched with source_refs (run-name tagged
 *    '[override: ...]'); such bases do not match build/pins.json.
 *  - Explicit ids are validated (workflow path + success + required artifacts)
 *    and never silently replaced.
 *  - CI attestation for publishing: an explicit or the newest successful
 *    push-triggered ci.yml run for exactly this commit.
 */

import { loadPins, runCapture } from '../common.mjs';
import { CI_SDK_PLATFORM, WORKFLOW_PATHS } from './config.mjs';
import { RUN_ID_RE } from './plans.mjs';

const defaultGh = (args) => runCapture('gh', args);
const AUTO_SCAN_LIMIT = 30;

/** Canonical JSON text so whitespace/key-order differences do not matter. */
export function canonicalJson(text) {
  const sort = (value) =>
    Array.isArray(value)
      ? value.map(sort)
      : value && typeof value === 'object'
        ? Object.fromEntries(Object.keys(value).sort().map((key) => [key, sort(value[key])]))
        : value;
  return JSON.stringify(sort(JSON.parse(text)));
}

export function runInfo({ repo, runId, gh = defaultGh }) {
  if (!RUN_ID_RE.test(String(runId))) throw Error(`invalid run id '${runId}'`);
  return JSON.parse(gh(['api', `repos/${repo}/actions/runs/${runId}`]));
}

/** Throws unless `runId` is a (successful, when required) run of `workflow`. */
export function assertWorkflowRun({ repo, runId, workflow, requireSuccess = true, label, gh = defaultGh }) {
  const info = runInfo({ repo, runId, gh });
  const expected = WORKFLOW_PATHS[workflow];
  if (info.path !== expected) throw Error(`${label} run ${runId} is '${info.path}', expected '${expected}'`);
  if (requireSuccess && info.conclusion !== 'success') {
    throw Error(`${label} run ${runId} conclusion is '${info.conclusion}', expected 'success'`);
  }
  return info;
}

export function listRunArtifacts({ repo, runId, gh = defaultGh }) {
  const out = gh([
    'api',
    '--paginate',
    `repos/${repo}/actions/runs/${runId}/artifacts`,
    '--jq',
    '.artifacts[] | select(.expired == false) | .name',
  ]);
  return new Set(out.split(/\r?\n/).map((line) => line.trim()).filter(Boolean));
}

export function listRunJobs({ repo, runId, gh = defaultGh }) {
  if (!RUN_ID_RE.test(String(runId))) throw Error(`invalid run id '${runId}'`);
  const out = gh([
    'api',
    '--paginate',
    `repos/${repo}/actions/runs/${runId}/jobs`,
    '--jq',
    '.jobs[] | {name, conclusion, steps: [(.steps // [])[] | {name, conclusion}]}',
  ]);
  return out
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean)
    .map((line) => JSON.parse(line));
}

export const COMPILER_TREE_RE =
  /^(?:packages\/|runtime_shim\/|build\/pins\.json$|cjpm\.toml$|cjpm\.lock$)/;
const SHA_RE = /^[0-9a-f]{40}$/;
const COMPARE_MAX_FILES = 300;

/**
 * Returns true iff `baseSha` and `headSha` have an identical compiler/runtime/pin tree
 * (no diffs under packages/, runtime_shim/, build/pins.json, cjpm.toml, or cjpm.lock).
 * Uses the GitHub Compare API so shallow CI checkouts (fetch-depth: 1) work without
 * fetching history, and fails closed on API errors, diverged/behind histories, or
 * truncated (>= 300 file) diffs.
 */
export function sameCompilerTree({ repo, baseSha, headSha, gh = defaultGh }) {
  if (!SHA_RE.test(String(baseSha ?? '')) || !SHA_RE.test(String(headSha ?? ''))) return false;
  if (baseSha === headSha) return true;
  try {
    const data = JSON.parse(gh(['api', `repos/${repo}/compare/${baseSha}...${headSha}`]));
    if (data?.status === 'identical') return true;
    if (data?.status !== 'ahead' || Number(data?.behind_by ?? 0) !== 0) return false;
    if (!Array.isArray(data.files) || data.files.length >= COMPARE_MAX_FILES) return false;
    return data.files.every((entry) => {
      if (!entry || typeof entry.filename !== 'string' || !entry.filename) return false;
      if (COMPILER_TREE_RE.test(entry.filename)) return false;
      if (entry.previous_filename && COMPILER_TREE_RE.test(entry.previous_filename)) return false;
      return true;
    });
  } catch {
    return false;
  }
}

/**
 * Lists successful runs of `workflow` (newest first). `display_title` carries user text (the
 * Prepare run-name embeds source_refs), so it is the last TSV column and may contain anything.
 */
function successfulRuns({ repo, workflow, query, gh }) {
  const file = WORKFLOW_PATHS[workflow].split('/').pop();
  const out = gh([
    'api',
    `repos/${repo}/actions/workflows/${file}/runs?${query}&status=success&per_page=${AUTO_SCAN_LIMIT}`,
    '--jq',
    '.workflow_runs[] | [.id, .head_sha, .conclusion, .event, .path, .head_branch, .display_title] | @tsv',
  ]);
  return out
    .split(/\r?\n/)
    .filter((line) => line.trim())
    .map((line) => {
      const [id, headSha, conclusion, event, runPath, head_branch, ...title] = line.split('\t');
      return { id: id.trim(), headSha, conclusion, event, path: runPath, head_branch, title: title.join('\t') };
    })
    .filter((run) => run.conclusion === 'success' && RUN_ID_RE.test(run.id));
}

function pinsAt({ repo, sha, gh }) {
  const content = gh(['api', `repos/${repo}/contents/build/pins.json?ref=${sha}`, '--jq', '.content']);
  return Buffer.from(content.replace(/\s+/g, ''), 'base64').toString('utf8');
}

/** Prepare runs dispatched with source_refs carry this tag in their run-name (display_title). */
export const OVERRIDE_TAG = '[override:';
export const isOverrideRun = (run) => String(run?.title ?? run?.display_title ?? '').includes(OVERRIDE_TAG);

function prepareProvenanceError(run) {
  if (run.head_branch !== 'master') return 'expected master branch';
  if (isOverrideRun(run)) return 'dispatched with source_refs override';
}

function missingArtifacts({ repo, runId, requiredArtifacts, gh }) {
  if (!requiredArtifacts.length) return [];
  const available = listRunArtifacts({ repo, runId, gh });
  return requiredArtifacts.filter((name) => !available.has(name));
}

/**
 * Resolves a Prepare run id.
 * @param {object} o
 * @param {string} o.requested 'auto' / '' / numeric id
 * @param {boolean} o.publish require clean master provenance even for explicit Prepare ids
 * @param {boolean} o.matchPins auto: require build/pins.json at the run's head to equal `pinsText` (Release)
 * @param {boolean} o.preferPins auto: prefer a pins-matching run, else the newest complete one (CI)
 * @param {string[]} o.requiredArtifacts unexpired artifacts the run must hold (auto and explicit ids)
 *
 * Auto never selects a run whose display_title carries OVERRIDE_TAG (Prepare with source_refs).
 */
export function resolvePrepareRun({
  repo,
  requested,
  publish = false,
  matchPins = false,
  preferPins = false,
  pinsText = '',
  requiredArtifacts = [],
  gh = defaultGh,
  log = () => {},
}) {
  if (!repo) throw Error('GITHUB_REPOSITORY or --repo is required to resolve Prepare runs');
  if (matchPins && preferPins) throw Error('matchPins and preferPins are mutually exclusive');
  const value = String(requested ?? '').trim();
  if (value && value !== 'auto') {
    if (!RUN_ID_RE.test(value)) throw Error(`invalid prepare_run_id '${value}' (expected 'auto' or a numeric run id)`);
    const run = assertWorkflowRun({ repo, runId: value, workflow: 'prepare', label: 'prepare_run_id', gh });
    const error = prepareProvenanceError(run);
    if (publish && error) throw Error(`prepare_run_id ${value}: ${error}`);
    const missing = missingArtifacts({ repo, runId: value, requiredArtifacts, gh });
    if (missing.length) throw Error(`prepare_run_id ${value} is missing unexpired artifacts: ${missing.join(', ')}`);
    return { runId: value, reason: 'explicit' };
  }
  const wanted = matchPins || preferPins ? canonicalJson(pinsText) : null;
  const pinsCache = new Map();
  const samePins = (run) => {
    if (!pinsCache.has(run.headSha)) {
      let result;
      try {
        result = { same: canonicalJson(pinsAt({ repo, sha: run.headSha, gh })) === wanted };
      } catch (error) {
        result = { error: error.message };
      }
      pinsCache.set(run.headSha, result);
    }
    return pinsCache.get(run.headSha);
  };
  const rejected = [];
  let fallback = null;
  for (const run of successfulRuns({ repo, workflow: 'prepare', query: 'branch=master', gh })) {
    const provenanceError = prepareProvenanceError(run);
    if (provenanceError) {
      rejected.push(`${run.id}: ${provenanceError}`);
      continue;
    }
    if (run.path && run.path !== WORKFLOW_PATHS.prepare) {
      rejected.push(`${run.id}: path '${run.path}'`);
      continue;
    }
    if (matchPins) {
      const { same, error } = samePins(run);
      if (error) {
        rejected.push(`${run.id}: unreadable pins (${error})`);
        continue;
      }
      if (!same) {
        rejected.push(`${run.id}: build/pins.json differs`);
        continue;
      }
    }
    // With a fallback in hand, only a pins-matching run can still win: skip its artifact lookup otherwise.
    if (preferPins && fallback && !samePins(run).same) continue;
    const missing = missingArtifacts({ repo, runId: run.id, requiredArtifacts, gh });
    if (missing.length) {
      rejected.push(`${run.id}: missing ${missing.join(', ')}`);
      continue;
    }
    if (preferPins && !samePins(run).same) {
      fallback ??= run;
      continue;
    }
    log(`PREPARE_AUTO run_id=${run.id} head_sha=${run.headSha}`);
    return { runId: run.id, reason: matchPins || preferPins ? 'auto-pins-match' : 'auto-latest' };
  }
  if (fallback) {
    log(`PREPARE_AUTO run_id=${fallback.id} head_sha=${fallback.headSha} (no complete run matches build/pins.json; newest complete run)`);
    return { runId: fallback.id, reason: 'auto-latest' };
  }
  throw Error(
    'no successful master Prepare run' +
      (matchPins ? ' matching build/pins.json' : '') +
      (requiredArtifacts.length ? ' with all required artifacts' : '') +
      (rejected.length ? ` (rejected: ${rejected.join('; ')})` : '') +
      '; run Prepare first or pass an explicit prepare_run_id',
  );
}

/**
 * Resolves the successful ci.yml run attesting `sha`: an explicit id, or the newest green
 * push-triggered ci.yml run on exactly `sha`. pull_request / workflow_dispatch runs never attest
 * automatically; `requirePush` (publish modes) also rejects them as explicit ids.
 */
export function resolveCiAttestation({ repo, sha, requested = '', requirePush = false, gh = defaultGh }) {
  if (!repo) throw Error('GITHUB_REPOSITORY or --repo is required to resolve the CI attestation');
  if (!/^[0-9a-f]{40}$/.test(String(sha ?? ''))) throw Error(`invalid commit sha '${sha}' for CI attestation`);
  if (requested) {
    const info = assertWorkflowRun({ repo, runId: requested, workflow: 'ci', label: 'resume.ci', gh });
    if (info.head_sha !== sha) throw Error(`resume.ci run ${requested} attests ${info.head_sha}, not ${sha}`);
    if (requirePush && info.event !== 'push') {
      throw Error(`resume.ci run ${requested} was triggered by '${info.event}', expected 'push'`);
    }
    return requested;
  }
  const run = successfulRuns({
    repo,
    workflow: 'ci',
    query: `head_sha=${sha}&event=push&exclude_pull_requests=true`,
    gh,
  }).find(
    (candidate) =>
      candidate.headSha === sha &&
      candidate.event === 'push' &&
      candidate.conclusion === 'success' &&
      candidate.path === WORKFLOW_PATHS.ci,
  );
  if (!run) {
    throw Error(`no successful CI run for ${sha}; publishing requires a green push-triggered ci.yml run on this commit`);
  }
  return run.id;
}

/** Select a successful master build with matching pins and all seed SDKs. */
export function resolveSeedRun({
  repo, workflow, requiredArtifacts, requested = '', currentRunId = '', gh = defaultGh,
  pinsText = JSON.stringify(loadPins()),
}) {
  if (!repo) throw Error('GITHUB_REPOSITORY is required to resolve a seed');
  if (workflow !== 'release' && workflow !== 'prepare') throw Error('invalid seed workflow');
  if (!requiredArtifacts.length) throw Error('seed resolution requires artifact names');
  const candidates = requested
    ? [{ id: requested }]
    : successfulRuns({ repo, workflow, query: 'branch=master&event=workflow_dispatch', gh });
  const wanted = canonicalJson(pinsText);
  for (const { id } of candidates) {
    if (!RUN_ID_RE.test(id)) throw Error(`invalid seed_run_id '${id}'`);
    if (currentRunId && BigInt(id) >= BigInt(currentRunId)) continue;
    const run = runInfo({ repo, runId: id, gh });
    if (run.path !== WORKFLOW_PATHS[workflow] || run.conclusion !== 'success' ||
        run.head_branch !== 'master' || run.head_repository?.full_name !== repo ||
        run.event !== 'workflow_dispatch' || !/^[a-f0-9]{40}$/.test(run.head_sha)) continue;
    if (isOverrideRun(run) || /\[fast\]|\[(?:resume|subset):/.test(run.display_title)) continue;
    if (missingArtifacts({ repo, runId: id, requiredArtifacts, gh }).length) continue;
    try {
      if (canonicalJson(pinsAt({ repo, sha: run.head_sha, gh })) !== wanted) continue;
    } catch {
      continue;
    }
    return { runId: id, sha: run.head_sha };
  }
  if (requested)
    throw Error(`seed_run_id ${requested} must be a prior green master ${workflow} with matching pins and seed artifacts`);
  return null;
}

export function resolvePreparePlan(plan, options) {
  let bootstrap_mode = 'full';
  let seed = null;
  if (plan.build_ci_sdk && plan.bootstrap_mode !== 'full') {
    seed = resolveSeedRun({
      ...options, workflow: 'prepare', requiredArtifacts: [`ci-sdk-${CI_SDK_PLATFORM}`],
    });
    if (!seed && plan.bootstrap_mode === 'seed') throw Error('no eligible green master Prepare seed');
    bootstrap_mode = seed ? 'seed' : 'full';
  }
  let bootstrap_mode_arm64 = 'full';
  let seed_arm64 = null;
  if (plan.build_ci_sdk_arm64 && plan.bootstrap_mode !== 'full') {
    seed_arm64 = resolveSeedRun({
      ...options, workflow: 'prepare', requiredArtifacts: ['ci-sdk-linux-aarch64'],
    });
    // Allow arm64 to fall back to full bootstrap on the first run before any
    // master Prepare has published ci-sdk-linux-aarch64, even when x64 is seeded.
    bootstrap_mode_arm64 = seed_arm64 ? 'seed' : 'full';
  }
  return { ...plan, bootstrap_mode, seed, bootstrap_mode_arm64, seed_arm64 };
}
