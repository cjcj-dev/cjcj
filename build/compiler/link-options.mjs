// CJPM combines [package] link options with the selected [target.<triple>].
import path from 'node:path';
import { PLATFORMS } from '../lib/platforms.mjs';

/** Target triple per underscore platform name (e.g. linux_x86_64), not the hyphen key. */
export const HOST_TRIPLES = Object.freeze(
  Object.fromEntries(Object.values(PLATFORMS).map(({ platform, triple }) => [platform, triple])),
);

const LINK = /^\s*link-option\s*=\s*"([^"\r\n]*)"/;

function linkOptionLines(text) {
  const rows = [];
  let section = '';
  for (const line of text.split('\n')) {
    const header = /^\s*\[([^\]]+)\]\s*$/.exec(line);
    if (header) section = header[1].trim();
    const match = LINK.exec(line);
    if (match) rows.push({ section, value: match[1] });
  }
  return rows;
}

function effectiveSections(platform) {
  const triple = HOST_TRIPLES[platform];
  if (!triple) throw new Error('CJC_LINK_PLATFORM ' + platform);
  return ['package', 'target.' + triple];
}

export function workspaceLinkOptions(text) {
  return linkOptionLines(text)
    .filter((row) => row.section === 'workspace')
    .flatMap((row) => row.value.split(/\s+/).filter(Boolean));
}

export function effectiveLinkOptions(text, platform) {
  const wanted = effectiveSections(platform);
  return linkOptionLines(text)
    .filter((row) => wanted.includes(row.section))
    .flatMap((row) => row.value.split(/\s+/).filter(Boolean));
}

export function stripRpathPairs(tokens) {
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

export function stripLinuxRpathTokens(tokens) {
  return stripRpathPairs(tokens).filter((token) => token !== '--disable-new-dtags');
}

// Stage 1 runs the host SDK but links the checkout's native LLVM. Returns the link tokens.
export function stage1LinkOptions(text, platform, link, nativeDirectory, supportsConfigV1) {
  if (!path.isAbsolute(nativeDirectory) || /\s/.test(nativeDirectory))
    throw Error('invalid stage1 LLVM directory: ' + nativeDirectory);
  const hostDirectory = '${CANGJIE_HOME}/third_party/llvm/' + platform.llvmDirectory;
  const hostLibrary = hostDirectory + '/' + platform.llvmLibrary;
  const dynamicHostLibrary = platform.os === 'linux'
    ? hostDirectory + '/libLLVM.so.${LLVM_VERSION}'
    : platform.os === 'win32'
      ? hostDirectory + '/libLLVM-${LLVM_VERSION}.dll'
      : hostLibrary;
  const flags = effectiveLinkOptions(text, platform.platform);
  if (flags.filter((token) => token === hostLibrary || token === dynamicHostLibrary).length !== 1)
    throw Error('expected one stage1 LLVM link input');
  const effective = flags
    .filter((token) => supportsConfigV1 || token !== '--wrap=CJ_MRT_CjRuntimeInitWithConfigV1')
    .map((token) => {
      if (token === hostLibrary || token === dynamicHostLibrary) return link;
      return token === hostDirectory ? nativeDirectory : token;
    });
  if (effective.some((token) => token.includes('${CANGJIE_HOME}/third_party/llvm')))
    throw Error('unexpected stage1 host LLVM reference');
  if (platform.os === 'darwin') {
    const expected = [
      'runtime_shim/cjselfhost_llvmshim.o', 'runtime_shim/cjc_llvm_backend.o',
      'runtime_shim/libcjselfhost_support.a', 'runtime_shim/cjc_heap_defaults.o',
      'runtime_shim/cjc_mimalloc.o',
      // The Cangjie pass archive is linked from both [package] and the Darwin target section.
      'runtime_shim/libcjcj-llvm-passes.a', 'runtime_shim/libcjcj-llvm-passes.a',
      '-headerpad_max_install_names', '-export_dynamic', link, '-lc++', '-rpath', nativeDirectory,
    ];
    if ([...effective].sort().join('\n') !== [...expected].sort().join('\n'))
      throw Error('unexpected Darwin stage1 link options: ' + effective.join(' '));
  }
  return effective;
}
