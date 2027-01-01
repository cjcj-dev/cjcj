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
 *    the newest complete one built with the SAME repos.llvm.sha (pins-bump PRs keep
 *    building before Prepare reruns). LLVM intrinsics/ABI are not forward-compatible,
 *    so a fallback across an LLVM pin change (or with unreadable pins) fails closed.
 *  - Auto and publish never pick a Prepare dispatched with source_refs (run-name tagged
 *    '[override: ...]'); such bases do not match build/pins.json.
 *  - Explicit ids are validated (workflow path + success + required artifacts)
 *    and never silently replaced.
 *  - Outside publishing, a Prepare run that is red only because optional LLVM cache
 *    warmers (llvm-probe-* / llvm-shard-*) did not succeed still counts: see
 *    prepareRunConclusionError.
 *  - CI attestation for publishing: an explicit or the newest successful
 *    push-triggered ci.yml run for this commit or matching master sources.
 */

import childProcess from 'node:child_process';
import { loadPins } from '../common.mjs';
import { ciFingerprint, sameSource, sourceFingerprint } from '../lib/source-fingerprint.mjs';
import { CI_HOSTS, CI_SDK_PLATFORM, WORKFLOW_PATHS } from './config.mjs';
import { RUN_ID_RE } from './plans.mjs';

const MAX_CAPTURE_BYTES = 256 * 1024 * 1024;
// Smaller pages and filter=latest keep /actions/runs/{id}/jobs below GitHub's 10s backend
// timeout on large multi-attempt Release runs (observed HTTP 502 on 73-job 3-attempt runs).
export const JOBS_PER_PAGE = 20;
export const GH_RETRY_MAX_ATTEMPTS = 3;
const TRANSIENT_GH_HTTP_RE = /\bHTTP(?:\/[\d.]+)?\s+50[0234]\b/i;
const sleepSync = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

export function isTransientGhError(error) {
  const text = `${error?.message ?? error ?? ''}\n${error?.stderr ?? ''}`;
  return TRANSIENT_GH_HTTP_RE.test(text);
}

export function runGhOnce(args, { cmd = 'gh', env } = {}) {
  const result = childProcess.spawnSync(cmd, args, {
    stdio: ['ignore', 'pipe', 'pipe'],
    encoding: 'utf8',
    maxBuffer: MAX_CAPTURE_BYTES,
    ...(env ? { env } : {}),
  });
  if (result.stderr) process.stderr.write(result.stderr);
  if (result.error) throw result.error;
  if (result.status !== 0) {
    const detail = (result.stderr ?? '').trim();
    const error = Error(
      [cmd, ...args].join(' ') +
        ' exited ' +
        (result.signal || result.status) +
        (detail ? `: ${detail}` : ''),
    );
    error.stderr = result.stderr ?? '';
    error.stdout = result.stdout ?? '';
    error.status = result.status;
    throw error;
  }
  return result.stdout;
}

export function createGh({
  exec = runGhOnce,
  maxAttempts = GH_RETRY_MAX_ATTEMPTS,
  backoffMs = (attempt) => 2000 * 2 ** (attempt - 1),
  sleep = sleepSync,
  log = (msg) => process.stderr.write(`${msg}\n`),
} = {}) {
  return (args) => {
    for (let attempt = 1; ; attempt++) {
      try {
        return exec(args);
      } catch (error) {
        if (!isTransientGhError(error) || attempt >= maxAttempts) throw error;
        const delay = backoffMs(attempt);
        const target = args.find((arg) => arg.startsWith('repos/')) ?? args.join(' ');
        log(`gh api ${target} failed with transient HTTP 5xx (attempt ${attempt}/${maxAttempts}), retrying in ${delay}ms`);
        sleep(delay);
      }
    }
  };
}

export const defaultGh = createGh();
// Newest runs scanned per auto-selection query. A streak of fast/subset Release runs (or red
// Prepare runs) longer than this would hide the last eligible run, so use the REST maximum
// page size: one request, no unbounded --paginate walk.
export const AUTO_SCAN_LIMIT = 100;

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
    `repos/${repo}/actions/runs/${runId}/jobs?per_page=${JOBS_PER_PAGE}&filter=latest`,
    '--jq',
    '.jobs[] | {id, run_attempt, name, conclusion, steps: [(.steps // [])[] | {name, conclusion}]}',
  ]);
  return out
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean)
    .map((line) => JSON.parse(line));
}

const SHA_RE = /^[0-9a-f]{40}$/;

/**
 * Prepare jobs that only warm the LLVM sccache for native-base-<host>. They are
 * continue-on-error, and native-base rebuilds whatever a missing shard would have cached.
 * continue-on-error only covers a job that ran, though: when GitHub never hands one of these
 * jobs to a hosted runner ("The job was not acquired by Runner of type hosted even after
 * multiple attempts", seen on macOS) the job ends cancelled and the whole run ends red even
 * though every artifact was built.
 */
export const PREPARE_CACHE_WARMER_JOB_RE = /^llvm-(?:probe|shard)-([a-z0-9]+(?:-[a-z0-9]+)*)(?: \(\d+\))?$/;
const PASSING_JOB_CONCLUSIONS = new Set(['success', 'skipped']);
const TOLERATED_PREPARE_CONCLUSIONS = new Set(['failure', 'cancelled']);

/**
 * Null when a completed Prepare run can be consumed, else the reason it cannot. A green run
 * always can; a red one only when it lists failed jobs, every one of them is an optional LLVM
 * cache warmer, and native-base-<platform> succeeded for each warmer's platform (so a run
 * cancelled while warmers were still running is rejected). Callers still check artifacts.
 */
export function prepareRunConclusionError({ repo, runId, conclusion, gh = defaultGh }) {
  if (conclusion === 'success') return null;
  const expected = `conclusion is '${conclusion}', expected 'success'`;
  if (!TOLERATED_PREPARE_CONCLUSIONS.has(conclusion)) return expected;
  const jobs = listRunJobs({ repo, runId, gh });
  const failed = jobs.filter((job) => !PASSING_JOB_CONCLUSIONS.has(job.conclusion));
  if (!failed.length) return `${expected} (no failed job listed)`;
  const blocking = failed.filter((job) => !PREPARE_CACHE_WARMER_JOB_RE.test(String(job.name ?? '')));
  if (blocking.length) return `${expected} (${blocking.map((job) => `${job.name}: ${job.conclusion}`).join(', ')})`;
  const builtBases = new Set(jobs.filter((job) => job.conclusion === 'success').map((job) => job.name));
  const unbuilt = [...new Set(failed.map((job) => `native-base-${PREPARE_CACHE_WARMER_JOB_RE.exec(job.name)[1]}`))]
    .filter((name) => !builtBases.has(name));
  if (unbuilt.length) return `${expected} (cache warmers failed and ${unbuilt.join(', ')} did not succeed)`;
  return null;
}

/** Attempts a run may reach through automatic reruns; the first, manual one included. */
export const MAX_UNACQUIRED_ATTEMPTS = 3;
const NOT_ACQUIRED_RE = /^The job was not acquired by Runner of type hosted\b/;
const RERUNNABLE_WORKFLOWS = new Set([WORKFLOW_PATHS.prepare, WORKFLOW_PATHS.release]);
const RERUNNABLE_CONCLUSIONS = new Set(['failure', 'cancelled']);

/**
 * Why a red run must not be rerun, or null when all that went wrong is that GitHub had no hosted
 * runner to give. It gives up on a queued job after 15 minutes, before the job's own
 * timeout-minutes starts, and ends it cancelled with no steps. A cancellation by a person looks
 * the same in the job list, so only the annotation GitHub leaves on the job counts.
 *
 * Reads the target run's live status, conclusion and run_attempt before inspecting filter=latest
 * jobs so a replayed or delayed workflow_run event from an earlier attempt cannot act on a later
 * attempt's jobs or push the run past MAX_UNACQUIRED_ATTEMPTS.
 */
export function unacquiredRerunError({ repo, runId, attempt, gh = defaultGh }) {
  if (!repo) throw Error('GITHUB_REPOSITORY is required to rerun unacquired jobs');
  if (!(Number.isInteger(attempt) && attempt > 0)) throw Error(`invalid run attempt '${attempt}'`);
  const run = runInfo({ repo, runId, gh });
  if (!RERUNNABLE_WORKFLOWS.has(run?.path)) {
    return `workflow '${run?.path}' is not eligible for unacquired reruns`;
  }
  const currentAttempt = run?.run_attempt;
  if (!(Number.isInteger(currentAttempt) && currentAttempt > 0)) {
    throw Error(`run ${runId} has invalid run_attempt '${currentAttempt}'`);
  }
  if (currentAttempt !== attempt) {
    return `stale event for attempt ${attempt} (current attempt is ${currentAttempt})`;
  }
  if (run.status !== 'completed') {
    return `run status is '${run.status}', expected 'completed'`;
  }
  if (!RERUNNABLE_CONCLUSIONS.has(run.conclusion)) {
    return `run conclusion is '${run.conclusion}', expected 'failure' or 'cancelled'`;
  }
  if (currentAttempt >= MAX_UNACQUIRED_ATTEMPTS) {
    return `attempt ${currentAttempt} of at most ${MAX_UNACQUIRED_ATTEMPTS}`;
  }
  const jobs = listRunJobs({ repo, runId, gh });
  if (jobs.some((job) => job.run_attempt !== undefined && job.run_attempt > currentAttempt)) {
    return `stale event for attempt ${attempt} (jobs moved past attempt ${currentAttempt})`;
  }
  const failed = jobs.filter((job) => !PASSING_JOB_CONCLUSIONS.has(job.conclusion));
  if (!failed.length) return 'no failed job listed';
  // Such a Prepare is usable as it is (prepareRunConclusionError), and the native bases depend on
  // the warmers: a rerun would build them all over again.
  if (failed.every((job) => PREPARE_CACHE_WARMER_JOB_RE.test(job.name))) return 'only optional cache warmers did not pass';
  const ran = failed.filter((job) => job.conclusion !== 'cancelled' || job.steps.length);
  if (ran.length) return `failed on a runner: ${ran.map((job) => job.name).join(', ')}`;
  const other = failed.filter((job) => !gh(['api', `repos/${repo}/check-runs/${job.id}/annotations`, '--jq', '.[].message'])
    .split(/\r?\n/).some((message) => NOT_ACQUIRED_RE.test(message)));
  if (other.length) return `cancelled for another reason: ${other.map((job) => job.name).join(', ')}`;
  return null;
}

/** Reruns the jobs that never got a runner, with their dependents; returns why not, or null. */
export function rerunUnacquired({ repo, runId, attempt, gh = defaultGh }) {
  const error = unacquiredRerunError({ repo, runId, attempt, gh });
  if (!error) gh(['run', 'rerun', String(runId), '--failed', '--repo', repo]);
  return error;
}

/**
 * Paths that no build reads: root Markdown, docs/ and the regression suites directly under
 * tests/ (run by tests/run.py, plus the node tests in tests/sdk_build). This is an allowlist
 * on purpose: bootstrap recipes and new inputs can live anywhere else (build/**, .github/**,
 * new top-level files), so any other path means "different tree". The shared test inputs in
 * tests/{fixtures,integration,gates,soundness}/ are read by package tests and SDK checks, so
 * they stay outside the allowlist.
 */
export const INERT_PATH_RE = /^(?:[^/]+\.md|docs\/.+|tests\/(?!(?:fixtures|integration|gates|soundness)\/).+)$/;
const INERT_STATUSES = new Set(['added', 'modified', 'removed']);
// Compare lists at most 300 files; a full page may be truncated.
const COMPARE_MAX_FILES = 300;

/**
 * Returns true iff `headSha` is strictly ahead of `baseSha` and every changed path is inert
 * (INERT_PATH_RE), so artifacts built at `baseSha` are byte-for-byte what `headSha` builds.
 * Uses Compare so shallow checkouts need no history. Fails closed on API errors, diverged or
 * behind histories, possibly truncated file lists, renames/copies and any unknown path.
 */
export function sameCompilerTree({ repo, baseSha, headSha, gh = defaultGh }) {
  if (![baseSha, headSha].every((sha) => typeof sha === 'string' && SHA_RE.test(sha))) return false;
  if (baseSha === headSha) return true;
  try {
    const data = JSON.parse(gh(['api', `repos/${repo}/compare/${baseSha}...${headSha}`]));
    if (data?.status !== 'ahead' || data.behind_by !== 0 ||
        !Number.isSafeInteger(data.ahead_by) || data.ahead_by <= 0) return false;
    if (!Array.isArray(data.files) || data.files.length === 0 || data.files.length >= COMPARE_MAX_FILES) return false;
    return data.files.every((file) =>
      typeof file?.filename === 'string' && INERT_PATH_RE.test(file.filename) &&
      INERT_STATUSES.has(file.status) && !Object.hasOwn(file, 'previous_filename'));
  } catch {
    return false;
  }
}

/**
 * Lists successful runs of `workflow` (newest first). `display_title` carries user text (the
 * Prepare run-name embeds source_refs), so it is the last TSV column and may contain anything.
 */
function successfulRuns({ repo, workflow, query, gh, conclusions = ['success'] }) {
  const file = WORKFLOW_PATHS[workflow].split('/').pop();
  const status = conclusions.length === 1 ? conclusions[0] : 'completed';
  const out = gh([
    'api',
    `repos/${repo}/actions/workflows/${file}/runs?${query}&status=${status}&per_page=${AUTO_SCAN_LIMIT}`,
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
    .filter((run) => conclusions.includes(run.conclusion) && RUN_ID_RE.test(run.id));
}

/** repos.llvm.sha of a build/pins.json text, or null when absent or unparsable. */
export function llvmPinOf(text) {
  try {
    const sha = JSON.parse(text)?.repos?.llvm?.sha;
    return typeof sha === 'string' && sha ? sha : null;
  } catch {
    return null;
  }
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
 * @param {boolean} o.preferPins auto: prefer a pins-matching run, else the newest complete one whose
 *   repos.llvm.sha equals the checkout's (CI); never falls back across an LLVM pin change
 * @param {string[]} o.requiredArtifacts unexpired artifacts the run must hold (auto and explicit ids)
 *
 * Unless `publish` is set, a run that is red only because optional LLVM cache warmers did not
 * succeed is accepted (prepareRunConclusionError); publishing still requires a green run.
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
    const run = assertWorkflowRun({ repo, runId: value, workflow: 'prepare', requireSuccess: publish, label: 'prepare_run_id', gh });
    const conclusionError = publish ? null : prepareRunConclusionError({ repo, runId: value, conclusion: run.conclusion, gh });
    if (conclusionError) throw Error(`prepare_run_id run ${value} ${conclusionError}`);
    const error = prepareProvenanceError(run);
    if (publish && error) throw Error(`prepare_run_id ${value}: ${error}`);
    const missing = missingArtifacts({ repo, runId: value, requiredArtifacts, gh });
    if (missing.length) throw Error(`prepare_run_id ${value} is missing unexpired artifacts: ${missing.join(', ')}`);
    return { runId: value, reason: 'explicit' };
  }
  const wanted = matchPins || preferPins ? canonicalJson(pinsText) : null;
  const wantedLlvm = preferPins ? llvmPinOf(pinsText) : null;
  if (preferPins && !wantedLlvm) throw Error('checkout build/pins.json has no repos.llvm.sha; cannot select a CI Prepare base');
  const pinsCache = new Map();
  const samePins = (run) => {
    if (!pinsCache.has(run.headSha)) {
      let result;
      try {
        const text = pinsAt({ repo, sha: run.headSha, gh });
        result = { same: canonicalJson(text) === wanted, llvm: llvmPinOf(text) };
      } catch (error) {
        result = { error: error.message };
      }
      pinsCache.set(run.headSha, result);
    }
    return pinsCache.get(run.headSha);
  };
  const rejected = [];
  let fallback = null;
  let llvmChanged = false;
  const conclusions = publish ? ['success'] : ['success', ...TOLERATED_PREPARE_CONCLUSIONS];
  for (const run of successfulRuns({ repo, workflow: 'prepare', query: 'branch=master', gh, conclusions })) {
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
    if (preferPins && !samePins(run).same) {
      // With a fallback in hand, only a pins-matching run can still win: skip its artifact lookup otherwise.
      if (fallback) continue;
      const { error, llvm } = samePins(run);
      if (error) {
        rejected.push(`${run.id}: unreadable pins (${error})`);
        continue;
      }
      if (llvm !== wantedLlvm) {
        llvmChanged = true;
        rejected.push(`${run.id}: repos.llvm.sha ${llvm ?? 'missing'} differs from checkout ${wantedLlvm}`);
        continue;
      }
    }
    const missing = missingArtifacts({ repo, runId: run.id, requiredArtifacts, gh });
    if (missing.length) {
      rejected.push(`${run.id}: missing ${missing.join(', ')}`);
      continue;
    }
    const conclusionError = prepareRunConclusionError({ repo, runId: run.id, conclusion: run.conclusion, gh });
    if (conclusionError) {
      rejected.push(`${run.id}: ${conclusionError}`);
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
    log(`PREPARE_AUTO run_id=${fallback.id} head_sha=${fallback.headSha} (no complete run matches build/pins.json; newest complete run with the same LLVM pin)`);
    return { runId: fallback.id, reason: 'auto-latest' };
  }
  if (llvmChanged) {
    throw Error(
      `LLVM pin changed: build/pins.json repos.llvm.sha=${wantedLlvm} but no complete green master Prepare run was built with it ` +
        '(LLVM intrinsics/ABI are not forward-compatible, so an older native base must not be reused)' +
        (rejected.length ? ` (rejected: ${rejected.join('; ')})` : '') +
        '; dispatch Prepare on master first (gh workflow run prepare.yml --ref master) and re-run CI, ' +
        `or pass prepare_run_id of a Prepare built with llvm=${wantedLlvm}`,
    );
  }
  throw Error(
    'no successful master Prepare run' +
      (matchPins ? ' matching build/pins.json' : '') +
      (requiredArtifacts.length ? ' with all required artifacts' : '') +
      (rejected.length ? ` (rejected: ${rejected.join('; ')})` : '') +
      '; run Prepare first or pass an explicit prepare_run_id',
  );
}

function greenPushes({ repo, query, gh }) {
  return successfulRuns({ repo, workflow: 'ci', query: query + '&event=push&exclude_pull_requests=true', gh })
    .filter(run => run.event === 'push' && run.path === WORKFLOW_PATHS.ci && SHA_RE.test(run.headSha));
}

// A fast run can't vouch for another fast run. Look through it to a real build
// on the trusted push branch, never a PR run from a similarly named fork.
export function ciGate({
  repo, sha, base, branch, event, currentRunId, gh = defaultGh,
  fingerprint = sourceFingerprint,
  testFingerprint = fingerprint === sourceFingerprint ? ciFingerprint : fingerprint,
  log = () => {},
}) {
  const source_fingerprint = fingerprint(sha);
  const full = { source_fingerprint, skip_build: false };
  if (!['push', 'pull_request'].includes(event) || !repo || !branch || !SHA_RE.test(base) || /^0+$/.test(base)) return full;
  try {
    if (fingerprint(base) !== source_fingerprint) return full;
    if (testFingerprint(base) !== testFingerprint(sha)) return full;
    for (const ref of new Set([branch, 'master'])) {
      const runs = greenPushes({ repo, query: 'branch=' + encodeURIComponent(ref), gh });
      for (const run of runs) {
        if (run.head_branch !== ref || run.id === currentRunId || fingerprint(run.headSha) !== source_fingerprint) continue;
        if (testFingerprint(run.headSha) !== testFingerprint(sha)) continue;
        const jobs = listRunJobs({ repo, runId: run.id, gh });
        if (CI_HOSTS.every(({ platform }) => jobs.some(job =>
          job.name.startsWith('build-and-smoke (' + platform + ',') && job.conclusion === 'success'))) {
          log(`CI run ${run.id} verified ${source_fingerprint}`);
          return { source_fingerprint, skip_build: true };
        }
      }
    }
  } catch (error) {
    log(`Cannot verify prior CI, running full checks: ${error.message}`);
  }
  return full;
}

/** Prefer the exact push. Only a master push can attest a different commit. */
export function resolveCiAttestation({ repo, sha, requested = '', requirePush = false, requiredArtifacts = [], gh = defaultGh, fingerprint = sourceFingerprint }) {
  if (!repo) throw Error('GITHUB_REPOSITORY or --repo is required to resolve the CI attestation');
  if (!SHA_RE.test(sha)) throw Error(`invalid commit sha '${sha}' for CI attestation`);
  if (requested) {
    const info = assertWorkflowRun({ repo, runId: requested, workflow: 'ci', label: 'resume.ci', gh });
    if (info.head_sha !== sha && !(info.head_branch === 'master' && info.event === 'push' && sameSource(sha, info.head_sha, fingerprint)))
      throw Error(`resume.ci run ${requested} attests ${info.head_sha}, not ${sha}`);
    if (requirePush && info.event !== 'push') {
      throw Error(`resume.ci run ${requested} was triggered by '${info.event}', expected 'push'`);
    }
    const missing = missingArtifacts({ repo, runId: requested, requiredArtifacts, gh });
    if (missing.length) throw Error(`resume.ci run ${requested} is missing artifacts: ${missing.join(', ')}`);
    return requested;
  }
  let incomplete;
  const complete = run => {
    const missing = missingArtifacts({ repo, runId: run.id, requiredArtifacts, gh });
    if (missing.length) incomplete ??= { id: run.id, missing };
    return !missing.length;
  };
  const exact = greenPushes({ repo, query: `head_sha=${sha}`, gh })
    .find(run => run.headSha === sha && complete(run));
  if (exact) return exact.id;
  const match = greenPushes({ repo, query: 'branch=master', gh })
    .find(run => run.head_branch === 'master' && sameSource(sha, run.headSha, fingerprint) && complete(run));
  if (match) return match.id;
  if (incomplete) {
    const { id, missing } = incomplete;
    throw Error(`CI run ${id} is missing ci-sdk artifacts: ${missing.map(name => name.replace(/^ci-sdk-/, '')).join(', ')}`);
  }
  throw Error(`no successful CI run for ${sha}; publishing requires a green push-triggered ci.yml run on this commit or matching master sources`);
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
    if (isOverrideRun(run) || /\[(?:fast|incremental)\]|\[(?:resume|subset):/.test(run.display_title)) continue;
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
  // No CI SDK is built, so no seed is needed: never scan runs, not even for bootstrap_mode=seed.
  if (plan.native_only)
    return { ...plan, bootstrap_mode: 'full', seed: null, bootstrap_mode_arm64: 'full', seed_arm64: null };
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
