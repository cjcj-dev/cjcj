import fs from 'node:fs';
import path from 'node:path';
import { compilerInvocation, run } from '../common.mjs';

export const supportArchive = 'runtime_shim/libcjselfhost_support.a';

export function buildSupport(source, env, { cc, archArgs = [], targetWin }) {
  const options = { cwd: source, env };
  const object = 'runtime_shim/cjselfhost_support.o';
  const args = [
    ...archArgs, '-std=c11', '-O2', ...(targetWin ? [] : ['-fPIC']),
    '-c', 'runtime_shim/cjselfhost_support.c', '-o', object,
  ];
  run(...compilerInvocation(cc, args, env.CMAKE_C_COMPILER_LAUNCHER), options);
  const ar = env.AR || (targetWin && env.MINGW_PATH
    ? path.join(env.MINGW_PATH, 'bin', process.platform === 'win32' ? 'llvm-ar.exe' : 'llvm-ar')
    : 'ar');
  run(ar, ['rcs', supportArchive, object], options);
  if (!targetWin && process.platform === 'linux') {
    // A GNU ld input script lets CJPM propagate these C++ objects exclusively
    // to test executables importing compiler_unittest.
    fs.writeFileSync(path.join(source, 'runtime_shim/libcjselfhost_test.a'),
      'INPUT(runtime_shim/cjselfhost_llvmshim.o runtime_shim/cjc_llvm_backend.o -lstdc++)\n');
  }
}
