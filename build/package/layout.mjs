/**
 * Packaged (user-facing) SDK layout policy, aligned with the official Cangjie
 * release layout:
 *  - no build-internal handoffs (`share/cjcj` CJO/runtime-shim objects, logs);
 *  - stdx ships as one standalone `cjcj-stdx-<version>-<host>.zip` per host
 *    (`<tuple>/{static,dynamic}/stdx` at the zip root), never inside the SDK;
 *  - the wasm32 stdx is static only and the same for every host, so all four
 *    tuples ship in one `cjcj-stdx-<version>-wasm.zip`;
 *  - hle parser assets live in `tools/dtsparser/` without a bundled Node.js
 *    binary or `node_modules`;
 *  - the embedded Python keeps only what LLDB/cjdb loads at runtime;
 *  - the self-host LLVM handoffs (`third_party/llvm/{include,runtime_shim}`) stay
 *    out of user SDKs; only the internal `--profile ci` SDK keeps them.
 * Packaged SDKs are staged from an explicit install allowlist
 * (PACKAGED_SDK_MANIFEST), never by copying the host SDK and subtracting.
 */
import fs from 'node:fs';
import path from 'node:path';
import { copyTree, ensureDir, loadPins, rmrf, run, sha256File, tar } from '../common.mjs';
import { RELEASE_TARGETS, crossTuples } from '../lib/platforms.mjs';
import { wasip2Files } from '../wasip2/layout.mjs';
import { wasip3Files } from '../wasip3/layout.mjs';

const toPosix = (rel) => rel.split(path.sep).join('/');

const NODE_BINARIES = Object.freeze(['tools/bin/node', 'tools/bin/node.exe']);
const HLE_PARSER = 'tools/dtsparser';
/** SDK-relative path passed by the Darwin driver (`cjc -g`) to `codesign --entitlements`. */
export const DARWIN_ENTITLEMENT_PATH = 'lib/entitlement.plist';
/** build-llvm.mjs writes the prebuilt shim here, in the native base and every SDK built on it. */
export const SELF_HOST_LLVM_SHIM = 'third_party/llvm/runtime_shim/cjselfhost_llvmshim.o';
/** Static pass archive (~54 MB) that build-compiler.mjs links into cjc: CI-only handoff. */
export const CANGJIE_PASSES_ARCHIVE = 'third_party/llvm/lib/libcjcj-llvm-passes.a';
/**
 * LLVM headers and the prebuilt cjselfhost_llvmshim.o that build-compiler.mjs reads
 * from its parent SDK (CJCJ_LLVM_INCLUDE_DIR, CJCJ_LLVM_SHIM_O) to relink the
 * self-hosted compiler. Official SDKs ship neither. The internal `--profile ci` SDK
 * keeps them: ci.yml rebuilds the compiler on top of it with `--stage installed`,
 * where the parent SDK is also the native input. They sit outside
 * PACKAGED_SDK_MANIFEST, so only stagePackagedSdk(..., { ci: true }) installs them.
 */
export const SELF_HOST_LLVM_HANDOFFS = Object.freeze([
  'third_party/llvm/include',
  // User SDKs keep libcjcj-llvm-passes-plugin.{so,dylib,dll}, which the driver loads for opt/LTO.
  CANGJIE_PASSES_ARCHIVE,
  path.posix.dirname(SELF_HOST_LLVM_SHIM),
]);

/** Official layout: tools/dtsparser/{analysis.js,download-binary.js,package.json}, plus our cjbind.json. */
export const DTSPARSER_FILES = Object.freeze(['analysis.js', 'download-binary.js', 'package.json']);

// npm postinstall runs after packaging has dropped node_modules, so HLE's
// downloader fetches cjbind again. cjbind.json gives it the asset Prepare used.
function cjbindConfig(platform) {
  const { cjbind } = loadPins().toolchains;
  if (platform.key === 'darwin-x64')
    return { unsupportedMessage: `No Intel Mac cjbind release. Build ${cjbind['darwin-x64-source'].url} at ${cjbind.version} and pass its path to hle -b.` };
  const pin = cjbind[platform.key];
  return {
    releaseTag: cjbind.version,
    binaryUrls: { [platform.os]: pin.url },
    binarySha256: { [platform.os]: pin.sha256 },
    allowedDownloadHosts: ['github.com', 'release-assets.githubusercontent.com'],
  };
}

function stageDtsParser(parser, sdk, platform) {
  if (!fs.existsSync(parser)) {
    if (fs.existsSync(path.join(sdk, 'tools/bin/hle' + platform.exe))) throw Error('hle parser is missing: ' + parser);
    return;
  }
  const dest = path.join(sdk, HLE_PARSER);
  ensureDir(dest);
  for (const name of DTSPARSER_FILES) {
    const from = path.join(parser, name);
    if (!fs.existsSync(from)) continue;
    fs.copyFileSync(from, path.join(dest, name));
    if (name === 'download-binary.js')
      fs.writeFileSync(path.join(dest, 'cjbind.json'), JSON.stringify(cjbindConfig(platform), null, 2) + '\n');
  }
}

/**
 * User-facing SDK install manifest.  Every path copied from a host SDK is named
 * here, so build handoffs added to the host tree (share/, .host/, stdx/, LLVM
 * headers, the self-host shim, scratch directories, ...) remain outside the
 * package by default.  stagePackagedSdk copies only HLE's own parser files from
 * tools/dtsparser, not the node_modules and dependency manifest next to them.
 */
export const PACKAGED_SDK_MANIFEST = Object.freeze({
  files: Object.freeze([
    'LICENSE',
    'Open_Source_Software_Notice.docx',
    'NOTICE',
    'README.md',
    'envsetup.sh',
    'envsetup.bat',
    'envsetup.ps1',
  ]),
  directories: Object.freeze([
    'bin',
    'lib',
    'modules',
    'runtime/include',
    'runtime/lib',
    'schema',
    'third_party/mingw',
    'third_party/llvm/bin',
    'third_party/llvm/lib',
    'third_party/python',
    'tools/bin',
    'tools/config',
    'tools/lib',
    'tools/share/java',
  ]),
});

const PYTHON_ROOT = 'third_party/python/';
// Stdlib packages LLDB/cjdb never import (POSIX lib/python3.X/<name>, Windows Lib/<name>).
const PYTHON_DEAD_STDLIB = new Set([
  'test',
  'idlelib',
  'tkinter',
  'turtledemo',
  'ensurepip',
  'lib2to3',
  'pydoc_data',
  'unittest',
]);
// build/build-llvm.mjs (bundlePythonAndLldb) installs the LLDB Python bindings
// into site-packages; cjdb's `script` command imports them, so they stay while
// everything else in site-packages (pip, setuptools, ...) is dropped. Only LLVM 15 native bases
// have six.py; LLVM 23 LLDB neither ships nor imports it.
const LLDB_SITE_PACKAGES = new Set(['lldb', 'six.py']);
const prunedSitePackage = (entries) =>
  entries.length > 0 && !LLDB_SITE_PACKAGES.has(entries[0]);
// Directories directly under the Python root that are build/dev-only.
const PYTHON_DEAD_ROOTS = new Set(['include', 'Scripts', 'tcl', 'Tools', 'Doc', 'libs']);

/**
 * True when `rel` (SDK-relative, any separator) is embedded-Python dead weight.
 * Rules are anchored to the Python root or its stdlib directory, so unrelated
 * trees (e.g. third_party/llvm/lib/python3.11/site-packages/lldb) are kept.
 */
export function prunedPythonPath(rel) {
  rel = toPosix(rel);
  if (!rel.startsWith(PYTHON_ROOT)) return false;
  const parts = rel.slice(PYTHON_ROOT.length).split('/').filter(Boolean);
  if (!parts.length) return false;
  const name = parts[parts.length - 1];
  if (name === '__pycache__' || /\.py[co]$/.test(name)) return true;
  if (PYTHON_DEAD_ROOTS.has(parts[0])) return true;
  if (parts.length === 1) return false;
  const [top, second] = parts;
  if (top === 'share' && second === 'man') return true;
  if (top === 'bin' && parts.length === 2)
    return /^(?:2to3|idle|pip|pydoc)/.test(second) || /^python[\d.]*-config$/.test(second);
  if (top === 'lib') {
    if (second === 'pkgconfig') return true;
    if (parts.length === 2) return /^libpython.*\.a$/.test(second);
    if (/^python3\.\d+$/.test(second)) {
      if (parts[2] === 'site-packages') return prunedSitePackage(parts.slice(3));
      return PYTHON_DEAD_STDLIB.has(parts[2]) || /^config-/.test(parts[2]);
    }
    return false;
  }
  if (top === 'Lib') {
    if (second === 'site-packages') return prunedSitePackage(parts.slice(2));
    return PYTHON_DEAD_STDLIB.has(second);
  }
  return false;
}

/** Copies the manifest entry `rel` when the host SDK has it; `filter` sees SDK-relative POSIX paths. */
const copyManifestTree = (source, dest, rel, filter) => {
  const from = path.join(source, rel);
  if (!fs.existsSync(from)) return;
  const options = filter ? { filter: (file) => filter(toPosix(path.relative(source, file))) } : {};
  copyTree(from, path.join(dest, rel), options);
};

/**
 * Stages `tools/bin/LSPMacroServer` as a symlink (POSIX) or copy (Windows) of
 * `bin/<targetName>`, matching `cjc-frontend` and `chir-dis` so the SDK uses
 * the macro server entry built into `cjc` instead of a legacy C++ binary.
 */
export function installMacroServer(sdk, platform, { targetName = 'cjc' } = {}) {
  const image = path.join(sdk, 'bin', targetName + platform.exe);
  if (!fs.lstatSync(image, { throwIfNoEntry: false })) return null;
  const toolsBin = path.join(sdk, 'tools/bin');
  ensureDir(toolsBin);
  const dest = path.join(toolsBin, 'LSPMacroServer' + platform.exe);
  rmrf(dest);
  if (platform.os === 'win32') {
    copyTree(image, dest);
  } else {
    fs.symlinkSync('../../bin/' + targetName, dest);
  }
  return dest;
}

/** Installs the canonical macOS `-g` debug codesign entitlement plist into a Darwin SDK. */
export function installDarwinEntitlement(sdk, platform) {
  if (platform.os !== 'darwin') return null;
  const content = fs.readFileSync(new URL('../templates/entitlement.plist', import.meta.url), 'utf8');
  const dest = path.join(sdk, DARWIN_ENTITLEMENT_PATH);
  ensureDir(path.dirname(dest));
  fs.writeFileSync(dest, content);
  fs.chmodSync(dest, 0o644);
  return dest;
}

/**
 * Fails closed unless a Darwin SDK ships a valid XML 1.0 property list at
 * `lib/entitlement.plist` enabling `com.apple.security.get-task-allow`.
 */
export function assertDarwinEntitlement(sdk, platform) {
  if (platform.os !== 'darwin') return null;
  const file = path.join(sdk, DARWIN_ENTITLEMENT_PATH);
  const stat = fs.lstatSync(file, { throwIfNoEntry: false });
  if (!stat?.isFile() || !stat.size)
    throw Error('missing Darwin debug entitlement: ' + DARWIN_ENTITLEMENT_PATH);
  const content = fs.readFileSync(file, 'utf8').replaceAll('\r\n', '\n');
  if (!content.startsWith('<?xml version="1.0" encoding="UTF-8"?>\n'))
    throw Error('invalid Darwin debug entitlement XML prologue: ' + DARWIN_ENTITLEMENT_PATH);
  if (
    !/<!DOCTYPE plist PUBLIC "-\/\/Apple\/\/DTD PLIST 1\.0\/\/EN" "http:\/\/www\.apple\.com\/DTDs\/PropertyList-1\.0\.dtd">/.test(
      content,
    )
  )
    throw Error('invalid Darwin debug entitlement DOCTYPE: ' + DARWIN_ENTITLEMENT_PATH);
  const dictMatch = /<plist version="1\.0">\s*<dict>([\s\S]*?)<\/dict>\s*<\/plist>\s*$/.exec(content);
  if (!dictMatch)
    throw Error('invalid Darwin debug entitlement plist structure: ' + DARWIN_ENTITLEMENT_PATH);
  if (!/<key>\s*com\.apple\.security\.get-task-allow\s*<\/key>\s*<true\s*\/>/.test(dictMatch[1]))
    throw Error(
      'Darwin debug entitlement must enable com.apple.security.get-task-allow: ' + DARWIN_ENTITLEMENT_PATH,
    );
  return file;
}

/**
 * Stages a host SDK into a clean install directory. The source tree may contain
 * compiler handoffs, cache references, or future internal directories; only
 * PACKAGED_SDK_MANIFEST entries are considered. `ci` (the internal `--profile ci`
 * SDK) additionally installs SELF_HOST_LLVM_HANDOFFS for build-compiler.mjs
 * `--stage installed`; nothing else is relaxed.
 */
export function stagePackagedSdk(source, dest, platform, { ci = false } = {}) {
  rmrf(dest);
  ensureDir(dest);
  const sourceRoot = path.resolve(source);
  const destRoot = path.resolve(dest);
  for (const rel of PACKAGED_SDK_MANIFEST.files) {
    const from = path.join(sourceRoot, rel);
    if (fs.existsSync(from)) copyTree(from, path.join(destRoot, rel));
  }
  const filter = (rel) =>
    !NODE_BINARIES.includes(rel) && !prunedPythonPath(rel) && !SELF_HOST_LLVM_HANDOFFS.includes(rel);
  for (const rel of PACKAGED_SDK_MANIFEST.directories) copyManifestTree(sourceRoot, destRoot, rel, filter);
  if (ci) for (const rel of SELF_HOST_LLVM_HANDOFFS) copyManifestTree(sourceRoot, destRoot, rel);
  installDarwinEntitlement(destRoot, platform);
  installMacroServer(destRoot, platform);
  stageDtsParser(path.join(sourceRoot, HLE_PARSER), destRoot, platform);
  return platform;
}

const LEGACY_SDK_DIRECTORIES = Object.freeze([
  '.compiler-exec',
  '.target-tools',
  'libexec',
]);
const FORBIDDEN_SDK_PATHS = Object.freeze([
  '.host',
  'share',
  'stdx',
  ...NODE_BINARIES,
  HLE_PARSER + '/node_modules',
  HLE_PARSER + '/dependencies.json',
]);

/**
 * Fails closed when a packaged SDK contains any build-internal or unaligned path.
 * `selfHostHandoffs` admits SELF_HOST_LLVM_HANDOFFS (internal CI SDK only).
 */
export function assertCleanSdkLayout(sdk, { selfHostHandoffs = false, platform = null } = {}) {
  const exists = (rel) => fs.lstatSync(path.join(sdk, rel), { throwIfNoEntry: false });
  for (const rel of LEGACY_SDK_DIRECTORIES)
    if (exists(rel)) throw Error('unexpected legacy SDK directory: ' + rel);
  for (const dir of ['bin', 'tools/bin']) {
    const full = path.join(sdk, dir);
    if (!fs.existsSync(full)) continue;
    for (const name of fs.readdirSync(full)) {
      if (name.endsWith('.entry')) throw Error('unexpected legacy entry recipe: ' + dir + '/' + name);
      if (dir === 'bin' && /^cjc-stage[01]/.test(name))
        throw Error('unexpected legacy SDK directory: bin/' + name);
    }
  }
  for (const rel of [...FORBIDDEN_SDK_PATHS, ...(selfHostHandoffs ? [] : SELF_HOST_LLVM_HANDOFFS)])
    if (exists(rel)) throw Error('forbidden packaged SDK path: ' + rel);
  const python = path.join(sdk, PYTHON_ROOT);
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      const rel = toPosix(path.relative(sdk, full));
      if (prunedPythonPath(rel)) throw Error('forbidden packaged SDK path: ' + rel);
      if (entry.isDirectory()) walk(full);
    }
  };
  if (fs.existsSync(python)) walk(python);
  if (platform?.os === 'darwin') assertDarwinEntitlement(sdk, platform);
}

/** stdx is packed once per host, by the release target whose archive key is the host. */
export const isStdxHost = (target) => target.archiveKey === target.host;
export const STDX_HOSTS = Object.freeze([
  ...new Set(RELEASE_TARGETS.filter(isStdxHost).map((target) => target.host)),
]);

/** Host-independent archive key of the wasm32 stdx zip: cjcj-stdx-<version>-wasm.zip. */
export const WASM_STDX_KEY = 'wasm';
// The JSON archive carries its own FFI; serialization is its only non-std dependency.
// stdx.syntax is pure Cangjie on top of std.ast and links cleanly on every wasm32 target.
export const WASM_STDX_LIBRARIES = Object.freeze([
  'stdx.encoding.json',
  'stdx.serialization.serialization',
  'stdx.syntax',
]);
/** Every -wasm SDK overlays the same four wasm32 builds; linux-x64-wasm alone packs their stdx. */
export const isWasmStdxPackTarget = (target) => target.archiveKey === 'linux-x64-wasm';

export function sdkArchiveNames(version, target) {
  const stem = 'cjcj-' + version + '-' + target.archiveKey;
  const archive = stem + (target.host === 'windows-x64' ? '.zip' : '.tar.gz');
  return [archive, archive + '.sha256'];
}

export function stdxArchiveNames(version, host) {
  const stem = 'cjcj-stdx-' + version + '-' + host;
  return [stem + '.zip', stem + '.zip.sha256'];
}

/** Every release archive with its checksum files: 15 SDK targets + 5 stdx hosts + the wasm32 stdx. */
export function releaseArchiveSets(version) {
  return [
    ...RELEASE_TARGETS.map((target) => sdkArchiveNames(version, target)),
    ...STDX_HOSTS.map((host) => stdxArchiveNames(version, host)),
    stdxArchiveNames(version, WASM_STDX_KEY),
  ];
}

export async function writeChecksums(out, [archive, ...checks]) {
  const line = (await sha256File(path.join(out, archive))) + '  ' + archive + '\n';
  for (const file of checks) fs.writeFileSync(path.join(out, file), line);
}

/**
 * A --ci-run-id must name a green push-triggered ci.yml run on `sha` or matching master sources. release-plan
 * already requires this; publish re-checks the live run record before tagging.
 */
export function assertCiRunAttestsCommit(check, sha, sameSource) {
  const problems = [];
  if (check?.path !== '.github/workflows/ci.yml') problems.push(`path is '${check?.path}'`);
  if (check?.conclusion !== 'success') problems.push(`conclusion is '${check?.conclusion}'`);
  if (check?.head_sha !== sha && !(check?.head_branch === 'master' && sameSource?.(sha, check.head_sha)))
    problems.push(`head_sha is '${check?.head_sha}'`);
  if (check?.event !== 'push') problems.push(`event is '${check?.event}', expected 'push'`);
  if (problems.length)
    throw Error('CI run is not a successful CI check for ' + sha + ': ' + problems.join('; '));
}

/** Verifies every release archive against its checksum files; returns upload paths. */
export async function verifiedReleaseAssets(out, version) {
  const assets = [];
  for (const [archive, ...checks] of releaseArchiveSets(version)) {
    if (!fs.existsSync(path.join(out, archive))) throw Error('missing release asset: ' + archive);
    const line = (await sha256File(path.join(out, archive))) + '  ' + archive + '\n';
    for (const check of checks) {
      const file = path.join(out, check);
      if (!fs.existsSync(file) || fs.readFileSync(file, 'utf8') !== line)
        throw Error('checksum mismatch: ' + check);
    }
    assets.push(...[archive, ...checks].map((name) => path.join(out, name)));
  }
  return assets;
}

/** Fails closed unless the stdx install has the official per-tuple layout. */
export function assertStdxInstall(stdx, tuple) {
  for (const kind of ['static', 'dynamic'])
    if (!fs.existsSync(path.join(stdx, tuple, kind, 'stdx')))
      throw Error('stdx install is missing ' + tuple + '/' + kind + '/stdx under ' + stdx);
}

/**
 * One file per separately wired part of the wasm32 stdx build, relative to its tuple directory; a
 * partial install lacks some of them. stdx installs package.json next to static/, not inside it.
 */
export const WASM_STDX_FILES = Object.freeze([
  'package.json',
  'static/stdx/stdx.encoding.json.cjo',
  'static/stdx/libstdx.encoding.json.a',
  'static/stdx/stdx.compress.zlib.cjo',
  'static/stdx/stdx.crypto.digest.cjo',
  'static/stdx/stdx.crypto.crypto.cjo',
  'static/stdx/stdx.syntax.cjo',
  'static/stdx/libstdx.syntax.a',
]);

/** Fails closed unless `stdxRoot` holds the static stdx of every wasm32 tuple (there is no dynamic one). */
export function assertWasmStdxInstall(stdxRoot, tuples) {
  if (!tuples.length) throw Error('no wasm32 stdx tuples to check under ' + stdxRoot);
  const missing = tuples.flatMap((tuple) =>
    WASM_STDX_FILES.map((file) => tuple + '/' + file).filter(
      (rel) => !fs.existsSync(path.join(stdxRoot, rel)),
    ),
  );
  if (missing.length) throw Error('wasm32 stdx is missing ' + missing.join(', ') + ' under ' + stdxRoot);
}

/** Copies each tuple's stdx install from the cross overlay that built it into `stage`. */
export function stageWasmStdx(crossDirs, tuples, stage) {
  for (const tuple of tuples) {
    const from = crossDirs
      .map((dir) => path.join(dir, 'stdx', tuple))
      .find((dir) => fs.existsSync(path.join(dir, 'static', 'stdx')));
    if (!from) throw Error('no --cross-dir has the wasm32 stdx stdx/' + tuple + '/static/stdx');
    copyTree(from, path.join(stage, tuple));
  }
  assertWasmStdxInstall(stage, tuples);
  return stage;
}

/** 7-Zip's command line program on a Windows host, or null. */
export function sevenZip({ env = process.env, exists = fs.existsSync, platform = process.platform } = {}) {
  if (platform !== 'win32') return null;
  const dirs = [
    ...(env.PATH || env.Path || '').split(';'),
    ...[env.ProgramFiles, env.ProgramW6432].filter(Boolean).map((dir) => dir + '\\7-Zip'),
  ];
  return dirs.filter(Boolean).map((dir) => dir + '\\7z.exe').find((file) => exists(file)) || null;
}

function hasSymlink(root) {
  for (const entry of fs.readdirSync(root, { withFileTypes: true })) {
    if (entry.isSymbolicLink()) return true;
    if (entry.isDirectory() && hasSymlink(path.join(root, entry.name))) return true;
  }
  return false;
}

/**
 * [command, arguments, options] zipping `entries` of `dir` with 7-Zip on every core, or null when
 * bsdtar (one core) has to do it: no 7-Zip, or a link, which 7-Zip would store as a copy.
 * -mx=3 is 7-Zip's fast deflate; the result is an ordinary deflate .zip.
 */
export function parallelZipCommand({ program = sevenZip(), archive, dir, entries }) {
  if (!program || entries.some((entry) => {
    const file = path.join(dir, entry);
    const stat = fs.lstatSync(file);
    return stat.isSymbolicLink() || (stat.isDirectory() && hasSymlink(file));
  })) return null;
  return [program, ['a', '-tzip', '-mm=Deflate', '-mx=3', '-mmt=on', '-bso0', '-bsp0', path.resolve(archive), ...entries], { cwd: dir }];
}

/** Zips the contents of `dir` (stdx tuple directories at the zip root). */
export function zipDirectoryContents(dir, archive) {
  const entries = fs.readdirSync(dir).sort();
  if (!entries.length) throw Error('nothing to archive in ' + dir);
  rmrf(archive);
  const zip = parallelZipCommand({ archive, dir, entries });
  if (zip) run(...zip);
  else if (process.platform === 'win32')
    run(tar(), ['--format', 'zip', '-cf', path.resolve(archive), '-C', dir, ...entries]);
  else run('zip', ['-q', '-r', '-y', path.resolve(archive), ...entries], { cwd: dir });
}

const STRIPPED_BINARY_DIRS = Object.freeze(['bin', 'tools/bin']);
const onPath = (name) =>
  (process.env.PATH || '').split(path.delimiter).some((dir) => dir && fs.existsSync(path.join(dir, name)));

/** Native image kind from leading magic bytes: 'elf', 'macho', 'pe' or null. */
export function nativeBinaryKind(file) {
  const header = Buffer.alloc(8);
  const fd = fs.openSync(file, 'r');
  let size;
  try {
    size = fs.readSync(fd, header, 0, 8, 0);
  } finally {
    fs.closeSync(fd);
  }
  if (size < 4) return null;
  const magic = header.readUInt32BE(0);
  if (magic === 0x7f454c46) return 'elf';
  if ([0xcffaedfe, 0xfeedfacf, 0xcefaedfe, 0xfeedface, 0xbebafeca].includes(magic)) return 'macho';
  // Fat Mach-O shares 0xcafebabe with Java class files, whose version word is >= 45.
  if ((magic === 0xcafebabe || magic === 0xcafebabf) && size === 8 && header.readUInt32BE(4) < 45)
    return 'macho';
  if (header[0] === 0x4d && header[1] === 0x5a) return 'pe';
  return null;
}

/**
 * Strips the regular native executables directly in bin/ and tools/bin/ in
 * place, as the official toolchain links release binaries with -s. Symlinks
 * (bin/cjc-frontend, tools/bin/chir-dis, tools/bin/LSPMacroServer, tools/bin/cjdb)
 * are never followed; scripts are skipped.
 *  - Linux ELF: strip --strip-unneeded (falls back to the SDK's llvm-strip);
 *    .dynsym survives, keeping e.g. the exported CJMimalloc symbols.
 *  - macOS Mach-O: strip -x, then an ad-hoc re-sign (codesign -s - -f): the
 *    edit invalidates the existing (linker) signature arm64 requires.
 *  - Windows PE: only with the SDK's llvm-strip.exe --strip-unneeded (MinGW
 *    PE-safe: drops debug sections and local COFF symbols, exports live in the
 *    export table); without it PE images are left as linked.
 * Returns the stripped paths relative to `sdk`.
 */
export function stripPackagedBinaries(sdk, platform, { exec = run } = {}) {
  const llvmStrip = path.join(sdk, 'third_party', 'llvm', 'bin', 'llvm-strip' + platform.exe);
  const kind = { linux: 'elf', darwin: 'macho', win32: 'pe' }[platform.os];
  const stripped = [];
  for (const dir of STRIPPED_BINARY_DIRS) {
    const root = path.join(sdk, dir);
    if (!fs.existsSync(root)) continue;
    for (const name of fs.readdirSync(root).sort()) {
      const file = path.join(root, name);
      if (!fs.lstatSync(file).isFile() || nativeBinaryKind(file) !== kind) continue;
      if (kind === 'pe' && !name.toLowerCase().endsWith('.exe')) continue;
      if (kind === 'elf') {
        exec(onPath('strip') ? 'strip' : llvmStrip, ['--strip-unneeded', file]);
      } else if (kind === 'macho') {
        exec('strip', ['-x', file]);
        exec('codesign', ['-s', '-', '-f', file]);
      } else if (fs.existsSync(llvmStrip)) {
        exec(llvmStrip, ['--strip-unneeded', file]);
      } else continue;
      stripped.push(dir + '/' + name);
    }
  }
  return stripped;
}

export function extractZip(archive, dest) {
  ensureDir(dest);
  if (process.platform === 'win32') run(tar(), ['-xf', archive, '-C', dest]);
  else run('unzip', ['-q', archive, '-d', dest]);
}

/** Arguments for `test-sdk.mjs --mode installed` against a relocated packaged SDK. */
// The 10 cross-overlay release packages repack their primary host's byte-identical
// bin/cjc and host stdlib, so only the 5 primary hosts (and untargeted local packs)
// repeat the 15-package relocated compiler self-compile and CJO determinism check.
export const relocatedSelfCompile = (target) => !target || isStdxHost(target);

export function relocatedTestArgs({
  repo,
  platform,
  sdk,
  stdxDir,
  compilerCjo,
  languageInputs,
  selfCompile = true,
  cross = [],
}) {
  return [
    path.join(repo, 'build/test-sdk.mjs'),
    '--mode',
    'installed',
    '--platform',
    platform,
    '--sdk',
    sdk,
    ...(selfCompile ? ['--repo', repo] : []),
    ...(stdxDir ? ['--stdx-dir', stdxDir] : []),
    ...(selfCompile && compilerCjo ? ['--compiler-cjo', compilerCjo] : []),
    ...(languageInputs ? ['--language-inputs', languageInputs] : []),
    ...(cross.length ? ['--cross', cross.join(',')] : []),
  ];
}

/** Files the driver links for a wasm32 target, beyond the directories every cross target ships. */
function wasmOverlayFiles(key, tuple, exe) {
  const js = key === 'wasm32-js';
  const component = { 'wasm32-wasip2': wasip2Files, 'wasm32-wasip3': wasip3Files }[key];
  const files = (component ? [''] : ['', 'install-ON/']).flatMap((prefix) => [
    ...(prefix ? [prefix + 'modules/' + tuple + '/std/std.core.cjo'] : []),
    prefix + 'modules/' + tuple + '/std/std.ast.cjo',
    prefix + 'lib/' + tuple + '/libcangjie-std-core.a',
    prefix + 'lib/' + tuple + '/libcangjie-std-ast.a',
    prefix + 'runtime/lib/' + tuple + '/libcangjie-runtime.a',
  ]);
  // wasm32-js links libc from its own directories, wasm32-wasi from the shipped sysroot.
  if (js) files.push('lib/' + tuple + '/libc.a', 'install-ON/runtime/lib/' + tuple + '/libc.a');
  else if (component) {
    files.push(...component, 'modules/' + tuple + '/rt_wasm.cjo', 'lib/' + tuple + '/wasm-toolchain.id',
      'tools/wasm/wasm-tools' + exe);
    if (key === 'wasm32-wasip3') files.push('tools/wasm/p3/wasm-tools' + exe);
  } else files.push('third_party/wasi-sysroot/lib/wasm32-wasi/libc.a', 'tools/wasm/run_wasi.mjs');
  return files;
}

// Every overlaid cross target must ship its std interfaces, static libraries and
// runtime in the relocated archive. P1 and JS also ship the --wasm-threads build under
// install-ON/. Returns the missing SDK-relative paths.
export function missingCrossOverlay(sdk, keys, { exe = process.platform === 'win32' ? '.exe' : '' } = {}) {
  const missing = new Set();
  for (const key of keys) {
    const tuple = crossTuples[key];
    if (!tuple) throw Error('unknown cross target ' + key);
    const required = ['modules/' + tuple + '/std/std.core.cjo', 'lib/' + tuple, 'runtime/lib/' + tuple];
    if (key.startsWith('wasm32-')) required.push(...wasmOverlayFiles(key, tuple, exe));
    for (const rel of required) {
      const stat = fs.statSync(path.join(sdk, rel), { throwIfNoEntry: false });
      const tool = rel.endsWith('/wasm-tools' + exe);
      if (!stat || (tool && (!stat.isFile() || !stat.size || (!exe && !(stat.mode & 0o111))))) missing.add(rel);
    }
  }
  return [...missing];
}
