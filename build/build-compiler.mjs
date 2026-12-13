#!/usr/bin/env node
import fs from 'node:fs/promises';
import sync from 'node:fs';
import path from 'node:path';
import {
  checkDarwinX64,
  cleanSdkEnvironment,
  compilerInvocation,
  compilerStageBudget,
  copyTree,
  darwinX64OnArm,
  ensureDir,
  main,
  overlayDarwinStdTuple,
  parseCliArgs,
  repo,
  rmrf,
  run,
  runCapture,
  sdkPlatform,
  shimCompileEnvironment,
  shimCxx,
  winX64OnLinux,
  withDarwinWorkSdk,
} from './common.mjs';
import {
  WINDOWS_CXX_RUNTIME_DLLS,
  WINDOWS_MIMALLOC_DLL,
  WINDOWS_MINGW_CORE_LIBS,
  WINDOWS_MINGW_CRT,
  WINDOWS_MINGW_STRIP_DYNAMIC,
  WINDOWS_MINGW_WINPTHREADS_DYNAMIC,
  buildWindowsStage0Forwarder,
  copyWindowsHostRuntimeDlls,
  isDirectory,
  isFile,
  stageWindowsMingwLib,
  verifyWindowsCxxRuntimeImports,
  windowsCxxRuntimeDll,
  windowsMimallocImportLib,
  withWindowsCompilerLinks,
} from './compiler/windows.mjs';
import {
  HOST_TRIPLES,
  effectiveLinkOptions,
  effectiveSections,
  linkOptionLines,
  rewriteEffectiveLinkOptions,
  rewriteSinglePlatformLinkOption,
  stripLinuxRpathTokens,
  stripRpathPairs,
} from './compiler/link-options.mjs';
import { buildSupport, supportArchive } from './compiler/support.mjs';
import { VERSION_SOURCE, applyCangjieVersion, injectVersion } from './compiler/version.mjs';
import {
  H1_HEAP_DEFAULTS_OBJECT,
  H1_MIMALLOC_OBJECT,
  backendObject,
  h1HeapDefaultsBuild,
  h1MimallocBuild,
  h1PackageLinkOptions,
} from './compiler/h1-shim.mjs';

export {
  H1_HEAP_DEFAULTS_OBJECT,
  H1_MIMALLOC_OBJECT,
  HOST_TRIPLES,
  VERSION_SOURCE,
  WINDOWS_MIMALLOC_DLL,
  WINDOWS_MINGW_CORE_LIBS,
  WINDOWS_MINGW_CRT,
  WINDOWS_MINGW_STRIP_DYNAMIC,
  WINDOWS_MINGW_WINPTHREADS_DYNAMIC,
  applyCangjieVersion,
  effectiveLinkOptions,
  effectiveSections,
  h1HeapDefaultsBuild,
  h1MimallocBuild,
  h1PackageLinkOptions,
  injectVersion,
  linkOptionLines,
  rewriteEffectiveLinkOptions,
  stageWindowsMingwLib,
  verifyWindowsCxxRuntimeImports,
  withWindowsCompilerLinks,
};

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

export async function withUnixCompilerRpath(
  source,
  pkgPath,
  platformName,
  platform,
  { seed = false, host, native, darwinSdk = null },
  build,
) {
  const before = await fs.readFile(pkgPath, 'utf8');
  let temp = null;
  try {
    if (platform.os === 'linux') {
      const rpath = seed
        ? path.join(host, 'runtime/lib', platform.tuple) +
          ':' +
          path.join(native, 'third_party/llvm/lib')
        : '$ORIGIN/../runtime/lib/' + platform.tuple + ':$ORIGIN/../third_party/llvm/lib';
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
      const after = rewriteSinglePlatformLinkOption(before, platformName, (value) => {
        const trimmed = stripLinuxRpathTokens(value.split(/\s+/).filter(Boolean)).join(' ');
        if (!trimmed) return '--export-dynamic ' + rspRef;
        return trimmed.startsWith('@')
          ? '--export-dynamic ' + trimmed + ' ' + rspRef
          : trimmed + ' ' + rspRef;
      });
      await fs.writeFile(pkgPath, after);
    } else if (platform.os === 'darwin') {
      const desired = seed
        ? [
            path.join(host, 'runtime/lib', platform.tuple),
            path.join(native, 'third_party/llvm/lib'),
          ]
        : [
            '@executable_path/../runtime/lib/' + platform.tuple,
            '@executable_path/../third_party/llvm/lib',
          ];
      if (desired.some((entry) => /[\s"\r\n]/.test(entry)))
        throw Error('DARWIN_RPATH_ARGUMENT ' + desired.join(' '));
      const oldLlvm = '${CANGJIE_HOME}/third_party/llvm/lib/libLLVM.dylib';
      const newLlvm = path.join(native, 'third_party/llvm/lib/libLLVM.dylib');
      if (!seed && darwinSdk) {
        if (!effectiveLinkOptions(before, platformName).includes(oldLlvm))
          throw Error('missing Darwin LLVM link input');
        if (/[\s"\r\n]/.test(newLlvm)) throw Error('DARWIN_LLVM_ARGUMENT ' + newLlvm);
      }
      const rpathArgs = desired.flatMap((dir) => ['-rpath', dir]);
      const rewritten = rewriteEffectiveLinkOptions(before, platformName, (value) =>
        stripRpathPairs(value.split(/\s+/).filter(Boolean))
          .map((token) => (!seed && darwinSdk && token === oldLlvm ? newLlvm : token))
          .join(' '),
      );
      const after = rewriteSinglePlatformLinkOption(rewritten, platformName, (value) => {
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
  env = { ...env };
  // The commit has already been compiled into the native shim. sccache
  // fingerprints CJC* variables for every package in the workspace.
  delete env.CJCJ_COMMIT;
  if (!env.CJPM_CJC_WRAPPER?.replaceAll(';', '').trim() && env.CANGJIE_COMPILER_LAUNCHER?.trim())
    env.CJPM_CJC_WRAPPER = env.CANGJIE_COMPILER_LAUNCHER;
  // Stage2 runs the stage0 compiler on the official CMC runtime.
  if (stage !== 'stage2') return env;
  return {
    ...env,
    cjRegionSize: env.cjRegionSize?.trim() || '2048KB',
    cjExemptionThreshold: env.cjExemptionThreshold?.trim() || '1.0',
    cjGarbageThreshold: env.cjGarbageThreshold?.trim() || '0.1',
  };
}

// The official host cjpm predates launcher support and resolves cjc via PATH.
// Keep the real SDK layout intact so sccache fingerprints the actual compiler.
export function withCjpmLauncher(cjpm, env, target, build) {
  const prefix = env.CJPM_CJC_WRAPPER?.trim().split(';').filter(arg => arg.trim());
  if (!prefix?.length || process.platform === 'win32' || sync.readFileSync(cjpm).includes('CJPM_CJC_WRAPPER'))
    return build(env);
  const bin = target + '.launcher';
  ensureDir(path.dirname(bin));
  rmrf(bin);
  sync.mkdirSync(bin);
  try {
    // Pass cjpm's semicolon-separated prefix as individual literal arguments.
    const launched = { ...env, PATH: bin + path.delimiter + env.PATH };
    const args = prefix.map((value, index) => {
      const key = 'CJPM_LAUNCH_ARG_' + index;
      launched[key] = value;
      return '"$' + key + '"';
    });
    const script = `#!/bin/sh\nexec ${args.join(' ')} "$CANGJIE_HOME/bin/cjc" "$@"\n`;
    sync.writeFileSync(path.join(bin, 'cjc'), script, { mode: 0o755 });
    return build(launched);
  } finally {
    rmrf(bin);
  }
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
  const platform = sdkPlatform(options.platform);
  const platformName = platform.platform;
  const seed = options.stage === 'stage0';
  const incremental = Boolean(options.incremental);
  if (!['stage0', 'stage2', 'stage3', 'installed'].includes(options.stage))
    throw Error('invalid compiler stage ' + options.stage);
  if (incremental && seed) throw Error('--incremental is not supported for stage0');
  const darwinSdk = crossSdk && darwinX64OnArm(platform) ? crossSdk : null;
  const winCrossSdk = crossSdk && winX64OnLinux(platform) ? crossSdk : null;
  const crossTarget = darwinSdk || winCrossSdk ? HOST_TRIPLES[platformName] : null;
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
  let hostPlatformKey = platformName;
  if (darwinSdk) hostPlatformKey = 'darwin-arm64';
  else if (winCrossSdk) hostPlatformKey = 'linux-x64';
  const hostExe = crossSdk ? '' : platform.exe;
  const budget = compilerStageBudget(options.stage, platform, options.jobs);
  if (
    [parent, host, native, std]
      .filter(Boolean)
      .some((input) => out === input || out.startsWith(input + path.sep))
  )
    throw Error('stage requires a separate output');
  if (sync.existsSync(out) && sync.readdirSync(out).length)
    throw Error('stage output must be empty: ' + out);
  const win = platform.os === 'win32';
  const mingw = process.env.CJCJ_WINDOWS_TOOLCHAIN || process.env.MINGW_PATH;
  if (darwinSdk) {
    overlayDarwinStdTuple(std, sdk, platform.tuple);
    copyTree(std + '/third_party/flatbuffers/modules', sdk + '/third_party/flatbuffers/modules');
    installNative(native, out, platform);
    copyTree(std, out);
    for (const file of ['LICENSE', 'Open_Source_Software_Notice.docx'])
      copyTree(parent + '/' + file, out + '/' + file);
  } else if (winCrossSdk) {
    if (!mingw)
      throw Error(
        'CJCJ_WINDOWS_TOOLCHAIN or MINGW_PATH is required for Linux->Windows stage3 cross-build',
      );
    overlayDarwinStdTuple(std, sdk, platform.tuple);
    copyTree(std + '/third_party/flatbuffers/modules', sdk + '/third_party/flatbuffers/modules');
    stageWindowsMingwLib(path.join(sdk, 'third_party/mingw/lib'), mingw);
    installNative(native, out, platform, mingw);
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
  } else if (std) startStage(parent, host, native, std, out, platform, { winToolchain: mingw });
  const commit = runCapture('git', ['-C', source, 'rev-parse', 'HEAD']).trim();
  const shim = 'third_party/llvm/fixed-llc/cjselfhost_llvmshim.o';
  const env = {
    ...cleanSdkEnvironment(seed ? host : sdk, hostPlatformKey),
    CJCJ_COMMIT: commit,
    cjHeapSize: budget.cjHeapSize,
    ...(darwinSdk ? { CJCJ_TARGET_ARCH: 'x86_64' } : {}),
    CJCJ_LLVM_INCLUDE_DIR: path.join(native, 'third_party/llvm/include'),
    CANGJIE_BUILD_JOBS: budget.jobs,
    CJCJ_LLVM_SHIM_O: path.join(native, shim),
    ...mingwCompilerEnvironment(mingw, { winCrossSdk, win }),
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
        'cjselfhost_support.o',
        'libcjselfhost_support.a',
        'libcjselfhost_test.a',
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
      const so = host + '/runtime/lib/' + platform.tuple + '/libcangjie-runtime' + platform.shared;
      const supports =
        win ||
        runCapture('nm', [...(platform.os === 'linux' ? ['-D'] : ['-gU']), so]).includes(
          'CJ_MRT_CjRuntimeInitWithConfigV1',
        );
      if (!win) {
        const lib = path.join(
          native,
          'third_party/llvm',
          platform.llvmDirectory,
          platform.llvmLibrary,
        );
        const linkFile = path.join(source, 'runtime_shim', 'h1-' + platform.llvmLibrary);
        await fs.symlink(lib, linkFile);
        link = linkFile;
        await fs.writeFile(
          pkg,
          h1PackageLinkOptions(pkgText, {
            platform: platformName,
            source,
            linkFile: link,
            llvmLibraryFile: lib,
            hostRuntimeSupportsConfigV1: supports,
          }),
        );
      }
      // Upstream official cjc miscompiles cjcj at -O2 (CHIR generic
      // concrete-to-interface upcast loss), causing stage0 to hit signal 11
      // during stdlib bootstrap. Keep stage0 at -O1; stage2/stage3 stay at -O2.
      await fs.writeFile(manifest, withSeedOptimization(rootText));
      copyTree(path.join(native, shim), source + '/runtime_shim/cjselfhost_llvmshim.o');
      const compileEnv = shimCompileEnvironment(process.env, platform.os);
      if (win) compileEnv.MINGW_PATH = mingw;
      const archArgs = platformName === 'darwin_x86_64' ? ['-arch', 'x86_64'] : [];
      const compile = (compiler, args, launcher) =>
        run(...compilerInvocation(compiler, [...archArgs, ...args], launcher), {
          cwd: source,
          env: compileEnv,
        });
      const pic = win ? [] : ['-fPIC'];
      // Historical H1 checkouts predate the standalone backend.
      if (effectiveLinkOptions(pkgText, platformName).includes(backendObject)) {
        const cxx = env.CXX || shimCxx(compileEnv, platform.os);
        compile(
          cxx,
          [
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
          env.CMAKE_CXX_COMPILER_LAUNCHER,
        );
      }
      const heap = source + '/runtime_shim/cjc_heap_defaults.c';
      for (const name of [
        'cjc_runtime_config',
        ...(h1HeapDefaultsBuild({
          workspaceText: rootText,
          packageText: pkgText,
          platform: platformName,
          sourcePresent: sync.existsSync(heap),
        })
          ? ['cjc_heap_defaults']
          : []),
      ]) {
        const cc = env.CC || 'cc';
        compile(
          cc,
          [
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
          env.CMAKE_C_COMPILER_LAUNCHER,
        );
      }
      // The seed build bypasses build_shim.mjs. Older H1 manifests predate support.
      if (effectiveLinkOptions(pkgText, platformName).includes(supportArchive)) {
        buildSupport(source, compileEnv, { cc: env.CC || 'cc', archArgs, targetWin: win });
      }
      const mimallocSrc = source + '/runtime_shim/cjc_mimalloc.c';
      const disableMimalloc = process.env.CJCJ_DISABLE_MIMALLOC === '1';
      if (
        h1MimallocBuild({
          workspaceText: rootText,
          packageText: pkgText,
          platform: platformName,
          sourcePresent: sync.existsSync(mimallocSrc),
        })
      ) {
        const cc = env.CC || 'cc';
        const mimallocFlags = mimallocShimFlags(disableMimalloc, platform.os);
        compile(
          cc,
          [
            '-std=gnu11',
            '-O2',
            ...pic,
            ...mimallocFlags,
            '-c',
            'runtime_shim/cjc_mimalloc.c',
            '-o',
            'runtime_shim/cjc_mimalloc.o',
          ],
          env.CMAKE_C_COMPILER_LAUNCHER,
        );
      }
      if (
        win &&
        !disableMimalloc &&
        sync.existsSync(source + '/runtime_shim/cjc_mimalloc_win_shim.c') &&
        (await windowsMimallocImportLib(native))
      ) {
        const cc = env.CC || 'cc';
        compile(
          cc,
          [
            '-std=gnu11',
            '-O2',
            '-DMI_SHARED_LIB=1',
            '-Iruntime_shim/third_party/mimalloc/include',
            '-c',
            'runtime_shim/cjc_mimalloc_win_shim.c',
            '-o',
            'runtime_shim/cjc_mimalloc_win_shim.o',
          ],
          env.CMAKE_C_COMPILER_LAUNCHER,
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
      cleanSdkEnvironment(seed ? host : sdk, hostPlatformKey, env, host),
    );
    // Native Windows stage3 runs official host cjpm.exe (H) against stage2 cjc.exe (R).
    // Stage H runtime DLLs beside a temporary cjpm.exe copy so PATH serves R to cjc.exe.
    if (win && !winCrossSdk && options.stage === 'stage3') {
      cjpmStageDir = out + '.cjpm-host';
      rmrf(cjpmStageDir);
      ensureDir(cjpmStageDir);
      copyTree(cjpm, path.join(cjpmStageDir, 'cjpm.exe'));
      copyWindowsHostRuntimeDlls(host, cjpmStageDir, platform);
      cjpm = path.join(cjpmStageDir, 'cjpm.exe');
      cjpmEnv = cjpmBuildEnvironment(
        options.stage,
        cleanSdkEnvironment(sdk, hostPlatformKey, env, sdk),
      );
    }
    // cjpm --incremental checks exe existence without hashing external runtime_shim/*.o
    // or CJCJ_COMMIT; clear release/bin so the final binary always relinks fresh.
    if (incremental) rmrf(path.join(release, 'bin'));
    const build = () => withCjpmLauncher(cjpm, cjpmEnv, target, (env) =>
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
        { cwd: source, env },
      ),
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
          platformName,
          platform,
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
    copyHost(host, out, platform);
    installNative(native, out, platform, mingw);
  } else if (rebuild) copyTree(parent, out);
  if (options.runtime) {
    const rt = path.resolve(options.runtime);
    for (const rel of ['lib', 'runtime']) copyTree(rt + '/' + rel, out + '/' + rel);
    if (sync.existsSync(rt + '/include')) copyTree(rt + '/include', out + '/runtime/include');
  }
  installCompilerBinaries(out, product, platform, { seed, host, mingw });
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

// The Windows-cross stage targets MinGW from Linux; the native Windows stage uses MinGW's clang.
function mingwCompilerEnvironment(mingw, { winCrossSdk, win }) {
  if (winCrossSdk)
    return {
      CJCJ_TARGET_OS: 'win32',
      MINGW_PATH: mingw,
      CC: path.join(mingw, 'bin/x86_64-w64-mingw32-clang'),
      CXX: path.join(mingw, 'bin/x86_64-w64-mingw32-clang++'),
    };
  if (win)
    return {
      MINGW_PATH: mingw,
      CC: path.join(mingw, 'bin/clang.exe'),
      CXX: path.join(mingw, 'bin/clang++.exe'),
    };
  return {};
}

function mimallocShimFlags(disableMimalloc, os) {
  if (disableMimalloc) return ['-DCJCJ_DISABLE_MIMALLOC=1'];
  const include = '-Iruntime_shim/third_party/mimalloc/include';
  if (os === 'darwin')
    return ['-DMI_MALLOC_OVERRIDE=1', '-DMI_OSX_ZONE=1', '-DMI_OSX_INTERPOSE=0', include];
  return ['-DMI_MALLOC_OVERRIDE=1', include];
}

if (main(import.meta.url)) await assemble(parseCliArgs());
