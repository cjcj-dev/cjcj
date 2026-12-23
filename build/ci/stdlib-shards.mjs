import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { ensureDir, main, run, runCapture } from '../common.mjs';

export const STDLIB_SHARDS = Object.freeze([1, 2, 3]);
// The fan-out PACKAGE_WEIGHTS is tuned for: std.unittest alone, the rest level over seven shards.
export const DEFAULT_STDLIB_SHARDS = Object.freeze([1, 2, 3, 4, 5, 6, 7, 8]);

// Seconds to compile each package's .a and .bc together, from the step timestamps of the three
// linux-x64 stdlib shards of Prepare #51192585381: the slowest .a of the shards that built it plus
// its .bc. Source counts used to stand in for this, but std.unittest takes 7 times as long as
// std.net with only 1.5 times the files.
export const PACKAGE_WEIGHTS = Object.freeze({
  'std.unittest': 323,
  'std.unittest.mock': 87,
  'std.collection': 82,
  'std.ast': 78,
  'std.reflect': 67,
  'std.unittest.prop_test': 64,
  'std.math.numeric': 49,
  'std.unittest.common': 48,
  'std.deriving.api': 48,
  'std.net': 45,
  'std.unittest.testmacro': 44,
  'std.deriving.impl': 43,
  'std.deriving.resolve': 42,
  'std.unicode': 34,
  'std.argopt': 31,
  'std.time': 27,
  'std.unittest.diff': 25,
  'std.process': 25,
  'std.deriving': 20,
  'std.deriving.builtins': 20,
  'std.database.sql': 19,
  'std.fs': 19,
  'std.collection.concurrent': 19,
  'std.unittest.mock.mockmacro': 18,
  'std.env': 16,
  'std.regex': 15,
  'std.sync': 15,
  'std.sort': 15,
  'std.unittest.mock.internal': 13,
  'std.runtime': 13,
  'std.overflow': 12,
  'std.convert': 11,
  'std.binary': 10,
  'std.random': 10,
  'std.concurrent': 9,
  'std.console': 9,
  'std.posix': 8,
  'std.objectpool': 8,
  'std.crypto.digest': 7,
  'std.math': 7,
  'std.crypto': 6,
  'std.database': 6,
  'std.interop': 6,
  'std.crypto.cipher': 6,
  'std.ref': 6,
  'std.io': 6,
  // Every other package depends on std.core.cjo, so each shard compiles its .a as a Ninja
  // prerequisite whoever owns the target. Only the .bc is extra work for the owner.
  'std.core': 3,
});
// A package without a measurement is assumed to be as small as most of the measured ones.
const DEFAULT_WEIGHT = 10;

// AddCangjieSource.cmake names the native archive modules/<tuple>/std/std.<pkg>.a and its
// bitcode modules/<tuple>_bc/std/libstd.<pkg>.bc. Accept the prefix on either one.
export function packageStem(target) {
  return path.posix.basename(target).replace(/^lib(?=.*\.(?:a|bc)$)/, '').replace(/\.(?:a|bc)$/, '');
}

/**
 * Partitions stdlib Ninja targets into `count` balanced shards (1-indexed).
 * Keeps each package's `.a` and `.bc` outputs on the same shard so two shards
 * never duplicate compiling the same native package just to feed its bitcode,
 * and distributes heavy package groups via deterministic LPT scheduling.
 */
export function partitionStdlibTargets(packages, count, index) {
  if (!(index >= 1 && index <= count && count <= packages.length)) {
    throw Error(`invalid --package-shard ${index}/${count}`);
  }
  const byStem = new Map();
  for (const target of packages) {
    const stem = packageStem(target);
    if (!byStem.has(stem)) byStem.set(stem, []);
    byStem.get(stem).push(target);
  }
  // Small synthetic fixtures can have fewer unique stems than shards; fall back
  // to target-level round-robin so every shard stays non-empty.
  if (byStem.size < count) {
    return packages.filter((_, i) => i % count === index - 1);
  }
  const groups = [...byStem.entries()]
    .map(([stem, targets]) => ({
      stem,
      targets,
      weight: PACKAGE_WEIGHTS[stem] ?? DEFAULT_WEIGHT,
    }))
    .sort((a, b) => b.weight - a.weight || (a.stem < b.stem ? -1 : a.stem > b.stem ? 1 : 0));
  const buckets = Array.from({ length: count }, () => ({ weight: 0, targets: [] }));
  for (const group of groups) {
    let best = 0;
    for (let i = 1; i < count; i++) {
      if (buckets[i].weight < buckets[best].weight) best = i;
    }
    buckets[best].weight += group.weight;
    buckets[best].targets.push(...group.targets);
  }
  return buckets[index - 1].targets;
}

function stdlibNinjaTargets(build) {
  // CMake emits relative and absolute aliases for these custom commands.
  // Use the declared output files so Ninja also builds their exact dependencies.
  const targets = new Set();
  for (const line of runCapture('ninja', ['-C', build, '-t', 'targets', 'all']).split(/\r?\n/)) {
    const match = /^(.*): CUSTOM_COMMAND$/.exec(line);
    if (!match) continue;
    targets.add(ninjaRelativePath(build, match[1]));
  }
  return [...targets].sort();
}

function ninjaRelativePath(build, file) {
  return path.relative(build, path.resolve(build, file)).split(path.sep).join('/');
}

function packageOutputs(target, tuple) {
  if (target.startsWith(`modules/${tuple}/std/`) && target.endsWith('.a'))
    return [target, target.slice(0, -2) + '.cjo'];
  if (target.startsWith(`modules/${tuple}_bc/std/`) && target.endsWith('.bc'))
    return [target];
  return [];
}

export function runStdlibPackageShard({ stdlib, python, args, env, tuple, shard, out, jobs }) {
  // Keep build.py's normal configure, toolchain checks, and subprocess environment.
  // Replace only its final build command in a temporary script alongside build.py.
  const script = path.join(stdlib, 'build.py');
  const source = fs.readFileSync(script, 'utf8');
  const build = 'output = subprocess.Popen(build_cmd, cwd=cmake_build_dir, stdout=PIPE, env=env)';
  if (source.split(build).length !== 2) throw Error('unsupported stdlib build.py build command');
  const launcher = [process.execPath, fileURLToPath(import.meta.url), 'build', tuple, shard, out, String(jobs)];
  const temporary = path.join(stdlib, '.build-shard.py');
  const shardBuild = build.replace('build_cmd', () => JSON.stringify(launcher));
  fs.writeFileSync(temporary, source.replace(build, () => shardBuild), { flag: 'wx' });
  try {
    run(python, ['-I', temporary, ...args], { cwd: stdlib, env });
  } finally {
    fs.rmSync(temporary, { force: true });
  }
}

function compilePackages(tuple, shard, out, jobs) {
  const match = /^([1-9]\d*)\/([1-9]\d*)$/.exec(shard);
  const index = Number(match?.[1]);
  const count = Number(match?.[2]);
  const build = process.cwd();
  const packages = stdlibNinjaTargets(build).filter(target => packageOutputs(target, tuple).length);
  if (!(index <= count && count <= packages.length)) throw Error('invalid --package-shard ' + shard);
  const targets = partitionStdlibTargets(packages, count, index);
  run('ninja', ['-j', jobs, ...targets]);
  copyPackageOutputs(build, targets, tuple, out);
}

/** Copies every package of a finished stdlib build in the layout of `--package-shard 1/1`. */
export function exportStdlibPackages({ build, tuple, out }) {
  const targets = stdlibNinjaTargets(build).filter((target) => packageOutputs(target, tuple).length);
  if (!targets.length) throw Error('no stdlib packages to export from ' + build);
  copyPackageOutputs(build, targets, tuple, path.resolve(out));
}

function copyPackageOutputs(build, targets, tuple, out) {
  for (const target of targets) {
    for (const file of packageOutputs(target, tuple)) {
      const source = path.join(build, file);
      if (!isNonemptyFile(source)) throw Error('missing stdlib package output ' + source);
      const dest = path.join(out, file);
      ensureDir(path.dirname(dest));
      fs.copyFileSync(source, dest);
    }
  }
}

function isNonemptyFile(file) {
  const stat = fs.statSync(file, { throwIfNoEntry: false });
  return stat?.isFile() && stat.size > 0;
}

export function useStdlibPackageShards({ env, shards, tuple, build }) {
  // Ninja still schedules every dependency and link. Only replace the compiler
  // invocation for an output supplied by this run's shards.
  const launcher = [
    process.execPath, fileURLToPath(import.meta.url), 'reuse', path.resolve(shards), tuple, build,
  ].map(file => file.split(path.sep).join('/'));
  const original = env.CMAKE_CANGJIE_COMPILER_LAUNCHER ?? env.CANGJIE_COMPILER_LAUNCHER;
  env.CMAKE_CANGJIE_COMPILER_LAUNCHER = [...launcher, ...(original ? [original] : [])].join(';');
}

function reusePackage(shards, tuple, build, command, ...args) {
  const output = args.indexOf('--output');
  if (output >= 0 && args[output + 1]) {
    const files = packageOutputs(ninjaRelativePath(build, path.resolve(args[output + 1])), tuple);
    if (files.length && files.every(file => isNonemptyFile(path.join(shards, file)))) {
      for (const file of files) fs.copyFileSync(path.join(shards, file), path.join(build, file));
      return;
    }
  }
  run(command, args);
}

if (main(import.meta.url)) {
  const [mode, ...args] = process.argv.slice(2);
  if (mode === 'build') compilePackages(...args);
  else if (mode === 'reuse') reusePackage(...args);
  else throw Error('unknown stdlib shard command ' + mode);
}
