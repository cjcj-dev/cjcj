/**
 * Deterministic content-addressed fingerprint and reuse logic for Prepare's
 * LLVM / CJDB / Python / compiler-shim output (`../base/native`).
 *
 * When a change only touches unrelated runtime sources (or stdx/tools/sccache
 * pins), Prepare can reuse the verified `../base/native` from a prior green
 * Prepare run in seconds instead of spending 35-50 minutes rebuilding LLVM.
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { repo as defaultRepoRoot, loadPins } from './cli.mjs';
import { copyTree, ensureDir, extractArchive, rmrf, tar } from './files.mjs';
import { sdkPlatform } from './platforms.mjs';
import { runCapture } from './process.mjs';

// Follow the helpers selected from common.mjs by build-llvm and setup.
// environment.mjs uses compilerHeap only for SDK consumers, outside LLVM.
const LLVM_BUILD_MODULES = [
  'build/build-llvm.mjs',
  'build/common.mjs',
  'build/setup.mjs',
  'build/lib/cli.mjs',
  'build/lib/download.mjs',
  'build/lib/elf-glibc.mjs',
  'build/lib/environment.mjs',
  'build/lib/files.mjs',
  'build/lib/llvm-fingerprint.mjs',
  'build/lib/platforms.mjs',
  'build/lib/process.mjs',
  'build/lib/sdk-install.mjs',
];

// Baseline runtime layout files read by llvm/CMakeLists.txt:862-867 via
// runtime/tools/generate-runtime-layout.py:13-20. computeLlvmFingerprint also
// parses SOURCES dynamically from generate-runtime-layout.py so any newly added
// layout source file is automatically hashed without manual lockstep edits.
export const RUNTIME_LAYOUT_FILES = Object.freeze([
  'runtime/tools/generate-runtime-layout.py',
  'runtime/include/CangjieRuntimeLayout.h',
  'runtime/src/CJThread/src/runtime/schedule/include/inner/cjthread.h',
  'runtime/src/Sync/Sync.cpp',
  'runtime/src/Common/BaseObject.h',
  'runtime/src/ObjectModel/MArray.inline.h',
  'runtime/src/ObjectModel/MClass.cpp',
  'runtime/src/ObjectModel/MFuncdesc.inline.h',
]);

const SKIP_SHIM_EXT = /\.(?:o|obj|a|lib|so|dylib|dll|exe)$/i;
const SHA256_RE = /^[0-9a-f]{64}$/;
const RENAME_FALLBACK_CODES = new Set([
  'EXDEV',
  'EPERM',
  'EACCES',
  'EBUSY',
  'EINVAL',
  'ENOTSUP',
  'ENOSYS',
]);

function updateField(hash, label, value) {
  const labelBuf = Buffer.from(label, 'utf8');
  const valueBuf = Buffer.isBuffer(value) ? value : Buffer.from(String(value), 'utf8');
  const len = Buffer.alloc(8);
  len.writeUInt32BE(labelBuf.length, 0);
  len.writeUInt32BE(valueBuf.length, 4);
  hash.update(len);
  hash.update(labelBuf);
  hash.update(valueBuf);
}

function collectFiles(rootDir, { filter = () => true, skipDir = () => false } = {}) {
  const files = [];
  function walk(dir) {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) =>
      a.name < b.name ? -1 : a.name > b.name ? 1 : 0,
    )) {
      if (entry.name.startsWith('.stage0-') || entry.name === '.git') continue;
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        if (!skipDir(full, entry.name)) walk(full);
      } else if (entry.isFile() && filter(full, entry.name)) {
        files.push(full);
      }
    }
  }
  walk(rootDir);
  return files;
}

export function parseRuntimeLayoutSources(scriptContent) {
  const startMatch = /\bSOURCES\s*=\s*([\(\[])/.exec(scriptContent);
  if (!startMatch) throw Error('failed to parse SOURCES from generate-runtime-layout.py');
  const openChar = startMatch[1];
  const closeChar = openChar === '(' ? ')' : ']';
  const entries = [];
  let closed = false;
  let i = startMatch.index + startMatch[0].length;
  while (i < scriptContent.length) {
    const ch = scriptContent[i];
    if (ch === '#') {
      while (i < scriptContent.length && scriptContent[i] !== '\n') i++;
      continue;
    }
    if (ch === '\'' || ch === '"') {
      const quote = ch;
      let val = '';
      i++;
      while (i < scriptContent.length && scriptContent[i] !== quote) {
        if (scriptContent[i] === '\\' && i + 1 < scriptContent.length) {
          val += scriptContent[i] + scriptContent[i + 1];
          i += 2;
          continue;
        }
        val += scriptContent[i++];
      }
      if (i >= scriptContent.length) {
        throw Error('unterminated string literal in generate-runtime-layout.py SOURCES');
      }
      i++;
      if (!val || val.startsWith('/') || val.includes('\\') || val.split('/').includes('..')) {
        throw Error('invalid SOURCES entry in generate-runtime-layout.py: ' + val);
      }
      entries.push('runtime/src/' + val);
      continue;
    }
    if (ch === closeChar) {
      closed = true;
      break;
    }
    i++;
  }
  if (!closed) throw Error('unterminated SOURCES in generate-runtime-layout.py');
  if (entries.length === 0) {
    throw Error('empty SOURCES in generate-runtime-layout.py');
  }
  return [
    'runtime/tools/generate-runtime-layout.py',
    'runtime/include/CangjieRuntimeLayout.h',
    ...entries,
  ];
}

function detectHostClangVersion(native) {
  const bin =
    native.os === 'win32'
      ? path.join(process.env.CJCJ_WINDOWS_TOOLCHAIN || '', 'bin', 'clang.exe')
      : native.os === 'darwin'
        ? '/usr/bin/clang'
        : 'clang';
  const out = runCapture(bin, ['--version']).trim();
  const firstLine = out.split(/\r?\n/)[0]?.trim() || '';
  if (!firstLine) throw Error('empty clang --version output from ' + bin);
  return firstLine;
}

function readOptionalFile(file) {
  return fs.existsSync(file) ? fs.readFileSync(file) : Buffer.alloc(0);
}

export function computeLlvmFingerprint({
  platform,
  sources,
  repoRoot = defaultRepoRoot,
  pins = loadPins(),
  disableMimalloc = process.env.CJCJ_DISABLE_MIMALLOC === '1',
  gitHead = (dir) => runCapture('git', ['-C', dir, 'rev-parse', 'HEAD']).trim(),
  hostOs = `${process.platform}/${process.arch}/${process.env.ImageOS || ''}`,
  hostOsRelease,
  hostGlibcVersion,
  hostCompilerVersion,
}) {
  const native = sdkPlatform(platform);
  const win = native.os === 'win32';
  const mac = native.os === 'darwin';
  const srcRoot = path.resolve(sources);
  const root = path.resolve(repoRoot);
  const compilerVersion =
    hostCompilerVersion !== undefined ? String(hostCompilerVersion) : detectHostClangVersion(native);
  const hash = crypto.createHash('sha256');

  updateField(hash, 'schema', 'llvm-inputs-v3');
  updateField(hash, 'platform', native.key);
  updateField(hash, 'hostOs', hostOs);
  if (native.os === 'linux') {
    const release = (hostOsRelease ?? fs.readFileSync('/etc/os-release', 'utf8')).split(/\r?\n/);
    for (const key of ['ID', 'VERSION_ID']) {
      const value = release.find((line) => line.startsWith(key + '='));
      updateField(hash, 'hostOs:' + key, value ?? '');
    }
    const ldd = hostGlibcVersion ??
      runCapture('ldd', ['--version'], { env: { ...process.env, LC_ALL: 'C' } });
    const firstLine = ldd.split(/\r?\n/, 1)[0].trim();
    if (!firstLine) throw Error('empty ldd --version output');
    updateField(hash, 'hostGlibcVersion', firstLine);
  }
  updateField(hash, 'hostCompiler', compilerVersion);
  updateField(hash, 'disableMimalloc', disableMimalloc ? '1' : '0');

  for (const name of ['llvm', 'compiler', 'bounds', 'flatbuffers']) {
    const dir = path.join(srcRoot, name);
    updateField(hash, 'git:' + name, gitHead(dir));
  }

  const runtimeDir = path.join(srcRoot, 'runtime');
  const layoutScriptPath = path.join(runtimeDir, 'runtime/tools/generate-runtime-layout.py');
  const layoutScriptContent = fs.readFileSync(layoutScriptPath, 'utf8');
  for (const rel of parseRuntimeLayoutSources(layoutScriptContent)) {
    const file = path.join(runtimeDir, rel);
    updateField(hash, 'runtime-layout:' + rel, fs.readFileSync(file));
  }

  const llvmPins = {
    libxml2: pins.toolchains.libxml2,
    python: pins.toolchains.python[win ? 'windows-x64-source' : native.key],
    cmakeMacos: mac ? pins.toolchains.cmakeMacos : null,
    windowsLlvmMingw: win ? pins.toolchains.windowsLlvmMingw : null,
  };
  updateField(hash, 'pins', JSON.stringify(llvmPins));

  for (const rel of LLVM_BUILD_MODULES) {
    updateField(hash, 'repo:' + rel, fs.readFileSync(path.join(root, rel)));
  }
  // Composite actions that run before the LLVM build (toolchain, Node, swap).
  for (const rel of [
    '.github/actions/native-windows-tools/action.yml',
    '.github/actions/setup-runner/action.yml',
  ]) {
    updateField(hash, 'repo:' + rel, readOptionalFile(path.join(root, rel)));
  }
  for (const file of collectFiles(path.join(root, 'runtime_shim'), {
    filter: (_, name) => !SKIP_SHIM_EXT.test(name),
    skipDir: (full) => path.relative(path.join(root, 'runtime_shim'), full) === 'tests',
  })) {
    const rel = path.relative(root, file).replaceAll(path.sep, '/');
    updateField(hash, 'repo:' + rel, fs.readFileSync(file));
  }

  return hash.digest('hex');
}

function normalizeTarMember(member) {
  return member.replace(/^\.\//, '').replace(/\/+$/, '');
}

export function tryReuseLlvmNative({
  priorArchive,
  expectedFingerprintFile,
  outNativeDir,
  workDir,
  renameFn = fs.renameSync,
}) {
  const expected = fs.readFileSync(expectedFingerprintFile, 'utf8').trim();
  if (!SHA256_RE.test(expected)) throw Error('invalid expected llvm fingerprint: ' + expected);
  if (!priorArchive || !fs.statSync(priorArchive, { throwIfNoEntry: false })?.isFile()) {
    return { reused: false, reason: 'missing_archive', expected };
  }

  let members;
  try {
    members = runCapture(tar(), ['-tf', priorArchive])
      .split(/\r?\n/)
      .map((line) => line.trim())
      .filter(Boolean);
  } catch {
    return { reused: false, reason: 'corrupt_archive', expected };
  }

  const fpMember = members.find((m) => normalizeTarMember(m) === 'llvm-inputs.sha256');
  if (!fpMember) {
    return { reused: false, reason: 'missing_fingerprint', expected };
  }

  const work = path.resolve(workDir);
  const dest = path.resolve(outNativeDir);
  try {
    rmrf(work);
    ensureDir(work);
    try {
      extractArchive(priorArchive, work, [fpMember]);
    } catch {
      return { reused: false, reason: 'corrupt_archive', expected };
    }
    const priorFpPath = path.join(work, 'llvm-inputs.sha256');
    const priorFpStat = fs.lstatSync(priorFpPath, { throwIfNoEntry: false });
    if (!priorFpStat || priorFpStat.isSymbolicLink() || !priorFpStat.isFile()) {
      return { reused: false, reason: 'missing_fingerprint', expected };
    }
    const actual = fs.readFileSync(priorFpPath, 'utf8').trim();
    if (actual !== expected) {
      return { reused: false, reason: 'fingerprint_mismatch', expected, actual };
    }

    const hasNativeLlvm = members.some((m) => {
      const norm = normalizeTarMember(m);
      return norm === 'native/third_party/llvm' || norm.startsWith('native/third_party/llvm/');
    });
    if (!hasNativeLlvm) {
      return { reused: false, reason: 'missing_native_dir', expected };
    }
    const nativeDirMember = members.find((m) => normalizeTarMember(m) === 'native');
    try {
      if (nativeDirMember) {
        extractArchive(priorArchive, work, [nativeDirMember]);
      } else {
        extractArchive(priorArchive, work);
      }
    } catch {
      return { reused: false, reason: 'corrupt_archive', expected };
    }

    const priorNative = path.join(work, 'native');
    const priorLlvm = path.join(priorNative, 'third_party/llvm');
    const nativeStat = fs.lstatSync(priorNative, { throwIfNoEntry: false });
    const llvmStat = fs.lstatSync(priorLlvm, { throwIfNoEntry: false });
    if (
      !nativeStat ||
      nativeStat.isSymbolicLink() ||
      !nativeStat.isDirectory() ||
      !llvmStat ||
      llvmStat.isSymbolicLink() ||
      !llvmStat.isDirectory()
    ) {
      return { reused: false, reason: 'missing_native_dir', expected };
    }

    try {
      rmrf(dest);
      ensureDir(path.dirname(dest));
      try {
        renameFn(priorNative, dest);
      } catch (error) {
        if (!RENAME_FALLBACK_CODES.has(error?.code)) throw error;
        copyTree(priorNative, dest);
      }
    } catch {
      try {
        rmrf(dest);
      } catch {}
      return { reused: false, reason: 'transfer_failed', expected };
    }
    return { reused: true, reason: 'matched', expected };
  } finally {
    try {
      rmrf(work);
    } catch {}
  }
}

export function resolvePriorPrepareRun({
  platform,
  requestedRunId = '',
  fingerprint = '',
  currentRunId = '',
  repository,
  gh = (args) => runCapture('gh', args),
}) {
  const native = sdkPlatform(platform);
  const raw = String(requestedRunId || '').trim();
  if (!raw || raw === 'none') {
    return { runId: '', reason: 'disabled' };
  }
  if (!repository) throw Error('missing repository for resolvePriorPrepareRun');
  const artifactName = `native-base-${native.key}`;

  if (fingerprint && !SHA256_RE.test(fingerprint)) throw Error('invalid LLVM fingerprint');
  const hasUnexpiredArtifact = (runId, name = artifactName) => {
    const out = gh([
      'api',
      `repos/${repository}/actions/runs/${runId}/artifacts?name=${name}&per_page=100`,
    ]);
    const payload = JSON.parse(out);
    return (payload.artifacts || []).some((a) => a.name === name && a.expired === false);
  };

  if (raw === 'auto') {
    try {
      const runsOut = gh([
        'run',
        'list',
        '-R',
        repository,
        '--workflow',
        'prepare.yml',
        '--branch',
        'master',
        '--status',
        'success',
        '--limit',
        '10',
        '--json',
        'databaseId',
      ]);
      const runs = JSON.parse(runsOut);
      for (const run of runs) {
        const rid = String(run.databaseId || '');
        if (!rid || rid === String(currentRunId || '')) continue;
        // A tiny marker lets an evicted exact cache fall back to an artifact
        // without downloading mismatched native bases or legacy archives.
        if (fingerprint && !hasUnexpiredArtifact(rid, `llvm-fingerprint-${native.key}-${fingerprint}`))
          continue;
        if (hasUnexpiredArtifact(rid)) {
          return { runId: rid, reason: 'auto_selected' };
        }
      }
      return { runId: '', reason: 'no_matching_run' };
    } catch (error) {
      return {
        runId: '',
        reason: 'auto_lookup_failed',
        warning: `failed to resolve prior Prepare run in auto mode: ${error.message || error}`,
      };
    }
  }

  if (!/^[0-9]+$/.test(raw)) {
    throw Error(`reuse_llvm_run_id must be 'auto', 'none', or a numeric run ID: ${raw}`);
  }
  const runInfo = JSON.parse(gh(['api', `repos/${repository}/actions/runs/${raw}`]));
  if (runInfo.path !== '.github/workflows/prepare.yml' || runInfo.conclusion !== 'success') {
    throw Error(
      `reuse_llvm_run_id ${raw} must be a successful .github/workflows/prepare.yml run (got ${runInfo.path} ${runInfo.conclusion})`,
    );
  }
  if (!hasUnexpiredArtifact(raw)) {
    throw Error(`reuse_llvm_run_id ${raw} has no unexpired ${artifactName} artifact`);
  }
  return { runId: raw, reason: 'explicit' };
}

export function verifyNativeBaseRefs({ baseDir, pins = loadPins() }) {
  const root = path.resolve(baseDir);
  const actualRefs = {};
  for (const key of ['llvm', 'runtime']) {
    const expected = pins.repos?.[key]?.sha;
    if (!expected) throw Error('missing expected pin sha for ' + key);
    const refPath = path.join(root, `${key}.ref`);
    const stat = fs.lstatSync(refPath, { throwIfNoEntry: false });
    if (!stat || stat.isSymbolicLink() || !stat.isFile()) {
      throw Error(`missing or invalid ${key}.ref in native base: ${refPath}`);
    }
    const actual = fs.readFileSync(refPath, 'utf8').trim();
    if (actual !== expected) {
      throw Error(
        `prepare_run_id ${key}.ref (${actual}) does not match build/pins.json (${expected}); run Prepare first`,
      );
    }
    actualRefs[key] = actual;
  }
  return actualRefs;
}
