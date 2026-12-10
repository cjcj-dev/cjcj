/**
 * Synchronous child-process helpers. Both helpers throw when the command cannot
 * be spawned or exits unsuccessfully, so callers never need to inspect status.
 */

import childProcess from 'node:child_process';

/** Build a spawn command for a compiler with an optional CMake launcher. */
export function compilerInvocation(compiler, args, launcher) {
  return launcher ? [launcher, [compiler, ...args]] : [compiler, args];
}

// Captured tool output (e.g. readelf/nm listings) can be large.
const MAX_CAPTURE_BYTES = 256 * 1024 * 1024;

function spawnChecked(cmd, args, opts, capture) {
  const result = childProcess.spawnSync(cmd, args, {
    stdio: capture ? ['ignore', 'pipe', 'inherit'] : 'inherit',
    encoding: 'utf8',
    maxBuffer: MAX_CAPTURE_BYTES,
    ...opts,
  });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    throw Error([cmd, ...args].join(' ') + ' exited ' + (result.signal || result.status));
  }
  return result.stdout;
}

/** Runs a command with inherited stdio; throws on failure. */
export const run = (cmd, args = [], opts = {}) => spawnChecked(cmd, args, opts, false);

/** Runs a command and returns its stdout (stderr stays inherited); throws on failure. */
export const runCapture = (cmd, args = [], opts = {}) => spawnChecked(cmd, args, opts, true);
