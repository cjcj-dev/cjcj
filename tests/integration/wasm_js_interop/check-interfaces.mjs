import assert from 'node:assert/strict';
import {load} from './interfaces.mjs';
globalThis.drain = gauge => gauge.level() * 2;
const api = await load({initial:128});
const gauge = {limit: 30, level: () => 12, label: prefix => prefix + '水🌱',
  compare(other) { return this.level() - other.level(); }};
assert.equal(api.inspect(gauge), 42);
assert.equal(api.describe(gauge, 'g:'), 'g:水🌱');
assert.equal(api.forward(gauge), 24);
assert.equal(api.compare(gauge, {level: () => 5}), 7);
const reader = {read: () => 7, readBoth(other) { return this.read() + other.read(); }};
assert.equal(api.readAll(reader), 21);
assert.equal(api.readPair(reader), 98);
api.dispose();
console.log('foreign interface parameters passed');
