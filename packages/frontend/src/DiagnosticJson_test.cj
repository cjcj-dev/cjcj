package cjcj::frontend

import cjcj::basic.{Diagnostic, DiagnosticJsonFormatter, SubDiagnostic}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DiagnosticJsonTest {
    @TestCase
    func structuredFieldsAndLegacyOutput(): Unit {
        let engine = DiagnosticEngine()
        let sm = SourceManager()
        let file = sm.AddSource("example.cj", "文\r\nλx\n")
        engine.SetSourceManager(sm)
        let formatter = DiagnosticJsonFormatter(engine.AsBasicDiagnosticEngine())
        let range = MakeRange(Position(file, 2, 1), Position(file, 2, 3))
        let arg = "a\"b\n\u{1}"
        let root = Diagnostic(true, range, DiagKindRefactor.chir_used_before_initialization, arguments: [arg])
        let help = DiagHelp("change both")
        help.AddSubstitution(range, "\"x\"")
        help.AddSubstitution(MakeRange(range.end, range.end), "\n")
        root.helps.add(help)
        let secondary = Diagnostic(true, MakeRange(range.end, "x"),
            DiagKindRefactor.chir_used_before_initialization, arguments: ["x"])
        secondary.subDiags.add(SubDiagnostic(range, "see λ"))
        secondary.subDiags.add(SubDiagnostic(range, "same site"))
        let json = formatter.FormatDiagnosticsToJson([root, secondary],
            formatter.FormatDiagnosticCountToJsonString())
        let doc = PluginJsonReader(json.toArray()).parse()
        @Expect(doc.required("schema_version").numberValue(), 2)
        @Expect(doc.required("Num").required("Errors").numberValue(), 0)
        let first = doc.list("Diags")[0]
        @Expect(first.required("Location").required("Line").numberValue(), 2)
        @Expect(first.required("Location").required("Column").numberValue(), 1)
        @Expect(first.required("Message").stringValue(), root.errorMessage)
        @Expect(first.required("span").required("lo").numberValue(), 5)
        @Expect(first.required("span").required("hi").numberValue(), 7)
        @Expect(first.list("args")[0].stringValue(), arg)
        @Expect(first.list("Helps")[0].list("Substitutions").size, 2)
        let edits = first.required("fix").list("edits")
        @Expect(edits[0].required("replacement").stringValue(), "\"x\"")
        @Expect(edits[1].required("span").required("lo").numberValue(), 7)
        @Expect(edits[1].required("span").required("hi").numberValue(), 7)
        let second = doc.list("Diags")[1]
        @Expect(second.list("Notes")[0].required("Message").stringValue(), "see λ")
        @Expect(second.list("notes")[0].required("message").stringValue(), "see λ")
        @Expect(first.required("blocked_callers").numberValue(), 1)
        @Expect(second.required("blocked_callers").numberValue(), 0)
        @Expect(second.list("notes")[0].required("span").required("hi").numberValue(), 7)

        let caller = Diagnostic(true, MakeRange(Position(file, 1, 1), "文"),
            DiagKindRefactor.chir_used_before_initialization, arguments: ["文"])
        caller.otherHints.add(IntegratedString(range, "declared here", DiagColor.CYAN))
        let reversed = formatter.FormatDiagnosticsToJson([secondary, caller, root], "")
        let entries = PluginJsonReader(reversed.toArray()).parse().list("Diags")
        @Expect(entries[2].required("blocked_callers").numberValue(), 2)
        let isolated = formatter.FormatDiagnosticsToJson([root], "")
        @Expect(PluginJsonReader(isolated.toArray()).parse().list("Diags")[0].required("blocked_callers").numberValue(), 0)
    }

    @TestCase
    func syntheticLocationsDoNotInventByteOffsets(): Unit {
        let formatter = DiagnosticJsonFormatter(DiagnosticEngine().AsBasicDiagnosticEngine())
        let json = formatter.FormatDiagnosticToJson(Diagnostic())
        @Expect(json.contains("\"span\": null"))
        @Expect(json.contains("\"fix\": null"))
        @Expect(json.contains("\"args\": []"))
        @Expect(json.contains("\"notes\": []"))
        let engine = DiagnosticEngine()
        let sm = SourceManager()
        let file = sm.AddSource("short.cj", "x\r\n")
        engine.SetSourceManager(sm)
        let invalid = Diagnostic(true, MakeRange(Position(file, 1, 1), Position(file, 1, 3)),
            DiagKindRefactor.chir_used_before_initialization, arguments: ["x"])
        let rendered = DiagnosticJsonFormatter(engine.AsBasicDiagnosticEngine()).FormatDiagnosticToJson(invalid)
        @Expect(rendered.contains("\"span\": null"))
    }
}
