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

import { runCapture } from '../common.mjs';
import { CI_SDK_PLATFORM, RELEASE_MODES, WORKFLOW_PATHS } from './config.mjs';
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

function isCleanSeedRun(workflow, { id, headSha, title }) {
  if (workflow === 'prepare')
    return !isOverrideRun({ title }) && !/\[fast\]|\[(?:resume|subset):/.test(title);
  // Legacy Release titles were identical for clean builds and incremental rehearsals.
  if (typeof title !== 'string') return false;
  return Object.entries(RELEASE_MODES).some(([mode, spec]) =>
    (mode === 'verify' || spec.publish) && title.trim() === `Release [clean-v1:${mode}:${id}:${headSha}]`,
  );
}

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

/** Pin each seed to an immutable artifact ID and the digest of its GitHub ZIP.
 * A seed may predate the current native pins. Its own run and commit must agree.
 */
export function resolveSeedRun({
  repo, workflow, requiredArtifacts, requested = '', currentRunId = '', gh = defaultGh,
}) {
  if (!repo) throw Error('GITHUB_REPOSITORY is required to resolve a seed');
  if (workflow !== 'release' && workflow !== 'prepare') throw Error('invalid seed workflow');
  if (!requiredArtifacts.length) throw Error('seed resolution requires artifact names');
  const candidates = requested
    ? [{ id: requested }]
    : successfulRuns({ repo, workflow, query: 'branch=master&event=workflow_dispatch', gh });
  for (const candidate of candidates) {
    const { id, headSha } = candidate;
    if (!RUN_ID_RE.test(id)) throw Error(`invalid seed_run_id '${id}'`);
    if (currentRunId && BigInt(id) >= BigInt(currentRunId)) continue;
    if (!requested && !isCleanSeedRun(workflow, candidate)) continue;
    const info = runInfo({ repo, runId: id, gh });
    if (
      String(info.id) !== id || info.path !== WORKFLOW_PATHS[workflow] ||
      info.event !== 'workflow_dispatch' || info.conclusion !== 'success' ||
      info.head_branch !== 'master' || info.head_repository?.full_name !== repo ||
      !/^[a-f0-9]{40}$/.test(info.head_sha) || (headSha && info.head_sha !== headSha) ||
      !isCleanSeedRun(workflow, { id, headSha: info.head_sha, title: info.display_title })
    ) continue;

    const pages = JSON.parse(gh([
      'api', '--paginate', '--slurp', `repos/${repo}/actions/runs/${id}/artifacts?per_page=100`,
    ]));
    const available = pages.flatMap((page) => page.artifacts);
    const artifacts = {};
    for (const name of requiredArtifacts) {
      const matches = available.filter((a) => a.name === name && a.expired === false);
      if (matches.length !== 1) break;
      const { id: artifactId, digest, workflow_run: run } = matches[0];
      if (
        String(run?.id) !== id || run.head_branch !== 'master' || run.head_sha !== info.head_sha ||
        !RUN_ID_RE.test(String(artifactId)) || !/^sha256:[a-f0-9]{64}$/.test(digest)
      ) break;
      artifacts[name] = { id: String(artifactId), digest };
    }
    if (Object.keys(artifacts).length === requiredArtifacts.length)
      return { runId: id, sha: info.head_sha, artifacts };
  }
  if (requested) {
    const marker = workflow === 'release' ? 'a matching clean-v1 marker and ' : '';
    throw Error(`seed_run_id ${requested} must be a prior green master ${workflow} with ${marker}verified seed artifacts`);
  }
  return null;
}

export function resolvePreparePlan(plan, options) {
  if (!plan.build_ci_sdk || plan.bootstrap_mode === 'full')
    return { ...plan, bootstrap_mode: 'full', seed: null };
  const seed = resolveSeedRun({
    ...options, workflow: 'prepare', requiredArtifacts: [`ci-sdk-${CI_SDK_PLATFORM}`],
  });
  if (!seed && plan.bootstrap_mode === 'seed') throw Error('no eligible green master Prepare seed');
  return { ...plan, bootstrap_mode: seed ? 'seed' : 'full', seed };
}
