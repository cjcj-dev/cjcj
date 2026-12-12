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

function readTemplate(name) {
  return sync.readFileSync(new URL('../templates/' + name, import.meta.url), 'utf8');
}

// Keep the common.mjs export. Only expand explicit slots in cjcj's own templates.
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
