#!/usr/bin/env node
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  repo,
  parseCliArgs,
  sdkPlatform,
  RELEASE_TARGETS,
  crossTuples,
  run,
  runCapture,
  sha256File,
  extractSdkArchive,
  tar,
  ensureDir,
  copyTree,
  rmrf,
  installCjdb,
  installEnvsetup,
} from './common.mjs';

const a = parseCliArgs();
const out = path.resolve(a.out);
const version = a.version;
if (!/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/.test(version || ''))
  throw Error('expected --version <SemVer>');
const filenames = (t) => {
  const stem = 'cjcj-' + version + '-' + t.archiveKey;
  const archive = stem + (t.host === 'windows-x64' ? '.zip' : '.tar.gz');
  return [archive, archive + '.sha256', stem + '.SHA256SUMS'];
};
async function publish() {
  const assets = [];
  for (const t of RELEASE_TARGETS) {
    const [file, ...checks] = filenames(t);
    const line = (await sha256File(path.join(out, file))) + '  ' + file + '\n';
    for (const check of checks)
      if (fs.readFileSync(path.join(out, check), 'utf8') !== line)
        throw Error('checksum mismatch: ' + check);
    assets.push(...[file, ...checks].map((n) => path.join(out, n)));
  }
  const sha = process.env.GITHUB_SHA || runCapture('git', ['rev-parse', 'HEAD']).trim();
  if (a['ci-run-id']) {
    if (!/^\d+$/.test(a['ci-run-id'])) throw Error('invalid CI run id');
    const check = JSON.parse(
      runCapture('gh', ['api', 'repos/{owner}/{repo}/actions/runs/' + a['ci-run-id']]),
    );
    if (
      check.path !== '.github/workflows/ci.yml' ||
      check.conclusion !== 'success' ||
      check.head_sha !== sha
    )
      throw Error('CI run is not a successful CI check for ' + sha);
  }
  const tag = 'v' + version;
  run('gh', [
    'api',
    '--method',
    'POST',
    'repos/{owner}/{repo}/git/refs',
    '-f',
    'ref=refs/tags/' + tag,
    '-f',
    'sha=' + sha,
  ]);
  run('gh', [
    'release',
    'create',
    tag,
    '--verify-tag',
    '--title',
    tag,
    '--generate-notes',
    '--latest=' + (a.latest === true ? 'true' : 'false'),
    ...(a.prerelease === 'false' ? [] : ['--prerelease']),
    ...(a.draft === true || a.draft === 'true' ? ['--draft'] : []),
    ...assets,
  ]);
}
function assertCleanSdkLayout(sdk) {
  for (const forbidden of [
    '.compiler-exec',
    '.target-tools',
    'libexec',
    'bin/cjc-stage0',
    'bin/cjc-stage0.exe',
  ]) {
    if (fs.lstatSync(path.join(sdk, forbidden), { throwIfNoEntry: false }))
      throw Error('unexpected legacy SDK directory: ' + forbidden);
  }
  for (const dir of ['bin', 'tools/bin']) {
    const full = path.join(sdk, dir);
    if (!fs.existsSync(full)) continue;
    for (const name of fs.readdirSync(full)) {
      if (name.endsWith('.entry'))
        throw Error('unexpected legacy entry recipe: ' + dir + '/' + name);
    }
  }
}
function overlay(sdk, dirs, targets, p) {
  for (const cross of targets) {
    const tuple = crossTuples[cross];
    const from = dirs.find((dir) => fs.existsSync(dir + '/modules/' + tuple + '/std/std.core.cjo'));
    if (!from) throw Error('missing cross std: ' + tuple);
    for (const rel of ['modules/' + tuple, 'lib/' + tuple, 'runtime/lib/' + tuple]) {
      rmrf(sdk + '/' + rel);
      copyTree(from + '/' + rel, sdk + '/' + rel, { filter: (f) => !/\.(?:O0|O1)\.a$/.test(f) });
    }
    if (cross === 'windows-x64')
      for (const f of ['libstdFFI.dll', 'libstdFFI.dll.a'])
        copyTree(from + '/lib/' + f, sdk + '/lib/' + f);
    if (cross === 'wasm32-wasi' || cross === 'wasm32-js') {
      const lld = fs.realpathSync(sdk + '/third_party/llvm/bin/lld' + p.exe);
      const wasm = sdk + '/third_party/llvm/bin/wasm-ld' + p.exe;
      if (!fs.existsSync(wasm)) copyTree(lld, wasm);
      for (const kind of ['lib', 'runtime/lib', 'modules']) {
        const rel = 'install-ON/' + kind + '/' + tuple;
        rmrf(sdk + '/' + rel);
        if (fs.existsSync(from + '/' + rel)) copyTree(from + '/' + rel, sdk + '/' + rel);
      }
    }
    if (cross === 'wasm32-wasi') {
      for (const rel of ['third_party/wasi-sysroot', 'tools/wasm/run_wasi.mjs'])
        copyTree(from + '/' + rel, sdk + '/' + rel);
    }
  }
}
async function pack() {
  const t = RELEASE_TARGETS.find((t) => t.key === a.target || t.archiveKey === a.target);
  if (a.target && !t) throw Error('unknown release target ' + a.target);
  const p = sdkPlatform(t?.host || a.platform);
  const source = path.resolve(a.sdk);
  ensureDir(out);
  const work = fs.mkdtempSync(path.join(path.dirname(out), 'pack-'));
  const sdk = work + '/cangjie';
  try {
    copyTree(source, sdk, {
      filter: (file) => path.relative(source, file).split(path.sep)[0] !== '.host',
    });
    installCjdb(sdk, p);
    const dirs = (a['cross-dir'] || []).map((d) => path.resolve(d));
    const targets =
      t?.cross ??
      Object.keys(crossTuples).filter((k) =>
        dirs.some((d) => fs.existsSync(d + '/modules/' + crossTuples[k] + '/std/std.core.cjo')),
      );
    overlay(sdk, dirs, targets, p);
    if (a['compiler-source']) installEnvsetup(sdk, a['compiler-source'], p);
    fs.accessSync(sdk + '/LICENSE');
    fs.accessSync(sdk + '/envsetup.sh');
    if (p.os === 'win32') {
      fs.accessSync(sdk + '/envsetup.bat');
      fs.accessSync(sdk + '/envsetup.ps1');
    }
    assertCleanSdkLayout(sdk);
    const [name, ...checks] = filenames(t || { host: p.key, archiveKey: p.key });
    const archive = path.join(out, name);
    run(tar(), [
      ...(p.os === 'win32' ? ['--format', 'zip', '-cf'] : ['-czf']),
      archive,
      '-C',
      work,
      'cangjie',
    ]);
    if (a['verify-relocated']) {
      const fresh = fs.mkdtempSync(path.join(os.tmpdir(), 'sdk-'));
      fs.renameSync(sdk, work + '/hidden');
      const hidden = source + '.relocation-' + process.pid;
      fs.renameSync(source, hidden);
      try {
        extractSdkArchive(archive, fresh, 'cangjie');
        run(process.execPath, [
          repo + '/build/test-sdk.mjs',
          '--mode',
          'installed',
          '--platform',
          p.key,
          '--sdk',
          fresh + '/cangjie',
          '--repo',
          repo,
          ...(a['language-inputs']
            ? ['--language-inputs', path.resolve(a['language-inputs'])]
            : []),
        ]);
      } finally {
        fs.renameSync(hidden, source);
        rmrf(fresh);
      }
    }
    const line = (await sha256File(archive)) + '  ' + name + '\n';
    for (const file of checks) fs.writeFileSync(path.join(out, file), line);
  } finally {
    rmrf(work);
  }
}
if (a.publish) await publish();
else await pack();
