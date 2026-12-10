/**
 * Windows (MinGW/Clang) specifics for stage builds: import-library selection
 * for mimalloc and the C++ runtime, MinGW runtime staging, verification of
 * the C++ runtime DLL imports and the stage0 forwarder executable.
 */

import sync from 'node:fs';
import fs from 'node:fs/promises';
import path from 'node:path';
import {
  compilerInvocation,
  copyTree,
  ensureDir,
  rmrf,
  run,
  sdkPlatform,
  shimCompileEnvironment,
} from '../common.mjs';
import { linkOptionLines } from './link-options.mjs';

const ELF_SECTION = 'target.x86_64-unknown-linux-gnu';

const ELF_FLAGS = new Set(['--export-dynamic']);

function windowsValue(text, old) {
  const rows = linkOptionLines(text);
  const pkg = rows.find((row) => row.section === 'package');
  if (!pkg) return null;
  if (pkg.value.includes(old)) return { row: pkg, value: pkg.value };
  const elf = rows.find((row) => row.section === ELF_SECTION && row.value.includes(old));
  if (!elf) return null;
  const tokens = elf.value.split(/\s+/).filter(Boolean);
  const own = pkg.value.split(/\s+/).filter(Boolean);
  const libraries = tokens.filter((token) => token === old || token === '-lstdc++');
  return {
    row: pkg,
    value: [...tokens.filter((token) => ELF_FLAGS.has(token)), ...own, ...libraries].join(' '),
  };
}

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

export async function withWindowsCompilerLinks(
  source,
  sdk,
  mingw,
  build,
  { deterministic = false } = {},
) {
  const packages = path.join(source, 'packages');
  const saved = [];
  const changes = {};
  const libraries = (await compilerLlvmLibraries(sdk, sdkPlatform('windows_x86_64'))).map(
    (row) => row.file,
  );
  const cxx = path.join(mingw, 'x86_64-w64-mingw32/lib');
  // The compiler driver searches the SDK's MinGW lib directory before user link options.
  const cxxImportLibraries = await Promise.all(
    WINDOWS_CXX_RUNTIME_DLLS.map((dll) => windowsCxxImportLibrary(cxx, dll)),
  );
  const disableMimalloc = process.env.CJCJ_DISABLE_MIMALLOC === '1';
  const mimallocLib = disableMimalloc ? null : await windowsMimallocImportLib(sdk);
  const winMimallocShim = path.join(source, 'runtime_shim/cjc_mimalloc_win_shim.o');
  const useWindowsMimalloc = Boolean(mimallocLib && sync.existsSync(winMimallocShim));
  const old = '${CANGJIE_HOME}/third_party/llvm/lib/libLLVM-15.so';
  let temp;
  if (deterministic) {
    temp = path.join(source, '.native-link');
    rmrf(temp);
    await fs.mkdir(temp, { recursive: true });
  } else {
    temp = await fs.mkdtemp(path.join(source, 'native-link-'));
  }
  try {
    for (const member of await fs.readdir(packages, { withFileTypes: true })) {
      if (!member.isDirectory()) continue;
      const rel = 'packages/' + member.name + '/cjpm.toml';
      const file = path.join(source, rel);
      const before = await fs.readFile(file, 'utf8').catch((error) => {
        if (error.code !== 'ENOENT') throw error;
        return '';
      });
      if (!before.includes(old)) continue;
      const rsp = path.join(temp, member.name + '.rsp');
      const selected = windowsValue(before, old);
      if (!selected) throw Error('WINDOWS_LINK_INPUT ' + rel);
      const after =
        before.slice(0, selected.row.start) +
        (() => {
          const { prefix } = selected.row;
          const value = selected.value;
          const extra =
            rel === 'packages/cjc/cjpm.toml' && useWindowsMimalloc
              ? [
                  winMimallocShim,
                  mimallocLib,
                  '--wrap=malloc',
                  '--wrap=calloc',
                  '--wrap=realloc',
                  '--wrap=free',
                  '--wrap=_heapmin',
                ]
              : [];
          const rewriteLinkArg = (arg) => {
            if (arg === old) return libraries;
            if (arg === '-lstdc++') return cxxImportLibraries;
            if (arg === '--export-dynamic') return ['--stack=0x4000000'];
            if (arg.startsWith('runtime_shim/')) return [path.join(source, arg)];
            return [arg];
          };
          const args = [...value.split(/\s+/).flatMap(rewriteLinkArg), ...extra];
          if (args.some((arg) => /["\r\n]/.test(arg))) throw Error('WINDOWS_LINK_ARGUMENT ' + rel);
          changes[rel] = { args, rsp: path.relative(source, rsp).split(path.sep).join('/') };
          return prefix + JSON.stringify('@' + changes[rel].rsp);
        })() +
        before.slice(selected.row.end);
      if (
        linkOptionLines(after)
          .find((row) => row.section === 'package')
          ?.value.includes(old) ||
        !changes[rel]
      )
        throw Error('WINDOWS_LINK_INPUT ' + rel);
      await fs.writeFile(
        rsp,
        changes[rel].args.map((arg) => '"' + arg.replaceAll('\\', '/') + '"').join('\n') + '\n',
      );
      saved.push([file, before]);
      await fs.writeFile(file, after);
    }
    if (!changes['packages/cjc/cjpm.toml']) throw Error('WINDOWS_COMPILER_LINK_INPUT');
    await build();
    return changes;
  } finally {
    for (const [file, before] of saved) await fs.writeFile(file, before);
    await fs.rm(temp, { recursive: true, force: true });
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

async function compilerLlvmLibraries(sdk, platform) {
  return Promise.all(
    [platform.llvmLibrary, platform.llvmFoundationLibrary].filter(Boolean).map(async (name) => {
      const relative = 'third_party/llvm/' + platform.llvmDirectory + '/' + name;
      return { relative, file: await fs.realpath(path.join(sdk, relative)) };
    }),
  );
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

const WINDOWS_STAGE0_FORWARDER = `#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wchar.h>
int wmain(void) {
  wchar_t target[32768];
  DWORD n = GetModuleFileNameW(NULL, target, 32768);
  if (!n || n >= 32768) return 126;
  wchar_t *slash = wcsrchr(target, L'\\\\');
  if (!slash) return 126;
  const wchar_t sub[] = L"cjc-stage0.exe";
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

export function buildWindowsStage0Forwarder(dest, mingw) {
  if (!mingw)
    throw Error('CJCJ_WINDOWS_TOOLCHAIN or MINGW_PATH is required for Windows stage0 forwarder');
  const cc = path.join(
    mingw,
    process.platform === 'win32' ? 'bin/clang.exe' : 'bin/x86_64-w64-mingw32-clang',
  );
  const tmpSrc = dest + '.stage0-forwarder.c';
  const object = dest + '.stage0-forwarder.o';
  const env = shimCompileEnvironment(process.env, process.platform);
  const launcher = env.CMAKE_C_COMPILER_LAUNCHER;
  sync.writeFileSync(tmpSrc, WINDOWS_STAGE0_FORWARDER);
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
