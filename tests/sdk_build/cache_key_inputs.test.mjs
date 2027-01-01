// Cache keys that name build modules one by one must cover everything those modules import:
// a missing module lets an edit to it restore an artifact built by the old code.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { CANGJIE_PASSES_ARCHIVE } from '../../build/package/layout.mjs';

const NON_DARWIN_STDX_CMD = ['node build/build-extras.mjs --only "$only" --sdk ../host-sdk --include ../base/native/include --host-sdk ../base/host --sources ../src'];
const NON_DARWIN_TOOLS_CMD = ['node build/build-extras.mjs --only stdx,tools --stdx-subset minimal --sdk ../host-sdk --include ../base/native/include --host-sdk ../base/host --sources ../src --cjbind "../base/tools/cjbind$suffix" --lombok ../jars/lombok-1.18.36.jar'];
const EXTRAS_JOBS = {
  'host-sdk-extras-stdx-linux-x64': NON_DARWIN_STDX_CMD,
  'host-sdk-extras-tools-linux-x64': NON_DARWIN_TOOLS_CMD,
  'host-sdk-extras-stdx-linux-aarch64': NON_DARWIN_STDX_CMD,
  'host-sdk-extras-tools-linux-aarch64': NON_DARWIN_TOOLS_CMD,
  'host-sdk-extras-stdx-windows-x64': NON_DARWIN_STDX_CMD,
  'host-sdk-extras-tools-windows-x64': NON_DARWIN_TOOLS_CMD,
  'host-sdk-extras-stdx-darwin': ['node build/build-extras.mjs --only stdx --platform "$PLATFORM" --sdk ../host-sdk --host-sdk ../linux-sdk --cjpm-sdk ../linux-host --sources ../src --include ../base/native/include'],
  'host-sdk-extras-tools-darwin': ['node build/build-extras.mjs --only stdx,tools --stdx-subset minimal --platform "$PLATFORM" --sdk ../host-sdk --host-sdk ../linux-sdk --cjpm-sdk ../linux-host --sources ../src --include ../base/native/include --cjbind ../base/tools/cjbind --target-node "$RUNNER_TEMP/darwin-node/node"'],
};

function jobs(name) {
  const result = spawnSync('/usr/bin/python3', ['-c', 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))'],
    { input: fs.readFileSync(path.join(repo, '.github/workflows', name)), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout).jobs;
}

/** `entry` and every local module it reaches through static or dynamic imports. */
function moduleClosure(entry) {
  const seen = new Set();
  const visit = (file) => {
    if (seen.has(file)) return;
    seen.add(file);
    const text = fs.readFileSync(path.join(repo, file), 'utf8');
    for (const [, target] of text.matchAll(/(?:\bfrom\s*|\bimport\s*\(\s*|\bimport\s+)['"](\.[^'"]+)['"]/g))
      visit(path.posix.join(path.posix.dirname(file), target));
  };
  visit(entry);
  return [...seen].sort();
}

function hashPatterns(expression) {
  const calls = [...expression.matchAll(/hashFiles\(([^)]*)\)/g)];
  assert.equal(calls.length, 1, expression);
  return [...calls[0][1].matchAll(/'([^']+)'/g)].map(([, pattern]) => pattern);
}

function uncovered(entry, patterns) {
  const covers = (pattern, file) => pattern.endsWith('/**') ? file.startsWith(pattern.slice(0, -2)) : pattern === file;
  return moduleClosure(entry).filter((file) => !patterns.some((pattern) => covers(pattern, file)));
}

const keyStep = (steps) => steps.find((step) => step.id === 'extras_cache_key');

test('the import walker sees direct, transitive and re-exported build modules', () => {
  const closure = moduleClosure('build/build-extras.mjs');
  for (const file of ['build/common.mjs', 'build/lib/budget.mjs', 'build/lib/sdk-install.mjs', 'build/package/layout.mjs'])
    assert.ok(closure.includes(file), file);
});

test('host extras cache recipes hash build-extras.mjs and every module it imports', () => {
  const release = jobs('release.yml');
  for (const name of Object.keys(EXTRAS_JOBS)) {
    const patterns = hashPatterns(keyStep(release[name].steps).env.RECIPE);
    assert.deepEqual(uncovered('build/build-extras.mjs', patterns), [], name);
    for (const pattern of patterns.filter((file) => !file.endsWith('/**')))
      assert.ok(fs.existsSync(path.join(repo, pattern)), `${name}: ${pattern} does not exist`);
  }
});

test('the cross-std recipes hash build-runtime.mjs, build-stdlib.mjs, setup.mjs and build-extras.mjs closures', () => {
  const crossJobs = Object.entries(jobs('release.yml')).filter(([name]) => name.startsWith('cross-std-'));
  assert.ok(crossJobs.length > 0);
  for (const [name, { steps }] of crossJobs) {
    const key = steps.find((step) => step.id === 'cross_cache_key');
    const crossPatterns = hashPatterns(key.env.CROSS_STD_RECIPE);
    for (const entry of ['build/build-runtime.mjs', 'build/build-stdlib.mjs', 'build/setup.mjs']) {
      assert.deepEqual(uncovered(entry, crossPatterns), [], `${name} CROSS_STD_RECIPE (${entry})`);
    }
    const stdxPatterns = hashPatterns(key.env.STDX_RECIPE);
    assert.deepEqual(uncovered('build/build-extras.mjs', stdxPatterns), [], `${name} STDX_RECIPE`);
  }
});

// The recipes do not hash release.yml, so unrelated workflow edits keep the overlays. The commands
// it runs still decide their content: change a command here only together with its key version.
test('host extras recipes skip release.yml while their build commands stay pinned to key v1', () => {
  const release = jobs('release.yml');
  for (const [name, commands] of Object.entries(EXTRAS_JOBS)) {
    const { steps } = release[name];
    const key = keyStep(steps);
    assert.ok(!hashPatterns(key.env.RECIPE).includes('.github/workflows/release.yml'), name);
    assert.match(key.run, /key=host-extras-(?:stdx|tools)-v1-/, name);
    const actual = steps.flatMap((step) => (step.run ?? '').split('\n')).map((line) => line.trim())
      .filter((line) => line.startsWith('node build/build-extras.mjs '));
    assert.deepEqual(actual, commands, `${name}: bump the host-extras key version with this command`);
  }
});

test('host extras cache keys hash runtime/include and tools hash the LLVM passes archive', () => {
  const release = jobs('release.yml');
  for (const name of Object.keys(EXTRAS_JOBS)) {
    const [, stdPaths] = keyStep(release[name].steps).run.match(/^\s*final_std_hash=.* --paths ([^\s)]+)\)$/m);
    assert.ok(stdPaths.split(',').includes('runtime/include'), `${name}: final_std_hash must cover runtime/include`);
  }
  for (const name of Object.keys(EXTRAS_JOBS).filter((job) => job.includes('-tools-'))) {
    const [, paths] = keyStep(release[name].steps).run.match(/^\s*frontend_cjo_hash=.* --paths ([^\s)]+)\)$/m);
    assert.deepEqual(paths.split(','), ['share/cjcj/cjo', 'share/cjcj/runtime_shim', CANGJIE_PASSES_ARCHIVE], name);
  }
});

// The LLVM key leaves out budget.mjs on purpose: build-llvm.mjs takes only its job count from it, and
// retuning parallelism must not cold-start every LLVM cache (see ci_modules.test.mjs).
test('Prepare native cache keys hash every module their build scripts import', () => {
  const text = fs.readFileSync(path.join(repo, '.github/workflows/prepare.yml'), 'utf8');
  for (const [anchor, entry, exempt] of [
    ['llvm_cache_key', 'build/build-llvm.mjs', ['build/lib/budget.mjs']],
    ['runtime_cache_key', 'build/build-runtime.mjs', []],
  ]) {
    const [, key] = text.match(new RegExp(`&${anchor} ([^\\n]+)`));
    assert.deepEqual(uncovered(entry, hashPatterns(key)), exempt, anchor);
  }
});
