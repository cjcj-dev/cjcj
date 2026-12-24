import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { extractArchive, extractTarCommand, isZstdFile, repo, tar, zstdExtractCommand, zstdPackCommand } from '../../build/common.mjs';
import { restoreSccacheArtifact, selectSccacheArtifacts } from '../../build/ci/sccache-artifact.mjs';
import { parseArtifactList, startDownload, waitDownload } from '../../build/ci/background-download.mjs';
import { parallelZipCommand, sevenZip } from '../../build/package/layout.mjs';

const scratch = (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ci-handoff-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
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

test('a background download finishes on its own and reports every failure to wait', { skip: process.platform === 'win32' }, async (t) => {
  const temp = scratch(t);
  const gh = path.join(temp, 'gh');
  fs.writeFileSync(gh, '#!/bin/sh\n[ "$5" != broken ] || { echo no such artifact; exit 3; }\nsleep 0.2\necho "$3" > "$7/$5"\n', { mode: 0o755 });
  const dir = path.join(temp, 'out');
  startDownload({ name: 'ok', artifacts: '7 a\n8 b', dir, temp, gh });
  await waitDownload({ name: 'ok', temp, pollMs: 20 });
  assert.equal(fs.readFileSync(path.join(dir, 'a'), 'utf8'), '7\n');
  assert.equal(fs.readFileSync(path.join(dir, 'b'), 'utf8'), '8\n');
  startDownload({ name: 'bad', artifacts: '7 a\n8 broken', dir, temp, gh });
  await assert.rejects(waitDownload({ name: 'bad', temp, pollMs: 20 }), /broken of run 8: gh exited 3/);
  await assert.rejects(waitDownload({ name: 'never', temp, pollMs: 5, timeoutMs: 20 }), /did not finish/);
  assert.throws(() => startDownload({ name: 'none', artifacts: '\n', dir, temp, gh }), /no artifacts/);
});

test('Windows packages assemble the SDK from the overlays instead of waiting for the merge job', () => {
  const release = read('.github/workflows/release.yml');
  for (const job of ['package-windows-native', 'package-windows-cross']) {
    const start = release.indexOf(`\n  ${job}:\n`);
    const header = release.slice(start, release.indexOf('runs-on:', start));
    assert.match(header, /- host-sdk-extras-stdx-windows-x64\n\s+- host-sdk-extras-tools-windows-x64\n/);
    assert.doesNotMatch(header, /- host-sdk-extras-windows-x64\n/);
  }
  const start = release.indexOf('- name: Start downloading the Windows host SDK');
  assert.ok(start > 0 && start < release.indexOf('uses: ./.github/actions/native-windows-tools', start));
  assert.match(release, /download-wait --name host-sdk\n\s+if \[\[ -f host-sdk-core\.tar \]\]/);
});
