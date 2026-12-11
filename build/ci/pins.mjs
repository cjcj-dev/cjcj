/**
 * build/pins.json readers for CI. Builtins only: `pinOutputs` runs on the
 * runner image's preinstalled Node *before* actions/setup-node selects the
 * pinned version, so it must not pull in the build/common.mjs import graph.
 */

import fs from 'node:fs';

export const PINS_URL = new URL('../pins.json', import.meta.url);

export const readPins = (file = PINS_URL) => JSON.parse(fs.readFileSync(file, 'utf8'));

/** Tool versions exported as step outputs by .github/actions/setup-runner. */
export function pinOutputs(pins = readPins()) {
  const { node, sccache } = pins.toolchains ?? {};
  if (typeof node !== 'string' || !/^\d+(\.\d+){0,2}$/.test(node)) throw Error(`invalid toolchains.node pin '${node}'`);
  if (typeof sccache !== 'string' || !/^v\d+\.\d+\.\d+\S*$/.test(sccache)) {
    throw Error(`invalid toolchains.sccache pin '${sccache}'`);
  }
  return { node, sccache };
}

export const REQUIRED_REPOS = Object.freeze([
  'llvm', 'runtime', 'compiler', 'stdx', 'tools', 'javaInterop', 'bounds', 'pcre2', 'flatbuffers',
]);
export const REQUIRED_CROSS_SDKS = Object.freeze(['androidNdk', 'ohos', 'wasiSysroot']);
export const REQUIRED_TOOLCHAINS = Object.freeze([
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
