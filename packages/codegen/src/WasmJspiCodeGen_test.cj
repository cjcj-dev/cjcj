package cjcj::codegen

import cjcj::option.{WasmJsBinding, WasmJsInterop}
import std.env.getVariable
import std.fs.{Directory, File, remove}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmJspiCodeGenTest {
    private static const SOURCE = "target triple = \"wasm32-unknown-unknown\"\n" +
        "%Unit = type {}\n" +
        "@table = global ptr @host\n" +
        "@counter = global i32 10\n" +
        "@box_ti = global [56 x i8] [i8 0, i8 0, i8 0, i8 0, i8 -128, i8 0, i8 0, i8 0, i8 16, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0]\n" +
        "declare i32 @host(i32)\n" +
        "declare void @sync_reenter()\n" +
        "declare i32 @ext_helper(i32)\n" +
        "declare ptr @cjw_alloc(i32, i32)\n" +
        "define i32 @helper(i32 %n) { %a = call i32 @host(i32 %n) ret i32 %a }\n" +
        "define i32 @guest(i32 %n) { %a = call i32 @helper(i32 %n) %b = call i32 @plain(i32 %a) ret i32 %b }\n" +
        "define i32 @plain(i32 %n) { %a = add i32 %n, 1 ret i32 %a }\n" +
        "define void @action(ptr sret(%Unit) %s) { %a = call i32 @helper(i32 7) ret void }\n" +
        "define i32 @indirect_guest(i32 %n) { %fp = load ptr, ptr @table %a = call i32 %fp(i32 %n) ret i32 %a }\n" +
        "define i32 @apply(ptr %cb, i32 %n) { %r = call i32 %cb(i32 %n) ret i32 %r }\n" +
        "define i32 @closure_guest(i32 %n) {\n" +
        "  %a = call i32 @apply(ptr @helper, i32 %n)\n" +
        "  %b = call i32 @apply(ptr @plain, i32 %a)\n" +
        "  ret i32 %b\n" +
        "}\n" +
        "define i32 @cross_guest(i32 %n) { %a = call i32 @ext_helper(i32 %n) ret i32 %a }\n" +
        "define i32 @sync_guest(i32 %n) {\n" +
        "  call void @sync_reenter()\n" +
        "  %a = call i32 @helper(i32 %n)\n" +
        "  ret i32 %a\n" +
        "}\n" +
        "define ptr @make_box() { %p = call ptr @cjw_alloc(i32 16, i32 8) store ptr @box_ti, ptr %p ret ptr %p }\n" +
        "define i32 @deep_stack(i32 %depth) {\n" +
        "  %buf = alloca [8192 x i8], align 16\n" +
        "  store volatile i8 42, ptr %buf\n" +
        "  %done = icmp eq i32 %depth, 0\n" +
        "  br i1 %done, label %ret, label %rec\n" +
        "rec:\n" +
        "  %next = sub i32 %depth, 1\n" +
        "  %r = call i32 @deep_stack(i32 %next)\n" +
        "  ret i32 %r\n" +
        "ret:\n" +
        "  %v = load volatile i8, ptr %buf\n" +
        "  %z = zext i8 %v to i32\n" +
        "  ret i32 %z\n" +
        "}\n" +
        "define i32 @huge_frame() {\n" +
        "  %buf = alloca [2097152 x i8], align 16\n" +
        "  store volatile i32 3735928559, ptr %buf\n" +
        "  %v = load volatile i32, ptr %buf\n" +
        "  ret i32 %v\n" +
        "}\n" +
        "define i32 @dyn_frame(i32 %n) {\n" +
        "  %buf = alloca i8, i32 %n, align 16\n" +
        "  store volatile i32 -889275714, ptr %buf\n" +
        "  %v = load volatile i32, ptr %buf\n" +
        "  ret i32 %v\n" +
        "}\n"

    // Separate compilation unit representing another package compiled with --wasm-stack-switching.
    private static const EXT_PKG_SOURCE = "target triple = \"wasm32-unknown-unknown\"\n" +
        "declare i32 @host2(i32)\n" +
        "define i32 @ext_helper(i32 %n) {\n" +
        "  %a = call i32 @host2(i32 %n)\n" +
        "  %b = add i32 %a, 5\n" +
        "  ret i32 %b\n" +
        "}\n"

    private func emit(stackSwitching: Bool): String {
        var text = ""
        try (context = LLVMContextHandle(unsafe { LLVMContextCreate() }),
            buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(SOURCE).getOrThrow()) {
            let parsed = LLVMParseIRModule(context, buffer)
            @Assert(parsed.ok)
            try (module = parsed.module) {
                EmitWasmJsInterop(module, WasmJsInterop("", ["bindings"], [
                    WasmJsBinding("import", "host", "exact_host", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("import", "sync_reenter", "sync_reenter", "Unit", []),
                    WasmJsBinding("func", "guest", "exact_guest", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("func", "action", "exact_action", "Unit", [], suspends: true),
                    WasmJsBinding("func", "indirect_guest", "exact_indirect", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("func", "closure_guest", "exact_closure", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("func", "cross_guest", "exact_cross", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("func", "sync_guest", "exact_sync", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("func", "deep_stack", "exact_deep", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("func", "huge_frame", "exact_huge", "Int32", [], suspends: true),
                    WasmJsBinding("func", "dyn_frame", "exact_dyn", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("func", "plain", "exact_plain", "Int32", ["Int32"]),
                    WasmJsBinding("func", "make_box", "exact_make_box", "Box", []),
                    WasmJsBinding("get", "counter", "read_counter", "Int32", []),
                    WasmJsBinding("set", "counter", "write_counter", "Unit", ["Int32"]),
                    WasmJsBinding("identity", "make_box", "box_identity", "UInt32", ["Box"]),
                    WasmJsBinding("release", "make_box", "box_release", "Unit", ["Box"])],
                    classTypes: ["Box"]),
                    { _ => () }, stackSwitching: stackSwitching)
                let verification = VerifyModule(module)
                @Expect(verification.message, "")
                @Assert(verification.ok)
                text = module.PrintToString()
            }
        }
        return text
    }

    private func emitExtPkg(stackSwitching: Bool): String {
        var text = ""
        try (context = LLVMContextHandle(unsafe { LLVMContextCreate() }),
            buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(EXT_PKG_SOURCE).getOrThrow()) {
            let parsed = LLVMParseIRModule(context, buffer)
            @Assert(parsed.ok)
            try (module = parsed.module) {
                EmitWasmJsInterop(module, WasmJsInterop("", ["extpkg"], [
                    WasmJsBinding("import", "host2", "exact_host", "Int32", ["Int32"], suspends: true)]),
                    { _ => () }, stackSwitching: stackSwitching)
                let verification = VerifyModule(module)
                @Expect(verification.message, "")
                @Assert(verification.ok)
                text = module.PrintToString()
            }
        }
        return text
    }

    // The body of the definition of `symbol`, or "" when there is none.
    private func definition(text: String, symbol: String): String {
        for (part in text.split("\ndefine ")) {
            if (part.contains("@" + symbol + "(") && part.split("\n")[0].contains("@" + symbol + "(")) {
                return part.split("\n}")[0]
            }
        }
        return ""
    }

    @TestCase
    func defaultLoweringNeverUsesTheMultiStackAbi(): Unit {
        let text = emit(false)
        for (name in ["cjw_jspi", "cjw_reactor", ".jspi", "@malloc", "cj.wasm.stack_switching"]) {
            @Expect(text.contains(name), false)
        }
        @Expect(definition(text, "exact_guest").contains("call i32 @guest(i32"))
        @Expect(definition(text, "helper").contains("call i32 @host(i32"))
        @Expect(definition(text, "exact_action").contains("alloca %Unit"))
        @Expect(definition(text, "read_counter").contains("load i32, ptr @counter"))
        @Expect(definition(text, "write_counter").contains("store i32"))
    }

    @TestCase
    func suspendingExportsEnterThroughAFramelessStub(): Unit {
        let text = emit(true)
        @Expect(text.contains("cj.wasm.stack_switching"))
        for (symbol in ["exact_guest", "exact_action", "exact_indirect", "exact_closure", "exact_cross"]) {
            let stub = definition(text, symbol)
            @Expect(stub.contains("call void @cjw_jspi_entry(ptr @" + symbol + ".jspi.body"))
            @Expect(stub.contains("call i32 @cjw_reactor_state()"))
            @Expect(stub.contains("alloca"), false)
            @Expect(stub.contains(".jspi.managed"), false)
            let guarded = definition(text, symbol + ".jspi.guarded")
            @Expect(guarded.contains("call void @cjw_reactor_fiber_call(ptr "))
            @Expect(definition(text, symbol + ".jspi.body").contains("call void @cjw_call_with_cleanup("))
        }
        @Expect(definition(text, "exact_action.jspi.managed").contains("alloca %Unit"))
        @Expect(definition(text, "exact_action.jspi.managed").contains("sret(%Unit)"))
        @Expect(definition(text, "cjw_js.release").contains("call void @free(ptr "))
    }

    @TestCase
    func theOwnerReachesDirectIndirectClosureAndCrossPackageCalls(): Unit {
        let text = emit(true)
        // Direct call chain
        @Expect(definition(text, "exact_guest.jspi.managed").contains("call i32 @guest.jspi(i32 %0, ptr %1)"))
        @Expect(definition(text, "guest.jspi").contains("call i32 @helper.jspi(i32 %n, ptr %jspi.owner)"))
        @Expect(definition(text, "guest.jspi").contains("call i32 @plain(i32 %a)"))
        @Expect(definition(text, "helper.jspi").contains("call i32 @exact_host.jspi.fiber(i32 %n, ptr %jspi.owner)"))
        @Expect(definition(text, "exact_host.jspi.fiber").contains("call void @cjw_jspi_fiber_call(ptr %1, ptr @exact_host.jspi.adapter"))
        let adapter = definition(text, "exact_host.jspi.adapter")
        @Expect(adapter.contains("call i32 @host(i32"))
        @Expect(adapter.contains("alloca"), false)

        // Indirect table call & closure/callback propagation via immutable pair lookup
        @Expect(definition(text, "indirect_guest.jspi").contains("call ptr @__cjw_jspi_lookup_owned(ptr %fp)"))
        @Expect(definition(text, "apply.jspi").contains("call ptr @__cjw_jspi_lookup_owned(ptr %cb)"))
        @Expect(definition(text, "closure_guest.jspi").contains("call i32 @apply.jspi(ptr @helper, i32 %n, ptr %jspi.owner)"))
        @Expect(text.contains("{ ptr @exact_host.jspi.legacy, ptr @exact_host.jspi.fiber }"))
        @Expect(text.contains("{ ptr @helper, ptr @helper.jspi }"))

        // Cross-package propagation: caller uses weak fallback, callee pkg defines strong .jspi
        @Expect(definition(text, "cross_guest.jspi").contains("call i32 @ext_helper.jspi(i32 %n, ptr %jspi.owner)"))
        @Expect(text.contains("define weak i32 @ext_helper.jspi(i32 %0, ptr %1)"))
        let extText = emitExtPkg(true)
        @Expect(extText.contains("define i32 @ext_helper.jspi(i32 %n, ptr %jspi.owner)"))
        @Expect(definition(extText, "ext_helper.jspi").contains("call i32 @exact_host.jspi.fiber(i32 %n, ptr %jspi.owner)"))
    }

    @TestCase
    func ownerlessCallsTakeTheLegacyPath(): Unit {
        let text = emit(true)
        @Expect(definition(text, "helper").contains("call i32 @exact_host.jspi.legacy(i32 %n)"))
        @Expect(definition(text, "exact_host.jspi.legacy").contains("call void @cjw_jspi_call(ptr @exact_host.jspi.adapter"))
        @Expect(text.contains("@table = global ptr @exact_host.jspi.legacy"))
        @Expect(text.contains("\"wasm-import-name\"=\"exact_host\""))
    }

    @TestCase
    func ordinaryAccessorAndLifecycleExportsGuardReentryWithoutMalloc(): Unit {
        let text = emit(true)
        for (symbol in ["exact_plain", "read_counter", "write_counter", "box_identity", "box_release"]) {
            let stub = definition(text, symbol)
            @Expect(stub.contains("call i32 @cjw_jspi_stack_limit()"))
            @Expect(stub.contains("call i32 @cjw_reactor_state()"))
            @Expect(stub.contains("@" + symbol + ".jspi.host("))
            @Expect(stub.contains("@malloc"), false)
            @Expect(stub.contains("cjw_jspi_entry"), false)
            @Expect(stub.contains("alloca"), false)
            let host = definition(text, symbol + ".jspi.host")
            @Expect(host.contains("call void @cjw_reactor_call(ptr @" + symbol + ".jspi.run"))
            @Expect(host.contains("@malloc"), false)
        }
    }

    // The contract constrains machine code, so check what llc really emits
    // (including after cj-wasm-roots when WASM_JS_PASS_PLUGIN is provided).
    @TestCase
    func hostSideMachineCodeNeverMovesTheStackPointer(): Unit {
        let bin = match (getVariable("WASM_JS_LLVM_BIN")) { case Some(v) => v case None => return }
        let plugin = getVariable("WASM_JS_PASS_PLUGIN")
        let root = Directory.createTemp(".")
        try {
            let src = root.join("jspi.ll").toString()
            File.writeTo(src, emit(true).toArray())
            let input = if (let Some(p) <- plugin) {
                let lowered = root.join("jspi.roots.ll").toString()
                let (rc, _, err) = executeWithOutput(bin + "/opt",
                    ["-load-pass-plugin=" + p, "-passes=cj-wasm-roots,cj-wasm-lower-addrspace", "-S", src, "-o", lowered])
                @Expect(String.fromUtf8(err), "")
                @Assert(rc, 0)
                lowered
            } else { src }
            for (level in ["-O0", "-O2"]) {
                let (rc, out, err) = executeWithOutput(bin + "/llc",
                    ["-mtriple=wasm32-unknown-unknown", level, input, "-o", "-"])
                @Expect(String.fromUtf8(err), "")
                @Assert(rc, 0)
                let text = String.fromUtf8(out)
                func movesStack(symbol: String): Bool {
                    let body = text.split("\n" + symbol + ":")
                    @Assert(body.size, 2)
                    return body[1].split("end_function")[0].contains("__stack_pointer")
                }
                for (symbol in ["exact_guest", "exact_action", "exact_plain", "read_counter",
                    "write_counter", "box_identity", "box_release", "exact_host.jspi.adapter",
                    "__cjw_jspi_lookup_owned"]) {
                    @Expect(movesStack(symbol), false)
                }
                @Expect(movesStack("exact_host.jspi.fiber"), true)
                @Expect(movesStack("exact_plain.jspi.host"), true)
            }
        } finally { remove(root, recursive: true) }
    }

    // Runs the lowered guest (plus a separately compiled second package archive)
    // on the real W2 runtime in Node 23.
    @TestCase
    func overlappingCallsIndirectCrossPackageReentryAndStackBounds(): Unit {
        let (bin, runtime, libc) = match ((getVariable("WASM_JS_LLVM_BIN"), getVariable("WASM_JSPI_RUNTIME"),
            getVariable("WASM_JSPI_LIBC"))) {
            case (Some(a), Some(b), Some(c)) => (a, b, c)
            case _ => return
        }
        let plugin = getVariable("WASM_JS_PASS_PLUGIN")
        let root = Directory.createTemp(".")
        try {
            let src = root.join("jspi.ll").toString()
            let extSrc = root.join("ext.ll").toString()
            let obj = root.join("jspi.o").toString()
            let extObj = root.join("ext.o").toString()
            let extLib = root.join("libextpkg.a").toString()
            let wasm = root.join("jspi.wasm").toString()
            File.writeTo(src, emit(true).toArray())
            File.writeTo(extSrc, emitExtPkg(true).toArray())
            func run(command: String, args: Array<String>) {
                let (rc, out, err) = executeWithOutput(command, args)
                if (rc != 0) { throw IllegalStateException(command + ": " + String.fromUtf8(err)) }
                print(String.fromUtf8(out))
            }
            let srcIn = if (let Some(p) <- plugin) {
                let lowered = root.join("jspi.roots.ll").toString()
                run(bin + "/opt", ["-load-pass-plugin=" + p, "-passes=cj-wasm-roots,cj-wasm-lower-addrspace",
                    "-S", src, "-o", lowered])
                lowered
            } else { src }
            let extIn = if (let Some(p) <- plugin) {
                let lowered = root.join("ext.roots.ll").toString()
                run(bin + "/opt", ["-load-pass-plugin=" + p, "-passes=cj-wasm-roots,cj-wasm-lower-addrspace",
                    "-S", extSrc, "-o", lowered])
                lowered
            } else { extSrc }
            run(bin + "/llc", ["-mtriple=wasm32-unknown-unknown", "-filetype=obj", srcIn, "-o", obj])
            run(bin + "/llc", ["-mtriple=wasm32-unknown-unknown", "-filetype=obj", extIn, "-o", extObj])
            run(bin + "/llvm-ar", ["rcs", extLib, extObj])
            run(bin + "/wasm-ld", ["--no-entry", "--export-memory", "--max-memory=33554432", "--export=_initialize",
                "--export=__stack_pointer", "--export=helper", "--export=cjw_dispose", "--export=malloc", "--export=free",
                obj, extLib, runtime, libc, "-o", wasm])
            let hasStackChecks = if (plugin.isSome()) { "1" } else { "0" }
            run("node", ["--experimental-wasm-jspi", "--no-warnings", "--input-type=module", "-e", #"
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { WASI } from 'node:wasi';
const bytes = readFileSync(process.argv[1]);
async function boot(hooks = {}) {
  const wasi = new WASI({ version: 'preview1' });
  const parked = new Map();
  const exact_host = new WebAssembly.Suspending(n => {
    hooks.duringHost?.();
    const gate = Promise.withResolvers();
    parked.set(n, gate);
    return gate.promise;
  });
  const sync_reenter = () => { hooks.onSyncReenter?.(); };
  const { instance } = await WebAssembly.instantiate(bytes,
    { ...wasi.getImportObject(), cangjie_js: { exact_host, sync_reenter } });
  wasi.initialize(instance);
  return { instance, e: instance.exports, parked };
}
const hooks = {};
const { e, parked } = await boot(hooks);
const sp = e.__stack_pointer.value;
const guest = WebAssembly.promising(e.exact_guest);
const action = WebAssembly.promising(e.exact_action);
const indirect = WebAssembly.promising(e.exact_indirect);
const closure = WebAssembly.promising(e.exact_closure);
const cross = WebAssembly.promising(e.exact_cross);
const syncGuest = WebAssembly.promising(e.exact_sync);
const deep = WebAssembly.promising(e.exact_deep);
const dyn = WebAssembly.promising(e.exact_dyn);
const stack = () => assert.equal(e.__stack_pointer.value, sp, 'host stack must be restored');

// 1. Overlapping direct calls settle out of order
const order = [];
const calls = [1, 2, 3].map(n => guest(n).then(v => { order.push(n); return v; }));
assert.deepEqual([...parked.keys()], [1, 2, 3], 'all three calls must be parked together');
stack();
assert.equal(e.exact_plain(41), 42, 'an ordinary export runs while fibers are parked');
for (const n of [2, 3, 1]) { parked.get(n).resolve(n * 100); await calls[n - 1]; stack(); }
assert.deepEqual(order, [2, 3, 1]);
assert.deepEqual(await Promise.all(calls), [101, 201, 301]);
parked.clear();

// 2. Indirect function-table calls carry owner and overlap cleanly
const ind1 = indirect(11), ind2 = indirect(12);
assert.deepEqual([...parked.keys()], [11, 12], 'indirect calls must park on separate fibers');
stack();
parked.get(12).resolve(120); assert.equal(await ind2, 120);
parked.get(11).resolve(110); assert.equal(await ind1, 110);
stack();
parked.clear();

// 3. Closure/callback calls carry owner AND fall back cleanly for non-suspending callbacks
const cl1 = closure(21), cl2 = closure(22);
assert.deepEqual([...parked.keys()], [21, 22], 'closure calls must park on separate fibers');
stack();
parked.get(22).resolve(220); assert.equal(await cl2, 221);
parked.get(21).resolve(210); assert.equal(await cl1, 211);
stack();
parked.clear();

// 4. Cross-package calls (separate .o in libextpkg.a) carry owner and overlap cleanly
const cp1 = cross(31), cp2 = cross(32);
assert.deepEqual([...parked.keys()], [31, 32], 'cross-package calls must park on separate fibers');
stack();
parked.get(32).resolve(320); assert.equal(await cp2, 325);
parked.get(31).resolve(310); assert.equal(await cp1, 315);
stack();
parked.clear();

// 5. Synchronous reentry while fiber is active must trap on ALL 5 non-suspending export kinds + raw helper
const handle = e.exact_make_box();
assert.notEqual(handle, 0);
const origId = e.box_identity(handle);
assert.notEqual(origId, 0);
e.write_counter(123);
assert.equal(e.read_counter(), 123);
let reenterChecks = 0;
const preReenterPtr = e.malloc(16); e.free(preReenterPtr);
hooks.onSyncReenter = () => {
  for (let i = 0; i < 200; i++) {
    assert.throws(() => e.exact_plain(1), WebAssembly.RuntimeError);
  }
  assert.throws(() => e.read_counter(), WebAssembly.RuntimeError);
  assert.throws(() => e.write_counter(999), WebAssembly.RuntimeError);
  assert.throws(() => e.box_identity(handle), WebAssembly.RuntimeError);
  assert.throws(() => e.box_release(handle), WebAssembly.RuntimeError);
  assert.throws(() => e.helper(99), WebAssembly.RuntimeError);
  reenterChecks++;
};
const syncCall = syncGuest(41);
assert.equal(reenterChecks, 1);
// While fiber is parked, all 5 non-suspending exports succeed and state is intact!
assert.equal(e.read_counter(), 123, 'rejected set must not mutate global');
assert.equal(e.box_identity(handle), origId, 'rejected release must not drop handle');
e.write_counter(456);
assert.equal(e.read_counter(), 456);
e.box_release(handle);
parked.get(41).resolve(410);
assert.equal(await syncCall, 410);
const postReenterPtr = e.malloc(16); e.free(postReenterPtr);
assert.equal(postReenterPtr, preReenterPtr, 'rejected ordinary reentry must not leak heap blocks');
stack();
parked.clear();

// 6. Promise rejection cleanup (heap release verified) & Unit sret & nested promising export
const survivor = guest(4), unit = action(), error = new Error('host rejection');
// Warm up fiber + heap block once, then assert 200 rejections do not drift malloc
{
  const warm = guest(5);
  parked.get(5).reject(error);
  await assert.rejects(warm, x => x === error);
}
const preRejectPtr = e.malloc(16); e.free(preRejectPtr);
for (let i = 0; i < 200; i++) {
  const rejected = guest(5);
  parked.get(5).reject(error);
  await assert.rejects(rejected, x => x === error);
  stack();
}
const postRejectPtr = e.malloc(16); e.free(postRejectPtr);
assert.equal(postRejectPtr, preRejectPtr, 'rejected suspending export must release call block on unwind');
parked.get(7).resolve(0);
assert.equal(await unit, undefined);

let nested;
hooks.duringHost = () => { hooks.duringHost = undefined; nested = guest(6); };
const outer = guest(8);
parked.get(8).resolve(80);
assert.equal(await outer, 81);
parked.get(6).resolve(60);
assert.equal(await nested, 61);

// 7. Non-overflowing fiber frames succeed on the main instance
if (process.argv[2] === '1') {
  assert.equal(await deep(10), 42, 'small recursion fits on fiber stack');
  assert.equal((await dyn(64)) >>> 0, 0xCAFEBABE, 'small dynamic alloca succeeds on fiber');
  stack();
}

parked.get(4).resolve(40);
assert.equal(await survivor, 41, 'sibling parked fiber must survive catchable exits intact');
stack();

// 8. Ownerless call still suspends on host stack when no fiber is active
const legacy = WebAssembly.promising(e.helper)(9);
parked.get(9).resolve(90);
assert.equal(await legacy, 90, 'an ownerless call still suspends on the thread stack');

// 9. Disposed reactor traps on both ordinary and suspending exports before allocating
e.cjw_dispose();
assert.throws(() => e.exact_plain(1), WebAssembly.RuntimeError);
assert.throws(() => e.read_counter(), WebAssembly.RuntimeError);
await assert.rejects(guest(99), WebAssembly.RuntimeError);

// 10. Fatal fiber stack-violation checks (separate instances because Wasm traps are fatal)
if (process.argv[2] === '1') {
  const countWord = (mem, word) => {
    const view = new Uint32Array(mem.buffer);
    let hits = 0;
    for (let i = 0; i < view.length; i++) { if (view[i] === word) hits++; }
    return hits;
  };
  {
    const { e: e1 } = await boot();
    await assert.rejects(WebAssembly.promising(e1.exact_deep)(200), WebAssembly.RuntimeError,
      'deep recursion must trap at stack limit');
  }
  {
    const { e: e2 } = await boot();
    assert.equal(countWord(e2.memory, 0xDEADBEEF), 0);
    await assert.rejects(WebAssembly.promising(e2.exact_huge)(), WebAssembly.RuntimeError,
      '2 MiB frame must trap before writing');
    assert.equal(countWord(e2.memory, 0xDEADBEEF), 0, 'huge frame must not write any slot before trapping');
  }
  for (const badSize of [2097152, 0xFFFFFF00 >>> 0]) {
    const { e: e3 } = await boot();
    assert.equal(countWord(e3.memory, 0xCAFEBABE), 0);
    await assert.rejects(WebAssembly.promising(e3.exact_dyn)(badSize), WebAssembly.RuntimeError,
      'oversized/wrapping dynamic alloca must trap before writing');
    assert.equal(countWord(e3.memory, 0xCAFEBABE), 0, 'dynamic alloca must not write any slot before trapping');
  }
}
console.log('all JSPI ABI tests passed (stackChecks=' + process.argv[2] + ')');
"#, wasm, hasStackChecks])
        } finally { remove(root, recursive: true) }
    }
}
