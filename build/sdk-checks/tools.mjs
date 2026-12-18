/**
 * Installed-SDK smokes for the shipped tools and the wasm32-wasi cross overlay.
 * The tool contracts mirror the control flags of the pinned cjcj-tools sources
 * (build/pins.json "tools"); there is no uniform --version across them.
 */
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { releaseTools } from '../extras/components.mjs';

/**
 * Per-tool control invocation and expected result. Only stable prefixes are
 * matched, never the version number.
 *  - cjfmt/cjlint/cjtrace-recover/cjcompat: `-v` (no long form).
 *  - cjcov: `-v|--version` (getParseOption long option "version").
 *  - cjhead: only `-h`; any other flag is "Unknown option".
 *  - LSPServer (cangjie-lsp): accepts exactly `--sdk <dir>` and starts an LSP
 *    session on stdio; without it, it prints its usage to stderr and exits 2.
 */
export const TOOL_SMOKES = Object.freeze({
  cjfmt: Object.freeze({ args: ['-v'], status: 0, stdout: /^cjfmt Version: \S/m }),
  cjlint: Object.freeze({ args: ['-v'], status: 0, stdout: /^cjlint \S+ \(Cangjie\)$/m }),
  cjcov: Object.freeze({ args: ['--version'], status: 0, stdout: /^Cangjie Coverage: \S/m }),
  'cjtrace-recover': Object.freeze({ args: ['-v'], status: 0, stdout: /^Cangjie Trace Recover: \S/m }),
  cjcompat: Object.freeze({ args: ['-v'], status: 0, stdout: /^Cangjie Compliance: \S/m }),
  cjhead: Object.freeze({ args: ['-h'], status: 0, stdout: /^Usage:\s+cjhead\b/m }),
  LSPServer: Object.freeze({ args: [], status: 2, stderr: /^Usage: cangjie-lsp --sdk\b/m }),
});

const normalise = (text) => String(text ?? '').replaceAll('\r\n', '\n');

/** Release tools of `platform` that have a smoke contract, in components.mjs order. */
export const smokedTools = (platform) => releaseTools(platform).filter((name) => TOOL_SMOKES[name]);

/**
 * Runs each shipped tool's control invocation. Tools the host does not ship are
 * skipped (their presence is enforced at pack time by assertSdkComponents).
 * Returns the names of the tools that were checked.
 */
export function verifyInstalledTools({
  sdk,
  platform,
  env,
  cwd,
  exec = spawnSync,
  exists = fs.existsSync,
  log = console.log,
}) {
  const checked = [];
  for (const name of smokedTools(platform)) {
    const exe = path.join(sdk, 'tools/bin', name + platform.exe);
    if (!exists(exe)) {
      log('SKIP tool ' + name + ' (not shipped)');
      continue;
    }
    const contract = TOOL_SMOKES[name];
    const command = [name, ...contract.args].join(' ');
    const result = exec(exe, contract.args, { cwd, env, encoding: 'utf8', timeout: 120000 });
    const stdout = normalise(result.stdout);
    const stderr = normalise(result.stderr);
    const failure = result.error
      ? 'error=' + result.error.message
      : result.signal
        ? 'signal=' + result.signal
        : result.status !== contract.status
          ? `status=${result.status} (expected ${contract.status})`
          : contract.stdout && !contract.stdout.test(stdout)
            ? 'stdout does not match ' + contract.stdout
            : contract.stderr && !contract.stderr.test(stderr)
              ? 'stderr does not match ' + contract.stderr
              : null;
    if (failure)
      throw Error(`TOOL_SMOKE ${command}: ${failure}\nstdout:\n${stdout}\nstderr:\n${stderr}`);
    log('PASS tool ' + command);
    checked.push(name);
  }
  return checked;
}

export const WASI_HELLO_SOURCE = 'main() { println("Hello, wasm32-wasi") }\n';
export const WASI_HELLO_OUTPUT = 'Hello, wasm32-wasi';

/**
 * Compiles a hello world with `--target=wasm32-wasi` and runs it through the
 * SDK's tools/wasm/run_wasi.mjs. Packaged SDKs ship no Node.js, so the runner is
 * pinned to this Node via CJ_WASM_NODE. Only stdout is compared: node:wasi may
 * print experimental warnings on stderr.
 */
export function verifyWasiHello({ sdk, platform, work, env, exec = spawnSync, log = console.log }) {
  const dir = path.join(work, 'wasi-hello');
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'hello.cj'), WASI_HELLO_SOURCE);
  const runner = path.join(sdk, 'tools/wasm/run_wasi.mjs');
  if (!fs.existsSync(runner)) throw Error('WASI_SMOKE missing tools/wasm/run_wasi.mjs');
  const wasm = path.join(dir, 'hello.wasm');
  const check = (label, result) => {
    if (result.error || result.signal || result.status !== 0)
      throw Error(
        `WASI_SMOKE ${label}: status=${result.status} signal=${result.signal} error=${result.error?.message || ''}\n` +
          `stdout:\n${normalise(result.stdout)}\nstderr:\n${normalise(result.stderr)}`,
      );
    return normalise(result.stdout);
  };
  check(
    'compile',
    exec(path.join(sdk, 'bin', 'cjc' + platform.exe), ['--target=wasm32-wasi', 'hello.cj', '-o', wasm], {
      cwd: dir,
      env,
      encoding: 'utf8',
      timeout: 600000,
    }),
  );
  if (!fs.existsSync(wasm)) throw Error('WASI_SMOKE compile produced no ' + wasm);
  const stdout = check(
    'run',
    exec(process.execPath, [runner, wasm], {
      cwd: dir,
      env: { ...env, CJ_WASM_NODE: process.execPath },
      encoding: 'utf8',
      timeout: 120000,
    }),
  );
  if (stdout.trim() !== WASI_HELLO_OUTPUT)
    throw Error(`WASI_SMOKE run: expected ${JSON.stringify(WASI_HELLO_OUTPUT)}, got ${JSON.stringify(stdout)}`);
  log('PASS cross wasm32-wasi hello via tools/wasm/run_wasi.mjs');
}
