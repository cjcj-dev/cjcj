import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';

test('test index covers each tracked suite, fixture directory and gate script', () => {
  const index = fs.readFileSync(path.join(repo, 'tests/README.md'), 'utf8');
  const tracked = execFileSync('git', ['ls-files', 'tests', 'scripts'],
    { cwd: repo, encoding: 'utf8' });
  const entries = new Set();
  for (const file of tracked.trim().split(/\r?\n/)) {
    const [area, name, child, grandchild] = file.split('/');
    if (child || area === 'scripts') entries.add(name);
    // These trees group suites, fixtures or scripts one level down.
    if (['fixtures', 'integration'].includes(name) && grandchild) entries.add(child);
    if (['gates', 'soundness'].includes(name)) entries.add(child);
  }
  for (const name of ['Driver', 'primitive_loop_codegen', 'objc_preamble_unit.py', 'generic_tuple_payload']) {
    assert.ok(entries.has(name), name);
  }
  const referenced = new Set([...index.matchAll(/`([^`\n]+)`/g)]
    .map(match => match[1].split('/').at(-1)));
  assert.deepEqual([...entries].filter(name => !referenced.has(name)), []);
});

test('documented repository scripts and workflow entry points resolve', () => {
  const files = ['README.md', 'tests/README.md', ...fs.globSync(
    ['docs/**/*.md', '.github/workflows/*.yml'], { cwd: repo },
  )];
  // Check repository paths and skip suffixes of paths qualified by another tree.
  const script = /(?<![\w/-])(?:\.\.?\/)*((?:(?:scripts|tests?|ci|build|runtime_shim|schema)\/|\.github\/workflows\/)[\w*./-]+\.(?:py|mjs|sh|ps1|bat|yml|fbs))\b/g;
  for (const file of files) {
    const body = fs.readFileSync(path.join(repo, file), 'utf8');
    for (const ref of new Set([...body.matchAll(script)].map((match) => match[1]))) {
      assert.ok(fs.globSync(ref, { cwd: repo }).length, file + ' references missing ' + ref);
    }
  }
});

test('unified runner resolves suites from every test tree and forwards arguments', () => {
  const runner = path.join(repo, 'tests/run.py');
  const python = process.platform === 'win32' ? 'python' : 'python3';
  const list = execFileSync(python, [runner, '--list'], { encoding: 'utf8' });
  for (const row of list.trim().split(/\r?\n/)) {
    const [name, entry] = row.split('\t');
    if (name === 'host' || name === 'sdk_build' || name.startsWith('codegen ')) continue;
    assert.ok(fs.statSync(path.join(repo, entry)).isFile(), name);
  }
  for (const name of ['primitive_loop_codegen', 'fresh_array_fill', 'generic_tuple_payload', 'objc_preamble_unit.py']) {
    assert.ok(list.includes(name + '\t'), name);
    const help = execFileSync(python, [runner, name, '--help'], { encoding: 'utf8' });
    assert.match(help, /usage:/);
  }
});
