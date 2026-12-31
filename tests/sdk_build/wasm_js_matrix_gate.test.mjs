import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { loadPins, repo } from '../../build/common.mjs';
import { RELEASE_TARGETS, sdkPlatform } from '../../build/lib/platforms.mjs';
import { relocatedSelfCompile, relocatedTestArgs } from '../../build/package/layout.mjs';
import { computeReleasePlan } from '../../build/release-plan.mjs';
import {
  WASM_JS_MATRIX_MIN_CELLS,
  WASM_JS_MATRIX_MIN_MODULES,
  WASM_JS_MATRIX_MIN_PAIRS,
  WASM_JS_MATRIX_RUNNER,
  verifyWasmJsMatrix,
} from '../../build/sdk-checks/tools.mjs';
import { cells, pairs, sources } from '../../tests/integration/wasm_js_interop/matrix_differential/matrix.mjs';

const tmp = (t, prefix) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
};
const quiet = () => {};
const posixOnly = { skip: process.platform === 'win32' && 'fixture compiler is a POSIX shell/Node script' };

test('linux-x64-wasm release verification wires the 193-cell wasm32-js differential matrix without extra runners', () => {
  assert.ok(fs.existsSync(WASM_JS_MATRIX_RUNNER), WASM_JS_MATRIX_RUNNER);
  const all = cells();
  assert.equal(all.length, WASM_JS_MATRIX_MIN_CELLS);
  assert.equal(pairs(all).size, WASM_JS_MATRIX_MIN_PAIRS);
  assert.equal(sources(all).length, WASM_JS_MATRIX_MIN_MODULES);

  const target = RELEASE_TARGETS.find((candidate) => candidate.key === 'linux-x64-wasm');
  assert.ok(target, 'linux-x64-wasm target must exist');
  assert.equal(target.host, 'linux-x64');
  assert.equal(target.runner, 'ubuntu-22.04');
  assert.ok(Number(loadPins().toolchains.node.split('.')[0]) >= 22, 'pinned Node must support --experimental-wasm-jspi');
  assert.deepEqual(target.cross, ['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js']);
  assert.equal(relocatedSelfCompile(target), false, 'linux-x64-wasm skips redundant compiler self-compile');
  const fullPlan = computeReleasePlan({ mode: 'verify', bootstrap: 'full' });
  assert.ok(
    fullPlan.package_linux_x64_matrix.include.some((row) => row.key === 'linux-x64-wasm'),
    'package-linux-x64 must build and relocated-test linux-x64-wasm',
  );

  const args = relocatedTestArgs({
    repo,
    platform: target.host,
    sdk: '/fresh/cangjie',
    stdxDir: '/fresh/stdx',
    selfCompile: relocatedSelfCompile(target),
    cross: target.cross,
  });
  assert.deepEqual(args, [
    path.join(repo, 'build/test-sdk.mjs'),
    '--mode',
    'installed',
    '--platform',
    'linux-x64',
    '--sdk',
    '/fresh/cangjie',
    '--stdx-dir',
    '/fresh/stdx',
    '--cross',
    'wasm32-wasi,wasm32-wasip2,wasm32-wasip3,wasm32-js',
  ]);

  const source = fs.readFileSync(path.join(repo, 'build/test-sdk.mjs'), 'utf8');
  const installed = source.slice(
    source.indexOf("options.mode === 'installed'"),
    source.indexOf("options.mode === 'packages'"),
  );
  const helloAt = installed.indexOf("if (crossKeys.includes('wasm32-js')) verifyWasmJsHello({ sdk, platform, work, env });");
  const matrixAt = installed.indexOf(
    "if (crossKeys.includes('wasm32-js') && platform.os === 'linux')\n      verifyWasmJsMatrix({ sdk, platform, work, env });",
  );
  assert.ok(helloAt > 0, 'installed mode must run verifyWasmJsHello');
  assert.ok(matrixAt > helloAt, 'Linux wasm32-js verification must run verifyWasmJsMatrix right after verifyWasmJsHello');
});

test('verifyWasmJsMatrix drives real matrix_differential/run.mjs across -O0/-O2/-Oz and blocks -O2 regressions', posixOnly, (t) => {
  const dir = tmp(t, 'wasm-js-matrix-e2e-');
  const sdk = path.join(dir, 'sdk');
  const callLog = path.join(dir, 'cjc-calls.jsonl');
  fs.mkdirSync(path.join(sdk, 'bin'), { recursive: true });

  // Fake cjc emits a minimal valid Wasm binary + JS adapter for export_sync_result_Int32.
  // Environment knobs inject -O2-only regressions (#956-class lost export, value miscompile, compiler error).
  const compilerJs = path.join(dir, 'fake-cjc.mjs');
  fs.writeFileSync(
    compilerJs,
    `import fs from 'node:fs';
const args = process.argv.slice(2);
fs.appendFileSync(process.env.FAKE_CJC_LOG, JSON.stringify(args) + '\\n');
const level = args.find((a) => a === '-O0' || a === '-O2' || a === '-Oz');
if (level === '-O2' && process.env.FAKE_O2_FAIL === '1') {
  console.error('error: -O2 internal compiler error');
  process.exit(1);
}
const out = args[args.indexOf('-o') + 1];
const sym = level === '-O2' && process.env.FAKE_O2_DROP_EXPORT === '1'
  ? 'cjw_dropped_at_O2'
  : 'cjw_export_sync_result_Int32';
const nameBytes = Buffer.from(sym, 'utf8');
const typeSec = Buffer.from([1, 4, 1, 0x60, 0, 0]);
const funcSec = Buffer.from([3, 2, 1, 0]);
const exportBody = Buffer.concat([Buffer.from([1, nameBytes.length]), nameBytes, Buffer.from([0, 0])]);
const exportSec = Buffer.concat([Buffer.from([7, exportBody.length]), exportBody]);
const codeSec = Buffer.from([10, 4, 1, 2, 0, 0x0b]);
const wasm = Buffer.concat([Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]), typeSec, funcSec, exportSec, codeSec]);
fs.writeFileSync(out, wasm);
const resultValue = level === '-O2' && process.env.FAKE_O2_WRONG_VALUE === '1' ? 41 : 42;
const adapter = [
  "const ops = [{op: 'export', symbol: 'cjw_export_sync_result_Int32'}];",
  'const types = new Map([]);',
  'const futureResults = new Map([]);',
  'export async function load() {',
  '  return { export_sync_result_Int32: () => ' + resultValue + ', dispose() {} };',
  '}',
  '',
].join('\\n');
fs.writeFileSync(out.replace(/\\.wasm$/, '.mjs'), adapter);
`,
  );
  fs.writeFileSync(
    path.join(sdk, 'bin/cjc'),
    `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(compilerJs)} "$@"\n`,
    { mode: 0o755 },
  );

  const platform = sdkPlatform('linux-x64');
  const filter = '^export_sync_result_Int32$';
  const baseEnv = { PATH: '', FAKE_CJC_LOG: callLog };
  const lines = [];

  verifyWasmJsMatrix({
    sdk,
    platform,
    work: path.join(dir, 'work-green'),
    env: baseEnv,
    filter,
    jobs: 2,
    log: (line) => lines.push(line),
  });
  assert.deepEqual(lines, ['PASS cross wasm32-js differential matrix (1 cells at -O0/-O2/-Oz)']);
  const invocations = fs
    .readFileSync(callLog, 'utf8')
    .trim()
    .split('\n')
    .map((line) => JSON.parse(line));
  assert.equal(invocations.length, 3);
  assert.deepEqual(
    invocations.map((argv) => argv.find((arg) => arg.startsWith('-O'))).sort(),
    ['-O0', '-O2', '-Oz'],
  );
  for (const argv of invocations) {
    assert.ok(argv.includes('--target=wasm32-js'));
    assert.ok(argv.includes('--output-type=dylib'));
  }

  // #956-class -O2 regression: -O2 drops a JS-exported cjw_* function that -O0 and -Oz preserve.
  assert.throws(
    () =>
      verifyWasmJsMatrix({
        sdk,
        platform,
        work: path.join(dir, 'work-drop-export'),
        env: { ...baseEnv, FAKE_O2_DROP_EXPORT: '1' },
        filter,
        jobs: 2,
        log: quiet,
      }),
    /WASM_JS_MATRIX_SMOKE run: status=1[\s\S]*-O2:[\s\S]*cjw_export_sync_result_Int32/,
  );

  // -O2 miscompile: -O2 returns a different runtime value from -O0 and -Oz.
  assert.throws(
    () =>
      verifyWasmJsMatrix({
        sdk,
        platform,
        work: path.join(dir, 'work-wrong-value'),
        env: { ...baseEnv, FAKE_O2_WRONG_VALUE: '1' },
        filter,
        jobs: 2,
        log: quiet,
      }),
    /WASM_JS_MATRIX_SMOKE run: status=1[\s\S]*-O2: step result returned 41, expected 42/,
  );

  // -O2 compiler failure: non-zero compiler exit fails closed.
  assert.throws(
    () =>
      verifyWasmJsMatrix({
        sdk,
        platform,
        work: path.join(dir, 'work-o2-fail'),
        env: { ...baseEnv, FAKE_O2_FAIL: '1' },
        filter,
        jobs: 2,
        log: quiet,
      }),
    /WASM_JS_MATRIX_SMOKE run: status=1[\s\S]*-O2: the compiler failed \(exit code 1\)/,
  );
});

test('verifyWasmJsMatrix clamps shared compiler heap and fails closed on missing runner, non-zero exit or partial summary', (t) => {
  const dir = tmp(t, 'wasm-js-matrix-unit-');
  const sdk = path.join(dir, 'sdk');
  const platform = sdkPlatform('linux-x64');
  const fullPass = 'matrix differential: 193 cells, 127 pairs, 4 modules at -O0 -O2 -Oz in 14.8s: passed\n';

  const calls = [];
  verifyWasmJsMatrix({
    sdk,
    platform,
    work: path.join(dir, 'w0'),
    env: { KEEP: '1', cjHeapSize: '12288MB' },
    jobs: 4,
    log: quiet,
    exec: (file, args, options) => {
      calls.push({ file, args, options });
      return { status: 0, stdout: fullPass, stderr: '' };
    },
  });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].file, process.execPath);
  assert.deepEqual(calls[0].args, [WASM_JS_MATRIX_RUNNER, '--out', path.join(dir, 'w0/wasm-js-matrix')]);
  assert.equal(calls[0].options.env.CJC, path.join(sdk, 'bin/cjc'));
  assert.equal(calls[0].options.env.NODE, process.execPath);
  assert.equal(calls[0].options.env.MATRIX_JOBS, '4');
  assert.equal(calls[0].options.env.cjHeapSize, '2048MB', 'oversized single-compiler heap ceiling is clamped for parallel matrix jobs');
  assert.equal(calls[0].options.env.KEEP, '1');

  // Smaller explicit heap or single-job execution keeps cjHeapSize untouched.
  let smallEnv;
  verifyWasmJsMatrix({
    sdk,
    platform,
    work: path.join(dir, 'w-small'),
    env: { cjHeapSize: '512MB' },
    jobs: 4,
    log: quiet,
    exec: (_file, _args, options) => {
      smallEnv = options.env;
      return { status: 0, stdout: fullPass, stderr: '' };
    },
  });
  assert.equal(smallEnv.cjHeapSize, '512MB');

  // Missing runner script fails closed before spawning.
  assert.throws(
    () =>
      verifyWasmJsMatrix({
        sdk,
        platform,
        work: path.join(dir, 'w-missing'),
        env: {},
        runner: path.join(dir, 'absent-run.mjs'),
        log: quiet,
      }),
    /WASM_JS_MATRIX_SMOKE missing .*absent-run\.mjs/,
  );

  // Non-zero exit status fails closed.
  assert.throws(
    () =>
      verifyWasmJsMatrix({
        sdk,
        platform,
        work: path.join(dir, 'w-nonzero'),
        env: {},
        log: quiet,
        exec: () => ({ status: 1, stdout: 'matrix differential: 193 cells, 127 pairs, 4 modules at -O0 -O2 -Oz in 5.0s: 2 problems\n', stderr: 'FAIL export_sync -O2\n' }),
      }),
    /WASM_JS_MATRIX_SMOKE run: status=1[\s\S]*FAIL export_sync -O2/,
  );

  // Silent status=0 without the -O0 -O2 -Oz passed summary fails closed.
  assert.throws(
    () =>
      verifyWasmJsMatrix({
        sdk,
        platform,
        work: path.join(dir, 'w-silent'),
        env: {},
        log: quiet,
        exec: () => ({ status: 0, stdout: '', stderr: '' }),
      }),
    /WASM_JS_MATRIX_SMOKE run: missing -O0 -O2 -Oz passed summary/,
  );

  // Unfiltered status=0 with fewer than 193 cells / 127 pairs / 4 modules fails closed.
  assert.throws(
    () =>
      verifyWasmJsMatrix({
        sdk,
        platform,
        work: path.join(dir, 'w-partial'),
        env: {},
        log: quiet,
        exec: () => ({ status: 0, stdout: 'matrix differential: 10 cells, 33 pairs, 1 modules at -O0 -O2 -Oz in 1.0s: passed\n', stderr: '' }),
      }),
    /WASM_JS_MATRIX_SMOKE run: incomplete matrix \(10 cells, 33 pairs, 1 modules; expected >= 193 cells, 127 pairs, 4 modules\)/,
  );
});
