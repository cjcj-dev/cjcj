// Two-phase Darwin stage 3: phase `staticlibs` cross-compiles every library
// build-member (all `output-type = "static"`) to Mach-O archives on a Linux host,
// and phase `link` compiles only `packages/cjc` plus runtime_shim on macOS.
// STATIC_LIB output never needs Apple `ld -r` (packages/driver/src/MachO.cj
// FinishGeneration -> GenerateArchiveTool uses the bundled llvm-ar), and none of
// the library packages expand user macros, so the Linux host needs no Darwin
// macro dylibs.
import sync from 'node:fs';
import path from 'node:path';
import { PLATFORMS } from '../lib/platforms.mjs';

export const STAGE3_PHASES = Object.freeze(['staticlibs', 'link']);
export const STAGE3_EXECUTABLE_MEMBER = 'packages/cjc';
export const DARWIN_SPLIT_PLATFORMS = Object.freeze(
  Object.fromEntries(
    Object.values(PLATFORMS)
      .filter(({ os }) => os === 'darwin')
      .map(({ key, triple }) => [key, triple]),
  ),
);
export const STATICLIBS_MANIFEST = 'cjcj-staticlibs.json';

export function validateStage3Phase(options, hostOs = process.platform) {
  const phase = options.phase;
  if (phase === undefined || phase === null || phase === '') return null;
  if (!STAGE3_PHASES.includes(phase))
    throw Error(`invalid --phase ${phase}; expected one of ${STAGE3_PHASES.join(', ')}`);
  if (options.stage !== 'stage3') throw Error(`--phase ${phase} requires --stage stage3`);
  const triple = DARWIN_SPLIT_PLATFORMS[options.platform];
  if (!triple) throw Error(`--phase ${phase} supports only ${Object.keys(DARWIN_SPLIT_PLATFORMS).join(', ')}`);
  if (phase === 'staticlibs') {
    if (hostOs !== 'linux') throw Error('--phase staticlibs cross-compiles from a Linux host');
    if (!options['staticlibs-out']) throw Error('--phase staticlibs requires --staticlibs-out <dir>');
  } else {
    if (hostOs !== 'darwin') throw Error('--phase link runs on a macOS host');
    if (!options.staticlibs) throw Error('--phase link requires --staticlibs <dir>');
  }
  return { phase, triple };
}

function tomlArray(text, key) {
  const match = new RegExp(`^(\\s*)${key}\\s*=\\s*\\[([\\s\\S]*?)\\]`, 'm').exec(text);
  if (!match) throw Error(`cjpm.toml has no ${key}`);
  return { match, values: [...match[2].matchAll(/"([^"]+)"/g)].map((m) => m[1]) };
}

export function workspaceBuildMembers(workspaceText) {
  return tomlArray(workspaceText, 'build-members').values;
}

export function staticlibMembers(workspaceText) {
  const members = workspaceBuildMembers(workspaceText);
  if (!members.includes(STAGE3_EXECUTABLE_MEMBER))
    throw Error(`build-members must include ${STAGE3_EXECUTABLE_MEMBER}`);
  return members.filter((member) => member !== STAGE3_EXECUTABLE_MEMBER);
}

function rewriteTomlArray(workspaceText, key, values) {
  const { match } = tomlArray(workspaceText, key);
  const indent = match[1];
  const body = values.map((member) => `${indent}  "${member}"`).join(',\n');
  return (
    workspaceText.slice(0, match.index) +
    `${indent}${key} = [\n${body}\n${indent}]` +
    workspaceText.slice(match.index + match[0].length)
  );
}

export function rewriteBuildMembers(workspaceText, members) {
  let rewritten = rewriteTomlArray(workspaceText, 'build-members', members);
  if (/^\s*test-members\s*=\s*\[/m.test(rewritten)) {
    const allowed = new Set(members);
    const keptTests = tomlArray(rewritten, 'test-members').values.filter((m) => allowed.has(m));
    rewritten = rewriteTomlArray(rewritten, 'test-members', keptTests);
  }
  return rewritten;
}

export function rewriteLinkPhaseWorkspace(workspaceText) {
  const only = [STAGE3_EXECUTABLE_MEMBER];
  let rewritten = rewriteTomlArray(workspaceText, 'members', only);
  rewritten = rewriteTomlArray(rewritten, 'build-members', only);
  if (/^\s*test-members\s*=\s*\[/m.test(rewritten)) {
    rewritten = rewriteTomlArray(rewritten, 'test-members', only);
  }
  return rewritten;
}

export function staticlibPackageDirs(archiveDir, manifest) {
  const dirs = new Set();
  for (const rel of manifest.files) {
    if (!rel.endsWith('.cjo') || rel.endsWith('_chir.cjo')) continue;
    dirs.add(path.resolve(archiveDir, path.posix.dirname(rel)));
  }
  const sorted = [...dirs].sort();
  if (!sorted.length) throw Error(`no staticlib .cjo directories found in ${archiveDir}`);
  return sorted;
}

function stripTomlSection(text, sectionHeader) {
  const pattern = new RegExp(`^\\s*\\[${sectionHeader.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\]\\s*$(?:\\r?\\n(?![\\t ]*\\[).*)*`, 'gm');
  return text.replace(pattern, '');
}

export function rewriteLinkPhasePackage(pkgText, triple, packageDirs) {
  if (!packageDirs.length) throw Error('phase link requires at least one staticlib package directory');
  let rewritten = stripTomlSection(pkgText, 'dependencies');
  rewritten = stripTomlSection(rewritten, 'test-dependencies');
  rewritten = stripTomlSection(rewritten, `target.${triple}.bin-dependencies`).trimEnd();
  const quoted = packageDirs.map((dir) => `    ${JSON.stringify(dir.split(path.sep).join('/'))}`).join(',\n');
  return `${rewritten}\n\n[target.${triple}.bin-dependencies]\n  path-option = [\n${quoted}\n  ]\n`;
}

export function memberOutputType(cjpmText) {
  return /^\s*output-type\s*=\s*"([^"]+)"/m.exec(cjpmText)?.[1] ?? null;
}

export function memberPackageName(cjpmText) {
  return /^\s*name\s*=\s*"([^"]+)"/m.exec(cjpmText)?.[1] ?? null;
}

// Every staticlib member must be a static archive; packages/cjc must stay the
// only executable so phase `link` has exactly one product to build.
export function checkStaticlibMembers(source, members) {
  const names = [];
  for (const member of members) {
    const text = sync.readFileSync(path.join(source, member, 'cjpm.toml'), 'utf8');
    const type = memberOutputType(text);
    if (type !== 'static') throw Error(`${member} has output-type ${type}; phase staticlibs needs static`);
    names.push(memberPackageName(text) || path.basename(member));
  }
  const cjc = memberOutputType(sync.readFileSync(path.join(source, STAGE3_EXECUTABLE_MEMBER, 'cjpm.toml'), 'utf8'));
  if (cjc !== 'executable') throw Error(`${STAGE3_EXECUTABLE_MEMBER} must be executable, found ${cjc}`);
  return names;
}

// Cross-target cjpm output lands in <target>/<triple>/release; native macOS
// output lands in <target>/release.
export function staticlibReleaseDir(targetDir, triple, { cross }) {
  return path.join(targetDir, ...(cross ? [triple] : []), 'release');
}

function walk(dir, base = dir, out = []) {
  for (const entry of sync.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) walk(file, base, out);
    else if (entry.isFile() && /\.(a|cjo)$/.test(entry.name)) out.push(path.relative(base, file).split(path.sep).join('/'));
  }
  return out.sort();
}

// Lists the .a + .cjo artifacts in a release dir and checks each package has both.
export function collectStaticlibArtifacts(releaseDir, packages) {
  const files = walk(releaseDir).filter((rel) => !rel.startsWith('bin/'));
  const missing = [];
  for (const name of packages) {
    const leaf = name.split('/').pop();
    if (!files.some((rel) => rel.endsWith('.a') && path.posix.basename(rel).includes(leaf))) missing.push(`${name}: .a`);
    if (!files.some((rel) => rel.endsWith('.cjo') && path.posix.basename(rel).startsWith(leaf))) missing.push(`${name}: .cjo`);
  }
  if (missing.length) throw Error(`staticlib outputs missing in ${releaseDir}:\n  ${missing.join('\n  ')}`);
  return files;
}

export function packStaticlibs({ releaseDir, outDir, platform, triple, packages, copyFile = sync.copyFileSync }) {
  const files = collectStaticlibArtifacts(releaseDir, packages);
  sync.mkdirSync(outDir, { recursive: true });
  for (const rel of files) {
    const dest = path.join(outDir, rel);
    sync.mkdirSync(path.dirname(dest), { recursive: true });
    copyFile(path.join(releaseDir, rel), dest);
  }
  const manifest = { version: 1, platform, triple, packages, files };
  sync.writeFileSync(path.join(outDir, STATICLIBS_MANIFEST), JSON.stringify(manifest, null, 2) + '\n');
  return manifest;
}

export function unpackStaticlibs({ archiveDir, releaseDir, platform, triple }) {
  const file = path.join(archiveDir, STATICLIBS_MANIFEST);
  if (!sync.existsSync(file)) throw Error(`missing ${STATICLIBS_MANIFEST} in ${archiveDir}`);
  const manifest = JSON.parse(sync.readFileSync(file, 'utf8'));
  if (manifest.platform !== platform || manifest.triple !== triple)
    throw Error(`staticlibs were built for ${manifest.platform}/${manifest.triple}, not ${platform}/${triple}`);
  for (const rel of manifest.files) {
    const src = path.join(archiveDir, rel);
    if (!sync.existsSync(src)) throw Error(`staticlibs archive is missing ${rel}`);
    const dest = path.join(releaseDir, rel);
    sync.mkdirSync(path.dirname(dest), { recursive: true });
    sync.copyFileSync(src, dest);
  }
  collectStaticlibArtifacts(releaseDir, manifest.packages);
  return manifest;
}
