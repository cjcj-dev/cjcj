#!/usr/bin/env zx
import { $, cd } from 'zx'
import { mkdir } from 'node:fs/promises'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const [compiler, output] = process.argv.slice(2)
if (!compiler || !output) throw new Error('usage: zx run.mjs SDK/bin/cjc OUT')
const cjc = resolve(compiler)
const source = fileURLToPath(new URL('.', import.meta.url))
await mkdir(output, { recursive: true })
cd(output)
process.env.CJCJ_CHIR_ARENA_VERIFY = '1'
await $`${cjc} -O2 ${source + 'library.cj'} --output-type=staticlib --output-dir . -o libguarded_library.a`
// Keep the call across the package boundary so the consumer cannot specialize it.
await $`${cjc} -O0 ${source + 'main.cj'} --import-path . -L . -lguarded_library -o consumer`
await $`./consumer`
