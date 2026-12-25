// Compares the artifacts of one module across optimization levels without trusting the WebAssembly API
// of the engine that also runs them.

// Reads the export section (id 7) as [{name, kind, index, offset}]; offset locates the name bytes.
export function wasmExports(bytes) {
  let at = 8;
  const fail = message => { throw new Error(`invalid wasm binary: ${message} at byte ${at}`); };
  const u32 = () => {
    let value = 0;
    for (let shift = 0; shift < 35; shift += 7) {
      if (at >= bytes.length) fail('truncated integer');
      const b = bytes[at++];
      value += (b & 0x7f) * 2 ** shift;
      if (b < 0x80) return value;
    }
    fail('oversized integer');
  };
  if (bytes.length < 8 || Buffer.compare(bytes.subarray(0, 8), Buffer.from('\0asm\x01\0\0\0', 'latin1'))) fail('bad header');
  while (at < bytes.length) {
    const id = bytes[at++], size = u32(), end = at + size;
    if (end > bytes.length) fail('truncated section');
    if (id !== 7) { at = end; continue; }
    const found = [];
    for (let count = u32(); count > 0; count--) {
      const length = u32(), offset = at;
      const name = bytes.toString('utf8', at, at += length);
      found.push({name, kind: bytes[at++], index: u32(), offset});
    }
    if (at !== end) fail('export section size mismatch');
    return found;
  }
  return [];
}

export function functionExports(bytes) {
  return new Set(wasmExports(bytes).filter(e => e.kind === 0).map(e => e.name));
}

// The Wasm functions that the generated adapter looks up: its operation and type tables and the helpers of
// Future results. It repeats the checks of initialize() for calls that happen later.
export function adapterExports(source) {
  const table = name => {
    const match = source.match(new RegExp(`^const ${name} = ((?:\\[|new Map\\(\\[)[^]*?\\]\\)?);$`, 'm'));
    if (!match) throw new Error(`the adapter has no ${name} table`);
    return Function(`return ${match[1]}`)();
  };
  const ops = table('ops'), types = table('types'), futures = table('futureResults');
  const names = new Set();
  for (const op of ops) {
    if (op.op === 'import' || types.get(op.owner)?.[0] === 'export-interface') continue;
    if (op.op === 'callback') { names.add(op.row[2]).add(op.row[3]); } else names.add(op.symbol);
  }
  for (const row of types.values()) {
    if (['export-class', 'export-struct'].includes(row[0])) row.slice(4, 6).forEach(name => names.add(name));
  }
  for (const row of futures.values()) row.slice(2).forEach(name => names.add(name));
  // Every adapter also looks up thread and future helpers by literal name. They are left out because
  // a module that never reaches those lookups does not export them.
  return names;
}

const lines = text => text.split('\n').filter(Boolean);
const missing = (a, b) => [...a].filter(x => !b.has(x)).sort();

// Each run is {level, wasm, adapter, stdout}; the first one is the reference. Returns every mismatch.
export function compare(module, runs) {
  const problems = [];
  const [reference] = runs;
  const cjw = run => new Set([...functionExports(run.wasm)].filter(name => name.startsWith('cjw_')));
  const symbols = cjw(reference), output = lines(reference.stdout);
  if (!symbols.size) problems.push(`${module} ${reference.level}: no cjw_* function export`);
  if (!output.length) problems.push(`${module} ${reference.level}: no output`);
  for (const run of runs) {
    const exported = functionExports(run.wasm);
    for (const name of missing(adapterExports(run.adapter), exported)) {
      problems.push(`${module} ${run.level}: the adapter needs ${name}, which is not a function export`);
    }
    if (run === reference) continue;
    const own = cjw(run);
    for (const name of missing(symbols, own)) problems.push(`${module} ${run.level}: lost export ${name} of ${reference.level}`);
    for (const name of missing(own, symbols)) problems.push(`${module} ${run.level}: export ${name} is not in ${reference.level}`);
    if (run.stdout === reference.stdout) continue;
    const actual = lines(run.stdout);
    for (let i = 0; i < Math.max(actual.length, output.length); i++) {
      if (actual[i] === output[i]) continue;
      problems.push(`${module} ${run.level}: output differs from ${reference.level}\n    ${reference.level}: ${output[i] ?? '(none)'}\n    ${run.level}: ${actual[i] ?? '(none)'}`);
    }
    if (problems.length === 0) problems.push(`${module} ${run.level}: output differs from ${reference.level} in whitespace`);
  }
  return problems;
}
