import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { ensureDir, main, run, runCapture } from '../common.mjs';

export const STDLIB_SHARDS = Object.freeze([1, 2, 3]);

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

export function stdlibBitcodeTargets(build, tuple) {
  const prefix = `modules/${tuple}_bc/`;
  const targets = stdlibNinjaTargets(build).filter(target => target.startsWith(prefix) && target.endsWith('.bc'));
  if (targets.length < STDLIB_SHARDS.length || !targets.includes(prefix + 'std/libstd.core.bc'))
    throw Error('missing final stdlib bitcode targets in ' + build);
  return targets;
}

export function configureStdlibBitcode(stdlib, build, env) {
  // Reuse build.py's CMake configuration and native outputs. The option adds
  // the LTO edges and install rules, without changing the native package commands.
  run('cmake', ['-S', stdlib, '-B', build, '-DCANGJIE_STDLIB_BUILD_LTO_BC=ON'], { env });
}

export function buildStdlibBitcodeShard({ build, tuple, shard, out, jobs, env }) {
  if (!STDLIB_SHARDS.includes(shard)) throw Error('invalid --bitcode-shard ' + shard);
  const targets = stdlibBitcodeTargets(build, tuple).filter((_, i) => i % STDLIB_SHARDS.length === shard - 1);
  run('ninja', ['-C', build, '-j', jobs, ...targets], { env });
  for (const target of targets) {
    const dest = path.join(out, target);
    ensureDir(path.dirname(dest));
    fs.copyFileSync(path.join(build, target), dest);
  }
}

export function mergeStdlibBitcodeShards(build, tuple, shards) {
  const targets = stdlibBitcodeTargets(build, tuple);
  const inputs = targets.map((target, i) => {
    const shard = STDLIB_SHARDS[i % STDLIB_SHARDS.length];
    const file = path.join(shards, String(shard), target);
    const stat = fs.statSync(file, { throwIfNoEntry: false });
    if (!stat?.isFile() || !stat.size) throw Error('missing shard output ' + file);
    return file;
  });
  for (const [i, target] of targets.entries()) {
    const dest = path.join(build, target);
    ensureDir(path.dirname(dest));
    fs.copyFileSync(inputs[i], dest, fs.constants.COPYFILE_EXCL);
  }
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
  const targets = packages.filter((_, i) => i % count === index - 1);
  run('ninja', ['-j', jobs, ...targets]);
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
