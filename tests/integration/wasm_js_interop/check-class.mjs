import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import * as m from './demo.mjs';
const raw = await WebAssembly.compile(await readFile(new URL('./demo.wasm',import.meta.url)));
if (process.argv.includes('--threads')) {
  assert.ok(WebAssembly.Module.imports(raw).some(x => x.kind === 'memory'));
  assert.ok(WebAssembly.Module.exports(raw).some(x => x.name === 'wasi_thread_start'));
}
const api = await m.load({initial:128});
assert.equal(api.roundTrip(14),42);
const c = new api.Counter(10);
assert.equal(c.number,10);
c.number = 7;
assert.equal(c.add(5),12);
assert.equal(api.same(c),c);
assert.equal(api.optionalCounter(c),c);
assert.equal(api.optionalCounter(null),null);
c.dispose();
assert.throws(() => c.add(1), /released/);
assert.equal(await api.query(39),42);
api.dispose();
console.log('source class, canonical handle, function and global round trip passed');
