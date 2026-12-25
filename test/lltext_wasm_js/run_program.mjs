// Runs one wasm32-js program through its adapter: node run_program.mjs <wasm> <adapter.mjs> <case>
import fs from 'node:fs';
import { pathToFileURL } from 'node:url';

const [, , wasm, adapter, name] = process.argv;
const module = await WebAssembly.compile(fs.readFileSync(wasm));
const code = await (await import(pathToFileURL(adapter).href)).run({ module });

const exercise = {
  hello: () => [],
  features: () => [],
  collections: (api) => [api.computeSummary(5n), api.computeSummary(-7n)],
  jsexport(api) {
    const counter = new api.Counter(5);
    const values = [
      api.add(2n ** 53n, 1n), api.add(-3n, 1n), api.scale(1.5, -2.25),
      counter.increment(7), counter.increment(-20), counter.current(),
    ];
    counter.release();
    return values;
  },
}[name];
const glue = await import(pathToFileURL(adapter).href + '?load');
const values = exercise(await glue.load({ module }));
process.stdout.write('\n@@result ' + JSON.stringify({ code, values }, (_, v) => (typeof v === 'bigint' ? `${v}n` : v)) + '\n');
