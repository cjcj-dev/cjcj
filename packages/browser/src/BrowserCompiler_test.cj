package cjcj::browser

import std.collection.*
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
