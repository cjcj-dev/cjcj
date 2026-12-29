import fs from 'node:fs';
import { WASI } from 'node:wasi';

const wasmPath = process.argv[2];
if (!wasmPath) {
  console.error('usage: node wasi_run.mjs <file.wasm>');
  process.exit(2);
}

const wasi = new WASI({
  version: 'preview1',
  args: ['prog'],
  env: {},
});

try {
  const bytes = fs.readFileSync(wasmPath);
  const { instance } = await WebAssembly.instantiate(bytes, wasi.getImportObject());
  const rc = wasi.start(instance);
  process.exit(typeof rc === 'number' ? rc : 0);
} catch (err) {
  console.error('WASI_TRAP:', err && err.stack ? err.stack : String(err));
  process.exit(134);
}
