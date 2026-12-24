/**
 * sccache disk caches kept as workflow artifacts, for when actions/cache has none.
 *
 * actions/cache holds 10 GB per repository, evicts the least recently used entry, and only restores
 * entries of the same branch or the default branch. Losing Prepare's `native` entry sends the whole
 * LLDB build, which no LLVM shard compiles, to one runner. Artifacts have neither limit, so
 * native-base also uploads its cache as one and a session that restored nothing starts from the
 * newest. Objects are content-addressed by sccache: an old archive can only miss, never mismatch.
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { ensureDir, extractArchive, rmrf, runCapture } from '../common.mjs';
import { WORKFLOW_PATHS } from './config.mjs';

const gh = (args) => runCapture('gh', args);

/** Usable artifacts named `name`, newest first. Runs of a fork's head never qualify. */
export function selectSccacheArtifacts(artifacts, name) {
  return artifacts
    .filter(({ name: found, expired, workflow_run: run }) =>
      found === name && !expired && run?.id && run.repository_id &&
      run.head_repository_id === run.repository_id)
    .sort((a, b) => Date.parse(b.created_at) - Date.parse(a.created_at));
}

/** Merges the newest Prepare artifact `name` into `dir`; returns its run id, or '' when none fits. */
export function restoreSccacheArtifact({ name, dir, repo = process.env.GITHUB_REPOSITORY, call = gh }) {
  if (!/^[A-Za-z0-9_.-]+$/.test(name || '')) throw Error('invalid sccache artifact name: ' + name);
  if (!dir || !repo) throw Error('sccache-artifact-restore requires --dir and GITHUB_REPOSITORY');
  const listed = JSON.parse(call(['api', `repos/${repo}/actions/artifacts?name=${name}&per_page=20`]));
  for (const { workflow_run: { id } } of selectSccacheArtifacts(listed.artifacts || [], name)) {
    const run = JSON.parse(call(['api', `repos/${repo}/actions/runs/${id}`]));
    // `path` may carry an @ref suffix.
    if (String(run.path).split('@')[0] !== WORKFLOW_PATHS.prepare) continue;
    const tmp = fs.mkdtempSync(path.join(process.env.RUNNER_TEMP || os.tmpdir(), 'sccache-artifact-'));
    try {
      call(['run', 'download', String(id), '--repo', repo, '--name', name, '--dir', tmp]);
      ensureDir(dir);
      extractArchive(path.join(tmp, 'sccache.tar'), dir);
    } finally {
      rmrf(tmp);
    }
    return String(id);
  }
  return '';
}
