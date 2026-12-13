#!/usr/bin/env node
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { formatOutputs, loadPins, main, parseCliArgs, rmrf } from './common.mjs';

// The runner reads pins before setup-node. Keep the initial imports builtins-only.
export function pinOutputs(pins = loadPins()) {
  const { node, sccache } = pins.toolchains ?? {};
  if (typeof node !== 'string' || !/^\d+(\.\d+){0,2}$/.test(node)) throw Error(`invalid toolchains.node pin '${node}'`);
  if (typeof sccache !== 'string' || !/^v\d+\.\d+\.\d+\S*$/.test(sccache)) {
    throw Error(`invalid toolchains.sccache pin '${sccache}'`);
  }
  return { node, sccache };
}

const REQUIRED_REPOS = Object.freeze([
  'llvm', 'runtime', 'compiler', 'stdx', 'tools', 'javaInterop', 'bounds', 'pcre2', 'flatbuffers',
]);
const REQUIRED_CROSS_SDKS = Object.freeze(['androidNdk', 'ohos', 'wasiSysroot']);
const REQUIRED_TOOLCHAINS = Object.freeze([
  'node', 'sccache', 'cmakeMacos', 'libxml2', 'windowsLlvmMingw', 'linuxWindowsLlvmMingw',
  'linuxCrossMingw', 'staticLibs', 'python', 'cjbind',
]);

/** Structural validation of build/pins.json (ci.yml lint job). Returns the list of problems. */
export function checkPins(pins, platformKeys) {
  const problems = [];
  const { repos = {}, hostSdk = {}, crossSdks = {}, toolchains = {} } = pins;
  for (const name of REQUIRED_REPOS) {
    if (!/^[0-9a-f]{40}$/.test(repos[name]?.sha ?? '')) problems.push(`repos.${name}.sha must be a 40-hex commit`);
  }
  for (const key of platformKeys) {
    const host = hostSdk.platforms?.[key];
    if (!host) {
      problems.push(`hostSdk.platforms.${key} is missing`);
      continue;
    }
    if (!(host.size > 0)) problems.push(`hostSdk.platforms.${key}.size must be positive`);
    if (!host.archive || !String(host.url ?? '').endsWith(host.archive)) {
      problems.push(`hostSdk.platforms.${key}.url must end with its archive name`);
    }
    if (!/^[0-9a-f]{64}$/.test(host.sha256 ?? '')) problems.push(`hostSdk.platforms.${key}.sha256 must be 64-hex`);
  }
  for (const name of REQUIRED_CROSS_SDKS) if (!crossSdks[name]) problems.push(`crossSdks.${name} is missing`);
  for (const name of REQUIRED_TOOLCHAINS) if (!toolchains[name]) problems.push(`toolchains.${name} is missing`);
  try {
    pinOutputs(pins);
  } catch (error) {
    problems.push(error.message);
  }
  return problems;
}

const isFile = (file) => fs.statSync(file, { throwIfNoEntry: false })?.isFile() ?? false;

/** SCCACHE_PATH may name the binary with or without Windows' `.exe`. */
export function resolveSccachePath(sccachePath, { exists = isFile } = {}) {
  if (!sccachePath) throw Error('SCCACHE_PATH is not set');
  const file = [sccachePath, sccachePath + '.exe'].find((candidate) => exists(candidate));
  if (!file) throw Error(`neither ${sccachePath} nor ${sccachePath}.exe is a file`);
  return file;
}

/** Summarizes sccache JSON statistics: hit/miss totals and a per-language breakdown. */
export function summarizeSccacheStats(json) {
  const stats = json?.stats;
  if (!stats || !Number.isInteger(stats.compile_requests)) throw Error('invalid sccache statistics');
  const counts = (bucket) => bucket?.counts ?? {};
  const total = (bucket) => Object.values(counts(bucket)).reduce((a, b) => a + b, 0);
  const hits = total(stats.cache_hits);
  const misses = total(stats.cache_misses);
  const langs = [...new Set([...Object.keys(counts(stats.cache_hits)), ...Object.keys(counts(stats.cache_misses))])].sort();
  const detail = langs.length
    ? ' (' +
      langs
        .map((lang) => {
          const hit = counts(stats.cache_hits)[lang] ?? 0;
          const miss = counts(stats.cache_misses)[lang] ?? 0;
          return `${lang.replace(/[^A-Za-z0-9_+.-]/g, '')}: ${hit}/${hit + miss}`;
        })
        .join(', ') +
      ')'
    : '';
  return {
    requests: stats.compile_requests,
    hits,
    misses,
    summary: `sccache: ${hits} hits, ${misses} misses${detail}`,
    save: stats.compile_requests > 0,
  };
}

/**
 * Appends the summary line, enforces `requireRequests` (a C/C++ build that ran
 * must have reached the launcher) and only then emits `save=<bool>`.
 */
export function sccacheReport({ statsFile, summaryFile, outputFile, requireRequests = false }) {
  if (!statsFile) throw Error('sccache-report requires --stats');
  const result = summarizeSccacheStats(JSON.parse(fs.readFileSync(statsFile, 'utf8')));
  if (summaryFile) fs.appendFileSync(summaryFile, result.summary + '\n');
  if (requireRequests && (!result.requests || !(result.hits + result.misses))) {
    throw Error('no cacheable compile requests');
  }
  if (outputFile) fs.appendFileSync(outputFile, `save=${result.save}\n`);
  return result;
}

function writeOutputs(file, values) {
  const text = formatOutputs(values);
  process.stdout.write(text);
  if (file) fs.appendFileSync(file, text);
}

/** Strict boolean option: true/'true' -> true; absent/false/'false' -> false; anything else throws. */
export function parseBool(value, name) {
  if (value === true || value === 'true') return true;
  if (value === undefined || value === false || value === 'false') return false;
  throw Error(`invalid --${name} '${value}' (expected true or false)`);
}

const csv = (value) =>
  String(value ?? '')
    .split(',')
    .map((item) => item.trim())
    .filter(Boolean);

const SMOKE_CHECKS = Object.freeze(['hello', 'macro']);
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
  const checks = csv(raw);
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

export function smokeSdk({
  sdk,
  platform,
  label,
  checks = SMOKE_CHECKS,
  spawn = spawnSync,
  hostPlatform = process.platform,
  baseEnv = process.env,
  environment,
  stdout = (text) => process.stdout.write(text),
  stderr = (text) => process.stderr.write(text),
}) {
  if (!sdk) throw Error('smoke requires --sdk');
  if (!platform) throw Error('smoke requires --platform');
  if (typeof environment !== 'function') throw Error('smoke requires environment');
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

export const SUBCOMMANDS = Object.freeze({
  pins(options) {
    writeOutputs(options['github-output'], pinOutputs());
  },
  async 'check-pins'() {
    const { PLATFORMS } = await import('./lib/platforms.mjs');
    const problems = checkPins(loadPins(), Object.keys(PLATFORMS));
    if (problems.length) throw Error('build/pins.json is invalid:\n  ' + problems.join('\n  '));
    console.log('build/pins.json OK');
  },
  async 'plan-ci'(options) {
    const { planCi } = await import('./ci/plans.mjs');
    writeOutputs(options['github-output'], planCi());
  },
  async 'plan-prepare'(options) {
    const { planPrepare } = await import('./ci/plans.mjs');
    const { resolvePreparePlan } = await import('./ci/runs.mjs');
    const plan = planPrepare({
      bootstrapMode: options['bootstrap-mode'] ?? process.env.INPUT_BOOTSTRAP_MODE,
      platforms: options.platforms ?? process.env.INPUT_PLATFORMS,
      sourceRefs: options['source-refs'] ?? process.env.INPUT_SOURCE_REFS,
    });
    writeOutputs(options['github-output'], resolvePreparePlan(plan, {
      repo: options.repo || process.env.GITHUB_REPOSITORY,
      currentRunId: process.env.GITHUB_RUN_ID,
    }));
  },
  async 'native-seed'(options) {
    const { prepareNativeSeed } = await import('./ci/artifacts.mjs');
    const { sdkPlatform } = await import('./lib/platforms.mjs');
    prepareNativeSeed(options.dir, options.native, sdkPlatform(options.platform));
  },
  async 'resolve-prepare'(options) {
    const [{ resolvePrepareRun }, { CI_PREPARE_ARTIFACTS }] = await Promise.all([
      import('./ci/runs.mjs'),
      import('./ci/config.mjs'),
    ]);
    // ci.yml downloads native-base-<CI host> and the CI SDK: verify them for auto and explicit ids,
    // and prefer a pins-matching run so pins-bump PRs still fall back to the newest complete one.
    const { runId, reason } = resolvePrepareRun({
      repo: options.repo || process.env.GITHUB_REPOSITORY,
      requested: options['run-id'] ?? process.env.INPUT_PREPARE_RUN_ID ?? '',
      preferPins: true,
      pinsText: fs.readFileSync(new URL('./pins.json', import.meta.url), 'utf8'),
      requiredArtifacts: [...CI_PREPARE_ARTIFACTS],
      log: console.log,
    });
    console.log(`PREPARE run_id=${runId} reason=${reason}`);
    writeOutputs(options['github-output'], { run: runId });
  },
  async 'unpack-base'(options) {
    const { unpackBase } = await import('./ci/artifacts.mjs');
    const { refs } = unpackBase({
      archive: options.archive || 'native-base.tar',
      dir: options.dir,
      verify: parseBool(options.verify, 'verify'),
    });
    writeOutputs(options['github-output'], { refs });
  },
  async 'unpack-sdk'(options) {
    const { unpackSdk, SDK_ARCHIVES } = await import('./ci/artifacts.mjs');
    const result = unpackSdk({
      archives: options.archives ? csv(options.archives) : SDK_ARCHIVES,
      dir: options.dir,
      verify: options.verify === undefined ? 'required' : String(options.verify),
      matchBase: options['match-base'] || '',
      fastSeed: parseBool(options['fast-seed'], 'fast-seed'),
    });
    console.log(
      result.seeded
        ? `SDK archive=${result.archive} fast-mode seed: refs not verified (unpack-base --verify is authoritative)`
        : `SDK archive=${result.archive} ref_dir=${result.refDir || 'none'}`,
    );
    if (options['github-output']) writeOutputs(options['github-output'], { refs: result.refs });
  },
  async smoke(options) {
    const { cleanSdkEnvironment } = await import('./lib/environment.mjs');
    const passed = smokeSdk({
      environment: cleanSdkEnvironment,
      sdk: options.sdk,
      platform: options.platform || process.env.PLATFORM,
      label: options.label,
      checks: parseChecks(options.checks),
    });
    console.log(`SMOKE label=${options.label} passed=${passed.join(',')}`);
  },
  'sccache-path'() {
    console.log(resolveSccachePath(process.env.SCCACHE_PATH));
  },
  'sccache-report'(options) {
    sccacheReport({
      statsFile: options.stats,
      summaryFile: options.summary || process.env.GITHUB_STEP_SUMMARY,
      outputFile: options['github-output'],
      requireRequests: String(options['require-requests'] ?? process.env.REQUIRE_REQUESTS) === 'true',
    });
  },
  async overlays(options) {
    const { downloadOverlays } = await import('./ci/artifacts.mjs');
    const plan = downloadOverlays({
      cross: options.cross ?? process.env.CROSS ?? '',
      runIds: options['run-ids'] ?? process.env.CROSS_RUN_IDS ?? '{}',
    });
    console.log(`OVERLAYS ${plan.map(({ target, runId }) => `${target}@${runId}`).join(' ') || '(none)'}`);
  },
});

export async function ciMain(argv = process.argv.slice(2)) {
  const [sub, ...rest] = argv;
  const handler = SUBCOMMANDS[sub];
  if (!handler) throw Error(`usage: node build/ci.mjs <${Object.keys(SUBCOMMANDS).join('|')}> [options]`);
  const options = parseCliArgs(rest);
  if (options._.length) throw Error(`unexpected positional arguments: ${options._.join(' ')}`);
  await handler(options);
}

if (main(import.meta.url)) {
  try {
    await ciMain();
  } catch (error) {
    console.error(`::error::${error.message}`);
    process.exitCode = 1;
  }
}
