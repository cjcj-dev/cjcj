// Calls every cell of one compiled module and prints one JSON line per observation. The JavaScript
// model below computes the expected value, so a result that is wrong at every level also fails.
import {isDeepStrictEqual} from 'node:util';
import {pathToFileURL} from 'node:url';
import {cells} from './matrix.mjs';

const [directory, name, filter = ''] = process.argv.slice(2);
const url = file => new URL(file, pathToFileURL(directory + '/'));
const {Box} = await import(url('host.mjs'));
const reader = n => ({read: () => n, next: () => reader(n * 2)});
const bytes = (...b) => Uint8Array.from(b);
const changeText = v => v === null ? 'none' : v === '' ? null : v + '!';
const changeNumber = v => v === null ? -1 : v === 0 ? null : v + 1;
const size = s => Buffer.byteLength(s);
const model = {
  Int32: {samples: [-2147483648, 0, 2147483646], digest: v => v, seed: 42, change: v => v + 1},
  Float64: {samples: [-0.5, 1.25, 1e6], digest: v => v * 4, seed: 2.5, change: v => v * 2},
  Bool: {samples: [true, false], digest: Number, seed: true, change: v => !v},
  String: {samples: ['', 'plain', 'é水🌱\0end'], digest: size, seed: 'seed 水🌱', change: v => `<${v}>`},
  Bytes: {samples: [bytes(), bytes(0, 1, 255), bytes(9, 8, 7, 6).subarray(1, 3)],
    digest: v => v.reduce((sum, b) => sum * 3 + b, 0), seed: bytes(0, 127, 255), change: v => v.slice().reverse()},
  OptString: {samples: [null, '', '水'], digest: v => v === null ? -1 : size(v), seed: 'some 水', change: changeText},
  OptInt32: {samples: [null, 0, -9], digest: v => v ?? -1, seed: 7, change: changeNumber},
  Class: {samples: [new Box(0), new Box(5)], digest: v => v.n, seed: new Box(7), change: v => v.next()},
  Interface: {samples: [reader(0), reader(6)], digest: v => v.read(), seed: reader(11), change: v => v.next()},
  Struct: {samples: [{x: 0, y: -1}, {x: 8, y: 2}], digest: v => v.x * 10 + v.y, seed: {x: 3, y: 4},
    change: v => ({x: v.y, y: v.x})},
};
function describe(v) {
  if (v === undefined) return 'undefined';
  if (v instanceof Uint8Array) return {bytes: [...v]};
  if (typeof v === 'number' && (Object.is(v, -0) || !Number.isFinite(v))) return {number: Object.is(v, -0) ? '-0' : String(v)};
  // The adapter loads its own copy of host.mjs, so its boxes are not instances of this Box.
  if (v?.constructor?.name === 'Box') return {box: v.n};
  if (typeof v?.read === 'function') return {reader: v.read()};
  if (v !== null && typeof v === 'object') return {x: v.x, y: v.y};
  return v;
}

let seen;
const host = globalThis.matrixHost = {seedReader: () => model.Interface.seed};
const selected = cells().filter(c => `${c.direction}_${c.call}` === name && new RegExp(filter).test(c.id));
for (const {id, call, shape, type} of selected) {
  const {seed, change} = model[type.id];
  const pause = f => call === 'sync' ? f : async (...args) => { await new Promise(setImmediate); return f(...args); };
  host['h_' + id] = pause(shape === 'param' ? v => { seen = describe(v); } : shape === 'result' ? () => seed : change);
  host['g_' + id] = seed;
}
const {load} = await import(url(name + '.mjs'));
const api = await load({initial: 128});

// An exported variable becomes a getX and setX pair.
const accessor = id => id[0].toUpperCase() + id.slice(1);
let failures = 0;
function report(id, step, actual, expected) {
  const ok = isDeepStrictEqual(actual, expected);
  if (!ok) failures++;
  console.log(JSON.stringify({cell: id, step, value: actual, ...(ok ? {} : {expected})}));
}
async function check(id, step, expected, action) {
  let actual;
  try { actual = await action(); } catch (e) { actual = {error: `${e.name}: ${e.message}`}; }
  report(id, step, actual, expected);
}

for (const {id, call, direction, shape, type} of selected) {
  const {samples, digest, seed, change} = model[type.id];
  const imported = direction === 'import';
  if (shape === 'result') {
    await check(id, 'result', describe(seed), async () => describe(await api[id]()));
    continue;
  }
  if (shape === 'global' && !imported) {
    await check(id, 'initial', describe(seed), () => describe(api['get' + accessor(id)]()));
  }
  for (const [i, v] of samples.entries()) {
    if (shape === 'param') {
      if (imported) await check(id, i, describe(v), async () => { seen = null; await api[id](v); return seen; });
      else await check(id, i, digest(v), () => api[id](v));
    } else if (shape === 'both') {
      await check(id, i, describe(change(v)), async () => describe(await api[id](v)));
    } else if (shape === 'method') {
      await check(id, i, describe(change(v)), async () => {
        if (imported) return describe(await api[id]({apply: change}, v));
        const object = new api['C_' + id]();
        try { return describe(await object.apply(v)); } finally { object.dispose(); }
      });
    } else if (shape === 'accessor') {
      await check(id, i, [describe(seed), describe(v)], () => {
        if (imported) {
          const holder = {value: seed};
          return [describe(api[id](holder, v)), describe(holder.value)];
        }
        const object = new api['C_' + id](seed);
        const old = describe(object.value);
        object.value = v;
        try { return [old, describe(object.value)]; } finally { object.dispose(); }
      });
    } else if (!imported) {
      await check(id, i, describe(v), () => {
        api['set' + accessor(id)](v);
        return describe(api['get' + accessor(id)]());
      });
    } else if (call === 'sync') {
      host['g_' + id] = seed;
      await check(id, i, [describe(seed), describe(v)], () => [describe(api[id](v)), describe(host['g_' + id])]);
    } else {
      await check(id, i, describe(change(v)), async () => describe(await api[id](v)));
    }
  }
}
api.dispose();
process.exitCode = failures ? 1 : 0;
