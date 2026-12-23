/**
 * Windows (MinGW/Clang) specifics for stage builds: import-library selection
 * for mimalloc and the C++ runtime, MinGW runtime staging, verification of
 * the C++ runtime DLL imports and the stage1 forwarder executable.
 */

import sync from 'node:fs';
import fs from 'node:fs/promises';
import path from 'node:path';
import { compilerInvocation, copyTree, ensureDir, rmrf, run } from '../common.mjs';
import { WINDOWS_TOOLCHAIN_VARIABLES, shimCompileEnvironment } from '../lib/environment.mjs';
import { sdkPlatform } from '../lib/platforms.mjs';
import {
  HOST_TRIPLES,
  effectiveLinkOptions,
  linkOptionLines,
  rewriteSinglePlatformLinkOption,
  workspaceLinkOptions,
} from './link-options.mjs';

// Windows wraps the CRT allocator into mimalloc only when the import library
// AND the runtime DLL it binds to are both present in the SDK: the DLL is the
// exact file copied next to cjc.exe (third_party/llvm/bin/libmimalloc.dll).
// Either one missing fails closed (no shim, no --wrap), so a cjc.exe that would
// fail to load at runtime is never linked.
export const WINDOWS_MIMALLOC_DLL = 'third_party/llvm/bin/libmimalloc.dll';

export async function windowsMimallocImportLib(sdk) {
  if (!sync.existsSync(path.join(sdk, WINDOWS_MIMALLOC_DLL))) return null;
  for (const rel of [
    'third_party/llvm/lib/libmimalloc.dll.a',
    'third_party/llvm/bin/libmimalloc.dll.a',
  ]) {
    const candidate = path.join(sdk, rel);
    if (sync.existsSync(candidate)) return fs.realpath(candidate);
  }
  return null;
}

export const WINDOWS_CXX_RUNTIME_DLLS = ['libc++.dll', 'libunwind.dll'];

async function windowsCxxImportLibrary(cxx, dll) {
  const file = path.join(cxx, dll + '.a');
  try {
    const resolved = await fs.realpath(file);
    if (!(await fs.stat(resolved)).isFile()) throw Error('not a regular file');
    return resolved;
  } catch (error) {
    throw Error(`Windows C++ runtime import library required: ${file} (${error.message})`, {
      cause: error,
    });
  }
}

// Exclusive creation serializes workspace switches at a stable incremental path.
async function windowsLinkDirectory(source) {
  const temp = path.join(source, '.native-link');
  try {
    await fs.mkdir(temp);
  } catch (error) {
    if (error.code !== 'EEXIST') throw error;
    throw Error('Windows link directory already in use: ' + temp, { cause: error });
  }
  return temp;
}

function windowsWorkspace(manifest) {
  let foundCompiler = false;
  const staged = manifest.replace(
    /^\s*(?:build-|test-)?members\s*=\s*\[[^\]]*\]/gm,
    (list) => list.replace(/(["'])(?:\.\/)?packages\/([^"']+)\1/g, (_, quote, member) => {
      if (member === 'cjc') foundCompiler = true;
      return quote + '.native-link/packages/' + member + quote;
    }),
  );
  if (!foundCompiler) throw Error('WINDOWS_COMPILER_WORKSPACE: missing packages/cjc');
  return staged;
}

// Exit handlers must restore synchronously. Match rmrf's retry count and
// backoff for transient Windows file locks on either workspace switch.
function renameWorkspace(from, to) {
  makeWritable(from);
  makeWritable(to);
  for (let attempt = 0; ; attempt++) {
    try {
      sync.renameSync(from, to);
      return;
    } catch (error) {
      if (attempt >= 5 || !['EPERM', 'EACCES', 'EBUSY'].includes(error.code)) throw error;
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 200 * (attempt + 1));
    }
  }
}

export async function withWindowsCompilerLinks(
  source,
  sdk,
  mingw,
  build,
  { prepareWorkspace, supportsConfigV1 = true } = {},
) {
  const { llvm, isSdkLibrary } = await windowsCompilerLibraries(sdk);
  const cxx = path.join(mingw, 'x86_64-w64-mingw32/lib');
  // The compiler driver searches the SDK's MinGW lib directory before user link options.
  const cxxImportLibraries = await Promise.all(
    WINDOWS_CXX_RUNTIME_DLLS.map((dll) => windowsCxxImportLibrary(cxx, dll)),
  );
  const disableMimalloc = process.env.CJCJ_DISABLE_MIMALLOC === '1';
  const mimallocLib = disableMimalloc ? null : await windowsMimallocImportLib(sdk);
  const winMimallocShim = path.join(source, 'runtime_shim/cjc_mimalloc_win_shim.o');
  const useWindowsMimalloc = Boolean(mimallocLib && sync.existsSync(winMimallocShim));
  const workspace = path.join(source, 'cjpm.toml');
  const mode = (await fs.stat(workspace)).mode;
  const temp = await windowsLinkDirectory(source);
  const packages = path.join(temp, 'packages');
  const original = path.join(temp, 'workspace.original');
  const overlay = path.join(temp, 'cjpm.toml');
  const changes = {};
  let published = false;
  let cleaned = false;
  const restore = () => {
    if (cleaned) return;
    if (published) {
      renameWorkspace(original, workspace);
      published = false;
    }
    try {
      makeWritable(temp);
      rmrf(temp);
      cleaned = true;
    } finally {
      // The backup is a hard link, so making it writable affects the original.
      if (!(mode & 0o200)) sync.chmodSync(workspace, mode);
    }
  };
  const onSignal = (signal) => {
    restore();
    process.exit(signal === 'SIGINT' ? 130 : 143);
  };
  process.once('exit', restore);
  process.once('SIGINT', onSignal);
  process.once('SIGTERM', onSignal);
  try {
    // CJPM rejects source paths outside the module, including symlink targets.
    await fs.cp(path.join(source, 'packages'), packages, {
      recursive: true, preserveTimestamps: true, dereference: true,
    });
    // Package-relative ffi.c paths use ../../runtime_shim. Linker inputs
    // continue to resolve from CJPM's working directory in source.
    const shim = path.resolve(source, 'runtime_shim');
    if (isDirectory(shim)) await fs.symlink(shim, path.join(temp, 'runtime_shim'), 'junction');
    for (const member of await fs.readdir(packages, { withFileTypes: true })) {
      if (!member.isDirectory()) continue;
      const rel = 'packages/' + member.name + '/cjpm.toml';
      const file = path.join(packages, member.name, 'cjpm.toml');
      if (!isFile(file)) continue;
      const manifest = await fs.readFile(file, 'utf8');
      const options = effectiveLinkOptions(manifest, 'windows_x86_64');
      const isCompiler = member.name === 'cjc';
      const oldResponse = '@.native-link/' + member.name + '.rsp';
      const stageLibrary = (arg) => isSdkLibrary(arg) || arg === oldResponse;
      const dropWrap = (arg) => !supportsConfigV1 && arg === '--wrap=CJ_MRT_CjRuntimeInitWithConfigV1';
      if (!options.some(stageLibrary)) continue;
      const inputs = options
        .filter((arg) => !stageLibrary(arg) && !dropWrap(arg))
        .map((arg) => arg.startsWith('runtime_shim/') ? path.join(source, arg) : arg);
      const args = [...llvm, ...cxxImportLibraries];
      if (isCompiler && useWindowsMimalloc) {
        args.push(
          winMimallocShim,
          mimallocLib,
          '--wrap=malloc',
          '--wrap=calloc',
          '--wrap=realloc',
          '--wrap=free',
          '--wrap=_heapmin',
        );
      }
      if (args.some((arg) => /["\r\n]/.test(arg))) throw Error('WINDOWS_LINK_ARGUMENT ' + rel);
      const normalized = args.map((arg) => arg.replaceAll('\\', '/'));
      let value = normalized.join(' ');
      let rsp;
      // CJPM splits link-option on whitespace; paths containing whitespace require a response file.
      if (normalized.some((arg) => /\s/.test(arg))) {
        const response = path.join(temp, member.name + '.rsp');
        rsp = path.relative(source, response).split(path.sep).join('/');
        await fs.writeFile(response, normalized.map((arg) => '"' + arg + '"').join('\n') + '\n');
        value = '@' + rsp;
      }
      const after = rewriteSinglePlatformLinkOption(manifest, 'windows_x86_64', (before) => {
        // Keep relative shim inputs and flags in front of any linker response.
        const prefix = before.split(/\s+/).filter((arg) => !stageLibrary(arg) && !dropWrap(arg));
        return [...prefix, value].join(' ');
      });
      makeWritable(file);
      await fs.writeFile(file, after);
      changes[rel] = { args: [...inputs, ...args], rsp };
    }
    if (!changes['packages/cjc/cjpm.toml']) throw Error('WINDOWS_COMPILER_LINK_INPUT');
    // Trim the staging root so release paths start at packages/<member>/src.
    await fs.writeFile(overlay, windowsWorkspace(await fs.readFile(workspace, 'utf8')));
    await prepareWorkspace?.(temp);
    await fs.link(workspace, original);
    renameWorkspace(overlay, workspace);
    published = true;
    await build();
    return changes;
  } finally {
    process.off('SIGTERM', onSignal);
    process.off('SIGINT', onSignal);
    process.off('exit', restore);
    restore();
  }
}

export function verifyWindowsCxxRuntimeImports(importsText, binaryPath, required = ['libc++.dll']) {
  const imported = new Set();
  const ordinalImports = [];
  for (const [, entry] of importsText.matchAll(/^Import \{\r?\n([^}]*?)^\}[ \t]*\r?$/gm)) {
    const name = /^[ \t]+Name:[ \t]*(\S+)[ \t]*\r?$/m.exec(entry)?.[1];
    if (name) imported.add(name.toLowerCase());
    for (const [, symOrd, ordLine] of entry.matchAll(
      /^[ \t]+(?:Symbol:[ \t]*\((\d+)\)|Ordinal:[ \t]*(\d+))[ \t]*\r?$/gm,
    )) {
      ordinalImports.push(`${name || '<unknown>'}#${symOrd ?? ordLine}`);
    }
  }
  const missing = required.filter((dll) => !imported.has(dll.toLowerCase()));
  if (missing.length)
    throw Error(`Missing Windows C++ runtime imports in ${binaryPath}: ${missing.join(', ')}`);
  if (ordinalImports.length)
    throw Error(
      `Unexpected Windows ordinal-only imports in ${binaryPath}: ${ordinalImports.join(', ')}`,
    );
}

async function windowsCompilerLibraries(sdk) {
  const platform = sdkPlatform('windows_x86_64');
  const relative = [platform.llvmLibrary, platform.llvmFoundationLibrary]
    .filter(Boolean)
    .map((name) => 'third_party/llvm/' + platform.llvmDirectory + '/' + name);
  const sdkLibraries = new Set([
    ...relative.map((file) => '${CANGJIE_HOME}/' + file),
    ...WINDOWS_CXX_RUNTIME_DLLS.map((dll) => '${CANGJIE_HOME}/bin/' + dll),
  ]);
  return {
    llvm: await Promise.all(relative.map((file) => fs.realpath(path.join(sdk, file)))),
    // CJPM expands the version after staging. Match both templated and literal DLL names.
    isSdkLibrary: (arg) => sdkLibraries.has(arg.replace('${LLVM_VERSION}', platform.llvmVersion)),
  };
}

// Compute the exact --override-link-option string for our cjcj-tools cjpm without
// copying packages/ or mutating cjpm.toml on disk.
export async function buildWindowsCompilerOverrideLinkOption(
  source,
  sdk,
  mingw,
  temp,
  { supportsConfigV1 = true } = {},
) {
  const { llvm, isSdkLibrary } = await windowsCompilerLibraries(sdk);
  const cxx = path.join(mingw, 'x86_64-w64-mingw32/lib');
  const cxxImportLibraries = await Promise.all(
    WINDOWS_CXX_RUNTIME_DLLS.map((dll) => windowsCxxImportLibrary(cxx, dll)),
  );
  const disableMimalloc = process.env.CJCJ_DISABLE_MIMALLOC === '1';
  const mimallocLib = disableMimalloc ? null : await windowsMimallocImportLib(sdk);
  const winMimallocShim = path.join(source, 'runtime_shim/cjc_mimalloc_win_shim.o');
  const useWindowsMimalloc = Boolean(mimallocLib && sync.existsSync(winMimallocShim));
  const manifest = await fs.readFile(path.join(source, 'packages/cjc/cjpm.toml'), 'utf8');
  const rootManifestPath = path.join(source, 'cjpm.toml');
  const workspaceTokens = sync.existsSync(rootManifestPath)
    ? workspaceLinkOptions(await fs.readFile(rootManifestPath, 'utf8'))
    : [];
  const options = effectiveLinkOptions(manifest, 'windows_x86_64');
  const stageLibrary = (arg) => isSdkLibrary(arg) || arg === '@.native-link/cjc.rsp';
  const dropWrap = (arg) => !supportsConfigV1 && arg === '--wrap=CJ_MRT_CjRuntimeInitWithConfigV1';
  const pkgPrefix = options.filter((arg) => !stageLibrary(arg) && !dropWrap(arg));
  const prefix = [
    ...workspaceTokens.filter((token) => !pkgPrefix.includes(token)),
    ...pkgPrefix,
  ];
  const args = [...llvm, ...cxxImportLibraries];
  if (useWindowsMimalloc) {
    args.push(
      winMimallocShim,
      mimallocLib,
      '--wrap=malloc',
      '--wrap=calloc',
      '--wrap=realloc',
      '--wrap=free',
      '--wrap=_heapmin',
    );
  }
  if (args.some((arg) => /["\r\n]/.test(arg))) throw Error('WINDOWS_LINK_ARGUMENT packages/cjc/cjpm.toml');
  const normalized = args.map((arg) => arg.replaceAll('\\', '/'));
  let suffix = normalized.join(' ');
  if (normalized.some((arg) => /\s/.test(arg))) {
    await fs.mkdir(temp, { recursive: true });
    const response = path.join(temp, 'cjc.rsp');
    const rsp = path.relative(source, response).split(path.sep).join('/');
    await fs.writeFile(response, normalized.map((arg) => '"' + arg + '"').join('\n') + '\n');
    suffix = '@' + rsp;
  }
  return [...prefix, suffix].filter(Boolean).join(' ');
}

// packages/driver/src/MinGW_CJNATIVE.cj:11,136,147 and Gnu.cj:26 link every
// Windows executable/DLL against ${CANGJIE_HOME}/third_party/mingw/lib/{crt2,dllcrt2,crtbegin,CRT_glob,crtend}.o.
export const WINDOWS_MINGW_CRT = Object.freeze([
  'crt2.o',
  'dllcrt2.o',
  'crtbegin.o',
  'CRT_glob.o',
  'crtend.o',
]);

export const WINDOWS_MINGW_CORE_LIBS = Object.freeze([
  'libmsvcrt.a',
  'libmingw32.a',
  'libmingwex.a',
  'libmoldname.a',
  'libm.a',
  'libpthread.a',
]);

export const WINDOWS_MINGW_WINPTHREADS_DYNAMIC = Object.freeze([
  'libpthread.dll.a',
  'libwinpthread.dll.a',
  'pthread.dll.a',
  'winpthread.dll.a',
  'pthread.lib',
  'libpthread.dll',
  'pthread.dll',
]);

// SDK links use the static winpthreads and C++ runtime archives. The compiler's
// response files name the C++ import libraries in the toolchain directly.
export const WINDOWS_MINGW_STRIP_DYNAMIC = Object.freeze([
  ...WINDOWS_MINGW_WINPTHREADS_DYNAMIC,
  'libc++.dll.a',
  'libunwind.dll.a',
  'libomp.dll.a',
]);

export function isDirectory(dir) {
  try {
    return sync.statSync(dir).isDirectory();
  } catch {
    return false;
  }
}

export function isFile(file) {
  try {
    return sync.statSync(file).isFile();
  } catch {
    return false;
  }
}

function makeWritable(file) {
  const entry = sync.lstatSync(file, { throwIfNoEntry: false });
  if (!entry || entry.isSymbolicLink()) return;
  if (!(entry.mode & 0o200)) sync.chmodSync(file, entry.mode | 0o200);
  if (entry.isDirectory())
    for (const child of sync.readdirSync(file)) makeWritable(path.join(file, child));
}

export function stageWindowsMingwLib(targetLib, toolchain) {
  const toolchainLib = [
    path.join(toolchain, 'x86_64-w64-mingw32/lib'),
    path.join(toolchain, 'lib'),
  ].find(isDirectory);
  if (!toolchainLib)
    throw Error('missing Windows toolchain MinGW lib directory under: ' + toolchain);
  const required = [...WINDOWS_MINGW_CRT, ...WINDOWS_MINGW_CORE_LIBS];
  for (const name of required) {
    const file = path.join(toolchainLib, name);
    if (!isFile(file)) throw Error('missing Windows toolchain MinGW file: ' + file);
  }

  // Keep the CRT and winpthreads from the same toolchain to match their MSVCRT imports.
  makeWritable(targetLib);
  rmrf(targetLib);
  copyTree(toolchainLib, targetLib, {
    dereference: true,
    verbatimSymlinks: false,
    filter: (file) => !WINDOWS_MINGW_STRIP_DYNAMIC.includes(path.relative(toolchainLib, file)),
  });

  for (const name of required) {
    const file = path.join(targetLib, name);
    if (!sync.lstatSync(file, { throwIfNoEntry: false })?.isFile())
      throw Error('missing staged Windows MinGW regular file: ' + file);
  }
  for (const name of WINDOWS_MINGW_STRIP_DYNAMIC) {
    const file = path.join(targetLib, name);
    if (sync.lstatSync(file, { throwIfNoEntry: false }))
      throw Error('unexpected staged Windows MinGW dynamic library: ' + file);
  }
}

export function windowsCxxRuntimeDll(native, mingw, dll) {
  const nativeFile = path.join(native, 'bin', dll);
  if (isFile(nativeFile)) return nativeFile;
  const toolchainFile = mingw && path.join(mingw, 'x86_64-w64-mingw32/bin', dll);
  if (toolchainFile && isFile(toolchainFile)) return toolchainFile;
  throw Error(
    'Missing Windows C++ runtime DLL: ' + [nativeFile, toolchainFile].filter(Boolean).join(' or '),
  );
}

export function copyWindowsHostRuntimeDlls(host, destBin, platform) {
  ensureDir(destBin);
  const skip = new Set(WINDOWS_CXX_RUNTIME_DLLS.map((name) => name.toLowerCase()));
  for (const rel of ['runtime/lib/' + platform.tuple, 'lib/' + platform.tuple]) {
    const dir = path.join(host, rel);
    if (!isDirectory(dir)) continue;
    for (const name of sync.readdirSync(dir)) {
      if (/\.dll$/i.test(name) && !skip.has(name.toLowerCase()) && isFile(path.join(dir, name)))
        copyTree(path.join(dir, name), path.join(destBin, name));
    }
  }
}

const WINDOWS_STAGE1_FORWARDER = `#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wchar.h>
int wmain(void) {
  wchar_t target[32768];
  DWORD n = GetModuleFileNameW(NULL, target, 32768);
  if (!n || n >= 32768) return 126;
  wchar_t *slash = wcsrchr(target, L'\\\\');
  if (!slash) return 126;
  const wchar_t sub[] = L"cjc-stage1.exe";
  if ((size_t)(slash + 1 - target) + sizeof(sub) / sizeof(*sub) > 32768) return 126;
  wmemcpy(slash + 1, sub, sizeof(sub) / sizeof(*sub));
  const wchar_t *raw = GetCommandLineW();
  size_t len = wcslen(raw) + 1;
  wchar_t *cmd = (wchar_t *)HeapAlloc(GetProcessHeap(), 0, len * sizeof(wchar_t));
  if (!cmd) return 126;
  wmemcpy(cmd, raw, len);
  STARTUPINFOW si = {0};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi = {0};
  if (!CreateProcessW(target, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) {
    HeapFree(GetProcessHeap(), 0, cmd);
    return 126;
  }
  CloseHandle(pi.hThread);
  DWORD wait = WaitForSingleObject(pi.hProcess, INFINITE);
  DWORD rc = 1;
  if (wait != WAIT_OBJECT_0 || !GetExitCodeProcess(pi.hProcess, &rc)) rc = 126;
  CloseHandle(pi.hProcess);
  HeapFree(GetProcessHeap(), 0, cmd);
  return (int)rc;
}
`;

export function buildWindowsStage1Forwarder(dest, mingw) {
  if (!mingw)
    throw Error(WINDOWS_TOOLCHAIN_VARIABLES.join(' or ') + ' is required for Windows stage1 forwarder');
  const cc = path.join(
    mingw,
    process.platform === 'win32' ? 'bin/clang.exe' : 'bin/x86_64-w64-mingw32-clang',
  );
  const tmpSrc = dest + '.stage1-forwarder.c';
  const object = dest + '.stage1-forwarder.o';
  const env = shimCompileEnvironment(process.env, process.platform);
  const launcher = env.CMAKE_C_COMPILER_LAUNCHER;
  sync.writeFileSync(tmpSrc, WINDOWS_STAGE1_FORWARDER);
  try {
    if (launcher)
      run(...compilerInvocation(cc, ['-municode', '-O2', '-c', tmpSrc, '-o', object], launcher), {
        env,
      });
    run(cc, ['-municode', '-O2', '-static', launcher ? object : tmpSrc, '-o', dest], { env });
  } finally {
    rmrf(tmpSrc);
    if (launcher) rmrf(object);
  }
}
