/**
 * Release smoke test for a freshly built compiler SDK: `cjc --version`, then
 * compile+run a hello program and an `@Derive[ToString]` macro program in an
 * isolated temp dir with a clean SDK environment. Replaces the three inline
 * `node --input-type=module` heredocs previously embedded in release.yml
 * (stage 2, fast-mode stage 3 and the cross-built Windows stage 3).
 */

import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { cleanSdkEnvironment, rmrf } from '../common.mjs';

export const SMOKE_CHECKS = Object.freeze(['hello', 'macro']);
const VERSION_TIMEOUT = 30_000;
const COMPILE_TIMEOUT = 120_000;
const RUN_TIMEOUT = 30_000;

/** Programs and the stdout marker each must print. */
export function smokePrograms(label) {
  if (!/^[a-z0-9-]+$/.test(String(label))) throw Error(`invalid smoke label '${label}'`);
  return {
    hello: {
      source: `main(): Int64 { println("${label}-smoke-ok"); return 0 }\n`,
      expect: `${label}-smoke-ok`,
    },
    macro: {
      source:
        'import std.deriving.*\n@Derive[ToString]\nclass SmokeDerive { SmokeDerive() {} }\n' +
        `main(): Int64 { println("${label}-macro-ok:" + SmokeDerive().toString()); return 0 }\n`,
      expect: `${label}-macro-ok:SmokeDerive()`,
    },
  };
}

export function parseChecks(raw = SMOKE_CHECKS.join(',')) {
  const checks = String(raw)
    .split(',')
    .map((check) => check.trim())
    .filter(Boolean);
  if (!checks.length) throw Error('smoke test needs at least one check');
  for (const check of checks) {
    if (!SMOKE_CHECKS.includes(check)) throw Error(`unknown smoke check '${check}' (expected ${SMOKE_CHECKS.join(', ')})`);
  }
  return [...new Set(checks)];
}

function checked(result, label, what) {
  if (result.error) throw result.error;
  if (result.status !== 0) throw Error(`${label} smoke ${what} exited ${result.signal || result.status}`);
  return result;
}

/**
 * @param {object} o
 * @param {string} o.sdk SDK root containing bin/cjc
 * @param {string} o.platform host platform key for the clean SDK environment
 * @param {string} o.label marker prefix and log label (stage2, stage3, win-cross)
 * @param {string[]} o.checks subset of SMOKE_CHECKS
 */
export function smokeSdk({
  sdk,
  platform,
  label,
  checks = SMOKE_CHECKS,
  spawn = spawnSync,
  hostPlatform = process.platform,
  baseEnv = process.env,
  environment = cleanSdkEnvironment,
  stdout = (text) => process.stdout.write(text),
  stderr = (text) => process.stderr.write(text),
}) {
  if (!sdk) throw Error('smoke requires --sdk');
  if (!platform) throw Error('smoke requires --platform');
  const root = path.resolve(sdk);
  const exe = hostPlatform === 'win32' ? '.exe' : '';
  const cjc = path.join(root, 'bin', 'cjc' + exe);
  const env = environment(root, platform, baseEnv);
  if (hostPlatform === 'win32') env.cjStackSize = '64MB';
  const programs = smokePrograms(label);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), `${label}-smoke-`));
  const passed = [];
  try {
    checked(spawn(cjc, ['--version'], { env, stdio: 'inherit', timeout: VERSION_TIMEOUT }), label, 'version');
    for (const check of checks) {
      const { source, expect } = programs[check];
      const src = path.join(dir, `${check}_smoke.cj`);
      const out = path.join(dir, `${check}_smoke${exe}`);
      fs.writeFileSync(src, source);
      checked(spawn(cjc, [src, '-o', out], { env, stdio: 'inherit', timeout: COMPILE_TIMEOUT }), label, `${check}-compile`);
      const result = spawn(out, [], { env, encoding: 'utf8', timeout: RUN_TIMEOUT });
      if (result.stdout) stdout(result.stdout);
      if (result.stderr) stderr(result.stderr);
      checked(result, label, `${check}-run`);
      if (!String(result.stdout ?? '').includes(expect)) {
        throw Error(`${label} smoke ${check} run missing expected output ${JSON.stringify(expect)}: ${JSON.stringify(result.stdout)}`);
      }
      passed.push(check);
    }
  } finally {
    rmrf(dir);
  }
  return passed;
}
