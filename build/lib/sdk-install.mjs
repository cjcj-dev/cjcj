/**
 * Installation steps shared by stage and extras builds: compiler include
 * validation, cjdb (LLDB + embedded Python) installation and envsetup scripts.
 */

import sync from 'node:fs';
import path from 'node:path';
import { copyTree, ensureDir, isElfBinary, rmrf } from './files.mjs';
import { run, runCapture } from './process.mjs';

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

export const WINDOWS_DUPLICATE_LLVM_TOOL_DLLS = Object.freeze([
  'libLLVM-15.dll',
  'libLLVM-Foundation-15.dll',
  'libclang.dll',
  'libclang-cpp.dll',
  'libLTO.dll',
  'liblldb.dll',
]);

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
    for (const dll of WINDOWS_DUPLICATE_LLVM_TOOL_DLLS) rmrf(path.join(toolsBin, dll));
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
      // tools/lib/libcangjie-frontend.so is dlopen'd by lldb and links libLLVM-15.so
      // without DT_RPATH; give any LLVM-linked shared library in tools/lib/ a
      // relocatable $ORIGIN DT_RPATH so it never falls back to system libLLVM-15.so.
      const toolsLib = path.join(sdk, 'tools/lib');
      if (sync.existsSync(toolsLib)) {
        const rpath = [
          '$ORIGIN',
          '$ORIGIN/../../runtime/lib/' + platform.tuple,
          '$ORIGIN/../../third_party/llvm/lib',
        ].join(':');
        for (const entry of sync.readdirSync(toolsLib, { withFileTypes: true })) {
          if (!entry.isFile() || !/\.so(?:\.\d+)*$/.test(entry.name)) continue;
          const full = path.join(toolsLib, entry.name);
          if (!isElfBinary(full)) continue;
          const dynamic = readelfCapture('readelf', ['-d', full]);
          if (!/\(NEEDED\).*libLLVM/.test(dynamic)) continue;
          const currentRpath = dynamic.match(/\(RPATH\).*\[([^\]]+)\]/)?.[1];
          if (currentRpath === rpath && !dynamic.includes('(RUNPATH)')) continue;
          patchelfRun('patchelf', ['--force-rpath', '--set-rpath', rpath, full]);
        }
      }
    }
  }
}

export function patchEnvsetupContent(ext, content, platform) {
  if (platform.os === 'linux') {
    if (ext !== 'sh' || content.includes('${CANGJIE_HOME}/lib/linux${hw_arch}_cjnative:'))
      return content;
    const target =
      'export LD_LIBRARY_PATH="${CANGJIE_HOME}/runtime/lib/linux${hw_arch}_cjnative:${CANGJIE_HOME}/tools/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"';
    if (!content.includes(target)) throw Error('unexpected Linux envsetup.sh template');
    return content.replace(
      target,
      'export LD_LIBRARY_PATH="${CANGJIE_HOME}/runtime/lib/linux${hw_arch}_cjnative:${CANGJIE_HOME}/lib/linux${hw_arch}_cjnative:${CANGJIE_HOME}/tools/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"',
    );
  }
  if (platform.os === 'darwin') {
    if (ext !== 'sh' || content.includes('third_party/llvm/lib')) return content;
    const target =
      'export DYLD_FALLBACK_LIBRARY_PATH="${CANGJIE_HOME}/runtime/lib/darwin_${hw_arch}_cjnative:${CANGJIE_HOME}/tools/lib${DYLD_FALLBACK_LIBRARY_PATH:+:${DYLD_FALLBACK_LIBRARY_PATH}}"';
    if (!content.includes(target)) throw Error('unexpected Darwin envsetup.sh template');
    return content.replace(
      target,
      `export DYLD_FALLBACK_LIBRARY_PATH="\${CANGJIE_HOME}/runtime/lib/${platform.tuple}:\${CANGJIE_HOME}/lib/${platform.tuple}:\${CANGJIE_HOME}/third_party/llvm/lib:\${CANGJIE_HOME}/third_party/python/lib:\${CANGJIE_HOME}/tools/lib\${DYLD_FALLBACK_LIBRARY_PATH:+:\${DYLD_FALLBACK_LIBRARY_PATH}}"`,
    );
  }
  if (ext === 'sh') {
    if (content.includes('third_party/llvm/bin')) return content;
    const target =
      'export PATH="${CANGJIE_HOME}/bin:${CANGJIE_HOME}/tools/bin:${CANGJIE_HOME}/tools/lib:${CANGJIE_HOME}/runtime/lib/windows_x86_64_cjnative:${CANGJIE_HOME}/third_party/llvm/lldb/lib:${PATH}:${HOME}/.cjpm/bin"';
    if (!content.includes(target)) throw Error('unexpected Windows envsetup.sh template');
    return content.replace(
      target,
      'export PATH="${CANGJIE_HOME}/bin:${CANGJIE_HOME}/tools/bin:${CANGJIE_HOME}/tools/lib:${CANGJIE_HOME}/runtime/lib/windows_x86_64_cjnative:${CANGJIE_HOME}/lib/windows_x86_64_cjnative:${CANGJIE_HOME}/third_party/llvm/bin:${CANGJIE_HOME}/third_party/python:${CANGJIE_HOME}/stdx/windows_x86_64_cjnative/dynamic/stdx:${PATH}:${HOME}/.cjpm/bin"',
    );
  }
  if (ext === 'bat') {
    if (content.includes('third_party\\llvm\\bin')) return content;
    const target =
      'set "PATH=%CANGJIE_HOME%runtime\\lib\\windows_x86_64_cjnative;%CANGJIE_HOME%bin;%CANGJIE_HOME%tools\\bin;%CANGJIE_HOME%tools\\lib;%PATH%;%USERPROFILE%\\.cjpm\\bin"';
    if (!content.includes(target)) throw Error('unexpected Windows envsetup.bat template');
    return content.replace(
      target,
      'set "PATH=%CANGJIE_HOME%runtime\\lib\\windows_x86_64_cjnative;%CANGJIE_HOME%lib\\windows_x86_64_cjnative;%CANGJIE_HOME%third_party\\llvm\\bin;%CANGJIE_HOME%third_party\\python;%CANGJIE_HOME%stdx\\windows_x86_64_cjnative\\dynamic\\stdx;%CANGJIE_HOME%bin;%CANGJIE_HOME%tools\\bin;%CANGJIE_HOME%tools\\lib;%PATH%;%USERPROFILE%\\.cjpm\\bin"',
    );
  }
  if (ext === 'ps1') {
    if (content.includes('third_party\\llvm\\bin')) return content;
    const target = '$env:Path = $env:CANGJIE_HOME + "\\tools\\lib;" + $env:Path';
    if (!content.includes(target)) throw Error('unexpected Windows envsetup.ps1 template');
    const eol = content.includes('\r\n') ? '\r\n' : '\n';
    return content.replace(
      target,
      [
        target,
        '$env:Path = $env:CANGJIE_HOME + "\\third_party\\llvm\\bin;" + $env:Path',
        '$env:Path = $env:CANGJIE_HOME + "\\third_party\\python;" + $env:Path',
        '$env:Path = $env:CANGJIE_HOME + "\\stdx\\windows_x86_64_cjnative\\dynamic\\stdx;" + $env:Path',
      ].join(eol),
    );
  }
  throw Error('unsupported envsetup extension: ' + ext);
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

export function installEnvsetup(sdk, compilerSource, platform) {
  const base = path.resolve(
    compilerSource,
    'utils/envsetup/llvm_' + (platform.os === 'win32' ? 'windows_x86_64' : platform.os),
  );
  for (const ext of platform.os === 'win32' ? ['sh', 'bat', 'ps1'] : ['sh']) {
    const src = base + '.' + ext;
    const dst = path.join(sdk, 'envsetup.' + ext);
    const patched = patchEnvsetupContent(ext, sync.readFileSync(src, 'utf8'), platform);
    sync.writeFileSync(dst, patched);
    sync.chmodSync(dst, sync.statSync(src).mode);
  }
}
