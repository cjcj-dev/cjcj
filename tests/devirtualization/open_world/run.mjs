#!/usr/bin/env zx
import { $, cd } from 'zx'
import assert from 'node:assert/strict'
import { mkdir, mkdtemp, readdir, readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const [compiler, output] = process.argv.slice(2)
if (!compiler || !output) throw new Error('usage: zx run.mjs SDK/bin/cjc OUT')
const cjc = resolve(compiler)
const source = fileURLToPath(new URL('.', import.meta.url))
await mkdir(output, { recursive: true })
// A missing late pass must never pick up a dump from an earlier run.
cd(await mkdtemp(resolve(output, 'guard-')))
process.env.CJCJ_CHIR_ARENA_VERIFY = '1'
await $`${cjc} -O2 --dump-chir ${source + 'library.cj'} --output-type=staticlib --output-dir . -o libguarded_library.a`
// Keep the call across the package boundary so the consumer cannot specialize it.
await $`${cjc} -O0 ${source + 'main.cj'} --import-path . -L . -lguarded_library -o consumer`
await $`./consumer`
console.log('PASS cross-package dispatch', process.cwd())

function only(items, description) {
  assert.equal(items.length, 1, `expected one ${description}, found ${items.length}`)
  return items[0]
}

const dumps = []
for (const dir of (await readdir('.')).filter(name => name.endsWith('_CHIR'))) {
  for (const file of await readdir(dir)) {
    if (/^\d+_Devirtualization\.chirtxt$/.test(file)) dumps.push(`${dir}/${file}`)
  }
}
const text = await readFile(only(dumps, 'late Devirtualization dump'), 'utf8')
const body = only([...text.matchAll(/^func \S*8dispatch\S*: .* \{\n([\s\S]*?)^\}/gm)], 'dispatch body')[1]
const blocks = new Map()
for (const [, label, code] of body.matchAll(/^  block (\S+):\n((?:    .*\n)*)/gm)) {
  blocks.set(label, code)
}

// Follow the comparison and its successors, independent of printed block order.
const guard = only([...blocks.values()].filter(code => code.includes(' = GetRTTI ')), 'dispatch RTTI guard')
const [, actual, receiver] = only([...guard.matchAll(/(\S+): .* = GetRTTI (\S+)$/gm)], 'receiver RTTI')
const [, expected] = only([...guard.matchAll(/(\S+): .* = GetRTTIStatic<[^>]*LocalOperation[^>]*>$/gm)], 'LocalOperation RTTI')
const [, condition, lhs, rhs] = only([...guard.matchAll(/(\S+): .* = Equal (\S+), (\S+)$/gm)], 'RTTI equality')
assert.deepEqual([lhs, rhs], [actual, expected])
const [, test, hit, miss] = only([...guard.matchAll(/Branch (\S+) -> (\S+), (\S+)$/gm)], 'guard branch')
assert.equal(test, condition)
assert.notEqual(hit, miss)
const direct = blocks.get(hit)
const fallback = blocks.get(miss)
assert.ok(direct && fallback, 'missing guard successor')
const [, cast, sourceValue] = only([...direct.matchAll(/(\S+): .* = ClassStaticCast (\S+)$/gm)], 'receiver cast')
assert.equal(sourceValue, receiver)
const [, self, x] = only([...direct.matchAll(/ = Apply \S*14LocalOperation4eval\S*, (\S+), (\S+)$/gm)], 'direct LocalOperation.eval')
assert.equal(self, cast)
const [, op, arg] = only([...fallback.matchAll(/ = Invoke \S*9Operation4eval\S*, (\S+), (\S+)$/gm)], 'virtual Operation.eval')
assert.deepEqual([op, arg], [receiver, x])
console.log('PASS late guarded dispatch')
