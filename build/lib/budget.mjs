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
  if (stage !== 'stage2' && stage !== 'stage3')
    return { jobs: String(explicitJobs ?? cpus), cjHeapSize };
  // A caller-specified heap can use arbitrary runtime units. Only an explicit
  // --jobs may multiply it. Automatic heaps share 75% of physical memory.
  if (explicitHeap(env)) return { jobs: String(explicitJobs ?? 1), cjHeapSize };
  const budget = Math.floor((totalMemory * 0.75) / MiB);
  let limit = 1;
  // Keep at least 6 GiB per self-hosting compiler on 16 GiB runners so large
  // packages like cjcj::chir do not OOM under parallel stage2/stage3 builds.
  if (totalMemory >= 20 * GiB) limit = Math.max(3, Math.floor(budget / 12288));
  else if (totalMemory >= 12 * GiB) limit = 2;
  // The 14 GiB macOS runners lack the Linux swap file. Reserve 4 GiB for
  // native allocations and the OS before dividing the heap between compilers.
  const smallMac = native.os === 'darwin' && totalMemory >= 12 * GiB && totalMemory < 16 * GiB;
  if (smallMac) limit = Math.min(limit, 2);
  const count = Number(explicitJobs ?? Math.max(1, Math.min(cpus, limit)));
  if (!Number.isSafeInteger(count) || count < 1) throw Error('invalid compiler --jobs');
  if (count === 1) return { jobs: '1', cjHeapSize };
  const available = smallMac ? Math.min(budget, Math.floor(totalMemory / MiB) - 4096) : budget;
  return {
    jobs: String(count),
    cjHeapSize: Math.max(4, Math.min(parseInt(cjHeapSize), Math.floor(available / count))) + 'MB',
  };
}
