package cjcj.plugin

import std.unittest.*
import std.unittest.testmacro.*

@Test
class PluginTest {
    @TestCase
    func editRanges(): Unit {
        let s = Span("a.cj", 2, 3, 4, 5)
        let start = TextEdit.insertBefore(s, "@Marker\n")
        let end = TextEdit.insertAfter(s, "tail")
        @Expect(start.span.endLine, 2)
        @Expect(start.span.endCol, 3)
        @Expect(end.span.startLine, 4)
        @Expect(end.span.startCol, 5)
        @Expect(TextEdit.delete(s).replacement, "")
        @Expect(TextEdit.replace(s, "new").replacement, "new")
    }

    @TestCase
    func diagnosticWire(): Unit {
        let s = Span("file", 1, 1, 2, 3)
        let d = Diagnostic(Severity.ERROR, "bad", s, code: "P1", related: [RelatedSpan(s, "related")],
            fixes: [QuickFix("fix", [TextEdit.insertBefore(s, "a\n")])])
        let j = PluginJsonReader(encodeDiagnostic(d).toArray()).parse()
        @Expect(str(j, "code"), "P1")
        @Expect(str(j.list("related")[0], "message"), "related")
        @Expect(str(j.list("fixes")[0].list("edits")[0], "replacement"), "a\n")
    }

    @TestCase
    func expressionWire(): Unit {
        let plan = IrPatchPlan()
        let e = IrStaticCall("rt.render", [IrConstBool(true), IrConstString("a\"b"), IrConstInt64(-9)])
        plan.add("before", "0", "", "", [e])
        let j = PluginJsonReader(plan.serialize().toArray()).parse()
        let args = j.list("patches")[0].list("args")[0].list("args")
        @Expect(str(args[0], "value"), "true")
        @Expect(str(args[1], "value"), "a\"b")
        @Expect(str(args[2], "value"), "-9")
    }
}
