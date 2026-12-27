import fs from 'node:fs';
import path from 'node:path';
import { ensureDir, runCapture } from '../common.mjs';

const triple = 'x86_64-w64-mingw32';

const tools = {
  cc: triple + '-clang', cxx: triple + '-clang++', ar: 'llvm-ar', ranlib: 'llvm-ranlib',
  nm: 'llvm-nm', strip: 'llvm-strip', objcopy: 'llvm-objcopy', readobj: 'llvm-readobj',
  windres: triple + '-windres',
};

/** Absolute tools and target sysroot of a Linux-hosted llvm-mingw. */
export function windowsCrossConfig(mingwDir) {
  if (!mingwDir)
    throw Error(
      'Missing llvm-mingw. Pass --windows-toolchain, set CJCJ_WINDOWS_TOOLCHAIN, ' +
        'or run node build/setup.mjs windows-cross-toolchain first',
    );
  const mingw = path.resolve(mingwDir);
  const bin = path.join(mingw, 'bin');
  const sysroot = path.join(mingw, triple);
  const config = { mingw, bin, sysroot, triple };
  for (const [key, name] of Object.entries(tools)) config[key] = path.join(bin, name);
  const missing = [sysroot, ...Object.keys(tools).map((key) => config[key])]
    .filter((file) => !fs.existsSync(file));
  if (missing.length) throw Error('Incomplete llvm-mingw toolchain, missing: ' + missing.join(', '));
  return config;
}

// llvm-mingw also ships plain `clang`. Setup puts its bin directory first on PATH, but host
// tools (flatc, tablegen) need the host clang, so move that directory to the end. The compiler's
// CMake files also run bare x86_64-w64-mingw32-gcc: put those names alone in front, or a
// distribution's GNU MinGW would answer. They are scripts because llvm-mingw's own wrappers
// look for clang beside the path they were called by.
export function windowsCrossPath({ bin }, work, searchPath = '') {
  const targetBin = path.join(work, 'windows-tools-bin');
  fs.rmSync(targetBin, { recursive: true, force: true });
  ensureDir(targetBin);
  for (const name of fs.readdirSync(bin).filter((entry) => entry.startsWith(triple + '-')))
    fs.writeFileSync(path.join(targetBin, name),
      `#!/bin/sh\nexec "${path.join(bin, name)}" "$@"\n`, { mode: 0o755 });
  const own = new Set([bin, fs.realpathSync(bin)]);
  const others = searchPath.split(path.delimiter)
    .filter((dir) => dir && !own.has(path.resolve(dir)));
  return [targetBin, ...others, bin].join(path.delimiter);
}

// Leave the compiler executable unwrapped so the CMake sccache launchers see real clang.
export function windowsCrossToolchain(config, compilerToolchain) {
  const { cc, cxx, sysroot } = config;
  const lines = [
    'set(CMAKE_SYSTEM_NAME Windows)',
    'set(CMAKE_SYSTEM_PROCESSOR x86_64)',
    `set(CMAKE_FIND_ROOT_PATH "${sysroot}")`,
    // The host's /usr libraries must never satisfy a Windows target lookup.
    'set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)',
    'set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)',
    'set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)',
    'set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)',
  ];
  for (const [lang, tool] of Object.entries({ C: cc, CXX: cxx, ASM: cc }))
    lines.push(
      `set(CMAKE_${lang}_COMPILER "${tool}")`,
      `set(CMAKE_${lang}_COMPILER_TARGET ${config.triple})`,
    );
  for (const [name, tool] of Object.entries({
    AR: config.ar, RANLIB: config.ranlib, NM: config.nm, STRIP: config.strip,
    OBJCOPY: config.objcopy, RC_COMPILER: config.windres,
  }))
    lines.push(`set(CMAKE_${name} "${tool}" CACHE FILEPATH "" FORCE)`);
  if (compilerToolchain)
    // The compiler's -Werror/-Weffc++ policy must not reach LLVM, LLDB, libxml2,
    // flatbuffers or llvm_passes, which configure through this same file.
    lines.push('if(CANGJIE_BUILD_CJC)', `  include("${compilerToolchain}")`, 'endif()');
  return lines.join('\n') + '\n';
}

const forbiddenImport = /^(?:libc\+\+|libunwind|libwinpthread[^/\\]*)\.dll$/i;

/** Check a cross-built runtime from its headers; Linux cannot load the DLL. */
export function verifyWindowsRuntime(
  dllPath, config, { symbol = 'CJ_MCC_HandleReturnSafepoint', requiredExports = [], capture = runCapture } = {},
) {
  const info = capture(config.readobj, ['--file-headers', '--coff-exports', '--coff-imports', dllPath]);
  if (!/^\s*Machine: IMAGE_FILE_MACHINE_AMD64\b/m.test(info) || !/^\s*Magic: 0x20B\b/m.test(info))
    throw Error('Windows runtime is not PE32+ AMD64: ' + dllPath);
  const names = (block) => [...info.matchAll(new RegExp(`^${block} \\{\\r?\\n\\s*Name: (.*?)\\r?$`, 'gm'))]
    .map((match) => match[1]);
  const exported = [...info.matchAll(/^Export \{\r?\n[^}]*?^\s*Name: (.*?)\r?$/gm)].map((match) => match[1]);
  for (const name of new Set([symbol, ...requiredExports]))
    if (!exported.includes(name)) throw Error(`Windows runtime does not export ${name}: ${dllPath}`);
  const imports = [...names('Import'), ...names('DelayImport')];
  if (!imports.length) throw Error('No DLL imports found in ' + dllPath);
  const dynamic = imports.filter((name) => forbiddenImport.test(name));
  if (dynamic.length)
    throw Error(`Windows runtime must link its C++ runtime statically, but imports ${dynamic.join(', ')}: ${dllPath}`);
}

function* symlinks(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isSymbolicLink()) yield file;
    else if (entry.isDirectory()) yield* symlinks(file);
  }
}

/**
 * Replace every symlink below `root` with a copy of its target. LLVM and LLDB create links on a
 * Unix build host, but a Windows SDK archive cannot carry them. A relative link may dangle after
 * the package was copied, so then look for the target's name in `searchDirs`.
 */
export function materializeSymlinks(root, searchDirs = []) {
  const links = [...symlinks(root)];
  // Resolve all targets first: a link may point at another link.
  const copies = links.map((link) => {
    const target = fs.readlinkSync(link);
    const found = [path.resolve(path.dirname(link), target),
      ...searchDirs.map((dir) => path.join(dir, path.basename(target)))]
      .find((file) => fs.existsSync(file));
    if (!found) throw Error(`Missing target of symlink ${link} -> ${target}`);
    return [link, fs.realpathSync(found)];
  });
  for (const [link, source] of copies) {
    const staged = link + '.materialized';
    fs.cpSync(source, staged, { recursive: true, dereference: true });
    fs.rmSync(link);
    fs.renameSync(staged, link);
  }
  const [left] = symlinks(root);
  if (left) throw Error('Symlink left in Windows output: ' + left);
  return links;
}
