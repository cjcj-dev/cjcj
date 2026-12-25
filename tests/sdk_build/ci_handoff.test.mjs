import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { setTimeout as sleep } from 'node:timers/promises';
import { extractArchive, extractTarCommand, isZstdFile, repo, tar, zstdExtractCommand, zstdPackCommand } from '../../build/common.mjs';
import { restoreSccacheArtifact, selectSccacheArtifacts } from '../../build/ci/sccache-artifact.mjs';
import { DOWNLOAD_ATTEMPTS, parseArtifactList, startDownload, waitDownload } from '../../build/ci/background-download.mjs';
import { packZstd } from '../../build/ci/zstd-tar.mjs';
import { parallelZipCommand, sevenZip } from '../../build/package/layout.mjs';

const scratch = (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ci-handoff-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }));
  return dir;
};
const read = (file) => fs.readFileSync(path.join(repo, file), 'utf8');
const exec = ([command, args]) => childProcess.spawnSync(command, args, { encoding: 'utf8' });

function tree(dir) {
  fs.mkdirSync(path.join(dir, 'bin'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'bin/tool'), 'x'.repeat(300_000), { mode: 0o755 });
  fs.writeFileSync(path.join(dir, 'empty'), '');
}

test('a --zstd archive keeps its .tar name and unpacks like a plain one', (t) => {
  const dir = scratch(t);
  tree(path.join(dir, 'in'));
  for (const flags of [['--zstd'], []]) {
    const archive = path.join(dir, `a${flags.length}.tar`);
    const packed = exec([process.execPath, [path.join(repo, 'build/setup.mjs'), 'pack', ...flags, '--archive', archive, '--dir', path.join(dir, 'in')]]);
    assert.equal(packed.status, 0, packed.stderr);
    assert.equal(isZstdFile(archive), flags.length === 1);
    const out = path.join(dir, `out${flags.length}`);
    extractArchive(archive, out);
    assert.equal(fs.readFileSync(path.join(out, 'bin/tool'), 'utf8').length, 300_000);
    assert.equal(fs.statSync(path.join(out, 'bin/tool')).mode & 0o111, 0o111);
    assert.equal(fs.statSync(path.join(out, 'empty')).size, 0);
  }
});

test('runners without the zstd program stream through Node, in the same format', (t) => {
  const dir = scratch(t);
  tree(path.join(dir, 'in'));
  const archive = path.join(dir, 'a.tar');
  const packed = exec(zstdPackCommand(archive, ['-C', path.join(dir, 'in'), '.'], { native: false }));
  assert.equal(packed.status, 0, packed.stderr);
  assert.ok(isZstdFile(archive));
  fs.mkdirSync(path.join(dir, 'out'));
  const unpacked = exec(zstdExtractCommand(archive, ['-C', path.join(dir, 'out')], { native: false }));
  assert.equal(unpacked.status, 0, unpacked.stderr);
  assert.equal(fs.readFileSync(path.join(dir, 'out/bin/tool'), 'utf8').length, 300_000);
});

test('a truncated archive and a failing tar are errors, not short archives', (t) => {
  const dir = scratch(t);
  tree(path.join(dir, 'in'));
  const archive = path.join(dir, 'a.tar');
  assert.equal(exec(zstdPackCommand(archive, ['-C', path.join(dir, 'in'), '.'], { native: false })).status, 0);
  fs.truncateSync(archive, fs.statSync(archive).size >> 1);
  fs.mkdirSync(path.join(dir, 'out'));
  for (const native of [false, undefined])
    assert.notEqual(exec(zstdExtractCommand(archive, ['-C', path.join(dir, 'out')], { native })).status, 0);
  const missing = path.join(dir, 'missing.tar');
  assert.notEqual(exec(zstdPackCommand(missing, ['-C', path.join(dir, 'nowhere'), '.'], { native: false })).status, 0);
  assert.ok(!fs.existsSync(missing));
});

test('only the content decides, and *.zst stays with tar', (t) => {
  const dir = scratch(t);
  const zst = path.join(dir, 'a.tar.zst');
  fs.writeFileSync(zst, Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0]));
  assert.deepEqual(extractTarCommand(zst, dir), [tar(), ['-xf', zst, '-C', dir]]);
  assert.equal(isZstdFile(path.join(dir, 'missing')), false);
});

const artifact = (id, created_at, extra = {}, run = {}) => ({
  name: 'sccache-native-p', expired: false, created_at,
  workflow_run: { id, repository_id: 1, head_repository_id: 1, ...run }, ...extra,
});

test('sccache artifacts: newest first, never expired and never from a fork', () => {
  const picked = selectSccacheArtifacts([
    artifact(1, '2026-01-01T00:00:00Z'),
    artifact(2, '2026-01-04T00:00:00Z', { expired: true }),
    artifact(3, '2026-01-03T00:00:00Z', {}, { head_repository_id: 2 }),
    artifact(4, '2026-01-02T00:00:00Z'),
    artifact(5, '2026-01-05T00:00:00Z', { name: 'sccache-native-p2' }),
  ], 'sccache-native-p');
  assert.deepEqual(picked.map((a) => a.workflow_run.id), [4, 1]);
});

test('sccache artifacts are taken from Prepare runs only and merged into the cache', (t) => {
  const dir = scratch(t);
  tree(path.join(dir, 'in'));
  const cache = path.join(dir, 'cache');
  fs.mkdirSync(cache);
  fs.writeFileSync(path.join(cache, 'shard-object'), 'kept');
  const downloads = [];
  const call = (args) => {
    if (args[0] === 'run') {
      downloads.push(args[2]);
      const out = args[args.indexOf('--dir') + 1];
      const [command, rest] = zstdPackCommand(path.join(out, 'sccache.tar'), ['-C', path.join(dir, 'in'), '.']);
      assert.equal(childProcess.spawnSync(command, rest).status, 0);
      return '';
    }
    if (args[1].includes('/actions/artifacts?'))
      return JSON.stringify({ artifacts: [artifact(8, '2026-01-02T00:00:00Z'), artifact(7, '2026-01-01T00:00:00Z')] });
    return JSON.stringify({ path: args[1].endsWith('/8') ? '.github/workflows/ci.yml' : '.github/workflows/prepare.yml' });
  };
  assert.equal(restoreSccacheArtifact({ name: 'sccache-native-p', dir: cache, repo: 'o/r', call }), '7');
  assert.deepEqual(downloads, ['7']);
  assert.ok(fs.existsSync(path.join(cache, 'bin/tool')));
  assert.equal(fs.readFileSync(path.join(cache, 'shard-object'), 'utf8'), 'kept');
  assert.equal(restoreSccacheArtifact({ name: 'x', dir: cache, repo: 'o/r', call: () => '{"artifacts":[]}' }), '');
  assert.throws(() => restoreSccacheArtifact({ name: 'x&y', dir: cache, repo: 'o/r', call }), /invalid/);
});

test('Prepare publishes the artifact its sessions fall back to', () => {
  const prepare = read('.github/workflows/prepare.yml');
  assert.equal(prepare.match(/artifact-fallback: 'true'/g).length, 2, 'native-base and the shards');
  assert.match(prepare, /echo "name=sccache-native-\$SCCACHE_PLATFORM"/);
  const action = read('.github/actions/sccache/action.yml');
  const step = action.slice(action.indexOf('- name: Start from the newest sccache artifact'));
  assert.match(step, /^.*\n\s+if: .*steps\.restore\.outputs\.cache-matched-key == ''\n\s+continue-on-error: true/);
  assert.ok(action.indexOf('Start from the newest sccache artifact') < action.indexOf('id: server'));
  assert.match(action, /ARTIFACT_RUN: \$\{\{ steps\.artifact\.outputs\.run \}\}/);
  assert.match(prepare, / && steps\.sccache_archive\.outcome != 'skipped'\n\s+run: rm -f "\$RUNNER_TEMP\/sccache-artifact\/sccache\.tar"/);
});

test('the multi-GB hand-offs are packed with zstd', () => {
  for (const file of ['prepare.yml', 'release.yml', 'release-host-sdk.yml']) {
    const packs = read('.github/workflows/' + file).split('\n').filter((line) =>
      /setup\.mjs pack .*--archive (native-base|host-sdk|host-sdk-core|extras-(stdx|tools)-overlay)\.tar /.test(line));
    assert.ok(packs.length, file);
    for (const line of packs) assert.match(line, / --zstd$/);
  }
});

test('Windows zips use every core through 7-Zip, bsdtar when it cannot', (t) => {
  const dir = scratch(t);
  tree(path.join(dir, 'cangjie'));
  const env = { PATH: 'C:\\a;C:\\b', ProgramFiles: 'C:\\Program Files' };
  const only = (file) => ({ env, platform: 'win32', exists: (candidate) => candidate === file });
  assert.equal(sevenZip(only('C:\\b\\7z.exe')), 'C:\\b\\7z.exe');
  assert.equal(sevenZip(only('C:\\Program Files\\7-Zip\\7z.exe')), 'C:\\Program Files\\7-Zip\\7z.exe');
  assert.equal(sevenZip(only('')), null);
  assert.equal(sevenZip({ env, platform: 'linux', exists: () => true }), null);
  const request = { program: '7z', archive: path.join(dir, 'a.zip'), dir, entries: ['cangjie'] };
  const [program, args, options] = parallelZipCommand(request);
  assert.equal(program, '7z');
  assert.ok(args.includes('-tzip') && args.includes('-mmt=on') && args.at(-1) === 'cangjie');
  assert.equal(options.cwd, dir);
  assert.equal(parallelZipCommand({ ...request, program: null }), null);
  fs.symlinkSync('tool', path.join(dir, 'cangjie/bin/link'));
  assert.equal(parallelZipCommand(request), null, '7-Zip would store the link as a copy');
});

test('artifact lists skip the entries a workflow leaves out and reject anything else', () => {
  assert.deepEqual(parseArtifactList('\n  12 host-sdk-core-windows-x64\n\n13 extras-tools-windows-x64\n'), [
    { runId: '12', artifact: 'host-sdk-core-windows-x64' },
    { runId: '13', artifact: 'extras-tools-windows-x64' },
  ]);
  for (const bad of ['host-sdk', '12', '0 a', '12 a b', '12 a;b']) assert.throws(() => parseArtifactList(bad), /artifact list/);
});

// Stands in for `gh run download <run> --name <artifact> --dir <dir>`; the artifact picks the outcome.
function fakeGh(temp) {
  const file = path.join(temp, 'gh.mjs');
  fs.writeFileSync(file, `import fs from 'node:fs';
import path from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
const [run, , artifact, , dir] = process.argv.slice(4);
if (artifact === 'flaky' || artifact === 'broken') fs.appendFileSync(path.join(dir, artifact + '.tries'), 'x');
if (artifact === 'flaky' && fs.readFileSync(path.join(dir, 'flaky.tries'), 'utf8').length < 3) { console.log('HTTP 502'); process.exit(1); }
if (artifact === 'broken') { console.log('no such artifact'); process.exit(3); }
if (artifact === 'crash') { console.log('taking the worker down'); process.kill(process.ppid, 'SIGKILL'); process.exit(); }
if (artifact === 'held') {
  console.log('still downloading');
  while (fs.existsSync(dir) && !fs.existsSync(path.join(dir, 'release'))) await sleep(20);
}
await sleep(100);
fs.writeFileSync(path.join(dir, artifact), run);
`);
  return [process.execPath, file];
}

function downloads(t) {
  const temp = scratch(t);
  const dir = path.join(temp, 'out');
  const gh = fakeGh(temp);
  const printed = [];
  return {
    temp, dir, gh, printed,
    start: (name, artifacts) => startDownload({ name, artifacts, dir, temp, gh, retryMs: 1 }),
    wait: (name, options) => waitDownload({ name, temp, pollMs: 20, timeoutMs: 60_000, print: (text) => printed.push(text), ...options }),
    release: () => fs.writeFileSync(path.join(dir, 'release'), ''),
  };
}

test('a background download finishes on its own and reports every failure to wait', async (t) => {
  const { dir, printed, start, wait } = downloads(t);
  start('ok', '7 a\n8 b');
  await wait('ok');
  assert.equal(fs.readFileSync(path.join(dir, 'a'), 'utf8'), '7');
  assert.equal(fs.readFileSync(path.join(dir, 'b'), 'utf8'), '8');
  start('bad', '7 a\n8 broken');
  await assert.rejects(wait('bad'), /broken of run 8: gh exited 3/);
  assert.match(printed.join(''), /no such artifact/);
  await assert.rejects(wait('never', { timeoutMs: 20 }), /did not finish/);
  assert.throws(() => start('none', '\n'), /no artifacts/);
});

test('a background download survives passing errors and gives up on lasting ones', async (t) => {
  const { dir, printed, start, wait } = downloads(t);
  start('flaky', '7 flaky');
  await wait('flaky');
  assert.equal(fs.readFileSync(path.join(dir, 'flaky'), 'utf8'), '7');
  assert.match(printed.join(''), /HTTP 502\nflaky of run 7: gh exited 1; trying again/, 'the log keeps the failed tries');
  start('lasting', '8 broken');
  await assert.rejects(wait('lasting'), /broken of run 8: gh exited 3/);
  assert.equal(fs.readFileSync(path.join(dir, 'broken.tries'), 'utf8').length, DOWNLOAD_ATTEMPTS, 'retries are bounded');
});

test('a background download whose worker dies fails at once, with its log', async (t) => {
  const { printed, start, wait } = downloads(t);
  start('crash', '7 crash');
  await assert.rejects(wait('crash'), /died without reporting a result/);
  assert.match(printed.join(''), /taking the worker down/);
});

test('a background download that takes too long fails with its log', async (t) => {
  const { temp, printed, start, wait, release } = downloads(t);
  start('slow', '7 held');
  const log = path.join(temp, 'download-slow.log');
  while (!fs.readFileSync(log, 'utf8').includes('still downloading')) await sleep(20);
  await assert.rejects(wait('slow', { timeoutMs: 50 }), /did not finish/);
  assert.match(printed.join(''), /still downloading/);
  release();
  await wait('slow');
});

test('an unexpected exception in the worker is reported as a failure', async (t) => {
  const { temp, wait } = downloads(t);
  const worker = path.join(repo, 'build/ci/background-download.mjs');
  assert.equal(exec([process.execPath, [worker, 'lost', temp]]).status, 0);
  await assert.rejects(wait('lost'), /failed: Error: ENOENT.*download-lost\.request\.json/);
});

// The Actions runner reads a step until its pipes close and then kills what still holds them. The shell
// redirection matters on Windows: cmd keeps the original pipe as an extra inheritable handle, which
// reaches the step's process outside of its stdio, where Node does not stop it from being passed on.
test('a background download does not keep the output pipes of its step open', async (t) => {
  const { temp, dir, gh, wait, release } = downloads(t);
  const step = path.join(temp, 'step.mjs');
  fs.writeFileSync(step, `import { startDownload } from ${JSON.stringify(new URL('../../build/ci/background-download.mjs', import.meta.url).href)};
startDownload(${JSON.stringify({ name: 'pipes', artifacts: '7 held', dir, temp, gh })});
`);
  const output = path.join(temp, 'step.log');
  const { status, error } = childProcess.spawnSync(`"${process.execPath}" "${step}" > "${output}" 2>&1`, { shell: true, timeout: 30_000 });
  const finished = fs.existsSync(path.join(temp, 'download-pipes.json'));
  release();
  assert.equal(error, undefined);
  assert.equal(status, 0, fs.readFileSync(output, 'utf8'));
  assert.equal(finished, false, 'the step ended while the download was still running');
  await wait('pipes');
});

test('packing removes the partial archive and reports what failed first', async (t) => {
  const dir = scratch(t);
  const archive = path.join(dir, 'a.tar');
  const failing = `process.stdout.write(require('node:crypto').randomBytes(1 << 20), () => process.exit(3))`;
  await assert.rejects(packZstd(archive, process.execPath, ['-e', failing]), /exited 3$/);
  assert.ok(!fs.existsSync(archive));
  await assert.rejects(packZstd(archive, path.join(dir, 'no-such-tar'), []), /no-such-tar failed to start/);
  assert.ok(!fs.existsSync(archive));
  // The archive cannot be written, and tar would run forever.
  await assert.rejects(packZstd(path.join(dir, 'missing/a.tar'), process.execPath, ['-e', 'setInterval(() => {}, 1000)']), { code: 'ENOENT' });
  assert.deepEqual(fs.readdirSync(dir), []);
});

test('Windows packages assemble the SDK from the overlays without native-windows-tools and overlap downloads', () => {
  const release = read('.github/workflows/release.yml');
  for (const job of ['package-windows-native', 'package-windows-cross']) {
    const start = release.indexOf(`\n  ${job}:\n`);
    const header = release.slice(start, release.indexOf('runs-on:', start));
    assert.match(header, /- host-sdk-extras-stdx-windows-x64\n\s+- host-sdk-extras-tools-windows-x64\n/);
    assert.doesNotMatch(header, /- host-sdk-extras-windows-x64\n/);
  }
  const pkgStart = release.indexOf('\n  package-windows-native:\n');
  const pkgCross = release.indexOf('\n  package-windows-cross:\n');
  const pkgBody = release.slice(pkgStart, pkgCross);
  assert.doesNotMatch(pkgBody, /uses: \.\/\.github\/actions\/native-windows-tools/);
  const dlStart = pkgBody.indexOf('- name: Start downloading the Windows host SDK');
  const javaStep = pkgBody.indexOf('uses: actions/setup-java@');
  const overlaysStep = pkgBody.indexOf('- name: Download and unpack cross overlays');
  const dlWait = pkgBody.indexOf('download-wait --name host-sdk');
  assert.ok(dlStart > 0 && dlStart < javaStep && javaStep < overlaysStep && overlaysStep < dlWait);
  assert.match(pkgBody, /download-wait --name host-sdk\n\s+if \[\[ -f host-sdk-core\.tar \]\]/);
  // Windows stdx/tools reuse the non-darwin anchors with the lean extras profile and overlapped native-base downloads.
  const stdxWin = release.slice(release.indexOf('\n  host-sdk-extras-stdx-windows-x64:\n'), release.indexOf('\n  host-sdk-extras-tools-windows-x64:\n'));
  const toolsWin = release.slice(release.indexOf('\n  host-sdk-extras-tools-windows-x64:\n'), release.indexOf('\n  host-sdk-extras-windows-x64:\n'));
  assert.match(stdxWin, /steps: \*stdx_non_darwin_steps\n/);
  assert.match(toolsWin, /steps: \*tools_non_darwin_steps\n/);
  const stdxSteps = release.slice(release.indexOf('steps: &stdx_non_darwin_steps'), release.indexOf('\n  host-sdk-extras-tools-linux-x64:\n'));
  const toolsSteps = release.slice(release.indexOf('steps: &tools_non_darwin_steps'), release.indexOf('\n  host-sdk-extras-linux-x64:\n'));
  for (const [label, body] of [['stdx_non_darwin_steps', stdxSteps], ['tools_non_darwin_steps', toolsSteps]]) {
    assert.match(body, /uses: \.\/\.github\/actions\/native-windows-tools[\s\S]*?profile: extras/, label);
    assert.ok(body.indexOf('download-start --name native-base') < body.indexOf('uses: ./.github/actions/native-windows-tools'), label);
  }
  assert.ok(stdxSteps.indexOf('Fetch stdx sources') < stdxSteps.indexOf('download-wait --name native-base'));
  assert.ok(toolsSteps.indexOf('Fetch tools sources') < toolsSteps.indexOf('download-wait --name native-base'));
  // release-host-sdk starts all required downloads in parallel before Apple SDK/toolchain/deps setup.
  const hostSdk = read('.github/workflows/release-host-sdk.yml');
  assert.ok(hostSdk.indexOf('download-start --name native-base') < hostSdk.indexOf('name: Restore Apple SDKs'));
  assert.ok(hostSdk.indexOf('download-start --name sdk') < hostSdk.indexOf('name: Restore Apple SDKs'));
  assert.ok(hostSdk.indexOf('download-start --name linux-base') < hostSdk.indexOf('name: Restore Apple SDKs'));
  // native-windows-tools extras profile skips MSVC VsDevCmd and heavy MSYS2 compilers,
  // and full profile no longer requests upstream-removed mingw-w64-x86_64-{libc++,libunwind}.
  const winAction = read('.github/actions/native-windows-tools/action.yml');
  assert.match(winAction, /profile:\n[\s\S]*?default: full/);
  assert.match(winAction, /inputs\.profile != 'extras'/);
  assert.doesNotMatch(winAction, /install:[\s\S]*mingw-w64-x86_64-lib(?:c\+\+|unwind)/);
  assert.doesNotMatch(winAction, /\/mingw64\/lib\/lib(?:c\+\+|unwind)\.a/);
});
