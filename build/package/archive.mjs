/**
 * How package-sdk.mjs compresses an SDK tree into its release archive.
 *
 * Linux and macOS .tar.gz archives use pigz when it is on PATH, so compression
 * runs on every core instead of one. The output is still a plain gzip stream with
 * the same .tar.gz name, so every consumer is unaffected. Without pigz both fall
 * back to tar's single-threaded -czf, as before.
 */
import childProcess from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

// Absolute path of pigz on PATH, or null. Looked up on disk rather than by spawning
// it so the probe never runs a tool and never depends on its exit status.
export function parallelGzip(searchPath = process.env.PATH || '') {
  for (const dir of searchPath.split(path.delimiter)) {
    if (!dir) continue;
    const candidate = path.join(dir, 'pigz');
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {}
  }
  return null;
}

/**
 * The tar invocation for one SDK archive.
 * Returns { tarArgs } for a single tar command, or { tarArgs, compressor } when
 * tar must write an uncompressed stream to stdout for `compressor` to deflate.
 *
 * macOS pipes tar into pigz rather than passing pigz to tar: the default macOS
 * tar is bsdtar, where -I means "read file names from" (not "compress with"),
 * and gtar is only used when it happens to be installed. `tar -cf -` behaves
 * the same in both, so the pipe works whichever tar is picked.
 */
export function sdkArchiveCommand({ os, ci = false, gzip = null, archive, dir, entry }) {
  const tail = ['-C', dir, entry];
  if (ci) return { tarArgs: ['-I', (gzip || 'gzip') + ' -1', '-cf', archive, ...tail] };
  if (os === 'win32') return { tarArgs: ['--format', 'zip', '-cf', archive, ...tail] };
  if (gzip && os === 'linux') return { tarArgs: ['-I', gzip, '-cf', archive, ...tail] };
  if (gzip && os === 'darwin') return { tarArgs: ['-cf', '-', ...tail], compressor: gzip };
  return { tarArgs: ['-czf', archive, ...tail] };
}

/**
 * Runs `tarCmd tarArgs | compressor > archive`. Fails if either side exits
 * non-zero or is killed; a partial archive is removed on failure.
 */
export async function pipeTarThroughCompressor(tarCmd, tarArgs, compressor, archive) {
  const out = fs.openSync(archive, 'w');
  const exited = (child, label) =>
    new Promise((resolve) => {
      child.on('error', (error) => resolve(`${label} failed to start: ${error.message}`));
      child.on('close', (code, signal) => resolve(code === 0 ? null : `${label} exited ${signal || code}`));
    });
  let failures;
  try {
    const pack = childProcess.spawn(tarCmd, tarArgs, { stdio: ['ignore', 'pipe', 'inherit'] });
    const deflate = childProcess.spawn(compressor, [], { stdio: ['pipe', out, 'inherit'] });
    // If the compressor dies early, stop tar instead of letting it block on a full pipe.
    deflate.stdin.on('error', () => pack.kill());
    pack.stdout.pipe(deflate.stdin);
    failures = (await Promise.all([exited(pack, tarCmd), exited(deflate, compressor)])).filter(Boolean);
  } finally {
    fs.closeSync(out);
  }
  if (failures.length) {
    fs.rmSync(archive, { force: true });
    throw Error(`${[tarCmd, ...tarArgs].join(' ')} | ${compressor}: ${failures.join('; ')}`);
  }
}
