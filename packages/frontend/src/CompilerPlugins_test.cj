package cjcj::frontend

import cjcj::ast.{ClassDecl, ClassTy, File, FuncDecl, GenericParamDecl, GenericsTy, Package, SrcIdentifier, Ty, TypeKind}
import cjcj::meta_transformation.*
import std.collection.{ArrayList, HashMap}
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

private class SignatureProbe <: Ty {
    var reads = 0
    init() { super(TypeKind.TYPE_INT64) }
    public override func String(): String {
        reads++
        "Int64"
    }
}

private func ProbePackage(name: String, probe: SignatureProbe): Package {
    let pkg = Package(name)
    let file = File()
    let decl = FuncDecl()
    decl.identifier = SrcIdentifier("f")
    decl.SetTy(probe)
    file.decls.add(decl)
    pkg.files.add(file)
    pkg
}

private func ProtocolProbe(id: String, protocol: Int64, hook: (PluginJson) -> String): ProtocolPlugin {
    ProtocolPlugin({ stage: String, json: Array<UInt8>, _: Array<UInt8> =>
        let reply = if (stage == "describe") {
            "{\"id\":\"${id}\",\"version\":\"1\",\"abiVersion\":1,\"protocol\":${protocol},\"stages\":3}"
        } else { hook(PluginJsonReader(json).parse()) }
        (PluginJsonReader(reply.toArray()).parse(), Array<UInt8>())
    })
}

@Test
class CompilerPluginsTest {
    @TestCase
    func sharesOneSnapshotPerPackageAndStage(): Unit {
        for (protocol in [1i64, 2i64]) {
            let invocation = CompilerInvocation()
            let ci = CompilerInstance(invocation, DiagnosticEngine())
            let local = SignatureProbe()
            let imported = SignatureProbe()
            ci.srcPkgs.add(ProbePackage("sample", local))
            ci.importManager.getOrThrow().AddImportedPackage(ProbePackage("dep", imported))
            let events = ArrayList<String>()
            for (id in ["first", "second"]) {
                ci.plugins.add(ProtocolProbe(id, protocol, { request =>
                    let stage = request.text("stage")
                    let count = request.list("declarations").size
                    events.add("${stage}/${count}")
                    "{}"
                }), invocation.globalOptions)
            }
            @Assert(ci.plugins.parse(ci))
            @Expect(local.reads, 1)
            @Expect(imported.reads, 0)
            @Assert(ci.plugins.sema(ci))
            @Expect(local.reads, 2)
            let extra = if (protocol == 2) { 1i64 } else { 0i64 }
            @Expect(imported.reads, extra)
            @Expect(events.toArray(), ["on-parse/1", "on-parse/1", "on-sema/${1 + extra}", "on-sema/${1 + extra}"])
        }
    }

    @TestCase
    func cachedSummaryKeepsOptionsSeparateAndRefreshesAfterGeneration(): Unit {
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        ci.srcPkgs.add(Package("sample"))
        let events = ArrayList<String>()
        for (id in ["first", "generator", "last"]) {
            let options = HashMap<String, String>()
            options["owner"] = id
            opts.pluginOptions[id] = options
            ci.plugins.add(ProtocolProbe(id, 1, { request =>
                let owner = request.required("options").text("owner")
                events.add("${owner}/${request.list("declarations").size}")
                if (owner == "generator") {
                    #"{"sources":[{"fileName":"extra.cj","source":"func extra(): Unit {}"}]}"#
                } else { "{}" }
            }), opts)
        }
        @Assert(ci.plugins.parse(ci))
        @Expect(events.toArray(), ["first/0", "generator/0", "last/1"])
    }

    @TestCase
    func laterPluginsSeeMetadataEdits(): Unit {
        let invocation = CompilerInvocation()
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        ci.srcPkgs.add(ProbePackage("sample", SignatureProbe()))
        ci.plugins.add(ProtocolProbe("writer", 2, { _ =>
            #"{ "patches":[{"op":"meta","id":"0","name":"tag","value":"updated"}] }"#
        }), invocation.globalOptions)
        let seen = ArrayList<String>()
        ci.plugins.add(ProtocolProbe("reader", 2, { request =>
            seen.add(request.list("declarations")[0].required("pluginMeta").text("tag"))
            "{}"
        }), invocation.globalOptions)
        @Assert(ci.plugins.parse(ci))
        @Expect(seen.toArray(), ["updated"])
    }

    @TestCase
    func deepTypeArgumentsPreserveSharedLeavesAndRejectCycles(): Unit {
        let box = ClassDecl()
        let leaf = GenericsTy("T", GenericParamDecl())
        var ty: Ty = ClassTy("Pair", box, [leaf, leaf])
        for (_ in 0..12) { ty = ClassTy("Box", box, [ty]) }
        let wire = "{\"declarations\":[{\"paramTypes\":[${PluginType(Some(ty))}]}]}"
        var current = PluginJsonReader(wire.toArray()).parse().list("declarations")[0].list("paramTypes")[0]
        for (_ in 0..12) { current = current.list("typeArgs")[0] }
        @Assert(current.list("typeArgs").size, 2)
        for (arg in current.list("typeArgs")) {
            @Expect(arg.text("name"), "Generics-T")
            @Expect(arg.required("isGeneric").boolValue())
        }
        @ExpectThrows[IllegalArgumentException](PluginType(Some(ClassTy("TooDeep", box, [ty]))))
        let cycle = ClassTy("Cycle", box, [leaf])
        cycle.typeArgs[0] = ClassTy("Other", box, [cycle])
        @ExpectThrows[IllegalArgumentException](PluginType(Some(cycle)))
        @ExpectThrows[IllegalArgumentException](PluginSignature(cycle))
    }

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
