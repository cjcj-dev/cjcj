/**
 * Reading and rewriting the `link-option` entries of cjpm.toml manifests.
 *
 * cjpm.toml declares linker flags per platform section ([target.<platform>.
 * bin-dependencies] / [package] ...). Stage builds need the effective list for
 * one platform and occasionally rewrite single values in place (rpath and
 * LLVM library selection) without reformatting the rest of the manifest.
 */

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
