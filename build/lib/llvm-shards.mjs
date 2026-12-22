// Partition of the cjnative LLVM static-library targets into disjoint, balanced shards.
//
// Prepare's cold-LLVM fan-out runs `build-llvm.mjs --llvm-shard i/K` on K runners. Each
// shard configures exactly like the assemble job, then compiles only its slice of the
// static libraries through sccache. The assemble job is the unchanged full build: every
// compile a shard finished is a cache hit, and anything a shard missed (failure,
// eviction, a library added upstream) is simply compiled there. Shards therefore only
// ever cost time, never correctness, and the partition just has to be total.
//
// A shard builds the object files of its libraries, not the archives. CMake's Ninja
// generator makes `lib/libA.a` depend on every static library A links (LLVM does not set
// CMAKE_OPTIMIZE_DEPENDENCIES), so asking for `lib/libclangCodeGen.a` also compiles most
// of LLVM. An object target only waits for the generated headers it needs. The old
// split built archives of four fixed name groups, so the clang shard recompiled most of
// the core and codegen/transforms shards as well: 45m18s against 19m10s for the
// codegen/transforms shard in Prepare #50127611622 (linux-aarch64).
//
// Objects outside any static library (command-line tools, libclang, compiler-rt, the tablegens)
// form units of their own, spelled `objects:<cmake target>`, and cangjie-compiler's own C++ objects
// are dealt out one by one. Units whose objects wait for the linked libLLVM (every lld library) and
// compiler objects that wait for the finished cjnative project are left to native-base: with one lld
// library each, four shards of 835 objects used to compile about 2500 objects apiece.
// `ninja -t commands` tells, see linksSharedLibrary and needsExternalProjectBuild.
//
// Libraries and their object files are enumerated at run time from one
// `ninja -t targets all` listing, which every shard of the same configure sees
// identically, so all K runners compute the same partition independently.
//
// LLDB is deliberately not sharded. The compiler's third_party/cmake/BuildCJDB.cmake adds
// it as `ExternalProject_Add(lldb ... DEPENDS cjnative)` with its own binary directory
// (third_party/lldb-build) and LLVM_DIR/Clang_DIR/LLVM_TABLEGEN pointing into the cjnative
// build tree. Its configure step, and so its ninja graph and object list, exists only
// after the whole cjnative project (every LLVM/clang/lld library, tool and install step)
// has been built. A shard would have to finish the complete cold LLVM build before it
// could list a single LLDB object, which is the work the fan-out exists to split. LLDB
// objects keep landing in the `native` sccache component through native-base instead.

const COMPILER_RT = /^(?:clang_rt\.|RT[A-Z])/;
const CLANG = /^(?:clang|libclang$|SSAF)/;
const OBJECT_GROUP = 'objects:';
const LIBRARY = /^lib\/(?:lib)?([A-Za-z0-9_.+-]+)\.(?:a|lib)$/;
// `tools/clang/lib/Sema/CMakeFiles/obj.clangSema.dir/SemaExpr.cpp.o` -> clangSema
const OBJECT = /\/CMakeFiles\/(?:obj\.)?([A-Za-z0-9_.+-]+)\.dir\/.+\.(?:o|obj)$/;

/** Library or object-group name of a shard unit (`lib/libLLVMCore.a` -> `LLVMCore`, `objects:llc` -> `llc`). */
export function llvmLibraryName(target) {
  if (String(target).startsWith(OBJECT_GROUP)) return target.slice(OBJECT_GROUP.length);
  const match = LIBRARY.exec(String(target).replaceAll('\\', '/'));
  if (!match) throw Error('not a static library target: ' + target);
  return match[1];
}

function listedTargets(text) {
  const targets = [];
  for (const line of String(text).split(/\r?\n/)) {
    const index = line.lastIndexOf(': ');
    if (index > 0) targets.push(line.slice(0, index));
  }
  return targets;
}

/** Static-library outputs listed by `ninja -t targets all`, sorted and de-duplicated. */
export function parseNinjaLibraryTargets(text) {
  // Windows ninja may print `lib\\libLLVMCore.a`; keep the exact spelling ninja accepts.
  const targets = listedTargets(text).filter((target) => LIBRARY.test(target.replaceAll('\\', '/')));
  return [...new Set(targets)].sort();
}

/** Object-file outputs per library name from the same listing, sorted, in ninja's spelling. */
export function parseNinjaObjectTargets(text) {
  const objects = new Map();
  for (const target of new Set(listedTargets(text))) {
    const match = OBJECT.exec('/' + target.replaceAll('\\', '/'));
    if (!match) continue;
    if (!objects.has(match[1])) objects.set(match[1], []);
    objects.get(match[1]).push(target);
  }
  for (const list of objects.values()) list.sort();
  return objects;
}

/** Shard units for the listed objects that no static library of the same name covers. */
export function objectGroupUnits(libraries, objectTargets) {
  const covered = new Set(libraries.map(llvmLibraryName));
  return [...objectTargets.keys()].filter((name) => !covered.has(name)).sort().map((name) => OBJECT_GROUP + name);
}

/** Whether `ninja -t commands <object>` links a shared library before it compiles the object. */
export function linksSharedLibrary(commands) {
  return /\s-(?:shared|dynamiclib)\s/.test(commands);
}

/**
 * The units for which `isCostly([unit])` is false, in order. A list is costly when any member is,
 * so clean halves are settled by one ninja query instead of one query per unit.
 */
export function rejectCostlyUnits(units, isCostly) {
  if (units.length === 1) return isCostly(units) ? [] : units;
  const middle = Math.ceil(units.length / 2);
  return [units.slice(0, middle), units.slice(middle)].flatMap((half) =>
    half.length && isCostly(half) ? rejectCostlyUnits(half, isCostly) : half);
}

/** Whether `ninja -t commands <object>` runs an ExternalProject's whole build step first. */
export function needsExternalProjectBuild(commands, name) {
  return String(commands).replaceAll('\\', '/').includes(`/${name}-stamp/${name}-build`);
}

/** Every count-th object, so each shard gets an even part of every group however costly it is. */
export function shardObjects(objects, { index, count }) {
  return [...new Set(objects)].sort().filter((_, i) => i % count === index - 1);
}

/** Compile weight of a library: its object count, or 1 when the listing names none. */
export function llvmLibraryWeight(target, objectTargets = new Map()) {
  return Math.max(1, objectTargets.get(llvmLibraryName(target))?.length ?? 0);
}

function byWeightThenName(objectTargets) {
  return (a, b) =>
    llvmLibraryWeight(b, objectTargets) - llvmLibraryWeight(a, objectTargets) || (a < b ? -1 : a > b ? 1 : 0);
}

// Longest-processing-time-first: heaviest library onto the lightest bin (lowest index on ties).
function longestFirst(targets, count, objectTargets) {
  const bins = Array.from({ length: count }, () => ({ targets: [], load: 0 }));
  for (const target of [...targets].sort(byWeightThenName(objectTargets))) {
    let lightest = 0;
    for (let i = 1; i < count; i++) if (bins[i].load < bins[lightest].load) lightest = i;
    bins[lightest].targets.push(target);
    bins[lightest].load += llvmLibraryWeight(target, objectTargets);
  }
  return bins;
}

function family(target) {
  const name = llvmLibraryName(target);
  return COMPILER_RT.test(name) ? 'compiler-rt' : CLANG.test(name) ? 'clang' : 'llvm';
}

/**
 * Split `targets` into `count` disjoint, sorted shards whose union is `targets`. clang, LLVM/lld
 * and compiler-rt objects differ in compile cost, so each family is balanced on its own by object
 * count and its heaviest bin goes to the shard that is lightest so far. Every shard then carries
 * about 1/K of each family whatever the cost ratio between them.
 */
export function partitionLlvmTargets(targets, count, objectTargets = new Map()) {
  if (!Number.isInteger(count) || count < 1) throw Error('invalid LLVM shard count: ' + count);
  const unique = [...new Set(targets)];
  const shards = Array.from({ length: count }, () => ({ targets: [], load: 0 }));
  for (const name of ['clang', 'llvm', 'compiler-rt']) {
    const bins = longestFirst(unique.filter((t) => family(t) === name), count, objectTargets);
    const heaviestBin = bins.map((bin, index) => ({ bin, index })).sort((a, b) => b.bin.load - a.bin.load || a.index - b.index);
    const lightestShard = shards.map((shard, index) => ({ shard, index })).sort((a, b) => a.shard.load - b.shard.load || a.index - b.index);
    heaviestBin.forEach(({ bin }, i) => {
      lightestShard[i].shard.targets.push(...bin.targets);
      lightestShard[i].shard.load += bin.load;
    });
  }
  return shards.map((shard) => shard.targets.sort());
}

/** Object count of each shard, for the shard log line. */
export function llvmShardWeights(shards, objectTargets = new Map()) {
  return shards.map((shard) => shard.reduce((sum, target) => sum + llvmLibraryWeight(target, objectTargets), 0));
}

/** What a shard asks ninja for: its libraries' object files, or the archive when none are listed. */
export function llvmShardBuildTargets(libraries, objectTargets = new Map()) {
  return libraries.flatMap((target) => objectTargets.get(llvmLibraryName(target)) ?? [target]);
}

/** Group ninja targets into command lines of at most `maxChars` characters (Windows caps at 32767). */
export function batchNinjaTargets(targets, maxChars = 24000) {
  const batches = [];
  let batch = [];
  let length = 0;
  for (const target of targets) {
    if (batch.length && length + target.length + 1 > maxChars) {
      batches.push(batch);
      batch = [];
      length = 0;
    }
    batch.push(target);
    length += target.length + 1;
  }
  if (batch.length) batches.push(batch);
  return batches;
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

/**
 * Tools the Darwin cross builds compile for the build machine. The cjnative configure finds them
 * through LLVM_NATIVE_TOOL_DIR; any tool LLVM needs but does not find there makes it configure and
 * build a second, nested NATIVE/ tree, so llvm-config belongs here as much as the tablegens.
 * A shard never configures LLDB, so it does not need lldb-tblgen.
 */
export function llvmHostTools(isShard) {
  return ['llvm-tblgen', 'clang-tblgen', 'llvm-config', ...(isShard ? [] : ['lldb-tblgen'])];
}
