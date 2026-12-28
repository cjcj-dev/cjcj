/**
 * Installation steps shared by stage and extras builds: compiler include
 * validation, tool libraries, cjdb and envsetup scripts.
 */

import crypto from 'node:crypto';
import sync from 'node:fs';
import path from 'node:path';
import { copyTree, ensureDir, rmrf, run, runCapture } from '../common.mjs';

export function requireCompilerInclude(includeDir) {
  if (typeof includeDir !== 'string' || !includeDir)
    throw Error('--include requires a compiler include directory');
  const include = path.resolve(includeDir);
  const header = path.join(include, 'cangjie/CHIR/IR/AttributeInfo.h');
  const source = sync.readFileSync(header, 'utf8').replace(/\/\*[\s\S]*?\*\/|\/\/[^\n]*/g, ' ');
  if (!/\bclass\s+AttributeInfo\s*\{/.test(source))
    throw Error(
      `--include requires the C++ compiler header defining class AttributeInfo: ${header}; use the native compiler include directory`,
    );
  return include;
}

function setLlvmRpath(file, rpath, readelfCapture, patchelfRun) {
  const fd = sync.openSync(file, 'r');
  try {
    const magic = Buffer.alloc(4);
    if (sync.readSync(fd, magic) !== 4 || magic.readUInt32BE() !== 0x7f454c46) return false;
  } finally {
    sync.closeSync(fd);
  }
  const dynamic = readelfCapture('readelf', ['-d', file]);
  if (!/\(NEEDED\).*libLLVM/.test(dynamic)) return false;
  // Packaging may run without patchelf after the tool build set DT_RPATH.
  const currentRpath = dynamic.match(/\(RPATH\).*\[([^\]]+)\]/)?.[1];
  if (currentRpath === rpath && !dynamic.includes('(RUNPATH)')) return false;
  patchelfRun('patchelf', ['--force-rpath', '--set-rpath', rpath, file]);
  return true;
}

/** Extract colon-separated DT_RPATH / DT_RUNPATH entries from `readelf -d` output. */
export function parseElfDynamicRpaths(readelfOutput) {
  const entries = [];
  for (const line of readelfOutput.split(/\r?\n/)) {
    const match = /\((?:RPATH|RUNPATH)\)[^\[]*\[([^\]]*)\]/.exec(line);
    if (!match) continue;
    for (const entry of match[1].split(':')) {
      if (entry) entries.push(entry);
    }
  }
  return entries;
}

/**
 * Assert that a Linux LLDB ELF's `readelf -d` dynamic section carries an exact, unescaped
 * `$ORIGIN/../lib` RPATH/RUNPATH entry and no backslash-escaped `\$ORIGIN` entry.
 */
export function assertLinuxLldbRpath(file, readelfOutput) {
  const entries = parseElfDynamicRpaths(readelfOutput);
  const escaped = entries.filter((entry) => entry.includes('\\$ORIGIN'));
  if (escaped.length) {
    throw Error(
      `Linux LLDB RPATH/RUNPATH check failed for ${file}: backslash-escaped entry ` +
        `[${escaped.join(', ')}] (expected unescaped $ORIGIN/../lib)`,
    );
  }
  if (!entries.includes('$ORIGIN/../lib')) {
    const found = entries.length ? `[${entries.join(':')}]` : 'none';
    throw Error(
      `Linux LLDB RPATH/RUNPATH check failed for ${file}: missing exact $ORIGIN/../lib entry (found: ${found})`,
    );
  }
  return entries;
}

/**
 * Verify that Linux `third_party/llvm/bin/lldb` and `third_party/llvm/lib/liblldb.so*`
 * each carry an exact `$ORIGIN/../lib` DT_RPATH or DT_RUNPATH entry (catching CMake
 * CMP0095=NEW double-escaped `\$ORIGIN/../lib` regressions fail-fast in Prepare).
 */
export function verifyLinuxLldbRpath(
  sdk,
  platform,
  { readelfCapture = runCapture } = {},
) {
  if (platform.os !== 'linux') return [];
  const lldbBin = path.join(sdk, 'third_party/llvm/bin/lldb');
  sync.accessSync(lldbBin);
  const llvmLib = path.join(sdk, 'third_party/llvm/lib');
  const liblldbTargets = new Set();
  if (sync.existsSync(llvmLib)) {
    for (const name of sync.readdirSync(llvmLib).sort()) {
      if (!/^liblldb\.so(?:\.|$)/.test(name)) continue;
      liblldbTargets.add(sync.realpathSync(path.join(llvmLib, name)));
    }
  }
  if (!liblldbTargets.size) {
    throw Error(`Linux LLDB RPATH/RUNPATH check failed: missing liblldb.so* in ${llvmLib}`);
  }
  const checked = [lldbBin, ...liblldbTargets];
  const env = { ...process.env, LC_ALL: 'C' };
  for (const file of checked) {
    const dynamic = readelfCapture('readelf', ['-W', '-d', file], { env });
    assertLinuxLldbRpath(file, dynamic);
  }
  return checked;
}

const X64_FLOAT16_EXTEND_SYMBOLS = Object.freeze(['__extendhfsf2', '__extendhfdf2']);
const X64_FLOAT16_TRUNC_SYMBOLS = Object.freeze(['__truncsfhf2', '__truncdfhf2']);
export const X64_FLOAT16_BUILTIN_SYMBOLS = Object.freeze([
  ...X64_FLOAT16_EXTEND_SYMBOLS,
  ...X64_FLOAT16_TRUNC_SYMBOLS,
]);

/**
 * Parse AT&T-syntax `objdump -d` / `llvm-objdump -d` output into a map of
 * symbol name -> instruction lines (stripped of trailing `#` comments).
 */
function parseDisassembledFunctions(objdumpOutput) {
  const functions = new Map();
  let current = null;
  for (const rawLine of objdumpOutput.split(/\r?\n/)) {
    const header = /^[0-9a-fA-F]+\s+<([^>]+)>:\s*$/.exec(rawLine);
    if (header) {
      current = header[1].replace(/@.*$/, '');
      if (!functions.has(current)) functions.set(current, []);
      continue;
    }
    if (/^(?:In archive |Disassembly of section |\S+\.(?:o|obj|so(?:\.\d+)*|dll):\s+file format )/.test(rawLine)) {
      current = null;
      continue;
    }
    if (current && /^\s*[0-9a-fA-F]+:\s/.test(rawLine)) {
      functions.get(current).push(rawLine.replace(/#.*$/, '').trimEnd());
    }
  }
  return functions;
}

function assertFloat16SymbolAbi(container, symbol, lines) {
  if (!lines || !lines.length) {
    throw Error(
      `x86-64 Float16 builtins ABI check failed for ${container}: missing disassembly for ${symbol}`,
    );
  }
  if (X64_FLOAT16_EXTEND_SYMBOLS.includes(symbol)) {
    // Half input arrives in %xmm0 (source operand in AT&T syntax, e.g. `pextrw $0, %xmm0, %eax`).
    if (!lines.some((line) => /%xmm0\s*,/.test(line))) {
      throw Error(
        `x86-64 Float16 builtins ABI check failed for ${container}: ${symbol} does not read %xmm0 ` +
          `(likely built without COMPILER_RT_HAS_FLOAT16 / Clang < 15)`,
      );
    }
    return;
  }
  // Half result returns in %xmm0 (destination operand in AT&T syntax, e.g. `pinsrw $0, %eax, %xmm0`).
  if (!lines.some((line) => /,\s*%xmm0\s*$/.test(line))) {
    throw Error(
      `x86-64 Float16 builtins ABI check failed for ${container}: ${symbol} does not write %xmm0 ` +
        `(likely built without COMPILER_RT_HAS_FLOAT16 / Clang < 15)`,
    );
  }
}

/**
 * Assert that x86-64 `libclang_rt-builtins.a` half-precision conversion helpers
 * use the SSE2 `_Float16` ABI (`%xmm0` input/output) expected by LLVM 23, rather
 * than the `uint16_t` integer-register fallback emitted when compiler-rt is built
 * without COMPILER_RT_HAS_FLOAT16 (e.g. Clang 14 on Ubuntu 22.04).
 */
export function assertX64BuiltinsFloat16Abi(archive, objdumpOutput) {
  const functions = parseDisassembledFunctions(objdumpOutput);
  for (const symbol of X64_FLOAT16_BUILTIN_SYMBOLS) {
    assertFloat16SymbolAbi(archive, symbol, functions.get(symbol));
  }
  return [...X64_FLOAT16_BUILTIN_SYMBOLS];
}

/**
 * Extract the subset of x86-64 Float16 conversion helpers dynamically exported
 * (`T`/`W`) by an ELF shared library from `nm -D --defined-only` / `llvm-nm -D --defined-only`.
 */
export function parseDynamicFloat16Symbols(nmOutput) {
  const found = new Set();
  for (const rawLine of nmOutput.split(/\r?\n/)) {
    const fields = rawLine.trim().split(/\s+/);
    if (fields.length < 2) continue;
    const type = fields.at(-2);
    if (type !== 'T' && type !== 'W') continue;
    const name = fields.at(-1).replace(/@.*$/, '');
    if (X64_FLOAT16_BUILTIN_SYMBOLS.includes(name)) found.add(name);
  }
  return X64_FLOAT16_BUILTIN_SYMBOLS.filter((symbol) => found.has(symbol));
}

/**
 * Assert that every x86-64 Float16 conversion helper defined in a shared library
 * (e.g. `libcangjie-std-core.so` exporting `__extendhfsf2` or `libcangjie-std-math.so`
 * exporting `__truncdfhf2`) uses the SSE2 `%xmm0` ABI.
 */
export function assertX64SharedLibFloat16Abi(library, objdumpOutput, expectedSymbols = null) {
  const functions = parseDisassembledFunctions(objdumpOutput);
  const symbols = expectedSymbols
    ? X64_FLOAT16_BUILTIN_SYMBOLS.filter((symbol) => expectedSymbols.includes(symbol))
    : X64_FLOAT16_BUILTIN_SYMBOLS.filter((symbol) => functions.has(symbol));
  for (const symbol of symbols) {
    assertFloat16SymbolAbi(library, symbol, functions.get(symbol));
  }
  return symbols;
}

function resolveSdkBinaryTool(sdk, platform, name, fallbacks, env = process.env) {
  if (platform.os === process.platform) {
    const bundled = path.join(sdk, 'third_party/llvm/bin', name + platform.exe);
    if (sync.existsSync(bundled)) return bundled;
  }
  const dirs = (env.PATH || '').split(path.delimiter).filter(Boolean);
  for (const candidate of fallbacks) {
    for (const dir of dirs) {
      if (sync.existsSync(path.join(dir, candidate))) return candidate;
    }
  }
  return fallbacks[0];
}

function disassembleSharedSymbols(objdump, objdumpCapture, file, symbols, env) {
  if (/llvm-objdump(?:\.exe)?$/i.test(path.basename(objdump))) {
    return objdumpCapture(objdump, ['-d', '--disassemble-symbols=' + symbols.join(','), file], { env });
  }
  // GNU objdump keeps only the last --disassemble=<sym> option, so query each symbol individually.
  return symbols
    .map((symbol) => objdumpCapture(objdump, ['-d', '--disassemble=' + symbol, file], { env }))
    .join('\n');
}

/**
 * Verify that an x86-64 Linux/Windows SDK's `libclang_rt-builtins.a` exports
 * `__extendhfsf2`, `__extendhfdf2`, `__truncsfhf2`, and `__truncdfhf2` using
 * the SSE2 `%xmm0` ABI.
 */
export function verifyX64BuiltinsFloat16Abi(
  sdk,
  platform,
  { objdump, objdumpCapture = runCapture, env = process.env } = {},
) {
  if (platform.arch !== 'x64' || (platform.os !== 'linux' && platform.os !== 'win32')) return [];
  const archive = path.join(sdk, 'lib', platform.tuple, 'libclang_rt-builtins.a');
  sync.accessSync(archive);
  const tool = objdump || resolveSdkBinaryTool(sdk, platform, 'llvm-objdump', ['llvm-objdump', 'objdump'], env);
  const disassembly = objdumpCapture(tool, ['-d', archive], {
    env: { ...env, LC_ALL: 'C' },
  });
  return assertX64BuiltinsFloat16Abi(archive, disassembly);
}

/**
 * Verify that any x86-64 Linux SDK shared library under `runtime/lib/<tuple>`
 * that statically linked and re-exports Float16 conversion helpers (e.g.
 * `libcangjie-std-core.so`, `libcangjie-std-math.so`) uses the SSE2 `%xmm0` ABI.
 */
export function verifyX64SharedLibsFloat16Abi(
  sdk,
  platform,
  { nm, objdump, nmCapture = runCapture, objdumpCapture = runCapture, env = process.env } = {},
) {
  if (platform.arch !== 'x64' || platform.os !== 'linux') return [];
  const dir = path.join(sdk, 'runtime/lib', platform.tuple);
  if (!sync.existsSync(dir)) return [];
  const nmTool = nm || resolveSdkBinaryTool(sdk, platform, 'llvm-nm', ['llvm-nm', 'nm'], env);
  const objdumpTool = objdump || resolveSdkBinaryTool(sdk, platform, 'llvm-objdump', ['llvm-objdump', 'objdump'], env);
  const toolEnv = { ...env, LC_ALL: 'C' };
  const verified = [];
  const entries = sync.readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
  for (const entry of entries) {
    if (!entry.isFile() || !/\.so(?:\.\d+)*$/.test(entry.name)) continue;
    const file = path.join(dir, entry.name);
    const nmOutput = nmCapture(nmTool, ['-D', '--defined-only', file], { env: toolEnv });
    const symbols = parseDynamicFloat16Symbols(nmOutput);
    if (!symbols.length) continue;
    const disassembly = disassembleSharedSymbols(objdumpTool, objdumpCapture, file, symbols, toolEnv);
    assertX64SharedLibFloat16Abi(file, disassembly, symbols);
    verified.push({ file, symbols });
  }
  return verified;
}

/**
 * Verify both `libclang_rt-builtins.a` and any shared stdlib libraries that
 * re-export Float16 conversion helpers in an x86-64 Linux/Windows SDK.
 */
export function verifyX64SdkFloat16Abi(sdk, platform, options = {}) {
  const archiveSymbols = verifyX64BuiltinsFloat16Abi(sdk, platform, options);
  const sharedLibraries = verifyX64SharedLibsFloat16Abi(sdk, platform, options);
  return { archiveSymbols, sharedLibraries };
}

const SHARED_LIB_FILE = /\.(?:dll|dylib|so(?:\.\d+)*)$/i;

export function sdkProvidedSharedLibs(sdk, platform) {
  const normalize = (name) => (platform.os === 'win32' ? name.toLowerCase() : name);
  const provided = new Set();
  const dirs = [
    'runtime/lib/' + platform.tuple,
    'lib/' + platform.tuple,
    'third_party/llvm/' + platform.llvmDirectory,
    // stdx ships as a standalone archive, never inside the packaged SDK: a tool
    // that loads a stdx DLL at runtime must carry it in tools/lib.
    ...(platform.os === 'win32' ? ['bin'] : []),
  ];
  const walk = (root, relDir = '') => {
    const dir = relDir ? path.join(root, relDir) : root;
    for (const entry of sync.readdirSync(dir, { withFileTypes: true })) {
      const rel = relDir ? relDir + '/' + entry.name : entry.name;
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        walk(root, rel);
        continue;
      }
      if (!SHARED_LIB_FILE.test(entry.name)) continue;
      try {
        if (!sync.statSync(full).isFile()) continue;
      } catch {
        continue;
      }
      provided.add(normalize(rel));
    }
  };
  for (const rel of dirs) {
    const dir = path.join(sdk, rel);
    if (sync.existsSync(dir)) walk(dir);
  }
  return provided;
}

// Upstream cjcj-tools installs standalone runtime/LLVM shared libraries into
// each tool prefix so tools can run outside an SDK. Inside the packaged SDK,
// envsetup exposes the canonical SDK library directories, so only copy
// genuinely tool-private libraries (e.g. cjprof JNI/Cangjie libs) into tools/lib.
export function installToolLibraries(prefixLibDir, sdk, platform) {
  if (!sync.existsSync(prefixLibDir)) return;
  const provided = sdkProvidedSharedLibs(sdk, platform);
  const normalize = (file) => (platform.os === 'win32' ? file.toLowerCase() : file);
  const dstRoot = path.join(sdk, 'tools/lib');
  const walk = (relDir = '') => {
    const dir = relDir ? path.join(prefixLibDir, relDir) : prefixLibDir;
    for (const entry of sync.readdirSync(dir, { withFileTypes: true })) {
      const rel = relDir ? relDir + '/' + entry.name : entry.name;
      const src = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        walk(rel);
        continue;
      }
      if (
        SHARED_LIB_FILE.test(entry.name) &&
        (provided.has(normalize(rel)) || provided.has(normalize(entry.name)))
      )
        continue;
      const dst = path.join(dstRoot, rel);
      copyTree(src, dst);
    }
  };
  walk();
}

// Keep Linux third_party/llvm/lib out of global LD_LIBRARY_PATH so SDK
// libclang-cpp.so.23/libLLVM.so.23.1 cannot hijack system LLVM tools. Instead,
// give LLVM-linked ELF tools under tools/bin/ a relocatable $ORIGIN DT_RPATH.
export function ensureLinuxToolRunpath(
  binary,
  platform,
  { readelfCapture = runCapture, patchelfRun = run } = {},
) {
  if (platform.os !== 'linux') return false;
  const rpath = [
    '$ORIGIN/../lib',
    '$ORIGIN/../../runtime/lib/' + platform.tuple,
    '$ORIGIN/../../lib/' + platform.tuple,
    '$ORIGIN/../../third_party/llvm/lib',
  ].join(':');
  return setLlvmRpath(binary, rpath, readelfCapture, patchelfRun);
}

// The split libLLVM DLL names (libLLVM-<ver>.dll, libLLVM-Foundation-<ver>.dll) come from the
// platform, so they follow the LLVM version instead of being hardcoded here.
export const windowsDuplicateLlvmToolDlls = (platform) =>
  Object.freeze([platform.llvmLibrary, platform.llvmFoundationLibrary, ...WINDOWS_DUPLICATE_LLVM_AUX_DLLS]);

const WINDOWS_DUPLICATE_LLVM_AUX_DLLS = Object.freeze([
  'libclang.dll',
  'libclang-cpp.dll',
  'libLTO.dll',
  'liblldb.dll',
]);

// The debugger and its shared dependency must come from the same compiler
// install. Neither the seed runtime nor stdlib supplies this library.
export function installCjdbRuntime(native, sdk, platform) {
  const rel = path.join('runtime/lib', platform.tuple, 'libboundscheck' + platform.shared);
  if (sync.existsSync(path.join(native, rel))) copyTree(path.join(native, rel), path.join(sdk, rel));
}

export function installCjdb(
  sdk,
  platform,
  { readelfCapture = runCapture, patchelfRun = run } = {},
) {
  const lldb = path.join(sdk, 'third_party/llvm/bin/lldb' + platform.exe);
  sync.accessSync(lldb);
  const toolsBin = path.join(sdk, 'tools/bin');
  ensureDir(toolsBin);
  const cjdb = path.join(toolsBin, 'cjdb' + platform.exe);
  if (platform.os === 'win32') {
    const xmlInTools = path.join(toolsBin, 'libxml2.dll');
    const xmlInLlvm = path.join(sdk, 'third_party/llvm/bin/libxml2.dll');
    if (sync.existsSync(xmlInTools)) {
      if (!sync.existsSync(xmlInLlvm)) copyTree(xmlInTools, xmlInLlvm);
      rmrf(xmlInTools);
    }
    for (const dll of windowsDuplicateLlvmToolDlls(platform)) rmrf(path.join(toolsBin, dll));
    rmrf(cjdb);
    copyTree(lldb, cjdb);
  } else {
    rmrf(cjdb);
    sync.symlinkSync('../../third_party/llvm/bin/lldb', cjdb);
    if (platform.os === 'linux') {
      const pyLib = path.join(sdk, 'third_party/python/lib');
      const llvmLib = path.join(sdk, 'third_party/llvm/lib');
      if (sync.existsSync(pyLib) && sync.existsSync(llvmLib)) {
        for (const entry of sync.readdirSync(pyLib)) {
          if (!/^libpython3\.11\.so(?:\.\d+)*$/.test(entry)) continue;
          const link = path.join(llvmLib, entry);
          rmrf(link);
          sync.symlinkSync('../../python/lib/' + entry, link);
        }
      }
      // tools/lib/libcangjie-frontend.so is dlopen'd by lldb and links libLLVM.so.23.1
      // without DT_RPATH; give any LLVM-linked shared library in tools/lib/ a
      // relocatable $ORIGIN DT_RPATH so it never falls back to a system LLVM.
      const toolsLib = path.join(sdk, 'tools/lib');
      if (sync.existsSync(toolsLib)) {
        const rpath = [
          '$ORIGIN',
          '$ORIGIN/../../runtime/lib/' + platform.tuple,
          '$ORIGIN/../../third_party/llvm/lib',
        ].join(':');
        for (const entry of sync.readdirSync(toolsLib, { withFileTypes: true })) {
          if (!entry.isFile() || !/\.so(?:\.\d+)*$/.test(entry.name)) continue;
          setLlvmRpath(path.join(toolsLib, entry.name), rpath, readelfCapture, patchelfRun);
        }
      }
    }
  }
}

export function configureWindowsCpythonSccache(sccachePath, workDir, cpythonDir) {
  if (!sccachePath) return [];
  // MSBuild invokes cl.exe from CLToolPath; sccache dispatches by executable
  // name and resolves the real cl.exe from the imported MSVC toolchain PATH.
  const wrapperDir = path.join(workDir, 'cpython-sccache');
  copyTree(sccachePath, path.join(wrapperDir, 'cl.exe'));
  const props = path.join(cpythonDir, 'PCbuild/pyproject.props');
  const source = sync.readFileSync(props, 'utf8');
  // Embed debug info (/Z7) so each object owns its debug data for caching.
  sync.writeFileSync(
    props,
    source.replaceAll(
      '<DebugInformationFormat>ProgramDatabase</DebugInformationFormat>',
      '<DebugInformationFormat>OldStyle</DebugInformationFormat>',
    ),
  );
  return [
    '"/p:CLToolPath=' + wrapperDir + '"',
    '"/p:TrackFileAccess=false"',
    '"/p:UseMultiToolTask=true"',
    '"/p:EnforceProcessCountAcrossBuilds=true"',
  ];
}

// Windows builds CPython from source with MSBuild (5-10 minutes) for LLDB's Python
// bindings. native-base-windows-x64 caches the laid-out prefix (<work>/python) next to a
// stamp holding this identity. Bump WINDOWS_CPYTHON_RECIPE whenever the Windows CPython
// steps in build-llvm.mjs stageThirdPartyInputs() or configureWindowsCpythonSccache()
// change what lands in that prefix: the pin alone cannot see a recipe change.
export const WINDOWS_CPYTHON_RECIPE = 1;
const WINDOWS_CPYTHON_STAMP = 'python.cjcj-cpython.json';
// The files LLDB's configure and bundlePythonAndLldb() read from the prefix.
const WINDOWS_CPYTHON_FILES = Object.freeze(['python.exe', 'libs/python311.lib', 'include/Python.h']);

export function windowsCpythonIdentity(pin) {
  if (typeof pin?.url !== 'string' || !pin.url || !/^[0-9a-f]{64}$/.test(pin?.sha256 ?? ''))
    throw Error('toolchains.python.windows-x64-source needs a url and a 64-hex sha256');
  return JSON.stringify({
    recipe: WINDOWS_CPYTHON_RECIPE,
    version: pin.version ?? null,
    url: pin.url,
    sha256: pin.sha256,
  });
}

/** actions/cache key of the built Windows CPython prefix (prepare.yml native-base). */
export function windowsCpythonCacheKey(pin) {
  const digest = crypto.createHash('sha256').update(windowsCpythonIdentity(pin)).digest('hex');
  return `cpython-windows-x64-r${WINDOWS_CPYTHON_RECIPE}-${digest}`;
}

/** Stamp file, a sibling of <work>/python so it never ships inside the SDK's Python. */
export function windowsCpythonStampPath(work) {
  return path.join(work, WINDOWS_CPYTHON_STAMP);
}

/** True when <work>/python is a complete prefix built from exactly this pin and recipe. */
export function windowsCpythonReady(work, pin) {
  let stamp;
  try {
    stamp = sync.readFileSync(windowsCpythonStampPath(work), 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return false;
    throw error;
  }
  if (stamp.trim() !== windowsCpythonIdentity(pin)) return false;
  return WINDOWS_CPYTHON_FILES.every((file) => sync.existsSync(path.join(work, 'python', file)));
}

/** Record that <work>/python holds this pin's build; call only after the layout step succeeded. */
export function writeWindowsCpythonStamp(work, pin) {
  sync.writeFileSync(windowsCpythonStampPath(work), windowsCpythonIdentity(pin) + '\n');
}

/**
 * Copy a complete <from>/python (and its stamp) to <to>, replacing what was there. Returns
 * false, copying nothing, unless <from> is windowsCpythonReady for this pin. The stamp is
 * copied last, so an interrupted copy is never mistaken for a complete prefix.
 */
export function copyWindowsCpython(from, to, pin) {
  if (!windowsCpythonReady(from, pin)) return false;
  rmrf(windowsCpythonStampPath(to));
  rmrf(path.join(to, 'python'));
  ensureDir(to);
  copyTree(path.join(from, 'python'), path.join(to, 'python'));
  copyTree(windowsCpythonStampPath(from), windowsCpythonStampPath(to));
  return true;
}

function readTemplate(name) {
  return sync.readFileSync(new URL('../templates/' + name, import.meta.url), 'utf8');
}

export function patchEnvsetupContent(ext, content, platform) {
  if (ext === 'sh') {
    if (!content.includes('@environment@')) throw Error('unexpected envsetup.sh template');
    content = content.replace('@environment@', () => readTemplate(platform.os + '.sh').trimEnd());
  } else if (platform.os !== 'win32' || !['bat', 'ps1'].includes(ext)) {
    throw Error('unsupported envsetup extension: ' + ext);
  }
  if (!content.includes('@tuple@')) throw Error('unexpected envsetup.' + ext + ' template');
  const script = content.replaceAll('\r\n', '\n').replaceAll('@tuple@', platform.tuple);
  return ext === 'sh' ? script : script.replaceAll('\n', '\r\n');
}

// Older extras and packaging callers pass a compiler source path before the platform.
export function installEnvsetup(sdk, platformOrSource, platform = platformOrSource) {
  for (const ext of platform.os === 'win32' ? ['sh', 'bat', 'ps1'] : ['sh']) {
    const name = 'envsetup.' + ext;
    const dst = path.join(sdk, name);
    sync.writeFileSync(dst, patchEnvsetupContent(ext, readTemplate(name), platform));
    sync.chmodSync(dst, ext === 'sh' ? 0o755 : 0o644);
  }
}

// Compile against each installed standard library. The module is independent
// of the private compiler archives, which are absent from release SDKs.
export function installPluginSdk(source, sdk, platform, env, {
  compiler = path.join(sdk, 'bin', 'cjc' + platform.exe),
  native = true,
} = {}) {
  // Older bootstrap source trees predate the standalone SDK package.
  if (!sync.existsSync(path.join(source, 'packages/plugin/src/plugin'))) return;
  const targets = native ? [[platform.tuple, platform.triple]] : [];
  const wasi = 'wasm32_wasi_cjnative';
  if (sync.existsSync(path.join(sdk, 'modules', wasi, 'std', 'std.core.cjo')))
    targets.push([wasi, 'wasm32-wasi']);
  for (const [tuple, triple] of targets) {
    const modules = path.join(sdk, 'modules', tuple);
    const lib = path.join(sdk, 'lib', tuple);
    ensureDir(lib);
    const archive = 'libcjcj.plugin.a';
    run(compiler, [
      '--target=' + triple, '-p', path.join(source, 'packages/plugin/src/plugin'),
      '--output-type=staticlib', '--output-dir=' + modules, '-o', archive, '--trimpath', source,
    ], { env });
    sync.accessSync(path.join(modules, 'cjcj.plugin.cjo'));
    sync.renameSync(path.join(modules, archive), path.join(lib, archive));
  }
}
