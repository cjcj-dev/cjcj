// Interactive dual-mode browser playground controller (pure ESM, zero Node dependencies).
import {
  FLAG_TABLE,
  compilerBase,
  createCjcBrowserCompiler,
  detectFeatures,
  formatDiagnostic,
  inferOutputType,
  normalizeSources,
  resolveFlags,
} from './layout.mjs';

export const BACKEND_OPTIONS = Object.freeze([
  { value: 'auto', label: 'Auto' },
  { value: 'llvm', label: 'LLVM -O2 (Full stdlib)' },
  { value: 'fast', label: 'Fast (wasmemit -O0)' },
]);

export const OPT_OPTIONS = Object.freeze(['O0', 'O2', 'Oz']);

export const SAMPLES = [
  {
    id: 'hello',
    label: 'Hello World (UTF-8)',
    code: `main() {\n    println("Hello, Cangjie in the browser!")\n    println("你好，仓颉")\n}\n`,
  },
  {
    id: 'hashmap_sort',
    label: 'std.collection.HashMap + std.sort (Full Stdlib -O2)',
    recommendedBackend: 'llvm',
    recommendedOpt: 'O2',
    code: `import std.collection.HashMap\nimport std.sort.*\n\nmain() {\n    let scores = HashMap<String, Int64>()\n    scores["delta"] = 42\n    scores["alpha"] = 5\n    scores["gamma"] = 99\n    scores["beta"] = 17\n    let vals = Array<Int64>(scores.size, repeat: 0)\n    var idx = 0\n    for ((_, v) in scores) {\n        vals[idx] = v\n        idx += 1\n    }\n    sort(vals)\n    var sum: Int64 = 0\n    for (v in vals) { sum += v }\n    println("sorted=\${vals[0]},\${vals[1]},\${vals[2]},\${vals[3]}")\n    println("sum=\${sum}")\n}\n`,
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

/** Format a two-stage compile + execute timing breakdown for the playground stats bar. */
export function formatTimingBreakdown(res) {
  const stats = res?.stats ?? {};
  const frontendMs = stats.frontendMs ?? (stats.llvmMs != null && stats.compileMs != null
    ? Math.max(0, stats.compileMs - stats.llvmMs)
    : stats.compileMs);
  const llvmMs = stats.llvmMs ?? null;
  const isLlvm = stats.pipeline === 'cjc-frontend+llvm-wasm' || llvmMs != null;
  const optLabel = stats.optLevel ? `-${stats.optLevel}` : '';
  const pipeline = isLlvm ? `LLVM ${optLabel}`.trim() : `Fast ${optLabel}`.trim();

  const frontendText = frontendMs != null ? `${Math.round(frontendMs)} ms` : '—';
  let llvmText = isLlvm ? (llvmMs != null ? `${Math.round(llvmMs)} ms` : '—') : 'skipped (fast)';
  const ls = stats.llvmStats;
  if (isLlvm && ls && ls.optMs != null && ls.codegenMs != null && ls.linkMs != null) {
    llvmText += ` (opt ${Math.round(ls.optMs)} / cg ${Math.round(ls.codegenMs)} / ld ${Math.round(ls.linkMs)} ms)`;
  }
  const wasmBytesText = stats.wasmSize != null ? `${stats.wasmSize.toLocaleString('en-US')} bytes` : '—';
  const execText = res?.run?.runMs != null ? `${Math.round(res.run.runMs)} ms` : '—';
  const sha256 = stats.sha256 ? `${stats.sha256.slice(0, 12)}…` : null;
  const wasmFlags = Array.isArray(stats.args) ? stats.args.filter(a => a.startsWith('--wasm-')).join(' ') : '';

  const items = [
    { key: 'Pipeline', value: pipeline, accent: true },
    { key: 'Frontend', value: frontendText },
    { key: 'LLVM/wasm-ld', value: llvmText },
    { key: 'Output .wasm', value: wasmBytesText },
    { key: 'Execute', value: execText },
  ];
  if (sha256) items.push({ key: 'sha256', value: sha256 });
  if (wasmFlags) items.push({ key: 'Flags', value: wasmFlags });

  return {
    pipeline,
    frontendMs: frontendMs != null ? Math.round(frontendMs) : null,
    llvmMs: llvmMs != null ? Math.round(llvmMs) : null,
    wasmBytes: stats.wasmSize ?? null,
    executeMs: res?.run?.runMs != null ? Math.round(res.run.runMs) : null,
    items,
    summary: items.map(it => `${it.key}: ${it.value}`).join('  |  '),
  };
}

export async function mountPlayground(doc = globalThis.document, win = globalThis, overrides = {}) {
  if (!doc) return null;
  const $ = id => doc.getElementById(id);
  const statusEl = $('status');
  const backendBadgeEl = $('backend-badge');
  const badgesEl = $('engine-badges');
  const sampleEl = $('sample');
  const backendEl = $('backend');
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

  const fetchFn = overrides.fetch ?? win.fetch?.bind(win) ?? globalThis.fetch?.bind(globalThis);
  const compilerFactory = overrides.createCompiler ?? createCjcBrowserCompiler;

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
    badgesEl?.appendChild(span);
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
    flagsEl?.appendChild(lbl);
  }

  for (const s of SAMPLES) {
    const opt = doc.createElement('option');
    opt.value = s.id;
    opt.textContent = s.label;
    sampleEl.appendChild(opt);
  }

  let compiler = null;
  let lastWasm = null;
  let hasLlvmBackend = false;

  const updateModeHint = () => {
    try {
      const outType = inferOutputType(normalizeSources(editorEl.value));
      const mode = backendEl?.value ?? 'auto';
      const opt = optEl?.value ?? 'O2';
      modeHintEl.textContent = `${outType} · ${mode} -${opt}`;
    } catch {
      modeHintEl.textContent = 'exe';
    }
  };

  const selectSample = id => {
    const s = SAMPLES.find(x => x.id === id) ?? SAMPLES[0];
    editorEl.value = s.code;
    if (s.recommendedBackend === 'llvm' && hasLlvmBackend && backendEl && backendEl.value === 'fast') {
      backendEl.value = 'llvm';
      if (optEl && s.recommendedOpt) optEl.value = s.recommendedOpt;
    } else if (s.recommendedOpt && optEl && backendEl?.value !== 'fast') {
      optEl.value = s.recommendedOpt;
    }
    updateModeHint();
  };

  sampleEl.addEventListener('change', () => selectSample(sampleEl.value));
  backendEl?.addEventListener('change', () => {
    if (backendEl.value === 'fast' && optEl) optEl.value = 'O0';
    else if (backendEl.value === 'llvm' && optEl && optEl.value === 'O0') optEl.value = 'O2';
    updateModeHint();
  });
  optEl?.addEventListener('change', updateModeHint);
  editorEl.addEventListener('input', updateModeHint);
  selectSample(SAMPLES[0].id);

  const currentFlags = () => {
    const out = {};
    for (const [k, cb] of flagInputs) out[k] = cb.checked;
    return out;
  };

  const params = new URLSearchParams(win.location?.search ?? '');
  const asset = name => new URL(name, compilerBase).href;
  const wasmUrl = overrides.wasmUrl ?? params.get('compiler') ?? asset('cjc-compiler.wasm');
  const manifestUrl = overrides.stdlibManifestUrl ?? params.get('stdlib') ?? asset('stdlib-manifest.json');
  const llvmBackendUrl = overrides.llvmBackendUrl ?? params.get('llvmBackend') ?? asset('llvm-wasm-backend.mjs');
  const llvmWasmUrl = overrides.llvmWasmUrl ?? params.get('llvmWasm') ?? asset('llvm-wasm-backend.wasm');

  async function probeOptional(url) {
    if (!url || typeof fetchFn !== 'function') return false;
    try {
      const r = await fetchFn(url, { method: 'HEAD' });
      return !!r?.ok;
    } catch {
      return false;
    }
  }

  async function initCompiler() {
    statusEl.textContent = 'loading cjc-compiler.wasm…';
    try {
      const [hasStdlib, hasLlvmGlue, hasLlvmWasm] = await Promise.all([
        probeOptional(manifestUrl),
        probeOptional(llvmBackendUrl),
        probeOptional(llvmWasmUrl),
      ]);
      const initOpts = {
        wasmUrl,
        stdlibManifestUrl: hasStdlib ? manifestUrl : undefined,
        llvmBackendUrl: hasLlvmGlue ? llvmBackendUrl : undefined,
        llvmWasmUrl: hasLlvmGlue && hasLlvmWasm ? llvmWasmUrl : undefined,
        flags: 'all',
        fetch: fetchFn,
      };
      compiler = await compilerFactory(initOpts);
      const desc = compiler.describe?.() ?? {};
      hasLlvmBackend = !!desc.hasLlvmBackend;
      statusEl.textContent = `ready (${compiler.info?.cjc ?? compiler.info?.name ?? 'wasm32-js'}, ${Math.round(compiler.loadMs ?? 0)} ms)`;
      statusEl.className = 'badge ok';
      if (backendBadgeEl) {
        backendBadgeEl.textContent = hasLlvmBackend ? 'Dual-Mode: Fast + LLVM -O2' : 'Fast-Only (wasmemit)';
        backendBadgeEl.className = 'badge ' + (hasLlvmBackend ? 'info' : 'warn');
      }
      if (!hasLlvmBackend && backendEl) {
        const llvmOpt = Array.from(backendEl.options ?? []).find(o => o.value === 'llvm');
        if (llvmOpt) llvmOpt.disabled = true;
      }
      runBtn.disabled = false;
      compileBtn.disabled = false;
      updateModeHint();
    } catch (e) {
      statusEl.textContent = 'compiler unavailable';
      statusEl.className = 'badge err';
      if (backendBadgeEl) {
        backendBadgeEl.textContent = 'offline';
        backendBadgeEl.className = 'badge err';
      }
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
    const timing = formatTimingBreakdown(res);
    statsEl.textContent = '';
    for (const item of timing.items) {
      const pill = doc.createElement('span');
      pill.className = 'stat-pill' + (item.accent ? ' accent' : '');
      const k = doc.createElement('span');
      k.className = 'stat-key';
      k.textContent = `${item.key}:`;
      const v = doc.createElement('span');
      v.textContent = item.value;
      pill.append(k, ' ', v);
      statsEl.appendChild(pill);
    }
    statsEl.dataset && (statsEl.dataset.summary = timing.summary);
    return timing;
  }

  async function execute(andRun) {
    if (!compiler) return null;
    runBtn.disabled = compileBtn.disabled = true;
    outputEl.textContent = '';
    exitEl.textContent = '';
    diagEl.textContent = '';
    lastWasm = null;
    downloadBtn.disabled = true;
    statsEl.textContent = andRun ? 'Compiling & running…' : 'Compiling…';
    try {
      const opts = {
        backendMode: backendEl?.value ?? 'auto',
        optLevel: optEl?.value ?? 'O2',
        flags: currentFlags(),
      };
      const res = andRun
        ? await compiler.compileAndRun(editorEl.value, {
            ...opts,
            onStdout: t => { outputEl.textContent += t; },
            onStderr: t => { outputEl.textContent += t; },
          })
        : await compiler.compile(editorEl.value, opts);
      renderDiagnostics(res.diagnostics ?? []);
      renderStats(res);
      if (res.wasmBytes) {
        lastWasm = res.wasmBytes;
        downloadBtn.disabled = false;
      }
      if (andRun && res.run) {
        if (!outputEl.textContent && (res.stdout || res.stderr)) outputEl.textContent = res.stdout + res.stderr;
        exitEl.textContent = res.exitCode != null ? `exit ${res.exitCode}` : (res.run.error?.name ?? 'error');
      }
      return res;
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
  return { getCompiler: () => compiler, execute, selectSample, renderStats };
}

if (typeof globalThis.document !== 'undefined') {
  mountPlayground();
}
