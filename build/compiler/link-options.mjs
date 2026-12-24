// CJPM combines [package] link options with the selected [target.<triple>].
import path from 'node:path';
import { PLATFORMS } from '../lib/platforms.mjs';

/** Target triple per underscore platform name (e.g. linux_x86_64), not the hyphen key. */
export const HOST_TRIPLES = Object.freeze(
  Object.fromEntries(Object.values(PLATFORMS).map(({ platform, triple }) => [platform, triple])),
);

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

// Rewrite the effective link-option lines for platform; others stay verbatim.
export function rewriteEffectiveLinkOptions(text, platform, rewrite) {
  const wanted = effectiveSections(platform);
  return rewriteRows(text, linkOptionLines(text).filter((row) => wanted.includes(row.section)), rewrite);
}

function rewriteRows(text, rows, update) {
  let result = '';
  let last = 0;
  for (const row of rows) {
    result += text.slice(last, row.start) + row.prefix + JSON.stringify(update(row.value));
    last = row.end;
  }
  return result + text.slice(last);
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

export function rewriteSinglePlatformLinkOption(text, platform, update) {
  const [, targetSection] = effectiveSections(platform);
  const rows = linkOptionLines(text);
  const hasSection = (name) => rows.some((row) => row.section === name);
  const section = [targetSection, 'package'].find(hasSection) ?? null;
  if (!section) {
    return (
      text.replace(/\n*$/, '\n') +
      `[${targetSection}]\n  link-option = ${JSON.stringify(update(''))}\n`
    );
  }
  return rewriteRows(text, rows.filter((row) => row.section === section), update);
}

// Stage 1 runs the official SDK but links the checkout's native LLVM.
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
  const rewritten = rewriteEffectiveLinkOptions(text, platform.platform, (value) =>
    value.split(/\s+/)
      .filter((token) => supportsConfigV1 || token !== '--wrap=CJ_MRT_CjRuntimeInitWithConfigV1')
      .map((token) => {
        if (token === hostLibrary || token === dynamicHostLibrary) return link;
        return token === hostDirectory ? nativeDirectory : token;
      })
      .join(' '),
  );
  const effective = effectiveLinkOptions(rewritten, platform.platform);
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
  return rewritten;
}
