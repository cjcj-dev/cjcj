import fs from 'node:fs';
import path from 'node:path';
import { ensureDir, run, runCapture } from '../common.mjs';

export const STDLIB_SHARDS = Object.freeze([1, 2, 3]);

export function stdlibBitcodeTargets(build, tuple) {
  // CMake emits relative and absolute aliases for these custom commands.
  // Use the declared output files so Ninja also builds their exact dependencies.
  const prefix = `modules/${tuple}_bc/`;
  const targets = new Set();
  for (const line of runCapture('ninja', ['-C', build, '-t', 'targets', 'all']).split('\n')) {
    const match = /^(.*\.bc): CUSTOM_COMMAND$/.exec(line);
    if (!match) continue;
    const relative = path.relative(build, path.resolve(build, match[1]));
    if (relative.startsWith(prefix)) targets.add(relative);
  }
  if (targets.size < STDLIB_SHARDS.length || !targets.has(prefix + 'std/libstd.core.bc'))
    throw Error('missing final stdlib bitcode targets in ' + build);
  return [...targets].sort();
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
