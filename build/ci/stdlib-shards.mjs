import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { ensureDir, main, run, runCapture } from '../common.mjs';

export const STDLIB_SHARDS = Object.freeze([1, 2, 3]);

// Measured .cj source counts for the heaviest stdlib packages so LPT sharding
// spreads std.unittest* and other large dependency roots across separate shards
// instead of stacking them on one shard via alphabetical modulo slicing.
const PACKAGE_WEIGHTS = Object.freeze({
  // std.core has the most sources (67), but every other package depends on std.core.cjo,
  // so every shard compiles it as a Ninja prerequisite whoever owns the target. Charging
  // its owner for that shared cost would only leave the shard short of real work.
  'std.core': 1,
  'std.unittest': 54,
  'std.net': 36,
  'std.unittest.mock': 31,
  'std.unittest.testmacro': 30,
  'std.ast': 22,
  'std.database.sql': 18,
  'std.collection': 18,
  'std.reflect': 17,
  'std.unittest.common': 15,
  'std.unittest.prop_test': 14,
  'std.sync': 14,
  'std.io': 11,
  'std.deriving.api': 11,
  'std.fs': 10,
  'std.deriving.impl': 10,
  'std.time': 9,
  'std.unittest.diff': 8,
  'std.unittest.mock.mockmacro': 7,
  'std.unittest.mock.internal': 7,
  'std.process': 7,
  'std.math': 7,
  'std.deriving.builtins': 7,
  'std.runtime': 6,
  'std.regex': 6,
});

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
      weight: (PACKAGE_WEIGHTS[stem] ?? 3) * targets.length,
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
