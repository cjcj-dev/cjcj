/**
 * Subtree-scoped cache keys for the Prepare native base.
 *
 * The runtime repository carries both the native runtime (`runtime/`) and the
 * standard library (`stdlib/`), so keying native caches on its commit SHA meant a
 * stdlib-only change (e.g. stdlib/libs/std/posix/native/native.c) rebuilt the
 * runtime and LLVM. Instead:
 *   - runtime_tree:   git tree id of `runtime/` (layout and deferred runtime test inputs);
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

/** Accept only a complete literal tuple/list. A partial digest can reuse stale LLVM. */
export function layoutSources(text) {
  // Allow the generator's read loop, but reject reassignments and mutations.
  const declarations = (text ?? '').replace(/^[ \t]*for \w+ in SOURCES:[ \t]*$/gm, '');
  if (declarations.match(/\bSOURCES\b/g)?.length !== 1) return null;
  const match = /^SOURCES[ \t]*=[ \t]*(?:\(([^()]*)\)|\[([^\]]*)\])[ \t]*$/m.exec(text);
  if (!match || (match[1] !== undefined && !match[1].includes(','))) return null;
  const items = (match[1] ?? match[2]).trim().replace(/,$/, '').split(',');
  const paths = [];
  for (const item of items) {
    const literal = /^(['"])(?:\.\/)?([\w./-]+)\1$/.exec(item.trim());
    if (!literal) return null;
    paths.push(literal[2]);
  }
  return paths;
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
