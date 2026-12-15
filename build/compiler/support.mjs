import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { compilerInvocation, run } from '../common.mjs';

export const supportArchive = 'runtime_shim/libcjselfhost_support.a';

// Cross builds must use tools that understand the compiler's object format.
export function shimTool(tool, env, compiler, targetWin) {
  if (!targetWin && tool === 'ar') return env.AR || 'ar';
  const dirs = [];
  if (targetWin && env.MINGW_PATH) dirs.push(path.join(env.MINGW_PATH, 'bin'));
  if (path.dirname(compiler) !== '.') dirs.push(path.dirname(compiler));
  dirs.push(...(env.PATH || '').split(path.delimiter).filter(Boolean));
  const name = 'llvm-' + tool;
  const names = process.platform === 'win32' ? [name + '.exe'] : [name, name + '.exe'];
  for (const dir of dirs) {
    for (const file of names) {
      const candidate = path.join(dir, file);
      if (fs.statSync(candidate, { throwIfNoEntry: false })?.isFile()) return candidate;
    }
  }
  return targetWin ? names[0] : env.NM || 'nm';
}

export function isValidCachedLlvmShim(nm, objectPath, env, { checkSupportConflict = true } = {}) {
  const names = spawnSync(nm, [objectPath], { env, encoding: 'utf8' });
  if (names.error) throw names.error;
  if (names.status !== 0) throw Error(`${nm} failed for ${objectPath}: ${names.stderr}`);
  const hasDuplicateSupport =
    checkSupportConflict && /CJSelfhost(StrtoldToFloat32|CheckMacroRuntimeBinding)/.test(names.stdout);
  const hasRequiredCjcSymbols =
    /\b_?CJCSetStoreCJStrength\b/.test(names.stdout) &&
    /\b_?CJCLLVMHasStoreCJStrength\b/.test(names.stdout);
  return !hasDuplicateSupport && hasRequiredCjcSymbols;
}

export function buildSupport(
  source,
  env,
  { cc, archArgs = [], targetWin, configIncludesSupport = false },
) {
  const options = { cwd: source, env };
  const object = 'runtime_shim/cjselfhost_support.o';
  const args = [
    ...archArgs, '-std=c11', '-O2', ...(targetWin ? [] : ['-fPIC']),
    '-c', 'runtime_shim/cjselfhost_support.c', '-o', object,
  ];
  run(...compilerInvocation(cc, args, env.CMAKE_C_COMPILER_LAUNCHER), options);
  const ar = shimTool('ar', env, cc, targetWin);
  const linux = !targetWin && process.platform === 'linux';
  // Standalone cjpm tests omit the workspace runtime_config.o. An archive
  // member supplies it only when the workspace hasn't linked it already.
  const members = linux ? ['runtime_shim/cjc_runtime_config.o'] : [];
  if (!linux || !configIncludesSupport) members.push(object);
  // ar replaces named members but retains others from previous builds.
  fs.rmSync(path.join(source, supportArchive), { force: true });
  run(ar, ['rcs', supportArchive, ...members], options);
  if (process.platform === 'linux') {
    // CJPM checks the host ffi.c files even when cross-compiling for Windows.
    // Only Linux tests importing compiler_unittest link this GNU ld script.
    fs.writeFileSync(path.join(source, 'runtime_shim/libcjselfhost_test.a'),
      'INPUT(cjselfhost_llvmshim.o cjc_llvm_backend.o -lstdc++)\n');
  }
}
