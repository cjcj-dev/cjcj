#!/usr/bin/env node
// lltext end to end: .cj -> textual IR -> LLVM compiled to Wasm -> Node.
//
//   LLTEXT_CJC         cjc from build_text_compiler.sh
//   CANGJIE_SDK_ROOT   desktop SDK: reference compiler, llvm-as, wasm32-js libraries
//   LLVM_WASM_DIST     directory with llvm-wasm-backend.mjs
//   LLTEXT_HOST_SDK    SDK that built LLTEXT_CJC, when it is not CANGJIE_SDK_ROOT
//   LLTEXT_E2E_OUT     optional output directory, kept after the run
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const required = (key) => process.env[key] ?? assert.fail(`${key} is required`);
const here = path.dirname(fileURLToPath(import.meta.url));
const textCjc = path.resolve(required('LLTEXT_CJC'));
const sdk = path.resolve(required('CANGJIE_SDK_ROOT'));
const dist = path.resolve(required('LLVM_WASM_DIST'));
const out = process.env.LLTEXT_E2E_OUT ?? fs.mkdtempSync(path.join(os.tmpdir(), 'lltext-e2e-'));
const names = process.argv.length > 2 ? process.argv.slice(2) : ['hello', 'collections', 'jsexport', 'features'];
const hostLib = `linux_${os.arch() === 'arm64' ? 'aarch64' : 'x86_64'}_cjnative`;

function run(command, args, options = {}) {
  const result = spawnSync(command, args, { encoding: 'utf8', maxBuffer: 1 << 28, ...options });
  if (result.error) throw result.error;
  return result;
}

function must(command, args, options) {
  const result = run(command, args, options);
  assert.equal(result.status, 0, `${path.basename(command)} ${args.join(' ')}\n${result.stderr}${result.stdout}`.slice(0, 4000));
  return result;
}

// The SDK with only its compiler replaced.
function overlaySdk(root) {
  fs.mkdirSync(path.join(root, 'bin'), { recursive: true });
  for (const entry of fs.readdirSync(sdk)) if (entry !== 'bin') fs.symlinkSync(path.join(sdk, entry), path.join(root, entry));
  for (const entry of fs.readdirSync(path.join(sdk, 'bin')))
    if (!entry.startsWith('cjc')) fs.symlinkSync(path.join(sdk, 'bin', entry), path.join(root, 'bin', entry));
  fs.copyFileSync(textCjc, path.join(root, 'bin/cjc'));
  fs.symlinkSync('cjc', path.join(root, 'bin/cjc-frontend'));
  return root;
}

const hostSdk = path.resolve(process.env.LLTEXT_HOST_SDK ?? sdk);
const hostEnv = (home, libs = sdk) => ({
  ...process.env, CANGJIE_HOME: home, HOME: out,
  LD_LIBRARY_PATH: [`runtime/lib/${hostLib}`, 'third_party/llvm/lib'].map((dir) => path.join(libs, dir)).join(':'),
});

function compile(home, name, level, dir, libs) {
  fs.mkdirSync(path.join(dir, 'temps'), { recursive: true });
  const args = ['--target=wasm32-js', `-${level}`, '-V', '--save-temps', 'temps', path.join(here, `${name}.cj`), '-o', `${name}.wasm`];
  return { ...run(path.join(home, 'bin/cjc'), args, { cwd: dir, env: hostEnv(home, libs) }), dir };
}

const archivesOf = (log) => [...log.split('\n').find((line) => line.includes("wasm-ld' ")).matchAll(/'([^']+\.a)'/g)].map((m) => m[1]);

function execute(wasm, adapter, name) {
  const flags = ['--experimental-wasm-jspi', '--experimental-wasm-fp16'];
  return run(process.execPath, [...flags, path.join(here, 'run_program.mjs'), wasm, adapter, name], { timeout: 60000 });
}

fs.rmSync(out, { recursive: true, force: true });
fs.mkdirSync(out, { recursive: true });
const textHome = overlaySdk(path.join(out, 'sdk'));
const { createLlvmWasmBackend } = await import(pathToFileURL(path.join(dist, 'llvm-wasm-backend.mjs')).href);
const backend = await createLlvmWasmBackend();
const libc = path.join(sdk, 'lib/wasm32_js_cjnative/libc.a');

let checked = 0;
for (const name of names) {
  for (const level of ['O0', 'O2']) {
    const desktop = compile(sdk, name, level, path.join(out, `${name}-${level}-desktop`));
    assert.equal(desktop.status, 0, desktop.stderr);
    const golden = execute(path.join(desktop.dir, `${name}.wasm`), path.join(desktop.dir, `${name}.mjs`), name);
    assert.equal(golden.status, 0, golden.stderr);

    const text = compile(textHome, name, level, path.join(out, `${name}-${level}-text`), hostSdk);
    const temps = path.join(text.dir, 'temps');
    const modules = fs.readdirSync(temps).filter((file) => file.endsWith('.bc') && !file.endsWith('.opt.bc')).sort();
    assert.ok(modules.length > 0, `no IR for ${name}\n${text.stderr}${text.stdout}`);
    const irFiles = modules.map((file) => {
      const content = fs.readFileSync(path.join(temps, file));
      // A bitcode module here would mean the C++ writer ran.
      assert.notEqual(content.subarray(0, 2).toString('latin1'), 'BC', `${file} is bitcode`);
      const ll = path.join(text.dir, file.replace(/\.bc$/, '.ll'));
      fs.writeFileSync(ll, content);
      must(path.join(sdk, 'third_party/llvm/bin/llvm-as'), [ll, '-o', `${ll}.as.bc`], { env: hostEnv(sdk) });
      return { name: path.basename(ll), content: content.toString('utf8') };
    });
    assert.equal(text.status, 0, text.stderr);

    const archiveFiles = [...archivesOf(desktop.stdout), libc].map((file) => ({ path: `/sdk/${path.relative(sdk, file)}`, bytes: fs.readFileSync(file) }));
    const linked = backend.compileAndLink({ irFiles, optLevel: level, archiveFiles, verifyIr: true });
    assert.ok(linked.ok, `${name} ${level}: ${linked.stderr}`);
    const wasm = path.join(text.dir, `${name}.lltext.wasm`);
    fs.writeFileSync(wasm, linked.wasmBytes);
    const actual = execute(wasm, path.join(text.dir, `${name}.mjs`), name);
    assert.equal(actual.status, 0, `${name} ${level}: ${actual.stderr}`);
    assert.equal(actual.stdout, golden.stdout, `${name} ${level} output differs`);
    checked++;
    console.log(`ok ${name} -${level} ll=${irFiles.reduce((n, f) => n + f.content.length, 0)} wasm=${linked.wasmBytes.length} ${actual.stdout.split('@@result ')[1].trim()}`);
  }
}
console.log(`lltext e2e: ${checked} configurations match desktop cjc`);
if (!process.env.LLTEXT_E2E_OUT) fs.rmSync(out, { recursive: true, force: true });
