#!/usr/bin/env node
// Two-stage PGO training for the self-hosted cjc.
//
// Stage A builds an instrumented compiler, runs the training workloads and
// merges the call/inline counts into stage-a.profdata. Inlining the hot calls
// changes the functions' blocks, so stage B rebuilds an instrumented compiler
// and trains again to get block counts for that shape. The final profile is
// stage A and stage B merged (stage B weighted higher) into
// build/profiles/cjc-selfhost.profdata. A stale profile only costs speed.
//
// build-compiler.mjs rejects --pgo-generate together with --pgo-profile, so
// stage B cannot consume stage A while instrumenting; stage A is folded in at
// merge time instead.
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
export const DEFAULT_OUTPUT = path.join(ROOT, 'build', 'profiles', 'cjc-selfhost.profdata');
export const DEFAULT_WORK_DIR = path.join(ROOT, 'build', '.pgo-train');
export const STAGE_B_WEIGHT = 2;

const USAGE = `usage: node build/train-pgo-profile.mjs [options] [-- <build-compiler args>]
  --work-dir <dir>        scratch directory (default build/.pgo-train)
  --output <file>         merged profile (default build/profiles/cjc-selfhost.profdata)
  --llvm-profdata <tool>  llvm-profdata binary (default: llvm-profdata on PATH)
  --workload <cmd>        training command run with the instrumented cjc; repeatable.
                          "{cjc}" is replaced by the instrumented compiler path.
  --cjc <path>            instrumented compiler produced by the build (default <work>/stage-X/out/bin/cjc)
  --dry-run               print the plan, run nothing`;

export function parseTrainArgs(argv) {
  const opts = { workDir: DEFAULT_WORK_DIR, output: DEFAULT_OUTPUT, llvmProfdata: 'llvm-profdata',
    workloads: [], cjc: null, dryRun: false, help: false, buildArgs: [] };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const value = () => {
      const v = argv[++i];
      if (v === undefined || v === '') throw Error(`${arg} requires a value`);
      return v;
    };
    switch (arg) {
      case '--work-dir': opts.workDir = path.resolve(value()); break;
      case '--output': opts.output = path.resolve(value()); break;
      case '--llvm-profdata': opts.llvmProfdata = value(); break;
      case '--workload': opts.workloads.push(value()); break;
      case '--cjc': opts.cjc = path.resolve(value()); break;
      case '--dry-run': opts.dryRun = true; break;
      case '-h': case '--help': opts.help = true; break;
      case '--': opts.buildArgs = argv.slice(i + 1); i = argv.length; break;
      default: throw Error(`unknown option ${arg}\n${USAGE}`);
    }
  }
  if (path.extname(opts.output) !== '.profdata') throw Error('--output requires a .profdata file');
  if (!opts.help && !opts.workloads.length) throw Error(`at least one --workload is required\n${USAGE}`);
  return opts;
}

export function stagePaths(workDir, stage) {
  const dir = path.join(workDir, `stage-${stage}`);
  return { dir, raw: path.join(dir, 'raw'), out: path.join(dir, 'out'), profile: path.join(dir, `stage-${stage}.profdata`) };
}

export function expandWorkload(command, cjc) {
  return command.split('{cjc}').join(cjc);
}

export function mergeArgs(output, inputs, weighted = []) {
  return ['merge', '--instr', '--failure-mode=any', `-output=${output}`,
    ...weighted.map(([weight, file]) => `-weighted-input=${weight},${file}`), ...inputs];
}

// A pure description of every command; main() only walks it.
export function planTraining(opts) {
  const steps = [];
  const a = stagePaths(opts.workDir, 'a');
  const b = stagePaths(opts.workDir, 'b');
  for (const [stage, p] of [['a', a], ['b', b]]) {
    const cjc = opts.cjc ?? path.join(p.out, 'bin', 'cjc');
    steps.push({ stage, kind: 'clean', dir: p.dir });
    steps.push({ stage, kind: 'build', cmd: process.execPath,
      args: [path.join(ROOT, 'build', 'build-compiler.mjs'), '--stage', 'stage3', '--pgo-generate', p.raw,
        '--output', p.out, ...opts.buildArgs] });
    for (const w of opts.workloads)
      steps.push({ stage, kind: 'train', shell: expandWorkload(w, cjc), env: { LLVM_PROFILE_FILE: path.join(p.raw, 'cjc-%p.profraw') } });
    if (stage === 'a') steps.push({ stage, kind: 'merge', rawDir: p.raw, args: (raws) => mergeArgs(p.profile, raws) });
  }
  const tmp = `${opts.output}.tmp`;
  steps.push({ stage: 'final', kind: 'merge', rawDir: b.raw, tmp,
    args: (raws) => mergeArgs(tmp, [], [[1, a.profile], ...raws.map((r) => [STAGE_B_WEIGHT, r])]) });
  steps.push({ stage: 'final', kind: 'validate', args: ['show', '--instr', tmp] });
  steps.push({ stage: 'final', kind: 'publish', from: tmp, to: opts.output });
  return steps;
}

export function listRaw(dir, fsImpl = fs) {
  if (!fsImpl.existsSync(dir)) return [];
  return fsImpl.readdirSync(dir).filter((n) => n.endsWith('.profraw')).sort().map((n) => path.join(dir, n));
}

function defaultRunner(cmd, args, options = {}) {
  const r = options.shell
    ? spawnSync(options.shell, { shell: true, stdio: 'inherit', env: { ...process.env, ...options.env } })
    : spawnSync(cmd, args, { stdio: 'inherit', env: { ...process.env, ...options.env } });
  if (r.error) throw r.error;
  if (r.status !== 0) throw Error(`${options.shell ?? [cmd, ...args].join(' ')} exited with ${r.status}`);
}

export function runTraining(opts, { run = defaultRunner, fsImpl = fs, log = console.log } = {}) {
  for (const step of planTraining(opts)) {
    if (opts.dryRun) { log(`[${step.stage}] ${step.kind} ${JSON.stringify(step.shell ?? step.args ?? step.dir ?? step.to)}`); continue; }
    switch (step.kind) {
      case 'clean':
        fsImpl.rmSync(step.dir, { recursive: true, force: true });
        fsImpl.mkdirSync(path.join(step.dir, 'raw'), { recursive: true });
        break;
      case 'build': run(step.cmd, step.args); break;
      case 'train': run(null, null, { shell: step.shell, env: step.env }); break;
      case 'merge': {
        const raws = listRaw(step.rawDir, fsImpl);
        if (!raws.length) throw Error(`stage ${step.stage}: no .profraw files in ${step.rawDir}`);
        if (step.tmp) fsImpl.mkdirSync(path.dirname(step.tmp), { recursive: true });
        run(opts.llvmProfdata, step.args(raws));
        break;
      }
      case 'validate': run(opts.llvmProfdata, step.args); break;
      case 'publish': fsImpl.renameSync(step.from, step.to); break;
      default: throw Error(`unknown step ${step.kind}`);
    }
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  try {
    const opts = parseTrainArgs(process.argv.slice(2));
    if (opts.help) console.log(USAGE);
    else runTraining(opts);
  } catch (e) {
    console.error(`train-pgo-profile: ${e.message}`);
    process.exit(1);
  }
}
