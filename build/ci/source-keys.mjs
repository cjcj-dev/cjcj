/**
 * Resolve the llvm.ref source commit expected by native-base and SDK archives.
 */
export function nativeSourceKeys(repos, overrides = {}) {
  const keys = {};
  for (const name of ['llvm']) {
    const sha = overrides[name] || repos[name]?.sha;
    if (!/^[0-9a-f]{40}$/.test(sha)) throw Error(`invalid ${name} source commit: ${sha}`);
    keys[name] = sha;
  }
  return keys;
}
