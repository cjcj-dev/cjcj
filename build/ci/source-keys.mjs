/**
 * Subtree-scoped cache keys for the Prepare native base.
 *
 * The runtime repository carries both the native runtime (`runtime/`) and the
 * standard library (`stdlib/`), so keying native caches on its commit SHA meant a
 * stdlib-only change (e.g. stdlib/libs/std/posix/native/native.c) rebuilt the
 * runtime and LLVM. Instead:
 *   - runtime_tree:   git tree id of `runtime/` (everything build-runtime.mjs compiles);
 *   - runtime_layout: digest of runtime/tools/generate-runtime-layout.py plus every file
 *                     its SOURCES tuple reads - the only runtime input LLVM's configure
 *                     consumes. If SOURCES cannot be parsed or resolved, it conservatively
 *                     falls back to runtime_tree.
 * The native base still records the exact repo HEADs in llvm.ref/runtime.ref, so pin
 * provenance verification is unchanged.
 */
import { execFileSync } from 'node:child_process';
import crypto from 'node:crypto';

export const RUNTIME_CORE_DIR = 'runtime';
export const RUNTIME_LAYOUT_SCRIPT = 'runtime/tools/generate-runtime-layout.py';

export const gitIn = (dir) => (...args) =>
  execFileSync('git', ['-C', dir, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();

function objectId(git, rev) {
  try {
    return git('rev-parse', '--verify', '--quiet', rev) || null;
  } catch {
    return null;
  }
}

/** Paths named in the generator's `SOURCES = (...)` tuple, or null if it has none. */
export function layoutSources(text) {
  const match = /^\s*SOURCES\s*=\s*[([]([^)\]]*)[)\]]/m.exec(text ?? '');
  if (!match) return null;
  const list = [...match[1].matchAll(/['"]([^'"\n]+)['"]/g)].map((m) => m[1].replace(/^\.\//, ''));
  return list.length ? list : null;
}

/**
 * @param {string} runtimeDir checkout of the runtime repository
 * @param {{ git?: (...args: string[]) => string }} [deps]
 */
export function runtimeSourceKeys(runtimeDir, { git = gitIn(runtimeDir) } = {}) {
  const tree = objectId(git, `HEAD:${RUNTIME_CORE_DIR}`);
  if (!tree) throw Error(`${runtimeDir}: no ${RUNTIME_CORE_DIR}/ tree at HEAD`);
  const fallback = { runtime_tree: tree, runtime_layout: `tree-${tree}`, runtime_layout_mode: 'tree' };
  const script = objectId(git, `HEAD:${RUNTIME_LAYOUT_SCRIPT}`);
  if (!script) return fallback;
  const sources = layoutSources(git('cat-file', '-p', script));
  if (!sources) return fallback;
  const entries = [`${RUNTIME_LAYOUT_SCRIPT} ${script}`];
  for (const source of sources) {
    const candidates = [`runtime/src/${source}`, `runtime/${source}`, source, `runtime/tools/${source}`];
    const hit = candidates.map((p) => [p, objectId(git, `HEAD:${p}`)]).find(([, id]) => id);
    if (!hit) return fallback;
    entries.push(`${hit[0]} ${hit[1]}`);
  }
  const digest = crypto.createHash('sha256').update(entries.join('\n')).digest('hex');
  return { runtime_tree: tree, runtime_layout: `layout-${digest}`, runtime_layout_mode: 'sources' };
}
