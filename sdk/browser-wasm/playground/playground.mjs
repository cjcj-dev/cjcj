// Interactive browser playground controller (pure ESM, zero Node dependencies).
import {
  FLAG_TABLE,
  createCjcBrowserCompiler,
  detectFeatures,
  formatDiagnostic,
  inferOutputType,
  normalizeSources,
  resolveFlags,
} from '../js/cjc-browser-sdk.mjs';

export const SAMPLES = [
  {
    id: 'hello',
    label: 'Hello World (UTF-8)',
    code: `main() {\n    println("Hello, Cangjie in the browser!")\n    println("你好，仓颉")\n}\n`,
  },
  {
    id: 'fib',
    label: 'Fibonacci & Recursion',
    code: `func fib(n: Int64): Int64 {\n    if (n < 2) { return n }\n    return fib(n - 1) + fib(n - 2)\n}\n\nmain() {\n    println("fib(20)=\${fib(20)}")\n}\n`,
  },
  {
    id: 'struct_gc',
    label: 'Structs, Classes & GC',
    code: `struct Point {\n    let x: Int64\n    let y: Int64\n    init(x: Int64, y: Int64) { this.x = x; this.y = y }\n    func manhattan(): Int64 { x + y }\n}\n\nclass Node {\n    var next: Option<Node> = None\n    let value: Int64\n    init(value: Int64) { this.value = value }\n}\n\nmain() {\n    let p = Point(3, 4)\n    println("manhattan=\${p.manhattan()}")\n    var total: Int64 = 0\n    for (i in 0..10000) {\n        let n = Node(i)\n        total += n.value\n    }\n    println("total=\${total}")\n}\n`,
  },
  {
    id: 'closures',
    label: 'Closures & Higher-Order',
    code: `func makeAdder(k: Int64): (Int64) -> Int64 {\n    return { x => x + k }\n}\n\nmain() {\n    let add7 = makeAdder(7)\n    println("add7(35)=\${add7(35)}")\n}\n`,
  },
  {
    id: 'jsexport',
    label: '@JSExport Library',
    code: `package demo\n\n@JSExport public func add(a: Int32, b: Int32): Int32 { a + b }\n@JSExport public func scale(x: Float64): Float64 { x * 2.5 }\n`,
  },
  {
    id: 'error',
    label: 'Type Error Diagnostic',
    code: `main() {\n    let x: Int64 = "not an int"\n    println(x)\n}\n`,
  },
];

export async function mountPlayground(doc = globalThis.document, win = globalThis) {
  if (!doc) return null;
  const $ = id => doc.getElementById(id);
  const statusEl = $('status');
  const badgesEl = $('engine-badges');
  const sampleEl = $('sample');
  const optEl = $('opt');
  const flagsEl = $('flags');
  const editorEl = $('editor');
  const modeHintEl = $('mode-hint');
  const outputEl = $('output');
  const exitEl = $('exit-code');
  const diagEl = $('diagnostics');
  const diagCountEl = $('diag-count');
  const statsEl = $('stats');
  const runBtn = $('runBtn');
  const compileBtn = $('compileBtn');
  const downloadBtn = $('downloadBtn');

  const features = detectFeatures(win);
  const defaultFlags = resolveFlags('all', features);
  const flagInputs = new Map();

  for (const [label, ok] of [
    ['JSPI', features.jspi],
    ['SIMD', features.simd],
    ['TailCall', features.tailCall],
    ['FP16', features.fp16],
    ['WideArith', features.wideArithmetic],
    ['Streaming', features.compileStreaming],
  ]) {
    const span = doc.createElement('span');
    span.className = 'badge ' + (ok ? 'ok' : 'warn');
    span.textContent = `${label}:${ok ? 'on' : 'off'}`;
    badgesEl.appendChild(span);
  }

  for (const def of FLAG_TABLE) {
    const supported = !!features[def.feature];
    const lbl = doc.createElement('label');
    lbl.title = def.note;
    if (!supported) lbl.className = 'unsupported';
    const cb = doc.createElement('input');
    cb.type = 'checkbox';
    cb.checked = !!defaultFlags[def.key] && supported;
    flagInputs.set(def.key, cb);
    lbl.append(cb, ' ', def.cli);
    flagsEl.appendChild(lbl);
  }

  for (const s of SAMPLES) {
    const opt = doc.createElement('option');
    opt.value = s.id;
    opt.textContent = s.label;
    sampleEl.appendChild(opt);
  }
  const selectSample = id => {
    const s = SAMPLES.find(x => x.id === id) ?? SAMPLES[0];
    editorEl.value = s.code;
    updateModeHint();
  };
  const updateModeHint = () => {
    try { modeHintEl.textContent = inferOutputType(normalizeSources(editorEl.value)); } catch { modeHintEl.textContent = 'exe'; }
  };
  sampleEl.addEventListener('change', () => selectSample(sampleEl.value));
  editorEl.addEventListener('input', updateModeHint);
  selectSample(SAMPLES[0].id);

  const currentFlags = () => {
    const out = {};
    for (const [k, cb] of flagInputs) out[k] = cb.checked;
    return out;
  };

  let compiler = null;
  let lastWasm = null;

  const params = new URLSearchParams(win.location?.search ?? '');
  const wasmUrl = params.get('compiler') ?? '../compiler/cjc-compiler.wasm';
  const manifestUrl = params.get('stdlib') ?? '../compiler/stdlib-manifest.json';

  async function initCompiler() {
    statusEl.textContent = 'loading cjc-compiler.wasm…';
    try {
      let stdlibManifestUrl;
      try {
        const probe = await fetch(manifestUrl, { method: 'HEAD' });
        if (probe.ok) stdlibManifestUrl = manifestUrl;
      } catch { /* optional */ }
      compiler = await createCjcBrowserCompiler({ wasmUrl, stdlibManifestUrl, flags: 'all' });
      statusEl.textContent = `ready (${compiler.info.cjc ?? compiler.info.name ?? 'wasm32-js'}, ${Math.round(compiler.loadMs)} ms)`;
      statusEl.className = 'badge ok';
      runBtn.disabled = false;
      compileBtn.disabled = false;
    } catch (e) {
      statusEl.textContent = 'compiler unavailable';
      statusEl.className = 'badge err';
      diagEl.textContent = String(e?.message ?? e);
    }
  }

  function renderDiagnostics(diags) {
    diagEl.textContent = '';
    diagCountEl.textContent = diags.length ? `${diags.length} item(s)` : 'clean';
    for (const d of diags) {
      const div = doc.createElement('div');
      div.className = d.severity === 'error' ? 'diag-error' : d.severity === 'warning' ? 'diag-warning' : '';
      div.textContent = formatDiagnostic(d);
      diagEl.appendChild(div);
    }
  }

  function renderStats(res) {
    const parts = [];
    if (res.stats?.compileMs != null) parts.push(`compile: ${Math.round(res.stats.compileMs)} ms`);
    if (res.run?.runMs != null) parts.push(`run: ${Math.round(res.run.runMs)} ms`);
    if (res.stats?.wasmSize != null) parts.push(`wasm: ${res.stats.wasmSize.toLocaleString()} bytes`);
    if (res.stats?.sha256) parts.push(`sha256: ${res.stats.sha256.slice(0, 12)}…`);
    if (res.stats?.args) parts.push(`flags: ${res.stats.args.filter(a => a.startsWith('--wasm-')).join(' ') || 'none'}`);
    statsEl.textContent = parts.join('  |  ') || 'Done.';
  }

  async function execute(andRun) {
    if (!compiler) return;
    runBtn.disabled = compileBtn.disabled = true;
    outputEl.textContent = '';
    exitEl.textContent = '';
    diagEl.textContent = '';
    lastWasm = null;
    downloadBtn.disabled = true;
    try {
      const opts = { optLevel: optEl.value, flags: currentFlags() };
      const res = andRun
        ? await compiler.compileAndRun(editorEl.value, { ...opts, onStdout: t => { outputEl.textContent += t; }, onStderr: t => { outputEl.textContent += t; } })
        : await compiler.compile(editorEl.value, opts);
      renderDiagnostics(res.diagnostics);
      renderStats(res);
      if (res.wasmBytes) {
        lastWasm = res.wasmBytes;
        downloadBtn.disabled = false;
      }
      if (andRun && res.run) {
        if (!outputEl.textContent && (res.stdout || res.stderr)) outputEl.textContent = res.stdout + res.stderr;
        exitEl.textContent = res.exitCode != null ? `exit ${res.exitCode}` : (res.run.error?.name ?? 'error');
      }
    } finally {
      runBtn.disabled = compileBtn.disabled = false;
    }
  }

  runBtn.addEventListener('click', () => execute(true));
  compileBtn.addEventListener('click', () => execute(false));
  downloadBtn.addEventListener('click', () => {
    if (!lastWasm) return;
    const url = URL.createObjectURL(new Blob([lastWasm], { type: 'application/wasm' }));
    const a = doc.createElement('a');
    a.href = url; a.download = 'program.wasm'; a.click();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  });

  await initCompiler();
  return { getCompiler: () => compiler };
}

if (typeof globalThis.document !== 'undefined') {
  mountPlayground();
}
