import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import {
  SOURCE_MANIFEST, UNCHANGED_SOURCE_EPOCH, buildFingerprint, planSourceStamps, prepareSourceStamps, readManifest,
} from '../../build/lib/source-stamps.mjs';

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const NOW = 1_900_000_000;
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

test('first incremental build keeps checkout mtimes and records a manifest only after success', (t) => {
  const { src, target } = gitRepo(t);
  const a = path.join(src, 'packages/sema/src/a.cj');
  const before = mtime(a);
  const state = prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet });
  assert.equal(state.reused, false);
  assert.equal(mtime(a), before, 'without a manifest every source must stay newer than any cached artifact');
  assert.equal(readManifest(target), null, 'no manifest may exist while cjpm is running');
  state.commit();
  const manifest = readManifest(target);
  assert.equal(manifest.fingerprint, 'fp');
  assert.deepEqual(Object.keys(manifest.sources).sort(), [
    'packages/chir/src/c.cj', 'packages/driver/src/d.cj', 'packages/sema/src/a.cj', 'packages/sema/src/b.cj',
  ], 'ignored build outputs must not be part of the manifest');
});

test('a matching fingerprint moves only content-identical packages behind the cached build', (t) => {
  const { src, target } = gitRepo(t);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet }).commit();
  put(path.join(src, 'packages/driver/src/d.cj'), 'package driver\n// edited\n');
  const state = prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet });
  assert.equal(state.reused, true);
  for (const rel of ['packages/sema/src/a.cj', 'packages/sema/src/b.cj', 'packages/chir/src/c.cj'])
    assert.equal(mtime(path.join(src, rel)), UNCHANGED_SOURCE_EPOCH, rel + ' is unchanged and must be reused');
  assert.equal(mtime(path.join(src, 'packages/driver/src/d.cj')), NOW, 'edited sources must look newer than the cache');
  assert.equal(fs.existsSync(path.join(target, SOURCE_MANIFEST)), false);
});

test('an edit hidden behind an older checkout mtime is still forced newer than the cached build', (t) => {
  const { src, target } = gitRepo(t);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet }).commit();
  const c = path.join(src, 'packages/chir/src/c.cj');
  put(c, 'package chir\n// edited\n');
  fs.utimesSync(c, 1_000_000_000, 1_000_000_000);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet });
  assert.equal(mtime(c), NOW);
});

test('a different compiler, stdlib or manifest fingerprint disables reuse entirely', (t) => {
  const { src, target } = gitRepo(t);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'stage2-a', now: NOW, log: quiet }).commit();
  const a = path.join(src, 'packages/sema/src/a.cj');
  const before = mtime(a);
  const state = prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'stage2-b', now: NOW, log: quiet });
  assert.equal(state.reused, false);
  assert.equal(mtime(a), before);
});

test('an interrupted build leaves no manifest, so the next build cannot reuse a partial target', (t) => {
  const { src, target } = gitRepo(t);
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet }).commit();
  prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet });
  assert.equal(readManifest(target), null);
  const a = path.join(src, 'packages/sema/src/a.cj');
  fs.utimesSync(a, NOW, NOW);
  assert.equal(prepareSourceStamps({ root: src, targetDir: target, fingerprint: 'fp', now: NOW, log: quiet }).reused, false);
  assert.equal(mtime(a), NOW);
});

test('source state failures fall back to a full rebuild instead of failing the build', (t) => {
  const dir = tempDir(t);
  const state = prepareSourceStamps({ root: path.join(dir, 'not-a-repo'), targetDir: path.join(dir, 't'), fingerprint: 'fp', log: quiet });
  assert.equal(state.reused, false);
  state.commit();
  assert.equal(readManifest(path.join(dir, 't')), null);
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

test('build-compiler stamps sources before cjpm and records them only after a successful build', () => {
  const text = fs.readFileSync(path.join(repo, 'build/build-compiler.mjs'), 'utf8');
  const prepare = text.indexOf('prepareSourceStamps({');
  const commit = text.indexOf('sourceStamps?.commit();');
  assert.ok(prepare > text.indexOf('const build = (extraArgs'), 'stamping must follow every source edit');
  assert.ok(commit > prepare && commit < text.indexOf('if (cliTempDir) rmrf(cliTempDir);'));
  assert.match(text, /toolDirs: \[path\.join\(parent, 'bin'\)/);
  assert.match(text, /interfaceDirs: \[std \|\| parent\]/);
});

test('prepare stage 3 no longer rewrites every source mtime and only uploads its target for reruns', () => {
  const text = fs.readFileSync(path.join(repo, '.github/workflows/prepare.yml'), 'utf8');
  assert.doesNotMatch(text, /xargs -0r touch/);
  assert.doesNotMatch(text, /CJCJ_CACHE_SOURCE_EPOCH/);
  const pack = text.slice(text.indexOf('- name: Pack incremental stage 3 target (PAX)'));
  assert.match(pack.split('\n')[1], /if: failure\(\) && steps\.stage3_build\.outcome == 'success'$/);
  const save = pack.slice(pack.indexOf('actions/cache/save'), pack.indexOf('- name: Archive host SDK core'));
  assert.match(save, /if: failure\(\) && steps\.stage3_build\.outcome == 'success' && steps\.target_cache\.outputs\.cache-hit != 'true'/);
  assert.match(text, /- name: Build stage 3\n\s+id: stage3_build\n/);
});

test('release fast mode skips packing and saving a stage 3 target that was restored under the same key', () => {
  const text = fs.readFileSync(path.join(repo, '.github/workflows/release-host-sdk.yml'), 'utf8');
  for (const name of ['Pack incremental stage 3 target cache (PAX nanosecond mtimes)', 'Save incremental stage 3 target cache (fast mode)']) {
    const step = text.slice(text.indexOf('- name: ' + name));
    assert.match(step.split('\n')[1], /if: inputs\.incremental && steps\.target_cache\.outputs\.cache-hit != 'true'$/, name);
  }
});
