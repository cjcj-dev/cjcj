#!/usr/bin/env node
import fs from 'node:fs/promises';
import sync from 'node:fs';
import path from 'node:path';
import {
  repo,
  compilerStageBudget,
  darwinX64OnArm,
  winX64OnLinux,
  withDarwinWorkSdk,
  overlayDarwinStdTuple,
  checkDarwinX64,
  parseCliArgs,
  sdkPlatform,
  shimCompileEnvironment,
  shimCxx,
  cleanSdkEnvironment,
  ensureDir,
  copyTree,
  rmrf,
  run,
  runCapture,
  main,
} from './common.mjs';
export const HOST_TRIPLES = Object.freeze({
  linux_x86_64: 'x86_64-unknown-linux-gnu',
  linux_aarch64: 'aarch64-unknown-linux-gnu',
  darwin_x86_64: 'x86_64-apple-darwin',
  darwin_aarch64: 'aarch64-apple-darwin',
  windows_x86_64: 'x86_64-w64-mingw32',
});
const LINK = /^(\s*link-option\s*=\s*)"([^"\r\n]*)"/;
export function linkOptionLines(text) {
  const rows = [];
  let section = '';
  let offset = 0;
  for (const line of text.split('\n')) {
    const header = /^\s*\[([^\]]+)\]\s*$/.exec(line);
    if (header) section = header[1].trim();
    const match = LINK.exec(line);
    if (match)
      rows.push({
        section,
        start: offset,
        end: offset + match[0].length,
        prefix: match[1],
        value: match[2],
      });
    offset += line.length + 1;
  }
  return rows;
}
export function effectiveSections(platform) {
  const triple = HOST_TRIPLES[platform];
  if (!triple) throw new Error('CJC_LINK_PLATFORM ' + platform);
  return ['package', 'target.' + triple];
}
export function effectiveLinkOptions(text, platform) {
  const wanted = effectiveSections(platform);
  return linkOptionLines(text)
    .filter((row) => wanted.includes(row.section))
    .flatMap((row) => row.value.split(/\s+/).filter(Boolean));
}
// Rewrite the effective link-option lines for platform; others stay verbatim.
export function rewriteEffectiveLinkOptions(text, platform, rewrite) {
  const wanted = effectiveSections(platform);
  let result = '';
  let last = 0;
  for (const row of linkOptionLines(text)) {
    if (!wanted.includes(row.section)) continue;
    result +=
      text.slice(last, row.start) + row.prefix + JSON.stringify(rewrite(row.value, row.section));
    last = row.end;
  }
  return result + text.slice(last);
}

const backendObject = 'runtime_shim/cjc_llvm_backend.o';
const H1_ELF_LLVM = '${CANGJIE_HOME}/third_party/llvm/lib/libLLVM-15.so';
function h1DarwinFromElf(token, { link, nativeDirectory, count }) {
  if (token === '--export-dynamic') return ['-export_dynamic'];
  if (token === '-lstdc++') return ['-lc++'];
  if (token === H1_ELF_LLVM) {
    count();
    return ['-headerpad_max_install_names', link, '-rpath', nativeDirectory];
  }
  if (token.startsWith('--wrap=') || token.startsWith('-Wl,') || /\.so(\.|$)/.test(token))
    throw Error('H1_PACKAGE_DARWIN_ELF_TOKEN ' + token);
  return [token];
}
export function h1PackageLinkOptions(
  text,
  { platform, source, linkFile, llvmLibraryFile, hostRuntimeSupportsConfigV1 },
) {
  const native = sdkPlatform(platform);
  const hostDirectory = '${CANGJIE_HOME}/third_party/llvm/' + native.llvmDirectory;
  const hostLibrary = hostDirectory + '/' + native.llvmLibrary;
  const nativeDirectory = path.dirname(llvmLibraryFile);
  if (!path.isAbsolute(nativeDirectory) || /\s/.test(nativeDirectory))
    throw Error('H1_PACKAGE_LLVM_DIRECTORY ' + nativeDirectory);
  const darwin = native.os === 'darwin';
  const link = path.relative(source, linkFile);
  const fromElf =
    darwin &&
    !linkOptionLines(text).some((row) => row.section === 'target.' + HOST_TRIPLES[platform]);
  let llvmInputs = 0;
  const count = () => {
    llvmInputs++;
  };
  const result = rewriteEffectiveLinkOptions(text, platform, (value) =>
    value
      .split(/\s+/)
      .filter(
        (token) =>
          hostRuntimeSupportsConfigV1 || token !== '--wrap=CJ_MRT_CjRuntimeInitWithConfigV1',
      )
      .flatMap((token) => {
        if (fromElf) return h1DarwinFromElf(token, { link, nativeDirectory, count });
        if (token === hostLibrary) {
          count();
          return [link];
        }
        return [token === hostDirectory ? nativeDirectory : token];
      })
      .join(' '),
  );
  if (llvmInputs !== 1) throw Error('H1_PACKAGE_LLVM_LINK_INPUT');
  const effective = effectiveLinkOptions(result, platform);
  if (effective.some((token) => token.includes('${CANGJIE_HOME}/third_party/llvm')))
    throw Error('H1_PACKAGE_HOST_LLVM_REFERENCE');
  // Either Darwin shape: nothing of the ELF link survives into ld64.
  if (
    darwin &&
    effective.some(
      (token) =>
        token === '--export-dynamic' || token === '-lstdc++' || token.includes('libLLVM-15.so'),
    )
  )
    throw Error('H1_PACKAGE_DARWIN_ELF_REFERENCE');
  // Either Darwin shape links exactly the Mach-O contract (DARWIN_CJC_LINK with
  // N's library and directory; the fixed H1 source also links its own runtime
  // configuration object). Any other token fails closed, whichever shape.
  if (darwin) {
    const expected = [
      'runtime_shim/cjselfhost_llvmshim.o',
      '-headerpad_max_install_names',
      '-export_dynamic',
      link,
      '-lc++',
      '-rpath',
      nativeDirectory,
      ...(fromElf ? ['runtime_shim/cjc_runtime_config.o'] : ['runtime_shim/cjc_mimalloc.o']),
    ];
    if (effectiveLinkOptions(text, platform).includes(backendObject)) expected.push(backendObject);
    const sorted = (tokens) => [...tokens].sort().join('\n');
    if (sorted(effective) !== sorted(expected))
      throw Error(
        'H1_PACKAGE_DARWIN_LINK_SET ' +
          effective.filter((token) => !expected.includes(token)).join(' '),
      );
  }
  return result;
}
// H1's own heap-default object is a link input only where the effective
// package link (or the workspace link) names it: the Linux sections of later
// sources. A source without runtime_shim/cjc_heap_defaults.c (FIXED_INPUTS.h1)
// whose manifests do not name the object skips that compile; a manifest that
// names the object while its source is absent fails closed.
export const H1_HEAP_DEFAULTS_OBJECT = 'runtime_shim/cjc_heap_defaults.o';
export function h1HeapDefaultsBuild({ workspaceText, packageText, platform, sourcePresent }) {
  const named =
    effectiveLinkOptions(packageText, platform).includes(H1_HEAP_DEFAULTS_OBJECT) ||
    linkOptionLines(workspaceText).some((row) =>
      row.value.split(/\s+/).includes(H1_HEAP_DEFAULTS_OBJECT),
    );
  if (named && !sourcePresent)
    throw Error('H1_HEAP_DEFAULTS_SOURCE_MISSING runtime_shim/cjc_heap_defaults.c');
  return named;
}
export const H1_MIMALLOC_OBJECT = 'runtime_shim/cjc_mimalloc.o';
export function h1MimallocBuild({ workspaceText, packageText, platform, sourcePresent }) {
  const named =
    effectiveLinkOptions(packageText, platform).includes(H1_MIMALLOC_OBJECT) ||
    linkOptionLines(workspaceText).some((row) =>
      row.value.split(/\s+/).includes(H1_MIMALLOC_OBJECT),
    );
  if (named && !sourcePresent)
    throw Error('H1_MIMALLOC_SOURCE_MISSING runtime_shim/cjc_mimalloc.c');
  return named;
}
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
async function windowsMimallocImportLib(sdk) {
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
const WINDOWS_CXX_RUNTIME_DLLS = ['libc++.dll', 'libunwind.dll'];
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
          const args = [
            ...value
              .split(/\s+/)
              .flatMap((arg) =>
                arg === old
                  ? libraries
                  : arg === '-lstdc++'
                    ? cxxImportLibraries
                    : arg === '--export-dynamic'
                      ? ['--stack=0x4000000']
                      : arg.startsWith('runtime_shim/')
                        ? [path.join(source, arg)]
                        : [arg],
              ),
            ...extra,
          ];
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
const VERSION_LINE = /^public let CANGJIE_VERSION: String = "([^"\n]*)"$/gm;
const SEMVER = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/;

export const VERSION_SOURCE = 'packages/basic/src/Version.cj';
// The one injection rule, shared by the build step and the job handoff (which
// transports only the version value and re-derives the file on restore).
export function applyCangjieVersion(source, version, label = VERSION_SOURCE) {
  if (!SEMVER.test(version)) throw new Error(`SOURCE_SDK_VERSION is not SemVer: ${version}`);
  const matches = [...source.matchAll(VERSION_LINE)];
  if (matches.length !== 1) {
    throw new Error(
      `expected exactly one CANGJIE_VERSION definition in ${label}, found ${matches.length}`,
    );
  }
  return source.replace(VERSION_LINE, `public let CANGJIE_VERSION: String = "${version}"`);
}
export function injectedCangjieVersion(source) {
  const matches = [...source.matchAll(VERSION_LINE)];
  return matches.length === 1 ? matches[0][1] : null;
}
export async function injectVersion(repoRoot, version) {
  const versionFile = path.join(repoRoot, VERSION_SOURCE);
  const source = await fs.readFile(versionFile, 'utf8');
  const updated = applyCangjieVersion(source, version, versionFile);
  await fs.writeFile(versionFile, updated);
  console.log(`Injected selfhost CANGJIE_VERSION=${version} into ${versionFile}`);
}
export function withSeedOptimization(config) {
  return config.replace(/^(\s*compile-option\s*=\s*")-O2(?=[\s"])/m, '$1-O1');
}

// Upstream stdlib/cmake/modules/AddCangjieSource.cmake:125-136:
// Release trims the source root; debug builds retain source locations.
export async function prepareTrimpath(sourceRoot, { debug = false } = {}) {
  const root = path.resolve(sourceRoot);
  const file = path.join(root, 'cjpm.toml');
  const text = await fs.readFile(file, 'utf8');
  const result = text.replace(
    /^(\s*compile-option\s*=\s*)("(?:[^"\\]|\\.)*")(.*)$/m,
    (_, prefix, encoded, suffix) => {
      const options = JSON.parse(encoded);
      const tokens = options.match(/"(?:[^"\\]|\\.)*"|'[^']*'|[^\s]+/g) || [];
      const clean = [];
      for (let i = 0; i < tokens.length; ++i) {
        if (tokens[i] === '--trimpath') {
          ++i;
          continue;
        }
        if (tokens[i].startsWith('--trimpath=')) continue;
        clean.push(tokens[i]);
      }
      if (!debug && !clean.includes('-g') && !clean.includes('--coverage')) {
        clean.push('--trimpath', JSON.stringify(root.replaceAll('\\', '/')));
      }
      return prefix + JSON.stringify(clean.join(' ')) + suffix;
    },
  );
  await fs.writeFile(file, result);
}

export function wireAttributeHeader(source) {
  const body = /public func AttributeIndex\(attr: Attribute\): Int64 \{([\s\S]*?)\n\}/.exec(
    source,
  )?.[1];
  if (!body) throw Error('missing CHIR AttributeIndex definition');
  const arms = [...body.matchAll(/case Attribute\.(\w+) => (\d+)\s*$/gm)];
  if (!arms.length || arms.length !== (body.match(/\bcase\b/g) || []).length)
    throw Error('unsupported CHIR AttributeIndex definition');
  const wire = arms
    .map(([, name, bit]) => ({ name, bit: Number(bit) }))
    .filter((row) => row.bit < 64)
    .sort((left, right) => left.bit - right.bit);
  if (!wire.length || wire.some((row, index) => row.bit !== index))
    throw Error('noncontiguous CHIR wire attribute bits');
  return (
    '#pragma once\n#include <cstdint>\n\nnamespace Cangjie::CHIR {\n' +
    'enum class Attribute {\n' +
    wire.map((row) => '    ' + row.name + ',\n').join('') +
    '    ATTR_END\n};\nconstexpr std::uint64_t ATTR_SIZE = 64;\n}\n'
  );
}

export async function resolveProductBinary(binDir, phase = 'product', { windows = false } = {}) {
  const names = windows
    ? [...['cjc', 'cjc@cjcj', 'cjcj::cjc'].map((name) => `${name}.exe`), 'cjcj.exe']
    : ['cjc', 'cjc@cjcj', 'cjcj::cjc'];
  const found = [];
  for (const name of names) {
    const candidate = path.join(binDir, name);
    if (sync.existsSync(candidate)) found.push(candidate);
  }
  if (found.length === 1) return found[0];

  let listing;
  try {
    listing = (await fs.readdir(binDir)).sort();
  } catch (error) {
    listing = `<${binDir} unreadable: ${error.code || error.message}>`;
  }
  if (found.length === 0) {
    throw new Error(
      `${phase}: none of ${names.join(', ')} exist in ${binDir}.\n` +
        `${binDir} contains: ${JSON.stringify(listing)}`,
    );
  }
  throw new Error(
    `${phase}: expected exactly one of ${names.join(', ')} in ${binDir}, found ${found.length}: ` +
      `${JSON.stringify(found.map((file) => path.basename(file)))}`,
  );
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

export function copyHost(host, out, platform) {
  const owned = ['cjdb', 'chir-dis', 'LSPMacroServer'].map((name) => name + platform.exe);
  if (platform.os === 'win32')
    owned.push(
      platform.llvmLibrary,
      platform.llvmFoundationLibrary,
      'libmimalloc.dll',
      'libLTO.dll',
      'libclang.dll',
      'libclang-cpp.dll',
      'liblldb.dll',
      'libxml2.dll',
      'libcangjie-frontend.dll',
      'libcangjie-lsp.dll',
    );
  const skip = new Set([
    'bin/cjc' + platform.exe,
    'bin/cjc-frontend' + platform.exe,
    'tools/lib',
    'schema',
    'third_party/python',
    'third_party/llvm',
    'third_party/flatbuffers',
    ...owned.map((name) => 'tools/bin/' + name),
  ]);
  copyTree(host, out, {
    filter: (file) => !skip.has(path.relative(host, file).split(path.sep).join('/')),
  });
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
function isDirectory(dir) {
  try {
    return sync.statSync(dir).isDirectory();
  } catch {
    return false;
  }
}
function isFile(file) {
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

function windowsCxxRuntimeDll(native, mingw, dll) {
  const nativeFile = path.join(native, 'bin', dll);
  if (isFile(nativeFile)) return nativeFile;
  const toolchainFile = mingw && path.join(mingw, 'x86_64-w64-mingw32/bin', dll);
  if (toolchainFile && isFile(toolchainFile)) return toolchainFile;
  throw Error(
    'Missing Windows C++ runtime DLL: ' + [nativeFile, toolchainFile].filter(Boolean).join(' or '),
  );
}

function installNative(native, out, platform, mingw) {
  for (const rel of [
    'third_party/llvm',
    'third_party/python',
    'third_party/flatbuffers',
    'tools',
    'include',
    'lib',
    'schema',
  ])
    if (sync.existsSync(native + '/' + rel)) copyTree(native + '/' + rel, out + '/' + rel);
  if (sync.existsSync(native + '/libcangjie-ast-support.a'))
    copyTree(
      native + '/libcangjie-ast-support.a',
      out + '/lib/' + platform.tuple + '/libcangjie-ast-support.a',
    );
  if (platform.os === 'win32') {
    for (const dll of WINDOWS_CXX_RUNTIME_DLLS)
      copyTree(windowsCxxRuntimeDll(native, mingw, dll), path.join(out, 'bin', dll));
    if (isDirectory(path.join(native, 'third_party/mingw')))
      copyTree(path.join(native, 'third_party/mingw'), path.join(out, 'third_party/mingw'));
  }
}

function stripRpathPairs(tokens) {
  const out = [];
  for (let i = 0; i < tokens.length; i++) {
    if (tokens[i] === '-rpath' && i + 1 < tokens.length) {
      i++;
      continue;
    }
    out.push(tokens[i]);
  }
  return out;
}
function stripLinuxRpathTokens(tokens) {
  return stripRpathPairs(tokens).filter((token) => token !== '--disable-new-dtags');
}
function rewriteSinglePlatformLinkOption(text, platform, update) {
  const triple = HOST_TRIPLES[platform];
  if (!triple) throw Error('CJC_LINK_PLATFORM ' + platform);
  const targetSection = 'target.' + triple;
  const rows = linkOptionLines(text);
  const section = rows.some((row) => row.section === targetSection)
    ? targetSection
    : rows.some((row) => row.section === 'package')
      ? 'package'
      : null;
  if (!section) {
    return (
      text.replace(/\n*$/, '\n') +
      `[${targetSection}]\n  link-option = ${JSON.stringify(update(''))}\n`
    );
  }
  let result = '';
  let last = 0;
  for (const row of rows) {
    if (row.section !== section) continue;
    result += text.slice(last, row.start) + row.prefix + JSON.stringify(update(row.value));
    last = row.end;
  }
  return result + text.slice(last);
}
export async function withUnixCompilerRpath(
  source,
  pkgPath,
  platform,
  hostPlatform,
  { seed = false, host, native, darwinSdk = null },
  build,
) {
  const before = await fs.readFile(pkgPath, 'utf8');
  let temp = null;
  try {
    if (hostPlatform.os === 'linux') {
      const rpath = seed
        ? path.join(host, 'runtime/lib', hostPlatform.tuple) +
          ':' +
          path.join(native, 'third_party/llvm/lib')
        : '$ORIGIN/../runtime/lib/' + hostPlatform.tuple + ':$ORIGIN/../third_party/llvm/lib';
      if (/["\\\r\n]/.test(rpath)) throw Error('LINUX_RPATH_ARGUMENT ' + rpath);
      temp = path.join(source, '.native-link');
      rmrf(temp);
      await fs.mkdir(temp, { recursive: true });
      await fs.writeFile(
        path.join(temp, 'linux-rpath.rsp'),
        '--disable-new-dtags\n-rpath\n"' + rpath + '"\n',
      );
      const rspRef = '@.native-link/linux-rpath.rsp';
      // Ensure link-option never starts with '@' so cjc forwards it to the linker
      // instead of parsing it as a compiler response file. Strip any pre-existing
      // Linux -rpath/--disable-new-dtags so installed bin/cjc only carries the
      // relocatable $ORIGIN rpath from linux-rpath.rsp.
      const after = rewriteSinglePlatformLinkOption(before, platform, (value) => {
        const trimmed = stripLinuxRpathTokens(value.split(/\s+/).filter(Boolean)).join(' ');
        if (!trimmed) return '--export-dynamic ' + rspRef;
        return trimmed.startsWith('@')
          ? '--export-dynamic ' + trimmed + ' ' + rspRef
          : trimmed + ' ' + rspRef;
      });
      await fs.writeFile(pkgPath, after);
    } else if (hostPlatform.os === 'darwin') {
      const desired = seed
        ? [
            path.join(host, 'runtime/lib', hostPlatform.tuple),
            path.join(native, 'third_party/llvm/lib'),
          ]
        : [
            '@executable_path/../runtime/lib/' + hostPlatform.tuple,
            '@executable_path/../third_party/llvm/lib',
          ];
      if (desired.some((entry) => /[\s"\r\n]/.test(entry)))
        throw Error('DARWIN_RPATH_ARGUMENT ' + desired.join(' '));
      const oldLlvm = '${CANGJIE_HOME}/third_party/llvm/lib/libLLVM.dylib';
      const newLlvm = path.join(native, 'third_party/llvm/lib/libLLVM.dylib');
      if (!seed && darwinSdk) {
        if (!effectiveLinkOptions(before, platform).includes(oldLlvm))
          throw Error('missing Darwin LLVM link input');
        if (/[\s"\r\n]/.test(newLlvm)) throw Error('DARWIN_LLVM_ARGUMENT ' + newLlvm);
      }
      const rpathArgs = desired.flatMap((dir) => ['-rpath', dir]);
      const rewritten = rewriteEffectiveLinkOptions(before, platform, (value) =>
        stripRpathPairs(value.split(/\s+/).filter(Boolean))
          .map((token) => (!seed && darwinSdk && token === oldLlvm ? newLlvm : token))
          .join(' '),
      );
      const after = rewriteSinglePlatformLinkOption(rewritten, platform, (value) => {
        const tokens = value.split(/\s+/).filter(Boolean);
        return [...tokens, ...rpathArgs].join(' ');
      });
      await fs.writeFile(pkgPath, after);
    }
    return await build();
  } finally {
    await fs.writeFile(pkgPath, before);
    if (temp) await fs.rm(temp, { recursive: true, force: true });
  }
}

function copyWindowsHostRuntimeDlls(host, destBin, platform) {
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

function buildWindowsStage0Forwarder(dest, mingw) {
  if (!mingw)
    throw Error('CJCJ_WINDOWS_TOOLCHAIN or MINGW_PATH is required for Windows stage0 forwarder');
  const cc = path.join(
    mingw,
    process.platform === 'win32' ? 'bin/clang.exe' : 'bin/x86_64-w64-mingw32-clang',
  );
  const tmpSrc = dest + '.stage0-forwarder.c';
  sync.writeFileSync(tmpSrc, WINDOWS_STAGE0_FORWARDER);
  try {
    run(cc, ['-municode', '-O2', '-static', tmpSrc, '-o', dest], {
      env: shimCompileEnvironment(process.env, process.platform),
    });
  } finally {
    rmrf(tmpSrc);
  }
}

export function installCompilerBinaries(
  out,
  product,
  platform,
  { seed = false, host, mingw } = {},
) {
  const binDir = path.join(out, 'bin');
  const toolsBin = path.join(out, 'tools/bin');
  ensureDir(binDir);
  ensureDir(toolsBin);
  const cjc = path.join(binDir, 'cjc' + platform.exe);
  const stage0Image = path.join(binDir, 'cjc-stage0' + platform.exe);
  rmrf(cjc);
  rmrf(stage0Image);
  // Official H's CMC runtime (1.3.0-alpha.20261124001016) unconditionally marks
  // any mapped image named "cjc" / "cjc.exe" as FrameType::RUNTIME (unmanaged),
  // skipping GC root scanning and EH unwinding on stage0's managed frames.
  // Keep stage0's image under "cjc-stage0" (never shipped in stage2/stage3/SDK).
  const realImage = seed ? stage0Image : cjc;
  copyTree(product, realImage);
  if (platform.os === 'win32') {
    const keep = new Set(WINDOWS_CXX_RUNTIME_DLLS.map((name) => name.toLowerCase()));
    for (const name of sync.readdirSync(binDir)) {
      if (/\.dll$/i.test(name) && !keep.has(name.toLowerCase())) rmrf(path.join(binDir, name));
    }
    if (seed) {
      copyWindowsHostRuntimeDlls(host, binDir, platform);
      buildWindowsStage0Forwarder(cjc, mingw);
    }
  } else if (seed) {
    sync.symlinkSync('cjc-stage0', cjc);
  }
  const frontend = path.join(binDir, 'cjc-frontend' + platform.exe);
  const chirDis = path.join(toolsBin, 'chir-dis' + platform.exe);
  rmrf(frontend);
  rmrf(chirDis);
  if (platform.os === 'win32') {
    copyTree(realImage, frontend);
    copyTree(realImage, chirDis);
  } else {
    const targetName = seed ? 'cjc-stage0' : 'cjc';
    sync.symlinkSync(targetName, frontend);
    sync.symlinkSync('../../bin/' + targetName, chirDis);
  }
}

export function startStage(
  parent,
  host,
  native,
  std,
  out,
  platform,
  { winToolchain = process.env.CJCJ_WINDOWS_TOOLCHAIN || process.env.MINGW_PATH } = {},
) {
  const toolchain = typeof winToolchain === 'string' ? winToolchain.trim() : '';
  installNative(native, out, platform, toolchain);
  if (platform.os === 'win32') {
    const target = path.join(out, 'third_party/mingw');
    if (!isDirectory(target)) {
      const mingw = [host, parent]
        .map((root) => path.join(root, 'third_party/mingw'))
        .find(isDirectory);
      if (mingw) copyTree(mingw, target);
      else if (!toolchain)
        throw Error(
          'missing Windows MinGW sysroot (third_party/mingw) in native, host, or parent SDK',
        );
    }
    const targetLib = path.join(target, 'lib');
    if (toolchain) stageWindowsMingwLib(targetLib, toolchain);
    else
      for (const crt of WINDOWS_MINGW_CRT) {
        if (!isFile(path.join(targetLib, crt)))
          throw Error('missing Windows MinGW CRT object: third_party/mingw/lib/' + crt);
      }
  }
  copyTree(std, out); // fresh install of the selected std and R
  for (const legal of ['LICENSE', 'Open_Source_Software_Notice.docx'])
    copyTree(path.join(host, legal), path.join(out, legal));
  // Carry the preceding stage's compiler binaries into the new stage directory.
  // They are replaced by the newly built compiler after cjpm build completes.
  for (const rel of [
    'bin/cjc' + platform.exe,
    'bin/cjc-stage0' + platform.exe,
    'bin/cjc-frontend' + platform.exe,
    'tools/bin/chir-dis' + platform.exe,
  ]) {
    if (sync.lstatSync(path.join(parent, rel), { throwIfNoEntry: false })) {
      rmrf(path.join(out, rel));
      copyTree(path.join(parent, rel), path.join(out, rel));
    }
  }
  if (platform.os === 'win32' && isDirectory(path.join(parent, 'bin'))) {
    for (const name of sync.readdirSync(path.join(parent, 'bin'))) {
      if (/\.dll$/i.test(name) && isFile(path.join(parent, 'bin', name)))
        copyTree(path.join(parent, 'bin', name), path.join(out, 'bin', name));
    }
  }
}

export function cjpmBuildEnvironment(stage, env) {
  // Stage2 runs the stage0 compiler on the official CMC runtime.
  if (stage !== 'stage2') return env;
  return {
    ...env,
    cjRegionSize: env.cjRegionSize?.trim() || '2048KB',
    cjExemptionThreshold: env.cjExemptionThreshold?.trim() || '1.0',
    cjGarbageThreshold: env.cjGarbageThreshold?.trim() || '0.1',
  };
}

async function assemble(options) {
  const platform = sdkPlatform(options.platform);
  if (options.stage === 'stage3' && (darwinX64OnArm(platform) || winX64OnLinux(platform)))
    return withDarwinWorkSdk(
      path.resolve(options.sdk),
      path.resolve(options.out) + '.stage2-',
      (sdk) => assembleStage(options, sdk),
    );
  return assembleStage(options);
}
async function assembleStage(options, crossSdk) {
  const stagePlatform = sdkPlatform(options.platform);
  const platform = stagePlatform.platform;
  const seed = options.stage === 'stage0';
  const incremental = Boolean(options.incremental);
  if (!['stage0', 'stage2', 'stage3', 'installed'].includes(options.stage))
    throw Error('invalid compiler stage ' + options.stage);
  if (incremental && seed) throw Error('--incremental is not supported for stage0');
  const darwinSdk = crossSdk && darwinX64OnArm(stagePlatform) ? crossSdk : null;
  const winCrossSdk = crossSdk && winX64OnLinux(stagePlatform) ? crossSdk : null;
  const crossTarget = darwinSdk || winCrossSdk ? HOST_TRIPLES[platform] : null;
  const host = path.resolve(options['host-sdk'] || options.sdk);
  const parent = path.resolve(options.sdk || host);
  const out = path.resolve(options.out);
  const source = path.resolve(options.source || repo);
  const native = path.resolve(options.stage === 'installed' ? parent : options.native);
  const target = path.resolve(options['target-dir'] || out + '.target');
  const release = path.join(target, ...(crossTarget ? [crossTarget] : []), 'release');
  const rebuild = options.stage === 'installed';
  const std = !seed && !rebuild ? path.resolve(options.std) : null;
  const sdk = crossSdk || (std ? out : parent);
  const hostPlatform = darwinSdk ? 'darwin-arm64' : winCrossSdk ? 'linux-x64' : platform;
  const hostExe = crossSdk ? '' : stagePlatform.exe;
  const budget = compilerStageBudget(options.stage, stagePlatform, options.jobs);
  if (
    [parent, host, native, std]
      .filter(Boolean)
      .some((input) => out === input || out.startsWith(input + path.sep))
  )
    throw Error('stage requires a separate output');
  if (sync.existsSync(out) && sync.readdirSync(out).length)
    throw Error('stage output must be empty: ' + out);
  const win = stagePlatform.os === 'win32';
  const mingw = process.env.CJCJ_WINDOWS_TOOLCHAIN || process.env.MINGW_PATH;
  if (darwinSdk) {
    overlayDarwinStdTuple(std, sdk, stagePlatform.tuple);
    copyTree(std + '/third_party/flatbuffers/modules', sdk + '/third_party/flatbuffers/modules');
    installNative(native, out, stagePlatform);
    copyTree(std, out);
    for (const file of ['LICENSE', 'Open_Source_Software_Notice.docx'])
      copyTree(parent + '/' + file, out + '/' + file);
  } else if (winCrossSdk) {
    if (!mingw)
      throw Error(
        'CJCJ_WINDOWS_TOOLCHAIN or MINGW_PATH is required for Linux->Windows stage3 cross-build',
      );
    overlayDarwinStdTuple(std, sdk, stagePlatform.tuple);
    copyTree(std + '/third_party/flatbuffers/modules', sdk + '/third_party/flatbuffers/modules');
    stageWindowsMingwLib(path.join(sdk, 'third_party/mingw/lib'), mingw);
    installNative(native, out, stagePlatform, mingw);
    const winBaseHost = options['windows-host'] ? path.resolve(options['windows-host']) : null;
    if (
      winBaseHost &&
      isDirectory(path.join(winBaseHost, 'third_party/mingw')) &&
      !isDirectory(path.join(out, 'third_party/mingw'))
    ) {
      copyTree(path.join(winBaseHost, 'third_party/mingw'), path.join(out, 'third_party/mingw'));
    }
    stageWindowsMingwLib(path.join(out, 'third_party/mingw/lib'), mingw);
    copyTree(std, out);
    const legalSrc = winBaseHost || parent;
    for (const file of ['LICENSE', 'Open_Source_Software_Notice.docx'])
      copyTree(legalSrc + '/' + file, out + '/' + file);
  } else if (std)
    startStage(parent, host, native, std, out, stagePlatform, { winToolchain: mingw });
  const commit = runCapture('git', ['-C', source, 'rev-parse', 'HEAD']).trim();
  const shim = 'third_party/llvm/fixed-llc/cjselfhost_llvmshim.o';
  const env = {
    ...cleanSdkEnvironment(seed ? host : sdk, hostPlatform),
    CJCJ_COMMIT: commit,
    cjHeapSize: budget.cjHeapSize,
    ...(darwinSdk ? { CJCJ_TARGET_ARCH: 'x86_64' } : {}),
    CJCJ_LLVM_INCLUDE_DIR: path.join(native, 'third_party/llvm/include'),
    CANGJIE_BUILD_JOBS: budget.jobs,
    CJCJ_LLVM_SHIM_O: path.join(native, shim),
    ...(winCrossSdk
      ? {
          CJCJ_TARGET_OS: 'win32',
          MINGW_PATH: mingw,
          CC: path.join(mingw, 'bin/x86_64-w64-mingw32-clang'),
          CXX: path.join(mingw, 'bin/x86_64-w64-mingw32-clang++'),
        }
      : win
        ? {
            MINGW_PATH: mingw,
            CC: path.join(mingw, 'bin/clang.exe'),
            CXX: path.join(mingw, 'bin/clang++.exe'),
          }
        : {}),
  };
  const files = [
    'cjpm.toml',
    'cjpm.lock',
    'packages/cjc/cjpm.toml',
    ...(!seed && options.version ? [VERSION_SOURCE] : []),
  ];
  const saved = await Promise.all(
    files.map(async (file) => [
      file,
      await fs.readFile(path.join(source, file)).catch((error) => {
        if (error.code !== 'ENOENT') throw error;
        return null;
      }),
    ]),
  );
  const manifest = path.join(source, 'cjpm.toml');
  const pkg = path.join(source, 'packages/cjc/cjpm.toml');
  // H1 links these fixed paths in the checkout. Move existing objects aside so
  // even a failed compiler cannot overwrite objects belonging to the caller.
  const shimDir = path.join(source, 'runtime_shim');
  const backup = seed ? await fs.mkdtemp(path.join(shimDir, '.stage0-')) : null;
  const objects = [];
  let link;
  try {
    if (seed) {
      for (const name of [
        'cjselfhost_llvmshim.o',
        'cjc_llvm_backend.o',
        'cjc_runtime_config.o',
        'cjc_heap_defaults.o',
        'cjc_mimalloc.o',
        'cjc_mimalloc_win_shim.o',
      ]) {
        const file = path.join(shimDir, name);
        const prior = path.join(backup, name);
        try {
          await fs.rename(file, prior);
          objects.push([file, prior]);
        } catch (error) {
          if (error.code !== 'ENOENT') throw error;
          objects.push([file, null]);
        }
      }
      const rootText = saved[0][1].toString();
      const pkgText = saved[2][1].toString();
      const so =
        host + '/runtime/lib/' + stagePlatform.tuple + '/libcangjie-runtime' + stagePlatform.shared;
      const supports =
        win ||
        runCapture('nm', [...(stagePlatform.os === 'linux' ? ['-D'] : ['-gU']), so]).includes(
          'CJ_MRT_CjRuntimeInitWithConfigV1',
        );
      if (!win) {
        const lib = path.join(
          native,
          'third_party/llvm',
          stagePlatform.llvmDirectory,
          stagePlatform.llvmLibrary,
        );
        const linkFile = path.join(source, 'runtime_shim', 'h1-' + stagePlatform.llvmLibrary);
        await fs.symlink(lib, linkFile);
        link = linkFile;
        await fs.writeFile(
          pkg,
          h1PackageLinkOptions(pkgText, {
            platform,
            source,
            linkFile: link,
            llvmLibraryFile: lib,
            hostRuntimeSupportsConfigV1: supports,
          }),
        );
      }
      await fs.writeFile(manifest, withSeedOptimization(rootText));
      copyTree(path.join(native, shim), source + '/runtime_shim/cjselfhost_llvmshim.o');
      const compileEnv = shimCompileEnvironment(process.env, stagePlatform.os);
      const pic = win ? [] : ['-fPIC'];
      // Historical H1 checkouts predate the standalone backend.
      if (effectiveLinkOptions(pkgText, platform).includes(backendObject)) {
        const cxx = env.CXX || shimCxx(compileEnv, stagePlatform.os);
        const cache = env.CMAKE_CXX_COMPILER_LAUNCHER;
        run(
          cache || cxx,
          [
            ...(cache ? [cxx] : []),
            '-std=c++17',
            '-O2',
            ...pic,
            '-fno-rtti',
            '-fno-exceptions',
            '-I' + env.CJCJ_LLVM_INCLUDE_DIR,
            '-c',
            'runtime_shim/cjc_llvm_backend.cpp',
            '-o',
            backendObject,
          ],
          { cwd: source, env: compileEnv },
        );
      }
      const heap = source + '/runtime_shim/cjc_heap_defaults.c';
      for (const name of [
        'cjc_runtime_config',
        ...(h1HeapDefaultsBuild({
          workspaceText: rootText,
          packageText: pkgText,
          platform,
          sourcePresent: sync.existsSync(heap),
        })
          ? ['cjc_heap_defaults']
          : []),
      ]) {
        const cc = env.CC || 'cc';
        const cache = env.CMAKE_C_COMPILER_LAUNCHER;
        run(
          cache || cc,
          [
            ...(cache ? [cc] : []),
            '-std=c11',
            '-O2',
            ...pic,
            '-D_POSIX_C_SOURCE=200809L',
            '-DCJCJ_COMMIT="' + commit + '"',
            ...(!supports ? ['-DCJCJ_LEGACY_HOST_RUNTIME'] : []),
            '-c',
            'runtime_shim/' + name + '.c',
            '-o',
            'runtime_shim/' + name + '.o',
          ],
          { cwd: source, env: compileEnv },
        );
      }
      const mimallocSrc = source + '/runtime_shim/cjc_mimalloc.c';
      const disableMimalloc = process.env.CJCJ_DISABLE_MIMALLOC === '1';
      if (
        h1MimallocBuild({
          workspaceText: rootText,
          packageText: pkgText,
          platform,
          sourcePresent: sync.existsSync(mimallocSrc),
        })
      ) {
        const cc = env.CC || 'cc';
        const cache = env.CMAKE_C_COMPILER_LAUNCHER;
        const mimallocFlags = disableMimalloc
          ? ['-DCJCJ_DISABLE_MIMALLOC=1']
          : stagePlatform.os === 'darwin'
            ? [
                '-DMI_MALLOC_OVERRIDE=1',
                '-DMI_OSX_ZONE=1',
                '-DMI_OSX_INTERPOSE=0',
                '-Iruntime_shim/third_party/mimalloc/include',
              ]
            : ['-DMI_MALLOC_OVERRIDE=1', '-Iruntime_shim/third_party/mimalloc/include'];
        run(
          cache || cc,
          [
            ...(cache ? [cc] : []),
            '-std=gnu11',
            '-O2',
            ...pic,
            ...mimallocFlags,
            '-c',
            'runtime_shim/cjc_mimalloc.c',
            '-o',
            'runtime_shim/cjc_mimalloc.o',
          ],
          { cwd: source, env: compileEnv },
        );
      }
      if (
        win &&
        !disableMimalloc &&
        sync.existsSync(source + '/runtime_shim/cjc_mimalloc_win_shim.c') &&
        (await windowsMimallocImportLib(native))
      ) {
        const cc = env.CC || 'cc';
        const cache = env.CMAKE_C_COMPILER_LAUNCHER;
        run(
          cache || cc,
          [
            ...(cache ? [cc] : []),
            '-std=gnu11',
            '-O2',
            '-DMI_SHARED_LIB=1',
            '-Iruntime_shim/third_party/mimalloc/include',
            '-c',
            'runtime_shim/cjc_mimalloc_win_shim.c',
            '-o',
            'runtime_shim/cjc_mimalloc_win_shim.o',
          ],
          { cwd: source, env: compileEnv },
        );
      }
    } else {
      // Stamp the checkout before the build edits tracked version metadata.
      run(process.execPath, [source + '/runtime_shim/build_shim.mjs'], { cwd: source, env });
      if (options.version) await injectVersion(source, options.version);
    }
    await prepareTrimpath(source);
    let cjpm = path.join(host, 'tools/bin/cjpm' + hostExe);
    let cjpmStageDir = null;
    let cjpmEnv = cjpmBuildEnvironment(
      options.stage,
      cleanSdkEnvironment(seed ? host : sdk, hostPlatform, env, host),
    );
    // Native Windows stage3 runs official host cjpm.exe (H) against stage2 cjc.exe (R).
    // Stage H runtime DLLs beside a temporary cjpm.exe copy so PATH serves R to cjc.exe.
    if (win && !winCrossSdk && options.stage === 'stage3') {
      cjpmStageDir = out + '.cjpm-host';
      rmrf(cjpmStageDir);
      ensureDir(cjpmStageDir);
      copyTree(cjpm, path.join(cjpmStageDir, 'cjpm.exe'));
      copyWindowsHostRuntimeDlls(host, cjpmStageDir, stagePlatform);
      cjpm = path.join(cjpmStageDir, 'cjpm.exe');
      cjpmEnv = cjpmBuildEnvironment(
        options.stage,
        cleanSdkEnvironment(sdk, hostPlatform, env, sdk),
      );
    }
    // cjpm --incremental checks exe existence without hashing external runtime_shim/*.o
    // or CJCJ_COMMIT; clear release/bin so the final binary always relinks fresh.
    if (incremental) rmrf(path.join(release, 'bin'));
    const build = () =>
      run(
        cjpm,
        [
          'build',
          ...(incremental ? ['--incremental'] : []),
          ...(crossTarget ? ['--target', crossTarget] : []),
          '--target-dir',
          target,
          '-j',
          budget.jobs,
        ],
        { cwd: source, env: cjpmEnv },
      );
    try {
      if (win)
        await withWindowsCompilerLinks(source, native, mingw, build, {
          deterministic: incremental,
        });
      else
        await withUnixCompilerRpath(
          source,
          pkg,
          platform,
          stagePlatform,
          { seed, host, native, darwinSdk },
          build,
        );
    } finally {
      if (cjpmStageDir) rmrf(cjpmStageDir);
    }
  } finally {
    for (const [file, prior] of objects) {
      await fs.rm(file, { force: true });
      if (prior) await fs.rename(prior, file);
    }
    if (backup) await fs.rmdir(backup);
    if (link) await fs.rm(link, { force: true });
    for (const [rel, before] of saved) {
      const file = path.join(source, rel);
      if (before === null) await fs.rm(file, { force: true });
      else await fs.writeFile(file, before);
    }
  }
  const product = await resolveProductBinary(release + '/bin', options.stage, { windows: win });
  if (win) {
    const tools = [
      path.join(mingw, 'bin/llvm-readobj' + hostExe),
      path.join(native, 'third_party/llvm/bin/llvm-readobj' + hostExe),
    ];
    const readobj = tools.find(isFile);
    if (!readobj)
      throw Error(
        'Missing llvm-readobj' +
          hostExe +
          ' for Windows C++ runtime verification: ' +
          tools.join(' or '),
      );
    // cjc.exe is built with -fno-exceptions so lld/COFF emits a direct import for libc++.dll
    // and resolves libunwind.dll transitively through libc++.dll.
    verifyWindowsCxxRuntimeImports(runCapture(readobj, ['--coff-imports', product]), product);
    const cxxDll = windowsCxxRuntimeDll(native, mingw, 'libc++.dll');
    verifyWindowsCxxRuntimeImports(runCapture(readobj, ['--coff-imports', cxxDll]), cxxDll, [
      'libunwind.dll',
    ]);
  }
  if (seed) {
    copyHost(host, out, stagePlatform);
    installNative(native, out, stagePlatform, mingw);
  } else if (rebuild) copyTree(parent, out);
  if (options.runtime) {
    const rt = path.resolve(options.runtime);
    for (const rel of ['lib', 'runtime']) copyTree(rt + '/' + rel, out + '/' + rel);
    if (sync.existsSync(rt + '/include')) copyTree(rt + '/include', out + '/runtime/include');
  }
  installCompilerBinaries(out, product, stagePlatform, { seed, host, mingw });
  if (!seed) {
    const cjo = out + '/share/cjcj/cjo';
    rmrf(cjo);
    copyTree(release, cjo, {
      filter: (file) =>
        !['bin', 'runtime'].includes(path.relative(release, file).split(path.sep)[0]),
    });
    const shimObjects = [
      'cjselfhost_llvmshim',
      'cjc_llvm_backend',
      'cjc_runtime_config',
      'cjc_heap_defaults',
      'cjc_mimalloc',
    ].map((name) => 'runtime_shim/' + name + '.o');
    for (const object of shimObjects)
      copyTree(path.join(source, object), path.join(out, 'share/cjcj', object));
    if (darwinSdk)
      for (const rel of ['bin/cjc', ...shimObjects.map((obj) => 'share/cjcj/' + obj)])
        checkDarwinX64(out + '/' + rel, { thin: true });
    const schema = 'schema/StdxChirFormat.fbs';
    const header = out + '/include/cangjie/CHIR/IR/AttributeInfo.h';
    copyTree(source + '/' + schema, out + '/' + schema);
    ensureDir(path.dirname(header));
    await fs.writeFile(
      header,
      wireAttributeHeader(await fs.readFile(source + '/packages/chir/src/Enums.cj', 'utf8')),
    );
    ensureDir(out + '/include/flatbuffers');
    run(
      (crossSdk || native) + '/third_party/flatbuffers/bin/flatc' + hostExe,
      ['--no-warnings', '-c', '-o', out + '/include/flatbuffers', out + '/' + schema],
      { env },
    );
  }
}
if (main(import.meta.url)) await assemble(parseCliArgs());
