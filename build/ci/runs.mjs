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
 *  - Auto never picks a Prepare dispatched with source_refs (run-name tagged
 *    '[override: ...]'); such bases do not match build/pins.json.
 *  - Explicit ids are validated (workflow path + success + required artifacts)
 *    and never silently replaced.
 *  - CI attestation for publishing: an explicit or the newest successful
 *    push-triggered ci.yml run for exactly this commit.
 */

import { runCapture } from '../common.mjs';
import { WORKFLOW_PATHS } from './config.mjs';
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
    '.workflow_runs[] | [.id, .head_sha, .conclusion, .event, .path, .display_title] | @tsv',
  ]);
  return out
    .split(/\r?\n/)
    .filter((line) => line.trim())
    .map((line) => {
      const [id, headSha, conclusion, event, runPath, ...title] = line.split('\t');
      return { id: String(id).trim(), headSha, conclusion, event, path: runPath, title: title.join('\t') };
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

function missingArtifacts({ repo, runId, requiredArtifacts, gh }) {
  if (!requiredArtifacts.length) return [];
  const available = listRunArtifacts({ repo, runId, gh });
  return requiredArtifacts.filter((name) => !available.has(name));
}

/**
 * Resolves a Prepare run id.
 * @param {object} o
 * @param {string} o.requested 'auto' / '' / numeric id
 * @param {boolean} o.matchPins auto: require build/pins.json at the run's head to equal `pinsText` (Release)
 * @param {boolean} o.preferPins auto: prefer a pins-matching run, else the newest complete one (CI)
 * @param {string[]} o.requiredArtifacts unexpired artifacts the run must hold (auto and explicit ids)
 *
 * Auto never selects a run whose display_title carries OVERRIDE_TAG (Prepare with source_refs).
 */
export function resolvePrepareRun({
  repo,
  requested,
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
    assertWorkflowRun({ repo, runId: value, workflow: 'prepare', label: 'prepare_run_id', gh });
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
    if (isOverrideRun(run)) {
      rejected.push(`${run.id}: dispatched with source_refs override`);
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
