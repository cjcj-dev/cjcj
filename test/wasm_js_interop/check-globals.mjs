import assert from 'node:assert/strict';
import {load} from './globals.mjs';
const api = await load({initial:128});
assert.throws(() => api.advance(), e => /Missing global/.test(e.message + e.cause?.message));
globalThis.hostApi = {counter: {total: 3, label: '水🌱', next() { return ++this.total; }}};
globalThis.HostBox = class HostBox {
  constructor(n) { this.n = n; }
  get size() { return this.n * 2; }
  set size(n) { this.n = n; }
  static sum(a, b) { return a + b; }
};
hostApi.box = new HostBox(50);
assert.equal(api.parse('42px'), 42);
assert.equal(api.distance(3, 4), 5);
assert.equal(api.advance(), 4);
assert.equal(api.label(), '水🌱');
assert.equal(api.bump(6), 20);
assert.equal(hostApi.counter.total, 20);
assert.equal(api.boxes(5), 114);
api.dispose();
