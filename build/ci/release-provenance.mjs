import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { WORKFLOW_PATHS } from './config.mjs';
import { RUN_ID_RE, isPlatformSubset, parseReleaseMode, parseResume } from './plans.mjs';
import { assertWorkflowRun, defaultGh, isOverrideRun } from './runs.mjs';

// The plan writes this before builds start, so a failed smoke run still has
// complete provenance. GitHub's display_title only says "[resume: enabled]".
export function releaseProvenance(plan, inputs, { runId, sha, fingerprint }) {
  return {
    schema: 1, run_id: runId, head_sha: sha, source_fingerprint: fingerprint(sha),
    version: inputs.version, mode: plan.mode, bootstrap: plan.bootstrap_mode,
    platforms: inputs.platforms ?? '', resume: inputs.resume ?? '',
    prepare_run_id: plan.prepare_run_id, seed_run_id: plan.seed_run_id,
  };
}

function readProvenance(repo, runId, gh) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'release-provenance-'));
  try {
    gh(['run', 'download', runId, '--repo', repo, '--name', 'release-provenance', '--dir', dir]);
    return JSON.parse(fs.readFileSync(path.join(dir, 'release-provenance.json'), 'utf8'));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// Validate each edge, including shared host/cross parents, without trusting a
// caller-supplied title or fingerprint. A parent may have failed a later smoke
// job: the child already checked and downloaded its required artifacts.
export function verifyReleaseProvenance({ repo, runId, sha, version, fingerprint, gh = defaultGh }) {
  if (!/^[0-9a-f]{40}$/.test(sha)) throw Error('invalid promotion target SHA');
  const target = fingerprint(sha);
  if (!/^[0-9a-f]{64}$/.test(target) || !version) throw Error('missing release source_fingerprint or version');
  const active = new Set();
  const verified = new Map();
  function visit(id, workflow, label) {
    const fail = reason => { throw Error(`${label} run ${id} ${reason}`); };
    if (typeof id !== 'string' || !RUN_ID_RE.test(id)) fail('has invalid provenance run id');
    if (active.has(id)) fail('has a cyclic resume chain');
    if (verified.has(id)) {
      const parent = verified.get(id);
      if (parent.path !== WORKFLOW_PATHS[workflow]) fail('has conflicting workflow references');
      if (label === 'seed' && parent.conclusion !== 'success') fail('expected a successful seed');
      return parent;
    }
    active.add(id);
    const prepare = workflow === 'prepare';
    const run = assertWorkflowRun({ repo, runId: id, workflow, label, gh,
      requireSuccess: prepare || id === runId || label === 'seed' });
    if (run.status !== 'completed') fail(`status is '${run.status}', expected 'completed'`);
    if (!['success', 'failure'].includes(run.conclusion) || run.head_branch !== 'master' ||
        run.event !== 'workflow_dispatch' || run.head_repository?.full_name !== repo)
      fail('expected a completed master dispatch in this repository');
    if (Object.entries(run.inputs ?? {}).some(([key, value]) =>
      key.startsWith('skip_') && ![false, 'false', ''].includes(value))) fail('has unverified skip inputs');
    if (!/^[a-f0-9]{40}$/.test(run.head_sha) || fingerprint(run.head_sha) !== target)
      fail('source_fingerprint mismatch');
    if (prepare) {
      if (isOverrideRun(run) || run.display_title !== 'Prepare') fail('has unverified Prepare overrides');
    } else {
      const title = run.display_title?.trim();
      if (!/^Release(?:\s+\[(?:resume: enabled|override: prepare|override: seed)\])*$/.test(title))
        fail('is not a clean all-platform build');
      const data = readProvenance(repo, id, gh);
      const keys = ['schema', 'run_id', 'head_sha', 'source_fingerprint', 'version', 'mode',
        'bootstrap', 'platforms', 'resume', 'prepare_run_id', 'seed_run_id'];
      if (data?.schema !== 1 || data.run_id !== id || data.head_sha !== run.head_sha ||
          data.source_fingerprint !== target || data.version !== version ||
          keys.some(key => !Object.hasOwn(data, key)) || Object.keys(data).length !== keys.length)
        fail('has missing or inconsistent provenance, version or source_fingerprint');
      if (typeof data.mode !== 'string' || !data.mode.trim() || parseReleaseMode(data.mode).mode === 'fast' ||
          !['seed', 'full'].includes(data.bootstrap) || typeof data.platforms !== 'string' ||
          isPlatformSubset(data.platforms) || typeof data.resume !== 'string')
        fail('is not a clean all-platform build');
      const resume = parseResume(data.resume);
      if (title.includes('[resume: enabled]') !== Boolean(Object.keys(resume).length) || resume.ci ||
          (title.includes('[override: seed]') && !data.seed_run_id))
        fail('has unverified resume or seed metadata');
      visit(data.prepare_run_id, 'prepare', 'prepare');
      for (const [key, upstream] of Object.entries(resume)) {
        const fromPrepare = key === 'stage2' && upstream === data.prepare_run_id;
        visit(upstream, fromPrepare ? 'prepare' : 'release', key);
      }
      if (data.seed_run_id !== '') visit(data.seed_run_id, 'release', 'seed');
    }
    active.delete(id);
    verified.set(id, run);
    return run;
  }
  return visit(runId, 'release', 'promote_run_id');
}
