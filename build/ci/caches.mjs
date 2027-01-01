/** Cache identities for artifacts shared between Release workflow runs. */

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { loadPins } from '../common.mjs';

// Each release cross-stdlib matrix leg owns exactly one target. Keep this
// version separate from the old grouped-leg cache entries so a stale archive
// can never be restored for a differently shaped leg.
export const CROSS_STD_CACHE_VERSION = 'v2';

function canonical(value) {
  if (Array.isArray(value)) return value.map(canonical);
  if (value && typeof value === 'object')
    return Object.fromEntries(Object.keys(value).sort().map((key) => [key, canonical(value[key])]));
  return value;
}

function sha256(value) {
  return crypto.createHash('sha256').update(value).digest('hex');
}

/**
 * Returns the content identity used by a cross-stdlib cache entry.
 *
 * `refs` comes from the unpacked stage2 SDK and therefore carries the exact
 * LLVM/runtime commits used by that compiler. The pin slice covers the source
 * compiler, runtime, LLVM and every downloaded cross SDK. The compiler package
 * tree and target are included separately because they are not represented by
 * build/pins.json.
 */
export function crossStdCacheInputs({
  platform,
  target,
  refs = '',
  crossPinHash = '',
  compilerTreeHash = '',
  recipeHash = '',
  stdxRecipeHash = '',
  cjpmHostDigest = '',
  pins = loadPins(),
}) {
  if (!/^[a-z0-9-]+$/.test(String(platform))) throw Error(`invalid cross-std cache platform '${platform}'`);
  if (!/^[a-z0-9_-]+$/.test(String(target))) throw Error(`invalid cross-std cache target '${target}'`);
  if (!String(refs)) throw Error('cross-std cache refs are required');
  if (!/^[0-9a-f]{32,64}$/.test(String(compilerTreeHash)))
    throw Error('cross-std compiler tree hash must be a hexadecimal digest');
  const repos = pins.repos ?? {};
  const wasm = target.startsWith('wasm32-');
  if (wasm && !stdxRecipeHash) throw Error('cross-std cache key for ' + target + ' requires the stdx recipe hash');
  if (wasm && !/^[0-9a-f]{64}$/.test(cjpmHostDigest)) throw Error('missing or invalid host cjpm artifact digest for ' + target);
  return canonical({
    platform,
    target,
    refs,
    crossPinHash,
    compilerTreeHash,
    recipeHash,
    runtimeVersion: pins.runtimeVersion ?? '',
    repos: {
      compiler: repos.compiler?.sha ?? '',
      llvm: repos.llvm?.sha ?? '',
      runtime: repos.runtime?.sha ?? '',
      cjcjRuntime: repos.cjcjRuntime?.sha ?? '',
      // Only the wasm32 archives carry a stdx, so a stdx bump keeps every other target's cache.
      ...(wasm ? { stdx: repos.stdx?.sha ?? '', tools: repos.tools?.sha ?? '' } : {}),
    },
    ...(wasm ? { stdxRecipeHash, cjpmHostDigest } : {}),
    crossSdks: pins.crossSdks ?? {},
  });
}

/** Returns a cross-std cache key whose digest changes for any build input. */
export function crossStdCacheKey(inputs) {
  const normalized = crossStdCacheInputs(inputs);
  const identity = JSON.stringify(normalized);
  const { platform, target } = normalized;
  return `cross-std-${CROSS_STD_CACHE_VERSION}-${platform}-${target}-${sha256(identity)}`;
}

/**
 * Hashes a compiler checkout's packages tree without depending on filesystem
 * mtimes or directory enumeration order. This is useful outside Git-backed
 * source fetches and is also a convenient unit-test fixture.
 */
export function compilerPackagesTreeHash(root) {
  const base = path.resolve(root);
  const entries = [];
  const visit = (dir, relative) => {
    for (const name of fs.readdirSync(dir).sort()) {
      const file = path.join(dir, name);
      const rel = path.posix.join(relative, name);
      const stat = fs.lstatSync(file);
      if (stat.isDirectory()) visit(file, rel);
      else if (stat.isFile()) entries.push([rel, fs.readFileSync(file)]);
    }
  };
  visit(base, '');
  const hash = crypto.createHash('sha256');
  for (const [name, data] of entries) {
    hash.update(name).update('\0').update(data).update('\0');
  }
  return hash.digest('hex');
}

