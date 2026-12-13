#!/usr/bin/env node
/**
 * CI/CD command surface used by .github/workflows/*.yml and
 * .github/actions/setup-runner. Each subcommand replaces an inline `node -e` /
 * `node --input-type=module` block or a hardcoded YAML table:
 *
 *   pins            export node/sccache pins as step outputs (builtins only)
 *   check-pins      validate build/pins.json structure (lint job)
 *   plan-ci         ci.yml build matrix
 *   plan-prepare    prepare.yml matrix, CI SDK gate, source refs, LLVM reuse policy
 *   native-seed     stage current AST support and native tools for the seed compiler
 *   unpack-seed     download a pinned seed ZIP and verify its digest before extraction
 *   resolve-prepare pick/validate the Prepare run for ci.yml (all CI artifacts, prefer pins match)
 *   unpack-base     extract native-base.tar [+ verify refs vs build/pins.json] -> refs
 *   unpack-sdk      extract stage2/host-sdk-core/host-sdk archive, verify its refs
 *                   (--fast-seed true skips them only for a mode=fast seed host-sdk.tar)
 *   smoke           cjc --version + hello + @Derive[ToString] macro compile/run
 *   overlays        download + extract cross-std-* overlays for packaging
 *   sccache-path    resolve $SCCACHE_PATH (or its .exe) to the installed launcher
 *   sccache-report  job-summary hit rate, zero-request guard, save=<bool> output
 *
 * Outputs are appended to --github-output FILE as `key=value` lines.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

function writeOutputs(file, values) {
  const text = Object.entries(values)
    .map(([key, value]) => {
      const line = `${key}=${typeof value === 'object' ? JSON.stringify(value) : String(value)}`;
      if (/[\r\n]/.test(line)) throw Error(`output '${key}' must be single-line`);
      return line;
    })
    .join('\n');
  process.stdout.write(text + '\n');
  if (file) fs.appendFileSync(file, text + '\n');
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

export const SUBCOMMANDS = Object.freeze({
  async pins(options) {
    const { pinOutputs } = await import('./ci/pins.mjs');
    writeOutputs(options['github-output'], pinOutputs());
  },
  async 'check-pins'() {
    const [{ checkPins, readPins }, { PLATFORMS }] = await Promise.all([
      import('./ci/pins.mjs'),
      import('./common.mjs'),
    ]);
    const problems = checkPins(readPins(), Object.keys(PLATFORMS));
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
      reuseLlvm: options['reuse-llvm'] ?? process.env.INPUT_REUSE_LLVM,
    });
    writeOutputs(options['github-output'], resolvePreparePlan(plan, {
      repo: options.repo || process.env.GITHUB_REPOSITORY,
      currentRunId: process.env.GITHUB_RUN_ID,
    }));
  },
  async 'native-seed'(options) {
    const { prepareNativeSeed } = await import('./ci/seed.mjs');
    const { sdkPlatform } = await import('./common.mjs');
    await prepareNativeSeed(options.dir, options.native, sdkPlatform(options.platform));
  },
  async 'unpack-seed'(options) {
    const { unpackSeed } = await import('./ci/artifacts.mjs');
    await unpackSeed({
      repo: process.env.GITHUB_REPOSITORY,
      seed: JSON.parse(process.env.SEED),
      name: options.name,
      dir: options.dir,
    });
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
    const { smokeSdk, parseChecks } = await import('./ci/smoke.mjs');
    const passed = smokeSdk({
      sdk: options.sdk,
      platform: options.platform || process.env.PLATFORM,
      label: options.label,
      checks: parseChecks(options.checks),
    });
    console.log(`SMOKE label=${options.label} passed=${passed.join(',')}`);
  },
  async 'sccache-path'() {
    const { resolveSccachePath } = await import('./ci/sccache.mjs');
    console.log(resolveSccachePath(process.env.SCCACHE_PATH));
  },
  async 'sccache-report'(options) {
    const { sccacheReport } = await import('./ci/sccache.mjs');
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
  const { parseCliArgs } = sub === 'pins' ? { parseCliArgs: parseMinimalArgs } : await import('./common.mjs');
  const options = parseCliArgs(rest);
  if (options._.length) throw Error(`unexpected positional arguments: ${options._.join(' ')}`);
  await handler(options);
}

/** Minimal `--key value` / `--flag` parser for the builtins-only `pins` path. */
function parseMinimalArgs(argv) {
  const options = { _: [] };
  for (let index = 0; index < argv.length; index++) {
    const arg = argv[index];
    if (!arg.startsWith('--')) {
      options._.push(arg);
      continue;
    }
    const eq = arg.indexOf('=');
    if (eq > 0) options[arg.slice(2, eq)] = arg.slice(eq + 1);
    else if (argv[index + 1] !== undefined && !argv[index + 1].startsWith('--')) options[arg.slice(2)] = argv[++index];
    else options[arg.slice(2)] = true;
  }
  return options;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    await ciMain();
  } catch (error) {
    console.error(`::error::${error.message}`);
    process.exitCode = 1;
  }
}
