// Local integration test: run.mjs <sdk> [cjc flags]. Needs an installed P3 SDK and a Wasmtime with WASI 0.3.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';

const sdk = path.resolve(process.argv[2] || process.env.CANGJIE_HOME);
const here = import.meta.dirname;
const sysroot = path.join(sdk, 'third_party/wasi-sysroot');
const lib = path.join(sysroot, 'lib/wasm32-wasip2');
const cjc = path.join(sdk, 'bin/cjc');
const flags = process.argv.slice(3);
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'wasip3 test-'));
const run = (cmd, args) => promisify(execFile)(cmd, args, {
  cwd: work, timeout: 120000, env: { ...process.env, CANGJIE_HOME: sdk },
});
const compiler = args => run(cjc, [...flags, ...args]);
const wasmtime = (...args) => run('wasmtime', [
  'run', '-W', 'exceptions=y', '-W', 'component-model-async=y', '-S', 'p3=y', ...args,
]);
const read = name => fs.readFileSync(path.join(work, name));
const target = '--target=wasm32-wasip3';
const wit = path.join(here, 'demo.wit');
// A runtime with its own WASI 0.3 entry points overrides the weak ones in async_probe.c.
const symbols = await run(path.join(sdk, 'third_party/llvm/bin/llvm-nm'), ['--defined-only',
  path.join(sdk, 'runtime/lib/wasm32_wasip3_cjnative/libcangjie-runtime.a')]);
const nativeEntry = / T cjw_wasip3_run$/m.test(symbols.stdout);
const probeOutput = nativeEntry ? '' : 'wasip3 async clock, cancel, future and stream ok\n';
try {
  // The sysroot is wasi-sdk 25, so guest C objects use its P2 triple.
  for (const name of ['async_probe', 'exports'])
    await run(path.join(sdk, 'third_party/llvm/bin/clang'), [
      '--target=wasm32-wasip2', '--sysroot=' + sysroot, '-O2', '-c', path.join(here, name + '.c'), '-o', name + '.o',
    ]);
  const main = path.join(here, 'main.cj');
  const compile = (world, input = wit) => compiler([
    target, main, 'async_probe.o', 'exports.o', '--wasm-async', '--wasm-wit', input, '--wasm-world', world, '-o', 'app.wasm',
  ]);
  await compile('demo');
  const component = read('app.wasm');
  assert.deepEqual([...component.subarray(0, 8)], [0, 97, 115, 109, 13, 0, 1, 0]);
  for (const name of ['wasi:cli/run@0.3.0', 'wasi:clocks/monotonic-clock@0.3.0'])
    assert.ok(component.includes(name), 'missing ' + name);
  const app = await wasmtime('app.wasm');
  assert.equal(app.stdout, probeOutput + 'wasip3 main\np3 caught\n');
  assert.equal((await wasmtime('--invoke', 'async-add(40, 2)', 'app.wasm')).stdout.trim(), '42');
  console.log('PASS wasm32-wasip3 command: @When, println, EH, ' + (nativeEntry
    ? 'runtime entry point overriding the probe' : 'async clock, waitable set, cancel, future and stream'));
  await assert.rejects(compile('incompatible'), error => error.code !== 0 && /missing core export 'missing'/.test(error.stderr));
  assert.deepEqual(read('app.wasm'), component);
  await assert.rejects(compile('absent'), error => error.code !== 0 && /world 'absent' is missing/.test(error.stderr));
  assert.deepEqual(read('app.wasm'), component);
  const add = 'export async-add: async func(a: u32, b: u32) -> u32;';
  const many = Array.from({ length: 17 }, (_, i) => `p${i}: u32`).join(', ');
  for (const [text, diagnostic] of [
    [`world demo { ${add} ${add} }`, /duplicate export 'async-add'/],
    [`world demo { ${add.replace('b:', 'a:')} }`, /duplicate parameter of 'async-add' 'a'/],
    [`world demo { ${add} } world demo { ${add} }`, /duplicate world 'demo'/],
    [`world demo { ${add} } /* open`, /unterminated block comment/],
    [`world demo { export async-add: async func(${many}) -> u32; }`, /at most 16 flat parameters supported/],
  ]) {
    fs.writeFileSync(path.join(work, 'bad.wit'), 'package cjcj:bad;\n' + text + '\n');
    await assert.rejects(compile('demo', path.join(work, 'bad.wit')),
      error => error.code !== 0 && diagnostic.test(error.stderr));
    assert.deepEqual(read('app.wasm'), component);
  }
  console.log('PASS incompatible, missing and invalid --wasm-wit worlds rejected with prior output preserved');

  fs.writeFileSync(path.join(work, 'lib.cj'), 'package example\npublic func add(a: Int32, b: Int32): Int32 { a + b }\n');
  for (const world of ['demo', 'sync']) {
    // A WIT file without async items goes through wasm-tools instead of the built-in parser.
    const input = world === 'demo' ? wit : path.join(work, 'sync.wit');
    if (world === 'sync') fs.writeFileSync(input, 'package cjcj:sync;\nworld sync { export ping: func() -> u32; }\n');
    await compiler(['--target=wasm32-unknown-wasip3', '--output-type=dylib', '--wasm-wit', input, '--wasm-world', world,
      'lib.cj', 'exports.o', '-o', world + '.wasm']);
    assert.equal((await wasmtime('--invoke', 'ping()', world + '.wasm')).stdout.trim(), '42');
  }
  console.log('PASS wasm32-unknown-wasip3 reactor ping() = 42 with async and sync WIT');

  fs.writeFileSync(path.join(work, 'hello.cj'), 'main() { println("hello p3") }\n');
  await compiler([target, 'hello.cj', '-o', 'hello.wasm']);
  assert.equal((await wasmtime('hello.wasm')).stdout, 'hello p3\n');
  console.log('PASS runtime without an async entry point');

  const reject = async (args, diagnostic, preserved = 'hello.wasm', destination = preserved) => {
    const before = read(preserved);
    await assert.rejects(compiler([...args, 'hello.cj', '-o', destination]),
      error => Number.isInteger(error.code) && error.code !== 0 && diagnostic.test(error.stderr));
    assert.ok(read(preserved).equals(before), `changed ${preserved} after rejecting ${args.join(' ')}`);
  };
  await reject(['--target=wasm32-wasip2', '--wasm-async'], /--wasm-async is only supported for wasm32-wasip3/);
  await reject([target, '--wasm-threads'], /does not support --wasm-threads/);
  fs.copyFileSync(path.join(lib, 'wasi_snapshot_preview1.reactor.wasm'), path.join(work, 'custom.wasm'));
  await reject([target, '--output-type=exe', '--wasm-adapter=custom.wasm'], /must export wasi:cli\/run/);
  const collision = /would be overwritten/;
  await reject([target, '--wasm-adapter=./custom.wasm'], collision, 'custom.wasm', path.join(work, 'custom.wasm'));
  fs.writeFileSync(path.join(work, 'empty.wit'), 'package cjcj:empty; world empty {}\n');
  await reject([target, '--wasm-wit=empty.wit'], collision, 'empty.wit', './empty.wit');
  console.log('PASS invalid options and input collisions rejected with bytes preserved');
} finally {
  fs.rmSync(work, { recursive: true, force: true });
}
