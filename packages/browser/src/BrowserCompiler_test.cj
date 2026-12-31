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
}
