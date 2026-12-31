#!/usr/bin/env node
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { assertSdkComponents } from './extras/components.mjs';
import {
  copyTree,
  ensureDir,
  extractArchive,
  parseCliArgs,
  repo,
  rmrf,
  run,
  runCapture,
  tar,
} from './common.mjs';
import { sameSource } from './lib/source-fingerprint.mjs';
import { verifyLinuxElfGlibcCeiling } from './lib/elf-glibc.mjs';
import { parallelGzip, pipeTarThroughCompressor, sdkArchiveCommand } from './package/archive.mjs';
import { darwinPackagingExec } from './lib/darwin-cross.mjs';
import { RELEASE_TARGETS, WASM_TARGETS, crossTuples, darwinOnLinux, darwinX64OnArm, sdkPlatform } from './lib/platforms.mjs';
import { installCjdb, installEnvsetup, verifyX64SdkFloat16Abi } from './lib/sdk-install.mjs';
import { ensureRosetta, installWasmTools } from './setup.mjs';
import { wasip2Directories } from './wasip2/layout.mjs';
import { wasip3Directories } from './wasip3/layout.mjs';
import {
  WASM_STDX_KEY,
  alignHleLayout,
  assertCiRunAttestsCommit,
  assertCleanSdkLayout,
  assertStdxInstall,
  extractZip,
  isStdxHost,
  isWasmStdxPackTarget,
  missingCrossOverlay,
  parallelZipCommand,
  relocatedSelfCompile,
  relocatedTestArgs,
  sdkArchiveNames,
  stagePackagedSdk,
  stageWasmStdx,
  stdxArchiveNames,
  verifiedReleaseAssets,
  writeChecksums,
  zipDirectoryContents,
  stripPackagedBinaries,
} from './package/layout.mjs';

const options = parseCliArgs();
const ci = options.profile === 'ci';
if (options.profile !== undefined && (!ci || options.publish || options.target ||
    options['cross-dir'] || options['verify-relocated']))
  throw Error('--profile ci is only available for internal Linux CI SDKs');
const out = path.resolve(options.out);
const version = options.version;
if (!/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/.test(version || ''))
  throw Error('expected --version <SemVer>');
const filenames = (target) => sdkArchiveNames(version, target);
/**
 * Tags `sha`. A retry after a failed upload finds the tag of the earlier attempt: it is reused
 * only when it points at exactly `sha`. Any other existing tag, or none, fails the publish.
 */
function createTag(tag, sha) {
  const ref = 'refs/tags/' + tag;
  try {
    run('gh', [
      'api',
      '--method',
      'POST',
      'repos/{owner}/{repo}/git/refs',
      '-f',
      'ref=' + ref,
      '-f',
      'sha=' + sha,
    ]);
    return;
  } catch (error) {
    let existing;
    try {
      existing = JSON.parse(runCapture('gh', ['api', 'repos/{owner}/{repo}/git/ref/tags/' + tag]));
    } catch {
      throw error;
    }
    if (existing?.ref !== ref) throw Error(`unexpected ref '${existing?.ref}' for tag ${tag}`);
    const target = existing.object;
    if (target?.type !== 'commit' || target.sha !== sha)
      throw Error(`tag ${tag} already exists at ${target?.type} ${target?.sha}, expected commit ${sha}`);
  }
  console.log(`tag ${tag} already points at ${sha}; continuing with the release`);
}
async function publish() {
  // All 15 SDK archives, the 5 standalone per-host stdx zips and the wasm32 stdx zip, checksum-verified.
  const assets = await verifiedReleaseAssets(out, version);
  const sha = process.env.GITHUB_SHA || runCapture('git', ['rev-parse', 'HEAD']).trim();
  if (options['ci-run-id']) {
    if (!/^\d+$/.test(options['ci-run-id'])) throw Error('invalid CI run id');
    const check = JSON.parse(
      runCapture('gh', ['api', 'repos/{owner}/{repo}/actions/runs/' + options['ci-run-id']]),
    );
    assertCiRunAttestsCommit(check, sha, sameSource);
  }
  const tag = 'v' + version;
  const prerelease = options.prerelease !== 'false';
  const draft = options.draft === true || options.draft === 'true';
  createTag(tag, sha);
  run('gh', [
    'release',
    'create',
    tag,
    '--verify-tag',
    '--title',
    tag,
    '--generate-notes',
    // README links /releases/latest, so every stable release takes the flag.
    '--latest=' + (!prerelease && !draft),
    ...(prerelease ? ['--prerelease'] : []),
    ...(draft ? ['--draft'] : []),
    ...assets,
  ]);
}
function overlay(sdk, dirs, targets, platform) {
  for (const cross of targets) {
    const tuple = crossTuples[cross];
    const from = dirs.find((dir) => fs.existsSync(dir + '/modules/' + tuple + '/std/std.core.cjo'));
    if (!from) throw Error('missing cross std: ' + tuple);
    for (const rel of ['modules/' + tuple, 'lib/' + tuple, 'runtime/lib/' + tuple]) {
      rmrf(sdk + '/' + rel);
      copyTree(from + '/' + rel, sdk + '/' + rel, {
        filter: (file) => !/\.(?:O0|O1)\.a$/.test(file),
      });
    }
    if (cross === 'windows-x64')
      for (const file of ['libstdFFI.dll', 'libstdFFI.dll.a'])
        copyTree(from + '/lib/' + file, sdk + '/lib/' + file);
    if (WASM_TARGETS.includes(cross)) {
      const lld = fs.realpathSync(sdk + '/third_party/llvm/bin/lld' + platform.exe);
      const wasm = sdk + '/third_party/llvm/bin/wasm-ld' + platform.exe;
      if (!fs.existsSync(wasm)) copyTree(lld, wasm);
    }
    if (cross === 'wasm32-wasi' || cross === 'wasm32-js') {
      for (const kind of ['lib', 'runtime/lib', 'modules']) {
        const rel = 'install-ON/' + kind + '/' + tuple;
        rmrf(sdk + '/' + rel);
        if (fs.existsSync(from + '/' + rel)) copyTree(from + '/' + rel, sdk + '/' + rel);
      }
    }
    if (cross === 'wasm32-wasip2' || cross === 'wasm32-wasip3') {
      // Both jobs produce the same SDK 25 slice. Install it once, beside SDK 21.
      const slice = cross === 'wasm32-wasip3' ? wasip3Directories : wasip2Directories;
      for (const rel of slice) {
        if (!fs.existsSync(sdk + '/' + rel)) copyTree(from + '/' + rel, sdk + '/' + rel);
      }
      const missing = missingCrossOverlay(sdk, [cross], platform);
      if (missing.length) throw Error('incomplete ' + cross.slice('wasm32-'.length) + ' overlay: ' + missing.join(', '));
    }
    if (cross === 'wasm32-wasi') {
      for (const rel of ['third_party/wasi-sysroot', 'tools/wasm/run_wasi.mjs'])
        copyTree(from + '/' + rel, sdk + '/' + rel);
    }
  }
}
async function pack() {
  const target = RELEASE_TARGETS.find(
    (candidate) => candidate.key === options.target || candidate.archiveKey === options.target,
  );
  if (options.target && !target) throw Error('unknown release target ' + options.target);
  const platform = sdkPlatform(target?.host || options.platform);
  if (ci && platform.os !== 'linux') throw Error('--profile ci requires a Linux host');
  if (darwinOnLinux(platform) && options['verify-relocated'])
    throw Error('--verify-relocated runs the SDK, so a Darwin SDK needs a macOS host');
  const source = path.resolve(options.sdk);
  ensureDir(out);
  const work = fs.mkdtempSync(path.join(path.dirname(out), 'pack-'));
  const sdk = work + '/cangjie';
  try {
    // Stage only the declared user-facing SDK entries. Build handoffs (share/), stdx
    // (standalone zip), bundled Node.js/node_modules, LLVM build headers and dead
    // embedded-Python weight never enter the packaged user SDK. The self-host LLVM
    // handoffs are installed only into the CI SDK, which ci.yml rebuilds the compiler on.
    stagePackagedSdk(source, sdk, platform, { ci });
    installCjdb(sdk, platform);
    stripPackagedBinaries(sdk, platform, darwinOnLinux(platform) ? { exec: darwinPackagingExec() } : {});
    const dirs = (options['cross-dir'] || []).map((dir) => path.resolve(dir));
    const targets =
      target?.cross ??
      Object.keys(crossTuples).filter((key) =>
        dirs.some((dir) =>
          fs.existsSync(dir + '/modules/' + crossTuples[key] + '/std/std.core.cjo'),
        ),
      );
    if (targets.includes('wasm32-wasip2') || targets.includes('wasm32-wasip3'))
      await installWasmTools(sdk, platform, work);
    if (targets.includes('wasm32-wasip3'))
      await installWasmTools(sdk, platform, work, { p3: true });
    overlay(sdk, dirs, targets, platform);
    // Darwin packages are packed on Linux, where the relocated check cannot run.
    if (target) {
      const missing = missingCrossOverlay(sdk, target.cross, platform);
      if (missing.length) throw Error(target.key + ' is missing cross overlay files: ' + missing.join(', '));
    }
    // Regenerate envsetup from build/templates so a host SDK's copy (possibly from an older
    // build) never ships; the templates expose no stdx paths, matching the standalone zip.
    installEnvsetup(sdk, platform);
    alignHleLayout(sdk, platform);
    fs.accessSync(sdk + '/LICENSE');
    fs.accessSync(sdk + '/envsetup.sh');
    if (platform.os === 'win32') {
      fs.accessSync(sdk + '/envsetup.bat');
      fs.accessSync(sdk + '/envsetup.ps1');
    }
    assertCleanSdkLayout(sdk, { selfHostHandoffs: ci });
    if (platform.os === 'linux')
      verifyLinuxElfGlibcCeiling(sdk, {
        hostTuple: platform.tuple,
        requireAnchors: [
          'bin/cjc',
          'runtime/lib/' + platform.tuple + '/libcangjie-runtime.so',
          'third_party/llvm/' + platform.llvmDirectory + '/' + platform.llvmLibrary,
        ],
      });
    verifyX64SdkFloat16Abi(sdk, platform);
    const stdxSource = path.join(source, 'stdx');
    const packStdx = target ? isStdxHost(target) : !ci && fs.existsSync(stdxSource);
    if (target || packStdx) assertStdxInstall(stdxSource, platform.tuple);
    if (target || ci) assertSdkComponents(sdk, platform, ci ? 'ci' : 'release');
    if (packStdx && platform.os === 'linux')
      verifyLinuxElfGlibcCeiling(stdxSource, { hostTuple: platform.tuple });
    // The wasm32 stdx has no ELF content, so the glibc ceiling does not apply. Stage it before
    // any archive is written: an overlay without its stdx must not leave a half-packed target.
    const wasmStdx =
      target && isWasmStdxPackTarget(target)
        ? stageWasmStdx(dirs, target.cross.map((key) => crossTuples[key]), work + '/wasm-stdx')
        : null;
    const [name, ...checks] = filenames(target || { host: platform.key, archiveKey: platform.key });
    const archive = path.join(out, name);
    // Linux and macOS archives deflate through pigz when the runner has it: the bytes
    // stay plain gzip (same .tar.gz name, readable by any tar), but compression uses
    // every core instead of one. Without pigz, the single-threaded gzip path is unchanged.
    const gzip = platform.os === 'win32' ? null : parallelGzip();
    const { tarArgs, compressor } = sdkArchiveCommand({ os: platform.os, ci, gzip, archive, dir: work, entry: 'cangjie' });
    const zip = platform.os === 'win32' && !ci && parallelZipCommand({ archive, dir: work, entries: ['cangjie'] });
    if (zip) {
      rmrf(archive);
      run(...zip);
    } else if (compressor) await pipeTarThroughCompressor(tar(), tarArgs, compressor, archive);
    else run(tar(), tarArgs);
    // Official cangjie-stdx ships as one zip per host; pack it once, from the
    // release target whose archive key is the host itself. linux-x64-wasm is never a
    // stdx host; it packs the zip with all four wasm32 tuples instead.
    let stdxArchive = null;
    if (packStdx || wasmStdx) {
      const stdxNames = stdxArchiveNames(version, wasmStdx ? WASM_STDX_KEY : platform.key);
      stdxArchive = path.join(out, stdxNames[0]);
      zipDirectoryContents(wasmStdx ?? stdxSource, stdxArchive);
      await writeChecksums(out, stdxNames);
    }
    if (options['verify-relocated']) {
      const fresh = fs.mkdtempSync(path.join(os.tmpdir(), 'sdk-'));
      // Extract stdx separately so relocated stdx use is proven without sdk/stdx.
      const stdxDir = stdxArchive ? fs.mkdtempSync(path.join(os.tmpdir(), 'stdx-')) : null;
      fs.renameSync(sdk, work + '/hidden');
      const hidden = source + '.relocation-' + process.pid;
      fs.renameSync(source, hidden);
      try {
        extractArchive(archive, fresh);
        if (stdxDir) extractZip(stdxArchive, stdxDir);
        // share/cjcj/cjo is a build handoff, not SDK content: compile the
        // compiler packages against the (hidden) host SDK's copy instead.
        const compilerCjo = path.join(hidden, 'share/cjcj/cjo');
        let testNode = process.execPath;
        if (darwinX64OnArm(platform)) {
          ensureRosetta(platform);
          // The host artifact carries the test driver, which release archives omit.
          testNode = path.join(hidden, 'tools/bin/node');
        }
        run(
          testNode,
          relocatedTestArgs({
            repo,
            platform: platform.key,
            sdk: fresh + '/cangjie',
            stdxDir,
            compilerCjo: fs.existsSync(compilerCjo) ? compilerCjo : null,
            languageInputs: options['language-inputs'] && path.resolve(options['language-inputs']),
            selfCompile: relocatedSelfCompile(target),
            cross: targets,
          }),
        );
      } finally {
        fs.renameSync(hidden, source);
        rmrf(fresh);
        if (stdxDir) rmrf(stdxDir);
      }
    }
    if (!ci) await writeChecksums(out, [name, ...checks]);
  } finally {
    rmrf(work);
  }
}
if (options.publish) await publish();
else await pack();
