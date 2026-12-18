import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {
  DEFAULT_OUTPUT, STAGE_B_WEIGHT, expandWorkload, listRaw, mergeArgs, parseTrainArgs, planTraining, runTraining, stagePaths,
} from '../../build/train-pgo-profile.mjs';

test('parseTrainArgs defaults and overrides', () => {
  const d = parseTrainArgs(['--workload', 'w']);
  assert.equal(d.output, DEFAULT_OUTPUT);
  assert.ok(d.output.endsWith(path.join('build', 'profiles', 'cjc-selfhost.profdata')));
  assert.deepEqual(d.workloads, ['w']);
  const o = parseTrainArgs(['--work-dir', '/w', '--output', '/o/x.profdata', '--llvm-profdata', 'lp15',
    '--workload', 'a', '--workload', 'b', '--dry-run', '--', '--native', '/sdk']);
  assert.equal(o.workDir, path.resolve('/w'));
  assert.equal(o.llvmProfdata, 'lp15');
  assert.deepEqual(o.workloads, ['a', 'b']);
  assert.deepEqual(o.buildArgs, ['--native', '/sdk']);
  assert.equal(o.dryRun, true);
});

test('parseTrainArgs rejects bad input', () => {
  assert.throws(() => parseTrainArgs([]), /--workload is required/);
  assert.throws(() => parseTrainArgs(['--workload']), /requires a value/);
  assert.throws(() => parseTrainArgs(['--workload', 'w', '--output', 'x.txt']), /\.profdata/);
  assert.throws(() => parseTrainArgs(['--bogus']), /unknown option/);
  assert.equal(parseTrainArgs(['--help']).help, true);
});

test('helpers', () => {
  assert.equal(expandWorkload('{cjc} a.cj && {cjc} b.cj', '/c'), '/c a.cj && /c b.cj');
  assert.deepEqual(stagePaths('/w', 'a'), { dir: '/w/stage-a', raw: '/w/stage-a/raw', out: '/w/stage-a/out', profile: '/w/stage-a/stage-a.profdata' });
  assert.deepEqual(mergeArgs('/o', ['/r1'], [[2, '/p']]), ['merge', '--instr', '--failure-mode=any', '-output=/o', '-weighted-input=2,/p', '/r1']);
});

test('planTraining orders stage A before stage B and merges both', () => {
  const steps = planTraining(parseTrainArgs(['--work-dir', '/w', '--output', '/o/p.profdata', '--workload', '{cjc} x']));
  assert.deepEqual(steps.map((s) => `${s.stage}:${s.kind}`), [
    'a:clean', 'a:build', 'a:train', 'a:merge', 'b:clean', 'b:build', 'b:train', 'final:merge', 'final:validate', 'final:publish']);
  const buildA = steps[1];
  assert.ok(buildA.args.includes('--pgo-generate'));
  assert.ok(buildA.args.includes('/w/stage-a/raw'));
  assert.equal(steps[2].shell, '/w/stage-a/out/bin/cjc x');
  assert.equal(steps[2].env.LLVM_PROFILE_FILE, '/w/stage-a/raw/cjc-%p.profraw');
  assert.deepEqual(steps[3].args(['/r']), mergeArgs('/w/stage-a/stage-a.profdata', ['/r']));
  const final = steps[7].args(['/w/stage-b/raw/1.profraw']);
  assert.ok(final.includes('-weighted-input=1,/w/stage-a/stage-a.profdata'));
  assert.ok(final.includes(`-weighted-input=${STAGE_B_WEIGHT},/w/stage-b/raw/1.profraw`));
  assert.ok(final.includes('-output=/o/p.profdata.tmp'));
  assert.deepEqual(steps[9], { stage: 'final', kind: 'publish', from: '/o/p.profdata.tmp', to: '/o/p.profdata' });
});

test('runTraining drives a fake toolchain end to end', (t) => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'pgo-train-'));
  t.after(() => fs.rmSync(work, { recursive: true, force: true }));
  const output = path.join(work, 'profiles', 'cjc-selfhost.profdata');
  const calls = [];
  const run = (cmd, args, options = {}) => {
    calls.push(options.shell ? ['shell', options.shell] : [cmd, ...args]);
    if (options.shell) {
      const raw = path.dirname(options.env.LLVM_PROFILE_FILE);
      fs.writeFileSync(path.join(raw, `cjc-${calls.length}.profraw`), 'raw');
    } else if (cmd === 'lp' && args[0] === 'merge') {
      fs.writeFileSync(args.find((a) => a.startsWith('-output=')).slice(8), 'indexed');
    }
  };
  runTraining(parseTrainArgs(['--work-dir', work, '--output', output, '--llvm-profdata', 'lp', '--workload', '{cjc} t']), { run });
  assert.equal(fs.readFileSync(output, 'utf8'), 'indexed');
  assert.equal(fs.existsSync(`${output}.tmp`), false);
  assert.equal(calls.filter((c) => c[0] === 'lp' && c[1] === 'merge').length, 2);
  assert.deepEqual(calls.at(-1), ['lp', 'show', '--instr', `${output}.tmp`]);
  assert.deepEqual(listRaw(path.join(work, 'stage-b', 'raw')).length, 1);
});

test('runTraining fails when a stage produced no profiles and keeps the old profile', (t) => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'pgo-train-'));
  t.after(() => fs.rmSync(work, { recursive: true, force: true }));
  const output = path.join(work, 'old.profdata');
  fs.writeFileSync(output, 'previous');
  assert.throws(() => runTraining(parseTrainArgs(['--work-dir', work, '--output', output, '--workload', 'true']), { run: () => {} }),
    /stage a: no \.profraw/);
  assert.equal(fs.readFileSync(output, 'utf8'), 'previous');
});

test('dry run executes nothing', () => {
  const lines = [];
  runTraining(parseTrainArgs(['--work-dir', '/nonexistent/w', '--workload', 'w', '--dry-run']),
    { run: () => assert.fail('ran'), log: (l) => lines.push(l) });
  assert.equal(lines.length, 10);
});
