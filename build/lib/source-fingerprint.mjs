import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';

// Executable workflow and action definitions that build or package release artifacts.
const ARTIFACT_WORKFLOW_RE = /^\.github\/(?:actions\/|workflows\/(?:release|release-host-sdk|prepare|browser-wasm-sdk)\.yml$)/;

// Include new inputs by default. Both cjpm manifests, scripts/ (browser Wasm),
// schema/, sdk/ (including its packaged README), llvm_passes/, runtime_shim/,
// packages/, executable release workflows/actions and all build recipes participate.
// build/ci/config.mjs selects compilers, runners, seed versions and cross targets.
// smoke.mjs also trains PGO.
export function isArtifactInput(file) {
  if (file.startsWith('tests/')) {
    // scripts/build_browser_wasm_sdk.sh can compile and ship this ABI stub.
    return /^tests\/browser_sdk\/(?:abi_stub\/|lib\/(?:abi_stub_build|native_oracle_backend)\.mjs$)/.test(file);
  }
  if (file.startsWith('.github/')) return ARTIFACT_WORKFLOW_RE.test(file);
  if (/^(?:docs|runtime_shim\/tests|llvm_passes\/testcases|build\/sdk-checks)\//.test(file)) return false;
  if (/^(?:\.shellcheckrc|\.gitignore|README\.md|RELEASE_NOTES\.md)$/.test(file)) return false;
  if (/(?:^|\/)(?:test|unittests)\//.test(file)) return false;
  if (/^packages\/(?:compiler_unittest\/src\/|.*_test\.cj$)/.test(file)) return false;
  return !/^build\/(?:dependency-audit\.md|test-sdk\.mjs|verify-determinism\.mjs|ci\/llvm-parity-audit\.mjs)$/.test(file);
}

// CI gate inputs: every artifact input plus CI workflow, compiler package unit tests,
// and the SDK test driver so edits to package tests or ci.yml cannot be skipped.
export function isCiInput(file) {
  if (isArtifactInput(file)) return true;
  if (file === '.github/workflows/ci.yml' || file === 'build/test-sdk.mjs') return true;
  return /^packages\/(?:compiler_unittest\/src\/|.*_test\.cj$)/.test(file);
}

// Hash Git's canonical order, modes, object IDs and raw path bytes. No working
// tree reads, diff limits, rename heuristics, locale sorting or blob downloads.
function treeFingerprint(ref, cwd, predicate) {
  if (ref !== 'HEAD' && !/^[0-9a-f]{40}$/.test(ref)) throw Error(`invalid fingerprint ref '${ref}'`);
  const entries = execFileSync('git', ['ls-tree', '-rz', '--full-tree', `${ref}^{commit}`], {
    cwd, encoding: 'latin1', maxBuffer: 64 * 1024 * 1024, stdio: ['ignore', 'pipe', 'pipe'],
  });
  const hash = createHash('sha256');
  let count = 0;
  for (const entry of entries.split('\0')) {
    if (!entry || !predicate(entry.slice(entry.indexOf('\t') + 1))) continue;
    hash.update(entry + '\0', 'latin1');
    count++;
  }
  if (!count) throw Error(`no artifact inputs at ${ref}`);
  return hash.digest('hex');
}

export function sourceFingerprint(ref = 'HEAD', cwd = process.cwd()) {
  return treeFingerprint(ref, cwd, isArtifactInput);
}

export function ciFingerprint(ref = 'HEAD', cwd = process.cwd()) {
  return treeFingerprint(ref, cwd, isCiInput);
}

export function sameSource(a, b, fingerprint = sourceFingerprint) {
  if (![a, b].every(sha => /^[0-9a-f]{40}$/.test(sha))) return false;
  if (a === b) return true;
  try {
    const expected = fingerprint(a);
    return /^[0-9a-f]{64}$/.test(expected) && expected === fingerprint(b);
  } catch {
    return false;
  }
}
