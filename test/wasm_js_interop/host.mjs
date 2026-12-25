let value = 0;
export const scale = n => n * 3;
export const current = {get: () => value, set: n => { value = n; }};
export class Box {
  constructor(n = 0) { this.n = n; }
  add(n = 2) { return this.n += n; }
  static twice(n = 0) { return n * 2; }
}
export function getReader() { return {read: () => 91}; }
export const readTwice = reader => reader.read() * 2;
export async function fetchText(url) { await Promise.resolve(); return 'ok:' + url; }
export async function ask(n) { await Promise.resolve(); return n + 3; }
export function reverseText(value) { return Array.from(value).reverse().join(''); }
export function hostPoint(point) { return {x: point.x + 1, y: point.y - 1}; }
