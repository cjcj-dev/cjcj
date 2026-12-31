// Cangjie browser compiler SDK (wasm32-js): compile `.cj` -> `.wasm` and run it, entirely in the page.
//
// Pure ESM, zero imports, zero Node-only dependencies: this file is safe for <script type="module">,
// Vite, esbuild and webpack. Everything that is host specific (fetch, Blob, crypto.subtle, Worker)
// is looked up on `globalThis` at call time and is injectable through options.
//
// Layers (each is exported and unit-testable on its own):
//   detectFeatures()            engine capability probe (JSPI, tail-call, wide-arithmetic, fp16, ...)
//   resolveFlags/buildCjcArgs   flag model -> canonical `cjc --target=wasm32-js ...` argv
//   VirtualFileSystem           in-memory FS: user sources + preloaded std .cjo assets
//   createCjcBrowserCompiler    loads cjc-compiler.wasm (ABI v1) and exposes compile / compileAndRun
//   runWasmProgram              instantiates a compiled .wasm through its generated .mjs glue
//   runWasmProgramInWorker      same, in a Worker with a hard timeout

export const SDK_VERSION = '0.0.8';
export const ABI_VERSION = 1;

// ---------------------------------------------------------------------------------------------
// Flag model. `cli` is the exact cjc spelling (packages/option/src/Options.cj:399-426).
// `feature` is the engine capability that the *produced* module needs at run time.
// ---------------------------------------------------------------------------------------------
export const FLAG_TABLE = Object.freeze([
  { key: 'jspi', cli: '--wasm-jspi', feature: 'jspi', note: 'Require native WebAssembly JSPI (Suspending/promising) for JS adapters' },
  { key: 'stackSwitching', cli: '--wasm-stack-switching', feature: 'jspi', requiresExperimental: true, implies: ['jspi'], note: 'Unstable multi-stack JSPI runtime (implies JSPI, needs --experimental)' },
  { key: 'wideArithmetic', cli: '--wasm-wide-arithmetic', feature: 'wideArithmetic', note: 'i64.add128/sub128/mul_wide' },
  { key: 'fp16', cli: '--wasm-fp16', feature: 'fp16', note: 'Half-precision SIMD (f16x8)' },
  { key: 'tailCall', cli: '--wasm-tail-call', feature: 'tailCall', note: 'return_call / return_call_indirect' },
  { key: 'relaxedSimd', cli: '--wasm-relaxed-simd', feature: 'relaxedSimd', note: 'Relaxed SIMD' },
  { key: 'threads', cli: '--wasm-threads', feature: 'threads', note: 'Shared memory + atomics (needs SharedArrayBuffer / cross-origin isolation)' },
]);
export const ALL_FLAG_KEYS = Object.freeze(FLAG_TABLE.map(f => f.key));

const OPT_LEVELS = ['O0', 'O1', 'O2', 'O3', 'Os', 'Oz'];

// ---------------------------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------------------------
export class CjcSdkError extends Error {
  constructor(code, message, detail) {
    super(message);
    this.name = 'CjcSdkError';
    this.code = code;
    if (detail !== undefined) this.detail = detail;
  }
}
export class CjcFeatureError extends CjcSdkError {
  constructor(missing, message) {
    super('FEATURE_UNAVAILABLE', message, { missing });
    this.name = 'CjcFeatureError';
    this.missing = missing;
  }
}

// ---------------------------------------------------------------------------------------------
// Feature detection: WebAssembly.validate() on tiny hand-encoded modules.
// ---------------------------------------------------------------------------------------------
const HDR = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0];
const mod = (...sections) => new Uint8Array([...HDR, ...sections.flat()]);
const TYPE_VOID = [1, 4, 1, 0x60, 0, 0];
const FUNC0 = [3, 2, 1, 0];
const PROBES = {
  // (func) memory.fill
  bulkMemory: () => mod(TYPE_VOID, FUNC0, [5, 3, 1, 0, 1], [10, 14, 1, 12, 0, 0x41, 0, 0x41, 0, 0x41, 0, 0xfc, 10, 0, 0, 0x0b]),
  // (func (result v128) i32.const 0 i8x16.splat)
  simd: () => mod([1, 5, 1, 0x60, 0, 1, 0x7b], FUNC0, [10, 10, 1, 8, 0, 0x41, 0, 0xfd, 15, 0xfd, 98, 0x0b]),
  // (func try catch_all end)  legacy exception handling
  exceptions: () => mod(TYPE_VOID, FUNC0, [10, 8, 1, 6, 0, 6, 0x40, 25, 0x0b, 0x0b]),
  // (func try_table end)       exnref exception handling
  exceptionsExnref: () => mod(TYPE_VOID, FUNC0, [10, 8, 1, 6, 0, 0x1f, 0x40, 0, 0x0b, 0x0b]),
  tailCall: () => mod(TYPE_VOID, FUNC0, [10, 6, 1, 4, 0, 0x12, 0, 0x0b]),
  // i32x4.relaxed_trunc_f32x4_s
  relaxedSimd: () => mod([1, 5, 1, 0x60, 0, 1, 0x7b], FUNC0, [10, 15, 1, 13, 0, 0x41, 1, 0xfd, 15, 0x41, 2, 0xfd, 15, 0xfd, 0x80, 2, 0x0b]),
  // shared memory + atomic.notify
  threads: () => mod(TYPE_VOID, FUNC0, [5, 4, 1, 3, 1, 1], [10, 11, 1, 9, 0, 0x41, 0, 0xfe, 0x10, 2, 0, 0x1a, 0x0b]),
  multiMemory: () => mod([5, 5, 2, 0, 0, 0, 0]),
  // (func i64.const x4  i64.add128  drop drop)
  wideArithmetic: () => mod(TYPE_VOID, FUNC0, [10, 16, 1, 14, 0, 0x42, 0, 0x42, 0, 0x42, 0, 0x42, 0, 0xfc, 0x13, 0x1a, 0x1a, 0x0b]),
  // (func f32.const 0 f16x8.splat drop)
  fp16: () => mod(TYPE_VOID, FUNC0, [10, 13, 1, 11, 0, 0x43, 0, 0, 0, 0, 0xfd, 0xa0, 2, 0x1a, 0x0b]),
  // (type $f (func)) (type $c (cont $f))   typed continuations / stack switching proposal
  stackSwitchingProposal: () => mod([1, 6, 2, 0x60, 0, 0, 0x5d, 0]),
};

function validates(build, W) {
  try { return typeof W?.validate === 'function' && W.validate(build()); } catch { return false; }
}

/** Probe the current engine. Never throws. */
export function detectFeatures(g = globalThis) {
  const W = g.WebAssembly;
  const f = { webAssembly: typeof W === 'object' && W !== null };
  if (!f.webAssembly) return f;
  for (const [name, build] of Object.entries(PROBES)) f[name] = validates(build, W);
  f.jspi = typeof W.Suspending === 'function' && typeof W.promising === 'function';
  f.compileStreaming = typeof W.compileStreaming === 'function';
  f.sharedArrayBuffer = typeof g.SharedArrayBuffer === 'function';
  f.crossOriginIsolated = g.crossOriginIsolated === true;
  f.threads = f.threads && f.sharedArrayBuffer;
  f.worker = typeof g.Worker === 'function';
  f.cryptoSubtle = typeof g.crypto?.subtle?.digest === 'function';
  f.host = typeof g.document !== 'undefined' ? 'browser-main'
    : (typeof g.WorkerGlobalScope === 'function' && g instanceof g.WorkerGlobalScope) ? 'browser-worker'
    : g.process?.versions?.node ? 'node' : 'unknown';
  return f;
}

const FEATURE_HELP = {
  jspi: 'WebAssembly JSPI: Chrome/Edge 137+ (enabled by default), or chrome://flags/#enable-experimental-webassembly-jspi; Node: `node --experimental-wasm-jspi`.',
  wideArithmetic: 'Wasm wide-arithmetic: Chrome `--js-flags=--experimental-wasm-wide-arithmetic`; Node `--experimental-wasm-wide-arithmetic`.',
  fp16: 'Wasm half-precision: Chrome `--js-flags=--experimental-wasm-fp16`; Node `--experimental-wasm-fp16`.',
  tailCall: 'Wasm tail calls: Chrome 112+, Firefox 121+, Safari 18.2+.',
  relaxedSimd: 'Wasm relaxed SIMD: Chrome 114+, Firefox 145+.',
  threads: 'Wasm threads needs SharedArrayBuffer: serve with `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy: require-corp`.',
};

/** Which of the requested flags can the engine actually run? */
export function checkFlagSupport(flags, features = detectFeatures()) {
  const missing = [];
  for (const def of FLAG_TABLE) {
    if (!flags[def.key]) continue;
    if (!features[def.feature]) missing.push({ flag: def.cli, key: def.key, feature: def.feature, help: FEATURE_HELP[def.feature] ?? '' });
  }
  return missing;
}

// ---------------------------------------------------------------------------------------------
// Flags -> cjc argv
// ---------------------------------------------------------------------------------------------
/**
 * `spec` is `'all'`, `'none'`, an array of keys, or an object of booleans.
 * `'all'` turns on every wasm32-js flag; `threads` is only included when the page can really host
 * shared memory (SharedArrayBuffer), so that `'all'` never yields a module the page cannot start.
 */
export function resolveFlags(spec = 'all', features = detectFeatures()) {
  const out = Object.fromEntries(ALL_FLAG_KEYS.map(k => [k, false]));
  if (spec === 'all') {
    for (const k of ALL_FLAG_KEYS) out[k] = true;
    out.threads = !!features.sharedArrayBuffer && !!features.crossOriginIsolated;
  } else if (spec === 'none' || spec == null) {
    // all false
  } else if (Array.isArray(spec)) {
    for (const k of spec) {
      if (!(k in out)) throw new CjcSdkError('BAD_FLAG', `Unknown flag '${k}'. Known: ${ALL_FLAG_KEYS.join(', ')}`);
      out[k] = true;
    }
  } else if (typeof spec === 'object') {
    for (const [k, v] of Object.entries(spec)) {
      if (!(k in out)) throw new CjcSdkError('BAD_FLAG', `Unknown flag '${k}'. Known: ${ALL_FLAG_KEYS.join(', ')}`);
      out[k] = !!v;
    }
  } else {
    throw new CjcSdkError('BAD_FLAG', 'flags must be "all", "none", an array of keys or an object of booleans');
  }
  for (const def of FLAG_TABLE) if (out[def.key]) for (const dep of def.implies ?? []) out[dep] = true;
  return out;
}

/** Canonical cjc argv (without inputs and without -o). */
export function buildCjcArgs({ flags, optLevel = 'O2', outputType = 'exe', jsAssets = [], extraArgs = [] } = {}) {
  if (!OPT_LEVELS.includes(optLevel)) throw new CjcSdkError('BAD_OPTION', `optLevel must be one of ${OPT_LEVELS.join(', ')}`);
  if (!['exe', 'dylib', 'staticlib'].includes(outputType)) throw new CjcSdkError('BAD_OPTION', "outputType must be 'exe', 'dylib' or 'staticlib'");
  const args = ['--target=wasm32-js', `--output-type=${outputType}`, `-${optLevel}`];
  const f = flags ?? resolveFlags('none');
  if (FLAG_TABLE.some(d => f[d.key] && d.requiresExperimental)) args.push('--experimental');
  for (const def of FLAG_TABLE) if (f[def.key]) args.push(def.cli);
  for (const a of jsAssets) args.push('--wasm-js-asset', a);
  args.push(...extraArgs);
  return args;
}

/** Map resolved FlagSet to LLVM 23 WebAssembly target feature string for llvm-wasm-backend. */
export function flagsToLlvmFeatures(flags = {}) {
  const feats = [
    '+simd128', '+bulk-memory', '+mutable-globals', '+nontrapping-fptoint',
    '+sign-ext', '+multivalue', '+reference-types', '+exception-handling',
  ];
  if (flags.tailCall) feats.push('+tail-call');
  if (flags.relaxedSimd) feats.push('+relaxed-simd');
  if (flags.wideArithmetic) feats.push('+wide-arithmetic');
  if (flags.fp16) feats.push('+fp16');
  if (flags.threads) feats.push('+atomics');
  return feats.join(',');
}

// ---------------------------------------------------------------------------------------------
// Bytes / hashing helpers
// ---------------------------------------------------------------------------------------------
const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder('utf-8');
export const toBytes = v => v instanceof Uint8Array ? v
  : v instanceof ArrayBuffer ? new Uint8Array(v)
  : ArrayBuffer.isView(v) ? new Uint8Array(v.buffer, v.byteOffset, v.byteLength)
  : typeof v === 'string' ? textEncoder.encode(v)
  : (() => { throw new CjcSdkError('BAD_BYTES', 'Expected string, ArrayBuffer or typed array'); })();

export async function sha256Hex(bytes, g = globalThis) {
  const subtle = g.crypto?.subtle;
  if (!subtle) return null;
  const digest = new Uint8Array(await subtle.digest('SHA-256', toBytes(bytes)));
  return Array.from(digest, b => b.toString(16).padStart(2, '0')).join('');
}

// ---------------------------------------------------------------------------------------------
// Virtual file system
// ---------------------------------------------------------------------------------------------
export function normalizePath(p) {
  if (typeof p !== 'string' || p === '') throw new CjcSdkError('BAD_PATH', 'Path must be a non-empty string');
  const parts = [];
  for (const seg of p.replace(/\\/g, '/').split('/')) {
    if (seg === '' || seg === '.') continue;
    if (seg === '..') { if (!parts.length) throw new CjcSdkError('BAD_PATH', `Path escapes the VFS root: ${p}`); parts.pop(); continue; }
    parts.push(seg);
  }
  return '/' + parts.join('/');
}

export class VirtualFileSystem {
  #files = new Map();
  #dirty = new Set();
  #removed = new Set();

  writeFile(path, data) {
    const p = normalizePath(path);
    this.#files.set(p, typeof data === 'string' ? textEncoder.encode(data) : toBytes(data).slice());
    this.#dirty.add(p); this.#removed.delete(p);
    return p;
  }
  writeFiles(files) {
    const entries = Array.isArray(files) ? files.map(f => [f.path, f.content ?? f.data]) : Object.entries(files);
    for (const [p, d] of entries) this.writeFile(p, d);
  }
  readFile(path) {
    const p = normalizePath(path), v = this.#files.get(p);
    if (!v) throw new CjcSdkError('ENOENT', `No such file: ${p}`);
    return v;
  }
  readText(path) { return textDecoder.decode(this.readFile(path)); }
  exists(path) { return this.#files.has(normalizePath(path)); }
  remove(path) {
    const p = normalizePath(path);
    const had = this.#files.delete(p);
    if (had) { this.#dirty.delete(p); this.#removed.add(p); }
    return had;
  }
  list(prefix = '/') {
    const pre = normalizePath(prefix), dir = pre === '/' ? '/' : pre + '/';
    return [...this.#files.keys()].filter(k => k === pre || k.startsWith(dir)).sort();
  }
  get size() { return this.#files.size; }
  get totalBytes() { let n = 0; for (const v of this.#files.values()) n += v.byteLength; return n; }
  /** Paths changed since the last call, for incremental sync into the compiler's own VFS. */
  takeChanges() {
    const changes = { write: [...this.#dirty], remove: [...this.#removed] };
    this.#dirty.clear(); this.#removed.clear();
    return changes;
  }
}

/**
 * Load the std asset manifest and fill `vfs` under `mount` (default `/sdk`).
 * Manifest: { abi, sdkVersion, target, files: [{ path, url?, size?, sha256? }] }
 * `url` is relative to the manifest URL and defaults to `path`.
 */
export async function loadAssetManifest(vfs, manifestUrl, { mount = '/sdk', verify = true, concurrency = 8, onProgress, fetch: fetchFn = globalThis.fetch?.bind(globalThis), baseUrl } = {}) {
  if (typeof fetchFn !== 'function') throw new CjcSdkError('NO_FETCH', 'fetch() is unavailable; pass options.fetch');
  const res = await fetchFn(manifestUrl);
  if (!res.ok) throw new CjcSdkError('ASSET_FETCH', `Loading ${manifestUrl} failed: HTTP ${res.status}`);
  const manifest = await res.json();
  if (!Array.isArray(manifest.files)) throw new CjcSdkError('ASSET_MANIFEST', `${manifestUrl}: missing "files" array`);
  const root = baseUrl ?? new URL('.', new URL(manifestUrl, globalThis.location?.href ?? 'http://localhost/')).href;
  const total = manifest.files.length;
  let next = 0, loaded = 0, bytes = 0;
  async function worker() {
    for (;;) {
      const i = next++;
      if (i >= total) return;
      const file = manifest.files[i];
      const url = new URL(file.url ?? file.path, root).href;
      const r = await fetchFn(url);
      if (!r.ok) throw new CjcSdkError('ASSET_FETCH', `Loading ${url} failed: HTTP ${r.status}`);
      const data = new Uint8Array(await r.arrayBuffer());
      if (file.size != null && data.byteLength !== file.size) throw new CjcSdkError('ASSET_SIZE', `${file.path}: expected ${file.size} bytes, got ${data.byteLength}`);
      if (verify && file.sha256) {
        const h = await sha256Hex(data);
        if (h !== null && h !== file.sha256) throw new CjcSdkError('ASSET_HASH', `${file.path}: sha256 mismatch (expected ${file.sha256}, got ${h})`);
      }
      vfs.writeFile(mount + '/' + file.path, data);
      bytes += data.byteLength; loaded++;
      onProgress?.({ loaded, total, bytes, path: file.path });
    }
  }
  await Promise.all(Array.from({ length: Math.min(concurrency, Math.max(total, 1)) }, worker));
  return { manifest, files: total, bytes };
}

// ---------------------------------------------------------------------------------------------
// Source normalisation
// ---------------------------------------------------------------------------------------------
/** string | {path:content} | [{path,content}] -> [{path, content}] (paths relative, `/`-separated) */
export function normalizeSources(src) {
  let files;
  if (typeof src === 'string') files = [{ path: 'main.cj', content: src }];
  else if (Array.isArray(src)) files = src.map(f => ({ path: f.path, content: f.content }));
  else if (src && typeof src === 'object') files = Object.entries(src).map(([path, content]) => ({ path, content }));
  else throw new CjcSdkError('BAD_SOURCE', 'compile() expects a string, an array of {path, content} or an object map');
  if (!files.length) throw new CjcSdkError('BAD_SOURCE', 'No source files');
  const seen = new Set();
  for (const f of files) {
    if (typeof f.content !== 'string') throw new CjcSdkError('BAD_SOURCE', `File ${f.path}: content must be a string`);
    f.path = normalizePath(f.path).slice(1);
    if (!f.path.endsWith('.cj')) throw new CjcSdkError('BAD_SOURCE', `File ${f.path}: Cangjie sources must end in .cj`);
    if (seen.has(f.path)) throw new CjcSdkError('BAD_SOURCE', `Duplicate source file ${f.path}`);
    seen.add(f.path);
  }
  return files;
}

const stripComments = s => s.replace(/\/\*[\s\S]*?\*\//g, ' ').replace(/\/\/.*$/gm, '');
/** A package that declares top-level `main(` is an executable, otherwise a library with @JSExport entry points. */
export function inferOutputType(files) {
  return files.some(f => /^\s*main\s*\(/m.test(stripComments(f.content))) ? 'exe' : 'dylib';
}

// ---------------------------------------------------------------------------------------------
// Diagnostics
// ---------------------------------------------------------------------------------------------
export function normalizeDiagnostic(d) {
  return {
    severity: ['error', 'warning', 'note'].includes(d?.severity) ? d.severity : 'error',
    file: d?.file ?? null,
    line: Number.isFinite(d?.line) ? d.line : null,
    column: Number.isFinite(d?.column) ? d.column : null,
    code: d?.code ?? null,
    message: String(d?.message ?? ''),
  };
}
const sdkDiag = (severity, code, message) => ({ severity, file: null, line: null, column: null, code, message });
export function formatDiagnostic(d) {
  const loc = d.file ? `${d.file}${d.line != null ? ':' + d.line + (d.column != null ? ':' + d.column : '') : ''}: ` : '';
  return `${loc}${d.severity}${d.code ? '[' + d.code + ']' : ''}: ${d.message}`;
}

// ---------------------------------------------------------------------------------------------
// Running a compiled module
// ---------------------------------------------------------------------------------------------
let runChain = Promise.resolve();   // the stdio hook patches a global, so runs are serialised
const serialize = fn => { const p = runChain.then(fn, fn); runChain = p.catch(() => {}); return p; };

let importSequence = 0;
async function importFromSource(source, g = globalThis) {
  // A glue module keeps its lifecycle in module state, and engines cache modules by URL. A unique
  // trailing comment gives every run its own data: URL (blob: URLs are already unique).
  source += `\n//# cjc-sdk-run=${++importSequence}\n`;
  const attempts = [];
  if (typeof g.Blob === 'function' && typeof g.URL?.createObjectURL === 'function') {
    attempts.push(async () => {
      const url = g.URL.createObjectURL(new g.Blob([source], { type: 'text/javascript' }));
      try { return await import(/* @vite-ignore */ /* webpackIgnore: true */ url); } finally { g.URL.revokeObjectURL?.(url); }
    });
  }
  attempts.push(async () => {
    const b64 = typeof g.btoa === 'function'
      ? g.btoa(Array.from(textEncoder.encode(source), c => String.fromCharCode(c)).join(''))
      : g.Buffer.from(source, 'utf8').toString('base64');
    return import(/* @vite-ignore */ /* webpackIgnore: true */ 'data:text/javascript;base64,' + b64);
  });
  let last;
  for (const a of attempts) { try { return await a(); } catch (e) { last = e; } }
  throw new CjcSdkError('GLUE_IMPORT', `Cannot import generated JS glue: ${last?.message ?? last}`);
}

function findMemory(imports) {
  for (const ns of Object.values(imports ?? {})) for (const v of Object.values(ns ?? {})) if (v instanceof WebAssembly.Memory) return v;
  return undefined;
}

function makeStdio({ stdin = '', onStdout, onStderr }) {
  const io = { memory: undefined, out: [], err: [], outBytes: 0, errBytes: 0 };
  const dec = { 1: new TextDecoder('utf-8'), 2: new TextDecoder('utf-8') };
  const stdinBytes = toBytes(stdin); let inPos = 0;
  const chunks = { 1: io.out, 2: io.err };
  const view = () => {
    if (!io.memory) throw new CjcSdkError('STDIO', 'WASI call before the module memory was captured');
    return new DataView(io.memory.buffer);
  };
  const nowNs = id => id === 0
    ? BigInt(Date.now()) * 1000000n
    : BigInt(Math.floor((globalThis.performance?.now() ?? Date.now()) * 1e6));
  const wasi = {
    fd_write(fd, iov, n, out) {
      if (fd !== 1 && fd !== 2) return 8;
      const dv = view(); let total = 0;
      for (let i = 0; i < n; i++) {
        const start = dv.getUint32(iov + i * 8, true), len = dv.getUint32(iov + i * 8 + 4, true);
        const bytes = new Uint8Array(io.memory.buffer, start, len).slice();
        const text = dec[fd].decode(bytes, { stream: true });
        if (text) { chunks[fd].push(text); (fd === 1 ? onStdout : onStderr)?.(text); }
        total += len;
      }
      dv.setUint32(out, total, true);
      return 0;
    },
    fd_read(fd, iov, n, out) {
      if (fd !== 0) return 8;
      const dv = view(); let total = 0;
      for (let i = 0; i < n && inPos < stdinBytes.length; i++) {
        const start = dv.getUint32(iov + i * 8, true), len = dv.getUint32(iov + i * 8 + 4, true);
        const take = Math.min(len, stdinBytes.length - inPos);
        new Uint8Array(io.memory.buffer, start, take).set(stdinBytes.subarray(inPos, inPos + take));
        inPos += take; total += take;
      }
      dv.setUint32(out, total, true);
      return 0;
    },
  };
  const standaloneWasi = {
    ...wasi,
    fd_close: fd => (fd >= 0 && fd <= 2 ? 0 : 8),
    fd_fdstat_get(fd, out) {
      if (fd < 0 || fd > 2) return 8;
      const dv = view();
      new Uint8Array(io.memory.buffer, out >>> 0, 24).fill(0);
      dv.setUint8(out >>> 0, 2);
      dv.setBigUint64((out >>> 0) + 8, fd === 0 ? 2n : 64n, true);
      return 0;
    },
    fd_seek: fd => (fd >= 0 && fd <= 2 ? 70 : 8),
    args_sizes_get(n, s) { const dv = view(); dv.setUint32(n >>> 0, 0, true); dv.setUint32(s >>> 0, 0, true); return 0; },
    args_get: () => 0,
    environ_sizes_get(n, s) { const dv = view(); dv.setUint32(n >>> 0, 0, true); dv.setUint32(s >>> 0, 0, true); return 0; },
    environ_get: () => 0,
    sched_yield: () => 0,
    clock_time_get(id, _prec, out) {
      if (id !== 0 && id !== 1) return 28;
      view().setBigUint64(out >>> 0, nowNs(id), true);
      return 0;
    },
    poll_oneoff(input, output, n, count) {
      if (n !== 1) return n ? 58 : 28;
      const dv = view();
      const inOff = input >>> 0, outOff = output >>> 0, countOff = count >>> 0;
      const buf = io.memory.buffer;
      if (inOff + 48 > buf.byteLength || outOff + 32 > buf.byteLength || countOff + 4 > buf.byteLength) return 21;
      const tag = dv.getUint8(inOff + 8);
      if (tag === 0) {
        const id = dv.getUint32(inOff + 16, true), flags = dv.getUint16(inOff + 40, true);
        if (id > 1 || flags > 1) return 28;
        const timeout = dv.getBigUint64(inOff + 24, true);
        const end = flags ? timeout : nowNs(id) + timeout;
        let remaining = end - nowNs(id);
        if (remaining > 0n) {
          const isNode = typeof globalThis.process?.versions?.node === 'string';
          const isWorker = typeof globalThis.WorkerGlobalScope === 'function' && globalThis instanceof globalThis.WorkerGlobalScope;
          const isBrowserMain = !isNode && !isWorker;
          if (isBrowserMain || typeof SharedArrayBuffer !== 'function' || typeof globalThis.Atomics?.wait !== 'function') return 58;
          const wait = new Int32Array(new SharedArrayBuffer(4));
          while (remaining > 0n) {
            Atomics.wait(wait, 0, 0, Number(remaining) / 1e6);
            remaining = end - nowNs(id);
          }
        }
        const user = dv.getBigUint64(inOff, true);
        new Uint8Array(buf, outOff, 32).fill(0);
        dv.setBigUint64(outOff, user, true);
        dv.setUint32(countOff, 1, true);
        return 0;
      }
      if (tag === 1 || tag === 2) {
        const fd = dv.getUint32(inOff + 16, true);
        if ((tag === 1 && fd !== 0) || (tag === 2 && fd !== 1 && fd !== 2)) return 8;
        const user = dv.getBigUint64(inOff, true);
        new Uint8Array(buf, outOff, 32).fill(0);
        dv.setBigUint64(outOff, user, true);
        dv.setUint8(outOff + 10, tag);
        if (tag === 1) {
          const avail = Math.max(0, stdinBytes.length - inPos);
          dv.setBigUint64(outOff + 16, BigInt(avail), true);
          if (avail === 0) dv.setUint16(outOff + 24, 1, true);
        } else {
          dv.setBigUint64(outOff + 16, 65536n, true);
        }
        dv.setUint32(countOff, 1, true);
        return 0;
      }
      return 58;
    },
    random_get(p, n) {
      if (typeof globalThis.crypto?.getRandomValues !== 'function') return 52;
      const len = n >>> 0;
      for (let i = 0; i < len; i += 65536) {
        globalThis.crypto.getRandomValues(new Uint8Array(io.memory.buffer, (p >>> 0) + i, Math.min(65536, len - i)));
      }
      return 0;
    },
    proc_exit(code) { const e = new CjcSdkError('PROC_EXIT', 'Command exited'); e.exitCode = code; throw e; },
  };
  return { io, wasi, standaloneWasi };
}

/** Briefly wrap WebAssembly.instantiate so that the glue-owned instance's memory is visible to our WASI stdio. */
function hookInstantiate(io) {
  const W = globalThis.WebAssembly, orig = W.instantiate;
  W.instantiate = async function (source, imports) {
    const r = await orig.call(this, source, imports);
    const instance = r instanceof W.Instance ? r : r.instance;
    io.memory = instance.exports.memory ?? findMemory(imports) ?? io.memory;
    return r;
  };
  return () => { W.instantiate = orig; };
}

const errorInfo = e => ({
  name: e?.name ?? 'Error',
  message: String(e?.message ?? e),
  stack: typeof e?.stack === 'string' ? e.stack : undefined,
  kind: typeof WebAssembly !== 'undefined' && e instanceof WebAssembly.RuntimeError ? 'trap' : 'error',
});

function makeCjHost({ onStdout, onStderr }, io) {
  const dec = { 1: new TextDecoder('utf-8'), 2: new TextDecoder('utf-8') };
  const chunks = { 1: io.out, 2: io.err };
  const readUtf8 = (ptr, len, fd) => {
    if (!io.memory) throw new CjcSdkError('STDIO', 'cj host call before module memory was captured');
    const bytes = new Uint8Array(io.memory.buffer, ptr >>> 0, len >>> 0).slice();
    return fd ? dec[fd].decode(bytes, { stream: true }) : textDecoder.decode(bytes);
  };
  return {
    print(ptr, len, fd = 1) {
      const f = fd === 2 ? 2 : 1;
      const text = readUtf8(ptr, len, f);
      if (text) { chunks[f].push(text); (f === 1 ? onStdout : onStderr)?.(text); }
    },
    panic(ptr, len) {
      const msg = readUtf8(ptr, len, 0);
      throw new CjcSdkError('GUEST_PANIC', msg || 'Cangjie panic');
    },
  };
}

/**
 * Execute a compiled module.
 *   wasmBytes | wasmModule   the .wasm
 *   jsGlue | jsGlueModule    generated `.mjs` text (optional for Design A `"cj"` modules)
 *   mode                     'exe' (runs main, returns exit code) or 'dylib' (returns the @JSExport API)
 *   calls                    optional [{fn, args}] | [{ctor, args, then:[{method,args}]}] executed on a dylib
 * Returns { ok, stdout, stderr, exitCode, returnValue, results, exports, error, runMs }.
 */
export function runWasmProgram(opts) { return serialize(() => runWasmProgramNow(opts)); }

async function runWasmProgramNow({
  wasmBytes, wasmModule, jsGlue, jsGlueModule, mode, args = [], env = {}, stdin = '', imports = {},
  loadOptions = {}, calls = [], keepAlive = false, onStdout, onStderr,
} = {}) {
  const started = (globalThis.performance ?? Date).now();
  const result = { ok: false, stdout: '', stderr: '', exitCode: null, returnValue: undefined, results: [], exports: undefined, error: undefined, runMs: 0 };
  const { io, wasi, standaloneWasi } = makeStdio({ stdin, onStdout, onStderr });
  const cjHost = makeCjHost({ onStdout, onStderr }, io);
  let restore = () => {}, glue, api, disposeGlue;
  try {
    if (!wasmBytes && !wasmModule) throw new CjcSdkError('BAD_RUN', 'runWasmProgram needs wasmBytes or wasmModule');
    const module = wasmModule ?? await WebAssembly.compile(toBytes(wasmBytes));
    const needed = WebAssembly.Module.imports(module);
    const needsCj = needed.some(d => d.module === 'cj');
    const useStandalone = !jsGlue && !jsGlueModule;
    const merged = {
      ...imports,
      wasi_snapshot_preview1: { ...(imports.wasi_snapshot_preview1 ?? {}), ...(useStandalone ? standaloneWasi : wasi) },
      ...(needsCj ? { cj: { ...cjHost, ...(imports.cj ?? {}) } } : {}),
    };

    if (useStandalone) {
      // Direct instantiation path for standalone `"cj"` or WASI modules (no .mjs glue required).
      const instance = await WebAssembly.instantiate(module, merged);
      io.memory = instance.exports.memory ?? findMemory(merged);
      api = instance.exports;
      const runMode = mode ?? (typeof api.main === 'function' || typeof api._start === 'function' ? 'exe' : 'dylib');
      if (runMode === 'exe') {
        const entry = api.main ?? api._start;
        if (typeof entry !== 'function') throw new CjcSdkError('NO_ENTRY', 'Module exports neither main nor _start');
        try {
          const rv = entry();
          result.returnValue = rv;
          result.exitCode = typeof rv === 'bigint' ? Number(rv) : (typeof rv === 'number' ? rv : 0);
        } catch (e) {
          if (e?.code === 'PROC_EXIT') { result.exitCode = e.exitCode ?? 0; } else { throw e; }
        }
      } else {
        result.exitCode = 0;
      }
      for (const call of calls) result.results.push(await execCall(api, call));
      if (keepAlive) result.exports = api;
      result.ok = result.exitCode === 0;
      return result;
    }

    glue = jsGlueModule ?? await importFromSource(jsGlue);
    const runMode = mode ?? (typeof glue.run === 'function' ? 'exe' : 'dylib');
    disposeGlue = glue.dispose;
    const captureOut = text => { const s = String(text); io.out.push(s); onStdout?.(s); };
    const captureErr = text => { const s = String(text); io.err.push(s); onStderr?.(s); };
    const options = { ...loadOptions, module, args, env, imports: merged, stdout: captureOut, stderr: captureErr };
    restore = hookInstantiate(io);
    try {
      if (runMode === 'exe' && typeof glue.run === 'function') {
        const rv = await glue.run(options);
        result.returnValue = rv;
        result.exitCode = typeof rv === 'bigint' ? Number(rv) : (typeof rv === 'number' ? rv : 0);
      } else if (needsCj && typeof glue.load === 'function') {
        // Design A tiny glue signature: load(input: Module|BufferSource, options?: { stdout, stderr, imports })
        api = await glue.load(module, options);
        if (runMode === 'exe' && typeof (api.main ?? api._start) === 'function') {
          const rv = await (api.main ?? api._start)();
          result.returnValue = rv;
          result.exitCode = typeof rv === 'bigint' ? Number(rv) : (typeof rv === 'number' ? rv : 0);
        } else {
          result.exitCode = 0;
        }
      } else {
        api = await glue.load(options);
        result.exitCode = 0;
      }
    } finally { restore(); restore = () => {}; }
    if (api) {
      for (const call of calls) result.results.push(await execCall(api, call));
      if (keepAlive) result.exports = api;
    }
    result.ok = result.exitCode === 0;
  } catch (e) {
    result.error = errorInfo(e);
    result.ok = false;
  } finally {
    restore();
    result.stdout = io.out.join(''); result.stderr = io.err.join('');
    if (!keepAlive || !result.ok) { try { disposeGlue?.(); } catch { /* already closed */ } }
    result.runMs = (globalThis.performance ?? Date).now() - started;
  }
  return result;
}

async function execCall(api, call) {
  if (call.ctor) {
    const Cls = api[call.ctor];
    if (typeof Cls !== 'function') throw new CjcSdkError('NO_EXPORT', `@JSExport class '${call.ctor}' not found. Exports: ${Object.keys(api).join(', ')}`);
    const obj = new Cls(...(call.args ?? []));
    const inner = [];
    for (const step of call.then ?? []) inner.push(await obj[step.method](...(step.args ?? [])));
    obj.dispose?.();
    return inner;
  }
  const fn = api[call.fn];
  if (typeof fn !== 'function') throw new CjcSdkError('NO_EXPORT', `@JSExport function '${call.fn}' not found. Exports: ${Object.keys(api).join(', ')}`);
  return await fn(...(call.args ?? []));
}

// ---------------------------------------------------------------------------------------------
// Worker execution (hard timeout, UI thread stays responsive)
// ---------------------------------------------------------------------------------------------
const SDK_URL = import.meta.url;
const WORKER_SOURCE = `
import { runWasmProgram } from ${JSON.stringify('__SDK_URL__')};
const post = globalThis.postMessage?.bind(globalThis);
globalThis.onmessage = async ({ data }) => {
  const { options } = data;
  const res = await runWasmProgram({ ...options, onStdout: t => post({ type: 'stdout', text: t }), onStderr: t => post({ type: 'stderr', text: t }) });
  delete res.exports;
  post({ type: 'done', result: res });
};
`;

/**
 * Like runWasmProgram but inside a Worker. `timeoutMs` terminates runaway programs.
 * `workerFactory(source) -> {postMessage, terminate, onmessage, onerror}` can be injected (tests / Node).
 */
export function runWasmProgramInWorker({ timeoutMs = 10000, workerFactory, sdkUrl = SDK_URL, onStdout, onStderr, ...options }) {
  const source = WORKER_SOURCE.replace('__SDK_URL__', () => sdkUrl);
  const factory = workerFactory ?? (src => {
    if (typeof globalThis.Worker !== 'function') throw new CjcSdkError('NO_WORKER', 'Worker is unavailable in this host');
    const url = URL.createObjectURL(new Blob([src], { type: 'text/javascript' }));
    const w = new Worker(url, { type: 'module' });
    const t = w.terminate.bind(w);
    w.terminate = () => { URL.revokeObjectURL(url); return t(); };
    return w;
  });
  return new Promise(resolve => {
    const started = (globalThis.performance ?? Date).now();
    let worker, timer, settled = false;
    const finish = result => {
      if (settled) return; settled = true;
      clearTimeout(timer);
      try { worker?.terminate(); } catch { /* ignore */ }
      result.runMs ??= (globalThis.performance ?? Date).now() - started;
      resolve(result);
    };
    const fail = (name, message, partial = {}) => finish({ ok: false, stdout: '', stderr: '', exitCode: null, results: [], ...partial, error: { name, message, kind: 'error' } });
    const out = [], err = [];
    try { worker = factory(source); } catch (e) { return fail(e?.name ?? 'Error', String(e?.message ?? e)); }
    const onMessage = m => {
      const d = m?.data ?? m;
      if (d?.type === 'stdout') { out.push(d.text); onStdout?.(d.text); }
      else if (d?.type === 'stderr') { err.push(d.text); onStderr?.(d.text); }
      else if (d?.type === 'done') finish(d.result);
    };
    if (typeof worker.on === 'function') { worker.on('message', onMessage); worker.on('error', e => fail(e?.name ?? 'Error', String(e?.message ?? e), { stdout: out.join(''), stderr: err.join('') })); }
    else { worker.onmessage = onMessage; worker.onerror = e => fail('WorkerError', String(e?.message ?? e), { stdout: out.join(''), stderr: err.join('') }); }
    timer = setTimeout(() => fail('TimeoutError', `Program did not finish within ${timeoutMs} ms and was terminated`, { stdout: out.join(''), stderr: err.join('') }), timeoutMs);
    const { exports: _drop, ...clean } = options;
    worker.postMessage({ options: { ...clean, keepAlive: false } });
  });
}

// ---------------------------------------------------------------------------------------------
// The compiler
// ---------------------------------------------------------------------------------------------
const WASM_MAGIC = [0, 0x61, 0x73, 0x6d];
const isWasm = b => b?.length >= 8 && WASM_MAGIC.every((v, i) => b[i] === v);

/** Wrap whatever the loaded cjc-compiler glue exports into the ABI v1 object. */
export function adaptAbiV1(api) {
  for (const fn of ['version', 'compile', 'takeArtifact']) {
    if (typeof api?.[fn] !== 'function') throw new CjcSdkError('ABI_MISMATCH', `cjc-compiler does not export '${fn}' (ABI v${ABI_VERSION} required). Exports: ${Object.keys(api ?? {}).join(', ')}`);
  }
  return {
    version: () => api.version(),
    vfsWrite: (p, b) => api.vfsWrite?.(p, b),
    vfsRemove: p => api.vfsRemove?.(p),
    vfsList: p => api.vfsList?.(p),
    compile: req => api.compile(req),
    takeArtifact: n => api.takeArtifact(n),
    dispose: () => api.dispose?.(),
  };
}

/**
 * createCjcBrowserCompiler({
 *   wasmUrl,            URL of cjc-compiler.wasm            (or wasmBytes / wasmModule)
 *   glueUrl,            URL of cjc-compiler.mjs              (default: wasmUrl with .wasm -> .mjs)
 *   stdlibManifestUrl,  URL of stdlib-manifest.json          (optional; mounted at /sdk)
 *   flags,              default flags for user programs      ('all' | 'none' | [keys] | {key:bool})
 *   backend,            inject an ABI v1 backend instead of loading wasm (tests, native oracle)
 *   requireFlags,       throw CjcFeatureError at creation if the engine cannot run these flags
 *   loadOptions,        extra options for the compiler glue's load() (e.g. {initial: 1024})
 * })
 */
export async function createCjcBrowserCompiler(options = {}) {
  const g = options.globalThis ?? globalThis;
  const features = detectFeatures(g);
  if (!features.webAssembly) throw new CjcFeatureError([{ feature: 'webAssembly' }], 'WebAssembly is not available in this host');

  const defaultFlags = options.flags ?? 'all';
  if (options.requireFlags) {
    const need = resolveFlags(options.requireFlags, features);
    const missing = checkFlagSupport(need, features);
    if (missing.length) throw new CjcFeatureError(missing, 'This engine cannot run programs built with: ' + missing.map(m => `${m.flag} (${m.help})`).join('; '));
  }

  const vfs = options.vfs ?? new VirtualFileSystem();
  let raw, glueModule, loadMs = 0;
  const t0 = (g.performance ?? Date).now();
  if (options.backend) {
    raw = options.backend;
  } else {
    const fetchFn = options.fetch ?? g.fetch?.bind(g);
    let moduleInput = options.wasmModule ?? options.wasmBytes;
    if (!moduleInput) {
      if (!options.wasmUrl) throw new CjcSdkError('BAD_OPTION', 'createCjcBrowserCompiler needs wasmUrl, wasmBytes, wasmModule or backend');
      if (typeof fetchFn !== 'function') throw new CjcSdkError('NO_FETCH', 'fetch() is unavailable; pass options.fetch');
      // A Response lets the glue use WebAssembly.compileStreaming (it needs Content-Type: application/wasm).
      moduleInput = await fetchFn(options.wasmUrl);
      if (!moduleInput.ok) throw new CjcSdkError('COMPILER_FETCH', `Loading ${options.wasmUrl} failed: HTTP ${moduleInput.status}`);
    }
    const glueUrl = options.glueUrl ?? (options.wasmUrl ? new URL(options.wasmUrl.replace(/\.wasm(\?.*)?$/, '.mjs$1'), g.location?.href ?? 'http://localhost/').href : undefined);
    if (options.glueModule) glueModule = options.glueModule;
    else if (options.glueSource) glueModule = await importFromSource(options.glueSource, g);
    else if (glueUrl) {
      try { glueModule = await import(/* @vite-ignore */ /* webpackIgnore: true */ glueUrl); }
      catch (e) {
        if (typeof fetchFn === 'function' && /^https?:/i.test(glueUrl)) {
          const r = await fetchFn(glueUrl);
          if (!r.ok) throw new CjcSdkError('COMPILER_FETCH', `Loading ${glueUrl} failed: HTTP ${r.status}`);
          glueModule = await importFromSource(await r.text(), g);
        } else { throw e; }
      }
    }
    else throw new CjcSdkError('BAD_OPTION', 'glueUrl, glueSource or glueModule is required');
    if (typeof glueModule.load !== 'function') throw new CjcSdkError('ABI_MISMATCH', 'cjc-compiler glue does not export load()');
    try {
      raw = adaptAbiV1(await glueModule.load({ module: moduleInput, ...(options.loadOptions ?? {}) }));
    } catch (e) {
      if (e instanceof CjcSdkError) throw e;
      if (/JSPI|Suspending|promising/.test(String(e?.message))) throw new CjcFeatureError([{ feature: 'jspi', help: FEATURE_HELP.jspi }], `cjc-compiler.wasm needs WebAssembly JSPI: ${e.message}. ${FEATURE_HELP.jspi}`);
      throw new CjcSdkError('COMPILER_LOAD', `Cannot start cjc-compiler.wasm: ${e?.message ?? e}`, e);
    }
  }
  loadMs = (g.performance ?? Date).now() - t0;

  let compilerInfo = {};
  try { const v = raw.version(); compilerInfo = typeof v === 'string' ? JSON.parse(v) : v; } catch (e) { throw new CjcSdkError('COMPILER_LOAD', `version() failed: ${e?.message ?? e}`, e); }
  if (compilerInfo.abi !== ABI_VERSION) throw new CjcSdkError('ABI_MISMATCH', `cjc-compiler reports ABI ${compilerInfo.abi}, SDK speaks ${ABI_VERSION}`);

  // ---- optional Module 2: Emscripten LLVM 23 + lld (wasm-ld) backend (Design B-Split)
  let llvmBackend = options.llvmBackend ?? null;
  if (!llvmBackend && options.llvmBackendUrl) {
    const fetchFn = options.fetch ?? g.fetch?.bind(g);
    let mod;
    try { mod = await import(/* @vite-ignore */ /* webpackIgnore: true */ options.llvmBackendUrl); }
    catch (e) {
      if (typeof fetchFn === 'function' && /^https?:/i.test(options.llvmBackendUrl)) {
        const r = await fetchFn(options.llvmBackendUrl);
        if (!r.ok) throw new CjcSdkError('LLVM_BACKEND_FETCH', `Loading ${options.llvmBackendUrl} failed: HTTP ${r.status}`);
        mod = await importFromSource(await r.text(), g);
      } else { throw e; }
    }
    const init = mod.createLlvmWasmBackend ?? mod.default;
    if (typeof init === 'function' && (options.llvmWasmUrl || options.llvmBackendOptions || typeof mod.compileAndLink !== 'function')) {
      llvmBackend = await init({ wasmUrl: options.llvmWasmUrl, ...(options.llvmBackendOptions ?? {}) });
    } else if (typeof mod.compileAndLink === 'function') {
      llvmBackend = mod;
    } else {
      throw new CjcSdkError('ABI_MISMATCH', 'llvmBackendUrl module exports neither compileAndLink nor default factory');
    }
  }
  const defaultBackendMode = options.backendMode ?? (llvmBackend ? 'auto' : 'fast');

  // ---- std assets -> SDK VFS -> compiler VFS
  let assets = null;
  if (options.stdlibManifestUrl) {
    assets = await loadAssetManifest(vfs, options.stdlibManifestUrl, { fetch: options.fetch, onProgress: options.onAssetProgress, verify: options.verifyAssets ?? true });
  }
  if (options.stdlibArchivesManifestUrl) {
    await loadAssetManifest(vfs, options.stdlibArchivesManifestUrl, { fetch: options.fetch, onProgress: options.onAssetProgress, verify: options.verifyAssets ?? true });
  }
  async function syncVfs() {
    const { write, remove } = vfs.takeChanges();
    for (const p of remove) raw.vfsRemove?.(p);
    for (const p of write) raw.vfsWrite(p, vfs.readFile(p));
    return { written: write.length, removed: remove.length };
  }
  await syncVfs();

  let workFiles = [];
  function stageSources(files) {
    for (const p of workFiles) vfs.remove('/work/' + p);
    for (const f of files) vfs.writeFile('/work/' + f.path, f.content);
    workFiles = files.map(f => f.path);
  }

  function prepareFlags(flagSpec, policy) {
    const flags = resolveFlags(flagSpec ?? defaultFlags, features);
    const missing = checkFlagSupport(flags, features);
    const diagnostics = [];
    if (missing.length) {
      if (policy === 'error') return { flags, missing, diagnostics, fatal: true };
      for (const m of missing) {
        if (policy === 'drop') {
          flags[m.key] = false;
          diagnostics.push(sdkDiag('warning', 'SDK_FLAG_DROPPED', `${m.flag} was dropped: this engine lacks ${m.feature}. ${m.help}`));
        } else {
          diagnostics.push(sdkDiag('warning', 'SDK_FLAG_UNSUPPORTED', `${m.flag} is enabled but this engine cannot run the output (${m.feature}). ${m.help}`));
        }
      }
    }
    return { flags, missing, diagnostics, fatal: false };
  }

  async function compileImpl(src, opts = {}, flagPolicy = 'warn') {
    const started = (g.performance ?? Date).now();
    const fail = (code, message, extra = {}) => ({
      ok: false, wasmBytes: null, jsGlue: null, diagnostics: [...(extra.diagnostics ?? []), sdkDiag('error', code, message)],
      stats: { compileMs: (g.performance ?? Date).now() - started, backend: compilerInfo.name ?? 'cjc-compiler.wasm' }, outputType: extra.outputType ?? null,
    });
    let files;
    try { files = normalizeSources(src); } catch (e) { return fail(e.code ?? 'BAD_SOURCE', e.message); }
    const outputType = opts.outputType ?? inferOutputType(files);
    const backendMode = opts.backendMode ?? defaultBackendMode;
    const isFastWasmemit = String(compilerInfo.backend ?? '').includes('wasmemit') &&
      (backendMode === 'fast' || (!llvmBackend && backendMode === 'auto'));
    const optLevel = opts.optLevel ?? (isFastWasmemit ? 'O0' : 'O2');
    const prep = prepareFlags(opts.flags, opts.onUnsupportedFlag ?? flagPolicy);
    if (prep.fatal) return fail('FEATURE_UNAVAILABLE', 'Unsupported flags for this engine: ' + prep.missing.map(m => m.flag).join(', '), { outputType });
    let argv;
    try { argv = buildCjcArgs({ flags: prep.flags, optLevel, outputType, jsAssets: opts.jsAssets ?? [], extraArgs: opts.extraArgs ?? [] }); }
    catch (e) { return fail(e.code ?? 'BAD_OPTION', e.message, { diagnostics: prep.diagnostics, outputType }); }
    stageSources(files);
    await syncVfs();
    const request = {
      abi: ABI_VERSION, files, entry: opts.entry ?? null, outputType, optLevel, flags: prep.flags, args: argv,
      packageName: opts.packageName ?? null, jsAssets: opts.jsAssetFiles ?? [], backendMode, backend: backendMode === 'auto' ? (llvmBackend ? 'llvm' : 'fast') : backendMode,
    };
    let result;
    try {
      const out = await raw.compile(JSON.stringify(request));
      result = typeof out === 'string' ? JSON.parse(out) : out;
    } catch (e) { return fail('COMPILER_CRASH', `cjc-compiler.wasm failed: ${e?.message ?? e}`, { diagnostics: prep.diagnostics, outputType }); }
    const frontendElapsed = (g.performance ?? Date).now() - started;
    const diagnostics = [...prep.diagnostics, ...(result.diagnostics ?? []).map(normalizeDiagnostic)];
    const stats = {
      ...(result.stats ?? {}),
      frontendMs: result.stats?.frontendMs ?? frontendElapsed,
      compileMs: frontendElapsed,
      args: argv,
      flags: prep.flags,
      optLevel,
      outputType,
      backendMode,
      backend: compilerInfo.name ?? 'cjc-compiler.wasm',
    };
    if (!result.ok || diagnostics.some(d => d.severity === 'error')) {
      return { ok: false, wasmBytes: null, jsGlue: result.jsGlue ?? null, diagnostics, stats, outputType, flags: prep.flags };
    }
    let wasmBytes;
    const irFiles = Array.isArray(result.irFiles) && result.irFiles.length ? result.irFiles
      : (result.artifactKind === 'll' ? [{ name: 'main.ll', content: textDecoder.decode(toBytes(await raw.takeArtifact('ll'))) }] : null);
    if (irFiles) {
      if (!llvmBackend) {
        diagnostics.push(sdkDiag('error', 'SDK_NO_LLVM_BACKEND', 'Compiler emitted LLVM IR (.ll) but no llvm-wasm-backend was configured'));
        return { ok: false, wasmBytes: null, jsGlue: result.jsGlue ?? null, diagnostics, stats, outputType, flags: prep.flags };
      }
      const archiveFiles = vfs.list('/sdk')
        .filter(p => p.endsWith('.a') || p.endsWith('.o'))
        .map(p => ({ path: p, bytes: vfs.readFile(p) }));
      const tLlvm = (g.performance ?? Date).now();
      let linkRes;
      try {
        linkRes = await llvmBackend.compileAndLink({
          irFiles,
          optLevel,
          wasmFeatures: flagsToLlvmFeatures(prep.flags),
          ldArgs: result.ldArgs ?? [],
          archiveFiles,
        });
      } catch (e) {
        diagnostics.push(sdkDiag('error', 'LLVM_BACKEND_ERROR', `llvm-wasm-backend crashed: ${e?.message ?? e}`));
        return { ok: false, wasmBytes: null, jsGlue: result.jsGlue ?? null, diagnostics, stats, outputType, flags: prep.flags };
      }
      stats.llvmMs = (g.performance ?? Date).now() - tLlvm;
      stats.compileMs = (g.performance ?? Date).now() - started;
      stats.pipeline = 'cjc-frontend+llvm-wasm';
      if (linkRes?.stats) stats.llvmStats = linkRes.stats;
      if (!linkRes?.ok || !linkRes.wasmBytes) {
        diagnostics.push(sdkDiag('error', 'LLVM_BACKEND_ERROR', linkRes?.stderr || 'llvm-wasm-backend failed to produce .wasm'));
        return { ok: false, wasmBytes: null, jsGlue: result.jsGlue ?? null, diagnostics, stats, outputType, flags: prep.flags };
      }
      wasmBytes = toBytes(linkRes.wasmBytes).slice();
    } else {
      stats.pipeline = 'single-wasm';
      wasmBytes = toBytes(await raw.takeArtifact('wasm')).slice();
    }
    if (!isWasm(wasmBytes)) diagnostics.push(sdkDiag('error', 'SDK_INVALID_WASM', 'Compiler returned bytes without a \\0asm header'));
    else if (!WebAssembly.validate(wasmBytes)) diagnostics.push(sdkDiag('error', 'SDK_INVALID_WASM', 'WebAssembly.validate() rejected the compiled module (engine lacks a feature the module uses?)'));
    let jsGlue = result.jsGlue ?? null;
    if (jsGlue == null && raw.takeArtifact) { try { const m = await raw.takeArtifact('mjs'); if (m?.length) jsGlue = textDecoder.decode(toBytes(m)); } catch { /* optional */ } }
    stats.wasmSize = wasmBytes.byteLength; stats.glueSize = jsGlue ? textEncoder.encode(jsGlue).byteLength : 0;
    stats.sha256 = await sha256Hex(wasmBytes, g);
    const ok = !diagnostics.some(d => d.severity === 'error');
    return { ok, wasmBytes: ok ? wasmBytes : null, jsGlue, diagnostics, stats, outputType, flags: prep.flags };
  }

  const compiler = {
    abi: ABI_VERSION,
    info: compilerInfo,
    features,
    vfs,
    assets,
    loadMs,
    defaultFlags,
    syncVfs,
    vfsList: (prefix = '/') => raw.vfsList?.(prefix) ?? null,
    /** Engine capability report + what the loaded compiler was built with. */
    describe() {
      const resolved = resolveFlags(defaultFlags, features);
      return {
        sdk: SDK_VERSION, abi: ABI_VERSION, compiler: compilerInfo, engine: features,
        defaultFlags: resolved, unsupportedByEngine: checkFlagSupport(resolved, features),
        stdlibFiles: vfs.list('/sdk').length,
        hasLlvmBackend: !!llvmBackend,
        backendMode: defaultBackendMode,
      };
    },
    buildArgs(opts = {}) {
      const flags = resolveFlags(opts.flags ?? defaultFlags, features);
      return buildCjcArgs({ flags, optLevel: opts.optLevel, outputType: opts.outputType, jsAssets: opts.jsAssets, extraArgs: opts.extraArgs });
    },
    /** Compile sources -> { ok, wasmBytes, jsGlue, diagnostics, stats }. */
    compile: (src, opts) => compileImpl(src, opts, 'warn'),
    /**
     * Compile and run in this page (or a Worker when `worker: true`).
     * opts: all compile options plus args, env, stdin, calls, imports, keepAlive, timeoutMs, worker, onStdout, onStderr.
     * Unsupported flags are dropped (with a warning diagnostic) unless `onUnsupportedFlag: 'error'`.
     */
    async compileAndRun(src, opts = {}) {
      const c = await compileImpl(src, opts, 'drop');
      if (!c.ok) return { ...c, run: null, stdout: '', stderr: '', exitCode: null, results: [], exports: undefined };
      if (!c.jsGlue) {
        const modObj = await WebAssembly.compile(c.wasmBytes);
        const exps = WebAssembly.Module.exports(modObj);
        const hasStandaloneEntry = exps.some(e => e.kind === 'function' && (e.name === 'main' || e.name === '_start')) ||
          (c.outputType === 'dylib' && exps.some(e => e.kind === 'function'));
        if (!hasStandaloneEntry) {
          c.diagnostics.push(sdkDiag('error', 'SDK_NO_GLUE', 'Compiler returned no JS glue (.mjs) and module has no standalone entry point'));
          return { ...c, ok: false, run: null, stdout: '', stderr: '', exitCode: null, results: [] };
        }
      }
      const runOpts = {
        wasmBytes: c.wasmBytes, jsGlue: c.jsGlue, mode: c.outputType, args: opts.args ?? [], env: opts.env ?? {}, stdin: opts.stdin ?? '',
        imports: opts.imports ?? {}, loadOptions: opts.loadOptions ?? {}, calls: opts.calls ?? [], keepAlive: !!opts.keepAlive,
        onStdout: opts.onStdout, onStderr: opts.onStderr,
      };
      const run = opts.worker
        ? await runWasmProgramInWorker({ ...runOpts, timeoutMs: opts.timeoutMs, workerFactory: opts.workerFactory, sdkUrl: opts.sdkUrl })
        : await runWasmProgram(runOpts);
      if (run.error) c.diagnostics.push(sdkDiag('error', run.error.kind === 'trap' ? 'RUNTIME_TRAP' : 'RUNTIME_ERROR', `${run.error.name}: ${run.error.message}`));
      return { ...c, ok: c.ok && run.ok, run, stdout: run.stdout, stderr: run.stderr, exitCode: run.exitCode, results: run.results, exports: run.exports };
    },
    dispose() { raw.dispose?.(); llvmBackend?.dispose?.(); try { glueModule?.dispose?.(); } catch { /* ignore */ } },
  };
  return compiler;
}

export default createCjcBrowserCompiler;
