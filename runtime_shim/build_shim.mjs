#!/usr/bin/env node
// Build the runtime objects and select the LLVM FFI shim linked into cjc.

import fs from 'node:fs/promises';
import path from 'node:path';

import {spawnSync} from 'node:child_process';

// Native compilers must load their own LLVM and use the selected headers.
const compileEnv = {...process.env};
for (const key of ['LD_LIBRARY_PATH', 'DYLD_LIBRARY_PATH', 'CPATH', 'CPLUS_INCLUDE_PATH', 'C_INCLUDE_PATH', 'OBJC_INCLUDE_PATH']) {
  delete compileEnv[key];
}
function compile(argv) {
  const result = spawnSync(argv[0], argv.slice(1), {env: compileEnv, stdio: 'inherit'});
  if (result.error) throw result.error;
  if (result.status !== 0) throw Error(argv[0] + ' failed: ' + (result.signal || result.status));
}
const norm = (p) => p.replaceAll('\\', '/');
const here = norm(import.meta.dirname);
const cpp = norm(process.env.CANGJIE_CPP_SRC || '');
const llvmSrcInc = `${cpp}/third_party/llvm-project/llvm/include`;
const llvmGenInc = `${cpp}/build/build/third_party/llvm/include`;
const flatbuffersInc = `${cpp}/build/build/include`;
const schemaGenInc = `${cpp}/build/build/schema`;
const schemaHeader = `${schemaGenInc}/flatbuffers/CjoFormat_generated.h`;
let cxx = process.env.CXX || 'clang++';
const archArgs = process.platform === 'darwin' && process.env.CJCJ_TARGET_ARCH === 'x86_64' ? ['-arch','x86_64'] : [];
const cc = process.env.CC || 'cc';
// The same launcher cmake-driven builds use (sccache on GitHub Actions), so the
// shim objects are cached alongside the runtime. Empty when unset.
const ccLauncher = process.env.CMAKE_C_COMPILER_LAUNCHER ? [process.env.CMAKE_C_COMPILER_LAUNCHER] : [];
const cxxLauncher = process.env.CMAKE_CXX_COMPILER_LAUNCHER ? [process.env.CMAKE_CXX_COMPILER_LAUNCHER] : [];
const sourceBuiltObject = norm(process.env.CJCJ_LLVM_SHIM_O || '');
const shimObject = norm(path.join(here, 'cjselfhost_llvmshim.o'));
const repo = norm(path.resolve(here, '..'));

let cjcjCommit = (process.env.CJCJ_COMMIT || '').trim();
if (!cjcjCommit) {
  const revision = spawnSync('git', ['-C', repo, 'rev-parse', 'HEAD'], {encoding:'utf8'});
  if (revision.status === 0) cjcjCommit = revision.stdout.trim();
}
if (!cjcjCommit) cjcjCommit = 'unknown';
const status = spawnSync('git', ['-C', repo, 'status', '--porcelain'], {encoding:'utf8'});
if (status.status === 0 && status.stdout.trim() && !cjcjCommit.endsWith('-dirty')) {
  cjcjCommit += '-dirty';
}
if (!/^[0-9A-Za-z._-]+$/.test(cjcjCommit)) {
  console.error(`ERR: invalid CJCJ_COMMIT value: ${JSON.stringify(cjcjCommit)}`);
  process.exit(1);
}
const commitDefine = `-DCJCJ_COMMIT="${cjcjCommit}"`;

async function commandExists(command) {
  return spawnSync(command, ['--version'], {env: compileEnv, stdio: 'ignore'}).status === 0;
}

async function isDirectory(target) {
  try { return (await fs.stat(target)).isDirectory(); } catch { return false; }
}

async function isFile(target) {
  try { return (await fs.stat(target)).isFile(); } catch { return false; }
}

compile([...ccLauncher, cc, ...archArgs, '-std=c11', '-O2', '-fPIC', '-D_POSIX_C_SOURCE=200809L', commitDefine, '-c', here+'/cjc_runtime_config.c', '-o', here+'/cjc_runtime_config.o']);
compile([...ccLauncher, cc, ...archArgs, '-std=c11','-O2','-fPIC','-c',here+'/cjc_heap_defaults.c','-o',here+'/cjc_heap_defaults.o']);
const disableMimalloc = process.env.CJCJ_DISABLE_MIMALLOC === '1';
const mimallocInc = `${here}/third_party/mimalloc/include`;
const mimallocArgs = disableMimalloc || process.platform === 'win32'
  ? ['-DCJCJ_DISABLE_MIMALLOC=1']
  : process.platform === 'darwin'
    ? ['-DMI_MALLOC_OVERRIDE=1', '-DMI_OSX_ZONE=1', '-DMI_OSX_INTERPOSE=0', `-I${mimallocInc}`]
    : ['-DMI_MALLOC_OVERRIDE=1', `-I${mimallocInc}`];
compile([...ccLauncher, cc, ...archArgs, '-std=gnu11', '-O2', '-fPIC', ...mimallocArgs, '-c', here+'/cjc_mimalloc.c', '-o', here+'/cjc_mimalloc.o']);
if (process.platform === 'win32' && !disableMimalloc) {
  compile([...ccLauncher, cc, ...archArgs, '-std=gnu11', '-O2', '-DMI_SHARED_LIB=1', `-I${mimallocInc}`, '-c', here+'/cjc_mimalloc_win_shim.c', '-o', here+'/cjc_mimalloc_win_shim.o']);
}
console.log(`CJCJ_COMMIT=${cjcjCommit}`);

// Respect an explicitly selected compiler. A default compiler may use its
// versioned executable name; LLVM headers never fall back to llvm-config.
if (!process.env.CXX && !(await commandExists(cxx)) && await commandExists('clang++-15')) {
  cxx = 'clang++-15';
}

// The caller validates an explicitly selected installed object. Without one,
// always compile the current translation unit against the selected header tree.
// A local .o can belong to a previous tuple even when it has a newer mtime;
// content caching belongs to the compiler launcher, not to this selection.
if (sourceBuiltObject) {
  if (!(await isFile(sourceBuiltObject))) {
    console.error(`ERR: source-built shim artifact missing: ${sourceBuiltObject}`);
    process.exit(1);
  }
  if (path.resolve(sourceBuiltObject) !== path.resolve(shimObject)) {
    await fs.copyFile(sourceBuiltObject, shimObject);
  }
  console.log(`used source-built shim artifact: ${sourceBuiltObject}`);
  console.log(`selected: ${shimObject}`);
} else {
  if (!cpp) {
    throw new Error('ERR: CANGJIE_CPP_SRC is required to compile the shim from selected headers');
  }
  for (const includeRoot of [llvmSrcInc, llvmGenInc, flatbuffersInc]) {
    if (!(await isDirectory(includeRoot))) {
      throw new Error(`ERR: selected shim header directory missing: ${includeRoot}`);
    }
  }
  for (const header of [schemaHeader, `${llvmSrcInc}/llvm/IR/Module.h`,
    `${llvmGenInc}/llvm/Config/llvm-config.h`]) {
    if (!(await isFile(header))) {
      throw new Error(`ERR: selected shim header missing: ${header}`);
    }
  }
  compile([...cxxLauncher,cxx,...archArgs,"-std=c++17","-O2","-fPIC","-fno-rtti","-fno-exceptions","-c",here+"/cjselfhost_llvmshim.cpp","-o",shimObject,...[llvmSrcInc,llvmGenInc,flatbuffersInc,schemaGenInc].map(dir=>"-I"+dir)]);
  console.log(`built: ${shimObject}`);
}

// The backend uses only the LLVM headers matching the selected native library.
const installedInclude = process.env.CJCJ_LLVM_INCLUDE_DIR ||
  (process.env.CANGJIE_HOME && path.join(process.env.CANGJIE_HOME, 'third_party/llvm/include'));
const backendIncludes = sourceBuiltObject ? [installedInclude] : [llvmSrcInc, llvmGenInc];
if (!backendIncludes[0] || !(await isFile(path.join(backendIncludes[0], 'llvm/IR/Module.h')))) {
  throw Error('Missing LLVM backend headers under ' + backendIncludes[0]);
}
compile([...cxxLauncher, cxx, ...archArgs, '-std=c++17', '-O2', '-fPIC', '-fno-rtti', '-fno-exceptions',
  ...backendIncludes.map(dir => '-I' + dir), '-c', here+'/cjc_llvm_backend.cpp', '-o', here+'/cjc_llvm_backend.o']);
console.log(`built: ${here}/cjc_llvm_backend.o`);
console.log(`built: ${here}/cjc_runtime_config.o`);
const symbols = spawnSync("nm", ["-C", shimObject], {encoding: "utf8"});
console.log("exported LLVMSelfhost* symbols:", (symbols.stdout?.match(/ T (LLVMGlobalObjectAddStringAttribute|LLVMSelfhost)/g) || []).length);
// Macro runtime layout. The compiler resolves its runtime relative to its binary,
// so the build-tree binary needs a sibling runtime symlink. Installed SDKs already
// have that layout and need no special handling.
if (process.env.CANGJIE_HOME && await isDirectory(`${norm(process.env.CANGJIE_HOME)}/runtime`)) {
  await fs.mkdir(`${repo}/target/release`, {recursive: true});
  const link = repo+'/target/release/runtime';
  const previous = await fs.lstat(link).catch(e => { if (e.code !== 'ENOENT') throw e; });
  if (previous?.isSymbolicLink()) await fs.unlink(link);
  await fs.symlink(norm(process.env.CANGJIE_HOME)+'/runtime', link, process.platform === 'win32' ? 'junction' : 'dir');
  console.log(`linked runtime layout: ${repo}/target/release/runtime -> ${norm(process.env.CANGJIE_HOME)}/runtime`);
}
