package cjcj::basic

import std.unittest.*
import std.unittest.testmacro.*

// C++ anchor: cangjie_compiler/unittests/Basic/SourceManagerTest.cpp:48 reads CangjieFiles/lsp.cj
@When[os == "Windows"]
private func lspSnippet(): String {
    return "// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.\r\n" +
        "// This source file is part of the Cangjie project, licensed under Apache-2.0\r\n" +
        "// with Runtime Library Exception.\r\n" +
        "//\r\n" +
        "// See https://cangjie-lang.cn/pages/LICENSE for license information.\r\n" +
        "/* LSP example\r\n" +
        " */\r\n" +
        "\r\n" +
        "import systemlib\r\n" +
        "import BuiltinLib\r\n" +
        "import utilLib\r\n" +
        "class PageRankList <: Page {\r\n" +
        "    public init() {\r\n" +
        "        let a = 1\r\n" +
        "        print(\"PageRankList" + "$" + "{a}\\n\");\r\n" +
        "    }\r\n"
}

// C++ anchor: cangjie_compiler/unittests/Basic/SourceManagerTest.cpp:48 reads CangjieFiles/lsp.cj
@When[os != "Windows"]
private func lspSnippet(): String {
    return "// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.\n" +
        "// This source file is part of the Cangjie project, licensed under Apache-2.0\n" +
        "// with Runtime Library Exception.\n" +
        "//\n" +
        "// See https://cangjie-lang.cn/pages/LICENSE for license information.\n" +
        "\n" +
        "/* LSP example\n" +
        " */\n" +
        "\n" +
        "import systemlib\n" +
        "import BuiltinLib\n" +
        "import utilLib\n" +
        "\n" +
        "class PageRankList <: Page {\n" +
        "    public init() {\n" +
        "        let a = 1\n" +
        "        print(\"PageRankList" + "$" + "{a}\\n\");\n" +
        "    }\n"
}

// C++ anchor: cangjie_compiler/unittests/Basic/SourceManagerTest.cpp:63 TEST_F(SourceManagerTest, GetContentBetweenTest)
@When[os == "Windows"]
private func GetContentBetweenTest(sm: SourceManager, fileID: UInt64): Unit {
    var code = sm.GetContentBetween(fileID, Position(14, 9), Position(14, 14))
    @Expect(code, "let a")

    code = sm.GetContentBetween(fileID, Position(14, 9), Position(14, 18))
    @Expect(code, "let a = 1")

    code = sm.GetContentBetween(fileID, Position(14, 9), Position(14, 19))
    @Expect(code, "let a = 1\r\n")

    code = sm.GetContentBetween(fileID, Position(14, 9), Position(14, Int64.Max))
    @Expect(code, "let a = 1\r\n")

    code = sm.GetContentBetween(fileID, Position(14, 9), Position(15, 14))
    @Expect(code, "let a = 1\r\n        print")

    code = sm.GetContentBetween(fileID, Position(14, 9), Position(15, 37))
    @Expect(code, "let a = 1\r\n        print(\"PageRankList" + "$" + "{a}\\n\");")

    code = sm.GetContentBetween(fileID, Position(14, 9), Position(15, 38))
    @Expect(code, "let a = 1\r\n        print(\"PageRankList" + "$" + "{a}\\n\");\r\n")

    code = sm.GetContentBetween(fileID, Position(14, 9), Position(15, Int64.Max))
    @Expect(code, "let a = 1\r\n        print(\"PageRankList" + "$" + "{a}\\n\");\r\n")
}

// C++ anchor: cangjie_compiler/unittests/Basic/SourceManagerTest.cpp:63 TEST_F(SourceManagerTest, GetContentBetweenTest)
@When[os != "Windows"]
private func GetContentBetweenTest(sm: SourceManager, fileID: UInt64): Unit {
    var code = sm.GetContentBetween(fileID, Position(16, 9), Position(16, 14))
    @Expect(code, "let a")

    code = sm.GetContentBetween(fileID, Position(16, 9), Position(16, 18))
    @Expect(code, "let a = 1")

    code = sm.GetContentBetween(fileID, Position(16, 9), Position(16, 19))
    @Expect(code, "let a = 1\n")

    code = sm.GetContentBetween(fileID, Position(16, 9), Position(16, Int64.Max))
    @Expect(code, "let a = 1\n")

    code = sm.GetContentBetween(fileID, Position(16, 9), Position(17, 14))
    @Expect(code, "let a = 1\n        print")

    code = sm.GetContentBetween(fileID, Position(16, 9), Position(17, 37))
    @Expect(code, "let a = 1\n        print(\"PageRankList" + "$" + "{a}\\n\");")

    code = sm.GetContentBetween(fileID, Position(16, 9), Position(17, 38))
    @Expect(code, "let a = 1\n        print(\"PageRankList" + "$" + "{a}\\n\");\n")

    code = sm.GetContentBetween(fileID, Position(16, 9), Position(17, Int64.Max))
    @Expect(code, "let a = 1\n        print(\"PageRankList" + "$" + "{a}\\n\");\n")
}

@Test
class SourceManagerTest {
    @TestCase
    func indexedLineBoundaries(): Unit {
        let sm = SourceManager()
        for (text in ["", "\n", "\r\n", "a\r\rb", "é\r\n\n汉\r\nend", "\r\r\n\r\n"]) {
            let id = sm.AddSource("lines.cj", text)
            let source = sm.GetSource(id)
            let lines = SplitLines(text)
            var start: Int64 = 0
            for (i in 0..lines.size) {
                let length = lines[i].size
                let end = start + length
                let next = end + Int64(GetLineTerminatorLength(text.toArray(), end))
                @Expect(sm.GetLineEnd(Position(id, i + 1, 1)), length)
                for (column in 1..(length + 3)) {
                    let expected = if (column <= length + 1) { start + column - 1 } else { next }
                    @Expect(source.PosToOffset(Position(id, i + 1, column)), expected)
                }
                @Expect(source.PosToOffset(Position(id, i + 1, Int64.Max)), next)
                start = next
            }
            let eof = source.GetEndPos()
            @Expect(eof.line, if (lines.isEmpty()) { 1 } else { lines.size })
            @Expect(eof.column, if (lines.isEmpty()) { 1 } else { lines[lines.size - 1].size + 1 })
            @Expect(source.PosToOffset(eof), text.size)
            @Expect(source.PosToOffset(Position(id, 0, 2)), 0)
            @Expect(source.PosToOffset(Position(id, 1, 0)), 0)
            @Expect(source.PosToOffset(Position(id, Int64.Max, 0)), text.size)
            @Expect(sm.GetLineEnd(Position(id, Int64.Max, 1)), 0)
        }
    }

    @TestCase
    func lineEndsFollowReplacedBuffer(): Unit {
        let sm = SourceManager()
        let id = sm.AddSource("changed.cj", "before\n")
        let source = sm.GetSource(id)
        source.buffer = "a\r\nb\ncde"
        @Expect(sm.GetLineEnd(Position(id, 3, 1)), 3)
        @Expect(source.GetEndPos(), Position(id, 3, 4))
    }

    @TestCase
    func sparseMacroFilesAreRecognized(): Unit {
        let sm = SourceManager()
        let id = sm.AddSource("a.macrocall", "a", isCjmpFile: true)
        @Expect(sm.IsInMacroCallSourceFile(Position(id, 1, 1)))
    }

    @TestCase
    func ordinaryAndFoldedIdsSkipOccupiedKeys(): Unit {
        let sm = SourceManager()
        let folded = SourceManager().AddSource("a.cj", "", isCjmpFile: true)
        sm.GetSources()[folded] = Source(folded, "old.cj", "old")
        let id = sm.AddSource("a.cj", "a", isCjmpFile: true)
        @Expect(id != folded)
        @Expect(sm.GetSource(folded).buffer, "old")
        @Expect(sm.AppendSource("a.cj", "b", isCjmpFile: true), id)
        @Expect(sm.GetSource(id).buffer, "ab")
        let occupied = sm.GetNumberOfFiles()
        sm.GetSources()[occupied + 1] = Source(occupied + 1, "b.cj", "b")
        @Expect(sm.AddSource("c.cj", "c") != occupied + 1)
        @Expect(sm.GetSource(occupied + 1).buffer, "b")
    }

    @TestCase
    func inferredSliceCannotCrossFiles(): Unit {
        let sm = SourceManager()
        let a = sm.AddSource("a.cj", "a")
        let b = sm.AddSource("b.cj", "b")
        @Expect(sm.GetContentBetween(Position(a, 1, 1), Position(b, 1, 2)), "")
        @Expect(sm.GetContentBetween(b, Position(1, 1), Position(1, 2)), "b")
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/SourceManagerTest.cpp:46 TEST_F(SourceManagerTest, AddSourceTest)
    @TestCase
    func addSourceTest(): Unit {
        let sm = SourceManager()
        let path = "/tmp/cangjie_basic_lsp.cj"
        let content = lspSnippet()
        let fileID1 = sm.AddSource(path, content)
        let fileID2 = sm.AddSource(path, content)
        let fileID3 = sm.AddSource(path, content)
        @Expect(fileID1, fileID2)
        @Expect(fileID2, fileID3)
        @Expect(sm.GetNumberOfFiles(), 2u64)
        @Expect(sm.GetFileID(path), Int64(fileID3))
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/SourceManagerTest.cpp:63 TEST_F(SourceManagerTest, GetContentBetweenTest)
    @TestCase
    func getContentBetweenTest(): Unit {
        let sm = SourceManager()
        let fileID = sm.AddSource("/tmp/cangjie_basic_lsp.cj", lspSnippet())
        GetContentBetweenTest(sm, fileID)
    }

    @TestCase
    func normalizedPathHashTest(): Unit {
        let sm = SourceManager()
        let fileID = sm.AddSource("/build/root/pkg/dir/foo.cj", "")
        @Expect(sm.GetSource(fileID).fileHash, 7543164539185912140u64)
    }

}
