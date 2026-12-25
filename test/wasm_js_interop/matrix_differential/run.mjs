#!/usr/bin/env node
// Builds the matrix at every level, runs each generated adapter and compares the levels.
//   CJC=<cjc> node run.mjs [--filter <regexp>] [--out <dir>] [--reuse] [--split]
// --out keeps the artifacts, --reuse checks the artifacts of an earlier --out run without compiling and
// --split builds one module per cell to find every failing cell instead of the first one.
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {mkdir, mkdtemp, readFile, rm, writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {parseArgs} from 'node:util';
import {cells, pairs, sources} from './matrix.mjs';
import {adapterExports, compare, wasmExports} from './oracle.mjs';

const {values: options} = parseArgs({options: {
  filter: {type: 'string'}, out: {type: 'string'}, reuse: {type: 'boolean'}, split: {type: 'boolean'},
}});
if (options.reuse && !options.out) throw new Error('--reuse needs the --out directory of an earlier run');
const levels = ['-O0', '-O2', '-Oz'];
const compiler = process.env.CJC || 'cjc', node = process.env.NODE || process.execPath;
const jobs = Number(process.env.MATRIX_JOBS || 2);
const out = options.out ? path.resolve(options.out) : await mkdtemp(path.join(tmpdir(), 'cj-matrix-'));

const all = cells();
const selected = options.filter ? all.filter(c => new RegExp(options.filter).test(c.id)) : all;
if (!selected.length) throw new Error('no cell matches ' + options.filter);
if (!options.filter) assert.deepEqual(pairs(selected), pairs(all));
const modules = options.split
  ? selected.flatMap(cell => sources([cell]).map(m => ({...m, label: cell.id, filter: `^${cell.id}$`})))
  : sources(selected).map(m => ({...m, label: m.name, filter: options.filter ?? ''}));

function run(command, args, cwd) {
  return new Promise(resolve => {
    const child = spawn(command, args, {cwd, stdio: ['ignore', 'pipe', 'pipe'], timeout: 300_000});
    let stdout = '', stderr = '';
    child.stdout.setEncoding('utf8').on('data', s => { stdout += s; });
    child.stderr.setEncoding('utf8').on('data', s => { stderr += s; });
    child.on('error', e => resolve({failure: e.message, stdout, stderr}));
    child.on('close', (code, signal) =>
      resolve({failure: signal ? `killed by ${signal}` : code ? `exit code ${code}` : null, stdout, stderr}));
  });
}
const excerpt = text => text.replace(/\x1b\[[0-9;]*m/g, '').trim().split('\n').slice(0, 25).map(s => '    ' + s).join('\n');

async function build(module, level) {
  const directory = path.join(out, module.label, level.slice(1));
  const problems = [];
  if (!options.reuse) {
    await rm(directory, {recursive: true, force: true});
    await mkdir(directory, {recursive: true});
    await writeFile(path.join(directory, module.name + '.cj'), module.cj);
    await writeFile(path.join(directory, 'host.mjs'), module.host);
    const result = await run(compiler, ['--target=wasm32-js', '--output-type=dylib', '--wasm-js-asset', 'host.mjs',
      level, module.name + '.cj', '-o', module.name + '.wasm'], directory);
    if (result.failure) {
      return {level, problems: [`${module.label} ${level}: the compiler failed (${result.failure})\n${excerpt(result.stdout + result.stderr)}`]};
    }
  }
  const probe = await run(node, ['--experimental-wasm-jspi', path.join(import.meta.dirname, 'probe.mjs'), directory,
    module.name, module.filter], directory);
  for (const line of probe.stdout.split('\n').filter(Boolean)) {
    const {cell, step, value, expected} = JSON.parse(line);
    if (expected !== undefined) {
      problems.push(`${cell} ${level}: step ${step} returned ${JSON.stringify(value)}, expected ${JSON.stringify(expected)}`);
    }
  }
  if (probe.failure && !problems.length) problems.push(`${module.label} ${level}: the adapter failed (${probe.failure})\n${excerpt(probe.stderr)}`);
  return {level, problems, stdout: probe.stdout,
    wasm: await readFile(path.join(directory, module.name + '.wasm')),
    adapter: await readFile(path.join(directory, module.name + '.mjs'), 'utf8')};
}

// The oracle has to reject a lost export and a changed value, and name both.
function checkOracle(module, runs) {
  const [reference, second] = runs;
  const reject = (change, expected) => {
    const problems = compare(module, [reference, {...second, ...change}]);
    assert.ok(problems.length && problems.every(p => p.includes(second.level)) && problems.some(p => p.includes(expected)),
      `the oracle missed ${expected}: ${problems.join('; ')}`);
  };
  const symbol = [...adapterExports(second.adapter)].find(name => name.startsWith('cjw_'));
  const wasm = Buffer.from(second.wasm);
  wasm[wasmExports(wasm).find(e => e.name === symbol).offset] ^= 1;
  reject({wasm}, `lost export ${symbol}`);
  const lines = second.stdout.split('\n');
  const record = JSON.parse(lines[0]);
  lines[0] = JSON.stringify({...record, value: 'changed'});
  reject({stdout: lines.join('\n')}, record.cell);
}

const started = performance.now();
const problems = [], tasks = modules.flatMap(module => levels.map((level, i) => ({module, level, i})));
const results = new Map(modules.map(m => [m, []]));
await Promise.all(Array.from({length: Math.max(1, jobs)}, async () => {
  for (let task; (task = tasks.shift());) results.get(task.module)[task.i] = await build(task.module, task.level);
}));
for (const [module, runs] of results) {
  problems.push(...runs.flatMap(r => r.problems));
  const complete = runs.filter(r => r.wasm);
  if (complete.length < 2) continue;
  const mismatches = compare(module.label, complete);
  problems.push(...mismatches);
  if (!mismatches.length && complete.length === levels.length) checkOracle(module.label, complete);
}
if (!options.out) await rm(out, {recursive: true, force: true});
for (const problem of problems) console.error('FAIL ' + problem);
const seconds = ((performance.now() - started) / 1000).toFixed(1);
console.log(`matrix differential: ${selected.length} cells, ${pairs(selected).size} pairs, ${modules.length} modules at ` +
  `${levels.join(' ')} in ${seconds}s: ${problems.length ? problems.length + ' problems' : 'passed'}`);
process.exitCode = problems.length ? 1 : 0;
