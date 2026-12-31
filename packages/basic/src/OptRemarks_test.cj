package cjcj::basic

import std.fs.{Directory, File, exists, remove}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class OptRemarksTest {
    @AfterEach
    func reset(): Unit { OptRemarks.Reset() }

    @TestCase
    func disabledIsSilent(): Unit {
        OptRemarks.Reset()
        OptRemarks.Record("inline", false, "f", "recursive", "")
        @Expect(!OptRemarks.IsEnabled())
        @Expect(!OptRemarks.Flush())
        @Expect(OptRemarks.ToJson(), "[]")
        @Expect(OptRemarks.ToText(), "")
    }

    @TestCase
    func escapesAndSortsAllFields(): Unit {
        OptRemarks.Enable("")
        OptRemarks.Record("sroa", false, "f", "escapes", "a")
        OptRemarks.Record("inline", false, "z", "recursive", "a")
        OptRemarks.Record("inline", false, "f", "too-large", "a")
        OptRemarks.Record("inline", false, "f", "recursive", "b")
        OptRemarks.Record("inline", false, "f", "recursive", "a")
        OptRemarks.Record("inline", true, "f", "inlined", "a")
        @Expect(OptRemarks.ToText(), "[inline] applied f: inlined (a)\n" +
            "[inline] missed f: recursive (a)\n[inline] missed f: recursive (b)\n" +
            "[inline] missed f: too-large (a)\n[inline] missed z: recursive (a)\n[sroa] missed f: escapes (a)\n")
        OptRemarks.Enable("")
        OptRemarks.Record("inline", false, "雪\"\\", "recursive", "a\n\t\u{1}")
        @Expect(OptRemarks.ToJson(),
            #"[{"pass":"inline","outcome":"missed","function":"雪\"\\","reason":"recursive","detail":"a\n\t\u0001"}]"#)
    }

    @TestCase
    func fileDefaultsToJsonAndAllowsText(): Unit {
        let root = Directory.createTemp(".").toString()
        let path = root + "/remarks"
        try {
            OptRemarks.Enable(path)
            OptRemarks.Record("escape", true, "f", "stack-promoted", "x")
            @Assert(OptRemarks.Flush())
            @Expect(String.fromUtf8(File.readFrom(path)), OptRemarks.ToJson() + "\n")
            OptRemarks.Enable(path, format: "text")
            OptRemarks.Record("devirt", false, "g", "unknown-receiver", "y")
            @Assert(OptRemarks.Flush())
            @Expect(String.fromUtf8(File.readFrom(path)), "[devirt] missed g: unknown-receiver (y)\n")
        } finally {
            if (exists(path)) { remove(path) }
            remove(root)
        }
    }
}
