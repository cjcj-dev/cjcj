/**
 * Native objects linked into the self-hosted compiler ("h1" shim): the LLVM
 * backend shim, heap defaults and the mimalloc allocator, plus the link
 * options that pull them into cjc.
 */

import fs from 'node:fs';
import path from 'node:path';
import { buildSupport, supportArchive } from './support.mjs';
import { sdkPlatform, shimCompileEnvironment } from '../common.mjs';
import {
  HOST_TRIPLES,
  effectiveLinkOptions,
  linkOptionLines,
  rewriteEffectiveLinkOptions,
} from './link-options.mjs';

export const backendObject = 'runtime_shim/cjc_llvm_backend.o';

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
    if (effectiveLinkOptions(text, platform).includes(supportArchive)) expected.push(supportArchive);
    const sorted = (tokens) => [...tokens].sort().join('\n');
    if (sorted(effective) !== sorted(expected))
      throw Error(
        'H1_PACKAGE_DARWIN_LINK_SET ' +
          effective.filter((token) => !expected.includes(token)).join(' '),
      );
  }
  // The seed build bypasses build_shim.mjs. Build its support library when
  // staging the native link, using the same host C toolchain as the seed.
  if (effective.includes(supportArchive) && fs.existsSync(linkFile) &&
      fs.existsSync(path.join(source, 'runtime_shim/cjselfhost_support.c'))) {
    const env = shimCompileEnvironment(process.env, native.os);
    buildSupport(source, env, { cc: env.CC || 'cc', targetWin: false });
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
