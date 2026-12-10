/**
 * Memory and parallelism budgets for compiler invocations. The self-hosted
 * compiler's heap (cjHeapSize) and the number of concurrent jobs are chosen
 * together so a build does not exhaust RAM on small CI workers.
 */

import os from 'node:os';
import { jobs } from './cli.mjs';

const MiB = 1024 ** 2;

const GiB = 1024 * MiB;

const explicitHeap = (env) => env.cjHeapSize?.trim() || env.CJCJ_HEAP_SIZE?.trim();

export function compilerHeap(
  native,
  env = process.env,
  totalMemory = os.totalmem(),
  bootstrap = false,
) {
  const explicit = explicitHeap(env);
  // The bootstrap runtime falls back to 256 MB if the requested heap exceeds RAM.
  const large = !bootstrap && totalMemory > 20 * GiB;
  // Leave room for native compiler allocations on small self-hosted-compiler workers.
  let ratio = 0.75;
  if (bootstrap) ratio = 0.94;
  else if (large) ratio = 0.8;
  const mb = Math.max(4, Math.min(large ? 49152 : 15360, Math.floor((totalMemory * ratio) / MiB)));
  return {
    cjHeapSize: explicit || `${mb}MB`,
    ...(native.os === 'linux' ? { cjHeapSwap: (env.cjHeapSwap || '').trim() || 'on' } : {}),
  };
}

// requestedJobs is the CPU limit; explicitJobs is a caller's --jobs override.
export function parallelCompilerBudget(
  native,
  requestedJobs,
  env = process.env,
  totalMemory = os.totalmem(),
  explicitJobs,
) {
  const { cjHeapSize } = compilerHeap(native, env, totalMemory);
  if (explicitJobs !== undefined || explicitHeap(env))
    return { jobs: String(explicitJobs ?? requestedJobs), cjHeapSize };
  const budget = Math.floor((totalMemory * 0.75) / MiB);
  const count = Math.max(
    1,
    Math.min(requestedJobs, Math.floor(budget / (totalMemory < 12 * GiB ? 2560 : 4096))),
  );
  return {
    jobs: String(count),
    cjHeapSize: Math.min(parseInt(cjHeapSize), Math.floor(budget / count)) + 'MB',
  };
}

export function compilerStageBudget(
  stage,
  native,
  explicitJobs,
  env = process.env,
  totalMemory = os.totalmem(),
  cpus = jobs,
) {
  const { cjHeapSize } = compilerHeap(
    native,
    env,
    totalMemory,
    stage === 'stage0' || stage === 'stage2',
  );
  if ((stage !== 'stage2' && stage !== 'stage3') || explicitJobs !== undefined)
    return { jobs: String(explicitJobs ?? cpus), cjHeapSize };
  if (totalMemory <= 20 * GiB) return { jobs: '1', cjHeapSize };
  const budget = Math.floor((totalMemory * 0.75) / MiB);
  // An arbitrary caller heap (including runtime-specific units) is safe to honor serially.
  if (explicitHeap(env)) return { jobs: '1', cjHeapSize };
  const count = Math.max(1, Math.min(cpus, Math.floor(budget / 12288)));
  return {
    jobs: String(count),
    cjHeapSize: Math.min(parseInt(cjHeapSize), Math.floor(budget / count)) + 'MB',
  };
}
