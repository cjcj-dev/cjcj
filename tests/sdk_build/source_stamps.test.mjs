import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import {
  SOURCE_MANIFEST, buildFingerprint, changedSourceStamp, planSourceStamps, prepareSourceStamps, readManifest,
} from '../../build/lib/source-stamps.mjs';

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const NOW = 1_900_000_000;
const EARLIER = 1_800_000_000;
const quiet = () => {};

function tempDir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'source-stamps-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function put(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, text);
}

function gitRepo(t) {
  const dir = tempDir(t), src = path.join(dir, 'src');
  put(path.join(src, 'cjpm.toml'), '[workspace]\n');
  put(path.join(src, 'packages/sema/src/a.cj'), 'package sema\n');
  put(path.join(src, 'packages/sema/src/b.cj'), 'package sema\n// b\n');
  put(path.join(src, 'packages/chir/src/c.cj'), 'package chir\n');
  put(path.join(src, 'packages/driver/src/d.cj'), 'package driver\n');
  put(path.join(src, '.gitignore'), 'target/\n');
  put(path.join(src, 'target/release/generated.cj'), 'ignored build output\n');
  assert.equal(spawnSync('git', ['init', '-q', src]).status, 0);
  return { dir, src, target: path.join(dir, 'target') };
}

const mtime = (file) => fs.statSync(file).mtimeMs / 1000;

test('planSourceStamps marks every source in a directory with an edit, addition or removal as changed', () => {
  const previous = { 'a/x.cj': '1', 'a/y.cj': '2', 'b/z.cj': '3', 'c/old.cj': '4', 'c/keep.cj': '5', 'd/w.cj': '6' };
  const current = { 'a/x.cj': '1', 'a/y.cj': 'edited', 'b/z.cj': '3', 'c/keep.cj': '5', 'd/w.cj': '6', 'd/new.cj': '7' };
  const plan = planSourceStamps(previous, current);
  assert.deepEqual(plan.unchanged, ['b/z.cj']);
  assert.deepEqual(plan.changed, ['a/x.cj', 'a/y.cj', 'c/keep.cj', 'd/new.cj', 'd/w.cj']);
});

test('first incremental build stamps every source with the current time and records it only after success', (t) => {
  const { src, target } = gitRepo(t);
  const a = path.join(src, 'packages/sema/src/a.cj');
  const state = prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet });
  assert.equal(state.reused, false);
  assert.equal(mtime(a), NOW, 'without a manifest every source must be newer than any cached artifact');
  assert.equal(readManifest(target), null, 'no manifest may exist while cjpm is running');
  state.commit();
  const manifest = readManifest(target);
  assert.equal(manifest.fingerprint, 'fp');
  assert.deepEqual(manifest.sources['packages/sema/src/a.cj'].mtime, NOW);
  assert.deepEqual(Object.keys(manifest.sources).sort(), [
    'packages/chir/src/c.cj', 'packages/driver/src/d.cj', 'packages/sema/src/a.cj', 'packages/sema/src/b.cj',
  ], 'ignored build outputs must not be part of the manifest');
});

test('a matching fingerprint restores recorded mtimes only for content-identical packages', (t) => {
  const { src, target } = gitRepo(t);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: EARLIER, log: quiet }).commit();
  for (const file of ['packages/sema/src/a.cj', 'packages/sema/src/b.cj', 'packages/chir/src/c.cj', 'packages/driver/src/d.cj'])
    fs.utimesSync(path.join(src, file), NOW + 50, NOW + 50); // a fresh checkout
  put(path.join(src, 'packages/driver/src/d.cj'), 'package driver\n// edited\n');
  const state = prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet });
  assert.equal(state.reused, true);
  for (const rel of ['packages/sema/src/a.cj', 'packages/sema/src/b.cj', 'packages/chir/src/c.cj'])
    assert.equal(mtime(path.join(src, rel)), EARLIER, rel + ' is unchanged and must look exactly as cjpm last saw it');
  assert.equal(mtime(path.join(src, 'packages/driver/src/d.cj')), NOW, 'edited sources must look newer than the cache');
  assert.equal(fs.existsSync(path.join(target, SOURCE_MANIFEST)), false);
  state.commit();
  assert.equal(readManifest(target).sources['packages/sema/src/a.cj'].mtime, EARLIER, 'reused mtimes carry forward');
  assert.equal(readManifest(target).sources['packages/driver/src/d.cj'].mtime, NOW);
});

test('an edit hidden behind an older checkout mtime is still forced newer than the cached build', (t) => {
  const { src, target } = gitRepo(t);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet }).commit();
  const c = path.join(src, 'packages/chir/src/c.cj');
  put(c, 'package chir\n// edited\n');
  fs.utimesSync(c, 1_000_000_000, 1_000_000_000);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet });
  assert.equal(mtime(c), NOW + 1, 'an mtime equal to the recorded one is not newer to the host cjpm');
});

test('a previous runner clock running ahead still leaves changed sources strictly newer than any recorded mtime', (t) => {
  const { src, target } = gitRepo(t);
  const AHEAD = NOW + 3600; // the runner that built the cache was an hour fast
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: AHEAD, log: quiet }).commit();
  const d = path.join(src, 'packages/driver/src/d.cj');
  put(d, 'package driver\n// edited on a slower clock\n');
  const state = prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet });
  assert.equal(state.reused, true);
  assert.ok(mtime(d) > AHEAD, 'the edit must look newer than what cjpm recorded on the faster runner');
  assert.equal(mtime(d), AHEAD + 1);
  assert.equal(mtime(path.join(src, 'packages/sema/src/a.cj')), AHEAD, 'unchanged sources keep their recorded mtime');
  state.commit();
  assert.equal(readManifest(target).sources['packages/driver/src/d.cj'].mtime, AHEAD + 1);
  assert.equal(readManifest(target).sources['packages/sema/src/a.cj'].mtime, AHEAD);
  // A fingerprint mismatch rebuilds everything, but still against the same cached target.
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'other', now: NOW, log: quiet });
  assert.equal(mtime(path.join(src, 'packages/sema/src/a.cj')), AHEAD + 2);
});

test('changedSourceStamp is the current time unless a recorded mtime is at or after it', () => {
  assert.equal(changedSourceStamp(NOW, null), NOW);
  assert.equal(changedSourceStamp(NOW, { sources: { 'a.cj': { mtime: EARLIER } } }), NOW);
  assert.equal(changedSourceStamp(NOW, { sources: { 'a.cj': { mtime: EARLIER }, 'b.cj': { mtime: NOW } } }), NOW + 1);
  assert.equal(changedSourceStamp(NOW, { sources: { 'a.cj': { mtime: NOW + 99.5 } } }), NOW + 100.5);
});

test('a different compiler, stdlib or manifest fingerprint disables reuse entirely', (t) => {
  const { src, target } = gitRepo(t);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'stage2-a', now: EARLIER, log: quiet }).commit();
  const a = path.join(src, 'packages/sema/src/a.cj');
  const state = prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'stage2-b', now: NOW, log: quiet });
  assert.equal(state.reused, false);
  assert.equal(mtime(a), NOW, 'every package must look newer than the cached build');
});

test('an interrupted build leaves no manifest, so the next build cannot reuse a partial target', (t) => {
  const { src, target } = gitRepo(t);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: EARLIER, log: quiet }).commit();
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: EARLIER, log: quiet });
  assert.equal(readManifest(target), null);
  const a = path.join(src, 'packages/sema/src/a.cj');
  assert.equal(prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet }).reused, false);
  assert.equal(mtime(a), NOW);
});

test('source state failures fall back to a clean non-incremental rebuild instead of silently reusing stale artifacts', (t) => {
  const dir = tempDir(t);
  const state = prepareSourceStamps({ root: path.join(dir, 'not-a-repo'), targetDir: path.join(dir, 't'), fingerprint: 'fp', log: quiet });
  assert.equal(state.reused, false);
  assert.equal(state.failed, true);
  state.commit();
  assert.equal(readManifest(path.join(dir, 't')), null);

  const { src, target } = gitRepo(t);
  const fpFail = prepareSourceStamps({
    root: src,
    targetDir: target,
    fingerprint: () => { throw Error('cannot read cjc'); },
    log: quiet,
  });
  assert.equal(fpFail.reused, false);
  assert.equal(fpFail.failed, true);
  const ok = prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet });
  assert.equal(ok.failed, false);
});

test('buildFingerprint tracks compiler binaries, stdlib interfaces and package manifests', (t) => {
  const { dir, src } = gitRepo(t);
  const bin = path.join(dir, 'stage2/bin'), std = path.join(dir, 'final-std');
  put(path.join(bin, 'cjc'), 'compiler-a');
  put(path.join(std, 'modules/linux_x86_64_cjnative/std.core.cjo'), 'core-a');
  put(path.join(std, 'lib/libcangjie-std-core.a'), 'archive');
  const fp = () => buildFingerprint({ root: src, toolDirs: [bin], interfaceDirs: [std], description: { stage: 'stage3' } });
  const base = fp();
  assert.equal(fp(), base, 'fingerprint must be deterministic');
  put(path.join(std, 'lib/libcangjie-std-core.a'), 'archive-relinked');
  assert.equal(fp(), base, 'only interfaces affect what dependent packages compile against');
  put(path.join(bin, 'cjc'), 'compiler-b');
  const compiler = fp();
  assert.notEqual(compiler, base);
  put(path.join(std, 'modules/linux_x86_64_cjnative/std.core.cjo'), 'core-b');
  const stdlib = fp();
  assert.notEqual(stdlib, compiler);
  put(path.join(src, 'cjpm.toml'), '[workspace]\ncompile-option = "-O2"\n');
  assert.notEqual(fp(), stdlib);
  assert.notEqual(buildFingerprint({ root: src, toolDirs: [bin], interfaceDirs: [std], description: { stage: 'installed' } }), fp());
});

test('build-compiler stamps sources before cjpm, fails closed on stamp errors, and leaves non-split manifests untouched', () => {
  const text = fs.readFileSync(path.join(repo, 'build/build-compiler.mjs'), 'utf8');
  const prepare = text.indexOf('prepareSourceStamps({');
  const commit = text.indexOf('sourceStamps?.commit();');
  assert.ok(prepare > text.indexOf('const build = (extraArgs'), 'stamping must follow every source edit');
  assert.ok(commit > prepare && commit < text.indexOf('if (cliTempDir) rmrf(cliTempDir);'));
  assert.match(text, /toolDirs: \[path\.join\(parent, 'bin'\)/);
  assert.match(text, /interfaceDirs: \[std \|\| parent\]/);
  assert.match(text, /if \(sourceStamps\?\.failed\) rmrf\(target\);/);
  assert.match(text, /const activeIncremental = useIncremental && !sourceStamps\?\.failed;/);
  assert.match(text, /\.\.\.\(activeIncremental \? \['--incremental'\] : \[\]\)/);
  // Non-split CLI builds must never snapshot or rewrite cjpm.toml or packages/cjc/cjpm.toml,
  // and untouched files (including cjpm.lock) are never rewritten on any platform.
  assert.match(text, /const restoreFiles = \[\s*'cjpm\.lock',\s*\.\.\.\(split \?/);
  assert.match(text, /if \(isFile\(file\) && \(await fs\.readFile\(file\)\)\.equals\(before\)\) continue;/);
});

test('prepare stage 3 no longer rewrites every source mtime and only uploads its target for reruns', () => {
  const text = fs.readFileSync(path.join(repo, '.github/workflows/prepare.yml'), 'utf8');
  assert.doesNotMatch(text, /xargs -0r touch/);
  assert.doesNotMatch(text, /CJCJ_CACHE_SOURCE_EPOCH/);
  const pack = text.slice(text.indexOf('- name: Pack incremental stage 3 target (PAX)'));
  assert.match(pack.split('\n')[1], /if: failure\(\) && steps\.stage3_build\.outcome == 'success'$/);
  const save = pack.slice(pack.indexOf('actions/cache/save'), pack.indexOf('- name: Package and smoke test the CI SDK'));
  assert.ok(text.indexOf('- name: Pack incremental stage 3 target (PAX)') > text.indexOf('- name: Build cjpm and its stdx dependencies'),
    'the target must be saved after every step that can fail while it still exists');
  assert.ok(save.includes('key: ${{ steps.target_cache.outputs.cache-primary-key }}'));
  assert.match(save, /if: failure\(\) && steps\.stage3_build\.outcome == 'success' && steps\.target_cache\.outputs\.cache-hit != 'true'/);
  assert.match(text, /- name: Build stage 3\n\s+id: stage3_build\n/);
});

test('release fast mode skips packing and saving a stage 3 target that was restored under the same key', () => {
  const text = fs.readFileSync(path.join(repo, '.github/workflows/release-host-sdk.yml'), 'utf8');
  for (const name of ['Pack incremental stage 3 target cache (PAX nanosecond mtimes)', 'Save incremental stage 3 target cache (fast mode)']) {
    const step = text.slice(text.indexOf('- name: ' + name));
    assert.match(step.split('\n')[1], /if: steps\.target_cache\.outputs\.cache-hit != 'true'$/, name);
  }
});
