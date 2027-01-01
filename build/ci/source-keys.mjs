/**
 * Resolve native-base provenance before any checkout. cjcj-llvm tracks its own
 * runtime layout header; the legacy runtime commit identifies the Linux GC
 * probes. Neither ref identifies std, which has its own component pin.
 */
export function nativeSourceKeys(repos, overrides = {}) {
  const keys = {};
  for (const name of ['llvm', 'runtime']) {
    const sha = overrides[name] || repos[name]?.sha;
    if (!/^[0-9a-f]{40}$/.test(sha)) throw Error(`invalid ${name} source commit: ${sha}`);
    keys[name] = sha;
  }
  return keys;
}
