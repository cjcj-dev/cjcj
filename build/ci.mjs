#!/usr/bin/env node
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { formatOutputs, loadPins, main, parseCliArgs, rmrf } from './common.mjs';
import { crossStdCacheKey } from './ci/caches.mjs';
import { nativeSourceKeys } from './ci/source-keys.mjs';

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
  'llvm', 'runtime', 'cjcjRuntime', 'compiler', 'std', 'stdx', 'tools',
  'javaInterop', 'bounds', 'pcre2', 'flatbuffers', 'cjcjLibs',
]);
const REQUIRED_CROSS_SDKS = Object.freeze(['androidNdk', 'ohos', 'wasiSysroot', 'wasip2']);
const REQUIRED_TOOLCHAINS = Object.freeze([
  'node', 'sccache', 'lombok', 'cmakeMacos', 'libxml2', 'windowsLlvmMingw', 'linuxWindowsLlvmMingw',
  'linuxCrossMingw', 'staticLibs', 'python', 'cjbind',
]);

/** Structural validation of build/pins.json (ci.yml lint job). Returns the list of problems. */
export function checkPins(pins, platformKeys) {
  const problems = [];
  const { repos = {}, hostSdk = {}, crossSdks = {}, toolchains = {} } = pins;
  const checkArchivePin = (label, entry) => {
    if (!/^https?:\/\//.test(entry?.url ?? '')) problems.push(`${label}.url must be an http(s) URL`);
    if (!/^[0-9a-f]{64}$/.test(entry?.sha256 ?? '')) problems.push(`${label}.sha256 must be 64-hex`);
    if (entry?.size != null && !(entry.size > 0)) problems.push(`${label}.size must be positive`);
  };
  for (const name of REQUIRED_REPOS) {
    if (!/^https?:\/\//.test(repos[name]?.url ?? '')) problems.push(`repos.${name}.url must be an http(s) URL`);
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
  if (crossSdks.wasiSysroot) checkArchivePin('crossSdks.wasiSysroot', crossSdks.wasiSysroot);
  for (const osName of ['linux', 'windows', 'darwin']) {
    if (crossSdks.ohos?.[osName]) checkArchivePin(`crossSdks.ohos.${osName}`, crossSdks.ohos[osName]);
  }
  if (crossSdks.wasip2) {
    for (const part of ['sysroot', 'command', 'reactor', 'wasiHttp', 'witBindgen']) {
      if (crossSdks.wasip2[part]) checkArchivePin(`crossSdks.wasip2.${part}`, crossSdks.wasip2[part]);
    }
    for (const group of ['wasmTools', 'wasmToolsP3']) {
      for (const key of platformKeys) {
        if (crossSdks.wasip2[group]?.[key]) checkArchivePin(`crossSdks.wasip2.${group}.${key}`, crossSdks.wasip2[group][key]);
      }
    }
  }
  for (const name of ['lombok', 'cmakeMacos', 'libxml2', 'windowsLlvmMingw', 'linuxWindowsLlvmMingw']) {
    if (toolchains[name]) checkArchivePin(`toolchains.${name}`, toolchains[name]);
  }
  if (toolchains.nodeDarwinX64Sha256 != null && !/^[0-9a-f]{64}$/.test(toolchains.nodeDarwinX64Sha256)) {
    problems.push('toolchains.nodeDarwinX64Sha256 must be 64-hex');
  }
  for (const key of platformKeys) {
    if (toolchains.sccacheSha256 && !/^[0-9a-f]{64}$/.test(toolchains.sccacheSha256[key] ?? '')) {
      problems.push(`toolchains.sccacheSha256.${key} must be 64-hex`);
    }
  }
  for (const [key, entry] of Object.entries(toolchains.python ?? {})) checkArchivePin(`toolchains.python.${key}`, entry);
  for (const [key, entry] of Object.entries(toolchains.cjbind ?? {})) {
    if (key === 'version') continue;
    if (entry && typeof entry === 'object' && 'sha' in entry) {
      if (!/^[0-9a-f]{40}$/.test(entry.sha ?? '')) problems.push(`toolchains.cjbind.${key}.sha must be a 40-hex commit`);
    } else if (entry && typeof entry === 'object') {
      checkArchivePin(`toolchains.cjbind.${key}`, entry);
    }
  }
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

// runtime_core excludes the legacy runtime.ref metadata, but includes cjcjRuntime.
export const PIN_HASH_COMPONENTS = Object.freeze(['llvm', 'runtime', 'runtime_core', 'stdlib', 'extras', 'cross']);

function canonicalObject(value) {
  if (Array.isArray(value)) return value.map(canonicalObject);
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.keys(value).sort().map((key) => [key, canonicalObject(value[key])]));
  }
  return value;
}

/**
 * Computes a component-scoped SHA-256 fingerprint over only the build/pins.json
 * fields that affect `component` on `platform`, so bumping unrelated pins
 * (e.g. runtime or tools) never invalidates LLVM or stdlib caches.
 */
export function stage3CacheKeyHash({ refFiles, repoInputs }) {
  const hash = crypto.createHash('sha256');
  for (const file of refFiles) {
    hash.update(file + '\0');
    hash.update(fs.existsSync(file) ? fs.readFileSync(file) : 'missing');
    hash.update('\0');
  }
  return hash.digest('hex').slice(0, 16) + '-' + String(repoInputs).slice(0, 16);
}

export function componentPinHash(component, platform = 'linux-x64', pins = loadPins()) {
  if (!PIN_HASH_COMPONENTS.includes(component)) {
    throw Error(`unknown pin-hash component '${component}' (expected ${PIN_HASH_COMPONENTS.join(', ')})`);
  }
  const { runtimeVersion, repos = {}, toolchains = {}, crossSdks = {} } = pins;
  const isWin = platform === 'windows-x64';
  const isMac = platform.startsWith('darwin-');
  let slice;
  if (component === 'llvm') {
    // Prepare cross-builds windows-x64 and darwin-* on Linux, so the host's Python counts as well.
    const pyKey = isWin ? 'windows-x64-pbs' : platform;
    slice = {
      platform,
      llvm: repos.llvm?.sha ?? '',
      compiler: repos.compiler?.sha ?? '',
      bounds: repos.bounds?.sha ?? '',
      flatbuffers: repos.flatbuffers?.sha ?? '',
      libxml2: toolchains.libxml2 ?? null,
      python: toolchains.python?.[pyKey] ?? null,
      ...(isMac || isWin ? { hostPython: toolchains.python?.['linux-x64'] ?? null } : {}),
      ...(isMac ? { cmakeMacos: toolchains.cmakeMacos ?? null } : {}),
      ...(isWin ? { linuxWindowsLlvmMingw: toolchains.linuxWindowsLlvmMingw ?? null } : {}),
    };
  } else if (component === 'runtime' || component === 'runtime_core') {
    slice = {
      platform,
      runtimeVersion: runtimeVersion ?? '',
      cjcjRuntime: repos.cjcjRuntime?.sha ?? '',
      ...(component === 'runtime' ? { runtime: repos.runtime?.sha ?? '' } : { scope: 'runtime-core' }),
      ...(isMac ? { cmakeMacos: toolchains.cmakeMacos ?? null } : {}),
      ...(isWin ? { linuxWindowsLlvmMingw: toolchains.linuxWindowsLlvmMingw ?? null } : {}),
    };
  } else if (component === 'stdlib') {
    slice = {
      platform,
      // Final std objects are code-generated by the stage2 compiler against the
      // pinned LLVM, so an LLVM bump must never restore a stale final-std cache.
      llvm: repos.llvm?.sha ?? '',
      runtimeVersion: runtimeVersion ?? '',
      cjcjRuntime: repos.cjcjRuntime?.sha ?? '',
      std: repos.std?.sha ?? '',
      pcre2: repos.pcre2?.sha ?? '',
      compiler: repos.compiler?.sha ?? '',
      flatbuffers: repos.flatbuffers?.sha ?? '',
      ...(isMac ? { cmakeMacos: toolchains.cmakeMacos ?? null } : {}),
      ...(isWin
        ? {
            linuxWindowsLlvmMingw: toolchains.linuxWindowsLlvmMingw ?? null,
            windowsLlvmMingw: toolchains.windowsLlvmMingw ?? null,
          }
        : {}),
    };
  } else if (component === 'extras') {
    const cjbindKey = platform === 'darwin-x64' ? 'darwin-x64-source' : platform;
    slice = {
      platform,
      stdx: repos.stdx?.sha ?? '',
      tools: repos.tools?.sha ?? '',
      compiler: repos.compiler?.sha ?? '',
      javaInterop: platform === 'linux-x64' ? (repos.javaInterop?.sha ?? '') : '',
      lombok: platform === 'linux-x64' || isWin ? (toolchains.lombok ?? null) : null,
      cjbind: toolchains.cjbind?.[cjbindKey] ?? null,
      ...(isMac ? { cmakeMacos: toolchains.cmakeMacos ?? null } : {}),
      ...(isWin ? { windowsLlvmMingw: toolchains.windowsLlvmMingw ?? null } : {}),
    };
  } else {
    slice = {
      platform,
      runtimeVersion: runtimeVersion ?? '',
      cjcjRuntime: repos.cjcjRuntime?.sha ?? '',
      std: repos.std?.sha ?? '',
      pcre2: repos.pcre2?.sha ?? '',
      compiler: repos.compiler?.sha ?? '',
      llvm: repos.llvm?.sha ?? '',
      flatbuffers: repos.flatbuffers?.sha ?? '',
      crossSdks,
      ...(isMac ? { cmakeMacos: toolchains.cmakeMacos ?? null } : {}),
    };
  }
  return crypto.createHash('sha256').update(JSON.stringify(canonicalObject(slice))).digest('hex').slice(0, 32);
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
    // Skip uploading a duplicate cache tarball when zero new objects were compiled.
    save: stats.compile_requests > 0 && misses > 0,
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
const ALL_SMOKE_CHECKS = Object.freeze(['hello', 'macro', 'runtime-abi']);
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
    'runtime-abi': {
      // Exercises the Linux default --runtime-abi=cangjie metadata query path (rt_obj / rt_loader).
      source:
        'import std.reflect.*\nclass SmokeAbiProbe { let v: Int64 = 7 }\n' +
        `main(): Int64 { let ti = ClassTypeInfo.of(SmokeAbiProbe()); println("${label}-runtime-abi-ok:" + ti.name); return 0 }\n`,
      expect: `${label}-runtime-abi-ok:SmokeAbiProbe`,
    },
  };
}

export function parseChecks(raw = SMOKE_CHECKS.join(',')) {
  const checks = csv(raw);
  if (!checks.length) throw Error('smoke test needs at least one check');
  for (const check of checks) {
    if (!ALL_SMOKE_CHECKS.includes(check))
      throw Error(`unknown smoke check '${check}' (expected ${ALL_SMOKE_CHECKS.join(', ')})`);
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
  async 'source-fingerprint'(options) {
    const { sourceFingerprint } = await import('./lib/source-fingerprint.mjs');
    if (parseBool(options['ci-gate'], 'ci-gate')) {
      const { ciGate } = await import('./ci/runs.mjs');
      writeOutputs(options['github-output'], ciGate({
        repo: process.env.GITHUB_REPOSITORY, sha: process.env.GITHUB_SHA,
        event: process.env.GITHUB_EVENT_NAME, currentRunId: process.env.GITHUB_RUN_ID,
        branch: process.env.GITHUB_BASE_REF || process.env.GITHUB_REF_NAME,
        base: process.env.BASE_SHA, log: console.log,
      }));
    } else {
      const source_fingerprint = sourceFingerprint(options.ref ?? 'HEAD');
      if (options['github-output']) writeOutputs(options['github-output'], { source_fingerprint });
      else console.log(source_fingerprint);
    }
  },
  'source-keys'(options) {
    const keys = nativeSourceKeys(loadPins().repos, { llvm: options['llvm-ref'], runtime: options['runtime-ref'] });
    writeOutputs(options['github-output'], keys);
  },
  'pin-hash'(options) {
    const platform = options.platform || process.env.PLATFORM || 'linux-x64';
    const selected = options.components ? csv(options.components) : [...PIN_HASH_COMPONENTS];
    if (!selected.length) throw Error('pin-hash requires at least one component');
    const pins = loadPins();
    const out = Object.fromEntries(selected.map((name) => [name, componentPinHash(name, platform, pins)]));
    if (parseBool(options['base-refs'], 'base-refs')) {
      const { llvm, runtime } = nativeSourceKeys(pins.repos);
      out.refs = [llvm, runtime].join('.');
    }
    if (options['repo-shas']) {
      for (const name of csv(options['repo-shas'])) {
        const sha = pins.repos?.[name]?.sha;
        if (!sha) throw Error(`unknown repo '${name}' for --repo-shas`);
        out[`${name}_sha`] = sha;
      }
    }
    writeOutputs(options['github-output'], out);
  },
  'cross-std-cache-key'(options) {
    const platform = options.platform || process.env.PLATFORM || '';
    const target = options.target || process.env.TARGET || '';
    const refs = options.refs || process.env.CROSS_STD_REFS || '';
    const crossPinHash = options['pin-hash'] || process.env.CROSS_STD_PIN_HASH || '';
    const compilerTreeHash = options['compiler-tree'] || process.env.COMPILER_TREE_HASH || '';
    const recipeHash = options.recipe || process.env.CROSS_STD_RECIPE_HASH || '';
    const stdxRecipeHash = options['stdx-recipe'] || '';
    const cjpmHostDigest = options['cjpm-host-digest'];
    const key = crossStdCacheKey({ platform, target, refs, crossPinHash, compilerTreeHash, recipeHash, stdxRecipeHash, cjpmHostDigest });
    writeOutputs(options['github-output'], { key });
  },
  // Stage 3 target-cache key component: native LLVM/runtime refs plus the repo-side build
  // inputs hash. The release VERSION is deliberately absent (it lives in cjc_runtime_config.o).
  'stage3-cache-key'(options) {
    const refs = String(options.refs || '').split(',').filter(Boolean);
    if (!refs.length) throw Error('stage3-cache-key requires --refs');
    const hash = stage3CacheKeyHash({ refFiles: refs, repoInputs: options['repo-inputs'] || '' });
    writeOutputs(options['github-output'], { hash });
  },
  // Cache key of native-base-windows-x64's source-built CPython; with --dir, also whether
  // <dir>/python holds a complete build of that key (gates the cache save).
  async 'cpython-key'(options) {
    const platform = options.platform || process.env.PLATFORM || '';
    if (platform !== 'windows-x64') throw Error(`cpython-key: only windows-x64 builds CPython from source, got '${platform}'`);
    const { windowsCpythonCacheKey, windowsCpythonReady } = await import('./lib/sdk-install.mjs');
    const pin = loadPins().toolchains?.python?.['windows-x64-source'];
    const out = { key: windowsCpythonCacheKey(pin) };
    if (options.dir) out.ready = String(windowsCpythonReady(path.resolve(options.dir), pin));
    console.log(Object.entries(out).map(([k, v]) => `${k}=${v}`).join(' '));
    writeOutputs(options['github-output'], out);
  },
  // Digest of the cjpm manifests the incremental source fingerprint covers (ci.yml target caches).
  async 'cjpm-manifest-digest'(options) {
    const { manifestDigest } = await import('./lib/source-stamps.mjs');
    const sha256 = manifestDigest(path.resolve(options.root || '.'));
    console.log(`cjpm manifests sha256=${sha256}`);
    writeOutputs(options['github-output'], { sha256 });
  },
  async 'check-pins'() {
    const { PLATFORMS } = await import('./lib/platforms.mjs');
    const problems = checkPins(loadPins(), Object.keys(PLATFORMS));
    if (problems.length) throw Error('build/pins.json is invalid:\n  ' + problems.join('\n  '));
    console.log('build/pins.json OK');
  },
  async 'plan-ci'(options) {
    const { planCi } = await import('./ci/plans.mjs');
    writeOutputs(
      options['github-output'],
      planCi({ fullBootstrap: options['full-bootstrap'] ?? process.env.INPUT_FULL_BOOTSTRAP }),
    );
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
    const [{ listRunArtifacts, resolvePrepareRun }, { CI_PREPARE_ARTIFACTS }] = await Promise.all([
      import('./ci/runs.mjs'),
      import('./ci/config.mjs'),
    ]);
    const repoName = options.repo || process.env.GITHUB_REPOSITORY;
    // ci.yml downloads native-base-<CI host> and the CI SDK: verify them for auto and explicit ids,
    // and prefer a pins-matching run so pins-bump PRs still fall back to the newest complete one
    // built with the same LLVM pin (an LLVM pin change fails closed inside resolvePrepareRun).
    const { runId, reason } = resolvePrepareRun({
      repo: repoName,
      requested: options['run-id'] ?? process.env.INPUT_PREPARE_RUN_ID ?? '',
      preferPins: true,
      pinsText: fs.readFileSync(new URL('./pins.json', import.meta.url), 'utf8'),
      requiredArtifacts: [...CI_PREPARE_ARTIFACTS],
      log: console.log,
    });
    const available = listRunArtifacts({ repo: repoName, runId });
    const hasArm64CiSdk = available.has('ci-sdk-linux-aarch64');
    // Only an auto run whose build/pins.json equals the checkout may be verified against it:
    // explicit ids (e.g. [override:] Prepare runs) and same-LLVM fallbacks legitimately differ.
    const pinsMatch = reason === 'auto-pins-match';
    console.log(`PREPARE run_id=${runId} reason=${reason} pins_match=${pinsMatch} has_arm64_ci_sdk=${hasArm64CiSdk}`);
    writeOutputs(options['github-output'], { run: runId, pins_match: pinsMatch, has_arm64_ci_sdk: hasArm64CiSdk });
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
  async 'fetch-release-seed'(options) {
    const { fetchReleaseSeed } = await import('./ci/release-seed.mjs');
    const { downloadFile } = await import('./lib/download.mjs');
    const platforms = String(options.platforms ?? '').trim();
    await fetchReleaseSeed({
      ...(options.repo ? { repo: String(options.repo) } : {}),
      version: options.version,
      platforms: platforms.startsWith('[') ? JSON.parse(platforms) : csv(platforms),
      out: options.out,
      download: (url, dest) => downloadFile(url, dest),
      log: (line) => console.log(line),
    });
  },
  async 'stage-seed-runtime'(options) {
    const { stageSeedRuntime } = await import('./ci/artifacts.mjs');
    stageSeedRuntime(options);
  },
  async 'unpack-sdk'(options) {
    const { unpackSdk, SDK_ARCHIVES } = await import('./ci/artifacts.mjs');
    const result = unpackSdk({
      archives: options.archives ? csv(options.archives) : SDK_ARCHIVES,
      dir: options.dir,
      verify: options.verify === undefined ? 'required' : String(options.verify),
      matchBase: options['match-base'] || '',
      compilerSha: options['compiler-sha'],
      version: options.version,
      fastSeed: parseBool(options['fast-seed'], 'fast-seed'),
      keepArchive: parseBool(options['keep-archive'], 'keep-archive'),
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
  async 'stage3-smoke'(options) {
    if (!options.sdk || options.sdk === true) {
      throw Error('usage: node build/ci.mjs stage3-smoke --sdk <stage3-sdk> [--platform <key>] [--require-run]');
    }
    const requireRun = parseBool(options['require-run'], 'require-run');
    const [{ runStage3Probe }, { sdkPlatform }] = await Promise.all([
      import('./ci/smoke.mjs'),
      import('./lib/platforms.mjs'),
    ]);
    const platform = sdkPlatform(options.platform || process.env.PLATFORM);
    const result = runStage3Probe({ sdk: options.sdk, platform });
    // Gates placed on a runner that must execute the compiler (native Windows, darwin-x64 under
    // Rosetta) pass --require-run so a host/target mismatch cannot silently skip the check.
    if (requireRun && result !== 'passed') {
      throw Error(`stage3 bootstrap self-check did not run for ${platform.key} on ${process.platform}-${process.arch} (--require-run)`);
    }
    console.log(`STAGE3-SMOKE platform=${platform.key} result=${result}`);
  },
  async 'pgo-train'(options) {
    const { trainStage3Pgo } = await import('./ci/pgo.mjs');
    trainStage3Pgo(options);
  },
  // Prepare LLVM shards: tar-free sccache hand-off that behaves the same on Linux, macOS and
  // Windows Git Bash (see build/ci/llvm-shard-cache.mjs).
  async 'llvm-shard-snapshot'(options) {
    const { snapshotCache } = await import('./ci/llvm-shard-cache.mjs');
    console.log(`llvm-shard: ${snapshotCache(options.dir, options.manifest)} restored sccache files in ${options.dir}`);
  },
  async 'llvm-shard-collect'(options) {
    const { collectNewCacheFiles } = await import('./ci/llvm-shard-cache.mjs');
    const { files, bytes } = collectNewCacheFiles(options.dir, options.manifest, options.out);
    console.log(`llvm-shard: collected ${files} new sccache files (${(bytes / 1048576).toFixed(1)} MiB) into ${options.out}`);
  },
  async 'llvm-shard-seed'(options) {
    const { seedCache } = await import('./ci/llvm-shard-cache.mjs');
    const { seeded, skipped } = seedCache(options.from, options.dir);
    console.log(`llvm-shard: seeded ${seeded} shard sccache files into ${options.dir} (${skipped} already present)`);
  },
  async 'rerun-unacquired'() {
    const { rerunUnacquired } = await import('./ci/runs.mjs');
    const { GITHUB_REPOSITORY: repo, RUN_ID: runId, RUN_ATTEMPT: attempt } = process.env;
    const error = rerunUnacquired({ repo, runId, attempt: Number(attempt) });
    console.log(error ? `run ${runId} is not rerun: ${error}` : `run ${runId}: rerunning the jobs that never got a runner`);
  },
  async 'download-start'(options) {
    const { startDownload } = await import('./ci/background-download.mjs');
    const list = startDownload({ name: options.name, artifacts: process.env.ARTIFACTS, dir: options.dir });
    console.log(`downloading in the background: ${list.map(({ artifact }) => artifact).join(', ')}`);
  },
  async 'download-wait'(options) {
    const { waitDownload } = await import('./ci/background-download.mjs');
    console.log(`background download '${options.name}' took ${await waitDownload({ name: options.name })}s`);
  },
  async 'sccache-artifact-restore'(options) {
    const { restoreSccacheArtifact } = await import('./ci/sccache-artifact.mjs');
    const run = restoreSccacheArtifact({ name: options.name, dir: options.dir });
    if (options['github-output']) writeOutputs(options['github-output'], { run });
    console.log(run ? `sccache: started from ${options.name} of Prepare run ${run}` : `sccache: no usable ${options.name} artifact`);
  },
  async 'sccache-backend'(options) {
    const { sccacheBackend } = await import('./ci/sccache-backend.mjs');
    const result = sccacheBackend({
      bucket: process.env.SCCACHE_S3_BUCKET_INPUT ?? '',
      endpoint: process.env.SCCACHE_S3_ENDPOINT_INPUT ?? '',
      region: process.env.SCCACHE_S3_REGION_INPUT ?? '',
      keyPrefix: process.env.SCCACHE_S3_KEY_PREFIX_INPUT ?? '',
      hasCredentials: process.env.HAS_CREDENTIALS === 'true',
      platform: options.platform ?? process.env.PLATFORM ?? '',
    });
    if (result.warning) console.log(`::warning::${result.warning}`);
    const env = { ...result.env, SCCACHE_BACKEND: result.backend };
    if (options['github-env']) fs.appendFileSync(options['github-env'], Object.entries(env).map(([k, v]) => `${k}=${v}\n`).join(''));
    if (options['github-output']) fs.appendFileSync(options['github-output'], `backend=${result.backend}\n`);
    console.log(`sccache: backend=${result.backend}`);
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
    const plan = await downloadOverlays({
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
