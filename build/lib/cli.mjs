/**
 * Repository location, pinned inputs and command-line plumbing shared by the
 * build entrypoints (argument parsing, entrypoint detection, GitHub Actions
 * environment/path files).
 */

import sync from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

// This module lives in build/lib/, so the repository root is two levels up.
const buildDir = path.dirname(path.dirname(fileURLToPath(import.meta.url)));

/** Absolute path of the repository checkout. */
export const repo = path.dirname(buildDir);

/** Reads build/pins.json (pinned source commits, host SDKs and toolchains). */
export const loadPins = () =>
  JSON.parse(sync.readFileSync(new URL('../pins.json', import.meta.url), 'utf8'));

/** True when the module at `url` is the script node was started with. */
export const main = (url) =>
  process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(url);

/** Default parallelism: the number of CPUs available to this process. */
export const jobs = String(os.availableParallelism());

/** Options that may be repeated on the command line and are collected into arrays. */
const REPEATABLE_OPTIONS = ['override', 'cross-dir'];

/**
 * Parses `--key value`, `--key=value` and bare `--flag` (=> true) options.
 * Positional arguments are collected in `_`. Repeating a non-repeatable option
 * is an error so that conflicting CI invocations fail loudly.
 */
export function parseCliArgs(argv = process.argv.slice(2)) {
  const options = { _: [] };
  for (let index = 0; index < argv.length; index++) {
    const arg = argv[index];
    if (!arg.startsWith('--')) {
      options._.push(arg);
      continue;
    }
    const [key, inline] = arg.slice(2).split(/=(.*)/s);
    const next = argv[index + 1];
    const value = inline ?? (next !== undefined && !next.startsWith('--') ? argv[++index] : true);
    if (REPEATABLE_OPTIONS.includes(key)) {
      (options[key] ??= []).push(value);
    } else if (Object.hasOwn(options, key)) {
      throw Error('duplicate --' + key);
    } else {
      options[key] = value;
    }
  }
  return options;
}

/**
 * Appends one line to the GitHub Actions command file named by `fileVariable`
 * (GITHUB_ENV or GITHUB_PATH). Outside Actions the variable is unset and this
 * is a no-op. Multi-line values would need heredoc syntax, so they are rejected.
 */
function appendGithubCommandFile(fileVariable, value) {
  if (/[\r\n]/.test(value)) throw Error('multiline GitHub environment entry');
  if (process.env[fileVariable]) sync.appendFileSync(process.env[fileVariable], value + '\n');
}

export const appendGithubEnv = (key, value) =>
  appendGithubCommandFile('GITHUB_ENV', key + '=' + value);

export const appendGithubPath = (dir) => appendGithubCommandFile('GITHUB_PATH', dir);
