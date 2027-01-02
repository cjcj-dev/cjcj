import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { repo } from '../../build/common.mjs';
import { buildGlue, wasmFixture } from '../browser_sdk/lib/glue_fixture.mjs';
import { wasiRunner } from '../../build/build-stdlib.mjs';
import { hasExtendedTools, releaseTools } from '../../build/extras/components.mjs';
import { RELEASE_TARGETS, sdkPlatform } from '../../build/lib/platforms.mjs';
import {
  TOOL_SMOKES,
  WASI_HELLO_OUTPUT,
  WASM_JS_HELLO_OUTPUT,
  WASM_JS_HELLO_SOURCE,
  WASM_STDX_LIBRARIES,
  WASM_STDX_OUTPUT,
  WASM_STDX_SOURCE,
  smokedTools,
  verifyInstalledTools,
  verifyWasiComponent,
  verifyWasiHello,
  verifyWasmJsHello,
  verifyWasmStdx,
  wasiStdxDir,
  wasmJsStdxDir,
} from '../../build/sdk-checks/tools.mjs';

const tmp = (t, prefix) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
};
const quiet = () => {};
const posixOnly = { skip: process.platform === 'win32' && 'fixture tools are POSIX shell scripts' };

// Exact control-flag output of the pinned cjcj-tools sources (build/pins.json "tools").
const PINNED = {
  cjfmt: { status: 0, stdout: 'cjfmt Version: 1.3.0-alpha.08\n' },
  cjlint: { status: 0, stdout: 'cjlint 1.3.0-alpha.08 (Cangjie)\n' },
  cjcov: { status: 0, stdout: 'Cangjie Coverage: 1.3.0-alpha.08\n' },
  'cjtrace-recover': { status: 0, stdout: 'Cangjie Trace Recover: 1.3.0-alpha.08\n' },
  cjcompat: { status: 0, stdout: 'Cangjie Compliance: 1.3.0-alpha.08\nCangjie Compiler: 1.0.0\n' },
  cjhead: { status: 0, stdout: 'Usage:  cjhead [OPTION...]\n\nOPTION:\n  -i,              Input file or directory\n' },
  LSPServer: { status: 2, stderr: 'Usage: cangjie-lsp --sdk <target SDK>\n' },
};

test('tool smoke contracts use the pinned tools control flags and match their output', () => {
  assert.deepEqual(Object.keys(TOOL_SMOKES).sort(), Object.keys(PINNED).sort());
  assert.deepEqual(
    Object.fromEntries(Object.entries(TOOL_SMOKES).map(([name, contract]) => [name, contract.args])),
    {
      cjfmt: ['-v'],
      cjlint: ['-v'],
      cjcov: ['--version'],
      'cjtrace-recover': ['-v'],
      cjcompat: ['-v'],
      cjhead: ['-h'], // cjhead rejects anything but -h/-i/-o/-p/... with "Unknown option"
      LSPServer: [], // cangjie-lsp only accepts --sdk <dir> and then serves LSP on stdio
    },
  );
  for (const [name, contract] of Object.entries(TOOL_SMOKES)) {
    const pinned = PINNED[name];
    assert.equal(contract.status, pinned.status, name);
    if (contract.stdout) assert.match(pinned.stdout, contract.stdout, name);
    if (contract.stderr) assert.match(pinned.stderr, contract.stderr, name);
  }
  // Loose prefixes only: a version bump of the pinned tools must not break the gate.
  assert.match('cjfmt Version: 2.0.0\n', TOOL_SMOKES.cjfmt.stdout);
  assert.doesNotMatch('cjfmt: unknown option -v\n', TOOL_SMOKES.cjfmt.stdout);
});

test('tool smokes follow the per-host Release tool set from extras/components.mjs', () => {
  const hosts = [...new Set(RELEASE_TARGETS.map((target) => target.host))];
  const covered = new Set();
  for (const host of hosts) {
    const platform = sdkPlatform(host);
    const tools = smokedTools(platform);
    for (const name of tools) {
      assert.ok(releaseTools(platform).includes(name), host + ' ' + name);
      covered.add(name);
    }
    const base = ['cjfmt', 'cjcov', 'cjtrace-recover', 'cjcompat'];
    assert.deepEqual(
      tools,
      hasExtendedTools(platform) ? [...base, 'LSPServer', 'cjhead', 'cjlint'] : base,
      host,
    );
  }
  assert.deepEqual([...covered].sort(), Object.keys(TOOL_SMOKES).sort(), 'every contract runs on some Release host');
});

function fakeTool(file, log, { status = 0, stdout = '', stderr = '' }) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const quote = (text) => "'" + text.replaceAll("'", "'\\''") + "'";
  fs.writeFileSync(
    file,
    [
      '#!/bin/sh',
      `printf '%s|%s\\n' "$(basename "$0")" "$*" >> ${quote(log)}`,
      `printf '%s' ${quote(stdout)}`,
      `printf '%s' ${quote(stderr)} >&2`,
      `exit ${status}`,
      '',
    ].join('\n'),
    { mode: 0o755 },
  );
}

test('verifyInstalledTools runs every shipped tool with its real control flag', posixOnly, (t) => {
  const dir = tmp(t, 'tool-smoke-');
  const sdk = dir + '/sdk';
  const log = dir + '/calls.log';
  for (const [name, output] of Object.entries(PINNED)) fakeTool(sdk + '/tools/bin/' + name, log, output);
  fakeTool(sdk + '/tools/bin/hle', log, { status: 9 }); // shipped, but has no control-flag contract
  const platform = sdkPlatform('linux-x64');
  const lines = [];
  const checked = verifyInstalledTools({ sdk, platform, env: process.env, cwd: dir, log: (line) => lines.push(line) });
  assert.deepEqual(checked, ['cjfmt', 'cjcov', 'cjtrace-recover', 'cjcompat', 'LSPServer', 'cjhead', 'cjlint']);
  assert.deepEqual(fs.readFileSync(log, 'utf8').trim().split('\n'), [
    'cjfmt|-v',
    'cjcov|--version',
    'cjtrace-recover|-v',
    'cjcompat|-v',
    'LSPServer|',
    'cjhead|-h',
    'cjlint|-v',
  ]);
  assert.ok(lines.includes('PASS tool cjcov --version'));

  // A host that does not ship a tool skips it instead of failing.
  fs.rmSync(log);
  fs.rmSync(sdk + '/tools/bin/cjlint');
  lines.length = 0;
  assert.ok(!verifyInstalledTools({ sdk, platform, env: process.env, cwd: dir, log: (line) => lines.push(line) }).includes('cjlint'));
  assert.ok(lines.includes('SKIP tool cjlint (not shipped)'));
  // Non-extended hosts never invoke LSPServer/cjhead/cjlint even when present.
  fs.rmSync(log);
  verifyInstalledTools({ sdk, platform: sdkPlatform('darwin-arm64'), env: process.env, cwd: dir, log: quiet });
  assert.deepEqual(
    fs.readFileSync(log, 'utf8').trim().split('\n').map((line) => line.split('|')[0]),
    ['cjfmt', 'cjcov', 'cjtrace-recover', 'cjcompat'],
  );
});

test('verifyInstalledTools fails closed on a wrong status or banner', posixOnly, (t) => {
  const dir = tmp(t, 'tool-smoke-bad-');
  const sdk = dir + '/sdk';
  const log = dir + '/calls.log';
  const platform = sdkPlatform('darwin-arm64');
  const install = (overrides) => {
    for (const name of smokedTools(platform)) fakeTool(sdk + '/tools/bin/' + name, log, overrides[name] ?? PINNED[name]);
  };
  const run = () => verifyInstalledTools({ sdk, platform, env: process.env, cwd: dir, log: quiet });
  install({});
  assert.deepEqual(run(), ['cjfmt', 'cjcov', 'cjtrace-recover', 'cjcompat']);
  install({ cjcov: { status: 1, stdout: 'llvm-cov not found\n' } });
  assert.throws(run, /TOOL_SMOKE cjcov --version: status=1 \(expected 0\)[\s\S]*llvm-cov not found/);
  install({ cjcompat: { status: 0, stdout: 'Usage: cjcompat\n' } });
  assert.throws(run, /TOOL_SMOKE cjcompat -v: stdout does not match/);
});

test('verifyInstalledTools checks HLE bindings only when cjbind is installed', t => {
  const cwd = tmp(t, 'cjbind-');
  const platform = sdkPlatform('linux-x64');
  const binary = path.join(cwd, 'tools/dtsparser/node_modules/.bin/cjbind');
  let binding = 'package probe\n\nforeign func add(x: Int32, y: Int32): Int32';
  const exec = (file, args) => {
    assert.equal(file, binary);
    assert.deepEqual(args.slice(0, 7), ['--auto-cstring', '--array-pointers-in-args',
      '--no-layout-test', '--no-detect-include-path', '-p', 'probe', '-o']);
    assert.match(fs.readFileSync(args[8], 'utf8'), /int add/);
    assert.equal(args[9], '--');
    fs.writeFileSync(args[7], binding);
    return { status: 0 };
  };
  const run = () => verifyInstalledTools({ sdk: cwd, platform, cwd, exec, exists: file => file === binary, log: quiet });
  assert.deepEqual(run(), ['cjbind']);
  binding = 'package probe\n';
  assert.throws(run, /TOOL_SMOKE cjbind: unexpected binding/);
});

test('verifyInstalledTools checks Windows .exe tools and tolerates CRLF output', () => {
  const platform = sdkPlatform('windows-x64');
  const calls = [];
  const exec = (file, args, options) => {
    calls.push([path.basename(file), args, options.encoding]);
    const name = path.basename(file, '.exe');
    const out = PINNED[name];
    const crlf = (text) => text && text.replaceAll('\n', '\r\n');
    return { status: out.status, stdout: crlf(out.stdout) ?? '', stderr: crlf(out.stderr) ?? '' };
  };
  const exists = file => !file.includes('node_modules');
  const checked = verifyInstalledTools({ sdk: 'C:/sdk', platform, env: {}, cwd: 'C:/w', exec, exists, log: quiet });
  assert.deepEqual(checked, smokedTools(platform));
  assert.deepEqual(calls.map(([file]) => file), smokedTools(platform).map((name) => name + '.exe'));
  assert.ok(calls.every(([, , encoding]) => encoding === 'utf8'));
  const lsp = (file, args) =>
    path.basename(file) === 'LSPServer.exe' ? { status: 0, stdout: '', stderr: '' } : exec(file, args, {});
  assert.throws(
    () => verifyInstalledTools({ sdk: 'C:/sdk', platform, env: {}, cwd: 'C:/w', exec: lsp, exists, log: quiet }),
    /TOOL_SMOKE LSPServer: status=0 \(expected 2\)/,
  );
});

// Minimal WASI preview1 command: fd_write(stdout, "<text>\n"), then return from _start.
function wasiHelloModule(text) {
  const leb = (value) => {
    const out = [];
    do {
      let byte = value & 0x7f;
      value >>>= 7;
      if (value) byte |= 0x80;
      out.push(byte);
    } while (value);
    return out;
  };
  const name = (value) => [...leb(value.length), ...Buffer.from(value)];
  const vec = (items) => [...leb(items.length), ...items.flat()];
  const section = (id, body) => [id, ...leb(body.length), ...body];
  const i32 = 0x7f;
  const bytes = [...Buffer.from(text + '\n')];
  const iovec = [16, 0, 0, 0, bytes.length, 0, 0, 0];
  const start = [0x00, 0x41, 1, 0x41, 0, 0x41, 1, 0x41, 8, 0x10, 0, 0x1a, 0x0b];
  return Buffer.from([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vec([[0x60, ...vec([[i32], [i32], [i32], [i32]]), ...vec([[i32]])], [0x60, 0, 0]])),
    ...section(2, vec([[...name('wasi_snapshot_preview1'), ...name('fd_write'), 0x00, 0]])),
    ...section(3, vec([[1]])),
    ...section(5, vec([[0x00, 1]])),
    ...section(7, vec([[...name('memory'), 0x02, 0], [...name('_start'), 0x00, 1]])),
    ...section(10, vec([[...leb(start.length), ...start]])),
    ...section(11, vec([[0x00, 0x41, 0, 0x0b, ...vec(iovec.map((b) => [b]))], [0x00, 0x41, 16, 0x0b, ...vec(bytes.map((b) => [b]))]])),
  ]);
}

for (const target of ['wasm32-wasip2', 'wasm32-wasip3'])
test(target + ' validates components with the SDK before probing Wasmtime', (t) => {
  const work = tmp(t, 'component-');
  const sdk = path.join(work, 'sdk');
  const p3 = target === 'wasm32-wasip3';
  const platform = sdkPlatform(p3 ? 'windows-x64' : 'linux-x64');
  const cjc = path.join(sdk, 'bin', 'cjc' + platform.exe);
  const validator = path.join(sdk, 'tools/wasm', p3 ? 'p3' : '', 'wasm-tools' + platform.exe);
  const wasm = path.join(work, target, 'hello.wasm');
  const args = ['run', '-W', 'exceptions=y', ...(p3 ? ['-W', 'component-model-async=y', '-S', 'p3=y'] : [])];
  const run = ({ header = '0061736d0d000100', validation = 0, probe = { status: 0 }, status = 0 } = {}) => {
    const calls = [];
    const exec = (cmd, flags) => {
      calls.push([cmd, ...flags]);
      if (cmd === cjc) {
        fs.writeFileSync(wasm, Buffer.from(header, 'hex'));
        return { status: 0 };
      }
      if (cmd === validator) return { status: validation };
      assert.equal(cmd, 'wasmtime');
      return flags.at(-1) === '--help' ? probe : { status, stdout: 'Hello, ' + target + '\n' };
    };
    verifyWasiComponent({ target, sdk, platform, work, env: {}, exec, log: quiet });
    return calls;
  };
  const required = [
    [cjc, '--target=' + target, 'hello.cj', '-o', wasm],
    [validator, 'validate', ...(p3 ? ['--features', 'all'] : []), wasm],
    ['wasmtime', ...args, '--help'],
  ];
  const missing = { error: { code: 'ENOENT' }, status: null };
  assert.deepEqual(run({ probe: missing }), required);
  assert.deepEqual(run({ probe: { status: 2 } }), required);
  assert.deepEqual(run(), [...required, ['wasmtime', ...args, wasm]]);
  assert.throws(() => run({ header: '0061736d01000000', probe: missing }), /expected a Wasm component/);
  assert.throws(() => run({ validation: 1, probe: missing }), /validate: status=1/);
  assert.throws(() => run({ status: 1 }), /run: status=1/);
});

test('verifyWasiHello links with --target=wasm32-wasi and runs it through the real run_wasi.mjs', posixOnly, (t) => {
  const dir = tmp(t, 'wasi-smoke-');
  const sdk = dir + '/sdk';
  const module = dir + '/prebuilt.wasm';
  const log = dir + '/cjc.log';
  fs.writeFileSync(module, wasiHelloModule(WASI_HELLO_OUTPUT));
  // The fake cjc records its argv and "links" the prebuilt WASI module to -o.
  fs.mkdirSync(sdk + '/bin', { recursive: true });
  fs.writeFileSync(
    sdk + '/bin/cjc',
    '#!/bin/sh\necho "$*" > "$FAKE_CJC_LOG"\nout=; prev=\nfor a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done\n/bin/cp "$FAKE_WASM" "$out"\n',
    { mode: 0o755 },
  );
  fs.mkdirSync(sdk + '/tools/wasm', { recursive: true });
  fs.writeFileSync(sdk + '/tools/wasm/run_wasi.mjs', wasiRunner, { mode: 0o755 });
  // Packaged SDKs ship no tools/bin/node: an empty PATH proves the runner uses CJ_WASM_NODE.
  const env = { PATH: '', FAKE_CJC_LOG: log, FAKE_WASM: module };
  const lines = [];
  verifyWasiHello({ sdk, platform: sdkPlatform('linux-x64'), work: dir + '/work', env, log: (line) => lines.push(line) });
  const argv = fs.readFileSync(log, 'utf8').trim().split(' ');
  assert.deepEqual(argv.slice(0, 3), ['--target=wasm32-wasi', 'hello.cj', '-o']);
  assert.equal(argv[3], path.join(dir, 'work/wasi-hello/hello.wasm'));
  assert.ok(lines.some((line) => line.startsWith('PASS cross wasm32-wasi')));

  fs.writeFileSync(module, wasiHelloModule('Goodbye'));
  assert.throws(
    () => verifyWasiHello({ sdk, platform: sdkPlatform('linux-x64'), work: dir + '/work2', env, log: quiet }),
    /WASI_SMOKE run: expected "Hello, wasm32-wasi", got "Goodbye\\n"/,
  );
  fs.rmSync(sdk + '/tools/wasm/run_wasi.mjs');
  assert.throws(
    () => verifyWasiHello({ sdk, platform: sdkPlatform('linux-x64'), work: dir + '/work3', env, log: quiet }),
    /WASI_SMOKE missing tools\/wasm\/run_wasi\.mjs/,
  );
});

test('verifyWasmStdx links std.ast + stdx.syntax + json on wasm32-wasi and wasm32-js and fails closed', posixOnly, (t) => {
  const dir = tmp(t, 'wasm-stdx-smoke-');
  const sdk = dir + '/sdk';
  const stdxDir = dir + '/stdx';
  const wasiStdx = wasiStdxDir(stdxDir);
  const jsStdx = wasmJsStdxDir(stdxDir);
  assert.equal(wasiStdx, path.join(stdxDir, 'wasm32_wasi_cjnative/static/stdx'));
  assert.equal(jsStdx, path.join(stdxDir, 'wasm32_js_cjnative/static/stdx'));
  const inputs = ['stdx.encoding.json.cjo', 'stdx.syntax.cjo', ...WASM_STDX_LIBRARIES.map((name) => 'lib' + name + '.a')];
  for (const stdx of [wasiStdx, jsStdx]) {
    fs.mkdirSync(stdx, { recursive: true });
    for (const file of inputs) fs.writeFileSync(path.join(stdx, file), '');
  }
  const wasiModule = dir + '/prebuilt-wasi.wasm';
  const jsModule = dir + '/prebuilt-js.wasm';
  const jsAdapter = dir + '/prebuilt-js.mjs';
  fs.writeFileSync(wasiModule, wasiHelloModule(WASM_STDX_OUTPUT));
  fs.writeFileSync(jsModule, wasmJsHelloModule(WASM_STDX_OUTPUT));
  fs.writeFileSync(jsAdapter, buildGlue({ stem: 'hello', mode: 'exe' }));
  fs.mkdirSync(sdk + '/bin', { recursive: true });
  fs.writeFileSync(
    sdk + '/bin/cjc',
    '#!/bin/sh\necho "$*" >> "$FAKE_CJC_LOG"\n' +
      '[ -n "$FAKE_CJC_FAIL" ] && { echo "undefined symbol: CJ_JSON" >&2; exit 1; }\n' +
      '[ -n "$FAKE_JS_CJC_FAIL" ] && [ "$1" = "--target=wasm32-js" ] && { echo "undefined symbol: stdx.syntax" >&2; exit 1; }\n' +
      'out=; prev=\nfor a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done\n' +
      'if [ "$1" = "--target=wasm32-js" ]; then\n' +
      '  /bin/cp "$FAKE_JS_WASM" "$out"\n' +
      '  /bin/cp "$FAKE_JS_ADAPTER" "${out%.wasm}.mjs"\n' +
      'else\n' +
      '  /bin/cp "$FAKE_WASI_WASM" "$out"\n' +
      'fi\n',
    { mode: 0o755 },
  );
  fs.mkdirSync(sdk + '/tools/wasm', { recursive: true });
  fs.writeFileSync(sdk + '/tools/wasm/run_wasi.mjs', wasiRunner, { mode: 0o755 });
  const base = {
    PATH: '',
    FAKE_CJC_LOG: dir + '/cjc.log',
    FAKE_WASI_WASM: wasiModule,
    FAKE_JS_WASM: jsModule,
    FAKE_JS_ADAPTER: jsAdapter,
  };
  const lines = [];
  const verify = (env = {}) => {
    fs.rmSync(dir + '/cjc.log', { force: true });
    return verifyWasmStdx({ sdk, stdxDir, platform: sdkPlatform('linux-x64'), work: dir + '/work', env: { ...base, ...env }, log: (line) => lines.push(line) });
  };
  verify();
  assert.deepEqual(
    fs.readFileSync(dir + '/cjc.log', 'utf8').trim().split('\n').map((line) => line.split(' ')),
    [
      [
        '--target=wasm32-wasi', 'hello.cj', '--import-path', wasiStdx, '-L', wasiStdx,
        '-lstdx.encoding.json', '-lstdx.serialization.serialization', '-lstdx.syntax', '-o', path.join(dir, 'work/wasm-stdx/hello.wasm'),
      ],
      [
        '--target=wasm32-js', 'hello.cj', '--import-path', jsStdx, '-L', jsStdx,
        '-lstdx.encoding.json', '-lstdx.serialization.serialization', '-lstdx.syntax', '-o', path.join(dir, 'work/wasm-js-stdx/hello.wasm'),
      ],
    ],
  );
  assert.match(WASM_STDX_SOURCE, /^import std\.ast\.\*$/m);
  assert.match(WASM_STDX_SOURCE, /^import stdx\.encoding\.json\.\*$/m);
  assert.match(WASM_STDX_SOURCE, /^import stdx\.syntax\.\*$/m);
  assert.doesNotMatch(WASM_STDX_SOURCE, /\bstd\.fs\b/, 'wasm32-js smoke must not touch std.fs');
  assert.ok(WASM_STDX_SOURCE.includes('JsonValue.fromStr("{\\"answer\\": 42}")'), WASM_STDX_SOURCE);
  assert.ok(WASM_STDX_SOURCE.includes('parseDecl('), WASM_STDX_SOURCE);
  assert.ok(WASM_STDX_SOURCE.includes('parseText('), WASM_STDX_SOURCE);
  assert.ok(WASM_STDX_SOURCE.includes('answer=${value}'), WASM_STDX_SOURCE);
  assert.equal(lines.length, 2);

  assert.throws(() => verify({ FAKE_CJC_FAIL: '1' }), /WASM_STDX_SMOKE compile: status=1[\s\S]*undefined symbol: CJ_JSON/);
  assert.equal(lines.length, 2, 'no red wasm32-wasi compile control reports PASS');
  fs.writeFileSync(wasiModule, wasiHelloModule('stdx.encoding.json answer=41'));
  assert.throws(() => verify(), /WASM_STDX_SMOKE run: expected "stdx\.encoding\.json answer=42 ast=answer syntax=let answer = 42", got "stdx\.encoding\.json answer=41\\n"/);
  assert.equal(lines.length, 2, 'no red wasm32-wasi run control reports PASS');
  fs.writeFileSync(wasiModule, wasiHelloModule(WASM_STDX_OUTPUT));
  for (const stdx of [wasiStdx, jsStdx]) {
    for (const file of inputs) {
      fs.renameSync(path.join(stdx, file), dir + '/moved');
      assert.throws(() => verify(), (error) => error.message === 'WASM_STDX_SMOKE missing ' + path.join(stdx, file));
      fs.renameSync(dir + '/moved', path.join(stdx, file));
    }
  }
  assert.equal(lines.length, 2, 'no missing-input control reports PASS');
  assert.throws(() => verify({ FAKE_JS_CJC_FAIL: '1' }), /WASM_STDX_SMOKE compile: status=1[\s\S]*undefined symbol: stdx\.syntax/);
  fs.writeFileSync(jsModule, wasiHelloModule(WASM_STDX_OUTPUT));
  assert.throws(() => verify(), /WASM_STDX_SMOKE unexpected import wasi_snapshot_preview1\.fd_write/);
  fs.writeFileSync(jsModule, wasmJsHelloModule('stdx.encoding.json answer=41'));
  assert.throws(() => verify(), /WASM_STDX_SMOKE run: expected "stdx\.encoding\.json answer=42 ast=answer syntax=let answer = 42", got "stdx\.encoding\.json answer=41\\n"/);
  fs.writeFileSync(jsModule, wasmJsHelloModule(WASM_STDX_OUTPUT));
  assert.equal(lines.filter((line) => line.includes('wasm32-js')).length, 1, 'no red wasm32-js control reports PASS');
});

test('verifyWasiHello compares stdout only and fails closed on compile or run errors', (t) => {
  const dir = tmp(t, 'wasi-fake-');
  const sdk = dir + '/sdk';
  fs.mkdirSync(sdk + '/tools/wasm', { recursive: true });
  fs.writeFileSync(sdk + '/tools/wasm/run_wasi.mjs', '');
  const platform = sdkPlatform('windows-x64');
  const calls = [];
  const exec = (outcomes) => (file, args, options) => {
    calls.push({ file, args, env: options.env });
    if (args[0] === '--target=wasm32-wasi') {
      fs.writeFileSync(args.at(-1), 'wasm');
      return outcomes.compile ?? { status: 0, stdout: '', stderr: '' };
    }
    return outcomes.run;
  };
  const run = (outcomes) =>
    verifyWasiHello({ sdk, platform, work: dir + '/w', env: { KEEP: '1' }, exec: exec(outcomes), log: quiet });
  run({ run: { status: 0, stdout: WASI_HELLO_OUTPUT + '\r\n', stderr: '(node) ExperimentalWarning: WASI\n' } });
  assert.equal(calls[0].file, path.join(sdk, 'bin', 'cjc.exe'));
  assert.equal(calls[1].file, process.execPath);
  assert.deepEqual(calls[1].args, [path.join(sdk, 'tools/wasm/run_wasi.mjs'), path.join(dir, 'w/wasi-hello/hello.wasm')]);
  assert.deepEqual(calls[1].env, { KEEP: '1', CJ_WASM_NODE: process.execPath });
  assert.throws(
    () => run({ compile: { status: 1, stdout: '', stderr: 'error: wasm-ld not found' } }),
    /WASI_SMOKE compile: status=1[\s\S]*wasm-ld not found/,
  );
  assert.throws(() => run({ run: { status: 139, stdout: '', stderr: 'wasm trap: unreachable' } }), /WASI_SMOKE run: status=139/);
});

test('the SDK and generated glue ship the same native cj host without a Preview 1 shim', () => {
  const sdk = fs.readFileSync(path.join(repo, 'sdk/browser-wasm/js/cjc-browser-sdk.mjs'), 'utf8');
  const glue = buildGlue({ stem: 'hello', mode: 'exe' });
  const host = source => source.match(/function makeCjHost\([\s\S]*?\n}/)?.[0];
  assert.ok(host(sdk));
  assert.equal(host(glue), host(sdk));
  for (const source of [sdk, glue]) {
    assert.doesNotMatch(source, /standaloneWasi|wasi_snapshot_preview1|fd_write|fd_read|poll_oneoff|args_sizes_get/);
  }
});

// Minimal command calling cj.write(1, 0, length), supporting any message length.
function wasmJsHelloModule(text) {
  const uleb = (value) => {
    const out = [];
    do {
      let byte = value & 0x7f;
      value >>>= 7;
      if (value) byte |= 0x80;
      out.push(byte);
    } while (value);
    return out;
  };
  const sleb = (value) => {
    const out = [];
    for (;;) {
      let byte = value & 0x7f;
      value >>= 7;
      if ((value === 0 && (byte & 0x40) === 0) || (value === -1 && (byte & 0x40) !== 0)) {
        out.push(byte);
        return out;
      }
      out.push(byte | 0x80);
    }
  };
  const section = (id, body) => [id, ...uleb(body.length), ...body];
  const bytes = [...Buffer.from(text + '\n')];
  const start = [0, 65, 1, 65, 0, 65, ...sleb(bytes.length), 16, 0, 26, 11];
  const data = [1, 0, 65, 0, 11, ...uleb(bytes.length), ...bytes];
  return Buffer.from([
    0,97,115,109,1,0,0,0,
    1,11,2,96,3,127,127,127,1,127,96,0,0,
    2,12,1,2,...Buffer.from('cj'),5,...Buffer.from('write'),0,0,
    3,2,1,1, 5,3,1,0,1,
    7,19,2,6,...Buffer.from('memory'),2,0,6,...Buffer.from('_start'),0,1,
    ...section(10, [1, ...uleb(start.length), ...start]),
    ...section(11, data),
  ]);
}

test('verifyWasmJsHello links with --target=wasm32-js and runs the generated hello.mjs, also below a symlink', posixOnly, (t) => {
  const dir = tmp(t, 'wasm-js-smoke-');
  const sdk = dir + '/sdk';
  const log = dir + '/cjc.log';
  fs.writeFileSync(dir + '/adapter.mjs', buildGlue({ stem: 'hello', mode: 'exe' }));
  fs.writeFileSync(dir + '/hello.wasm', wasmJsHelloModule(WASM_JS_HELLO_OUTPUT));
  // The fake cjc records its argv and emits hello.wasm plus the adapter next to it.
  fs.mkdirSync(sdk + '/bin', { recursive: true });
  fs.writeFileSync(
    sdk + '/bin/cjc',
    '#!/bin/sh\necho "$*" > "$FAKE_CJC_LOG"\nout=; prev=\nfor a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done\n/bin/cp "$FAKE_WASM" "$out"\n/bin/cp "$FAKE_ADAPTER" "${out%.wasm}.mjs"\n',
    { mode: 0o755 },
  );
  fs.mkdirSync(dir + '/real');
  fs.symlinkSync('real', dir + '/link');
  const env = { PATH: '', FAKE_CJC_LOG: log, FAKE_WASM: dir + '/hello.wasm', FAKE_ADAPTER: dir + '/adapter.mjs' };
  const run = (work, log = quiet) => verifyWasmJsHello({ sdk, platform: sdkPlatform('linux-x64'), work, env, log });
  const lines = [];
  run(dir + '/link', (line) => lines.push(line));
  assert.deepEqual(fs.readFileSync(log, 'utf8').trim().split(' '), [
    '--target=wasm32-js', 'hello.cj', '-o', path.join(dir, 'link/wasm-js-hello/hello.wasm'),
  ]);
  assert.equal(fs.readFileSync(dir + '/real/wasm-js-hello/hello.cj', 'utf8'), WASM_JS_HELLO_SOURCE);
  assert.ok(lines.some((line) => line.startsWith('PASS cross wasm32-js')));

  fs.writeFileSync(dir + '/hello.wasm', wasiHelloModule(WASM_JS_HELLO_OUTPUT));
  assert.throws(() => run(dir + '/wasi'), /unexpected import wasi_snapshot_preview1.fd_write/);
  fs.writeFileSync(dir + '/hello.wasm', wasmFixture('exe_trap'));
  assert.throws(() => run(dir + '/empty'), /missing native cj.write/);
  fs.writeFileSync(dir + '/hello.wasm', wasmJsHelloModule('Goodbye'));
  assert.throws(() => run(dir + '/work2'), /WASM_JS_SMOKE run: expected "Hello, wasm32-js", got "Goodbye\\n"/);
  // An adapter that never reaches main exits 0 without output and must not pass.
  fs.writeFileSync(dir + '/adapter.mjs', '');
  assert.throws(() => run(dir + '/work3'), /WASM_JS_SMOKE run: expected "Hello, wasm32-js", got ""/);
});

test('verifyWasmJsHello fails closed on compile errors, missing outputs and run errors', (t) => {
  const dir = tmp(t, 'wasm-js-fake-');
  const sdk = dir + '/sdk';
  const ok = { status: 0, stdout: '', stderr: '' };
  let attempt = 0;
  const run = ({ compile = ok, outputs = ['.wasm', '.mjs'], run }) => {
    const calls = [];
    verifyWasmJsHello({
      sdk,
      platform: sdkPlatform('windows-x64'),
      work: dir + '/w' + attempt++,
      env: { KEEP: '1' },
      log: quiet,
      exec: (file, args, options) => {
        calls.push({ file, args, env: options.env });
        if (args[0] !== '--target=wasm32-js') return run;
        for (const ext of outputs) fs.writeFileSync(args.at(-1).replace(/\.wasm$/, ext),
          ext === '.wasm' ? wasmJsHelloModule(WASM_JS_HELLO_OUTPUT) : '');
        return compile;
      },
    });
    return calls;
  };
  const calls = run({ run: { status: 0, stdout: WASM_JS_HELLO_OUTPUT + '\r\n', stderr: 'warning\n' } });
  assert.equal(calls[0].file, path.join(sdk, 'bin', 'cjc.exe'));
  assert.equal(calls[1].file, process.execPath);
  assert.deepEqual(calls[1].args, [fs.realpathSync.native(path.join(dir, 'w0/wasm-js-hello/hello.mjs'))]);
  assert.deepEqual(calls[1].env, { KEEP: '1' });
  assert.throws(
    () => run({ compile: { status: 1, stdout: '', stderr: 'error: wasm-ld not found' } }),
    /WASM_JS_SMOKE compile: status=1[\s\S]*wasm-ld not found/,
  );
  assert.throws(() => run({ outputs: ['.mjs'] }), /WASM_JS_SMOKE compile produced no .*hello\.wasm/);
  assert.throws(() => run({ outputs: ['.wasm'] }), /WASM_JS_SMOKE compile produced no .*hello\.mjs/);
  assert.throws(() => run({ run: { status: 7, stdout: '', stderr: 'RuntimeError: unreachable' } }), /WASM_JS_SMOKE run: status=7/);
});

test('test-sdk --mode installed wires the tool smokes on every host and the wasm smokes behind --cross', () => {
  const source = fs.readFileSync(path.join(repo, 'build/test-sdk.mjs'), 'utf8');
  const installed = source.slice(source.indexOf("options.mode === 'installed'"), source.indexOf("options.mode === 'packages'"));
  assert.match(installed, /if \(crossKeys\.includes\('wasm32-wasi'\)\) verifyWasiHello\(\{ sdk, platform, work, env \}\);/);
  assert.match(installed, /if \(crossKeys\.includes\('wasm32-js'\)\) verifyWasmJsHello\(\{ sdk, platform, work, env \}\);/);
  assert.match(
    installed,
    /if \(crossKeys\.includes\('wasm32-js'\) && platform\.os === 'linux'\)\n\s+verifyWasmJsMatrix\(\{ sdk, platform, work, env \}\);/,
  );
  assert.ok(installed.includes('if (crossKeys.includes(target)) verifyWasiComponent({ target, sdk, platform, work, env });'));
  const tools = installed.indexOf('verifyInstalledTools({ sdk, platform, env, cwd: work });');
  assert.ok(tools > 0, 'installed mode runs the tool smokes');
  // Not nested in the Windows-only block that keeps the deep LSP/lint/profiler sessions.
  assert.ok(tools < installed.indexOf("if (platform.os === 'win32') {"));
  assert.match(installed, /missingCrossOverlay\(sdk, crossKeys\)/);
  // The wasm zip gets its own smoke; a --stdx-dir with the host tuple still gets every host check.
  assert.match(installed, /const wasmStdx = Boolean\(stdx\) && !sync\.existsSync\(path\.join\(stdx, platform\.tuple\)\) && sync\.existsSync\(wasiStdxDir\(stdx\)\);/);
  assert.match(installed, /if \(wasmStdx\) \{[\s\S]*?verifyWasmStdx\(\{ sdk, stdxDir: stdx, platform, work, env \}\);\n    \} else if \(stdx\) \{[\s\S]*?precompiledStdxMacros/);
});
