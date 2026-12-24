/**
 * Downloads workflow artifacts while the job's next steps run. Installing the MinGW toolchain on a
 * Windows runner takes about as long as fetching the SDK it will package, and needs none of it.
 *
 * start spawns a detached process whose result and log live in RUNNER_TEMP; wait blocks for it,
 * prints the log and fails the step if any download failed.
 */
import childProcess from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { ensureDir } from '../common.mjs';
import { RUN_ID_RE } from './plans.mjs';

const script = import.meta.filename;

/** `<run id> <artifact>` lines; blank lines are skipped, so a workflow can leave entries out. */
export function parseArtifactList(text) {
  return String(text || '').split('\n').map((line) => line.trim()).filter(Boolean).map((line) => {
    const [runId, artifact, extra] = line.split(/\s+/);
    if (!RUN_ID_RE.test(runId) || !/^[A-Za-z0-9_.-]+$/.test(artifact || '') || extra)
      throw Error(`artifact list entries are '<run id> <artifact>', got '${line}'`);
    return { runId, artifact };
  });
}

const files = (name, temp) => {
  if (!/^[a-z0-9-]+$/.test(name || '')) throw Error('invalid background download name: ' + name);
  if (!temp) throw Error('RUNNER_TEMP is not set');
  return { status: path.join(temp, `download-${name}.json`), log: path.join(temp, `download-${name}.log`) };
};

function download(gh, { runId, artifact }, dir) {
  return new Promise((resolve) => {
    const child = childProcess.spawn(gh, ['run', 'download', runId, '--name', artifact, '--dir', dir], { stdio: 'inherit' });
    child.on('error', (error) => resolve(`${artifact}: ${error.message}`));
    child.on('close', (code, signal) => resolve(code === 0 ? '' : `${artifact} of run ${runId}: gh exited ${signal || code}`));
  });
}

export function startDownload({ name, artifacts, dir = '.', temp = process.env.RUNNER_TEMP, gh = 'gh' }) {
  const { status, log } = files(name, temp);
  const list = parseArtifactList(artifacts);
  if (!list.length) throw Error('no artifacts to download');
  ensureDir(dir);
  fs.rmSync(status, { force: true });
  const out = fs.openSync(log, 'w');
  const request = JSON.stringify({ list, dir: path.resolve(dir), status, gh });
  childProcess.spawn(process.execPath, [script, request], { detached: true, windowsHide: true, stdio: ['ignore', out, out] }).unref();
  fs.closeSync(out);
  return list;
}

export async function waitDownload({ name, temp = process.env.RUNNER_TEMP, timeoutMs = 20 * 60_000, pollMs = 500 }) {
  const { status, log } = files(name, temp);
  const deadline = Date.now() + timeoutMs;
  while (!fs.existsSync(status)) {
    if (Date.now() > deadline) throw Error(`background download '${name}' did not finish; see ${log}`);
    await sleep(pollMs);
  }
  process.stdout.write(fs.readFileSync(log));
  const { failures, seconds } = JSON.parse(fs.readFileSync(status, 'utf8'));
  if (failures.length) throw Error(`background download '${name}' failed: ${failures.join('; ')}`);
  return seconds;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fs.realpathSync(script)) {
  const { list, dir, status, gh } = JSON.parse(process.argv[2]);
  const started = Date.now();
  const failures = (await Promise.all(list.map((entry) => download(gh, entry, dir)))).filter(Boolean);
  // Renamed into place so wait never reads half a file.
  fs.writeFileSync(status + '.tmp', JSON.stringify({ failures, seconds: Math.round((Date.now() - started) / 1000) }));
  fs.renameSync(status + '.tmp', status);
}
