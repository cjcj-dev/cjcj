import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { parseCliArgs, repo } from '../../build/common.mjs';
import { pgoBuildOptions } from '../../build/compiler/pgo.mjs';
import {
  DEFAULT_OUTPUT, parseTrainArgs, planTraining, runTraining,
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

test('one stage3 build feeds every workload and the real compiler CLI parser', () => {
  const work = path.resolve('work dir');
  const opts = parseTrainArgs(['--work-dir', work, '--llvm-profdata', 'tool',
    '--workload', '"{cjc}" a.cj', '--workload', '"{cjc}" b.cj', '--',
    '--sdk=/parent', '--std', '/std', '--native', '/native']);
  const steps = planTraining(opts);
  assert.deepEqual(steps.map(s => s.kind), ['build', 'train', 'train', 'merge']);
  const [build, first, second, merge] = steps;
  assert.equal(build.cmd, process.execPath);
  assert.equal(build.args[0], path.join(repo, 'build/build-compiler.mjs'));
  const cli = parseCliArgs(build.args.slice(1));
  assert.equal(cli.stage, 'stage3');
  assert.equal(cli.out, path.join(work, 'out'));
  assert.equal(cli.output, undefined);
  assert.equal(cli['pgo-generate'], path.join(work, 'raw'));
  assert.equal(cli['llvm-profdata'], 'tool');
  assert.equal(cli.sdk, '/parent');
  assert.equal(cli.native, '/native');
  assert.equal(cli.std, '/std');
  assert.equal(pgoBuildOptions(cli).generateDir, merge.raw);
  assert.equal(merge.output, DEFAULT_OUTPUT);
  for (const [step, input] of [[first, 'a'], [second, 'b']]) {
    const cjc = path.join(cli.out, 'bin', process.platform === 'win32' ? 'cjc.exe' : 'cjc');
    assert.equal(step.shell, `"${cjc}" ${input}.cj`);
    assert.equal(step.sdk, cli.out);
    assert.equal(step.env.LLVM_PROFILE_FILE, path.join(merge.raw, 'cjc-%p.profraw'));
  }
});

test('dry run needs no tools and creates no scratch files', (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pgo-plan-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const lines = [];
  runTraining(parseTrainArgs(['--work-dir', dir, '--llvm-profdata', 'missing', '--workload', 'w', '--dry-run']),
    { run: () => assert.fail('ran'), log: l => lines.push(JSON.parse(l)) });
  assert.deepEqual(lines.map(s => s.kind), ['build', 'train', 'merge']);
  assert.deepEqual(fs.readdirSync(dir), []);
});
