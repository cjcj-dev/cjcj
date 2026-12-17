// actions/upload-artifact rejects `.`/`..` path segments ("Relative pathing '.' and '..' is
// not allowed"), so artifact staging directories outside the checkout live under runner.temp.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { repo } from '../../build/common.mjs';

const ARTIFACT_ACTION = /^actions\/(upload|download)-artifact@/;

function yamlFiles(dir) {
  const out = [];
  for (const entry of fs.readdirSync(path.join(repo, dir), { withFileTypes: true })) {
    const rel = path.posix.join(dir, entry.name);
    if (entry.isDirectory()) out.push(...yamlFiles(rel));
    else if (/\.ya?ml$/.test(entry.name)) out.push(rel);
  }
  return out.sort();
}

function parseYaml(files) {
  const script = 'import json,sys,yaml\nfiles=json.load(sys.stdin)\nprint(json.dumps({f: yaml.safe_load(open(f)) for f in files}))';
  const result = spawnSync('/usr/bin/python3', ['-c', script], { cwd: repo, input: JSON.stringify(files), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

// Every step of every job (workflows) and of composite actions, after YAML anchors resolve.
function artifactSteps(parsed) {
  const out = [];
  for (const [file, doc] of Object.entries(parsed)) {
    const stepLists = [];
    for (const [job, def] of Object.entries(doc?.jobs ?? {})) stepLists.push([job, def?.steps ?? []]);
    if (Array.isArray(doc?.runs?.steps)) stepLists.push(['(composite)', doc.runs.steps]);
    for (const [job, steps] of stepLists) {
      steps.forEach((step, index) => {
        if (typeof step?.uses === 'string' && ARTIFACT_ACTION.test(step.uses)) out.push({ file, job, index, step });
      });
    }
  }
  return out;
}

// `path:` may hold several newline-separated patterns (with `!` exclusions).
function relativeSegments(value) {
  return String(value ?? '').split('\n').map(line => line.trim().replace(/^!/, '')).filter(Boolean)
    .filter(pattern => pattern.split(/[\\/]/).some(segment => segment === '.' || segment === '..'));
}

test('relative-segment detector flags ../ and ./ patterns', () => {
  assert.deepEqual(relativeSegments('../stdlib-shard'), ['../stdlib-shard']);
  assert.deepEqual(relativeSegments('a\n!../b\n./c'), ['../b', './c']);
  assert.deepEqual(relativeSegments('dir/../x'), ['dir/../x']);
  assert.deepEqual(relativeSegments('${{ runner.temp }}/stdlib-shard\narchives/*\ncross.tar'), []);
});

test('no actions/upload-artifact or actions/download-artifact step uses ../ (or ./) in path', () => {
  const workflows = yamlFiles('.github/workflows');
  assert.ok(workflows.length > 0);
  const files = [...workflows, ...(fs.existsSync(path.join(repo, '.github/actions')) ? yamlFiles('.github/actions') : [])];
  const steps = artifactSteps(parseYaml(files));
  assert.ok(steps.some(({ step }) => step.uses.startsWith('actions/upload-artifact@')), 'expected upload-artifact steps');
  assert.ok(steps.some(({ step }) => step.uses.startsWith('actions/download-artifact@')), 'expected download-artifact steps');
  const offenders = steps.flatMap(({ file, job, index, step }) =>
    relativeSegments(step.with?.path).map(pattern => `${file} ${job} step ${index} (${step.uses}): path ${pattern}`));
  assert.deepEqual(offenders, []);
});

test('stdlib shard artifacts are staged under runner.temp', () => {
  const parsed = parseYaml(['.github/workflows/prepare.yml', '.github/workflows/release-host-sdk.yml']);
  const paths = artifactSteps(parsed).map(({ step }) => step.with?.path);
  for (const dir of ['stdlib-shard', 'stdlib-shards']) assert.ok(paths.includes(`\${{ runner.temp }}/${dir}`), dir);
  for (const file of Object.keys(parsed)) {
    const text = fs.readFileSync(path.join(repo, file), 'utf8');
    assert.doesNotMatch(text, /\.\.\/(stdlib-shards?|linux-base)\b/, file);
  }
});
