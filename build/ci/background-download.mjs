/**
 * Downloads workflow artifacts while the job's next steps run. Installing the MinGW toolchain on a
 * Windows runner takes about as long as fetching the SDK it will package, and needs none of it.
 *
 * start launches a detached worker whose result, log and pid live in RUNNER_TEMP; wait blocks for it,
 * prints the log and fails the step if any download failed or the worker died.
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
  const base = path.resolve(temp, `download-${name}`);
  return { status: `${base}.json`, log: `${base}.log`, pid: `${base}.pid`, request: `${base}.request.json` };
};

function download([command, ...prefix], { runId, artifact }, dir, out) {
  return new Promise((resolve) => {
    const args = [...prefix, 'run', 'download', runId, '--name', artifact, '--dir', dir];
    const child = childProcess.spawn(command, args, { stdio: ['ignore', out, out] });
    child.on('error', (error) => resolve(`${artifact}: ${error.message}`));
    child.on('close', (code, signal) => resolve(code === 0 ? '' : `${artifact} of run ${runId}: gh exited ${signal || code}`));
  });
}

/** actions/download-artifact retries on its own, `gh run download` does not. */
export const DOWNLOAD_ATTEMPTS = 3;
async function downloadWithRetries(gh, entry, dir, out, retryMs) {
  for (let attempt = 1; ; attempt++) {
    const failure = await download(gh, entry, dir, out);
    if (!failure || attempt === DOWNLOAD_ATTEMPTS) return failure;
    fs.writeSync(out, `${failure}; trying again\n`);
    await sleep(retryMs);
  }
}

// ShellExecute starts a process without handing it any handle. Everything else inherits: Node's
// spawn, and Start-Process as soon as it redirects output, pass on every inheritable handle, the
// pipes the Actions runner reads the step from included. The runner waits for those to close and
// then kills the process tree. PowerShell itself inherits them, but is gone before this returns.
const LAUNCH = `$ErrorActionPreference = 'Stop'
$start = [Diagnostics.ProcessStartInfo]::new($env:CI_DOWNLOAD_NODE, $env:CI_DOWNLOAD_ARGS)
$start.UseShellExecute = $true
$start.WindowStyle = 'Hidden'
$start.WorkingDirectory = $env:CI_DOWNLOAD_CWD
[Console]::Out.Write([Diagnostics.Process]::Start($start).Id)`;

function launchWindows(args) {
  const { status, stdout, stderr, error } = childProcess.spawnSync(
    'powershell.exe',
    ['-NoLogo', '-NoProfile', '-NonInteractive', '-Command', LAUNCH],
    {
      encoding: 'utf8',
      windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe'],
      env: {
        ...process.env,
        CI_DOWNLOAD_NODE: process.execPath,
        // A backslash before the closing quote would escape it.
        CI_DOWNLOAD_ARGS: args.map((arg) => `"${arg.replace(/\\+$/, '$&$&')}"`).join(' '),
        CI_DOWNLOAD_CWD: process.cwd(),
      },
    },
  );
  if (error || status !== 0 || !/^\d+$/.test(stdout))
    throw Error(`cannot start the background download: ${error?.message || stderr || `powershell exited ${status}`}`);
  return Number(stdout);
}

function launch(args, log) {
  if (process.platform === 'win32') return launchWindows(args);
  const out = fs.openSync(log, 'a');
  const child = childProcess.spawn(process.execPath, args, { detached: true, stdio: ['ignore', out, out] });
  fs.closeSync(out);
  child.unref();
  return child.pid;
}

/** `gh` is the command and any leading arguments of the GitHub CLI. */
export function startDownload({ name, artifacts, dir = '.', temp = process.env.RUNNER_TEMP, gh = ['gh'], retryMs = 5000 }) {
  const { status, log, pid, request } = files(name, temp);
  const list = parseArtifactList(artifacts);
  if (!list.length) throw Error('no artifacts to download');
  ensureDir(dir);
  for (const stale of [status, pid]) fs.rmSync(stale, { force: true });
  fs.writeFileSync(log, '');
  fs.writeFileSync(request, JSON.stringify({ list, dir: path.resolve(dir), gh, retryMs }));
  fs.writeFileSync(pid, String(launch([script, name, path.resolve(temp)], log)));
  return list;
}

// Without a readable pid file there is nothing to check, and the timeout decides.
function workerDied(pidFile) {
  let pid;
  try {
    pid = Number(fs.readFileSync(pidFile, 'utf8'));
  } catch {
    return false;
  }
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return false;
  } catch (error) {
    return error.code === 'ESRCH';
  }
}

export async function waitDownload({
  name,
  temp = process.env.RUNNER_TEMP,
  timeoutMs = 20 * 60_000,
  pollMs = 500,
  print = (text) => process.stdout.write(text),
}) {
  const { status, log, pid } = files(name, temp);
  const fail = (reason) => {
    if (fs.existsSync(log)) print(fs.readFileSync(log, 'utf8'));
    throw Error(`background download '${name}' ${reason}; its log is ${log}`);
  };
  const deadline = Date.now() + timeoutMs;
  while (!fs.existsSync(status)) {
    // The status may have appeared between the two checks, just before a normal exit.
    if (workerDied(pid) && !fs.existsSync(status)) fail('died without reporting a result');
    if (Date.now() > deadline) fail('did not finish');
    await sleep(pollMs);
  }
  const { failures, seconds } = JSON.parse(fs.readFileSync(status, 'utf8'));
  if (failures.length) fail(`failed: ${failures.join('; ')}`);
  print(fs.readFileSync(log, 'utf8'));
  return seconds;
}

// The worker: background-download.mjs <name> <temp>
if (process.argv[1] && fs.realpathSync(process.argv[1]) === fs.realpathSync(script)) {
  const { status, log, request } = files(process.argv[2], process.argv[3]);
  const started = Date.now();
  let failures;
  try {
    const { list, dir, gh, retryMs } = JSON.parse(fs.readFileSync(request, 'utf8'));
    const out = fs.openSync(log, 'a');
    failures = (await Promise.all(list.map((entry) => downloadWithRetries(gh, entry, dir, out, retryMs)))).filter(Boolean);
  } catch (err) {
    failures = [String(err)];
  }
  // Renamed into place so wait never reads half a file.
  fs.writeFileSync(status + '.tmp', JSON.stringify({ failures, seconds: Math.round((Date.now() - started) / 1000) }));
  fs.renameSync(status + '.tmp', status);
}
