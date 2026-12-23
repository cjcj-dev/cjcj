#!/usr/bin/env node
// Build the runtime objects and select the LLVM FFI shim linked into cjc.

import fs from 'node:fs/promises';
import path from 'node:path';

import {spawnSync} from 'node:child_process';

import { shimCompileEnvironment, shimCxx } from '../build/lib/environment.mjs';
import {buildSupport, isValidCachedLlvmShim, shimTargetArgs, shimTargetOs, shimTool} from '../build/compiler/support.mjs';

const compileEnv = shimCompileEnvironment(process.env);
const targetOs = shimTargetOs();
const targetWin = targetOs === 'win32';
const pic = targetWin ? [] : ['-fPIC'];
function compile(argv) {
  const result = spawnSync(argv[0], argv.slice(1), {env: compileEnv, stdio: 'inherit'});
  if (result.error) throw result.error;
  if (result.status !== 0) throw Error(argv[0] + ' failed: ' + (result.signal || result.status));
}
const norm = (p) => p.replaceAll('\\', '/');
const here = norm(import.meta.dirname);
const llvmInclude = process.env.CJCJ_LLVM_INCLUDE_DIR ||
  (process.env.CANGJIE_HOME && path.join(process.env.CANGJIE_HOME, 'third_party/llvm/include'));
if (!llvmInclude) throw Error('Set CJCJ_LLVM_INCLUDE_DIR or CANGJIE_HOME for the LLVM headers');
const llvmLibraryDir = process.env.CJCJ_LLVM_LIBRARY_DIR ||
  (process.env.CANGJIE_HOME && path.join(process.env.CANGJIE_HOME, 'third_party/llvm/lib'));
let llvmVersion = (process.env.LLVM_VERSION || '').trim().replace(/^v/, '');
if (!llvmVersion && llvmLibraryDir) {
  try {
    const names = await fs.readdir(llvmLibraryDir);
    const match = names.find((name) => /^libLLVM\.so\.\d+\.\d+$/.test(name));
    if (match) llvmVersion = match.slice('libLLVM.so.'.length);
  } catch {}
}
if (llvmVersion) console.log(`LLVM_VERSION=${llvmVersion}`);
const cxx = shimCxx(compileEnv);
const nm = shimTool('nm', compileEnv, cxx, targetWin);
const archArgs = shimTargetArgs();
const cc = process.env.CC || 'cc';
// The same launcher cmake-driven builds use (sccache on GitHub Actions), so the
// shim objects are cached alongside the runtime. Empty when unset.
const ccLauncher = process.env.CMAKE_C_COMPILER_LAUNCHER ? [process.env.CMAKE_C_COMPILER_LAUNCHER] : [];
const cxxLauncher = process.env.CMAKE_CXX_COMPILER_LAUNCHER ? [process.env.CMAKE_CXX_COMPILER_LAUNCHER] : [];
const sourceBuiltObject = norm(process.env.CJCJ_LLVM_SHIM_O || '');
const shimObject = norm(path.join(here, 'cjselfhost_llvmshim.o'));
const repo = norm(path.resolve(here, '..'));
const llvmBuildInclude = process.env.CJCJ_LLVM_BUILD_INCLUDE_DIR || '';
const passInclude = path.join(repo, 'llvm_passes/include');
const llvmIncludeArgs = [
  '-I' + llvmInclude,
  ...(llvmBuildInclude ? ['-I' + llvmBuildInclude] : []),
  '-I' + passInclude,
];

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
// Release version for cjcj::basic.CANGJIE_VERSION; unset keeps the C default.
const cangjieVersion = (process.env.CJCJ_CANGJIE_VERSION || '').trim();
if (cangjieVersion && !/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/.test(cangjieVersion)) {
  console.error(`ERR: invalid CJCJ_CANGJIE_VERSION value: ${JSON.stringify(cangjieVersion)}`);
  process.exit(1);
}
const versionDefines = cangjieVersion ? [`-DCJCJ_CANGJIE_VERSION="${cangjieVersion}"`] : [];

async function isDirectory(target) {
  try { return (await fs.stat(target)).isDirectory(); } catch { return false; }
}

async function isFile(target) {
  try { return (await fs.stat(target)).isFile(); } catch { return false; }
}

const passLibrary = norm(process.env.CJCJ_LLVM_PASSES_LIB ||
  (llvmLibraryDir && path.join(llvmLibraryDir, 'libcjcj-llvm-passes.a')) || '');
if (process.env.CJCJ_LLVM_PASSES_LIB && !(await isFile(passLibrary)))
  throw Error('CJCJ_LLVM_PASSES_LIB does not exist: ' + passLibrary);
if (passLibrary && await isFile(passLibrary) && path.resolve(passLibrary) !==
    path.resolve(here, 'libcjcj-llvm-passes.a')) {
  await fs.copyFile(passLibrary, path.join(here, 'libcjcj-llvm-passes.a'));
  console.log(`selected: ${here}/libcjcj-llvm-passes.a (from ${passLibrary})`);
}

const supportSource = here + '/cjselfhost_support.c';
const hasSupport = await isFile(supportSource);
if (hasSupport) {
  for (const header of ['llvm/IR/Module.h', 'llvm/Config/llvm-config.h']) {
    const candidates = [path.join(llvmInclude, header),
      ...(llvmBuildInclude ? [path.join(llvmBuildInclude, header)] : [])];
    if (!(await Promise.all(candidates.map(isFile))).some(Boolean))
      throw Error('Missing LLVM header: ' + candidates.join(', '));
  }
}
// Installed frontend tools take a single native runtime object. Include the
// helpers there too when staging an SDK, with the config's feature macros first.
const configSource = here + '/cjc_runtime_config.c';
const configInputs = sourceBuiltObject && hasSupport
  ? ['-include', configSource, '-c', supportSource]
  : ['-c', configSource];
compile([...ccLauncher, cc, ...archArgs, '-std=c11', '-O2', ...pic, '-D_POSIX_C_SOURCE=200809L',
  commitDefine, ...versionDefines, ...configInputs, '-o', here + '/cjc_runtime_config.o']);
if (hasSupport) {
  buildSupport(repo, compileEnv, {cc, archArgs, targetWin, configIncludesSupport: Boolean(sourceBuiltObject)});
}
compile([...ccLauncher, cc, ...archArgs, '-std=c11','-O2',...pic,'-c',here+'/cjc_heap_defaults.c','-o',here+'/cjc_heap_defaults.o']);
const disableMimalloc = process.env.CJCJ_DISABLE_MIMALLOC === '1';
const mimallocInc = `${here}/third_party/mimalloc/include`;
const mimallocArgs = disableMimalloc || targetWin
  ? ['-DCJCJ_DISABLE_MIMALLOC=1']
  : targetOs === 'darwin'
    ? ['-DMI_MALLOC_OVERRIDE=1', '-DMI_OSX_ZONE=1', '-DMI_OSX_INTERPOSE=0', `-I${mimallocInc}`]
    : ['-DMI_MALLOC_OVERRIDE=1', `-I${mimallocInc}`];
compile([...ccLauncher, cc, ...archArgs, '-std=gnu11', '-O2', ...pic, ...mimallocArgs, '-c', here+'/cjc_mimalloc.c', '-o', here+'/cjc_mimalloc.o']);
if (targetWin && !disableMimalloc) {
  compile([...ccLauncher, cc, ...archArgs, '-std=gnu11', '-O2', '-DMI_SHARED_LIB=1', `-I${mimallocInc}`, '-c', here+'/cjc_mimalloc_win_shim.c', '-o', here+'/cjc_mimalloc_win_shim.o']);
}
console.log(`CJCJ_COMMIT=${cjcjCommit}`);

// The caller validates an explicitly selected installed object. Without one,
// always compile the current translation unit against the selected header tree.
// A local .o can belong to a previous tuple even when it has a newer mtime;
// content caching belongs to the compiler launcher, not to this selection.
let useInstalled = Boolean(sourceBuiltObject);
if (useInstalled) {
  if (!(await isFile(sourceBuiltObject))) {
    console.error(`ERR: source-built shim artifact missing: ${sourceBuiltObject}`);
    process.exit(1);
  }
  // Validate cached shim object: reject stale SDK objects carrying support
  // symbols or missing current CJC* W03/W04 exports so build_shim rebuilds fresh.
  useInstalled = isValidCachedLlvmShim(nm, sourceBuiltObject, compileEnv, {
    checkSupportConflict: hasSupport,
  });
}
if (useInstalled) {
  if (path.resolve(sourceBuiltObject) !== path.resolve(shimObject)) {
    await fs.copyFile(sourceBuiltObject, shimObject);
  }
  console.log(`used source-built shim artifact: ${sourceBuiltObject}`);
  console.log(`selected: ${shimObject}`);
} else {
  compile([...cxxLauncher, cxx, ...archArgs, '-std=c++17', '-O2', ...pic, '-DNDEBUG',
    '-fno-rtti', '-fno-exceptions', ...llvmIncludeArgs, '-c', here + '/cjselfhost_llvmshim.cpp', '-o', shimObject]);
  console.log(`built: ${shimObject}`);
}

compile([...cxxLauncher, cxx, ...archArgs, '-std=c++17', '-O2', ...pic, '-DNDEBUG',
  '-fno-rtti', '-fno-exceptions', ...llvmIncludeArgs, '-c', here+'/cjc_llvm_backend.cpp', '-o', here+'/cjc_llvm_backend.o']);
console.log(`built: ${here}/cjc_llvm_backend.o`);
console.log(`built: ${here}/cjc_runtime_config.o`);
const symbols = spawnSync(nm, ['-C', shimObject], {env: compileEnv, encoding: 'utf8'});
if (symbols.status === 0) {
  console.log("exported LLVMSelfhost* symbols:", (symbols.stdout.match(/ T (LLVMGlobalObjectAddStringAttribute|LLVMSelfhost)/g) || []).length);
}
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
