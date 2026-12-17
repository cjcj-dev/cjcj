/**
 * Bounded, memory-aware scheduling for independent compiler invocations.
 *
 * Used by `test-sdk.mjs --mode installed --repo`, which compiles each compiler
 * package against a fixed import directory. The packages do not depend on each
 * other's outputs, so the order does not matter; memory does. Heavy packages run
 * one at a time with nothing beside them, then the light packages share `slots`
 * concurrent compilers.
 */
import childProcess from 'node:child_process';
import nodeOs from 'node:os';
import { heapMiB } from '../lib/budget.mjs';

const MiB = 1024 ** 2;
const GiB = 1024 * MiB;

/** Compiler packages compiled by the relocated-SDK check, in their historical order. */
export const RELOCATED_COMPILER_PACKAGES = Object.freeze(
  'option conditional_compilation mangle frontend_tool incremental_compilation modules driver meta_transformation lex ast frontend cjc basic codegen macro'.split(' '),
);

// codegen (~37k source lines) peaked at 14.9 GB RSS alone in the old compile profile.
// ast, modules, basic, macro and driver (8.5k-25k lines) have not been measured, so they
// are treated as heavy too. Everything else is at most ~6.6k lines.
export const RELOCATED_HEAVY_PACKAGES = Object.freeze(['codegen', 'ast', 'modules', 'basic', 'macro', 'driver']);

/**
 * How many light packages may compile at once, and the heap ceiling each gets.
 * The host limits match compilerStageBudget for stage3 (build/lib/budget.mjs):
 * 3 compilers only on >= 15 GiB Linux runners (they carry a 12 GiB swap file),
 * 2 on other 12-20 GiB hosts, and 14 GiB macOS runners keep 4 GiB back for the OS.
 * Hosts under 12 GiB get one slot, which runs every package alone with today's env.
 * Each shared compiler's heap ceiling is its share of the budget, at most 4 GiB.
 */
export function relocatedCompileBudget({
  os,
  totalMemory = nodeOs.totalmem(),
  cpus = nodeOs.availableParallelism(),
  explicitJobs,
} = {}) {
  const budget = Math.floor((totalMemory * 0.75) / MiB);
  let limit = 1;
  if (totalMemory >= 20 * GiB) limit = Math.max(1, Math.floor(budget / 4096));
  else if (os === 'linux' && totalMemory >= 15 * GiB) limit = 3;
  else if (totalMemory >= 12 * GiB) limit = 2;
  const smallMac = os === 'darwin' && totalMemory >= 12 * GiB && totalMemory < 16 * GiB;
  if (smallMac) limit = Math.min(limit, 2);
  const available = smallMac ? Math.min(budget, Math.floor(totalMemory / MiB) - 4096) : budget;
  const slots = explicitJobs === undefined ? Math.max(1, Math.min(cpus, limit)) : Number(explicitJobs);
  if (!Number.isSafeInteger(slots) || slots < 1) throw Error('invalid relocated compile --compile-jobs');
  return { slots, heapMiB: Math.min(4096, Math.floor(available / slots)) };
}

/**
 * Runs `compile(name, { alone })` for every name. Heavy names run first, one at a
 * time with nothing else running (`alone: true`). The rest run with at most `slots`
 * at once (`alone` is true only when `slots` is 1). After the first failure no new
 * compile starts; compiles already running are awaited, then the first error is
 * rethrown.
 */
export async function runCompilePool(names, { slots, heavy = [], compile }) {
  if (!Number.isSafeInteger(slots) || slots < 1) throw Error('compile pool needs at least one slot');
  const heavySet = new Set(heavy);
  for (const name of names.filter((n) => heavySet.has(n))) await compile(name, { alone: true });
  const light = names.filter((n) => !heavySet.has(n));
  let next = 0;
  let failure = null;
  const worker = async () => {
    while (failure === null && next < light.length) {
      const name = light[next++];
      try {
        await compile(name, { alone: slots === 1 });
      } catch (error) {
        failure ??= error;
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(slots, light.length) }, worker));
  if (failure !== null) throw failure;
}

/**
 * Environment for a compiler that shares the host with others: clamp its heap
 * ceiling (cjHeapSize) to `shareMiB`, keeping an explicit smaller ceiling.
 */
export function sharedCompilerEnv(env, shareMiB) {
  const explicit = heapMiB(env.cjHeapSize);
  if (explicit !== null && explicit <= shareMiB) return env;
  return { ...env, cjHeapSize: Math.max(4, Math.floor(shareMiB)) + 'MB' };
}

/**
 * Async counterpart of common.mjs run(): stdout and stderr are collected and printed
 * as one block when the command ends, so concurrent compiles do not interleave.
 * Rejects (after printing) when the command exits non-zero, is killed, or times out.
 */
export function runCollected(cmd, args, { cwd, env, timeout, label = cmd, print = (text) => process.stdout.write(text) } = {}) {
  const started = Date.now();
  return new Promise((resolve, reject) => {
    const child = childProcess.spawn(cmd, args, { cwd, env, timeout, stdio: ['ignore', 'pipe', 'pipe'] });
    const chunks = [];
    child.stdout.on('data', (chunk) => chunks.push(chunk));
    child.stderr.on('data', (chunk) => chunks.push(chunk));
    child.on('error', reject);
    child.on('close', (code, signal) => {
      const seconds = ((Date.now() - started) / 1000).toFixed(1);
      const output = Buffer.concat(chunks).toString('utf8');
      const status = code === 0 ? 'ok' : `failed (${signal || code})`;
      print(`== ${label}: ${status} in ${seconds}s ==\n${output}${output && !output.endsWith('\n') ? '\n' : ''}`);
      if (code === 0) resolve({ seconds: Number(seconds), output });
      else reject(Error([cmd, ...args].join(' ') + ' exited ' + (signal || code)));
    });
  });
}
