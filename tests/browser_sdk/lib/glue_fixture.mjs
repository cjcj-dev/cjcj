// Builds a *real* wasm32-js glue (.mjs) the same way WasmJsAdapterGenerator.Generate does, for the
// hand-written fixture modules in ../fixtures. The runtime/imports/loader/command text is extracted
// verbatim from packages/sema/src/NativeFFI/WasmJS/WasmJsAdapterGenerator.cj, so these tests track the real generator.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
export const repoRoot = path.resolve(here, '../../..');
const GENERATOR = path.join(repoRoot, 'packages/sema/src/NativeFFI/WasmJS/WasmJsAdapterGenerator.cj');

function block(src, name) {
  const m = src.match(new RegExp(`private let ${name} = """\\n([\\s\\S]*?)\\n"""`));
  if (!m) throw new Error(`cannot extract ${name} from ${GENERATOR}`);
  if (m[1].includes('\\')) throw new Error(`${name} contains a backslash; extraction would need unescaping`);
  return m[1] + '\n';
}

const q = JSON.stringify;
/**
 * mode: 'exe' | 'dylib'; ops: [{op,owner,name,symbol,result,args,suspends,row}]; jspi: bool.
 */
export function buildGlue({ stem, mode, entry = '_start', ops = [], jspi = false, names = [], initialPages = 17, maximumPages = 512 }) {
  const src = fs.readFileSync(GENERATOR, 'utf8');
  let out = '';
  out += `const binaryURL = () => new URL(${q('./' + stem + '.wasm')},import.meta.url);\n`;
  out += `const mode = ${q(mode)}, entry = ${q(entry)};\n`;
  out += 'const threads = false;\nconst nativeEH = false;\n';
  out += `const initialPages = ${initialPages}, maximumPages = ${maximumPages};\n`;
  out += 'const copiedTransports = new Set([]);\nconst futureResults = new Map([]);\n';
  out += `const jspi = ${jspi};\n`;
  out += 'const ops = [' + ops.map(o => `{op:${q(o.op)},owner:${q(o.owner ?? '')},name:${q(o.name)},symbol:${q(o.symbol)},result:${q(o.result)},args:${q(o.args ?? [])},suspends:${!!o.suspends},row:${q(o.row ?? [])}}`).join(',\n') + '];\n';
  out += 'const types = new Map([\n]);\nconst providers = [\n];\nconst globals = [\n];\n';
  out += block(src, 'jsAdapterRuntime') + block(src, 'jsAdapterImports') + block(src, 'jsAdapterLoader');
  names.forEach((n, i) => { out += `const cjExport${i} = api[${q(n)}]; export { cjExport${i} as ${n} };\n`; });
  out += mode === 'exe' ? block(src, 'jsAdapterCommand') : 'export default async function init(input) { await load(input); }\n';
  return out;
}

export const fixtureDir = path.join(here, '../fixtures');
export const wasmFixture = name => new Uint8Array(fs.readFileSync(path.join(fixtureDir, name + '.wasm')));

export const FIXTURES = {
  exe_hello: () => ({ wasm: wasmFixture('exe_hello'), glue: buildGlue({ stem: 'exe_hello', mode: 'exe' }) }),
  exe_exit3: () => ({ wasm: wasmFixture('exe_exit3'), glue: buildGlue({ stem: 'exe_exit3', mode: 'exe' }) }),
  exe_trap: () => ({ wasm: wasmFixture('exe_trap'), glue: buildGlue({ stem: 'exe_trap', mode: 'exe' }) }),
  exe_loop: () => ({ wasm: wasmFixture('exe_loop'), glue: buildGlue({ stem: 'exe_loop', mode: 'exe' }) }),
  exe_stdin: () => ({ wasm: wasmFixture('exe_stdin'), glue: buildGlue({ stem: 'exe_stdin', mode: 'exe' }) }),
  dylib_math: () => ({
    wasm: wasmFixture('dylib_math'),
    glue: buildGlue({
      stem: 'dylib_math', mode: 'dylib', names: ['add', 'mul', 'say'],
      ops: [
        { op: 'func', name: 'add', symbol: 'add_sym', result: 'Int32', args: ['Int32', 'Int32'] },
        { op: 'func', name: 'mul', symbol: 'mul_sym', result: 'Float64', args: ['Float64', 'Float64'] },
        { op: 'func', name: 'say', symbol: 'say_sym', result: 'Unit', args: [] },
      ],
    }),
  }),
};
