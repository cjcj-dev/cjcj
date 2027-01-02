/**
 * Installed-SDK smokes for the shipped tools and the Wasm cross overlays.
 * The tool contracts mirror the control flags of the pinned cjcj-tools sources
 * (build/pins.json "tools"); there is no uniform --version across them.
 */
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { repo } from '../common.mjs';
import { releaseTools } from '../extras/components.mjs';
import { heapMiB } from '../lib/budget.mjs';
import { crossTuples } from '../lib/platforms.mjs';
import { WASM_STDX_LIBRARIES } from '../package/layout.mjs';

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
  // Only host SDKs and packages after npm install contain HLE's cjbind.
  // Exercise the actual HLE arguments without requiring network access.
  const cjbind = path.join(sdk, 'tools/dtsparser/node_modules/.bin/cjbind' + platform.exe);
  if (exists(cjbind)) {
    const header = path.resolve(cwd, 'cjbind-smoke.h');
    const output = path.resolve(cwd, 'cjbind-smoke.cj');
    fs.writeFileSync(header, 'int add(int x, int y);\n');
    fs.rmSync(output, { force: true });
    const args = ['--auto-cstring', '--array-pointers-in-args', '--no-layout-test',
      '--no-detect-include-path', '-p', 'probe', '-o', output, header, '--'];
    checkedStdout('TOOL_SMOKE', 'cjbind', exec(cjbind, args, { cwd, env, encoding: 'utf8', timeout: 120000 }));
    const binding = fs.readFileSync(output, 'utf8');
    if (!/^package probe\s+foreign func add\s*\(/m.test(binding))
      throw Error('TOOL_SMOKE cjbind: unexpected binding\n' + binding);
    log('PASS tool cjbind');
    checked.push('cjbind');
  }
  return checked;
}

export const WASI_HELLO_SOURCE = 'main() { println("Hello, wasm32-wasi") }\n';
export const WASI_HELLO_OUTPUT = 'Hello, wasm32-wasi';
export const WASM_JS_HELLO_SOURCE = 'main() { println("Hello, wasm32-js") }\n';
export const WASM_JS_HELLO_OUTPUT = 'Hello, wasm32-js';

/** Stdout of a successful step; anything else throws with the step's full output. */
function checkedStdout(smoke, label, result) {
  if (result.error || result.signal || result.status !== 0)
    throw Error(
      `${smoke} ${label}: status=${result.status} signal=${result.signal} error=${result.error?.message || ''}\n` +
        `stdout:\n${normalise(result.stdout)}\nstderr:\n${normalise(result.stderr)}`,
    );
  return normalise(result.stdout);
}

/** Compiles `source` to hello.wasm under work/<name> with the SDK's own cjc and extra `flags`. */
function compileWasmHello({ smoke, target, source, name, sdk, platform, work, env, exec, flags = [] }) {
  const dir = path.join(work, name);
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'hello.cj'), source);
  const wasm = path.join(dir, 'hello.wasm');
  checkedStdout(
    smoke,
    'compile',
    exec(path.join(sdk, 'bin', 'cjc' + platform.exe), ['--target=' + target, 'hello.cj', ...flags, '-o', wasm], {
      cwd: dir,
      env,
      encoding: 'utf8',
      timeout: 600000,
    }),
  );
  if (!fs.existsSync(wasm)) throw Error(`${smoke} compile produced no ${wasm}`);
  return { dir, wasm };
}

function expectHello(smoke, stdout, expected) {
  if (stdout.trim() !== expected)
    throw Error(`${smoke} run: expected ${JSON.stringify(expected)}, got ${JSON.stringify(stdout)}`);
}

/**
 * Compiles a hello world with `--target=wasm32-wasi` and runs it through the
 * SDK's tools/wasm/run_wasi.mjs. Packaged SDKs ship no Node.js, so the runner is
 * pinned to this Node via CJ_WASM_NODE. Only stdout is compared: node:wasi may
 * print experimental warnings on stderr.
 */
export function verifyWasiHello({ sdk, platform, work, env, exec = spawnSync, log = console.log }) {
  runWasiProgram({
    smoke: 'WASI_SMOKE', source: WASI_HELLO_SOURCE, expected: WASI_HELLO_OUTPUT, name: 'wasi-hello', sdk, platform, work, env, exec,
  });
  log('PASS cross wasm32-wasi hello via tools/wasm/run_wasi.mjs');
}

/** Always compile and validate the final component. Only execution needs Wasmtime. */
export function verifyWasiComponent({ target, sdk, platform, work, env, exec = spawnSync, log = console.log }) {
  const smoke = target + ' smoke';
  const p3 = target === 'wasm32-wasip3';
  const { dir, wasm } = compileWasmHello({
    smoke, target, name: target, source: `main() { println("Hello, ${target}") }\n`,
    sdk, platform, work, env, exec,
  });
  const header = fs.readFileSync(wasm).subarray(0, 8);
  if (!header.equals(Buffer.from('0061736d0d000100', 'hex')))
    throw Error(smoke + ': expected a Wasm component, got ' + header.toString('hex'));
  // 1.217 validates the P2 base during compilation but cannot parse async function types.
  const validator = path.join(sdk, 'tools/wasm', p3 ? 'p3' : '', 'wasm-tools' + platform.exe);
  const opts = { cwd: dir, env, encoding: 'utf8', timeout: 120000 };
  checkedStdout(smoke, 'validate', exec(validator, ['validate', ...(p3 ? ['--features', 'all'] : []), wasm], opts));
  log('PASS cross ' + target + ' component validated by ' + validator);

  // Check the required features independently. Older CLIs can run P2 but lack
  // the async component model and WASI 0.3 flags. Never skip an actual run failure.
  const args = ['run', '-W', 'exceptions=y'];
  if (p3) args.push('-W', 'component-model-async=y', '-S', 'p3=y');
  const probe = exec('wasmtime', [...args, '--help'], opts);
  if (probe.error?.code === 'ENOENT' || probe.status === 2) {
    log('SKIP ' + target + ' execution (compatible Wasmtime unavailable)');
    return;
  }
  checkedStdout(smoke, 'Wasmtime probe', probe);
  const stdout = checkedStdout(smoke, 'run', exec('wasmtime', [...args, wasm], opts));
  expectHello(smoke, stdout, 'Hello, ' + target);
  log('PASS cross ' + target + ' hello via Wasmtime');
}

/** Compiles `source` for wasm32-wasi, runs it through the SDK's run_wasi.mjs and compares stdout. */
function runWasiProgram({ smoke, source, expected, name, sdk, platform, work, env, exec, flags }) {
  const runner = path.join(sdk, 'tools/wasm/run_wasi.mjs');
  if (!fs.existsSync(runner)) throw Error(smoke + ' missing tools/wasm/run_wasi.mjs');
  const { dir, wasm } = compileWasmHello({
    smoke, target: 'wasm32-wasi', source, name, sdk, platform, work, env, exec, flags,
  });
  const stdout = checkedStdout(
    smoke,
    'run',
    exec(process.execPath, [runner, wasm], {
      cwd: dir,
      env: { ...env, CJ_WASM_NODE: process.execPath },
      encoding: 'utf8',
      timeout: 120000,
    }),
  );
  expectHello(smoke, stdout, expected);
}

/** Compiles `source` for wasm32-js, checks native cj imports and runs the generated hello.mjs. */
function runWasmJsProgram({ smoke, source, expected, name, sdk, platform, work, env, exec, flags }) {
  const { dir, wasm } = compileWasmHello({
    smoke, target: 'wasm32-js', source, name, sdk, platform, work, env, exec, flags,
  });
  const adapter = path.join(dir, 'hello.mjs');
  if (!fs.existsSync(adapter)) throw Error(`${smoke} compile produced no ${adapter}`);
  const imports = WebAssembly.Module.imports(new WebAssembly.Module(fs.readFileSync(wasm)));
  const wasi = imports.find((i) => i.module === 'wasi_snapshot_preview1');
  if (wasi) throw Error(`${smoke} unexpected import ${wasi.module}.${wasi.name}`);
  if (!imports.some((i) => i.module === 'cj' && i.kind === 'function' && i.name === 'write'))
    throw Error(`${smoke} missing native cj.write import`);
  // The adapter runs main only when argv[1] equals its import.meta.url, which Node resolves through
  // symlinks. Pass the real path so a symlinked temp directory (macOS /var) still runs it.
  const stdout = checkedStdout(
    smoke,
    'run',
    exec(process.execPath, [fs.realpathSync.native(adapter)], { cwd: dir, env, encoding: 'utf8', timeout: 120000 }),
  );
  expectHello(smoke, stdout, expected);
}

export const WASM_STDX_SOURCE = `import std.ast.*
import stdx.encoding.json.*
import stdx.syntax.*
main() {
    let value = JsonValue.fromStr("{\\"answer\\": 42}").asObject()["answer"].asInt().getValue()
    let name = parseDecl(cangjieLex("func answer(): Int64 { 42 }")).identifier.value
    let parsed = parseText("let \${name} = \${value}").node.getOrThrow().toString()
    println("stdx.encoding.json answer=\${value} ast=\${name} syntax=\${parsed}")
}
`;
export const WASM_STDX_OUTPUT = 'stdx.encoding.json answer=42 ast=answer syntax=let answer = 42';
export { WASM_STDX_LIBRARIES };

/** The static stdx directory for wasm32-wasi under an extracted stdx zip. */
export const wasiStdxDir = (stdxDir) => path.join(stdxDir, crossTuples['wasm32-wasi'], 'static', 'stdx');
/** The static stdx directory for wasm32-js under an extracted stdx zip. */
export const wasmJsStdxDir = (stdxDir) => path.join(stdxDir, crossTuples['wasm32-js'], 'static', 'stdx');

const WASM_STDX_INPUTS = Object.freeze([
  'stdx.encoding.json.cjo',
  'stdx.syntax.cjo',
  ...WASM_STDX_LIBRARIES.map((name) => 'lib' + name + '.a'),
]);

/**
 * Compiles a program exercising std.ast, stdx.encoding.json and stdx.syntax (in-memory parseText)
 * against the standalone wasm32 stdx and runs it on both wasm32-wasi and wasm32-js, so the
 * published zip is proven to import, link and execute without std.fs on wasm32-js.
 */
export function verifyWasmStdx({ sdk, stdxDir, platform, work, env, exec = spawnSync, log = console.log }) {
  const smoke = 'WASM_STDX_SMOKE';
  const checkInputs = (stdx) => {
    for (const file of WASM_STDX_INPUTS)
      if (!fs.existsSync(path.join(stdx, file))) throw Error(`${smoke} missing ${path.join(stdx, file)}`);
  };
  const stdxFlags = (stdx) => ['--import-path', stdx, '-L', stdx, ...WASM_STDX_LIBRARIES.map((name) => '-l' + name)];

  const wasiStdx = wasiStdxDir(stdxDir);
  const jsStdx = wasmJsStdxDir(stdxDir);
  checkInputs(wasiStdx);
  checkInputs(jsStdx);
  runWasiProgram({
    smoke, source: WASM_STDX_SOURCE, expected: WASM_STDX_OUTPUT, name: 'wasm-stdx', sdk, platform, work, env, exec,
    flags: stdxFlags(wasiStdx),
  });
  log('PASS standalone wasm32-wasi std.ast + stdx.encoding.json + stdx.syntax via tools/wasm/run_wasi.mjs');
  runWasmJsProgram({
    smoke, source: WASM_STDX_SOURCE, expected: WASM_STDX_OUTPUT, name: 'wasm-js-stdx', sdk, platform, work, env, exec,
    flags: stdxFlags(jsStdx),
  });
  log('PASS standalone wasm32-js std.ast + stdx.encoding.json + stdx.syntax via the generated hello.mjs');
}

/**
 * Compiles a hello world with `--target=wasm32-js` and runs the generated
 * hello.mjs directly under this Node; the adapter loads hello.wasm next to it.
 */
export function verifyWasmJsHello({ sdk, platform, work, env, exec = spawnSync, log = console.log }) {
  runWasmJsProgram({
    smoke: 'WASM_JS_SMOKE', source: WASM_JS_HELLO_SOURCE, expected: WASM_JS_HELLO_OUTPUT, name: 'wasm-js-hello',
    sdk, platform, work, env, exec,
  });
  log('PASS cross wasm32-js hello via the generated hello.mjs');
}

export const WASM_JS_MATRIX_RUNNER = path.join(repo, 'tests/integration/wasm_js_interop/matrix_differential/run.mjs');
export const WASM_JS_MATRIX_SUMMARY =
  /^matrix differential: (\d+) cells, (\d+) pairs, (\d+) modules at -O0 -O2 -Oz in [\d.]+s: passed$/m;
export const WASM_JS_MATRIX_MIN_CELLS = 193;
export const WASM_JS_MATRIX_MIN_PAIRS = 127;
export const WASM_JS_MATRIX_MIN_MODULES = 4;
const WASM_JS_MATRIX_SHARED_HEAP_MIB = 2048;

/**
 * Runs the 193-cell `-O0/-O2/-Oz` wasm32-js pairwise differential interop matrix
 * (`tests/integration/wasm_js_interop/matrix_differential/run.mjs`) against the SDK's cjc and
 * this Node, failing closed on any non-zero exit or incomplete `-O0 -O2 -Oz` summary.
 */
export function verifyWasmJsMatrix({
  sdk,
  platform,
  work,
  env,
  runner = WASM_JS_MATRIX_RUNNER,
  filter,
  jobs = Math.max(1, Math.min(4, os.availableParallelism())),
  exec = spawnSync,
  log = console.log,
}) {
  const smoke = 'WASM_JS_MATRIX_SMOKE';
  if (!fs.existsSync(runner)) throw Error(`${smoke} missing ${runner}`);
  const out = path.resolve(work, 'wasm-js-matrix');
  fs.mkdirSync(out, { recursive: true });
  const matrixJobs = Math.max(1, Number(env.MATRIX_JOBS || jobs) || 1);
  const currentHeap = heapMiB(env.cjHeapSize);
  const heapOverride =
    matrixJobs > 1 && currentHeap !== null && currentHeap > WASM_JS_MATRIX_SHARED_HEAP_MIB
      ? { cjHeapSize: WASM_JS_MATRIX_SHARED_HEAP_MIB + 'MB' }
      : {};
  const args = [runner, '--out', out, ...(filter ? ['--filter', filter] : [])];
  const stdout = checkedStdout(
    smoke,
    'run',
    exec(process.execPath, args, {
      cwd: out,
      env: {
        ...env,
        ...heapOverride,
        CJC: path.join(sdk, 'bin', 'cjc' + platform.exe),
        NODE: process.execPath,
        MATRIX_JOBS: String(matrixJobs),
      },
      encoding: 'utf8',
      timeout: 600000,
      maxBuffer: 16 * 1024 * 1024,
    }),
  );
  const match = WASM_JS_MATRIX_SUMMARY.exec(stdout);
  if (!match)
    throw Error(`${smoke} run: missing -O0 -O2 -Oz passed summary in stdout:\n${stdout}`);
  const [, cells, pairs, modules] = match.map(Number);
  if (
    !filter &&
    (cells < WASM_JS_MATRIX_MIN_CELLS ||
      pairs < WASM_JS_MATRIX_MIN_PAIRS ||
      modules < WASM_JS_MATRIX_MIN_MODULES)
  ) {
    throw Error(
      `${smoke} run: incomplete matrix (${cells} cells, ${pairs} pairs, ${modules} modules; ` +
        `expected >= ${WASM_JS_MATRIX_MIN_CELLS} cells, ${WASM_JS_MATRIX_MIN_PAIRS} pairs, ${WASM_JS_MATRIX_MIN_MODULES} modules)\n` +
        `stdout:\n${stdout}`,
    );
  }
  log(`PASS cross wasm32-js differential matrix (${cells} cells at -O0/-O2/-Oz)`);
}
