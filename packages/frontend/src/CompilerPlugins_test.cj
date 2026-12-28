package cjcj::frontend

import cjcj::ast.Package
import cjcj::meta_transformation.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class ParseProbe <: CompilerPlugin {
    private let info: PluginDescriptor
    private let events: ArrayList<String>

    init(info: PluginDescriptor, events: ArrayList<String>) {
        this.info = info
        this.events = events
    }

    public func describe(): PluginDescriptor { info }
    public func onParse(ctx: AstPluginContext): Unit { events.add(info.id + "/" + ctx.packageName) }
}

@Test
class CompilerPluginsTest {
    @TestCase
    func stageFilteringPriorityTiesAndIncrementalOptOut(): Unit {
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        ci.srcPkgs.add(Package("sample"))
        let log = ArrayList<String>()
        ci.plugins.add(ParseProbe(PluginDescriptor("a", "1", 1, 10, PLUGIN_STAGE_PARSE), log), opts)
        ci.plugins.add(ParseProbe(PluginDescriptor("b", "1", 1, 10, PLUGIN_STAGE_PARSE), log), opts)
        ci.plugins.add(ParseProbe(PluginDescriptor("c", "1", 1, -10, PLUGIN_STAGE_PARSE), log), opts)
        @Expect(ci.pluginsSupportIncremental)
        ci.plugins.add(ParseProbe(PluginDescriptor("d", "1", 1, 0, PLUGIN_STAGE_SEMA, incremental: false), log), opts)
        @Expect(!ci.pluginsSupportIncremental)
        @Assert(ci.plugins.parse(ci))
        @Expect(log.toArray(), ["c/sample", "a/sample", "b/sample"])
    }

    @TestCase
    func invalidDescriptorsCannotRegister(): Unit {
        let plugins = CompilerPlugins()
        let log = ArrayList<String>()
        let opts = GlobalOptions()
        for (bad in [PluginDescriptor("", "1", 1, 0, 1), PluginDescriptor("p", "1", 2, 0, 1),
            PluginDescriptor("p", "1", 1, 0, 16), PluginDescriptor("p", "1", 1, 0, 0)]) {
            @ExpectThrows[IllegalArgumentException](plugins.add(ParseProbe(bad, log), opts))
        }
    }

    @TestCase
    func structuredDiagnosticsRetainEditRangesAndRelatedDeclarations(): Unit {
        let diag = DiagnosticEngine()
        diag.SetSourceManager(SourceManager())
        let json = """
            {"diagnostics":[{"severity":"error","code":"COMPOSE001","message":"bad call",
            "span":{"file":"app.cj","startLine":5,"startCol":20,"endLine":5,"endCol":32},
            "related":[{"span":{"file":"lib.cj","startLine":9,"startCol":1,"endLine":9,"endCol":50},
            "message":"Declared here"}],"hint":"Use a composable caller",
            "fixes":[{"title":"Annotate caller","edits":[{"replacement":"@Composable\\n",
            "span":{"file":"app.cj","startLine":5,"startCol":1,"endLine":5,"endCol":1}}]}]}]}
            """
        ReportPluginReply(diag, "compose", PluginJsonReader(json.toArray()).parse())
        let record = diag.getPluginDiagnostics()[0]
        @Expect(record.code, "COMPOSE001")
        @Expect(record.span.startCol, 20)
        @Expect(record.span.endCol, 32)
        @Expect(record.related[0].span.file, "lib.cj")
        @Expect(record.related[0].span.startLine, 9)
        @Expect(record.hint.getOrThrow(), "Use a composable caller")
        let edit = record.fixes[0].edits[0]
        @Expect(edit.span.startCol, edit.span.endCol)
        @Expect(edit.replacement, "@Composable\n")
    }
}
