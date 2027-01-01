/**
 * Preserve the llvm.ref/runtime.ref pair expected by native-base and SDK
 * archives. The legacy runtime ref is metadata only; cjcjRuntime pins the GC probes.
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
