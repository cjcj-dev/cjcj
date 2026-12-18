import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { compareTrees, verifyDeterminism } from '../../build/verify-determinism.mjs';

function put(file, body) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, body);
}

function fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-determinism-test-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  return root;
}

test('determinism comparison hashes files and reports missing and changed paths', (t) => {
  const root = fixture(t);
  const left = path.join(root, 'left');
  const right = path.join(root, 'right');
  put(path.join(left, 'bin/cjc'), 'same');
  put(path.join(right, 'bin/cjc'), 'same');
  put(path.join(left, 'only-left'), 'left');
  put(path.join(right, 'changed'), 'left');
  put(path.join(left, 'changed'), 'left');
  put(path.join(right, 'changed'), 'right');
  const result = compareTrees(left, right);
  assert.equal(result.equal, false);
  assert.deepEqual(result.differences.map(({ rel }) => rel), ['changed', 'only-left']);
  assert.notEqual(result.leftDigest, result.rightDigest);
  assert.throws(() => verifyDeterminism(left, right, { log: () => {} }), /2 differing file/);
});

test('matching stage trees verify successfully and the CLI accepts positional and named roots', (t) => {
  const root = fixture(t);
  const left = path.join(root, 'left');
  const right = path.join(root, 'right');
  put(path.join(left, 'a/file'), 'same');
  put(path.join(right, 'a/file'), 'same');
  assert.equal(verifyDeterminism(left, right, { log: () => {} }).equal, true);
  for (const args of [[left, right], ['--left', left, '--right', right]]) {
    const result = spawnSync(process.execPath, [path.join(repo, 'build/verify-determinism.mjs'), ...args], { encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /Determinism verified/);
  }
});
