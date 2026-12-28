package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::option.{GlobalOptions, ParseTargetTriple, WasmJsBinding, WasmJsInterop}
import std.collection.ArrayList
import std.env.getVariable
import std.fs.{Directory, File, remove}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmJsInteropCodeGenTest {
    @TestCase
    func fieldlessHandleHooksKeepTheManagedReference(): Unit {
        let b = CGFixture("demo")
        let widget = b.CreateClassDef("demo", "Widget")
        let ty = b.GetClassTy(widget, ArrayList<ArenaTypeRef>())
        widget.SetType(ty)
        b.pkg.definitions.add(widget.id)
        let ref = b.GetRefTy(ty)
        let unit = b.GetUnitTy()
        let options = GlobalOptions()
        @Assert(ParseTargetTriple(options, "wasm32-js"))
        let context = TestCodeGenContext(FrozenPackage(b.pkg), options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
        try {
            @Expect(IsZeroSizedTypeInC(module, ty.id))
            @Expect(!IsZeroSizedTypeInC(module, ref.id))
            @Expect(IsZeroSizedTypeInC(module, unit.id))
        } finally { module.Clear() }
    }

    @TestCase
    func exactSymbolsAndCallsWithOpaquePointers(): Unit {
            let raw = unsafe { LLVMContextCreate() }
            let pointer = "ptr"
            let source = "%Unit = type {}\n" +
                "declare i32 @host(i32)\n" +
                "define i32 @guest(i32 %n) { %a = call i32 @host(i32 %n) ret i32 %a }\n" +
                "define void @action(" + pointer + " sret(%Unit) %s) { ret void }\n" +
                "@counter = global i32 0\n"
            try (context = LLVMContextHandle(raw),
                buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(source).getOrThrow()) {
                let parsed = LLVMParseIRModule(context, buffer)
                @Assert(parsed.ok)
                try (module = parsed.module) {
                    let emitted = ArrayList<String>()
                    EmitWasmJsInterop(module, WasmJsInterop("", ["bindings"], [
                        WasmJsBinding("import", "host", "exact_host", "Int32", ["Int32"]),
                        WasmJsBinding("func", "guest", "exact_guest", "Int32", ["Int32"]),
                        WasmJsBinding("func", "action", "exact_action", "Unit", []),
                        WasmJsBinding("get", "counter", "read_counter", "Int32", []),
                        WasmJsBinding("set", "counter", "write_counter", "Unit", ["Int32"])]),
                        { name => emitted.add(name) })
                    @Expect(emitted.size, 4)
                    let verification = VerifyModule(module)
                    @Expect(verification.message, "")
                    @Assert(verification.ok)
                    let text = module.PrintToString()
                    @Expect(text.contains(#""wasm-import-module"="cangjie_js""#))
                    @Expect(text.contains(#""wasm-import-name"="exact_host""#))
                    for (symbol in emitted) {
                        @Expect(text.contains("\"wasm-export-name\"=\"" + symbol + "\""))
                    }
                    @Expect(text.contains("define i32 @exact_guest(i32"))
                    @Expect(text.contains("call i32 @guest(i32"))
                    @Expect(text.contains("define void @exact_action()"))
                    @Expect(text.contains(" sret(%Unit) "))
                    @Expect(text.contains("load i32, ptr @counter"))
                    @Expect(text.contains("store i32 "))
                    if (let Some(bin) <- getVariable("WASM_JS_LLVM_BIN")) {
                        exerciseLinkedGuest(bin, text)
                    }
                }
            }
    }

    private func exerciseLinkedGuest(bin: String, ir: String): Unit {
        let root = Directory.createTemp(".")
        try {
            let src = root.join("guest.ll").toString()
            let obj = root.join("guest.o").toString()
            let wasm = root.join("guest.wasm").toString()
            File.writeTo(src, ir.toArray())
            func run(command: String, args: Array<String>) {
                let (rc, out, err) = executeWithOutput(command, args)
                if (rc != 0) { throw IllegalStateException(command + ": " + String.fromUtf8(err)) }
                print(String.fromUtf8(out))
            }
            run(bin + "/llc", ["-mtriple=wasm32-unknown-unknown", "-filetype=obj", src, "-o", obj])
            run(bin + "/wasm-ld", ["--no-entry", obj, "-o", wasm])
            run("node", ["-e", #"
const assert = require('node:assert/strict');
const m = new WebAssembly.Module(require('node:fs').readFileSync(process.argv[1]));
assert.deepEqual(WebAssembly.Module.imports(m), [{module:'cangjie_js',name:'exact_host',kind:'function'}]);
const {exports:e} = new WebAssembly.Instance(m, {cangjie_js:{exact_host:x=>x+10}});
assert.equal(e.exact_guest(32),42);
assert.equal(e.exact_action(),undefined);
e.write_counter(-70);
assert.equal(e.read_counter(),-70);
console.log('linked scalar guest passed');
"#, wasm])
        } finally { remove(root, recursive: true) }
}

    @TestCase
    func hostAccessorImportsKeepTheirSignatures(): Unit {
        let source = "declare i32 @readTitle()\ndeclare void @writeTitle(i32)\ndeclare double @hostNow()\n" +
            "define void @touch() { %a = call i32 @readTitle() call void @writeTitle(i32 %a) " +
            "%t = call double @hostNow() ret void }\n"
        try (context = LLVMContextHandle(unsafe { LLVMContextCreate() }),
            buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(source).getOrThrow()) {
            let parsed = LLVMParseIRModule(context, buffer)
            @Assert(parsed.ok)
            try (module = parsed.module) {
                let emitted = ArrayList<String>()
                EmitWasmJsInterop(module, WasmJsInterop("", ["bindings"], [
                    WasmJsBinding("import", "readTitle", "exact_read", "Int32", []),
                    WasmJsBinding("import", "writeTitle", "exact_write", "Unit", ["Int32"]),
                    WasmJsBinding("import", "hostNow", "exact_now", "Float64", [])]),
                    { name => emitted.add(name) })
                @Expect(emitted.size, 0)
                @Assert(VerifyModule(module).ok)
                let text = module.PrintToString()
                for (symbol in ["exact_read", "exact_write", "exact_now"]) {
                    @Expect(text.contains("\"wasm-import-name\"=\"" + symbol + "\""))
                }
                @Expect(text.contains("declare i32 @readTitle()"))
                @Expect(text.contains("declare void @writeTitle(i32)"))
                @Expect(text.contains("declare double @hostNow()"))
            }
        }
    }
}
