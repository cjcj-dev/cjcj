package cjcj::browser

import cjcj::basic.{DiagCategory, DEFAULT_POSITION}
import cjcj::frontend.{CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine, RunCompileStages}
import cjcj::option.{MaybeUInt64, ParseTargetTriple}
import cjcj::wasmemit.{WasmModuleBuilder, WASM_I32, WASM_EXPORT_FUNC, WASM_EXPORT_MEMORY}
import std.collection.*
import std.env.{getTempDirectory, getVariable}
import std.time.MonoTime
import std.fs.{Directory, File, remove}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BrowserCompilerTest {
    @TestCase
    func floatLiteralsPreserveSinglePrecisionBits(): Unit {
        for ((text, bits) in [("0.0", 0u32), ("-0.0", 0x80000000u32), ("1.401298464324817e-45", 1u32),
            ("0x1p-149", 1u32), ("0x1.8p+1", 0x40400000u32), ("1.5f32", 0x3FC00000u32),
            ("1E3", 0x447A0000u32), ("1.000000059604644775390625", 0x3F800000u32)]) {
            @Expect(Float32(parseBrowserFloat32(text)).toBits(), bits)
            @Expect(takeFloatLiteralError().isNone())
        }
    }

    @TestCase
    func malformedFloatsFailTheCurrentCompilation(): Unit {
        for (text in ["", "oops", "1e+", "0xq", "42x", "NaN", "inf", "1e1000"]) {
            try (diag = DiagnosticEngine()) {
                let sink = BrowserDiagnostics(diag)
                @Expect(parseBrowserFloat32(text).isNaN())
                @Expect(!sink.check())
                @Expect(sink.failure(MonoTime.now()).contains("E_FLOAT_LITERAL"))
                @Expect(takeFloatLiteralError().isNone())
            }
        }
    }

    @TestCase
    func invalidCompilerArgumentsDoNotProduceAnInvocation(): Unit {
        @Expect(parseBrowserArgs(ArrayList<String>(["cjc", "--output-type=invalid"])).isNone())
    }

    @TestCase
    func diagnosticsSurviveStageBoundariesWithoutDuplication(): Unit {
        try (diag = DiagnosticEngine()) {
            let sink = BrowserDiagnostics(diag)
            diag.Warn(DiagCategory.MACRO_EXPAND, DEFAULT_POSITION, "early warning")
            @Expect(sink.check())
            diag.DiagnoseWithoutLocation(DiagCategory.CHIR, "late lowering error")
            @Expect(!sink.check())
            let json = sink.failure(MonoTime.now())
            @Expect(json.contains("early warning"))
            @Expect(json.contains("late lowering error"))
            @Expect(sink.messages.size, 2)
        }
    }

    @TestCase
    func onlyOneModuleCanBePublished(): Unit {
        for (kind in ["CHIR", "LLVM IR"]) {
            for (count in [0, 1, 2]) {
                try (diag = DiagnosticEngine()) {
                    let sink = BrowserDiagnostics(diag)
                    @Expect(sink.singleModule(kind, count), count == 1)
                    @Expect(sink.check(), count == 1)
                    if (count != 1) { @Expect(sink.failure(MonoTime.now()).contains("E_MODULE_COUNT")) }
                }
            }
        }
    }

    private func checkDeclarations(source: String, expected: String): Unit {
        let root = Directory.createTemp(getTempDirectory()).toString()
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        opts.cangjieHome = getVariable("CANGJIE_HOME") ?? throw IllegalStateException("Missing SDK")
        opts.executablePath = opts.cangjieHome + "/bin/cjc"
        opts.srcFiles.add(root + "/input.cj")
        opts.output = root + "/out.wasm"
        opts.jobs = MaybeUInt64(1u64)
        @Assert(ParseTargetTriple(opts, "wasm32-js"))
        opts.SetCompilationCachedPath()
        let diag = DiagnosticEngine()
        let sink = BrowserDiagnostics(diag)
        let instance = CompilerInstance(invocation, diag)
        instance.buildTrie = false
        try {
            File.writeTo(root + "/input.cj", source.toArray())
            let request = parseCompileRequest(#"{"outputType":null}"#)
            let stages = BrowserStages(instance, sink, request)
            let ok = RunCompileStages(instance, stages, CompileStage.CHIR)
            if (!ok) { println(sink.failure(MonoTime.now())) }
            @Assert(ok)
            @Expect(request.outputType, expected)
            let result = emitBrowserArtifacts(instance, request, sink, MonoTime.now())
            if (!result.contains(#""ok":true"#)) { println(result) }
            @Assert(result.contains(#""ok":true"#))
            @Expect(result.contains("\"outputType\":\"${expected}\""))
            @Expect(!takeArtifact("wasm").isEmpty())
            if (expected == "dylib") {
                @Expect(result.contains(#""read""#))
                @Expect(!result.contains(#""fake""#))
                @Expect(!result.contains(#""hidden""#))
                @Expect(!result.contains(#""main""#))
            } else {
                @Expect(result.contains(#""main""#))
            }
        } finally {
            instance.DestroyASTResources()
            diag.close()
            remove(root, recursive: true)
        }
    }

    @TestCase
    func parsedDeclarationsDetermineModeAndExports(): Unit {
        checkDeclarations("package demo\nlet s = \"\"\"\nmain()\n@JSExport func fake() {}\n\"\"\"\n" +
            "/* outer /* nested */ @JSExport func hidden() {} */\n" +
            "@JSExport[name: \"read\"] public func value(): Int32 { 1 }\n" +
            "public func value(n: Int32): Int32 { n }\n", "dylib")
        checkDeclarations("package demo\nmain() {}\n", "exe")
    }

    @TestCase
    func StandaloneGluePreservesInstanceFunction(): Unit {
        let mod = WasmModuleBuilder()
        let (id, body) = mod.addFunc([], [WASM_I32])
        body.i32Const(7)
        mod.addExport("instance", WASM_EXPORT_FUNC, id)
        mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)
        let root = Directory.createTemp(getTempDirectory())
        try {
            let runner = root.join("probe.mjs")
            let wasm = root.join("probe.wasm")
            File.writeTo(wasm, mod.finish())
            let check = """
                import { readFileSync } from 'node:fs';
                import assert from 'node:assert/strict';
                let calls = 0;
                const api = await load(readFileSync(process.argv[2]), {
                  instantiate(module, imports) { calls++; return WebAssembly.instantiate(module, imports); }
                });
                assert.equal(calls, 1);
                assert.equal(api.instance(), 7);
                assert.ok(api.memory instanceof WebAssembly.Memory);
                """
            File.writeTo(runner, (generateStandaloneGlue(["instance", "memory"]) + check).toArray())
            let (rc, _, err) = executeWithOutput("node", [runner.toString(), wasm.toString()])
            if (rc != 0) { println(String.fromUtf8(err)) }
            @Expect(rc, 0)
        } finally {
            remove(root, recursive: true)
        }
    }

    @TestCase
    func CollectBrowserSourcesCleansStaleWorkFilesWhenNewFilesProvided(): Unit {
        let staleCj = "/work/stale.cj"
        let staleLl = "/work/module_0.ll"
        vfsWrite(staleCj, "main() {}".toArray())
        vfsWrite(staleLl, "; stale".toArray())
        try {
            let files = ArrayList<(String, String)>([("fresh.cj", "main() {}")])
            let paths = collectBrowserSources(files)
            @Expect(paths.size, 1)
            @Expect(paths[0], "/work/fresh.cj")
            @Expect(collectBrowserSources(ArrayList<(String, String)>()).contains(paths[0]))
            let listed = vfsList("/work")
            @Expect(listed.contains("stale.cj"), false)
            @Expect(listed.contains("module_0.ll"), false)
            @Expect(listed.contains("fresh.cj"), true)
        } finally {
            vfsRemove(staleCj)
            vfsRemove(staleLl)
            vfsRemove("/work/fresh.cj")
        }
    }

    @TestCase
    func MalformedRequestsReportAnError(): Unit {
        for (json in [#"{]"#, #"{"files":[}"#, #"{"files":[{]}"#, #"{"flags":{]"#, #"{"x":[}"#, #"{"x":{]}"#,
            #"{"files":[{"path":null}]}"#, #"{"source":5}"#, #"{"source":"open"#, #"{"entry" "a"}"#, "{"]) {
            @Expect(parseCompileRequest(json).parseError.isSome(), true)
            @Expect(compile(json).contains("E_BAD_REQUEST"), true)
        }
    }

    @TestCase
    func BuiltinBackendKeepsTheFrontendAtO0(): Unit {
        for (level in ["O0", "O2", "O3"]) {
            let fast = parseCompileRequest("{\"files\":[],\"optLevel\":\"${level}\"}")
            @Expect(fast.parseError.isNone(), true)
            @Expect(frontendOptLevelArg(fast), "-O0")
            let llvm = parseCompileRequest("{\"files\":[],\"optLevel\":\"${level}\",\"backend\":\"llvm\"}")
            @Expect(llvm.parseError.isNone(), true)
            @Expect(frontendOptLevelArg(llvm), "-" + level)
        }
    }

    @TestCase
    func WellFormedRequestKeepsEveryField(): Unit {
        let req = parseCompileRequest(#" {"files": [ {"path":"a.cj","extra":[1,{"k":null}],"content":"x\ty"}, 7 ],
            "entry":"e","optLevel":"O2","backend":null,"unknown":{"a":[],"b":{}},
            "flags":{"jspi":false,"fp16": true ,"tailCall":false}} "#)
        @Expect(req.parseError.isNone(), true)
        @Assert(req.files.size, 1)
        @Expect(req.files[0][0], "a.cj")
        @Expect(req.files[0][1], "x\ty")
        @Expect(req.entry, "e")
        @Expect(req.optLevel, "O2")
        @Expect(req.backend, "fast")
        @Expect(req.flagJspi, false)
        @Expect(req.flagFp16, true)
        @Expect(req.flagTailCall, false)
        @Expect(req.flagRelaxedSimd, true)
        @Expect(parseCompileRequest("{}").parseError.isNone(), true)
    }

    @TestCase
    func UnicodeEscapesDecodePairsAndRejectInvalidUnits(): Unit {
        let req = parseCompileRequest(#"{"source":"\u0041\u00e9\u20AC\uD83D\uDE00\uDBFF\uDFFF"}"#)
        @Expect(req.parseError.isNone(), true)
        @Assert(req.files.size, 1)
        @Expect(req.files[0][1], "A\u{e9}\u{20ac}\u{1f600}\u{10ffff}")
        for (escape in [#"\u00G1"#, #"\u12"#, #"\uD83D"#, #"\uD83Dx"#, #"\uD83D\u0041"#, #"\uDE00"#, #"\q"#]) {
            @Expect(parseCompileRequest("{\"source\":\"" + escape + "\"}").parseError.isSome(), true)
        }
    }

    @TestCase
    func FlagsRequireExactBooleans(): Unit {
        for (word in ["typo", "t", "tru", "truex", "falsy", "True", "1", "\"true\""]) {
            @Expect(parseCompileRequest("{\"flags\":{\"jspi\":" + word + "}}").parseError.isSome(), true)
        }
    }

    private func expectBadRequest(json: String): Unit {
        let result = compile(json)
        if (!result.contains("E_BAD_REQUEST")) { println("accepted: " + json) }
        @Expect(result.contains("E_BAD_REQUEST"), true)
    }

    private func expectAccepted(json: String): Unit {
        @Expect(parseCompileRequest(json).parseError ?? "", "")
    }

    @TestCase
    func RequestMustBeExactlyOneObject(): Unit {
        for (json in ["", " ", "[]", "null", "7", #""text""#, "{} x", "{}{}", "{},", "{}]", "{}\u{0}"]) {
            expectBadRequest(json)
        }
        expectAccepted(" {} \r\n\t")
    }

    @TestCase
    func UnsupportedFlagsAreRejected(): Unit {
        for (flags in [#"{"threads":true}"#, #"{"threads":1}"#, #"{"simd":true}"#, "[]", "true"]) {
            expectBadRequest("{\"flags\":" + flags + "}")
        }
        expectAccepted(#"{"flags":{"threads":false}}"#)
        expectAccepted(#"{"flags":null}"#)
    }

    @TestCase
    func UnsupportedFieldsAreRejected(): Unit {
        for (field in [#""abi":2"#, #""abi":"1""#, #""args":["--wasm-js-asset","a.js"]"#, #""args":["-g"]"#, #""args":[1]"#,
            #""args":"-O0""#, #""args":["-O2"]"#, #""flags":{"fp16":false},"args":["--wasm-fp16"]"#,
            #""jsAssets":["a.js"]"#, #""jsAssets":{}"#, #""files":{}"#]) {
            expectBadRequest("{" + field + "}")
        }
    }

    @TestCase
    func UnknownOptionValuesAreRejected(): Unit {
        for (field in [#""optLevel":"O9""#, #""optLevel":"""#, #""optLevel":2"#, #""outputType":"obj""#,
            #""outputType":"staticlib""#, #""outputType":true"#, #""backend":"gcc""#, #""backendMode":"slow""#,
            #""entry":1"#, #""packageName":[]"#]) {
            expectBadRequest("{" + field + "}")
        }
    }

    @TestCase
    func SdkRequestIsAccepted(): Unit {
        let flags = #""flags":{"jspi":true,"stackSwitching":true,"wideArithmetic":false,"fp16":false,"tailCall":true,"# +
            #""relaxedSimd":true,"threads":false}"#
        let args = #""args":["--target=wasm32-js","--output-type=dylib","-O2","--wasm-jspi","--experimental","# +
            #""--wasm-stack-switching","--wasm-tail-call","--wasm-relaxed-simd"]"#
        let head = #"{"abi":1,"files":[],"entry":null,"outputType":"dylib","optLevel":"O2","# + flags + "," + args +
            #","packageName":null,"jsAssets":[],"#
        expectAccepted(head + #""backendMode":"auto","backend":"fast"}"#)
        for (order in [#""backendMode":"auto","backend":"llvm"}"#, #""backend":"llvm","backendMode":"auto"}"#]) {
            let req = parseCompileRequest(head + order)
            @Expect(req.parseError ?? "", "")
            @Expect(req.backend, "llvm")
        }
    }

    @TestCase
    func JsonOutputKeepsControlCharacters(): Unit {
        let path = "/work/a\u{1}b\u{1f}c\u{8}.txt"
        vfsWrite(path, Array<UInt8>())
        try {
            @Expect(vfsList("/work").contains(#"a\u0001b\u001fc\u0008.txt"#), true)
        } finally {
            vfsRemove(path)
        }
    }
}
