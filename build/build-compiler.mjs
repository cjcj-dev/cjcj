#!/usr/bin/env node
import fs from 'node:fs/promises';
import sync from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { buildFingerprint, prepareSourceStamps } from './lib/source-stamps.mjs';
import {
  compilerInvocation,
  copyTree,
  ensureDir,
  main,
  overlayDarwinStdTuple,
  parseCliArgs,
  repo,
  rmrf,
  run,
  runCapture,
  withDarwinWorkSdk,
} from './common.mjs';
import { compilerStageBudget } from './lib/budget.mjs';
import {
  cleanSdkEnvironment,
  requireWindowsToolchain,
  shimCompileEnvironment,
  shimCxx,
  windowsToolchain,
} from './lib/environment.mjs';
import {
  checkDarwinSignature,
  darwinCrossConfig,
  darwinCrossEnvironment,
  darwinShimEnvironment,
} from './lib/darwin-cross.mjs';
import {
  checkDarwinArch,
  crossHostOnLinux,
  darwinOnLinux,
  darwinX64OnArm,
  sdkPlatform,
  winX64OnLinux,
} from './lib/platforms.mjs';
import { installCjdbRuntime, installPluginSdk, windowsDuplicateLlvmToolDlls } from './lib/sdk-install.mjs';
import {
  WINDOWS_CXX_RUNTIME_DLLS,
  WINDOWS_MINGW_CRT,
  buildWindowsCompilerOverrideLinkOption,
  buildWindowsStage1Forwarder,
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
  rewriteEffectiveLinkOptions,
  rewriteSinglePlatformLinkOption,
  stage1LinkOptions,
  stripLinuxRpathTokens,
  stripRpathPairs,
  workspaceLinkOptions,
} from './compiler/link-options.mjs';
import {
  pgoBuildOptions,
  profileDigest,
  resolveLlvmProfdata,
  validatePgoProfile,
} from './compiler/pgo.mjs';
import { buildSupport, isValidCachedLlvmShim, shimTool } from './compiler/support.mjs';
import { CANGJIE_PASSES_ARCHIVE, SELF_HOST_LLVM_SHIM } from './package/layout.mjs';
import {
  checkStaticlibMembers,
  packStaticlibs,
  rewriteBuildMembers,
  rewriteLinkPhasePackage,
  rewriteLinkPhaseWorkspace,
  staticlibMembers,
  staticlibPackageDirs,
  staticlibReleaseDir,
  unpackStaticlibs,
  validateStage3Phase,
} from './compiler/darwin-split.mjs';

const SEMVER = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/;

// CANGJIE_VERSION is compiled into runtime_shim/cjc_runtime_config.o (read by
// packages/basic through a foreign func), exactly like CJCJ_COMMIT. Tracked
// Cangjie sources never change, so a version bump leaves every package's
// incremental/sccache state valid and only relinks bin/cjc.
export function versionDefineEnvironment(version) {
  if (!version) return {};
  if (!SEMVER.test(version)) throw new Error(`SOURCE_SDK_VERSION is not SemVer: ${version}`);
  return { CJCJ_CANGJIE_VERSION: version };
}

export function runtimeConfigDefines(env) {
  return [
    '-DCJCJ_COMMIT="' + env.CJCJ_COMMIT + '"',
    ...(env.CJCJ_CANGJIE_VERSION ? ['-DCJCJ_CANGJIE_VERSION="' + env.CJCJ_CANGJIE_VERSION + '"'] : []),
  ];
}

export function withBootstrapOptimization(config) {
  return config.replace(/^(\s*compile-option\s*=\s*")-O2(?=[\s"])/m, '$1-O1');
}

// cjcj's cjc lists --apc-split-num (since 0.0.2); the upstream C++ cjc has only --apc.
// The version string cannot tell them apart. Any probe failure counts as upstream.
export function cjcIsSelfHosted(cjc, env) {
  const result = spawnSync(cjc, ['--help'], { env, encoding: 'utf8' });
  return result.status === 0 && `${result.stdout || ''}\n${result.stderr || ''}`.includes('--apc-split-num');
}

// Upstream official cjc miscompiles cjcj at -O2 (CHIR generic
// concrete-to-interface upcast loss), causing stage1 to hit signal 11 during
// stdlib bootstrap, so only a stage1 built by upstream cjc stays at -O1. Every
// other stage is compiled by cjcj (stage2 always by our own stage1) at the
// manifest's -O2.
export function usesBootstrapO1(stage, { selfHostedHost = false } = {}) {
  return stage === 'stage1' && !selfHostedHost;
}

// Detect whether cjpm supports our first-class CLI overrides (cjcj-tools c9c85b66)
// and external link-input fingerprinting. Pinned official hostSdk 1.3.0 cjpm lacks
// these flags and uses the scoped legacy manifest-mutation fallback below.
export function cjpmSupportsCliOverrides(cjpm, env) {
  const result = spawnSync(cjpm, ['build', '--help'], { env, encoding: 'utf8' });
  const text = `${result.stdout || ''}\n${result.stderr || ''}`;
  return (
    result.status === 0 &&
    text.includes('--opt-level') &&
    text.includes('--override-compile-option') &&
    text.includes('--override-link-option')
  );
}

// cjcj seed cjpm can pipeline package compilation (start a dependent package's
// frontend while upstream codegen finishes). Older cjpm builds lack the flag.
export function cjpmSupportsCompilePipelineParallel(cjpm, env) {
  const result = spawnSync(cjpm, ['build', '--help'], { env, encoding: 'utf8' });
  return result.status === 0 && `${result.stdout || ''}\n${result.stderr || ''}`.includes('--compile-pipeline-parallel');
}

export function compilerCliOverrideArgs({
  bootstrapO1 = false, source, debug = false, linkOption = '', pgoOption = '', extraCompileOptions = [],
}) {
  const args = [];
  const compileOptions = [];
  if (bootstrapO1) {
    args.push('--opt-level', '1');
  }
  if (!debug && source) {
    const normalizedRoot = path.resolve(source).replaceAll('\\', '/');
    compileOptions.push(`--trimpath ${JSON.stringify(normalizedRoot)}`);
  }
  if (pgoOption) compileOptions.push(pgoOption);
  for (const opt of extraCompileOptions) if (opt) compileOptions.push(opt);
  if (compileOptions.length) args.push('--override-compile-option', compileOptions.join(' '));
  if (linkOption) {
    args.push('--override-link-option', linkOption);
  }
  return args;
}

export async function buildUnixCompilerOverrideLinkOption(
  source,
  pkgText,
  platformName,
  platform,
  {
    stage1 = false,
    host,
    native,
    darwinSdk = null,
    stage1LlvmRelative = null,
    legacyHost = false,
    workspaceText = null,
  },
) {
  const rootText =
    workspaceText !== null
      ? workspaceText
      : sync.existsSync(path.join(source, 'cjpm.toml'))
        ? await fs.readFile(path.join(source, 'cjpm.toml'), 'utf8')
        : '';
  const workspaceTokens = workspaceLinkOptions(rootText);
  const baseText =
    stage1 && stage1LlvmRelative
      ? stage1LinkOptions(
          pkgText,
          platform,
          stage1LlvmRelative,
          path.join(native, 'third_party/llvm', platform.llvmDirectory),
          !legacyHost,
        )
      : pkgText;
  const pkgTokens = effectiveLinkOptions(baseText, platformName);
  const tokens = [
    ...workspaceTokens.filter((token) => !pkgTokens.includes(token)),
    ...pkgTokens,
  ];
  if (platform.os === 'linux') {
    const rpath = stage1
      ? path.join(host, 'runtime/lib', platform.tuple) +
        ':' +
        path.join(native, 'third_party/llvm/lib')
      : '$ORIGIN/../runtime/lib/' + platform.tuple + ':$ORIGIN/../third_party/llvm/lib';
    if (/["\\\r\n]/.test(rpath)) throw Error('LINUX_RPATH_ARGUMENT ' + rpath);
    const temp = path.join(source, '.native-link');
    rmrf(temp);
    await fs.mkdir(temp, { recursive: true });
    await fs.writeFile(
      path.join(temp, 'linux-rpath.rsp'),
      '--disable-new-dtags\n-rpath\n"' + rpath + '"\n',
    );
    const rspRef = '@.native-link/linux-rpath.rsp';
    const trimmed = stripLinuxRpathTokens(tokens).join(' ');
    const linkOption = !trimmed
      ? '--export-dynamic ' + rspRef
      : trimmed.startsWith('@')
        ? '--export-dynamic ' + trimmed + ' ' + rspRef
        : trimmed + ' ' + rspRef;
    return { linkOption, temp };
  }
  if (platform.os === 'darwin') {
    const desired = stage1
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
    if (!stage1 && darwinSdk) {
      if (!tokens.includes(oldLlvm)) throw Error('missing Darwin LLVM link input');
      if (/[\s"\r\n]/.test(newLlvm)) throw Error('DARWIN_LLVM_ARGUMENT ' + newLlvm);
    }
    const rpathArgs = desired.flatMap((dir) => ['-rpath', dir]);
    const cleaned = stripRpathPairs(tokens).map((token) =>
      !stage1 && darwinSdk && token === oldLlvm ? newLlvm : token,
    );
    return { linkOption: [...cleaned, ...rpathArgs].join(' '), temp: null };
  }
  return { linkOption: tokens.join(' '), temp: null };
}

// cjcj-std/cmake/modules/AddCangjieSource.cmake:125-136:
// Release trims the source root; debug builds retain source locations.
export async function prepareTrimpath(
  sourceRoot,
  { debug = false, pgoOption = '', extraCompileOptions = [] } = {},
) {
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
      if (pgoOption) clean.push(pgoOption);
      for (const opt of extraCompileOptions) if (opt) clean.push(opt);
      return prefix + JSON.stringify(clean.join(' ')) + suffix;
    },
  );
  if ((pgoOption || extraCompileOptions.length) && result === text) {
    throw Error(`missing workspace compile-option in ${file}`);
  }
  await fs.writeFile(file, result);
}

export function wireAttributeHeader(source, existing = '') {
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
  const enumBlock =
    'enum class Attribute {\n' +
    wire.map((row) => '    ' + row.name + ',\n').join('') +
    '    ATTR_END\n};';
  if (
    existing &&
    /\bclass\s+AttributeInfo\s*\{/.test(existing) &&
    /enum class Attribute\s*\{[\s\S]*?\};/.test(existing)
  ) {
    return existing.replace(/enum class Attribute\s*\{[\s\S]*?\};/, enumBlock);
  }
  return (
    '#pragma once\n#include <cstdint>\n\nnamespace Cangjie::CHIR {\n' +
    enumBlock +
    '\nconstexpr std::uint64_t ATTR_SIZE = 64;\n}\n'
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

/**
 * Trees a stage1 SDK takes from the native base instead of the official host SDK.
 * copyHost never copies them and installNative installs them, so the two stay one
 * list: a tree added here can neither be dropped nor end up as a host/native mix.
 */
export const NATIVE_REPLACED_HOST_TREES = Object.freeze([
  'third_party/llvm',
  'third_party/python',
  'third_party/flatbuffers',
  'schema',
]);
/** Native-base trees installNative overlays onto the copied host SDK. */
export const NATIVE_SDK_TREES = Object.freeze([...NATIVE_REPLACED_HOST_TREES, 'tools', 'include', 'lib']);

/** Host-SDK paths (POSIX, relative) that copyHost leaves to the native base and stage1 build. */
export function copyHostExclusions(platform) {
  const owned = ['cjdb', 'chir-dis', 'LSPMacroServer'].map((name) => name + platform.exe);
  if (platform.os === 'win32')
    // The LLVM tool DLLs are the same set installCjdb drops from tools/bin (they
    // live in third_party/llvm/bin); the rest come from the native base.
    owned.push(
      ...windowsDuplicateLlvmToolDlls(platform),
      'libmimalloc.dll',
      'libxml2.dll',
      'libcangjie-frontend.dll',
      'libcangjie-lsp.dll',
    );
  return Object.freeze([
    'bin/cjc' + platform.exe,
    'bin/cjc-frontend' + platform.exe,
    'tools/lib',
    ...NATIVE_REPLACED_HOST_TREES,
    ...owned.map((name) => 'tools/bin/' + name),
  ]);
}

export function copyHost(host, out, platform) {
  const skip = new Set(copyHostExclusions(platform));
  copyTree(host, out, {
    filter: (file) => !skip.has(path.relative(host, file).split(path.sep).join('/')),
  });
}

function installNative(native, out, platform, mingw) {
  installCjdbRuntime(native, out, platform);
  for (const rel of NATIVE_SDK_TREES)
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
  { stage1 = false, host, native, darwinSdk = null },
  build,
) {
  const before = await fs.readFile(pkgPath, 'utf8');
  let temp = null;
  try {
    if (platform.os === 'linux') {
      const rpath = stage1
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
      const desired = stage1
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
      if (!stage1 && darwinSdk) {
        if (!effectiveLinkOptions(before, platformName).includes(oldLlvm))
          throw Error('missing Darwin LLVM link input');
        if (/[\s"\r\n]/.test(newLlvm)) throw Error('DARWIN_LLVM_ARGUMENT ' + newLlvm);
      }
      const rpathArgs = desired.flatMap((dir) => ['-rpath', dir]);
      const rewritten = rewriteEffectiveLinkOptions(before, platformName, (value) =>
        stripRpathPairs(value.split(/\s+/).filter(Boolean))
          .map((token) => (!stage1 && darwinSdk && token === oldLlvm ? newLlvm : token))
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

function isLinuxElfFile(file) {
  const header = Buffer.alloc(4);
  const fd = sync.openSync(file, 'r');
  try {
    return sync.readSync(fd, header, 0, 4, 0) === 4 && header.readUInt32BE(0) === 0x7f454c46;
  } finally {
    sync.closeSync(fd);
  }
}

export function installCompilerBinaries(
  out,
  product,
  platform,
  { stage1 = false, host, mingw, exec = run } = {},
) {
  const binDir = path.join(out, 'bin');
  const toolsBin = path.join(out, 'tools/bin');
  ensureDir(binDir);
  ensureDir(toolsBin);
  const cjc = path.join(binDir, 'cjc' + platform.exe);
  const stage1Image = path.join(binDir, 'cjc-stage1' + platform.exe);
  rmrf(cjc);
  rmrf(stage1Image);
  // Official H's CMC runtime (1.3.0-alpha.20261124001016) unconditionally marks
  // any mapped image named "cjc" / "cjc.exe" as FrameType::RUNTIME (unmanaged),
  // skipping GC root scanning and EH unwinding on stage1's managed frames.
  // Keep stage1's image under "cjc-stage1" (never shipped in stage2/stage3/SDK).
  const realImage = stage1 ? stage1Image : cjc;
  copyTree(product, realImage);
  // Drop .symtab/.strtab from installed Linux ELF stage2/stage3 bin/cjc;
  // stack traces resolve via .cjmetadata.func_desc and dynamic exports stay in .dynsym.
  if (
    !stage1 &&
    platform.os === 'linux' &&
    process.env.CJCJ_KEEP_COMPILER_SYMTAB !== '1' &&
    isLinuxElfFile(realImage)
  ) {
    const llvmStrip = path.join(out, 'third_party/llvm/bin/llvm-strip');
    const stripBin = sync.existsSync(llvmStrip) ? llvmStrip : 'strip';
    exec(stripBin, ['--strip-unneeded', realImage]);
  }
  if (platform.os === 'win32') {
    const keep = new Set(WINDOWS_CXX_RUNTIME_DLLS.map((name) => name.toLowerCase()));
    for (const name of sync.readdirSync(binDir)) {
      if (/\.dll$/i.test(name) && !keep.has(name.toLowerCase())) rmrf(path.join(binDir, name));
    }
    if (stage1) {
      copyWindowsHostRuntimeDlls(host, binDir, platform);
      buildWindowsStage1Forwarder(cjc, mingw);
    }
  } else if (stage1) {
    sync.symlinkSync('cjc-stage1', cjc);
  }
  const frontend = path.join(binDir, 'cjc-frontend' + platform.exe);
  const chirDis = path.join(toolsBin, 'chir-dis' + platform.exe);
  rmrf(frontend);
  rmrf(chirDis);
  if (platform.os === 'win32') {
    copyTree(realImage, frontend);
    copyTree(realImage, chirDis);
  } else {
    const targetName = stage1 ? 'cjc-stage1' : 'cjc';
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
  { winToolchain = windowsToolchain(), preserveTimestamps = false, preferHostCjpm = false } = {},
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
  copyTree(std, out, { preserveTimestamps });
  for (const legal of ['LICENSE', 'Open_Source_Software_Notice.docx'])
    copyTree(path.join(host, legal), path.join(out, legal));
  // Carry the preceding stage's compiler binaries into the new stage directory.
  // They are replaced by the newly built compiler after cjpm build completes.
  for (const rel of [
    'bin/cjc' + platform.exe,
    'bin/cjc-stage1' + platform.exe,
    'bin/cjc-frontend' + platform.exe,
    'tools/bin/chir-dis' + platform.exe,
  ]) {
    if (sync.lstatSync(path.join(parent, rel), { throwIfNoEntry: false })) {
      rmrf(path.join(out, rel));
      copyTree(path.join(parent, rel), path.join(out, rel), { preserveTimestamps });
    }
  }
  // Native runtime, stdlib and extras builds still need a runnable package
  // manager until the tools workspace installs its replacement. Full-bootstrap
  // stage 2 inherits an older seed cjpm from stage 1, so prefer host's cjpm.
  const cjpmRoots = preferHostCjpm ? [host, parent] : [parent, host];
  for (const rel of [
    'tools/bin/cjpm' + platform.exe,
    'tools/config/cangjie-repo.toml',
  ]) {
    const srcRoot = cjpmRoots.find((root) =>
      sync.lstatSync(path.join(root, rel), { throwIfNoEntry: false }),
    );
    if (srcRoot) {
      rmrf(path.join(out, rel));
      copyTree(path.join(srcRoot, rel), path.join(out, rel), { preserveTimestamps });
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
  delete env.CJCJ_CANGJIE_VERSION;
  // Stage2 runs the stage1 compiler on the official CMC runtime.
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

async function buildStage1Objects(source, native, platform, env, legacyHost, cachedShim) {
  const win = platform.os === 'win32';
  const compileEnv = shimCompileEnvironment(process.env, platform.os);
  if (win) compileEnv.MINGW_PATH = env.MINGW_PATH;
  const archArgs = platform.platform === 'darwin_x86_64' ? ['-arch', 'x86_64'] : [];
  const flags = [...archArgs, '-O2', ...(win ? [] : ['-fPIC'])];
  const options = { cwd: source, env: compileEnv };
  const cxx = env.CXX || shimCxx(compileEnv, platform.os);
  const nm = shimTool('nm', compileEnv, cxx, win);
  const shimDest = path.join(source, 'runtime_shim/cjselfhost_llvmshim.o');
  const passLibrary = process.env.CJCJ_LLVM_PASSES_LIB ||
    path.join(native, 'third_party/llvm/lib/libcjcj-llvm-passes.a');
  if (sync.existsSync(passLibrary))
    await fs.copyFile(passLibrary, path.join(source, 'runtime_shim/libcjcj-llvm-passes.a'));
  else
    throw Error('missing Cangjie LLVM pass archive: ' + passLibrary);
  if (cachedShim && sync.existsSync(cachedShim) && isValidCachedLlvmShim(nm, cachedShim, compileEnv)) {
    copyTree(cachedShim, shimDest);
  } else {
    const shimArgs = [
      ...flags, '-std=c++17', '-DNDEBUG', '-fno-rtti', '-fno-exceptions',
      '-I' + env.CJCJ_LLVM_INCLUDE_DIR,
      '-I' + path.join(source, 'llvm_passes/include'),
      '-c', 'runtime_shim/cjselfhost_llvmshim.cpp', '-o', 'runtime_shim/cjselfhost_llvmshim.o',
    ];
    run(...compilerInvocation(cxx, shimArgs, env.CMAKE_CXX_COMPILER_LAUNCHER), options);
  }
  const backend = [
    ...flags, '-std=c++17', '-DNDEBUG', '-fno-rtti', '-fno-exceptions',
    '-I' + env.CJCJ_LLVM_INCLUDE_DIR,
    '-I' + path.join(source, 'llvm_passes/include'),
    '-c', 'runtime_shim/cjc_llvm_backend.cpp', '-o', 'runtime_shim/cjc_llvm_backend.o',
  ];
  run(...compilerInvocation(cxx, backend, env.CMAKE_CXX_COMPILER_LAUNCHER), options);

  const cc = env.CC || 'cc';
  function compile(name, args) {
    const file = 'runtime_shim/' + name;
    const command = [...flags, ...args, '-c', file + '.c', '-o', file + '.o'];
    run(...compilerInvocation(cc, command, env.CMAKE_C_COMPILER_LAUNCHER), options);
  }
  compile('cjc_runtime_config', [
    '-std=c11', '-D_POSIX_C_SOURCE=200809L', ...runtimeConfigDefines(env),
  ]);
  compile('cjc_heap_defaults', ['-std=c11', ...(legacyHost ? ['-DCJCJ_LEGACY_HOST_RUNTIME'] : [])]);
  buildSupport(source, compileEnv, { cc, archArgs, targetWin: win });

  const disabled = env.CJCJ_DISABLE_MIMALLOC === '1';
  if (!win) {
    compile('cjc_mimalloc', ['-std=gnu11', ...mimallocShimFlags(disabled, platform.os)]);
  } else if (
    !disabled &&
    sync.existsSync(path.join(source, 'runtime_shim/cjc_mimalloc_win_shim.c')) &&
    (await windowsMimallocImportLib(native))
  ) {
    compile('cjc_mimalloc_win_shim', [
      '-std=gnu11', '-DMI_SHARED_LIB=1', '-Iruntime_shim/third_party/mimalloc/include',
    ]);
  }
}

async function assemble(options) {
  const platform = sdkPlatform(options.platform);
  const source = path.resolve(options.source || repo);
  if (options.thinlto !== undefined) {
    if (options.thinlto !== true) throw Error('--thinlto takes no value');
    if (options.stage !== 'stage3' || platform.os !== 'linux')
      throw Error('--thinlto requires a Linux stage3 build');
  }
  const pgo = pgoBuildOptions(options, { repoRoot: source, platformKey: platform.key });
  if (pgo) {
    const tool = resolveLlvmProfdata(options['llvm-profdata'], [options.native, options.sdk, options['host-sdk']]);
    if (pgo.profileFile) {
      validatePgoProfile(pgo.profileFile, tool);
      pgo.profileDigest = profileDigest(pgo.profileFile);
    }
  }
  const split = validateStage3Phase(options);
  // Phase staticlibs cross-compiles from Linux, so like the Windows cross path it
  // needs a work SDK with the Darwin final-std tuple overlaid on the Linux stage2.
  if (split?.phase === 'staticlibs')
    return withDarwinWorkSdk(
      path.resolve(options.sdk),
      path.resolve(options.out) + '.stage2-',
      (sdk) => assembleStage(options, sdk, pgo, split),
    );
  if (options.stage === 'stage3' && (darwinX64OnArm(platform) || crossHostOnLinux(platform)))
    return withDarwinWorkSdk(
      path.resolve(options.sdk),
      path.resolve(options.out) + '.stage2-',
      (sdk) => assembleStage(options, sdk, pgo, split),
    );
  return assembleStage(options, null, pgo, split);
}

/**
 * The machine that runs the compilers of a stage, which is not the --platform target when
 * Apple Silicon builds darwin-x64, or Linux builds windows-x64 or Darwin (fully or the staticlibs).
 */
export function stageHostPlatformKey(platformName, { darwinSdk, winCrossSdk, staticlibsSdk, linuxDarwinSdk, arch = process.arch } = {}) {
  if (darwinSdk) return 'darwin-arm64';
  if (winCrossSdk) return 'linux-x64';
  if (staticlibsSdk || linuxDarwinSdk) return arch === 'arm64' ? 'linux-aarch64' : 'linux-x64';
  return platformName;
}

async function assembleStage(options, crossSdk, pgo, split = null) {
  const platform = sdkPlatform(options.platform);
  const platformName = platform.platform;
  const stage1 = options.stage === 'stage1';
  const incremental = Boolean(options.incremental);
  if (!['stage1', 'stage2', 'stage3', 'installed'].includes(options.stage))
    throw Error('invalid compiler stage ' + options.stage);
  if (incremental && stage1) throw Error('--incremental is not supported for stage1');
  const winCrossSdk = crossSdk && winX64OnLinux(platform) ? crossSdk : null;
  const staticlibsSdk = crossSdk && split?.phase === 'staticlibs' ? crossSdk : null;
  const linuxDarwinSdk = crossSdk && !staticlibsSdk && darwinOnLinux(platform) ? crossSdk : null;
  const darwinSdk = linuxDarwinSdk || (crossSdk && darwinX64OnArm(platform) ? crossSdk : null);
  let crossTarget = null;
  if (darwinSdk || winCrossSdk) crossTarget = HOST_TRIPLES[platformName];
  else if (staticlibsSdk) crossTarget = split.triple;
  const host = path.resolve(options['host-sdk'] || options.sdk);
  const parent = path.resolve(options.sdk || host);
  const out = path.resolve(options.out);
  const source = path.resolve(options.source || repo);
  const native = path.resolve(options.stage === 'installed' ? parent : options.native);
  const target = path.resolve(options['target-dir'] || out + '.target');
  const release = path.join(target, ...(crossTarget ? [crossTarget] : []), 'release');
  const rebuild = options.stage === 'installed';
  const std = !stage1 && !rebuild ? path.resolve(options.std) : null;
  const sdk = crossSdk || (std ? out : parent);
  const hostPlatformKey = stageHostPlatformKey(platformName, {
    darwinSdk: linuxDarwinSdk ? null : darwinSdk, winCrossSdk, staticlibsSdk, linuxDarwinSdk,
  });
  const hostExe = crossSdk ? '' : platform.exe;
  // RAM, swap and CPUs belong to the build host, never to the cross target.
  const budget = compilerStageBudget(options.stage, sdkPlatform(hostPlatformKey), options.jobs);
  if (
    [parent, host, native, std]
      .filter(Boolean)
      .some((input) => out === input || out.startsWith(input + path.sep))
  )
    throw Error('stage requires a separate output');
  if (sync.existsSync(out) && sync.readdirSync(out).length)
    throw Error('stage output must be empty: ' + out);
  if (pgo?.generateDir) await fs.mkdir(pgo.generateDir, { recursive: true });
  const win = platform.os === 'win32';
  const mingw = windowsToolchain();
  const darwinCross = linuxDarwinSdk ? darwinCrossConfig(platform, out + '.work') : null;
  if (darwinSdk) {
    overlayDarwinStdTuple(std, sdk, platform.tuple);
    copyTree(std + '/third_party/flatbuffers/modules', sdk + '/third_party/flatbuffers/modules');
    installNative(native, out, platform);
    copyTree(std, out);
    for (const file of ['LICENSE', 'Open_Source_Software_Notice.docx'])
      copyTree(parent + '/' + file, out + '/' + file);
  } else if (staticlibsSdk) {
    // Only .a + .cjo outputs are produced; nothing is installed into --out.
    // Sharded final-std artifacts contain only modules/<tuple> (no lib/ or runtime/lib/).
    copyTree(path.join(std, 'modules', platform.tuple), path.join(sdk, 'modules', platform.tuple));
    for (const dir of ['lib/' + platform.tuple, 'runtime/lib/' + platform.tuple, 'third_party/flatbuffers/modules']) {
      const srcDir = path.join(std, dir);
      if (isDirectory(srcDir)) copyTree(srcDir, path.join(sdk, dir));
    }
  } else if (winCrossSdk) {
    requireWindowsToolchain('Linux->Windows stage3 cross-build');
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
  } else if (std) {
    startStage(parent, host, native, std, out, platform, {
      winToolchain: mingw,
      preserveTimestamps: incremental,
      preferHostCjpm: options.stage === 'stage2',
    });
  }
  const commit = runCapture('git', ['-C', source, 'rev-parse', 'HEAD']).trim();
  const shim = path.join(native, SELF_HOST_LLVM_SHIM);
  const stageEnv = cleanSdkEnvironment(stage1 ? host : sdk, hostPlatformKey);
  const env = {
    ...(darwinCross ? darwinCrossEnvironment(darwinCross, stageEnv) : stageEnv),
    CJCJ_COMMIT: commit,
    ...(!stage1 ? versionDefineEnvironment(options.version) : {}),
    cjHeapSize: budget.cjHeapSize,
    ...(darwinCross ? darwinShimEnvironment(darwinCross) : {}),
    ...(darwinSdk && !darwinCross ? { CJCJ_TARGET_ARCH: 'x86_64' } : {}),
    CJCJ_LLVM_INCLUDE_DIR: path.join(native, 'third_party/llvm/include'),
    CJCJ_LLVM_LIBRARY_DIR: path.join(native, 'third_party/llvm/lib'),
    LLVM_VERSION: platform.llvmVersion,
    CANGJIE_BUILD_JOBS: budget.jobs,
    CJCJ_LLVM_SHIM_O: shim,
    ...(darwinSdk || winCrossSdk ? crossPassesEnvironment(native) : {}),
    ...mingwCompilerEnvironment(mingw, { winCrossSdk, win }),
  };
  const files = [
    'cjpm.toml',
    'cjpm.lock',
    'packages/cjc/cjpm.toml',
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
  // Stage 1 links these fixed paths in the checkout. Move existing objects aside so
  // even a failed compiler cannot overwrite objects belonging to the caller.
  const shimDir = path.join(source, 'runtime_shim');
  const backup = stage1 ? await fs.mkdtemp(path.join(shimDir, '.stage1-')) : null;
  const objects = [];
  let link;
  let cjpmStageDir = null;
  let cliTempDir = null;
  try {
    let cjpm = path.join(host, 'tools/bin/cjpm' + hostExe);
    let cjpmEnv = cjpmBuildEnvironment(
      options.stage,
      cleanSdkEnvironment(stage1 ? host : sdk, hostPlatformKey, env, host),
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
    // Compiler launchers may cache by argument path without hashing the profile.
    if (pgo?.profileFile) {
      delete cjpmEnv.CJPM_CJC_WRAPPER;
      delete cjpmEnv.CANGJIE_COMPILER_LAUNCHER;
    }
    const useCliOverrides = cjpmSupportsCliOverrides(cjpm, cjpmEnv);
    const pipelineParallel =
      options.bootstrap === 'seed' || cjpmSupportsCompilePipelineParallel(cjpm, cjpmEnv);
    const bootstrapO1 = usesBootstrapO1(options.stage, {
      selfHostedHost: stage1 && cjcIsSelfHosted(path.join(host, 'bin/cjc' + hostExe), cjpmEnv),
    });
    let legacyHost = false;
    let stage1LlvmRelative = null;
    if (stage1) {
      for (const name of [
        'cjselfhost_support.o',
        'libcjselfhost_support.a',
        'libcjselfhost_test.a',
        'cjselfhost_llvmshim.o',
        'cjc_llvm_backend.o',
        'libcjcj-llvm-passes.a',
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
      // Probe the seed SDK binary for the legacy ABI. No runtime source checkout is needed.
      if (platform.os === 'linux') {
        legacyHost = !runCapture('nm', [
          '-D', path.join(host, 'runtime/lib', platform.tuple, 'libcangjie-runtime.so'),
        ]).includes('CJ_MRT_CjRuntimeInitWithConfigV1');
      } else if (platform.os === 'win32') {
        const hostRuntime = path.join(host, 'runtime/lib', platform.tuple, 'libcangjie-runtime.dll');
        const readobj = [
          path.join(mingw, 'bin/llvm-readobj' + hostExe),
          path.join(native, 'third_party/llvm/bin/llvm-readobj' + hostExe),
        ].find(isFile);
        legacyHost = !readobj || !isFile(hostRuntime) || !runCapture(readobj, [
          '--coff-exports', hostRuntime,
        ]).includes('CJ_MRT_CjRuntimeInitWithConfigV1');
      }
      if (!win) {
        const directory = path.join(native, 'third_party/llvm', platform.llvmDirectory);
        stage1LlvmRelative = 'runtime_shim/stage1-' + platform.llvmLibrary;
        const linkFile = path.join(source, stage1LlvmRelative);
        await fs.symlink(path.join(directory, platform.llvmLibrary), linkFile);
        link = linkFile;
        if (!useCliOverrides) {
          await fs.writeFile(
            pkg,
            stage1LinkOptions(pkgText, platform, stage1LlvmRelative, directory, !legacyHost),
          );
        }
      }
      if (!useCliOverrides && bootstrapO1) {
        await fs.writeFile(manifest, withBootstrapOptimization(rootText));
      }
      await buildStage1Objects(source, native, platform, env, legacyHost, shim);
    } else {
      // Stamp the checkout before the build edits tracked version metadata.
      // Phase staticlibs links nothing, so it skips the host-specific runtime_shim objects.
      if (split?.phase !== 'staticlibs')
        run(process.execPath, [source + '/runtime_shim/build_shim.mjs'], { cwd: source, env });
      if (options.version) console.log(`Selfhost CANGJIE_VERSION=${options.version} (runtime_shim/cjc_runtime_config.o)`);
    }
    if (split) {
      const members = staticlibMembers(saved[0][1].toString());
      checkStaticlibMembers(source, members);
      if (split.phase === 'staticlibs') {
        // Drop packages/cjc so no Mach-O link (Apple ld) is attempted on Linux.
        await fs.writeFile(manifest, rewriteBuildMembers(await fs.readFile(manifest, 'utf8'), members));
      } else {
        // Seed the native release dir with the Linux-built Darwin archives and
        // interfaces (retained for share/cjcj/cjo), and point packages/cjc at
        // those prebuilt libraries via bin-dependencies.path-option so cjpm
        // compiles only packages/cjc and links bin/cjc without recompiling the
        // 19 library packages on macOS.
        const archiveDir = path.resolve(options.staticlibs);
        const unpacked = unpackStaticlibs({
          archiveDir,
          releaseDir: release,
          platform: platformName,
          triple: split.triple,
        });
        await fs.writeFile(manifest, rewriteLinkPhaseWorkspace(await fs.readFile(manifest, 'utf8')));
        await fs.writeFile(
          pkg,
          rewriteLinkPhasePackage(
            await fs.readFile(pkg, 'utf8'),
            split.triple,
            staticlibPackageDirs(archiveDir, unpacked),
          ),
        );
      }
    }
    const useIncremental = incremental && split?.phase !== 'link';
    const pgoOption = pgo?.compileOption;
    // Stage-2 compiles using Stage-1 (default --runtime-abi=cangjie on Linux)
    // against bootstrap-stdlib-rebuild, which still links Stage-0 OFF runtime
    // until Stage-2 builds the pure-Cangjie ON selfhost runtime right afterward.
    const extraCompileOptions = options.stage === 'stage2' ? ['--runtime-abi=legacy-c'] : [];
    // Keep the key=value pair together in both cjpm option parsers.
    if (options.thinlto) extraCompileOptions.push(JSON.stringify('--lto=thin'));
    // The 0.0.7 seed predates package-qualified $devirt$ clones (8b170ba1d3).
    if (stage1 && !bootstrapO1) extraCompileOptions.push('--fno-chir-devirtualization');
    if (!useCliOverrides) {
      if (!win) await prepareTrimpath(source, { pgoOption, extraCompileOptions });
      // Legacy cjpm cannot track changes to the native shim or CJCJ_COMMIT.
      if (useIncremental) rmrf(path.join(release, 'bin'));
    }
    const build = (extraArgs = []) => withCjpmLauncher(cjpm, cjpmEnv, target, (env) =>
      run(
        cjpm,
        [
          'build',
          ...(useIncremental ? ['--incremental'] : []),
          ...(pipelineParallel ? ['--compile-pipeline-parallel'] : []),
          ...(crossTarget ? ['--target', crossTarget] : []),
          '--target-dir',
          target,
          '-j',
          budget.jobs,
          ...extraArgs,
        ],
        { cwd: source, env },
      ),
    );
    // cjpm --incremental decides from source mtimes alone. Give content-identical
    // package directories the mtimes cjpm last saw so a restored target cache is
    // reused, but only when the compiler binaries, stdlib interfaces and cjpm
    // manifests are byte-identical; LLVM and runtime identity come from the
    // workflow cache keys that select the target cache.
    const sourceStamps = useIncremental
      ? prepareSourceStamps({
          root: source,
          targetDir: target,
          fingerprint: () => buildFingerprint({
            root: source,
            toolDirs: [path.join(parent, 'bin'), ...(crossSdk ? [path.join(crossSdk, 'bin')] : [])],
            interfaceDirs: [std || parent],
            description: {
              stage: options.stage, platform: platformName, crossTarget,
              pgo: pgoOption ? { option: pgoOption, profileDigest: pgo?.profileDigest || null } : null,
              cliOverrides: Boolean(useCliOverrides), bootstrapO1, extraCompileOptions,
            },
          }),
        })
      : null;
    try {
      if (useCliOverrides) {
        let linkOption;
        if (win) {
          cliTempDir = path.join(source, '.native-link');
          rmrf(cliTempDir);
          linkOption = await buildWindowsCompilerOverrideLinkOption(source, native, mingw, cliTempDir, {
            supportsConfigV1: !legacyHost,
          });
        } else {
          const unixOverride = await buildUnixCompilerOverrideLinkOption(
            source,
            saved[2][1].toString(),
            platformName,
            platform,
            {
              stage1,
              host,
              native,
              darwinSdk,
              stage1LlvmRelative,
              legacyHost,
              workspaceText: saved[0][1].toString(),
            },
          );
          linkOption = unixOverride.linkOption;
          cliTempDir = unixOverride.temp;
        }
        await build(
          compilerCliOverrideArgs({
            bootstrapO1,
            source,
            linkOption,
            pgoOption,
            extraCompileOptions,
          }),
        );
      } else if (win) {
        await withWindowsCompilerLinks(source, native, mingw, build, {
          prepareWorkspace: (workspace) => prepareTrimpath(workspace, { pgoOption, extraCompileOptions }),
          supportsConfigV1: !legacyHost,
        });
      } else {
        await withUnixCompilerRpath(
          source,
          pkg,
          platformName,
          platform,
          { stage1, host, native, darwinSdk },
          build,
        );
      }
      sourceStamps?.commit();
    } finally {
      if (cliTempDir) rmrf(cliTempDir);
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
      if (before === null) {
        await fs.rm(file, { force: true });
        continue;
      }
      // Windows staging already restored the original, possibly read-only, manifest.
      if (win && isFile(file) && (await fs.readFile(file)).equals(before)) continue;
      await fs.writeFile(file, before);
    }
  }
  if (split?.phase === 'staticlibs') {
    const packages = checkStaticlibMembers(source, staticlibMembers(saved[0][1].toString()));
    const manifestOut = packStaticlibs({
      releaseDir: staticlibReleaseDir(target, split.triple, { cross: true }),
      outDir: path.resolve(options['staticlibs-out']),
      platform: platformName,
      triple: split.triple,
      packages,
    });
    console.log(`Packed ${manifestOut.files.length} Darwin staticlib outputs for ${manifestOut.packages.length} packages`);
    return manifestOut;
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
  if (stage1) {
    copyHost(host, out, platform);
    installNative(native, out, platform, mingw);
  } else if (rebuild) copyTree(parent, out);
  if (options.runtime) {
    const rt = path.resolve(options.runtime);
    for (const rel of ['lib', 'runtime']) copyTree(rt + '/' + rel, out + '/' + rel);
    if (sync.existsSync(rt + '/include')) copyTree(rt + '/include', out + '/runtime/include');
  }
  installCompilerBinaries(out, product, platform, { stage1, host, mingw });
  if (!stage1) {
    installPluginSdk(source, out, platform, cleanSdkEnvironment(crossSdk || out, hostPlatformKey, env), {
      compiler: path.join(crossSdk || out, 'bin', 'cjc' + hostExe),
    });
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
    if (darwinSdk) {
      const arch = platform.arch === 'arm64' ? 'arm64' : 'x86_64';
      for (const rel of ['bin/cjc', ...shimObjects.map((obj) => 'share/cjcj/' + obj)])
        checkDarwinArch(out + '/' + rel, arch, { thin: true, lipo: darwinCross?.lipo });
      // ld64.lld signs arm64 images itself and nothing edits cjc after the link.
      if (darwinCross) checkDarwinSignature(out + '/bin/cjc', darwinCross);
    }
    const schema = 'schema/StdxChirFormat.fbs';
    const header = out + '/include/cangjie/CHIR/IR/AttributeInfo.h';
    copyTree(source + '/' + schema, out + '/' + schema);
    ensureDir(path.dirname(header));
    const existingHeader = sync.existsSync(header) ? await fs.readFile(header, 'utf8') : '';
    await fs.writeFile(
      header,
      wireAttributeHeader(
        await fs.readFile(source + '/packages/chir/src/Enums.cj', 'utf8'),
        existingHeader,
      ),
    );
    ensureDir(out + '/include/flatbuffers');
    run(
      (crossSdk || native) + '/third_party/flatbuffers/bin/flatc' + hostExe,
      ['--no-warnings', '-c', '-o', out + '/include/flatbuffers', out + '/' + schema],
      { env },
    );
  }
}

// CANGJIE_HOME is the build host's SDK in a cross build, so its passes archive has the wrong format.
function crossPassesEnvironment(native) {
  const passes = path.join(native, CANGJIE_PASSES_ARCHIVE);
  sync.accessSync(passes);
  return { CJCJ_LLVM_PASSES_LIB: passes };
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
