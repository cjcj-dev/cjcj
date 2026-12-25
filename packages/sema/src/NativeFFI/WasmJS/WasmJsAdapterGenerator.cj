package cjcj::sema.NativeFFI.WasmJS

import std.collection.*

private let jsAdapterRuntime = """
const api = Object.create(null);
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', {ignoreBOM: true});
const browserWorker = typeof WorkerGlobalScope === 'function' && globalThis instanceof WorkerGlobalScope;
const node = !browserWorker && typeof document === 'undefined' &&
  globalThis.process?.release?.name === 'node' && !!globalThis.process.versions?.node;
const browserMain = !node && !browserWorker;
// Keep host-only modules out of browser bundlers' dependency graphs.
const hostImport = spec => import(/* webpackIgnore: true */ /* @vite-ignore */ spec);
const nowNs = id => id === 0 ? BigInt(Date.now())*1000000n :
  BigInt(Math.floor((globalThis.performance?.now() ?? Date.now())*1e6));
let phase = 'new', startup, wasm, moduleObject, memory, exitCode = 0, depth = 0;
let hostTag, shared, workers, mainThread = true;
const pending = new Set(), owned = new Set(), wrappers = new Map();
let pointers = new WeakMap(), wrapped = new WeakMap(), hostIdentities = new WeakMap();
const allocations = new Map();
const functions = new Map(), futureListeners = new Map();
const slots = [], vacant = [];
const finalizer = typeof FinalizationRegistry === 'function'
  ? new FinalizationRegistry(key => { if (phase === 'ready') releaseWrapper(key); }) : null;
const outer = t => t.split('<', 1)[0];
const inner = t => t.slice(t.indexOf('<') + 1, -1);
const isAsync = f => f.suspends || ['Future', 'JSPromise'].includes(outer(f.result));
const members = name => ops.filter(f => f.owner === name && !['import','callback'].includes(f.op));
function check(ok, message) { if (!ok) throw new TypeError(message); }
function bounds(ok, message) { if (!ok) throw new RangeError(message); }
function ready() { if (phase !== 'ready') throw new Error('Cangjie instance is ' + phase); }
function exact(name) {
  const f = wasm?.[name];
  if (typeof f !== 'function') throw new WebAssembly.LinkError('Missing Wasm function ' + name);
  return f;
}
function close(error) {
  for (const reject of pending) reject(error);
  pending.clear(); futureListeners.clear();
  workers?.stop();
  slots.length = vacant.length = 0;
  pointers = new WeakMap(); wrapped = new WeakMap(); hostIdentities = new WeakMap();
  wrappers.clear(); owned.clear(); allocations.clear(); transports.clear(); functions.clear();
  wasm = memory = moduleObject = shared = hostTag = workers = undefined;
}
function mapped(error) {
  if (error instanceof WebAssembly.RuntimeError) { phase = 'failed'; close(error); }
  if (typeof WebAssembly.Exception === 'function' && error instanceof WebAssembly.Exception) {
    if (hostTag && error.is(hostTag)) {
      const id = error.getArg(hostTag, 0), cause = lookup(id, 'error');
      drop(id);
      return cause;
    }
    if (wasm?.cjw_exception_tag && error.is(wasm.cjw_exception_tag)) {
      const handle = error.getArg(wasm.cjw_exception_tag, 0);
      const detail = lift('String', exact('cjw_exception_message')(handle));
      return new Error(detail, {cause: error});
    }
  }
  return error;
}
function guestAction(action) {
  ++depth;
  try { return action(); } catch (e) { throw mapped(e); } finally { --depth; }
}
function marshall(error, operation) {
  if (error instanceof WebAssembly.RuntimeError ||
      (typeof WebAssembly.Exception === 'function' && error instanceof WebAssembly.Exception)) throw error;
  const failure = new Error('Host import ' + operation + ': ' + (error?.message ?? error), {cause: error});
  if (hostTag) throw new WebAssembly.Exception(hostTag, [hold(failure, 'error')]);
  throw failure;
}
// The low 20 bits encode slot+1. Retire a slot when its last generation has been used.
function hold(value, type) {
  const object = value !== null && (typeof value === 'object' || typeof value === 'function');
  const ids = object && (hostIdentities.get(value) ?? new Map());
  if (ids && ids.has(type)) {
    const id = ids.get(type); ++slot(id).refs; return id;
  }
  const index = vacant.pop() ?? slots.length;
  bounds(index < 0xfffff, 'Host handle table exhausted');
  const generation = slots[index]?.generation ?? 1;
  slots[index] = {generation, type, value, refs: 1};
  const token = ((generation << 20) | (index + 1)) >>> 0;
  if (ids) { ids.set(type,token); hostIdentities.set(value,ids); }
  return token;
}
function slot(token) {
  const index = (token & 0xfffff) - 1, s = slots[index];
  check(s && s.refs && s.generation === token >>> 20, 'Released or invalid host handle');
  return s;
}
function lookup(token, type) {
  const s = slot(token);
  check(s.type === type, 'Host handle kind mismatch: expected ' + type);
  return s.value;
}
function drop(token) {
  const s = slot(token);
  if (--s.refs === 0) {
    hostIdentities.get(s.value)?.delete(s.type);
    s.value = undefined;
    if (s.generation < 4095) { s.generation++; vacant.push((token & 0xfffff) - 1); }
  }
}
function region(p, n) {
  bounds(memory && Number.isSafeInteger(p) && p >= 0 && Number.isSafeInteger(n) &&
    n >= 0 && p + n <= memory.buffer.byteLength, 'Range outside Wasm memory');
  return new DataView(memory.buffer, p, n);
}
function small(n) {
  bounds(n <= 0xffffffffn, 'Transport length exceeds wasm32');
  return Number(n);
}
function alloc(n, clean) {
  bounds(Number.isSafeInteger(n) && n >= 0 && n <= 0xffffffff, 'Invalid allocation size');
  const p = exact('malloc')(Math.max(n, 1)) >>> 0;
  bounds(p !== 0, 'Guest allocation failed');
  clean.push(() => exact('free')(p));
  region(p, n);
  return p;
}
function bytesInput(v) {
  check(v instanceof Uint8Array || v instanceof ArrayBuffer, 'Expected Uint8Array or ArrayBuffer');
  return v instanceof Uint8Array ? v : new Uint8Array(v);
}
function writeBytes(t, v, clean, copied) {
  // Snapshot before malloc can grow memory and detach a supplied subview.
  const bytes = t === 'String' ? encoder.encode(v) : bytesInput(v).slice();
  const raw = alloc(16 + bytes.length, clean);
  const d = alloc(t === 'String' ? 12 : 24, clean);
  const info = wasm.cjw_byte_array_typeinfo;
  check(copied || info !== undefined, 'Missing backing-array type information cjw_byte_array_typeinfo');
  const typeInfo = (typeof info === 'function' ? info() : Number(info)) >>> 0;
  bounds(copied || typeInfo !== 0,'Invalid backing-array type information');
  const a = region(raw, 16), h = region(d, t === 'String' ? 12 : 24);
  a.setUint32(0, typeInfo, true);
  a.setUint32(4, 0, true); a.setBigUint64(8, BigInt(bytes.length), true);
  new Uint8Array(memory.buffer, raw + 16, bytes.length).set(bytes);
  h.setUint32(0, raw, true); h.setUint32(4, 0, true);
  if (t === 'String') h.setUint32(8, bytes.length, true);
  else { h.setBigUint64(8, 0n, true); h.setBigUint64(16, BigInt(bytes.length), true); }
  return d;
}
function readBytes(t, p) {
  bounds((p >>> 0) !== 0,'Null transport descriptor');
  const str = t === 'String', h = region(p >>> 0, str ? 12 : 24);
  const raw = h.getUint32(0, true);
  bounds(raw !== 0,'Null backing array');
  const total = small(region(raw, 16).getBigUint64(8, true));
  region(raw + 16, total);
  const start = str ? h.getUint32(4, true) : small(h.getBigUint64(8, true));
  const len = str ? h.getUint32(8, true) : small(h.getBigUint64(16, true));
  bounds(start + len <= total, 'Invalid backing array slice');
  const bytes = new Uint8Array(memory.buffer, raw + 16 + start, len).slice();
  return str ? decoder.decode(bytes) : bytes;
}
function checkedNumber(t, value) {
  check(typeof value === 'number', 'Expected number for ' + t);
  if (t === 'Float64') return value;
  if (t === 'Float32') return Math.fround(value);
  const unsigned = t === 'Byte' || t.startsWith('U'), bits = t === 'Byte' ? 8 : Number(t.match(/[0-9]+/)[0]);
  bounds(Number.isInteger(value) && value >= (unsigned ? 0 : -(2 ** (bits-1))) &&
    value < 2 ** (unsigned ? bits : bits-1), 'Value outside ' + t);
  return value;
}
function pointer(offset) {
  offset >>>= 0;
  const p = Object.freeze({offset});
  for (const [base,allocation] of allocations) {
    if (offset >= base && offset < base + Math.max(1,allocation.length)) {
      pointers.set(p,allocation); return p;
    }
  }
  pointers.set(p,{live:true}); return p;
}
function pointerOffset(p) {
  check(pointers.get(p)?.live, 'Released pointer or pointer from another instance'); return p.offset;
}
function releaseWrapper(key) {
  const root = wrappers.get(key);
  if (!root) return;
  wrappers.delete(key); finalizer?.unregister(root);
  if (wasm) guestAction(() => exact(root.release)(root.token));
}
function guestWrapper(t, token) {
  token >>>= 0;
  const r = types.get(t);
  // Stable-token thunks transfer one root per canonical wrapper. Runtimes returning
  // a fresh root per crossing supply the stable identity thunk and balance each root.
  const independentRoot = r[0] === 'export-class' && r.length === 6;
  const identity = independentRoot ? exact(r[5])(token) : token;
  const key = t + ':' + identity, old = wrappers.get(key), existing = old?.ref.deref();
  if (existing) { if (independentRoot) exact(r[4])(token); return existing; }
  if (old && independentRoot) releaseWrapper(key);
  const callback = r[0] === 'callback';
  const obj = callback ? (...args) => {
    ready(); const f = ops.find(f => f.op === 'callback' && f.owner === t);
    return invoke(f, args, [wrapperToken(t, obj)], r[2]);
  } : Object.create(api[t].prototype);
  const root = {token, release: callback ? r[3] : r[4], ref: typeof WeakRef === 'function' ? new WeakRef(obj) : {deref: () => obj}};
  if (old) finalizer?.unregister(old);
  wrappers.set(key, root); wrapped.set(obj, {t, key});
  finalizer?.register(obj, key, root);
  if (callback) Object.defineProperty(obj, 'release', {value: () => { if (wrappers.get(key) === root) releaseWrapper(key); }});
  return obj;
}
function wrapperToken(t, obj) {
  const item = wrapped.get(obj), root = wrappers.get(item?.key);
  check(item?.t === t && root?.ref.deref() === obj, 'Invalid or released ' + t + ' wrapper');
  return root.token;
}
function kind(t, v) {
  switch (outer(t)) {
    case 'Unit': return v === undefined;
    case 'Bool': return typeof v === 'boolean';
    case 'Int64': case 'UInt64': return typeof v === 'bigint';
    case 'String': return typeof v === 'string';
    case 'Option': return v == null || kind(inner(t), v);
    case 'Array': return v instanceof ArrayBuffer || v instanceof Uint8Array;
    case 'JSArray': return Array.isArray(v);
    case 'CPointer': return pointers.has(v);
    case 'JSValue': return true;
    case 'JSPromise': return v instanceof Promise;
    case 'JSObject': return v !== null && (typeof v === 'object' || typeof v === 'function');
  }
  const desc = types.get(t);
  if (!desc) return typeof v === 'number';
  if (desc[0] === 'export-class') return wrapped.get(v)?.t === t;
  if (desc[0] === 'callback') return typeof v === 'function';
  return v !== null && (typeof v === 'object' || typeof v === 'function');
}
function optionField(t) {
  if (t === 'Int64' || t === 'UInt64') return 'BigInt64';
  return t === 'Float64' || t === 'Float32' ? t : 'Int32';
}
// An option descriptor is a presence byte and an aligned lowered value at +8.
// Each level has its own presence tag, including Some(0).
function lower(t, v, clean, copied = false) {
  check(kind(t,v), 'Expected ' + t);
  const base = outer(t);
  switch (base) {
    case 'Unit': return undefined;
    case 'Bool': return +v;
    case 'Int64': case 'UInt64': {
      const bits = base === 'Int64' ? BigInt.asIntN : BigInt.asUintN;
      bounds(bits(64,v) === v, 'Value outside ' + t); return v;
    }
    case 'String': case 'Array': return writeBytes(t,v,clean,copied);
    case 'Option': {
      const p = alloc(16,clean), arg = inner(t);
      region(p,16).setUint8(0, v == null ? 0 : 1);
      if (v != null) {
        const value = lower(arg,v,clean,copied);
        region(p,16)['set' + optionField(arg)](8,value,true);
      }
      return p;
    }
    case 'CPointer': return pointerOffset(v);
  }
  const desc = types.get(t);
  if (desc?.[0] === 'export-class') return wrapperToken(t,v);
  if (desc?.[0] === 'export-struct') {
    // The construction thunk lifts all borrowed fields before returning its managed value.
    const fields = [];
    try {
      const values = members(t).map(f => {
        check(f.name in v, 'Missing field ' + t + '.' + f.name);
        return lower(f.result,v[f.name],fields,copiedTransports.has(desc[4]));
      });
      const token = exact(desc[4])(...values);
      if (desc[5]) clean.push(() => exact(desc[5])(token));
      return token;
    } finally { unwind(fields); }
  }
  if (desc?.[0] === 'export-interface') {
    for (const f of members(t)) {
      check(f.name in v && (f.op !== 'method' || typeof v[f.name] === 'function'), 'Missing ' + t + '.' + f.name);
    }
  }
  if (desc || ['JSObject','JSValue','JSArray','JSPromise'].includes(base)) {
    const id = hold(v,t); clean.push(() => drop(id)); return id;
  }
  return checkedNumber(t,v);
}
function lift(t, v) {
  switch (outer(t)) {
    case 'Unit': return undefined;
    case 'Bool': check(v === 0 || v === 1, 'Invalid guest Bool'); return !!v;
    case 'UInt64': return BigInt.asUintN(64,v);
    case 'Int64': return BigInt.asIntN(64,v);
    case 'Int8': return (v << 24) >> 24;
    case 'Int16': return (v << 16) >> 16;
    case 'UInt8': case 'Byte': return v & 255;
    case 'UInt16': return v & 65535;
    case 'UInt32': return v >>> 0;
    case 'String': case 'Array': return readBytes(t,v);
    case 'CPointer': return pointer(v);
    case 'Option': {
      const d = region(v >>> 0,16), present = d.getUint8(0), arg = inner(t);
      check(present <= 1, 'Invalid Option presence tag');
      return present ? lift(arg,d['get' + optionField(arg)](8,true)) : null;
    }
    case 'JSArray': case 'JSValue': case 'JSObject': return lookup(v,t);
    case 'JSPromise': return lookup(v,t).then(value => validateValue(inner(t),value));
    case 'Future': return observeFuture(v,inner(t));
  }
  const r = types.get(t);
  if (!r) return v;
  if (r[0] === 'export-interface') return lookup(v,t);
  if (r[0] === 'export-struct') {
    try { return Object.fromEntries(members(t).map(f => [f.name,exportResult(f.symbol,f.result,exact(f.symbol)(v))])); }
    finally { if (r[5]) exact(r[5])(v); }
  }
  return guestWrapper(t,v);
}
function validateValue(t,v) {
  check(phase === 'ready' || phase === 'starting','Instance closed before promise settlement');
  check(kind(t,v),'Expected ' + t);
  if (t === 'Float32') return Math.fround(v);
  if (outer(t) === 'Array') return bytesInput(v).slice();
  if (outer(t) === 'Option') return v == null ? null : validateValue(inner(t),v);
  const desc = types.get(t);
  if (desc?.[0] === 'export-struct') {
    return Object.fromEntries(members(t).map(f => {
      check(f.name in v,'Missing field ' + f.name); return [f.name,validateValue(f.result,v[f.name])];
    }));
  }
  const clean = [];
  try { lower(t,v,clean); return v; } finally { unwind(clean); }
}
function unwind(clean) {
  while (clean.length && wasm) clean.pop()();
}
function observe(p) {
  return new Promise((resolve,reject) => {
    pending.add(reject);
    Promise.resolve(p).then(v => { pending.delete(reject); resolve(v); }, e => { pending.delete(reject); reject(e); });
  });
}
function freeTransport(t,p) {
  if (t === 'JSObject') { drop(p); return; }
  if (!['Option','String','Array'].includes(outer(t))) return;
  try {
    if (outer(t) === 'Option' && region(p >>> 0,16).getUint8(0))
      freeTransport(inner(t),region(p >>> 0,16).getUint32(8,true));
  } finally { exact('free')(p); }
}
function exportResult(symbol,t,v) {
  if (outer(t) === 'Future' && futureResults.has(symbol)) return pollFuture(futureResults.get(symbol),v,inner(t));
  try { return lift(t,v); }
  finally { if (copiedTransports.has(symbol)) freeTransport(t,v); }
}
async function resumeExport(raw,symbol,result,clean) {
  try {
    const value = await raw;
    ready();
    // Lift the handle before releasing borrowed arguments. The Future owns its own lifetime.
    return exportResult(symbol,result,value);
  } catch (e) { throw mapped(e); }
  finally { unwind(clean); }
}
function invoke(f, args, prefix = [], symbol = f.symbol) {
  ready(); check(args.length === f.args.length, 'Incorrect arity for ' + f.name);
  const clean = [];
  let suspended = false;
  ++depth;
  try {
    const values = args.map((v,i) => lower(f.args[i],v,clean,copiedTransports.has(symbol)));
    if (f.suspends) {
      const raw = functions.get(symbol)(...prefix,...values);
      suspended = true;
      return observe(resumeExport(raw,symbol,f.result,clean));
    }
    const value = exportResult(symbol,f.result,exact(symbol)(...prefix,...values));
    return isAsync(f) ? observe(value) : value;
  } catch (e) { throw mapped(e); }
  finally { --depth; if (!suspended) unwind(clean); }
}
function dispatch(fs,args,prefix = []) {
  const f = fs.find(f => f.args.length === args.length && f.args.every((t,i) => kind(t,args[i])));
  if (!f) {
    const err = new TypeError('No matching signature for ' + (fs[0]?.name ?? 'constructor'));
    if (fs.length && fs.every(isAsync)) return Promise.reject(err);
    throw err;
  }
  if (isAsync(f)) { try { return Promise.resolve(invoke(f,args,prefix)); } catch (e) { return Promise.reject(e); } }
  return invoke(f,args,prefix);
}
function expose() {
  for (const f of ops.filter(f => f.op === 'func')) {
    if (!Object.hasOwn(api,f.name)) {
      const group = ops.filter(g => g.op === 'func' && g.name === f.name);
      api[f.name] = (...args) => dispatch(group,args);
    }
  }
  for (const [name,r] of types) {
    if (r[0] === 'export-interface' || r[0] === 'export-struct') {
      api[name] = value => { ready(); return validateValue(name,value); };
      continue;
    }
    if (r[0] !== 'export-class') continue;
    const fs = members(name);
    const cls = class {
      constructor(...args) { ready(); return dispatch(fs.filter(f => f.op === 'ctor'),args); }
      dispose() { this.release(); }
      release() {
        if (phase === 'disposed' || phase === 'failed') return;
        const item = wrapped.get(this);
        check(item?.t === name, 'Invalid ' + name + ' receiver');
        if (wrappers.get(item.key)?.ref.deref() === this) releaseWrapper(item.key);
      }
    };
    for (const f of fs) {
      if (f.op === 'static-method') {
        if (!Object.hasOwn(cls,f.name)) Object.defineProperty(cls,f.name,{value:(...args) =>
          dispatch(fs.filter(g => g.op === 'static-method' && g.name === f.name),args)});
        continue;
      }
      if (f.op === 'ctor' || Object.hasOwn(cls.prototype,f.name)) continue;
      const group = fs.filter(g => g.name === f.name);
      const getter = group.find(g => g.op === 'get'), setter = group.find(g => g.op === 'set');
      Object.defineProperty(cls.prototype,f.name, f.op === 'method' ? {
        value: function(...args) { return dispatch(group,args,[wrapperToken(name,this)]); }
      } : {
        get: function() { return invoke(getter,[],[wrapperToken(name,this)]); },
        set: setter && function(v) { invoke(setter,[v],[wrapperToken(name,this)]); }
      });
    }
    api[name] = cls;
  }
}
export function getWasmMemory() { ready(); return memory; }
export function byteView(p,n,writable = true) {
  ready(); const start = pointerOffset(p), allocation = pointers.get(p);
  if (allocation.end !== undefined) bounds(start + n <= allocation.end,'Range exceeds owned allocation');
  region(start,n);
  return {pointer:p, bytes() {
    ready(); const offset = pointerOffset(p); region(offset,n);
    const v = new Uint8Array(memory.buffer,offset,n); return writable ? v : v.slice();
  }};
}
export function allocateByteView(n) {
  ready(); const clean = [], off = alloc(n,clean);
  const allocation = {live:true,length:n,end:off+n};
  allocations.set(off,allocation);
  const release = () => {
    if (!owned.delete(release)) return;
    allocation.live = false; allocations.delete(off); unwind(clean);
  };
  owned.add(release);
  return Object.assign(byteView(pointer(off),n),{release});
}
export function dispose() {
  if (phase === 'disposed') return;
  if (phase === 'starting' || depth) throw new Error('Cannot dispose during a guest activation');
  const live = phase === 'ready';
  phase = 'disposed';
  try {
    if (live) {
      workers?.stop();
      for (const listener of futureListeners.values()) listener.cancel();
      for (const fn of owned) fn();
      for (const key of wrappers.keys()) releaseWrapper(key);
      wasm.cjw_dispose?.();
    }
  } finally { close(new Error('Cangjie instance disposed')); }
}
expose();
Object.assign(api,{dispose,getWasmMemory,byteView,allocateByteView});
if (Symbol.dispose) Object.defineProperty(api,Symbol.dispose,{value:dispose});
Object.freeze(api);
"""

private let jsAdapterImports = """
// Result transport from an import remains owned by the binding until the generated
// guest stub has copied it and calls cjw_import_release(pointer). Reference results
// instead transfer one host-table reference, released via cjw_host_release.
const transports = new Map();
function importedResult(t,v,copied = false) {
  const clean = [];
  try {
    const raw = lower(t,v,clean,copied);
    if (clean.length && (['Option','Array','String'].includes(outer(t)) || types.get(t)?.[0] === 'export-struct')) {
      const release = () => { transports.delete(raw); owned.delete(release); unwind(clean); };
      transports.set(raw,release); owned.add(release);
    }
    return raw;
  } catch (e) { unwind(clean); throw e; }
}
function hostBinding(f,call,receiverType) {
  const convert = (...raw) => {
    const receiver = receiverType && lookup(raw.shift(),receiverType);
    const values = raw.map((v,i) => lift(f.args[i],v));
    const result = receiverType ? call(receiver,...values) : call(...values);
    if (f.suspends) {
      return Promise.resolve(result).then(v => {
        check(wasm,'Instance closed during suspended import'); return importedResult(f.result,v,copiedTransports.has(f.symbol));
      }).catch(e => marshall(e,f.symbol));
    }
    if (result && typeof result.then === 'function' && outer(f.result) !== 'JSPromise')
      throw new TypeError('Unexpected Promise from synchronous import ' + f.symbol);
    return f.result === 'Unit' ? undefined : importedResult(f.result,result,copiedTransports.has(f.symbol));
  };
  const fn = (...raw) => {
    ++depth;
    try { return convert(...raw); } catch (e) { marshall(e,f.symbol); } finally { --depth; }
  };
  return f.suspends ? new WebAssembly.Suspending(fn) : fn;
}

let listenerId = 0, turnScheduled = false;
function scheduleTurn() {
  if (turnScheduled || !wasm) return;
  turnScheduled = true;
  setTimeout(() => {
    turnScheduled = false;
    if (phase !== 'ready') return;
    try { if (guestAction(() => exact('cjw_sched_drain_one')())) scheduleTurn(); }
    catch (e) { phase = 'failed'; close(e); }
  },0);
}
function pollFuture(row,token,type) {
  const id = ++listenerId;
  return new Promise((resolve,reject) => {
    let timer;
    const cancel = () => {
      clearTimeout(timer);
      if (futureListeners.delete(id) && wasm) exact(row[4])(token);
    };
    const poll = () => {
      try {
        guestAction(() => exact('cjw_sched_drain_one')());
        if (!guestAction(() => exact(row[2])(token))) { timer = setTimeout(step,0); return; }
        resolve(guestAction(() => exportResult(row[3],type,exact(row[3])(token))));
      } catch (e) { reject(e); }
      finally { if (timer === undefined) cancel(); }
    };
    futureListeners.set(id,{cancel});
    const step = () => { timer = undefined; poll(); };
    timer = setTimeout(step,0);
  });
}
function observeFuture(token,type) {
  const id = ++listenerId;
  return new Promise((resolve,reject) => {
    const cancel = () => {
      if (futureListeners.delete(id)) exact('cjw_future_unsubscribe')(token,id);
    };
    futureListeners.set(id,{cancel, complete(failed,value) {
      try {
        if (failed) reject(lookup(value,'JSValue')); else resolve(lift(type,value));
      } catch (e) { reject(e); } finally { cancel(); }
    }});
    try { exact('cjw_future_subscribe')(token,id); scheduleTurn(); }
    catch (e) { futureListeners.delete(id); reject(mapped(e)); }
  });
}
function invocationImports(options) {
  const args = options.args ?? [], env = options.env ?? {};
  const strings = values => values.map(x => encoder.encode(String(x) + String.fromCharCode(0)));
  const argv = strings(args), environ = strings(Object.entries(env).map(([k,v]) => k + '=' + v));
  function sizes(items,count,size) {
    region(count >>> 0,4).setUint32(0,items.length,true);
    region(size >>> 0,4).setUint32(0,items.reduce((n,b) => n+b.length,0),true); return 0;
  }
  function write(items,table,ptr) {
    ptr >>>= 0;
    const view = region(table >>> 0,4*items.length);
    items.forEach((b,i) => {
      region(ptr,b.length); new Uint8Array(memory.buffer,ptr,b.length).set(b);
      view.setUint32(4*i,ptr,true); ptr += b.length;
    }); return 0;
  }
  const sharedBytes = bytes => typeof SharedArrayBuffer !== 'undefined' && bytes.buffer instanceof SharedArrayBuffer;
  return {
    fd_close(fd) { return fd >= 0 && fd <= 2 ? 0 : 8; },
    fd_fdstat_get(fd,out) {
      if (fd < 0 || fd > 2) return 8;
      const stat = region(out >>> 0,24);
      new Uint8Array(stat.buffer,stat.byteOffset,24).fill(0);
      stat.setUint8(0,2); // character device
      stat.setBigUint64(8,fd === 0 ? 2n : 64n,true); // FD_READ or FD_WRITE
      return 0;
    },
    fd_seek(fd,offset,whence,out) { return fd >= 0 && fd <= 2 ? 70 : 8; },
    args_sizes_get: (n,s) => sizes(argv,n,s), args_get: (t,p) => write(argv,t,p),
    environ_sizes_get: (n,s) => sizes(environ,n,s), environ_get: (t,p) => write(environ,t,p),
    // Worker scheduling is preemptive. WASI yield is an advisory hint.
    sched_yield: () => 0,
    fd_write(fd,iov,n,out) {
      if (fd !== 1 && fd !== 2) return 8;
      const vec = region(iov >>> 0,(n >>> 0)*8); let total = 0;
      for (let i=0;i<n;i++) {
        const start=vec.getUint32(i*8,true), len=vec.getUint32(i*8+4,true);
        region(start,len); const bytes = new Uint8Array(memory.buffer,start,len);
        if (node) (fd === 1 ? globalThis.process.stdout : globalThis.process.stderr).write(bytes);
        else globalThis.console?.[fd === 1 ? 'log' : 'error']?.(decoder.decode(sharedBytes(bytes) ? bytes.slice() : bytes));
        total += len;
      }
      region(out >>> 0,4).setUint32(0,total,true); return 0;
    },
    fd_read(fd,iov,n,out) {
      if (fd !== 0) return 8;
      region(out >>> 0,4).setUint32(0,0,true); return 0;
    },
    clock_time_get(id,precision,out) {
      if (id !== 0 && id !== 1) return 28;
      region(out >>> 0,8).setBigUint64(0,nowNs(id),true); return 0;
    },
    // W4 uses one clock subscription when a guest sleeps. A browser window
    // cannot block, and reports WASI NOTSUP for a pending synchronous wait.
    poll_oneoff(input,output,n,count) {
      if (n !== 1) return n ? 58 : 28;
      const sub = region(input >>> 0,48);
      if (sub.getUint8(8) !== 0) return 58;
      const id = sub.getUint32(16,true), flags = sub.getUint16(40,true);
      if (id > 1 || flags > 1) return 28;
      const now = () => nowNs(id);
      const timeout = sub.getBigUint64(24,true);
      const end = flags ? timeout : now() + timeout;
      let remaining = end - now();
      if (remaining > 0n) {
        if (browserMain || typeof SharedArrayBuffer !== 'function' || typeof globalThis.Atomics?.wait !== 'function') return 58;
        const wait = new Int32Array(new SharedArrayBuffer(4));
        while (remaining > 0n) {
          Atomics.wait(wait,0,0,Number(remaining)/1e6);
          remaining = end - now();
        }
      }
      const event = region(output >>> 0,32), user = sub.getBigUint64(0,true);
      new Uint8Array(event.buffer,event.byteOffset,32).fill(0);
      event.setBigUint64(0,user,true);
      region(count >>> 0,4).setUint32(0,1,true);
      return 0;
    },
    random_get(p,n) {
      if (typeof globalThis.crypto?.getRandomValues !== 'function') return 52;
      region(p >>> 0,n >>> 0);
      for (let i=0;i<(n>>>0);i+=65536) {
        const bytes = new Uint8Array(memory.buffer,(p>>>0)+i,Math.min(65536,(n>>>0)-i));
        if (sharedBytes(bytes)) bytes.set(globalThis.crypto.getRandomValues(new Uint8Array(bytes.length)));
        else globalThis.crypto.getRandomValues(bytes);
      }
      return 0;
    },
    proc_exit(code) { throw new CommandExit(code); }
  };
}
class CommandExit extends Error { constructor(code) { super('Command exited'); this.code = code; } }
// Host globals resolve at each use: a worker or another host may lack one that is never touched,
// and a member keeps the object that owns it as its receiver.
function globalBinding(path,kind,name,label) {
  const owner = () => {
    let value = globalThis;
    if (path !== 'globalThis') {
      for (const part of path.split('.')) {
        value = value[part];
        check(value !== null && (typeof value === 'object' || typeof value === 'function'),'Missing global ' + label);
      }
    }
    return value;
  };
  const callable = (object,key) => {
    const target = object[key];
    check(typeof target === 'function','Missing global function ' + label);
    return target;
  };
  if (kind === 'read') return () => owner()[name];
  if (kind === 'write') return value => { owner()[name] = value; };
  if (kind === 'construct') return (...args) => Reflect.construct(callable(owner(),name),args);
  if (kind.startsWith('static-method:')) return (...args) => {
    const cls = callable(owner(),kind.slice('static-method:'.length));
    return Reflect.apply(callable(cls,name),cls,args);
  };
  return (...args) => { const object = owner(); return Reflect.apply(callable(object,name),object,args); };
}
async function importsFor(options) {
  const imports = Object.create(null);
  function ns(name) { return imports[name] ??= Object.create(null); }
  Object.assign(ns('wasi_snapshot_preview1'),invocationImports(options));
  for (const [k,values] of Object.entries(options.imports ?? {})) Object.assign(ns(k),values);
  const env = ns('env');
  const needed = WebAssembly.Module.imports(moduleObject);
  if (needed.some(d => d.module === 'env' && d.name === 'cjw_host_exception_tag')) {
    check(typeof WebAssembly.Tag === 'function' && typeof WebAssembly.Exception === 'function','Native Wasm EH unavailable');
    hostTag = new WebAssembly.Tag({parameters:['i32']}); env.cjw_host_exception_tag = hostTag;
  }
  Object.assign(env,{
    cjw_host_retain: token => { ++slot(token).refs; return token; }, cjw_host_release: drop,
    cjw_import_release(p) {
      const fn = transports.get(p >>> 0); check(fn,'Invalid import allocation'); fn();
    },
    cjw_future_complete: (id,failed,value) => futureListeners.get(id)?.complete(failed,value),
    cjw_sched_wake: scheduleTurn,
    cjw_js_array_get(token,index) {
      const s = slot(token); check(outer(s.type) === 'JSArray','Expected JSArray');
      return importedResult(inner(s.type),s.value[index >>> 0]);
    },
    cjw_js_array_set(token,index,value) {
      const s = slot(token); check(outer(s.type) === 'JSArray','Expected JSArray');
      s.value[index >>> 0] = lift(inner(s.type),value);
    },
    cjw_promise_observe(token,fulfilled,rejected) {
      const s = slot(token); check(outer(s.type) === 'JSPromise','Expected JSPromise');
      let live = true;
      const cancel = () => {
        if (!live) return;
        live = false; owned.delete(cancel);
        exact('cjw_observer_release')(fulfilled,rejected);
      };
      const id = hold(cancel,'subscription');
      owned.add(cancel);
      s.value.then(v => guestAction(() => {
        if (!live || phase !== 'ready') return;
        const clean = [];
        try {
          let raw;
          try { raw = lower(inner(s.type),v,clean); }
          catch (e) { exact('cjw_observer_reject')(rejected,lower('JSValue',e,clean)); return; }
          exact('cjw_observer_resolve')(fulfilled,raw);
        } finally { unwind(clean); cancel(); }
      }), e => guestAction(() => {
        if (!live || phase !== 'ready') return;
        const clean = [];
        try { exact('cjw_observer_reject')(rejected,lower('JSValue',e,clean)); }
        finally { unwind(clean); cancel(); }
      }));
      return id;
    },
    cjw_subscription_cancel(id) { lookup(id,'subscription')(); }
  });
  if (threads) {
    mainThread = node ? nodeThreads.isMainThread : browserMain;
    workers = await workerPool(options);
    Object.assign(ns('cangjie_threads'),{spawn:workers.spawn,is_main_thread:() => +mainThread,join:workers.join});
    Object.assign(env,{cjw_thread_spawn:workers.spawn,cjw_thread_join:workers.join});
    for (const d of needed.filter(d => d.kind === 'memory')) ns(d.module)[d.name] = shared;
  }
  const modules = new Map();
  for (const [id,pkg,spec,loadProvider] of providers) {
    try {
      check(node || !spec.startsWith('node:'),'Node provider unavailable in browser');
      modules.set(id,await (loadProvider ? loadProvider() : hostImport(spec)));
    }
    catch (cause) { throw new Error('Cannot load provider ' + pkg + ' ' + spec,{cause}); }
  }
  for (const f of ops) {
    if (f.op === 'import') {
      const g = globals.find(g => g[0] === f.owner);
      const m = modules.get(f.owner), p = g ?? providers.find(p => p[0] === f.owner);
      const kind = f.row.at(-1).startsWith('as=') ? f.row.at(-1).slice(3) : 'call';
      const label = p[1] + ' ' + p[2] + ' ' + f.name;
      let fn;
      if (kind === 'method') fn = (obj,...args) => obj[f.name](...args);
      else if (kind === 'get-property') fn = obj => obj[f.name];
      else if (kind === 'set-property') fn = (obj,v) => { obj[f.name] = v; };
      else if (g) fn = globalBinding(g[2],kind,f.name,label);
      else if (kind.startsWith('static-method:')) {
        const cls = m[kind.slice('static-method:'.length)];
        check(typeof cls?.[f.name] === 'function','Missing static method ' + label);
        fn = cls[f.name].bind(cls);
      }
      else {
        check(Object.hasOwn(m,f.name),'Missing provider export ' + label);
        if (kind === 'read') fn = () => m[f.name];
        else if (kind === 'set' || kind === 'get') {
          const binding = m[f.name];
          check(typeof binding?.[kind] === 'function','Invalid provider binding ' + label);
          fn = binding[kind].bind(binding);
        } else {
          const target = m[f.name];
          check(typeof target === 'function','Missing provider function ' + label);
          if (kind === 'construct') {
            Reflect.construct(Object,[],target);
            fn = (...args) => Reflect.construct(target,args);
          } else fn = target;
        }
      }
      ns(f.row[3])[f.symbol] = hostBinding(f,fn);
    } else if (f.op === 'callback') {
      env[f.symbol] = hostBinding(f,(fn,...args) => fn(...args),f.owner);
    } else if (types.get(f.owner)?.[0] === 'export-interface') {
      env[f.symbol] = hostBinding(f,(receiver,...args) => {
        if (f.op === 'get') return receiver[f.name];
        if (f.op === 'set') { receiver[f.name] = args[0]; return; }
        return receiver[f.name](...args);
      },f.owner);
    }
  }
  return imports;
}
"""

private let jsAdapterLoader = """
// Inputs may come from another window with its own constructors.
const isResponse = x => typeof x?.arrayBuffer === 'function' && typeof x?.clone === 'function' &&
  typeof x?.headers === 'object';
const isURL = x => typeof x?.href === 'string' && typeof x?.protocol === 'string';
const isBuffer = x => Object.prototype.toString.call(x) === '[object ArrayBuffer]';
const isModule = x => x instanceof WebAssembly.Module || Object.prototype.toString.call(x) === '[object WebAssembly.Module]';
async function compileResponse(response, url = response.url) {
  if (!response.ok) throw new Error('Loading ' + (url || 'Wasm response') + ' failed: ' + response.status);
  const mime = response.headers.get('content-type')?.trim().toLowerCase();
  if (typeof WebAssembly.compileStreaming === 'function' && mime === 'application/wasm') {
    // Streaming can consume the body even on failure. Keep the original for a single-fetch retry.
    try {
      const compiled = await WebAssembly.compileStreaming(response.clone());
      response.body?.cancel().catch(() => {});
      return compiled;
    } catch { /* Fall through to buffered compilation. */ }
  }
  return WebAssembly.compile(await response.arrayBuffer());
}
async function compile(input) {
  input = await input;
  if (isModule(input)) return input;
  // Some engines reject DataView as a Wasm buffer source. Respect the view's exact byte range.
  if (ArrayBuffer.isView(input)) return WebAssembly.compile(new Uint8Array(input.buffer,input.byteOffset,input.byteLength));
  if (isBuffer(input)) return WebAssembly.compile(input);
  if (isResponse(input)) return compileResponse(input);
  const file = async path => WebAssembly.compile(await (await hostImport('node:fs/promises')).readFile(path));
  if (node && typeof input === 'string' &&
      ((await hostImport('node:path')).isAbsolute(input) || !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(input))) return file(input);
  const url = input == null ? binaryURL() : new URL(isURL(input) ? input.href : input,import.meta.url);
  if (node && url.protocol === 'file:') return file(url);
  return compileResponse(await fetch(url),url);
}
let threadSequence;
async function workerPool(options) {
  const WorkerClass = node ? nodeThreads.Worker : globalThis.Worker;
  check(typeof WorkerClass === 'function' && shared.buffer instanceof SharedArrayBuffer,'Shared Wasm workers unavailable');
  // A synchronous join may remove the job before its completion message arrives.
  // Keep the assignment until the Worker itself reports that it is ready for reuse.
  const pool = new Map(), idle = [], jobs = new Map();
  const url = new URL(moduleURL); url.searchParams.set('cj-worker','1');
  function spawn(arg) {
    let w = idle.pop();
    if (!w) {
      const config = node ? {workerData:{cjWorker:url.pathname}} : {type:'module'};
      w = new WorkerClass(url,config);
      const done = data => {
        const job = pool.get(w);
        if (!job || data?.__cjWorkerDone !== job.tid) return;
        const state = Atomics.load(job.status,0);
        if (state !== 1 && state !== -1) return;
        pool.set(w,null);
        idle.push(w);
        if (node) w.unref();
        job.finish();
      };
      const failed = () => {
        const job = pool.get(w);
        if (!pool.delete(w)) return;
        if (job) {
          Atomics.store(job.status,0,-1); Atomics.notify(job.status,0); job.finish();
        } else idle.splice(idle.indexOf(w),1);
      };
      if (node) {
        w.on('message',done); w.on('error',failed);
      } else {
        w.onmessage = ({data}) => done(data);
        w.onerror = failed;
      }
    }
    const tid = Atomics.add(threadSequence,0,1) + 1;
    const status = new Int32Array(new SharedArrayBuffer(4));
    const job = {tid,status};
    job.donePromise = new Promise(resolve => { job.finish = resolve; });
    pool.set(w,job); jobs.set(tid,job); w.ref?.();
    w.postMessage({module:moduleObject,memory:shared,sequence:threadSequence,status,tid,arg,
      args:options.args,env:options.env});
    return tid;
  }
  function join(tid) {
    const s = jobs.get(tid)?.status; check(s,'Unknown worker thread ' + tid);
    for (;;) {
      const state = Atomics.load(s,0);
      if (state === 1 || state === -1) break;
      // Browser window agents cannot block. The threaded runtime must join on a worker.
      if (browserMain) throw new Error('Blocking Wasm join requires a Worker or --wasm-jspi');
      if (state === 0 && Atomics.wait(s,0,0,30000) === 'timed-out') throw new Error('Wasm worker failed to start');
      if (state === -2) Atomics.wait(s,0,-2);
    }
    jobs.delete(tid); return Atomics.load(s,0) === 1 ? 0 : -1;
  }
  async function joinAsync(tid) {
    const job = jobs.get(tid); check(job,'Unknown worker thread ' + tid);
    // The worker publishes terminal status before sending its completion tag.
    await job.donePromise;
    jobs.delete(tid);
    return Atomics.load(job.status,0) === 1 ? 0 : -1;
  }
  function stop() {
    for (const w of pool.keys()) w.terminate();
    for (const {status,finish} of jobs.values()) {
      Atomics.store(status,0,-1); Atomics.notify(status,0); finish();
    }
    pool.clear(); idle.length = 0; jobs.clear();
  }
  return {spawn,join:jspi && browserMain ? new WebAssembly.Suspending(joinAsync) : join,stop};
}
async function startWorker(packet) {
  const {status,tid,arg} = packet;
  try {
    Atomics.store(status,0,-2); Atomics.notify(status,0);
    moduleObject = packet.module; shared = packet.memory;
    memory = shared; threadSequence = packet.sequence;
    const instance = await WebAssembly.instantiate(moduleObject,await importsFor(packet));
    wasm = instance.exports;
    phase = 'ready'; exact('wasi_thread_start')(tid,arg);
    Atomics.store(status,0,1);
  } catch (e) { Atomics.store(status,0,-1); }
  finally { Atomics.notify(status,0); phase = 'disposed'; close(new Error('Worker finished')); }
}
const nodeThreads = threads && node ? await hostImport('node:worker_threads') : null;
const moduleURL = new URL(import.meta.url);
const workerEntry = threads && (node ? nodeThreads.workerData?.cjWorker === moduleURL.pathname
  : browserWorker && moduleURL.searchParams.get('cj-worker') === '1');
if (threads && workerEntry) {
  if (node) {
    const {parentPort} = nodeThreads;
    parentPort.on('message',async packet => { await startWorker(packet); parentPort.postMessage({__cjWorkerDone:packet.tid}); });
  } else {
    globalThis.onmessage = async ({data}) => { await startWorker(data); globalThis.postMessage({__cjWorkerDone:data.tid}); };
  }
}
async function initialize(options) {
  if (nativeEH) check(typeof WebAssembly.Exception === 'function' && typeof WebAssembly.Tag === 'function','Native Wasm EH unavailable');
  if (jspi && (typeof WebAssembly.Suspending !== 'function' || typeof WebAssembly.promising !== 'function'))
    throw new Error('This Cangjie module requires WebAssembly JSPI (Suspending and promising)');
  moduleObject = await compile(options.module);
  if (threads) {
    check(typeof SharedArrayBuffer === 'function','Wasm threads require SharedArrayBuffer');
    check(WebAssembly.Module.imports(moduleObject).some(d => d.kind === 'memory'),'Wasm threads require imported shared memory');
    shared = new WebAssembly.Memory({initial:options.initial ?? initialPages,maximum:options.maximum ?? maximumPages,shared:true});
    memory = shared; threadSequence = new Int32Array(new SharedArrayBuffer(4));
  }
  const instance = await WebAssembly.instantiate(moduleObject,await importsFor(options));
  wasm = instance.exports; memory = wasm.memory ?? shared;
  for (const f of ops) {
    if (f.op === 'import' || types.get(f.owner)?.[0] === 'export-interface') continue;
    if (f.op === 'callback') { exact(f.row[2]); exact(f.row[3]); continue; }
    const fn = exact(f.symbol);
    if (f.suspends) functions.set(f.symbol,WebAssembly.promising(fn));
  }
  for (const [,r] of types) {
    if (['export-class','export-struct'].includes(r[0])) exact(r[4]);
    if (r.length === 6 && ['export-class','export-struct'].includes(r[0])) exact(r[5]);
  }
  if (mode === 'exe') {
    try { exitCode = (jspi ? await WebAssembly.promising(exact(entry))() : exact(entry)()) ?? 0; }
    catch (e) { if (!(e instanceof CommandExit)) throw e; exitCode = e.code; }
  } else {
    for (const [name,args] of [['__wasm_call_ctors',[]],['CJ_MRT_CjRuntimeInit',[]],['CJ_MRT_PreInitializePackage',[0]]]) {
      if (jspi) await WebAssembly.promising(exact(name))(...args); else exact(name)(...args);
    }
  }
  phase = 'ready'; return api;
}
export function load(input) {
  if (phase !== 'new') {
    if (input === undefined && (phase === 'starting' || phase === 'ready')) return startup;
    return Promise.reject(new Error('Cannot initialize Cangjie instance: ' + phase));
  }
  phase = 'starting';
  const options = input === undefined ? {} :
    input !== null && typeof input === 'object' && !isURL(input) && !isModule(input)
      && !isBuffer(input) && !ArrayBuffer.isView(input) && !isResponse(input)
      && typeof input.then !== 'function' ? input : {module:input};
  startup = initialize(options).catch(e => { const error = mapped(e); phase = 'failed'; close(error); throw error; });
  return startup;
}
"""

private let jsAdapterCommand = """
export async function run(argsOrOptions) {
  await load(Array.isArray(argsOrOptions) ? {args:argsOrOptions} : argsOrOptions);
  return exitCode;
}
export default run;
const cli = node && !workerEntry && globalThis.process;
if (cli?.argv?.[1] && (await hostImport('node:url')).pathToFileURL(cli.argv[1]).href === import.meta.url) {
  try { cli.exitCode = await run({args:cli.argv.slice(1),env:cli.env}); }
  finally { dispose(); }
}
"""

public func jsQuote(value: String): String {
    return "\"" + value.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t") + "\""
}

// A Worker join may suspend the core call before it returns a Future or JSPromise handle.
public func jsCoreSuspends(api: WasmJsExportRecord, f: JsOperation): Bool {
    if (jsOuter(f.result) == "Async") { return true }
    return api.features.contains("threads") && (api.features.contains("jspi") || api.features.contains("stack-switching")) &&
        (f.op == "func" || (["method", "static-method"].contains(f.op) &&
            api.types.get(f.owner).map({ r => r[0] }) == Some("export-class")))
}

public func jsTransportResult(api: WasmJsExportRecord, f: JsOperation): String {
    let result = api.resolveType(f.result)
    return if (jsOuter(result) == "Async") { jsInner(result) } else { result }
}

// The public signature has one Promise even when both the call and its result are asynchronous.
public func jsAdapterResult(api: WasmJsExportRecord, f: JsOperation): String {
    let result = jsTransportResult(api, f)
    if (jsCoreSuspends(api, f) && !["Future", "JSPromise"].contains(jsOuter(result))) {
        return "Async<" + result + ">"
    }
    return result
}

private func jsHex(b: UInt8): String {
    let digits = "0123456789ABCDEF"
    let hi = Int64(b / 16)
    let lo = Int64(b % 16)
    return digits[hi..hi+1] + digits[lo..lo+1]
}

public func jsUrlPart(s: String): String {
    let result = StringBuilder()
    for (b in s.toArray()) {
        if ((b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') || (b >= b'0' && b <= b'9') ||
            b == b'-' || b == b'_' || b == b'.') { result.append(String.fromUtf8([b])) }
        else { result.append("%" + jsHex(b)) }
    }
    return result.toString()
}

public func jsPackageKey(id: String): String {
    jsRequire(!id.isEmpty(), "missing provider package identity")
    if (id == "." || id == "..") { return "~" + id }
    return jsUrlPart(id)
}

public func jsProviderSpecifier(stem: String, r: Array<String>): String {
    if (!r[3].startsWith(".")) { return r[3] }
    let parts = jsRelative(r[3]).split("/")
    let path = String.join(Array<String>(parts.size, { i => jsUrlPart(parts[i]) }), delimiter: "/")
    return "./" + jsUrlPart(stem) + ".providers/" + jsUrlPart(jsPackageKey(r[2])) + "/" + path
}

private func jsStrings(xs: Array<String>): String {
    return "[" + String.join(Array<String>(xs.size, { i => jsQuote(xs[i]) }), delimiter: ",") + "]"
}

public class WasmJsAdapterGenerator {
    public static func Generate(api: WasmJsExportRecord, stem: String): String {
        let out = StringBuilder()
        out.append("const binaryURL = () => new URL(" + jsQuote("./" + jsUrlPart(stem) + ".wasm") + ",import.meta.url);\n")
        out.append("const mode = " + jsQuote(api.mode) + ", entry = " + jsQuote(api.entry) + ";\n")
        out.append("const threads = " + api.features.contains("threads").toString() + ";\n")
        out.append("const nativeEH = " + api.features.contains("eh").toString() + ";\n")
        out.append("const initialPages = ${api.initialPages}, maximumPages = ${api.maximumPages};\n")
        out.append("const copiedTransports = new Set(" + jsStrings(api.copiedTransports.toArray()) + ");\n")
        out.append("const futureResults = new Map([")
        for ((symbol, row) in api.futureResults) { out.append("[" + jsQuote(symbol) + "," + jsStrings(row) + "],") }
        out.append("]);\n")
        var suspends = api.features.contains("jspi") || api.features.contains("stack-switching")
        let ops = ArrayList<String>()
        for (f in api.operations) {
            let result = jsTransportResult(api, f)
            let coreSuspends = jsCoreSuspends(api, f)
            suspends = suspends || coreSuspends
            let args = Array<String>(f.params.size, { i => api.resolveType(f.params[i]) })
            ops.add("{op:" + jsQuote(f.op) + ",owner:" + jsQuote(f.owner) + ",name:" + jsQuote(f.name) +
                ",symbol:" + jsQuote(f.symbol) + ",result:" + jsQuote(result) + ",args:" + jsStrings(args) +
                ",suspends:" + coreSuspends.toString() + ",row:" + jsStrings(f.row) + "}")
        }
        out.append("const jspi = " + suspends.toString() + ";\n")
        out.append("const ops = [" + String.join(ops.toArray(), delimiter: ",\n") + "];\n")
        out.append("const types = new Map([\n")
        for (r in api.rows where ["export-class","export-interface","export-struct","callback"].contains(r[0])) {
            let name = if (r[0] == "callback") { r[1] } else { r[3] }
            out.append("[" + jsQuote(name) + "," + jsStrings(r) + "],\n")
        }
        out.append("]);\nconst providers = [\n")
        for (r in api.rows where r[0] == "provider") {
            let spec = jsProviderSpecifier(stem, r)
            // A literal relative import lets bundlers follow the packaged provider and its dependencies.
            let loader = if (spec.startsWith("./")) { ",() => import(" + jsQuote(spec) + ")" } else { "" }
            out.append("[" + jsQuote(r[1]) + "," + jsQuote(r[2]) + "," + jsQuote(spec) + loader + "],\n")
        }
        out.append("];\nconst globals = [\n")
        for (r in api.rows where r[0] == "global") { out.append(jsStrings(r[1..]) + ",\n") }
        out.append("];\n" + jsAdapterRuntime + jsAdapterImports + jsAdapterLoader)
        let names = ArrayList<String>()
        for (r in api.rows where ["export-class","export-interface","export-struct"].contains(r[0])) { names.add(r[3]) }
        for (f in api.operations where f.op == "func" && !names.contains(f.name)) { names.add(f.name) }
        for (i in 0..names.size) {
            out.append("const cjExport${i} = api[" + jsQuote(names[i]) + "]; export { cjExport${i} as " + names[i] + " };\n")
        }
        if (api.mode == "exe") { out.append(jsAdapterCommand) }
        else { out.append("export default async function init(input) { await load(input); }\n") }
        return out.toString()
    }
}
