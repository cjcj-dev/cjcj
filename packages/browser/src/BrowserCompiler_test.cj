package cjcj::browser

import cjcj::wasmemit.{WasmModuleBuilder, WASM_I32, WASM_EXPORT_FUNC, WASM_EXPORT_MEMORY}
import std.collection.*
import std.env.getTempDirectory
import std.fs.{Directory, File, remove}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BrowserCompilerTest {
    @TestCase
    func ScanJsExportsIgnoresCommentsAndStrings(): Unit {
        let source = "// @JSExport public func lineComment()\n" +
            "/* @JSExport public func blockComment() */\n" +
            "let text = \"@JSExport public func stringLiteral()\"\n" +
            "@JSExport[\n  \"func inside annotation\"\n]\n" +
            "public\nfunc visible(value: Int32): Int32 { value }\n"
        let exports = HashMap<String, String>()
        scanJsExports(source, exports)
        @Expect(exports.size, 1)
        @Expect(exports.get("visible") ?? "", "visible")
        @Expect(exports.get("lineComment").isNone(), true)
        @Expect(exports.get("blockComment").isNone(), true)
        @Expect(exports.get("stringLiteral").isNone(), true)
    }

    private func expectOnlyVisible(prefix: String): Unit {
        let exports = HashMap<String, String>()
        scanJsExports(prefix + "\n@JSExport public /* comment */ func visible() {}", exports)
        @Expect(exports.size, 1)
        @Expect(exports.get("visible") ?? "", "visible")
    }

    @TestCase
    func ScanJsExportOptionsApplyOnlyToTheAnnotatedFunction(): Unit {
        let source = """
            @JSExport[name: "read", ignore: false] @Other[name: "wrong"] public func readValue() {}
            @JSExport[ignore: true] public func hidden() {}
            @JSExport[ignore] public func hiddenToo() {}
            @JSExport[name: "stale"] class Barrier {}
            @JSExport @Other[ignore: true] public func visible() {}
            """
        let exports = HashMap<String, String>()
        scanJsExports(source, exports)
        @Expect(exports.size, 2)
        @Expect(exports.get("readValue") ?? "", "read")
        @Expect(exports.get("visible") ?? "", "visible")
    }

    @TestCase
    func VfsOnlyLibraryContributesExports(): Unit {
        let path = "/work/lib.cj"
        vfsWrite(path, #"@JSExport[name: "read"] public func readValue() {}"#.toArray())
        try {
            let exports = HashMap<String, String>()
            let paths = collectBrowserSources(ArrayList<(String, String)>(), exports)
            @Expect(paths.contains(path))
            @Expect(exports.get("readValue") ?? "", "read")
        } finally {
            vfsRemove(path)
        }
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
                const api = await load(readFileSync(process.argv[2]));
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
    func ScanJsExportsSkipsNestedComments(): Unit {
        expectOnlyVisible("/* outer /* inner */ @JSExport func hidden() {} */")
    }

    @TestCase
    func ScanJsExportsSkipsMultilineStrings(): Unit {
        expectOnlyVisible("let text = \"\"\"first line\n\" @JSExport func hidden() {}\n\"\"\"")
    }

    @TestCase
    func ScanJsExportsSkipsRawStrings(): Unit {
        expectOnlyVisible("let text = #\"a \" @JSExport func hidden() {} \"#")
    }

    @TestCase
    func ScanJsExportsClearsUnrelatedAnnotations(): Unit {
        expectOnlyVisible("@JSExport main() {} func helper() {}\n@JSExport ; func other() {}")
    }

    @TestCase
    func CollectBrowserSourcesCleansStaleWorkFilesWhenNewFilesProvided(): Unit {
        let staleCj = "/work/stale.cj"
        let staleLl = "/work/module_0.ll"
        vfsWrite(staleCj, "main() {}".toArray())
        vfsWrite(staleLl, "; stale".toArray())
        try {
            let files = ArrayList<(String, String)>([("fresh.cj", "main() {}")])
            let exports = HashMap<String, String>()
            let paths = collectBrowserSources(files, exports)
            @Expect(paths.size, 1)
            @Expect(paths[0], "/work/fresh.cj")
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
    func ScanJsExportsStripsBackticksAndPreservesAtExcl(): Unit {
        let source = "@JSExport func `match`() {}\n" +
            "@JSExport @!APILevel[1] public func guarded() {}\n"
        let exports = HashMap<String, String>()
        scanJsExports(source, exports)
        @Expect(exports.size, 2)
        @Expect(exports.get("match") ?? "", "match")
        @Expect(exports.get("`match`").isNone(), true)
        @Expect(exports.get("guarded") ?? "", "guarded")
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
}
