/**
 * Memory and parallelism budgets for compiler invocations. The self-hosted
 * compiler's heap (cjHeapSize) and the number of concurrent jobs are chosen
 * together so a build does not exhaust RAM on small CI workers.
 */

import os from 'node:os';

export const jobs = String(os.availableParallelism());
const MiB = 1024 ** 2;
const GiB = 1024 * MiB;

const explicitHeap = (env) => env.cjHeapSize?.trim() || env.CJCJ_HEAP_SIZE?.trim();

// An explicit heap (vars.cjHeapSize / CJCJ_HEAP_SIZE) is the per-compiler *ceiling*
// of a lazily grown GC heap, not a reservation. It must never divide the job count:
// fcd148fbe1 did floor(75% RAM / heap), which serialized every stdlib build (-j 1
// for a 12-16 GB heap on the 16 GiB runners), and it let stage2/stage3 run 2-3
// compilers that each kept the full explicit ceiling (oversubscribing RAM into
// swap). Keep the memory-derived job count and clamp the ceiling to the share.
export function heapMiB(heap) {
  const match = /^(\d+)\s*([KMG])B?$/i.exec(String(heap ?? '').trim());
  if (!match || Number(match[1]) <= 0) return null;
  return Number(match[1]) * { K: 1 / 1024, M: 1, G: 1024 }[match[2].toUpperCase()];
}

function clampHeap(heap, share) {
  const ceiling = heapMiB(heap);
  if (ceiling === null || ceiling <= share) return heap;
  return Math.max(4, Math.floor(share)) + 'MB';
}

export function compilerHeap(env = process.env, totalMemory = os.totalmem(), bootstrap = false) {
  const explicit = explicitHeap(env);
  // The bootstrap runtime falls back to 256 MB if the requested heap exceeds RAM.
  const large = !bootstrap && totalMemory > 20 * GiB;
  // Leave room for native compiler allocations on small self-hosted-compiler workers.
  let ratio = 0.75;
  if (bootstrap) ratio = 0.94;
  else if (large) ratio = 0.8;
  const mb = Math.max(4, Math.min(large ? 49152 : 15360, Math.floor((totalMemory * ratio) / MiB)));
  return { cjHeapSize: explicit || `${mb}MB` };
}

// requestedJobs is the CPU limit; explicitJobs is a caller's --jobs override.
// Every compiler gets an equal share of 75% of RAM as its heap ceiling. Linux
// runners add a 12 GiB swap file for native allocations, so they accept a 3 GiB
// share: a "16 GB" runner reports ~15.6 GiB, which 4 GiB shares cut to -j 2.
export function parallelCompilerBudget(
  requestedJobs,
  env = process.env,
  totalMemory = os.totalmem(),
  explicitJobs,
  platform = process.platform,
) {
  const { cjHeapSize } = compilerHeap(env, totalMemory);
  const budget = Math.floor((totalMemory * 0.75) / MiB);
  if (explicitJobs !== undefined) return { jobs: String(explicitJobs), cjHeapSize };
  let share = 4096;
  if (totalMemory < 12 * GiB) share = 2560;
  else if (platform === 'linux') share = 3072;
  const count = Math.max(1, Math.min(requestedJobs, Math.floor(budget / share)));
  if (explicitHeap(env)) return { jobs: String(count), cjHeapSize };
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
  const bootstrap = stage === 'stage1' || stage === 'stage2';
  const { cjHeapSize } = compilerHeap(env, totalMemory, bootstrap);
  if (stage !== 'stage2' && stage !== 'stage3')
    return { jobs: String(explicitJobs ?? cpus), cjHeapSize };
  const budget = Math.floor((totalMemory * 0.75) / MiB);
  let limit = 1;
  // On 15-16 GiB Linux runners (which carry a 12 GiB swap file via setup-runner),
  // stage3 runs our slim ZGC stage2 compiler so 4 concurrent compilers keep all
  // vCPUs busy in the wide part of the package graph (see stage3HeapCeiling).
  // stage2 runs the heavier official CMC stage1 compiler, so keep 12..20 GiB
  // hosts at 2 concurrent compilers to avoid swap thrashing.
  // On >= 20 GiB hosts, allocate 6 GiB per compiler with a floor of 4.
  if (totalMemory >= 20 * GiB) limit = Math.max(4, Math.floor(budget / 6144));
  else if (stage === 'stage3' && native.os === 'linux' && totalMemory >= 15 * GiB) limit = 4;
  else if (totalMemory >= 12 * GiB) limit = 2;
  // The 14 GiB macOS runners lack the Linux swap file. Reserve 4 GiB for
  // native allocations and the OS before dividing the heap between compilers.
  const smallMac = native.os === 'darwin' && totalMemory >= 12 * GiB && totalMemory < 16 * GiB;
  if (smallMac) limit = Math.min(limit, 2);
  const available = smallMac ? Math.min(budget, Math.floor(totalMemory / MiB) - 4096) : budget;
  const autoJobs = Math.max(1, Math.min(cpus, limit));
  const count = Number(explicitJobs ?? autoJobs);
  if (!Number.isSafeInteger(count) || count < 1) throw Error('invalid compiler --jobs');
  if (count === 1) return { jobs: '1', cjHeapSize };
  const ceiling = stage3HeapCeiling(stage, native, totalMemory, available, count);
  if (explicitHeap(env)) return { jobs: String(count), cjHeapSize: clampHeap(cjHeapSize, ceiling) };
  return {
    jobs: String(count),
    cjHeapSize: Math.max(4, Math.min(parseInt(cjHeapSize), Math.floor(ceiling))) + 'MB',
  };
}

// The cjcj workspace is a dependency chain: sema -> chir -> {codegen, meta_transformation}
// -> frontend -> frontend_tool -> driver -> cjc. sema and chir (the ~15 min package; the
// 11/28 stage3 CHIR heap verdict was 11,990 MB) only ever compile alone, and after chir
// at most two large packages overlap (codegen beside frontend/frontend_tool/driver);
// wider parallelism only happens among the small leaf packages. Splitting the heap
// ceiling across all 4 cjpm jobs would cap chir at ~3 GB on the 15-16 GiB Linux
// runners. Divide it by at most two compilers there instead, so the two overlapping
// large packages still fit the 75% RAM budget; the runners also carry a 12 GiB swap
// file for the small packages, whose lazily grown heaps stay far below the ceiling.
// Smaller hosts, macOS, Windows and >= 20 GiB hosts keep the even split.
export function stage3HeapCeiling(stage, native, totalMemory, available, count) {
  const linuxRunner = native.os === 'linux' && totalMemory >= 15 * GiB && totalMemory < 20 * GiB;
  return available / (stage === 'stage3' && linuxRunner ? Math.min(count, 2) : count);
}
