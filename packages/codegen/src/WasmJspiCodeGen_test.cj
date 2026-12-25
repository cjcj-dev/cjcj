package cjcj::codegen

import cjcj::option.{WasmJsBinding, WasmJsInterop}
import std.env.getVariable
import std.fs.{Directory, File, remove}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmJspiCodeGenTest {
    // `table` takes the import's address, so that call can never carry an owner.
    private static const SOURCE = "%Unit = type {}\n" +
        "@table = global ptr @host\n" +
        "declare i32 @host(i32)\n" +
        "define i32 @helper(i32 %n) { %a = call i32 @host(i32 %n) ret i32 %a }\n" +
        "define i32 @guest(i32 %n) { %a = call i32 @helper(i32 %n) %b = call i32 @plain(i32 %a) ret i32 %b }\n" +
        "define i32 @plain(i32 %n) { %a = add i32 %n, 1 ret i32 %a }\n" +
        "define void @action(ptr sret(%Unit) %s) { %a = call i32 @helper(i32 7) ret void }\n"

    private func emit(stackSwitching: Bool): String {
        var text = ""
        try (context = LLVMContextHandle(unsafe { LLVMContextCreate() }),
            buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(SOURCE).getOrThrow()) {
            let parsed = LLVMParseIRModule(context, buffer)
            @Assert(parsed.ok)
            try (module = parsed.module) {
                EmitWasmJsInterop(module, WasmJsInterop("", ["bindings"], [
                    WasmJsBinding("import", "host", "exact_host", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("func", "guest", "exact_guest", "Int32", ["Int32"], suspends: true),
                    WasmJsBinding("func", "action", "exact_action", "Unit", [], suspends: true),
                    WasmJsBinding("func", "plain", "exact_plain", "Int32", ["Int32"])]),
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
        for (name in ["cjw_jspi", "cjw_reactor", ".jspi", "@malloc"]) { @Expect(text.contains(name), false) }
        @Expect(definition(text, "exact_guest").contains("call i32 @guest(i32"))
        @Expect(definition(text, "helper").contains("call i32 @host(i32"))
        @Expect(definition(text, "exact_action").contains("alloca %Unit"))
    }

    @TestCase
    func suspendingExportsEnterThroughAFramelessStub(): Unit {
        let text = emit(true)
        for (symbol in ["exact_guest", "exact_action"]) {
            let stub = definition(text, symbol)
            @Expect(stub.contains("call void @cjw_jspi_entry(ptr @" + symbol + ".jspi.body"))
            @Expect(stub.contains("alloca"), false)
            @Expect(stub.contains(".jspi.managed"), false)
            let guarded = definition(text, symbol + ".jspi.guarded")
            @Expect(guarded.contains("call void @cjw_reactor_fiber_call(ptr "))
            @Expect(definition(text, symbol + ".jspi.body").contains("call void @cjw_call_with_cleanup("))
        }
        @Expect(definition(text, "exact_action.jspi.managed").contains("alloca %Unit"))
        @Expect(definition(text, "exact_action.jspi.managed").contains("sret(%Unit)"))
    }

    @TestCase
    func theOwnerReachesTheImportThroughHelpers(): Unit {
        let text = emit(true)
        @Expect(definition(text, "exact_guest.jspi.managed").contains("call i32 @guest.jspi(i32 %0, ptr %1)"))
        @Expect(definition(text, "guest.jspi").contains("call i32 @helper.jspi(i32 %n, ptr %jspi.owner)"))
        @Expect(definition(text, "guest.jspi").contains("call i32 @plain(i32 %a)"))
        @Expect(definition(text, "helper.jspi").contains("call i32 @exact_host.jspi.fiber(i32 %n, ptr %jspi.owner)"))
        @Expect(definition(text, "exact_host.jspi.fiber").contains("call void @cjw_jspi_fiber_call(ptr %1, ptr @exact_host.jspi.adapter"))
        let adapter = definition(text, "exact_host.jspi.adapter")
        @Expect(adapter.contains("call i32 @host(i32"))
        @Expect(adapter.contains("alloca"), false)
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
    func ordinaryExportsEnterTheReactor(): Unit {
        let stub = definition(emit(true), "exact_plain")
        @Expect(stub.contains("call void @cjw_reactor_call(ptr @exact_plain.jspi.guarded"))
        @Expect(stub.contains("cjw_jspi_entry"), false)
        @Expect(stub.contains("alloca"), false)
    }

    // The contract constrains machine code, so check what llc really emits.
    @TestCase
    func hostSideMachineCodeNeverMovesTheStackPointer(): Unit {
        let bin = match (getVariable("WASM_JS_LLVM_BIN")) { case Some(v) => v case None => return }
        let root = Directory.createTemp(".")
        try {
            let src = root.join("jspi.ll").toString()
            File.writeTo(src, emit(true).toArray())
            for (level in ["-O0", "-O2"]) {
                let (rc, out, err) = executeWithOutput(bin + "/llc",
                    ["-mtriple=wasm32-unknown-unknown", level, src, "-o", "-"])
                @Expect(String.fromUtf8(err), "")
                @Assert(rc, 0)
                let text = String.fromUtf8(out)
                func movesStack(symbol: String): Bool {
                    let body = text.split("\n" + symbol + ":")
                    @Assert(body.size, 2)
                    return body[1].split("end_function")[0].contains("__stack_pointer")
                }
                for (symbol in ["exact_guest", "exact_action", "exact_plain", "exact_host.jspi.adapter"]) {
                    @Expect(movesStack(symbol), false)
                }
                @Expect(movesStack("exact_host.jspi.fiber"), true)
            }
        } finally { remove(root, recursive: true) }
    }

    // Runs the lowered guest on the real runtime. WASM_JSPI_RUNTIME names its
    // non-threaded wasm32-js archive and WASM_JSPI_LIBC the matching libc.a.
    @TestCase
    func overlappingCallsSettleInAnyOrder(): Unit {
        let (bin, runtime, libc) = match ((getVariable("WASM_JS_LLVM_BIN"), getVariable("WASM_JSPI_RUNTIME"),
            getVariable("WASM_JSPI_LIBC"))) {
            case (Some(a), Some(b), Some(c)) => (a, b, c)
            case _ => return
        }
        let root = Directory.createTemp(".")
        try {
            let src = root.join("jspi.ll").toString()
            let obj = root.join("jspi.o").toString()
            let wasm = root.join("jspi.wasm").toString()
            File.writeTo(src, emit(true).toArray())
            func run(command: String, args: Array<String>) {
                let (rc, out, err) = executeWithOutput(command, args)
                if (rc != 0) { throw IllegalStateException(command + ": " + String.fromUtf8(err)) }
                print(String.fromUtf8(out))
            }
            run(bin + "/llc", ["-mtriple=wasm32-unknown-unknown", "-filetype=obj", src, "-o", obj])
            run(bin + "/wasm-ld", ["--no-entry", "--export-memory", "--max-memory=33554432", "--export=_initialize",
                "--export=__stack_pointer", "--export=helper", obj, runtime, libc, "-o", wasm])
            run("node", ["--experimental-wasm-jspi", "--no-warnings", "--input-type=module", "-e", #"
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { WASI } from 'node:wasi';
const wasi = new WASI({ version: 'preview1' });
const parked = new Map();
let during;
const exact_host = new WebAssembly.Suspending(n => {
  during?.();
  const gate = Promise.withResolvers();
  parked.set(n, gate);
  return gate.promise;
});
const { instance } = await WebAssembly.instantiate(readFileSync(process.argv[1]),
  { ...wasi.getImportObject(), cangjie_js: { exact_host } });
wasi.initialize(instance);
const e = instance.exports, sp = e.__stack_pointer.value;
const guest = WebAssembly.promising(e.exact_guest), action = WebAssembly.promising(e.exact_action);
const stack = () => assert.equal(e.__stack_pointer.value, sp, 'host stack must be restored');

const order = [];
const calls = [1, 2, 3].map(n => guest(n).then(v => { order.push(n); return v; }));
assert.deepEqual([...parked.keys()], [1, 2, 3], 'all three calls must be parked together');
stack();
assert.equal(e.exact_plain(41), 42, 'an ordinary export runs while fibers are parked');
for (const n of [2, 3, 1]) { parked.get(n).resolve(n * 100); await calls[n - 1]; stack(); }
assert.deepEqual(order, [2, 3, 1]);
assert.deepEqual(await Promise.all(calls), [101, 201, 301]);

const survivor = guest(4), unit = action(), error = new Error('host rejection');
for (let i = 0; i < 40; i++) {
  const rejected = guest(5);
  parked.get(5).reject(error);
  await assert.rejects(rejected, x => x === error);
  stack();
}
parked.get(7).resolve(0);
assert.equal(await unit, undefined);

let nested;
during = () => { during = undefined; nested = guest(6); };
const outer = guest(8);
parked.get(8).resolve(80);
assert.equal(await outer, 81);
parked.get(6).resolve(60);
assert.equal(await nested, 61);
parked.get(4).resolve(40);
assert.equal(await survivor, 41);
stack();

const legacy = WebAssembly.promising(e.helper)(9);
parked.get(9).resolve(90);
assert.equal(await legacy, 90, 'an ownerless call still suspends on the thread stack');
console.log('overlapping JSPI guest passed');
"#, wasm])
        } finally { remove(root, recursive: true) }
    }
}
