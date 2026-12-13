#!/usr/bin/env node
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { loadPins, main, parseCliArgs } from './common.mjs';

export const SCCACHE_TARGETS = Object.freeze({
  'Linux:X64': Object.freeze(['linux-x64', 'x86_64-unknown-linux-musl', 'sccache']),
  'Linux:ARM64': Object.freeze(['linux-aarch64', 'aarch64-unknown-linux-musl', 'sccache']),
  'macOS:ARM64': Object.freeze(['darwin-arm64', 'aarch64-apple-darwin', 'sccache']),
  'macOS:X64': Object.freeze(['darwin-x64', 'x86_64-apple-darwin', 'sccache']),
  'Windows:X64': Object.freeze(['windows-x64', 'x86_64-pc-windows-msvc', 'sccache.exe']),
});

const VERSION_RE = /^v\d+\.\d+\.\d+-cjcj\.\d+$/;
const SHA256_RE = /^[0-9a-f]{64}$/;
const ALLOWED_REPO = 'cjcj-dev/sccache';

export function resolveSccacheSpec({ pins, version, runnerOs, runnerArch, downloadBase }) {
  const toolchains = pins.toolchains;
  const repo = toolchains.sccacheRepo;
  if (repo !== ALLOWED_REPO) throw Error('unexpected sccacheRepo: ' + repo);
  const selected = version || toolchains.sccache;
  if (!VERSION_RE.test(selected)) throw Error('invalid sccache version tag: ' + selected);
  if (selected !== toolchains.sccache)
    throw Error(`sccache-version ${selected} does not match pinned ${toolchains.sccache}`);
  const spec = SCCACHE_TARGETS[`${runnerOs}:${runnerArch}`];
  if (!spec) throw Error(`unsupported runner for sccache: ${runnerOs}/${runnerArch}`);
  const [platformKey, triple, exe] = spec;
  const expectedSha = toolchains.sccacheSha256?.[platformKey];
  if (!expectedSha || !SHA256_RE.test(expectedSha))
    throw Error('missing pinned sccacheSha256 for ' + platformKey);
  const pkg = `sccache-${selected}-${triple}`;
  const archiveName = `${pkg}.tar.gz`;
  const base = downloadBase ?? `https://github.com/${repo}/releases/download/${selected}`;
  return {
    version: selected,
    platformKey,
    triple,
    exe,
    pkg,
    archiveName,
    expectedSha,
    url: `${base.replace(/\/+$/, '')}/${archiveName}`,
  };
}

const sha256 = file => crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');

function extractSccache(spec, installRoot, exec) {
  fs.rmSync(installRoot, { recursive: true, force: true });
  fs.mkdirSync(installRoot, { recursive: true });
  const archive = path.join(installRoot, spec.archiveName);
  exec('curl', ['-fsSL', '--retry', '4', '--retry-all-errors', '-o', archive, spec.url], {
    stdio: 'inherit',
  });
  const actualSha = sha256(archive);
  if (actualSha !== spec.expectedSha) {
    fs.rmSync(archive, { force: true });
    throw Error(
      `sccache sha256 mismatch for ${spec.archiveName}: expected ${spec.expectedSha}, got ${actualSha}`,
    );
  }
  exec('tar', ['-xzf', spec.archiveName], { cwd: installRoot, stdio: 'inherit' });
  fs.rmSync(archive, { force: true });
}

export function installSccache({
  pins = loadPins(),
  version,
  runnerOs = process.env.RUNNER_OS,
  runnerArch = process.env.RUNNER_ARCH,
  runnerTemp = process.env.RUNNER_TEMP,
  githubEnv = process.env.GITHUB_ENV,
  existingPath = process.env.SCCACHE_PATH,
  verified = process.env.CJCJ_SCCACHE_VERIFIED,
  downloadBase,
  exec = execFileSync,
} = {}) {
  if (!runnerTemp) throw Error('RUNNER_TEMP is required');
  const spec = resolveSccacheSpec({ pins, version, runnerOs, runnerArch, downloadBase });
  const installRoot = path.join(path.resolve(runnerTemp), 'sccache-tool', spec.pkg);
  const binary = path.join(installRoot, spec.pkg, spec.exe);
  const regular = () => fs.lstatSync(binary, { throwIfNoEntry: false })?.isFile();
  // The pin hashes the archive. Bind it to the extracted bytes in this job's
  // environment so subsequent sessions can leave a running Windows exe in place.
  const fingerprint = () => `${spec.version}:${spec.expectedSha}:${sha256(binary)}`;
  const reuse = existingPath && path.resolve(existingPath) === binary && verified &&
    regular() && verified === fingerprint();
  if (!reuse) {
    extractSccache(spec, installRoot, exec);
    if (!regular()) throw Error('extracted sccache binary missing or not a regular file: ' + binary);
    if (runnerOs !== 'Windows') fs.chmodSync(binary, 0o755);
  }
  const versionOut = exec(binary, ['--version'], { encoding: 'utf8' });
  const baseVersion = spec.version.slice(1).split('-')[0];
  if (!String(versionOut).includes(baseVersion))
    throw Error(`unexpected sccache --version output for ${spec.version}: ${versionOut}`);
  const normalized = runnerOs === 'Windows' ? binary.replaceAll('\\', '/') : binary;
  if (/[\r\n]/.test(normalized)) throw Error('multiline SCCACHE_PATH');
  if (githubEnv && !reuse)
    fs.appendFileSync(githubEnv, `SCCACHE_PATH=${normalized}\nCJCJ_SCCACHE_VERIFIED=${fingerprint()}\n`);
  return { binary: normalized, versionOut: String(versionOut).trim() };
}

if (main(import.meta.url)) {
  const args = parseCliArgs();
  installSccache({ version: args.version || process.env.SCCACHE_VERSION });
}
