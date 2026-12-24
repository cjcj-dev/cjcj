// package-sdk.mjs --publish against a recording gh: the Latest flag and tag creation retries.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { releaseArchiveSets, writeChecksums } from '../../build/package/layout.mjs';

const SHA = 'a'.repeat(40);
const OTHER = 'b'.repeat(40);
const REF = 'refs/tags/v1.2.3';
const linuxOnly = { skip: process.platform !== 'linux' };
const commit = (sha, ref = REF) => ({ ref, object: { type: 'commit', sha } });

/** Runs --publish; `existing` is the tag ref GitHub already has (null: the POST succeeds). */
async function publish(t, flags, { existing = null, getFails = false } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'publish-release-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const out = path.join(dir, 'archives');
  fs.mkdirSync(out);
  for (const set of releaseArchiveSets('1.2.3')) {
    fs.writeFileSync(path.join(out, set[0]), set[0]);
    await writeChecksums(out, set);
  }
  const log = path.join(dir, 'calls.jsonl');
  const gh = path.join(dir, 'bin/gh');
  fs.mkdirSync(path.dirname(gh));
  fs.writeFileSync(gh, `#!${process.execPath}
const args = process.argv.slice(2);
require('node:fs').appendFileSync(${JSON.stringify(log)}, JSON.stringify(args) + '\\n');
const existing = ${JSON.stringify(existing)};
if (args.includes('POST')) {
  if (existing || ${getFails}) { console.error('gh: request failed (HTTP 422)'); process.exit(1); }
} else if (args[0] === 'api') {
  if (${getFails}) { console.error('gh: Not Found (HTTP 404)'); process.exit(1); }
  console.log(JSON.stringify(existing));
}
`);
  fs.chmodSync(gh, 0o755);
  const child = spawnSync(process.execPath,
    [path.join(repo, 'build/package-sdk.mjs'), '--publish', '--version', '1.2.3', '--out', out, ...flags],
    { encoding: 'utf8', env: { ...process.env, PATH: path.dirname(gh) + ':' + process.env.PATH, GITHUB_SHA: SHA } });
  const calls = fs.readFileSync(log, 'utf8').trim().split('\n').map((line) => JSON.parse(line));
  return { child, calls, release: calls.find((args) => args[0] === 'release') };
}
const STABLE = ['--prerelease=false', '--draft=false'];

test('publish marks only a stable, non-draft release as Latest', linuxOnly, async (t) => {
  for (const [flags, latest, prerelease, draft] of [
    [STABLE, 'true', false, false],
    [['--prerelease=true', '--draft=false'], 'false', true, false],
    [['--prerelease=true', '--draft=true'], 'false', true, true],
    [['--prerelease=false', '--draft=true'], 'false', false, true],
    [['--prerelease=false', '--draft'], 'false', false, true],
    [[], 'false', true, false],
  ]) {
    const { child, release } = await publish(t, flags);
    const label = flags.join(' ') || '(no flags)';
    assert.equal(child.status, 0, label + child.stderr);
    assert.deepEqual(release.filter((arg) => arg.startsWith('--latest')), ['--latest=' + latest], label);
    assert.deepEqual([release.includes('--prerelease'), release.includes('--draft')], [prerelease, draft], label);
  }
});

test('publish creates the tag at the release commit without looking it up first', linuxOnly, async (t) => {
  const { child, calls } = await publish(t, STABLE);
  assert.equal(child.status, 0, child.stderr);
  assert.equal(calls.length, 2);
  assert.deepEqual(calls[0].slice(-4), ['-f', 'ref=' + REF, '-f', 'sha=' + SHA]);
  assert.deepEqual(calls[1].slice(0, 4), ['release', 'create', 'v1.2.3', '--verify-tag']);
});

test('publish retry reuses a tag that already points at the release commit', linuxOnly, async (t) => {
  const { child, calls, release } = await publish(t, STABLE, { existing: commit(SHA) });
  assert.equal(child.status, 0, child.stderr);
  assert.deepEqual(calls[1], ['api', 'repos/{owner}/{repo}/git/ref/tags/v1.2.3']);
  assert.ok(release);
  assert.match(child.stdout, /v1\.2\.3 already points at a{40}/);
});

test('publish fails closed unless the existing tag is exactly the release commit', linuxOnly, async (t) => {
  for (const [existing, error] of [
    [commit(OTHER), /v1\.2\.3 already exists at commit b{40}, expected commit a{40}/],
    [{ ref: REF, object: { type: 'tag', sha: SHA } }, /already exists at tag a{40}, expected commit/],
    [commit(SHA, REF + '0'), /unexpected ref/],
  ]) {
    const { child, release } = await publish(t, STABLE, { existing });
    assert.notEqual(child.status, 0);
    assert.match(child.stderr, error);
    assert.equal(release, undefined);
  }
});

test('publish reports the tag creation failure when no tag can be read back', linuxOnly, async (t) => {
  const { child, release } = await publish(t, STABLE, { getFails: true });
  assert.notEqual(child.status, 0);
  assert.match(child.stderr, /Error: gh api --method POST .* exited 1/);
  assert.equal(release, undefined);
});
