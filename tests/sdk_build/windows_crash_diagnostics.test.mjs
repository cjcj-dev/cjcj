// Contracts for the Win64 crash filter and the assertion mode of the LLVM glue objects.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';

const read = (rel) => fs.readFileSync(path.join(repo, rel), 'utf8');

function statement(source, start, anchor) {
  const at = source.indexOf(anchor);
  assert.notEqual(at, -1, 'missing ' + anchor);
  const from = source.lastIndexOf(start, at);
  assert.notEqual(from, -1, 'missing ' + start);
  return source.slice(from, source.indexOf(';', at));
}

const sites = [
  ['build/build-compiler.mjs', 'const backend = [', "'runtime_shim/cjc_llvm_backend.cpp'"],
  ['build/build-compiler.mjs', 'const shimArgs = [', "'runtime_shim/cjselfhost_llvmshim.cpp'"],
  ['runtime_shim/build_shim.mjs', 'compile([', "'/cjc_llvm_backend.cpp'"],
  ['runtime_shim/build_shim.mjs', 'compile([', "'/cjselfhost_llvmshim.cpp'"],
];
for (const [file, start, anchor] of sites) {
  test(`${file} compiles ${anchor} with -DNDEBUG`, () => {
    assert.match(statement(read(file), start, anchor), /'-DNDEBUG'/);
  });
}

const configSource = 'runtime_shim/cjc_runtime_config.c';

test('Windows crash filter keeps the legacy line first and reports the fault context', () => {
  const source = read(configSource);
  assert.ok(source.includes('"Internal Compiler Error: Windows unexpected exception code (0x"'));
  const filter = source.slice(source.indexOf('static LONG WINAPI CjcjWindowsUnhandledExceptionFilter('));
  const body = filter.slice(0, filter.indexOf('\n}\n'));
  const legacy = body.indexOf('CJCJ_FormatWindowsExceptionMessage(');
  const details = body.indexOf('WriteWindowsCrashDetails(');
  assert.ok(legacy !== -1 && legacy < details, 'the legacy line must precede the details');
  assert.match(body, /return EXCEPTION_EXECUTE_HANDLER;/);

  const begin = source.indexOf('/* Crash diagnostics begin');
  const end = source.indexOf('/* Crash diagnostics end');
  assert.ok(begin !== -1 && begin < end, 'missing the crash diagnostics section');
  const section = source.slice(begin, end);
  for (const name of [
    'ExceptionCode', 'ExceptionAddress', 'NumberParameters', 'ExceptionInformation',
    'GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS', 'GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT',
    'GetModuleFileNameA', 'Rip', 'Rsp', 'Rbp', 'R15', 'NtCurrentTeb()', 'StackBase', 'StackLimit',
    'RtlCaptureStackBackTrace(0,',
  ]) assert.ok(section.includes(name), 'missing ' + name);
  assert.doesNotMatch(section, /\b(?:malloc|calloc|realloc|free|HeapAlloc|LocalAlloc|\w*printf|fputs|fwrite)\s*\(/);
});

const mingw = ['x86_64-w64-mingw32-clang', 'x86_64-w64-mingw32-gcc']
  .find((cc) => spawnSync(cc, ['--version']).status === 0);

test('Windows runtime config compiles without warnings', { skip: !mingw && 'no MinGW C compiler' }, () => {
  // GetProcAddress casts are intentional; every other diagnostic is an error.
  const child = spawnSync(mingw, ['-std=c11', '-O2', '-D_POSIX_C_SOURCE=200809L', '-Wall', '-Wextra', '-Werror',
    '-Wno-cast-function-type', '-fsyntax-only', configSource], { cwd: repo, encoding: 'utf8' });
  assert.equal(child.status, 0, child.stderr);
});
