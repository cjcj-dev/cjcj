package cjcj::driver

import std.env.getVariable
import std.fs.*
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

private func jsRecords(lines: Array<String>): WasmJsExportRecord {
    if (lines.isEmpty()) { return WasmJsExportRecord.Parse(wasmJsHeader + "\n") }
    return WasmJsExportRecord.Parse(wasmJsHeader + "\n" + String.join(lines, delimiter: "\n").replace("|","\t") + "\n")
}

private func jsFails(action: () -> Unit, message: String): Bool {
    try { action() } catch (e: Exception) {
        if (e.message.contains(message)) { return true }
        println("Expected ${message}, received ${e.message}")
    }
    return false
}

private let jsFixture = [
    "module|dylib", "features|eh", "provider|p|demo|./host.mjs", "import|p|twice|host|twice|Int32|1|x|Int32",
    "export-func|demo|double|doubleIt|double|Int32|1|x|Int32",
    "func|demo|text|text|id|String|1|x|String", "func|demo|bytes|bytes|id|Array<UInt8>|1|x|Array<Byte>",
    "func|demo|list|list|id|JSArray<Int32>|1|xs|JSArray<Int32>",
    "func|demo|host|host|id|JSObject|1|x|JSObject",
    "func|demo|rawToken|rawToken|id|UInt32|1|x|JSObject",
    "func|demo|testStale|testStale|first|JSObject|2|old|UInt32|live|JSObject",
    "func|demo|fail|fail|fail|Unit|1|message|String",
    "func|demo|optional|optional|id|Option<Int32>|1|x|Option<Int32>",
    "func|demo|len|len|rawLength|UInt64|1|text|String",
    "func|demo|payload|payload|firstByte|UInt8|1|bytes|Array<UInt8>",
    "func|demo|pointer|pointer|id|CPointer<Byte>|1|p|CPointer<Byte>",
    "func|demo|big|big|id64|UInt64|1|x|UInt64", "func|demo|small|small|id|Int8|1|x|Int8",
    "func|demo|f|tag|id|Bool|1|x|Bool","func|demo|g|tag|double|Int32|1|x|Int32","overload-group|tag",
    "export-var|demo|count|count|Int32|getCount|setCount","export-var|demo|version|version|Int32|getCount",
    "export-class|demo|Counter|Counter|release","member|Counter|ctor|constructor|id|Counter|1|value|Int32",
    "member|Counter|method|secret|missingSymbol|Int32|0|Invisible","member|Counter|get|value|id|Int32|0","member|Counter|method|read|id|Int32|0",
    "func|demo|same|same|id|Counter|1|obj|Counter",
    "export-struct|demo|Point|Point|id","member|Point|field|x|id|Float64|0",
    "func|demo|point|point|id|Point|1|p|Point",
    "export-interface|demo|Reporter|Reporter","member|Reporter|method|report|report|Int32|1|n|Int32",
    "func|demo|notify|notify|notify|Int32|1|r|Reporter",
    "callback|Unary|guestInvoke|release|hostInvoke|Int32|1|x|Int32",
    "func|demo|apply|apply|apply|Int32|1|fn|Unary", "func|demo|getFn|getFn|getCount|Unary|0",
    "promise|Answer|Int32","func|demo|unwrap|unwrap|id|Answer|1|p|Answer",
    "future|Later|Int32","func|demo|later|later|id|Later|1|n|Int32",
    "func|demo|bad|bad|bad|String|0","func|demo|trap|trap|trap|Unit|0"
]

// A tiny core-module encoder keeps the executable test independent of a WAT compiler.
// Opcodes below are the complete bodies; registrations carry their exact core signatures.
private let jsGlobalFixture = [
    "module|dylib", "provider|p|demo|./host.mjs", "global|g|demo|globalThis", "global|c|demo|hostApi.counter",
    "import|p|twice|cangjie_js|twice|Int32|1|n|Int32",
    "import|g|hostScale|cangjie_js|scale|Int32|1|n|Int32",
    "import|c|next|cangjie_js|next|Int32|0",
    "import|c|total|cangjie_js|readTotal|Int32|0|as=read",
    "import|c|total|cangjie_js|writeTotal|Unit|1|n|Int32|as=write",
    "import|g|HostBox|cangjie_js|makeBox|JSObject|1|n|Int32|as=construct",
    "import|g|size|cangjie_js|readSize|Int32|1|box|JSObject|as=get-property",
    "import|g|size|cangjie_js|writeSize|Unit|2|box|JSObject|n|Int32|as=set-property",
    "import|g|sum|cangjie_js|sum|Int32|2|a|Int32|b|Int32|as=static-method:HostBox",
    "import|g|absentFunction|cangjie_js|absent|Int32|0",
    "func|demo|twice|twice|twice|Int32|1|n|Int32", "func|demo|scale|scale|scale|Int32|1|n|Int32",
    "func|demo|next|next|next|Int32|0", "func|demo|readTotal|readTotal|readTotal|Int32|0",
    "func|demo|writeTotal|writeTotal|writeTotal|Unit|1|n|Int32",
    "func|demo|makeBox|makeBox|makeBox|JSObject|1|n|Int32",
    "func|demo|readSize|readSize|readSize|Int32|1|box|JSObject",
    "func|demo|writeSize|writeSize|writeSize|Unit|2|box|JSObject|n|Int32",
    "func|demo|sum|sum|sum|Int32|2|a|Int32|b|Int32", "func|demo|absent|absent|absent|Int32|0"
]

// The guest re-exports its imports, so each call crosses the generated adapter in both directions.
private let jsGlobalModule = #"
import assert from 'node:assert/strict';
import {writeFile} from 'node:fs/promises';
const u = n => { const b = []; do { const x = n & 127; n >>>= 7; b.push(x | (n ? 128 : 0)); } while (n); return b; };
const vec = items => [...u(items.length), ...items.flat()];
const str = s => vec([...new TextEncoder().encode(s)].map(b => [b]));
const i = 0x7f, types = [], imports = [], exports = [], funcs = [], bodies = [];
const type = (args, result) => types.push([0x60, ...vec(args.map(a => [a])), ...vec(result.map(a => [a]))]) - 1;
for (const [name, args, result] of [['twice',[i],[i]], ['scale',[i],[i]], ['next',[],[i]], ['readTotal',[],[i]],
    ['writeTotal',[i],[]], ['makeBox',[i],[i]], ['readSize',[i],[i]], ['writeSize',[i,i],[]], ['sum',[i,i],[i]],
    ['absent',[],[i]]]) {
  exports.push([...str(name), 0, ...u(imports.length)]);
  imports.push([...str('cangjie_js'), ...str(name), 0, ...u(type(args, result))]);
}
for (const [name, args, result, code] of [['malloc',[i],[i],[0x41,0x80,8]], ['free',[i],[],[]],
    ['cjw_byte_array_typeinfo',[],[i],[0x41,32]], ['__wasm_call_ctors',[],[],[]], ['CJ_MRT_CjRuntimeInit',[],[],[]],
    ['CJ_MRT_PreInitializePackage',[i],[],[]]]) {
  exports.push([...str(name), 0, ...u(imports.length + funcs.length)]);
  funcs.push(u(type(args, result))); bodies.push([...u(code.length + 2), 0, ...code, 0x0b]);
}
exports.push([...str('memory'), 2, 0]);
const section = (id, body) => [id, ...u(body.length), ...body];
await writeFile(new URL('globals.wasm', import.meta.url), Uint8Array.from([0,97,115,109,1,0,0,0,
  ...section(1, vec(types)), ...section(2, vec(imports)), ...section(3, vec(funcs)), ...section(5, [1,0,1]),
  ...section(7, vec(exports)), ...section(10, vec(bodies))]));
"#

private let jsGlobalNodeFixture = #"
const {load} = await import('./globals.mjs');
const api = await load();
// No host global exists yet: a missing one must fail at its use, not stop the module from starting.
assert.throws(() => api.next(), e => /Missing global/.test(e.message + e.cause?.message));
globalThis.hostScale = n => n * 10;
globalThis.hostApi = {counter: {total: 4, next() { return ++this.total; }}};
globalThis.HostBox = class HostBox {
  constructor(n) { this.n = n; }
  get size() { return this.n; }
  set size(n) { this.n = n + 1; }
  static sum(a, b) { return new this(a + b).n; }
};
assert.equal(api.twice(6), 12);
assert.equal(api.scale(7), 70);
assert.equal(api.next(), 5);
assert.equal(api.next(), 6);
assert.equal(api.readTotal(), 6);
api.writeTotal(20);
assert.equal(globalThis.hostApi.counter.total, 20);
assert.equal(api.next(), 21);
const box = api.makeBox(9);
assert.ok(box instanceof globalThis.HostBox);
assert.equal(api.readSize(box), 9);
api.writeSize(box, 30);
assert.equal(api.readSize(box), 31);
assert.equal(api.sum(3, 4), 7);
assert.throws(() => api.absent(), e => /Missing global function/.test(e.message + e.cause?.message));
globalThis.hostApi.counter = {total: 1};
assert.equal(api.readTotal(), 1);
// The root path is globalThis itself, not a second lookup through its own property.
const root = globalThis;
let lookups = 0;
Object.defineProperty(root, 'globalThis', {configurable: true, get() { lookups++; return root; }});
assert.equal(api.scale(2), 20);
assert.equal(lookups, 1);
"#

private let jsBrowserFixture = #"
import {readFile} from 'node:fs/promises';
import {SourceTextModule, createContext, runInNewContext} from 'node:vm';
import {webcrypto} from 'node:crypto';
const bytes = await readFile(new URL('./globals.wasm',import.meta.url));
const source = await readFile(new URL('./globals.mjs',import.meta.url),'utf8');
const provider = await readFile(new URL('./globals.providers/demo/host.mjs',import.meta.url),'utf8');
const base = 'https://example.test/assets/';
const response = (mime = 'application/wasm') => new Response(bytes,{headers:{'Content-Type':mime}});
const nodeImports = [];
// Every input gets a new module instance. A cached first load must not mask a bad input.
async function browser(input, {path, mode, streams = 0, buffers = 0, failure} = {}) {
  let streamed = 0, buffered = 0, loaded = 0;
  const fetched = [];
  const wa = Object.create(WebAssembly);
  wa.compile = data => { ++buffered; return WebAssembly.compile(data); };
  wa.compileStreaming = mode === 'absent' ? undefined : async res => {
    ++streamed;
    if (mode === 'throw') { await res.arrayBuffer(); throw Error('consumed'); }
    return WebAssembly.compileStreaming(res);
  };
  const context = createContext({URL, Response, TextEncoder, TextDecoder, crypto:webcrypto, console,
    ArrayBuffer, WebAssembly:wa, performance, setTimeout, clearTimeout, document:{},
    hostScale:n => n * 10, fetch: async url => {
      fetched.push(url.href);
      return response(mode === 'mime' ? 'application/octet-stream' : 'application/wasm');
    }});
  assert.equal('process' in context,false);
  const link = spec => assert.fail('unexpected static import ' + spec);
  const adapter = new SourceTextModule(source,{context,
    initializeImportMeta(meta) { meta.url = base + 'globals.mjs?rev=2'; },
    async importModuleDynamically(spec,ref) {
      if (spec.startsWith('node:')) nodeImports.push(spec);
      assert.equal(new URL(spec,base).href,base+'globals.providers/demo/host.mjs');
      const mod = new SourceTextModule(provider,{context});
      await mod.link(link); await mod.evaluate(); ++loaded; return mod;
    }});
  await adapter.link(link); await adapter.evaluate();
  const pending = adapter.namespace.load(input);
  if (failure) await assert.rejects(pending,failure);
  else {
    const api = await pending;
    assert.equal(api.twice(6),12);
    assert.equal(adapter.namespace.scale(7),70);
    api.dispose();
  }
  assert.deepEqual(fetched,path ? [base+path] : []);
  assert.equal(loaded,failure ? 0 : 1);
  assert.equal(streamed,streams,'compileStreaming calls');
  assert.equal(buffered,buffers,'buffered compilations');
}
await browser(undefined,{path:'globals.wasm',streams:1});
await browser('./app.wasm',{path:'app.wasm',mode:'mime',buffers:1});
await browser(new URL(base+'alt.wasm'),{path:'alt.wasm',mode:'throw',streams:1,buffers:1});
await browser(response(),{mode:'absent',buffers:1});
const foreign = runInNewContext(`({
  ok:true, headers:res.headers, clone:() => res.clone(), arrayBuffer:() => res.arrayBuffer()
})`,{res:response()});
assert.equal(foreign instanceof Response,false);
await browser(foreign,{mode:'throw',streams:1,buffers:1});
await browser({href:base+'foreign.wasm',protocol:'https:'},{path:'foreign.wasm',streams:1});
await browser(runInNewContext('Uint8Array.from(bytes).buffer',{bytes}),{buffers:1});
await browser(runInNewContext('new WebAssembly.Module(bytes)',{bytes}));
await browser(Promise.resolve(response()),{streams:1});
await browser({module:response()},{streams:1});
await browser(Uint8Array.from(bytes).buffer,{buffers:1});
const padded = new Uint8Array(bytes.length+4); padded.set(bytes,2);
await browser(new DataView(padded.buffer,2,bytes.length),{buffers:1});
await browser(await WebAssembly.compile(bytes));
await browser(new Response(null,{status:404}),{failure:/404/});
assert.deepEqual(nodeImports,[]);
console.log('Browser loader passed: streamed, consumed fallback, MIME, missing API, inputs, globals and provider');
"#

private let jsNodeFixture = """
import assert from 'node:assert/strict';
import {writeFile} from 'node:fs/promises';
import {spawnSync} from 'node:child_process';
const utf8 = s => [...new TextEncoder().encode(s)];
function u(n) {
  const bytes = []; do { const b=n&127; n>>>=7; bytes.push(b|(n?128:0)); } while(n); return bytes;
}
const vec = items => [...u(items.length),...items.flat()];
const str = s => vec(utf8(s));
function fixture(product) {
  const types=[], imports=[], funcs=[], exports=[], bodies=[];
  const i=0x7f, j=0x7e, get=0x20, call=0x10, constant=0x41;
  function signature(args,result) { types.push([0x60,...vec(args),...vec(result)]); return types.length-1; }
  function imp(ns,name,args,result) {
    const idx = imports.length;
    imports.push([...str(ns),...str(name),0,...u(signature(args,result))]); return idx;
  }
  let importedFunctions = 0;
  function fn(name,args,result,code) {
    funcs.push(signature(args,result)); exports.push([...str(name),0,...u(importedFunctions+funcs.length-1)]);
    const body=[0,...code,0x0b]; bodies.push([...u(body.length),...body]);
  }
  const report = product==='api' ? imp('env','report',[i,i],[i]) : 0;
  const host = product==='api' ? imp('host','twice',[i],[i]) : 0;
  const cb = product==='api' ? imp('env','hostInvoke',[i,i],[i]) : 0;
  const done = product==='api' ? imp('env','cjw_future_complete',[i,i,i],[]) : 0;
  const observe = product==='api' ? imp('test','observe',[i],[]) : 0;
  const spawn = product==='thread' ? imp('cangjie_threads','spawn',[i],[i]) : 0;
  const join = product==='thread' ? imp('env','cjw_thread_join',[i],[i]) : 0;
  const asyncFn = product==='async' ? imp('host','async',[i],[i]) : 0;
  const argc = product==='app' ? imp('cj','args_count',[],[i]) : 0;
  importedFunctions=imports.length;
  if (product === 'thread') imports.push([...str('env'),...str('memory'),2,3,1,2]);
  if (product === 'api') imports.push([...str('env'),...str('cjw_host_exception_tag'),4,0,...u(signature([i],[]))]);
  if (product === 'api') {
    imports.push([...str('test'),...str('guestTag'),4,0,...u(signature([i],[]))]);
    exports.push([...str('cjw_exception_tag'),4,1]);
  }
  const global = n => [i,1,constant,...u(n),0x0b];
  // malloc advances global 0, free increments global 1. Global 2 stores the exported variable.
  fn('malloc',[i],[i],[0x23,0,0x23,0,get,0,0x6a,0x24,0]);
  fn('free',[i],[],[0x23,1,constant,1,0x6a,0x24,1]);
  fn('cjw_byte_array_typeinfo',[],[i],[constant,32]);
  for (const [index,name] of ['__wasm_call_ctors','CJ_MRT_CjRuntimeInit','CJ_MRT_PreInitializePackage'].entries()) {
    fn(name,index===2?[i]:[],[],product==='api'?[constant,index+1,call,observe]:[]);
  }
  fn('id',[i],[i],[get,0]); fn('id64',[j],[j],[get,0]);
  fn('getCount',[],[i],[0x23,2]); fn('setCount',[i],[],[get,0,0x24,2]);
  fn('release',[i],[],[]);
  if (product==='api') {
    fn('double',[i],[i],[get,0,call,host]);
    fn('first',[i,i],[i],[get,0]);
    fn('fail',[i],[],[get,0,0x08,1]);
    fn('cjw_exception_message',[i],[i],[get,0]);
    fn('rawLength',[i],[j],[get,0,0x28,2,0,0x29,3,8]);
    fn('firstByte',[i],[i],[get,0,0x28,2,0,0x2d,0,16]);
    fn('notify',[i],[i],[get,0,constant,7,call,report]);
    fn('apply',[i],[i],[get,0,constant,6,call,cb]);
    fn('guestInvoke',[i,i],[i],[get,0,get,1,0x6a]);
    fn('cjw_future_subscribe',[i,i],[],[get,1,constant,0,get,0,call,done]);
    fn('cjw_future_unsubscribe',[i,i],[],[]); fn('cjw_sched_drain_one',[],[i],[constant,0]);
    fn('cjw_dispose',[],[],[constant,4,call,observe]);
    fn('bad',[],[i],[constant,0x7f]); fn('trap',[],[],[0x00]);
  } else if (product==='thread') {
    fn('wasi_thread_start',[i,i],[],[constant,0,get,1,0x36,2,0]);
    for (const name of ['parallel','later']) {
      fn(name,[i],[i],[get,0,call,spawn,call,join,0x1a,constant,0,0x28,2,0]);
    }
    fn('cjw_sched_drain_one',[],[i],[constant,0]);
    fn('futureValue',[i],[i],[get,0,constant,1,0x6a]);
  } else if (product==='async') fn('ask',[i],[i],[get,0,call,asyncFn]);
  else fn('_start',[],[i],[call,argc]);
  exports.push([...str('memory'),2,0]);
  const section=(id,body)=>[id,...u(body.length),...body];
  return Uint8Array.from([0,97,115,109,1,0,0,0,...section(1,vec(types)),...section(2,vec(imports)),
    ...section(3,vec(funcs)),...(product==='thread'?[]:section(5,[1,0,1])),
    ...section(6,vec([global(1024),global(0),global(0)])),...section(7,vec(exports)),...section(10,vec(bodies))]);
}
const here = file => new URL(file,import.meta.url);
for (const name of ['api','app','async','thread']) {
  await writeFile(here(name+'.wasm'),fixture(name));
  const check = spawnSync(process.execPath,['--check',here(name+'.mjs').pathname]);
  assert.equal(check.status,0,check.stderr.toString());
}
const m = await import('./api.mjs');
assert.throws(() => m.tag(true),/new/);
await assert.rejects(m.later(2),/new/);
const calls=[], guestTag=new WebAssembly.Tag({parameters:['i32']});
const pending=m.load({imports:{test:{guestTag,observe(n) {
  calls.push(n); if(n<4) assert.throws(() => m.doubleIt(2),/starting/);
}}}});
assert.equal(m.load(),pending);
await assert.rejects(m.load({}),/starting/);
const api=await pending;
await m.default();
assert.deepEqual(calls,[1,2,3]);
assert.equal(api.doubleIt(9),18);
assert.throws(() => api.doubleIt(13),e => e.cause?.message==='provider failure');
assert.throws(() => api.fail('guest failure'), e => e.message==='guest failure' && e.cause instanceof WebAssembly.Exception);
assert.equal(api.tag(true),true);
assert.equal(api.tag(3),6);
assert.throws(() => api.tag('3'),TypeError);
assert.throws(() => api.tag(),TypeError);
assert.throws(() => api.small(128),RangeError);
assert.throws(() => api.small(1.5),RangeError);
assert.equal(api.big(0xffffffffffffffffn),0xffffffffffffffffn);
assert.throws(() => api.big(1n<<64n),RangeError);
const text='A'+String.fromCharCode(0)+'雪😀';
assert.equal(api.len(text),9n);
assert.equal(api.text(text),text);
assert.equal(api.text(''),'');
const src=Uint8Array.of(8,7,6,5);
const bytes=api.bytes(src.subarray(1,3));
assert.deepEqual([...bytes],[7,6]); bytes[0]=99; assert.equal(src[1],7);
assert.equal(api.payload(src.subarray(1)),7);
assert.throws(api.bad,RangeError);
const object={}, list=[];
const stale=api.rawToken(object); assert.throws(() => api.testStale(stale,{}),/invalid host handle/);
assert.equal(api.host(object),object); assert.equal(api.list(list),list);
assert.equal(api.optional(null),null); assert.equal(api.optional(0),0);
const buffer=api.allocateByteView(4); buffer.bytes()[0]=123;
const address=api.pointer(buffer.pointer);
const view=api.byteView(address,4,false); assert.equal(view.bytes()[0],123);
view.bytes()[0]=0; assert.equal(buffer.bytes()[0],123);
assert.throws(() => api.pointer({offset:address.offset}),TypeError);
api.getWasmMemory().grow(1); assert.equal(buffer.bytes()[0],123);
assert.throws(() => api.byteView(address,5),RangeError);
buffer.release(); assert.throws(() => buffer.bytes(),TypeError); assert.throws(() => view.bytes(),TypeError);
api.setCount(3); assert.equal(api.getCount(),3); assert.equal(api.getVersion(),3);
const c=new api.Counter(6);
assert.equal(c.value,6); assert.equal(c.read(),6); assert.equal(api.same(c),c);
c.release(); assert.throws(() => c.read(),TypeError);
const c2=new api.Counter(6); c.release(); assert.equal(c2.read(),6);
assert.deepEqual(api.Point({x:5,extra:9}),{x:5});
assert.deepEqual(api.point({x:5,unused:true}),{x:5});
assert.throws(() => api.point({}),/field/);
assert.equal(api.notify({base:2,report(n){return this.base+n;}}),9);
assert.equal(api.apply(x => api.doubleIt(x)),12);
const fn=api.getFn(); assert.equal(fn(7),10); fn.release(); assert.throws(() => fn(7),TypeError);
assert.equal(await api.later(21),21);
assert.equal(await api.unwrap(Promise.resolve(14)),14);
await assert.rejects(api.unwrap(Promise.resolve('bad')),TypeError);
const hanging=api.unwrap(new Promise(() => {}));
if (Symbol.dispose) api[Symbol.dispose]();
api.dispose(); m.dispose();
assert.deepEqual(calls,[1,2,3,4]); assert.throws(() => m.text('x'),/disposed/);
await assert.rejects(hanging,/disposed/); await assert.rejects(m.load(),/disposed/);
const trapped = await import('./api.mjs?trap');
const t = await trapped.load({module:await WebAssembly.compile(fixture('api')),imports:{test:{guestTag,observe(){}}}});
const lost = t.unwrap(new Promise(() => {})); assert.throws(t.trap,WebAssembly.RuntimeError);
await assert.rejects(lost,WebAssembly.RuntimeError); assert.throws(() => t.host({}),/failed/);
const early=await import('./api.mjs?early'); early.dispose(); await assert.rejects(early.load(),/disposed/);
const mismatch=await import('./api.mjs?mismatch');
await assert.rejects(mismatch.load(fixture('app')),WebAssembly.LinkError);
await assert.rejects(mismatch.load(),/failed/);
const app=await import('./app.mjs');
assert.equal(await app.run(['a','b']),2); assert.equal(await app.run(),2); app.dispose();
const launch=spawnSync(process.execPath,[here('app.mjs').pathname,'a','b','c']);
assert.equal(launch.status,4,launch.stderr.toString());
if (process.env.WASM_JS_CJPM_RUNNER) {
  const cjpm=spawnSync(process.execPath,['--no-warnings','--no-turbo-fast-api-calls',
    process.env.WASM_JS_CJPM_RUNNER,here('app.mjs').pathname,'a','b']);
  assert.equal(cjpm.status,3,cjpm.stderr.toString());
  console.log('Wasm runner passed the adapter path and two arguments; exit 3');
}
const parallel=await (await import('./thread.mjs')).load();
assert.equal(parallel.parallel(37),37); assert.equal(parallel.parallel(23),23);
parallel.dispose();
const asyncModule=await import('./async.mjs');
if (typeof WebAssembly.Suspending==='function' && typeof WebAssembly.promising==='function') {
  const a=await asyncModule.load(); assert.equal(await a.ask(6),18); a.dispose();
  console.log('native JSPI suspend/resume passed');
} else { await assert.rejects(asyncModule.load(),/requires WebAssembly JSPI/); console.log('JSPI capability diagnostic passed'); }
// Run the actual worker entry in a second, process-free module realm.
// The queue deliberately delays delivery past the initial Wasm activation.
const {SourceTextModule,createContext} = await import('node:vm');
const {readFile} = await import('node:fs/promises');
const threaded = await readFile(here('window.mjs'),'utf8');
const url = 'https://example.test/pkg/window.mjs';
const imported = [];
let completed = 0, created = 0;
let finishBeforeJoin = false;
async function realm(location, globals) {
  const context = createContext({URL,TextEncoder,TextDecoder,WebAssembly,SharedArrayBuffer,Int32Array,setTimeout,clearTimeout,
    Atomics:{load:Atomics.load,store:Atomics.store,add:Atomics.add,notify:Atomics.notify}, Worker, ...globals});
  const mod = new SourceTextModule(threaded,{context,initializeImportMeta:m => { m.url=location; },
    importModuleDynamically:spec => { imported.push(spec); assert.fail(spec); }});
  await mod.link(spec => assert.fail(spec)); await mod.evaluate();
  return {api:mod.namespace,context};
}
class Worker {
  constructor(location,options) {
    ++created;
    assert.equal(location.href,url+'?cj-worker=1');
    assert.equal(options.type,'module');
    this.worker = realm(location.href,{
      WorkerGlobalScope:class { static [Symbol.hasInstance]() { return true; } },
      postMessage:data => {
        if (data.progress) return this.onmessage({data});
        assert.equal(data.__cjWorkerDone,this.tid,'completion tag must match the assigned task');
        // Even with terminal status, a stale completion must not unblock the current join.
        this.onmessage({data:{__cjWorkerDone:this.tid-1}});
        setTimeout(() => {
          ++completed;
          this.onmessage({data});
          this.onmessage({data}); // Duplicate must not pool twice.
        },0);
      }
    });
  }
  postMessage(data) {
    this.tid = data.tid;
    if (finishBeforeJoin) {
      // Publish the result before spawn returns, but deliver the completion tag later.
      core.wasi_thread_start(data.tid,data.arg);
      Atomics.store(data.status,0,1);
      this.worker.then(({context}) => context.postMessage({__cjWorkerDone:data.tid}));
      return;
    }
    setTimeout(async () => {
      const {context}=await this.worker;
      context.postMessage({progress:1});
      this.onmessage({data:{__cjWorkerDone:data.tid}}); // Still running.
      await new Promise(resolve => setTimeout(resolve,0));
      await context.onmessage({data});
    },0);
  }
  terminate() {}
}
const native = typeof WebAssembly.Suspending === 'function' && typeof WebAssembly.promising === 'function';
if (!native) {
  const unsupported = await realm(url,{document:{}});
  await assert.rejects(unsupported.api.load(fixture('thread')),/requires WebAssembly JSPI/);
}
// On hosts without JSPI, simulate only the suspending calls in the window.
// Both paths run the generated pool, worker entry and Future transport.
const wa = Object.create(WebAssembly), promised = new Set();
if (!native) wa.Suspending = function(fn) { return fn; };
wa.promising = fn => {
  promised.add(fn);
  return native ? WebAssembly.promising(fn) : async (...args) => fn(...args);
};
let core;
wa.instantiate = async (module,imports) => {
  const instance = await WebAssembly.instantiate(module,imports);
  core = instance.exports;
  if (native) return instance;
  const join = async n => {
    await imports.env.cjw_thread_join(imports.env.cjw_thread_spawn(n));
    return new Int32Array(core.memory.buffer)[0];
  };
  core = {...core,parallel:join,later:n => join(n)};
  return {exports:core};
};
const windowRealm = await realm(url,{document:{},WebAssembly:wa,Promise});
const instance = await windowRealm.api.load(fixture('thread'));
const joining = instance.parallel(37);
assert.equal(completed,0);
assert.equal(await joining,37,'progress must not complete a join');
assert.equal(completed,1,'wait for the matching completion tag');
assert.equal(await instance.parallel(23),23);
assert.equal(completed,2);
finishBeforeJoin = true;
assert.equal(await instance.parallel(31),31);
assert.equal(completed,3,'terminal status before join must still wait for the matching completion tag');
finishBeforeJoin = false;
assert.equal(created,1,'reuse the completed Worker');
const concurrent = Promise.all([instance.parallel(2),instance.parallel(2)]);
assert.equal(created,2,'concurrent jobs require distinct Workers');
await concurrent;
assert.ok(promised.has(core.later),'Future producer must use WebAssembly.promising');
assert.equal(await instance.later(41),42);
assert.equal(core.getCount(),41,'release the returned Future handle');
assert.ok(promised.has(core.id),'JSPromise producer must use WebAssembly.promising');
assert.equal(await instance.echo(Promise.resolve(19)),19);
instance.dispose();
console.log('JSPI window join, Worker reuse and Future transport passed');
assert.deepEqual(imported,[]);
console.log('Node '+process.version+' verified library, CLI, Wasm EH, worker spawn/join, transports and lifetimes');
"""

@Test
class WasmJsGenTest {
    @TestCase
    func staticArchiveSidecarsRetainExportsAndProviderAssets(): Unit {
        let dir = Directory.createTemp(".")
        try {
            let path = dir.join("libdep.a").toString()
            File.writeTo(path, [])
            File.writeTo(dir.join("host.mjs"), "export const value = 42;".toArray())
            File.writeTo(dir.join("extra.mjs"), "export {};".toArray())
            let archive = jsRecords(["features|jspi", "provider|p|dep|./host.mjs",
                "func|dep|answer|answer|exact_answer|Int32|0"])
            WasmJsBundleEmitter.EmitArchive(path, archive,
                [WasmJsAssetPackage("dep", dir.toString(), assets: ["extra.mjs"])])
            let deps = WasmJsDependencies()
            deps.Collect(["-L" + dir.toString(), "-ldep", path])
            @Assert(deps.records.size, 1)
            @Expect(deps.exports.contains("exact_answer"))
            let merged = MergeWasmJsRecords(jsRecords(["module|exe"]), [archive, deps.records[0]])
            @Expect(merged.features.contains("jspi"))
            @Expect(merged.mode, "exe")
            @Expect(merged.operations.size, 1)
            WasmJsBundleEmitter.EmitBundle(dir.join("entry.wasm").toString(), merged, deps.packages.toArray())
            @Expect(exists(dir.join("entry.providers/dep/extra.mjs")))
            @Expect(exists(dir.join("entry.providers/dep/host.mjs")))
        } finally { remove(dir, recursive: true) }
    }

    @TestCase
    func archiveTypeReferencesRequireTheirProducer(): Unit {
        let consumer = jsRecords(["type-ref|lib|Meter|Distance", "type-ref|lib|Pair|Pair",
            "func|app|convert|convert|convert|Pair|1|m|Distance"])
        let archive = WasmJsBundleEmitter.RuntimeFeatures(consumer, true, false)
        let producer = jsRecords(["export-class|lib|Meter|Distance|release",
            "export-struct|lib|Pair|Pair|make", "member|Pair|field|x|getX|Int32|0"])
        let merged = MergeWasmJsRecords(jsRecords([]), [archive, producer, producer])
        @Expect(merged.types.size, 2)
        @Expect(merged.features.contains("jspi"))
        @Expect(!merged.Serialize().contains("type-ref"))
        @Expect(merged.types["Distance"][0], "export-class")
        @Expect(merged.types["Pair"][0], "export-struct")
        @Expect(jsFails({ => MergeWasmJsRecords(consumer, []); () }, "unknown boundary type"))
        let wrong = jsRecords(["export-class|other|Meter|Distance|release", "export-struct|lib|Pair|Pair|make"])
        @Expect(jsFails({ => MergeWasmJsRecords(consumer, [wrong]); () }, "unresolved boundary type lib.Meter"))
    }

    @TestCase
    func mergedOverloadsUseTheProducerRepresentation(): Unit {
        let consumer = jsRecords(["type-ref|lib|Pair|Pair", "type-ref|lib|Meter|Meter", "overload-group|read",
            "func|app|first|read|readPair|Int32|1|p|Pair", "func|app|second|read|readMeter|Int32|1|m|Meter"])
        let producer = jsRecords(["export-struct|lib|Pair|Pair|make", "export-class|lib|Meter|Meter|release"])
        @Expect(jsFails({ => MergeWasmJsRecords(consumer, [producer]); () }, "ambiguous overload read"))
    }

    @TestCase
    func conflictingArchiveDeclarationsNameTheExport(): Unit {
        let first = jsRecords(["func|first|a|same|one|Int32|0"])
        let second = jsRecords(["func|second|b|same|two|Int32|0"])
        @Expect(jsFails({ => MergeWasmJsRecords(first, [second]); () }, "conflicting JavaScript export same"))
    }

    @TestCase
    func ReservedDeclarationBindings(): Unit {
        for (name in ["Instance","LoadOptions","CangjieWasmInitOptions","CangjieWasmInput",
            "ByteView","OwnedByteView","WasmPointer"]) {
            @Expect(jsFails({ => jsRecords(["func|pkg|f|" + name + "|entry|Unit|0"]); () }, "reserved"), true)
        }
    }

    @TestCase
    func BrowserCjHostSharedMemory(): Unit {
        let root = Directory.createTemp(".")
        try {
            let script = root.join("browser.mjs")
            // Hide the Node global while instantiating the adapter in a browser-like realm.
            let adapter = WasmJsAdapterGenerator.Generate(jsRecords([]), "app")
            let check = """
memory = new WebAssembly.Memory({initial:1,maximum:2,shared:true});
const sys = makeCjHost({stdin:'abc',args:['你'],env:{K:'值'}}, {memory,browserMain});
const view = new Uint8Array(memory.buffer);
if (sys.read(0,100,3) !== 3 || sys.read(0,100,3) !== 0 || sys.read(1,100,1) !== -8) throw Error('read');
const log = console.log;
console.log = text => { if (text !== 'abc') throw Error('wrong stdout'); };
if (sys.write(1,100,3) !== 3 || sys.write(3,100,3) !== -8) throw Error('write');
sys.print(100,3,1);
console.log = log;
if (sys.random_fill(120,3) !== 0 || view[122] !== 17) throw Error('random_fill');
if (sys.args_count() !== 1 || sys.args_len(0) !== 3 || sys.args_read(0,128) !== 3) throw Error('args');
if (sys.env_count() !== 1 || sys.env_len(0) !== 5 || sys.env_read(0,140) !== 5) throw Error('env');
if (sys.clock_wall_ns() <= 0n || sys.clock_mono_ns() < 0n) throw Error('clock');
if (sys.sleep_ms(0n) !== 0 || sys.sleep_ms(1n) !== -58) throw Error('sleep_ms');
try { sys.panic(128,3); throw Error('panic returned'); }
catch (e) { if (e.code !== 'GUEST_PANIC' || e.message !== '你') throw e; }
try { sys.exit(7); throw Error('exit returned'); }
catch (e) { if (e.code !== 'PROC_EXIT' || e.exitCode !== 7) throw e; }
"""
            File.writeTo(script, (adapter + check).toArray())
            let setup = """
globalThis.process = undefined;
const decode = TextDecoder.prototype.decode;
TextDecoder.prototype.decode = function(bytes) {
  if (bytes.buffer instanceof SharedArrayBuffer) throw Error('shared TextDecoder input');
  return decode.call(this,bytes);
};
Object.defineProperty(globalThis,'crypto',{value:{getRandomValues(bytes){
  if (bytes.buffer instanceof SharedArrayBuffer) throw Error('shared crypto input');
  return bytes.fill(17);
}}});
await import('./browser.mjs');
"""
            let runner = root.join("run.mjs")
            File.writeTo(runner, setup.toArray())
            let (rc, _, stderr) = executeWithOutput("node",[runner.toString()])
            println(String.fromUtf8(stderr))
            @Assert(rc,0)
        } finally { remove(root,recursive:true) }
    }

    @TestCase
    func RecordRoundTrip(): Unit {
        let api = jsRecords(jsFixture)
        let normalized = api.Serialize()
        @Expect(WasmJsExportRecord.Parse(normalized) == api,true)
        @Expect(jsRecords(["module|exe","features|threads|jspi"]) == jsRecords(["features|jspi|threads","module|exe"]),true)
        @Expect(WasmJsExportRecord.Parse(normalized.replace("\n","\r\n")).Serialize(), normalized)
        @Expect(jsRecords(["func|math|plus|add|exact.1|Int32|2|x|Int32|y|Int32"]).Serialize(),
            wasmJsHeader + "\nfunc\tmath\tplus\tadd\texact.1\tInt32\t2\tx\tInt32\ty\tInt32\n")
    }

    @TestCase
    func RejectsDuplicateExport(): Unit {
        let f = "func|demo|a|thing|one|Unit|0"
        @Expect(jsFails({ => jsRecords([f,"func|demo|b|thing|two|Unit|0"]); () }, "duplicate export thing"),true)
    }

    @TestCase
    func MalformedRecords(): Unit {
        @Expect(jsFails({ => WasmJsExportRecord.Parse(wasmJsHeader + "\n\n"); () },"empty record"),true)
        for (s in ["", "# cangjie-wasm-js-exports-v2", " " + wasmJsHeader]) {
            @Expect(jsFails({ => WasmJsExportRecord.Parse(s); () },"header"),true)
        }
        for (row in ["unknown|x","func|a|b|bad-name|z|Unit|0","func|a|b|default|z|Unit|0",
            "func|a|b|load|z|Unit|0","func|a|b|f|z|Unit|1","func|a|b|f|z|Option<>|0",
            "features|memory=2:1","features|threads|threads","provider|p|pkg|/absolute.mjs","provider|p|pkg|./../outside",
            "provider|p|pkg|file:secret","provider|p|pkg|C:secret","overload-group|absent","func|a|b|f|z|Unknown|0"]) {
            @Expect(jsFails({ => jsRecords([row]); () },"wasm32-js"),true)
        }
        @Expect(jsFails({ => jsRecords(["func|a|b|f|z|Unit|1|x|UInt32", "func|a|c|f|y|Unit|1|x|Float64",
            "overload-group|f"]); () },"ambiguous"),true)
        @Expect(jsFails({ => jsRecords(["export-class|a|C|C|release","member|C|method|release|f|Unit|0"]); () },"class member"),true)
    }

    @TestCase
    func DeclarationsAndEntrypoints(): Unit {
        let extra = ["func|demo|number|numberFn|n|Float32|3|class|Int16|_class|UInt16|z|Float64",
            "member|Counter|get|count|get|Int32|0","member|Counter|set|count|set|Unit|1|n|Int32"]
        let api = jsRecords(jsFixture.concat(extra))
        let ts = WasmJsDtsGenerator.Generate(api)
        for (fragment in ["text(x: string): string","bytes(x: Uint8Array | ArrayBuffer): Uint8Array",
            "tag(x: number): number","tag(x: boolean): boolean","getCount(): number","setCount(value: number): void",
            "getVersion(): number","optional(x: number | null | undefined): number | null | undefined",
            "constructor(value: number)","readonly value: number","  count: number","read(): number","release(): void",
            "report(n: number): number","  x: number","Promise<number>","big(x: bigint): bigint",
            "xs: Array<number>","host(x: object): object","WasmPointer<\"byte\">",
            "numberFn(_class: number, __class: number, z: number): number"]) {
            @Expect(ts.contains(fragment),true)
        }
        @Expect(ts.contains("setVersion"),false)
        @Expect(ts.contains("secret"),false)
        @Expect(ts.contains("function run("),false)
        let exeApi = jsRecords(["module|exe","features|threads|jspi"])
        @Expect(WasmJsDtsGenerator.Generate(exeApi).contains("function run("),true)
        let js = WasmJsAdapterGenerator.Generate(exeApi,"app")
        for (fragment in ["new WebAssembly.Suspending","WebAssembly.promising","new SharedArrayBuffer",
            "node:worker_threads","wasi_thread_start","cjw_thread_join","import.meta.url","export async function run"]) {
            @Expect(js.contains(fragment),true)
        }
    }

    @TestCase
    func ProviderBoundaries(): Unit {
        let temp = Directory.createTemp(".")
        let root = temp.join("pkg")
        let outDir = temp.join("out")
        Directory.create(root); Directory.create(outDir)
        let output = outDir.join("api.wasm").toString()
        let p = root.toString()
        try {
            File.writeTo(root.join("clock.mjs"),"export const n=2".toArray())
            File.writeTo(temp.join("private.mjs"),"outside".toArray())
            SymbolicLink.create(root.join("symlink.mjs"),to: temp.join("private.mjs"))
            SymbolicLink.create(root.join("dir-link"),to: temp)
            let record = jsRecords(["provider|clock|alpha|./clock.mjs","provider|builtin|alpha|node:fs"])
            for (bad in ["../private.mjs",temp.join("private.mjs").toString(),"C:/x.mjs","x\u{0}.mjs","symlink.mjs","dir-link/private.mjs"]) {
                @Expect(jsFails({ => WasmJsBundleEmitter.EmitBundle(output,record,
                    [WasmJsAssetPackage("alpha",p,assets:[bad])]) },"wasm32-js"),true)
            }
            let pkgs = [WasmJsAssetPackage("alpha",p,assets:["./clock.mjs"]),WasmJsAssetPackage("beta/2",p,assets:["clock.mjs"])]
            WasmJsBundleEmitter.EmitBundle(output,record,pkgs)
            let before = String.fromUtf8(File.readFrom(outDir.join("api.mjs")))
            @Expect(before.contains("./api.providers/alpha/clock.mjs"),true)
            @Expect(exists(outDir.join("api.providers/beta%2F2/clock.mjs")),true)
            @Expect(jsFails({ => WasmJsBundleEmitter.EmitBundle(output,record,
                [pkgs[0],WasmJsAssetPackage("alpha",temp.toString())]) },"conflicting"),true)
            @Expect(String.fromUtf8(File.readFrom(outDir.join("api.mjs"))),before)
            WasmJsBundleEmitter.EmitBundle(output,jsRecords([]),[])
            @Expect(exists(outDir.join("api.providers")),false)
            remove(outDir.join("api.mjs"))
            SymbolicLink.create(outDir.join("api.mjs"),to: temp.join("private.mjs"))
            @Expect(jsFails({ => WasmJsBundleEmitter.EmitBundle(output,record,pkgs) },"symlink"),true)
            @Expect(String.fromUtf8(File.readFrom(temp.join("private.mjs"))),"outside")
        } finally { remove(temp,recursive:true) }
    }

    @TestCase
    func GlobalImportsRoundTripAndMerge(): Unit {
        let record = jsRecords(jsGlobalFixture)
        @Expect(WasmJsExportRecord.Parse(record.Serialize()).Serialize(),record.Serialize())
        for (path in ["", "a..b", ".a", "a.", "a b", "a[0]", "a;b()", "a-b", "1a", "a.b\"]"]) {
            @Expect(jsFails({ => jsRecords(["global|g|demo|" + path]) },"invalid"),true)
        }
        @Expect(jsFails({ => jsRecords(["global|g|demo|a","global|g|demo|b"]) },"invalid global"),true)
        @Expect(jsFails({ => jsRecords(["provider|g|demo|./host.mjs","global|g|demo|a",
            "import|g|f|cangjie_js|f|Unit|0"]) },"ambiguous import owner"),true)
        @Expect(jsFails({ => jsRecords(["import|g|f|cangjie_js|f|Unit|0"]) },"import owner"),true)
        for (mode in ["get","set"]) {
            let row = if (mode == "get") { "Int32|0" } else { "Unit|1|n|Int32" }
            @Expect(jsFails({ => jsRecords(["global|g|demo|a","import|g|f|cangjie_js|f|${row}|as=${mode}"]) },
                "invalid provider operation"),true)
        }
        @Expect(jsFails({ => jsRecords(["provider|p|demo|./host.mjs","import|p|f|cangjie_js|f|Unit|1|n|Int32|as=write"]) },
            "invalid provider operation"),true)
        @Expect(jsFails({ => jsRecords(["global|g|demo|a","import|g|f|cangjie_js|f|Int32|1|n|Int32|as=write"]) },
            "invalid binding setter"),true)
        @Expect(jsFails({ => jsRecords(["global|g|demo|a","import|g|f()|cangjie_js|f|Unit|0"]) },"invalid"),true)
        // Archives keep their own global paths; an identical record is not repeated.
        let archives = [jsRecords(["global|g_a|a|Math","import|g_a|abs|cangjie_js|a_abs|Float64|1|n|Float64"]),
            jsRecords(["global|g_b|b|console","import|g_b|log|cangjie_js|b_log|Unit|1|text|String"])]
        let merged = MergeWasmJsRecords(jsRecords(["module|exe"]), archives.concat([archives[0]]))
        @Expect(merged.globals.size,2)
        @Expect(merged.operations.size,2)
        @Expect(merged.globals["g_a"][3],"Math")
        @Expect(merged.globals["g_b"][3],"console")
    }

    @TestCase
    func RejectsUnsafeGlobalNames(): Unit {
        for (path in ["Object.constructor", "host.__proto__", "Array.prototype", "class", "a.return", "eval"]) {
            @Expect(jsFails({ => jsRecords(["global|g|demo|" + path]) },"invalid global path"),true)
        }
        let accesses = ["Int32|0", "Int32|0|as=read", "Unit|1|n|Int32|as=write", "Int32|1|r|JSObject|as=get-property",
            "Unit|2|r|JSObject|n|Int32|as=set-property", "JSObject|0|as=construct", "Int32|1|r|JSObject|as=method",
            "Int32|0|as=static-method:Box"]
        for (name in ["__proto__", "constructor", "prototype", "eval"]) {
            for (access in accesses) {
                @Expect(jsFails({ => jsRecords(["global|g|demo|globalThis","import|g|${name}|cangjie_js|f|${access}"]) },
                    "unsafe JS property"),true)
            }
            @Expect(jsFails({ => jsRecords(["global|g|demo|a","import|g|f|cangjie_js|f|Int32|0|as=static-method:" + name]) },
                "unsafe JS property"),true)
        }
        for (name in ["__proto__", "constructor", "prototype"]) {
            for (access in ["Int32|0|as=read", "Int32|1|r|JSObject|as=get-property", "Unit|2|r|JSObject|n|Int32|as=set-property"]) {
                @Expect(jsFails({ => jsRecords(["provider|p|demo|./host.mjs","import|p|${name}|cangjie_js|f|${access}"]) },
                    "unsafe JS property"),true)
            }
        }
        // An exported class keeps its constructor member, and a module may export its own eval.
        jsRecords(["export-class|demo|Box|Box|release","member|Box|ctor|constructor|make|Box|0"])
        jsRecords(["provider|p|demo|./host.mjs","import|p|eval|cangjie_js|f|Int32|0|as=read"])
    }

    @TestCase
    func RejectsMalformedAccessorResults(): Unit {
        for ((owner, access, params) in [("g", "read", "0"), ("p", "read", "0"), ("p", "get", "0"),
            ("g", "get-property", "1|r|JSObject"), ("p", "get-property", "1|r|JSObject")]) {
            for (result in ["Unit", "Async<Int32>", "Async<Unit>"]) {
                @Expect(jsFails({ => jsRecords(["provider|p|demo|./host.mjs","global|g|demo|app",
                    "import|${owner}|x|cangjie_js|f|${result}|${params}|as=${access}"]) },"getter must return a value"),true)
            }
        }
        for ((owner, access, params) in [("g", "write", "1|n|Int32"), ("p", "set", "1|n|Int32"),
            ("g", "set-property", "2|r|JSObject|n|Int32")]) {
            @Expect(jsFails({ => jsRecords(["provider|p|demo|./host.mjs","global|g|demo|app",
                "import|${owner}|x|cangjie_js|f|Async<Unit>|${params}|as=${access}"]) },"setter"),true)
        }
    }

    @TestCase
    func GlobalImportsStayOutOfDeclarations(): Unit {
        let text = WasmJsDtsGenerator.Generate(jsRecords(["module|dylib","global|g|demo|hostOnlyNamespace",
            "import|g|hostOnlyFunction|cangjie_js|f|Int32|0","func|demo|visible|visible|v|Int32|0"]))
        @Expect(text.contains("visible"),true)
        @Expect(text.contains("hostOnly"),false)
    }

    @TestCase
    func RealNodeGlobalAccess(): Unit {
        let root = Directory.createTemp(".")
        try {
            File.writeTo(root.join("host.mjs"),"export const twice = n => n * 2;".toArray())
            WasmJsBundleEmitter.EmitBundle(root.join("globals.wasm").toString(),jsRecords(jsGlobalFixture),
                [WasmJsAssetPackage("demo",root.toString(),assets:[])])
            let adapter = String.fromUtf8(File.readFrom(root.join("globals.mjs")))
            for (code in ["eval(","new Function"]) { @Expect(adapter.contains(code),false) }
            let script = root.join("verify.mjs").toString()
            File.writeTo(script,(jsGlobalModule + jsGlobalNodeFixture).toArray())
            let (rc, stdout, stderr) = executeWithOutput("node",[script])
            println(String.fromUtf8(stdout) + String.fromUtf8(stderr))
            @Assert(rc,0)
        } finally { remove(root,recursive:true) }
    }

    @TestCase
    func BrowserModuleInputsAndStreaming(): Unit {
        let root = Directory.createTemp(".")
        try {
            File.writeTo(root.join("host.mjs"),"export const twice = n => n * 2;".toArray())
            WasmJsBundleEmitter.EmitBundle(root.join("globals.wasm").toString(),jsRecords(jsGlobalFixture),
                [WasmJsAssetPackage("demo",root.toString(),assets:[])])
            let adapter = String.fromUtf8(File.readFrom(root.join("globals.mjs")))
            for (literal in ["import('node:", "import(\"node:"]) { @Expect(adapter.contains(literal),false) }
            let script = root.join("browser.mjs").toString()
            File.writeTo(script,(jsGlobalModule + jsBrowserFixture).toArray())
            let (rc, stdout, stderr) = executeWithOutput("node",["--experimental-vm-modules",script])
            println(String.fromUtf8(stdout) + String.fromUtf8(stderr))
            @Assert(rc,0)
        } finally { remove(root,recursive:true) }
    }

    @TestCase
    func RealNodeBundle(): Unit {
        let root = Directory.createTemp(".")
        try {
            File.writeTo(root.join("dep.mjs"),"export const factor=2;".toArray())
            File.writeTo(root.join("host.mjs"),("import {factor} from './dep.mjs';\n" +
                "export function twice(x){if(x===13)throw Error('provider failure');return x*factor;}\n" +
                "export async function triple(n){await Promise.resolve();return n*3;}").toArray())
            let pkgs = [WasmJsAssetPackage("demo",root.toString(),assets:["dep.mjs"])]
            WasmJsBundleEmitter.EmitBundle(root.join("api.wasm").toString(),jsRecords(jsFixture),pkgs)
            WasmJsBundleEmitter.EmitBundle(root.join("app.wasm").toString(),wasmJsHeader,[],mode:"exe")
            WasmJsBundleEmitter.EmitBundle(root.join("thread.wasm").toString(),jsRecords(["features|threads|memory=1:2",
                "func|demo|parallel|parallel|parallel|Int32|1|n|Int32"]).Serialize(),[],threads:true)
            WasmJsBundleEmitter.EmitBundle(root.join("window.wasm").toString(),jsRecords(["features|threads|memory=1:2",
                "func|demo|parallel|parallel|parallel|Int32|1|n|Int32",
                "func|demo|echo|echo|id|JSPromise<Int32>|1|p|JSPromise<Int32>",
                "func|demo|later|later|later|Future<Int32>|1|n|Int32",
                "future-result|later|id|futureValue|setCount"]).Serialize(),[],jspi:true)
            let ts = String.fromUtf8(File.readFrom(root.join("window.d.mts")))
            @Expect(ts.contains("parallel(n: number): Promise<number>"))
            @Expect(ts.contains("later(n: number): Promise<number>"))
            @Expect(ts.contains("Response | Promise<Response>"))
            WasmJsBundleEmitter.EmitBundle(root.join("async.wasm").toString(),jsRecords(["features|jspi",
                "provider|p|demo|./host.mjs","import|p|triple|host|async|Async<Int32>|1|n|Int32",
                "func|demo|ask|ask|ask|Async<Int32>|1|n|Int32"]),pkgs)
            let script = root.join("verify.mjs").toString()
            File.writeTo(script,jsNodeFixture.toArray())
            func runNode(node: String,args: Array<String>) {
                let (rc, stdout, stderr) = executeWithOutput(node,args)
                println(String.fromUtf8(stdout) + String.fromUtf8(stderr))
                @Assert(rc,0)
            }
            runNode("node",["--experimental-vm-modules",script])
            if (let Some(node) <- getVariable("WASM_JS_JSPINODE")) {
                runNode(node,["--experimental-vm-modules","--experimental-wasm-jspi",script])
            }
            if (let Some(tsc) <- getVariable("WASM_JS_TSC")) {
                File.writeTo(root.join("consumer.mts"),"""
import init, {load, tag, Counter, type Point, type Reporter, type Answer} from './api.mjs';
import run from './app.mjs';
await init();
const x: number = tag(2);
const y: boolean = tag(true);
const p: Point = {x};
const reporter: Reporter = {report(n) {return n;}};
const i = await load();
const c: Counter = new i.Counter(x);
const a: Answer = i.later(reporter.report(p.x));
c.release();
i.getFn().release();
await run(['a']);
""".toArray())
                runNode("node",[tsc,"--version"])
                runNode("node",[tsc,"--noEmit","--strict","--target","ES2022","--module","NodeNext",
                    root.join("consumer.mts").toString()])
            }
        } finally { remove(root,recursive:true) }
    }

    @TestCase
    func ThreadedBundleReadsLinkedWasmSharedMemoryLimits(): Unit {
        let root = Directory.createTemp(".")
        try {
            // Minimal valid Wasm module importing shared memory env.memory (min=17, max=512).
            // Section 2 (Import): count=1, mod="env", name="memory", kind=0x02 (memory),
            // flags=0x03 (hasMax|shared), min=17 (0x11), max=512 (ULEB128: 0x80 0x04).
            let wasm17: Array<UInt8> = [
                0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x01u8, 0x00u8, 0x00u8, 0x00u8,
                0x02u8, 0x11u8, 0x01u8,
                0x03u8, b'e', b'n', b'v',
                0x06u8, b'm', b'e', b'm', b'o', b'r', b'y',
                0x02u8, 0x03u8, 0x11u8, 0x80u8, 0x04u8
            ]
            let p17 = root.join("thr17.wasm").toString()
            File.writeTo(p17, wasm17)
            WasmJsBundleEmitter.EmitBundle(p17, wasmJsHeader, [], mode: "exe", threads: true, manifest: true)
            let mjs17 = String.fromUtf8(File.readFrom(root.join("thr17.mjs")))
            @Assert(mjs17.contains("const initialPages = 17, maximumPages = 512;"), true)

            // Larger static data requiring min=128 (ULEB128: 0x80 0x01), max=512 (0x80 0x04).
            let wasm128: Array<UInt8> = [
                0x00u8, 0x61u8, 0x73u8, 0x6Du8, 0x01u8, 0x00u8, 0x00u8, 0x00u8,
                0x02u8, 0x12u8, 0x01u8,
                0x03u8, b'e', b'n', b'v',
                0x06u8, b'm', b'e', b'm', b'o', b'r', b'y',
                0x02u8, 0x03u8, 0x80u8, 0x01u8, 0x80u8, 0x04u8
            ]
            let p128 = root.join("thr128.wasm").toString()
            File.writeTo(p128, wasm128)
            WasmJsBundleEmitter.EmitBundle(p128, wasmJsHeader, [], mode: "exe", threads: true, manifest: true)
            let mjs128 = String.fromUtf8(File.readFrom(root.join("thr128.mjs")))
            @Assert(mjs128.contains("const initialPages = 128, maximumPages = 512;"), true)

            // Sidecar with features\tthreads (and threads: false) also reads linked .wasm limits.
            let pSidecar = root.join("thr_sidecar.wasm").toString()
            File.writeTo(pSidecar, wasm128)
            WasmJsBundleEmitter.EmitBundle(pSidecar, wasmJsHeader + "\nfeatures\tthreads", [], manifest: true)
            let mjsSidecar = String.fromUtf8(File.readFrom(root.join("thr_sidecar.mjs")))
            @Assert(mjsSidecar.contains("const initialPages = 128, maximumPages = 512;"), true)

            // Fallback without a .wasm file on disk uses safe default >= 17 pages (32:512).
            let pFallback = root.join("thr_fallback.wasm").toString()
            WasmJsBundleEmitter.EmitBundle(pFallback, wasmJsHeader, [], mode: "exe", threads: true, manifest: true)
            let mjsFallback = String.fromUtf8(File.readFrom(root.join("thr_fallback.mjs")))
            @Assert(mjsFallback.contains("const initialPages = 32, maximumPages = 512;"), true)
        } finally { remove(root, recursive: true) }
    }
}
