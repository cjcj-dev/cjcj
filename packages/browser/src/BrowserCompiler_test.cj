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
}
