// Partition of the cjnative LLVM static-library targets into disjoint shard groups.
//
// Prepare's cold-LLVM fan-out runs `build-llvm.mjs --llvm-shard i/K` on K runners. Each
// shard configures exactly like the assemble job, then builds only its slice of the
// static libraries through sccache. The assemble job is the unchanged full build: every
// compile a shard finished is a cache hit, and anything a shard missed (failure,
// eviction, a library added upstream) is simply compiled there. Shards therefore only
// ever cost time, never correctness, and the partition just has to be total.
//
// The libraries are enumerated at run time from `ninja -t targets all`, so the groups
// are name patterns with a catch-all rather than a hard-coded list.

/** Named groups; with K = LLVM_SHARD_COUNT each group is one shard. */
export const LLVM_SHARD_GROUPS = Object.freeze(['core', 'codegen_transforms', 'targets_lld', 'clang']);
export const LLVM_SHARD_COUNT = LLVM_SHARD_GROUPS.length;

const BACKENDS = /^LLVM(?:X86|AArch64|ARM|WebAssembly)/;
const LLD = /^lld/;
const CLANG = /^clang/;
const CODEGEN_TRANSFORMS = new Set([
  'LLVMAggressiveInstCombine', 'LLVMAnalysis', 'LLVMAsmPrinter', 'LLVMCFGuard', 'LLVMCodeGen',
  'LLVMCodeGenTypes', 'LLVMCoroutines', 'LLVMGlobalISel', 'LLVMHipStdPar', 'LLVMInstCombine',
  'LLVMInstrumentation', 'LLVMIRPrinter', 'LLVMMIRParser', 'LLVMObjCARCOpts', 'LLVMPasses',
  'LLVMScalarOpts', 'LLVMSelectionDAG', 'LLVMTarget', 'LLVMTransformUtils', 'LLVMVectorize', 'LLVMipo',
]);
const LIBRARY = /^lib\/(?:lib)?([A-Za-z0-9_.+-]+)\.(?:a|lib)$/;

/** Library name of a static-library ninja target (`lib/libLLVMCore.a` -> `LLVMCore`). */
export function llvmLibraryName(target) {
  const match = LIBRARY.exec(String(target).replaceAll('\\', '/'));
  if (!match) throw Error('not a static library target: ' + target);
  return match[1];
}

/** The named group a static-library target belongs to; unknown libraries fall into core. */
export function llvmShardGroup(target) {
  const name = llvmLibraryName(target);
  if (CLANG.test(name)) return 'clang';
  if (BACKENDS.test(name) || LLD.test(name)) return 'targets_lld';
  if (CODEGEN_TRANSFORMS.has(name)) return 'codegen_transforms';
  return 'core';
}

/** Static-library outputs listed by `ninja -t targets all`, sorted and de-duplicated. */
export function parseNinjaLibraryTargets(text) {
  const targets = new Set();
  for (const line of String(text).split(/\r?\n/)) {
    const index = line.lastIndexOf(': ');
    if (index <= 0) continue;
    const target = line.slice(0, index);
    // Windows ninja may print `lib\\libLLVMCore.a`; keep the exact spelling ninja accepts.
    if (LIBRARY.test(target.replaceAll('\\', '/'))) targets.add(target);
  }
  return [...targets].sort();
}

function fnv1a(text) {
  let hash = 0x811c9dc5;
  for (let i = 0; i < text.length; i++) hash = Math.imul(hash ^ text.charCodeAt(i), 0x01000193) >>> 0;
  return hash;
}

/**
 * Split `targets` into `count` disjoint, sorted shards whose union is `targets`.
 * K <= groups: group i goes to shard i % K. K > groups: a stable hash spreads the
 * libraries so every shard gets work.
 */
export function partitionLlvmTargets(targets, count) {
  if (!Number.isInteger(count) || count < 1) throw Error('invalid LLVM shard count: ' + count);
  const shards = Array.from({ length: count }, () => []);
  for (const target of [...new Set(targets)].sort()) {
    const index = count <= LLVM_SHARD_GROUPS.length
      ? LLVM_SHARD_GROUPS.indexOf(llvmShardGroup(target)) % count
      : fnv1a(llvmLibraryName(target)) % count;
    shards[index].push(target);
  }
  return shards;
}

/** Parse `--llvm-shard i/K` (1-based). */
export function parseLlvmShardSpec(spec) {
  const match = typeof spec === 'string' ? /^([1-9]\d*)\/([1-9]\d*)$/.exec(spec) : null;
  const index = match ? Number(match[1]) : 0;
  const count = match ? Number(match[2]) : 0;
  if (!match || index > count) throw Error(`--llvm-shard expects i/K with 1 <= i <= K, got ${JSON.stringify(spec)}`);
  return { index, count };
}

/**
 * The ninja output of an ExternalProject's configure step in the outer build. Building
 * it runs the download/patch/configure steps (and their dependencies) and nothing else.
 */
export function externalProjectConfigureStamp(text, name) {
  const suffix = `/${name}-stamp/${name}-configure`;
  for (const line of String(text).split(/\r?\n/)) {
    const index = line.lastIndexOf(': ');
    const target = index > 0 ? line.slice(0, index) : '';
    if (target.replaceAll('\\', '/').endsWith(suffix)) return target;
  }
  throw Error(`no ${name}-configure ExternalProject stamp target in the outer build`);
}
