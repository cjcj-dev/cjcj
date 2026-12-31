#!/usr/bin/env node
// Train one instrumented stage3 compiler on all workloads. A subsequent
// ordinary stage3 build consumes the published profile via findStaticPgoProfile.
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { main, parseCliArgs, repo } from './common.mjs';
import { mergePgoProfiles, pgoProfilePath, profilePattern, resolveLlvmProfdata } from './compiler/pgo.mjs';
import { cleanSdkEnvironment } from './lib/environment.mjs';
import { sdkPlatform } from './lib/platforms.mjs';

export const DEFAULT_OUTPUT = path.join(repo, 'build', 'profiles', 'cjc-selfhost.profdata');
export const DEFAULT_WORK_DIR = path.join(repo, 'build', '.pgo-train');

const USAGE = `usage: node build/train-pgo-profile.mjs [options] [-- <build-compiler args>]
  --work-dir <dir>        scratch directory (default build/.pgo-train)
  --output <file>         merged profile (default build/profiles/cjc-selfhost.profdata)
  --llvm-profdata <tool>  LLVM 23 binary (default: discover in SDKs, then PATH)
  --workload <cmd>        shell command run with the instrumented SDK, repeatable.
                          "{cjc}" is replaced by the instrumented compiler path.
  --cjc <path>            reuse an instrumented SDK's bin/cjc and skip the build
  --dry-run               print the plan, run nothing`;

export function parseTrainArgs(argv) {
  const opts = { workDir: DEFAULT_WORK_DIR, output: DEFAULT_OUTPUT,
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
      case '--output': opts.output = pgoProfilePath(value(), 'output'); break;
      case '--llvm-profdata': opts.llvmProfdata = value(); break;
      case '--workload': opts.workloads.push(value()); break;
      case '--cjc': opts.cjc = path.resolve(value()); break;
      case '--dry-run': opts.dryRun = true; break;
      case '-h': case '--help': opts.help = true; break;
      case '--': opts.buildArgs = argv.slice(i + 1); i = argv.length; break;
      default: throw Error(`unknown option ${arg}\n${USAGE}`);
    }
  }
  if (!opts.help && !opts.workloads.length) throw Error(`at least one --workload is required\n${USAGE}`);
  if (opts.cjc && opts.buildArgs.length) throw Error('--cjc cannot be combined with build arguments');
  return opts;
}

export function planTraining(opts, dir = opts.workDir) {
  const raw = path.join(dir, 'raw');
  const sdk = opts.cjc ? path.dirname(path.dirname(opts.cjc)) : path.join(dir, 'out');
  const cjc = opts.cjc ?? path.join(sdk, 'bin', 'cjc' + sdkPlatform().exe);
  const steps = [];
  if (!opts.cjc) {
    const args = [path.join(repo, 'build/build-compiler.mjs'), '--stage', 'stage3',
      '--pgo-generate', raw, '--out', sdk, ...opts.buildArgs];
    if (opts.llvmProfdata !== undefined) args.push('--llvm-profdata', opts.llvmProfdata);
    steps.push({ kind: 'build', cmd: process.execPath, args });
  }
  for (const workload of opts.workloads) {
    steps.push({ kind: 'train', shell: workload.replaceAll('{cjc}', () => cjc),
      sdk, env: { LLVM_PROFILE_FILE: profilePattern(raw) } });
  }
  steps.push({ kind: 'merge', raw, output: opts.output });
  return steps;
}

function defaultRunner(cmd, args, options = {}) {
  const r = spawnSync(cmd, args, { stdio: 'inherit', ...options });
  if (r.error) throw r.error;
  if (r.status !== 0) throw Error(`${cmd} exited with ${r.signal || r.status}`);
}

export function runTraining(opts, { run = defaultRunner, log = console.log } = {}) {
  if (opts.dryRun) {
    for (const step of planTraining(opts)) log(JSON.stringify(step));
    return;
  }
  // Use the same SDK search order as build-compiler, including options after "--".
  const build = parseCliArgs(opts.buildArgs);
  const roots = opts.cjc ? [path.dirname(path.dirname(opts.cjc))] : [build.native, build.sdk, build['host-sdk']];
  const tool = resolveLlvmProfdata(opts.llvmProfdata ?? build['llvm-profdata'], roots);

  // Never merge stale counts or recursively remove a user-supplied directory.
  fs.mkdirSync(opts.workDir, { recursive: true });
  const dir = fs.mkdtempSync(path.join(opts.workDir, 'training-'));
  try {
    const raw = path.join(dir, 'raw');
    fs.mkdirSync(raw);
    for (const step of planTraining(opts, dir)) {
      switch (step.kind) {
        case 'build':
          run(step.cmd, step.args);
          // SDK assembly itself runs the new compiler to build the plugin.
          // Those counts must not mask a workload that produced no profile.
          fs.rmSync(raw, { recursive: true, force: true });
          fs.mkdirSync(raw);
          break;
        case 'train':
          run(step.shell, [], { shell: true, env: { ...cleanSdkEnvironment(step.sdk), ...step.env } });
          break;
        case 'merge': mergePgoProfiles(step.raw, step.output, tool, { sparse: true }); break;
      }
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

if (main(import.meta.url)) {
  try {
    const opts = parseTrainArgs(process.argv.slice(2));
    if (opts.help) console.log(USAGE);
    else runTraining(opts);
  } catch (e) {
    console.error(`train-pgo-profile: ${e.message}`);
    process.exit(1);
  }
}
