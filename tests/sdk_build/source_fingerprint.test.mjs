import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { isArtifactInput, isCiInput, sourceFingerprint, ciFingerprint, sameSource } from '../../build/lib/source-fingerprint.mjs';
import { ciGate, resolveCiAttestation } from '../../build/ci/runs.mjs';
import { assertCiRunAttestsCommit } from '../../build/package/layout.mjs';

const inputs = [
  'packages/chir/src/X.cj', 'llvm_passes/lib/X.cpp', 'runtime_shim/Makefile', 'schema/x.fbs',
  'sdk/browser-wasm/js/sdk.mjs', 'sdk/browser-wasm/README.md', 'wit/network.wit',
  'scripts/build_browser_wasm_sdk.sh', 'tests/browser_sdk/abi_stub/abi_stub.cj',
  'cjpm.toml', 'cjpm.lock', 'build/pins.json', 'build/build-compiler.mjs', 'build/compiler/pgo.mjs',
  'build/ci/config.mjs', 'build/ci/stdlib-shards.mjs', 'build/package-sdk.mjs', 'build/package/layout.mjs',
  'build/wasip2/network.wit', 'build/wasip3/layout.mjs', 'build/lib/source-stamps.mjs',
  'build/extras/tools.patch', 'build/templates/envsetup.sh', 'build/common.mjs', 'build/setup.mjs',
  'build/train-pgo-profile.mjs', 'unknown/new-input',
  '.github/workflows/release.yml', '.github/workflows/release-host-sdk.yml',
  '.github/workflows/prepare.yml', '.github/workflows/browser-wasm-sdk.yml',
  '.github/actions/setup-runner/action.yml',
];
const ciOnlyInputs = [
  '.github/workflows/ci.yml', 'build/test-sdk.mjs',
  'packages/compiler_unittest/src/example.cj', 'packages/sema/src/foo_test.cj',
];
const inert = [
  '.github/CODEOWNERS', '.gitignore', '.shellcheckrc', 'README.md', 'RELEASE_NOTES.md',
  'docs/guide.md', 'tests/sdk_build/a.test.mjs', 'unittests/a.cj', 'test/b.cj',
  'llvm_passes/test/a.ll', 'runtime_shim/tests/c.cpp', 'build/dependency-audit.md',
];

test('fingerprint covers recipes, release workflows, actions and Wasm inputs; CI gate also covers package tests and ci.yml', () => {
  for (const file of inputs) {
    assert.equal(isArtifactInput(file), true, file);
    assert.equal(isCiInput(file), true, file);
  }
  for (const file of ciOnlyInputs) {
    assert.equal(isArtifactInput(file), false, file);
    assert.equal(isCiInput(file), true, file);
  }
  for (const file of inert) {
    assert.equal(isArtifactInput(file), false, file);
    assert.equal(isCiInput(file), false, file);
  }
});

test('CLI fingerprints committed modes, paths and contents across refs independently of the worktree', t => {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'source-fingerprint-'));
  t.after(() => fs.rmSync(cwd, {recursive: true, force: true}));
  const git = (...args) => execFileSync('git', args, {cwd, encoding: 'utf8'}).trim();
  const write = (file, text) => {
    fs.mkdirSync(path.dirname(path.join(cwd, file)), {recursive: true});
    fs.writeFileSync(path.join(cwd, file), text);
  };
  const commit = () => {
    git('add', '-f', '.');
    const sha = git('-c', 'user.name=Fixture', '-c', 'user.email=test@example.org', 'commit-tree', git('write-tree'), '-m', 'fixture');
    git('update-ref', 'HEAD', sha);
    return sha;
  };
  git('init', '-q');
  const src = 'packages/compiler/src/main.cj';
  write(src, 'compiler');
  const first = commit();
  const digest = sourceFingerprint(first, cwd);
  assert.match(digest, /^[a-f0-9]{64}$/);
  for (const file of inert) write(file, 'docs');
  const docs = commit();
  assert.notEqual(first, docs);
  assert.equal(sourceFingerprint(docs, cwd), digest);
  assert.equal(ciFingerprint(docs, cwd), ciFingerprint(first, cwd));
  write('packages/sema/src/foo_test.cj', 'package sema\n');
  const pkgTest = commit();
  assert.equal(sourceFingerprint(pkgTest, cwd), digest, 'package test edits keep artifact fingerprint stable');
  assert.notEqual(ciFingerprint(pkgTest, cwd), ciFingerprint(docs, cwd), 'package test edits invalidate CI gate fingerprint');
  write('.github/workflows/release.yml', 'name: Release\n');
  const wf = commit();
  assert.notEqual(sourceFingerprint(wf, cwd), digest, 'release workflow edits invalidate artifact fingerprint');
  write(src, 'changed');
  assert.equal(sourceFingerprint('HEAD', cwd), sourceFingerprint(wf, cwd));
  const changed = commit();
  const cli = (...args) => execFileSync(process.execPath,
    [path.join(repo, 'build/ci.mjs'), 'source-fingerprint', ...args], {cwd, encoding: 'utf8'}).trim();
  assert.equal(cli('--ref', first), digest);
  assert.equal(cli(), sourceFingerprint(changed, cwd));
  assert.notEqual(cli(), digest);
  write(src, 'compiler');
  git('add', '--chmod=+x', src);
  const mode = git('-c', 'user.name=Fixture', '-c', 'user.email=test@example.org', 'commit-tree', git('write-tree'), '-m', 'mode');
  assert.notEqual(sourceFingerprint(mode, cwd), digest);
  git('mv', src, 'packages/other.cj');
  assert.notEqual(sourceFingerprint(commit(), cwd), digest);
  assert.throws(() => sourceFingerprint('--help', cwd), /invalid fingerprint ref/);
  assert.throws(() => sourceFingerprint('a'.repeat(40), cwd));
});

const sha = 'a'.repeat(40), base = 'b'.repeat(40), changed = 'c'.repeat(40);
const fingerprint = ref => (ref === changed ? '0' : '1').repeat(64);
const ci = {path: '.github/workflows/ci.yml', event: 'push', head_branch: 'master', head_sha: base, conclusion: 'success'};
const jobs = ['linux-x64', 'linux-aarch64'].map(host => ({name: 'build-and-smoke (' + host + ', ubuntu)', conclusion: 'success'}));
function github(run = ci, builds = jobs) {
  return args => {
    const url = args.find(arg => arg.startsWith('repos/'));
    if (url.endsWith('/runs/41')) return JSON.stringify(run);
    if (url.includes('/jobs?')) return builds.map(job => JSON.stringify(job)).join('\n');
    if (url.endsWith('/artifacts')) return 'ci-sdk-linux-x64\nci-sdk-linux-aarch64';
    if (url.includes('ci.yml/runs?')) return [41, run.head_sha, run.conclusion, run.event, run.path, run.head_branch, 'CI'].join('\t');
    throw Error(url);
  };
}
const options = {repo: 'o/r', sha, base, fingerprint, branch: 'master', event: 'push', gh: github()};

test('only inert pushes and PRs with prior green builds skip the expensive CI jobs', () => {
  const gate = changes => ciGate({...options, ...changes}).skip_build;
  assert.equal(gate({}), true);
  assert.equal(gate({event: 'pull_request'}), true);
  assert.equal(gate({branch: 'topic', gh: github({...ci, head_branch: 'topic'})}), true);
  // A package-test-only or ci.yml change keeps artifact fingerprint equal but changes testFingerprint.
  assert.equal(gate({testFingerprint: ref => (ref === sha ? '2' : '1').repeat(64)}), false);
  for (const changes of [
    {sha: changed}, {base: changed}, {event: 'workflow_dispatch'}, {currentRunId: '41'},
    {base: '0'.repeat(40)}, {base: ''}, {gh: () => ''}, {gh: () => {throw Error('offline');}},
    {gh: github(ci, [])}, {gh: github(ci, jobs.slice(1))},
    {gh: github(ci, jobs.map(j => ({...j, conclusion: 'skipped'})))},
    ...[{head_branch: 'foreign'}, {event: 'pull_request'}, {head_sha: changed}, {conclusion: 'failure'},
      {path: '.github/workflows/release.yml'}].map(run => ({gh: github({...ci, ...run})})),
  ]) assert.equal(gate(changes), false, JSON.stringify(changes));
  const workflow = fs.readFileSync(path.join(repo, '.github/workflows/ci.yml'), 'utf8');
  assert.match(workflow, /plan:\n    needs: gate\n    if: needs.gate.outputs.skip_build != 'true'/);
  assert.match(workflow, /lint:\n    runs-on:[\s\S]*tests\/sdk_build\/\*\.test\.mjs[\s\S]*actionlint \.github\/workflows/);
});

test('planner and live publish recheck agree on equivalent master pushes and reject unverifiable sources', () => {
  const compare = (a, b) => sameSource(a, b, fingerprint);
  for (const requested of ['', '41']) {
    const resolve = run => resolveCiAttestation({...options, requested, requirePush: true, gh: github(run)});
    assert.equal(resolve(ci), '41');
    for (const bad of [{head_branch: 'topic'}, {head_sha: changed}, {event: 'pull_request'}, {conclusion: 'failure'}]) {
      assert.throws(() => resolve({...ci, ...bad}));
      assert.throws(() => assertCiRunAttestsCommit({...ci, ...bad}, sha, compare));
    }
  }
  assert.doesNotThrow(() => assertCiRunAttestsCommit(ci, sha, compare));
  assert.equal(sameSource(base, sha, () => { throw Error('unknown tree'); }), false);
  assert.equal(sameSource(base, sha, () => undefined), false);
});

test('a lint-only push cannot hide a green run with the required incremental SDKs', () => {
  const gh = args => {
    const url = args.find(arg => arg.startsWith('repos/'));
    if (url.includes('/runs/42/artifacts')) return '';
    if (url.includes('ci.yml/runs?head_sha=')) return [42, sha, 'success', 'push', ci.path, 'master', 'CI'].join('\t');
    return github()(args);
  };
  assert.equal(resolveCiAttestation({...options, gh}), '42');
  assert.equal(resolveCiAttestation({...options, gh, requiredArtifacts: ['ci-sdk-linux-x64', 'ci-sdk-linux-aarch64']}), '41');
});
