import childProcess from 'node:child_process';
import { createHash } from 'node:crypto';
import sync from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import zlib from 'node:zlib';

export const repo = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
export const loadPins = () =>
  JSON.parse(sync.readFileSync(new URL('./pins.json', import.meta.url), 'utf8'));

// Most pins (including std and stdx) are checked out under their key, at the project root.
export const REPO_CHECKOUT_DIRS = Object.freeze({
  cjcjRuntime: 'cjcj-runtime',
  cjcjLibs: 'cjcj-libs',
});

export function repoCheckoutDir(out, name) {
  return path.join(out, REPO_CHECKOUT_DIRS[name] || name);
}

/** True when the module at `url` is the script node was started with. */
export const main = (url) =>
  process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(url);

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

/** Serializes a plan to GITHUB_OUTPUT lines (objects as compact JSON). */
export function formatOutputs(plan, keys = Object.keys(plan)) {
  return (
    keys
      .map((key) => {
        if (!(key in plan)) throw Error(`plan is missing output '${key}'`);
        const value = plan[key];
        const text = typeof value === 'object' ? JSON.stringify(value) : String(value);
        if (/[\r\n]/.test(text)) throw Error(`output '${key}' must be single-line`);
        return `${key}=${text}`;
      })
      .join('\n') + '\n'
  );
}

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

export const ensureDir = (dir) => sync.mkdirSync(dir, { recursive: true });

export const rmrf = (dir) => {
  const st = sync.lstatSync(dir, { throwIfNoEntry: false });
  if (!st) return;
  if (st.isSymbolicLink()) sync.unlinkSync(dir);
  else sync.rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
};

export function copyTree(src, dst, options = {}) {
  ensureDir(path.dirname(dst));
  sync.cpSync(src, dst, { recursive: true, force: true, verbatimSymlinks: true, ...options });
}

export function copySource(src, dst) {
  copyTree(src, dst, { filter: (file) => path.basename(file) !== '.git' });
}

export async function sha256File(file) {
  const hash = createHash('sha256');
  for await (const bytes of sync.createReadStream(file)) hash.update(bytes);
  return hash.digest('hex');
}

export function tar() {
  if (process.platform === 'win32') return path.join(process.env.SystemRoot, 'System32', 'tar.exe');
  return process.platform === 'darwin' && childProcess.spawnSync('gtar', ['--version']).status === 0
    ? 'gtar'
    : 'tar';
}

// GNU tar cannot read .zip files; Windows' bsdtar can. unzip has no --strip-components, so unpack
// beside the final files (renames must stay on one filesystem) and move the wanted level up.
function extractZip(archive, dest, args) {
  let strip = 0;
  for (const arg of args) {
    const count = /^--strip-components=(\d+)$/.exec(arg)?.[1];
    if (count === undefined) throw Error('unsupported .zip extraction argument: ' + arg);
    strip = Number(count);
  }
  if (!strip) return run('unzip', ['-q', '-o', archive, '-d', dest]);
  const stage = sync.mkdtempSync(path.join(dest, '.unzip-'));
  try {
    run('unzip', ['-q', '-o', archive, '-d', stage]);
    let roots = [stage];
    for (let level = 0; level < strip; level++)
      roots = roots.flatMap((root) => sync.readdirSync(root, { withFileTypes: true })
        .filter((entry) => entry.isDirectory())
        .map((entry) => path.join(root, entry.name)));
    const files = roots.flatMap((root) => sync.readdirSync(root).map((name) => path.join(root, name)));
    if (!files.length) throw Error(`nothing left in ${archive} after stripping ${strip} path components`);
    for (const file of files) {
      const target = path.join(dest, path.basename(file));
      if (sync.existsSync(target)) copyTree(file, target);
      else sync.renameSync(file, target);
    }
  } finally {
    rmrf(stage);
  }
}

export function extractArchive(archive, dest, args = []) {
  ensureDir(dest);
  if (process.platform !== 'win32' && /\.zip$/i.test(archive)) return extractZip(archive, dest, args);
  run(...extractTarCommand(archive, dest, args));
}

/** True when `file` starts with a zstd frame, whatever its name is. */
export function isZstdFile(file) {
  let fd;
  try {
    fd = sync.openSync(file, 'r');
    const head = Buffer.alloc(4);
    return sync.readSync(fd, head, 0, 4, 0) === 4 && head.readUInt32LE() === 0xfd2fb528;
  } catch {
    return false;
  } finally {
    if (fd !== undefined) sync.closeSync(fd);
  }
}

export const zstdSupported = () => typeof zlib.createZstdCompress === 'function';
const zstdTarScript = path.join(repo, 'build/ci/zstd-tar.mjs');

// GNU tar can pipe through the zstd program. Windows' bsdtar and a host without zstd cannot.
let zstdProgram;
function gnuTarWithZstd(command) {
  if (process.platform !== 'linux' && path.basename(command) !== 'gtar') return false;
  zstdProgram ??= childProcess.spawnSync('zstd', ['--version'], { stdio: 'ignore' }).status === 0;
  return zstdProgram;
}

/** [command, arguments] packing `args` (tar options and members, without -cf) into `archive`. */
export function zstdPackCommand(archive, args, { native = gnuTarWithZstd(tar()) } = {}) {
  // Level 1: the reader is one download away, this is not storage.
  if (native) return [tar(), ['--use-compress-program=zstd -T0 -1', '-cf', archive, ...args]];
  return [process.execPath, [zstdTarScript, 'pack', archive, tar(), '-cf', '-', ...args]];
}

/** [command, arguments] unpacking a zstd `archive`; `args` are tar options without -xf. */
export function zstdExtractCommand(archive, args, { native = gnuTarWithZstd(tar()) } = {}) {
  if (native) return [tar(), ['--use-compress-program=zstd', '-xf', archive, ...args]];
  return [process.execPath, [zstdTarScript, 'extract', archive, tar(), '-xf', '-', ...args]];
}

/**
 * [command, arguments] unpacking a tar. Workflow hand-offs keep their .tar name when compressed, so
 * zstd is recognised by content; a *.zst name stays with tar's own decompressor.
 */
export function extractTarCommand(archive, dest, args = []) {
  if (zstdSupported() && !/\.zst$/i.test(archive) && isZstdFile(archive))
    return zstdExtractCommand(archive, ['-C', dest, ...args]);
  return [tar(), ['-xf', archive, '-C', dest, ...args]];
}

// Copy the host SDK and overlay only target resources, keeping host binaries intact.
export async function withDarwinWorkSdk(parent, prefix, build) {
  ensureDir(path.dirname(prefix));
  const sdk = sync.mkdtempSync(prefix);
  try {
    copyTree(parent, sdk, { mode: sync.constants.COPYFILE_FICLONE });
    return await build(sdk);
  } finally {
    rmrf(sdk);
  }
}

export function overlayDarwinStdTuple(source, sdk, tuple) {
  for (const dir of ['lib/' + tuple, 'runtime/lib/' + tuple, 'modules/' + tuple])
    copyTree(path.join(source, dir), path.join(sdk, dir));
}

export const darwinStdTargetArgs = (env) => [
  '--target',
  'darwin-x86_64',
  '--target-toolchain',
  '/usr/bin',
  '--target-sysroot',
  env.SDKROOT,
];
