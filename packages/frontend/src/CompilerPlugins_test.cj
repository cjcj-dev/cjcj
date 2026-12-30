package cjcj::frontend

import cjcj::ast.{ClassDecl, ClassTy, File, FuncDecl, GenericParamDecl, GenericsTy, Package, SrcIdentifier, Ty, TypeKind}
import cjcj::chir.{ARENA_FUNCTION, ARENA_INVALID_ID, ARENA_LOCAL, ArenaExprKind, ChirArenaPackage, ChirFuncArena,
    ChirTypeArena, CustomDefKind, CustomDefKindIndex, DefSlot, ExprKind as ChirExprKind, FuncSlot}
import cjcj::meta_transformation.*
import cjcj::option.OutputMode
import cjcj::parse.Parser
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

private func ProtocolProbe(id: String, protocol: Int64, hook: (PluginJson) -> String, stages!: Int64 = 3): ProtocolPlugin {
    ProtocolPlugin({ stage: String, json: Array<UInt8>, _: Array<UInt8> =>
        let reply = if (stage == "describe") {
            "{\"id\":\"${id}\",\"version\":\"1\",\"abiVersion\":1,\"protocol\":${protocol},\"stages\":${stages}}"
        } else { hook(PluginJsonReader(json).parse()) }
        (PluginJsonReader(reply.toArray()).parse(), Array<UInt8>())
    })
}

private var gNativeFreeCount: Int64 = 0

@C
private func testNativeDispatch(_: CString): CString {
    unsafe {
        LibC.mallocCString(
            #"{"id":"native_free_probe","version":"1","abiVersion":1,"protocol":2,"stages":1,"options":[]}"#)
    }
}

@C
private func testNativeFree(ptr: CString): Unit {
    gNativeFreeCount++
    if (!ptr.isNull()) {
        unsafe { LibC.free(ptr) }
    }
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
        let deepWire = "{\"declarations\":[{\"paramTypes\":[${PluginType(Some(ClassTy("TooDeep", box, [ty])))}]}]}"
        var deepCur = PluginJsonReader(deepWire.toArray()).parse().list("declarations")[0].list("paramTypes")[0]
        for (_ in 0..13) { deepCur = deepCur.list("typeArgs")[0] }
        @Expect(deepCur.list("typeArgs").isEmpty())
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

    @TestCase
    func pluginNumericLiteralsStripSuffixesAndUnderscores(): Unit {
        let invocation = CompilerInvocation()
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("numlit")
        let sm = ci.GetSourceManager()
        let src = "@Ann[1_000u32, -42i16, 1_2.5_0f32, 0x1.fp2, 0xFFu8, 0x1f]\npublic func sample(): Unit {}\n"
        let fid = sm.AddSource("numlit.cj", src)
        let file = Parser(fid, src, ci.diag.AsBasicDiagnosticEngine(), sm).EnableCustomAnno().ParseTopLevel()
        @Assert(ci.diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 1)
        @Assert(file.decls[0].annotations.size, 1)
        pkg.files.add(file)
        ci.srcPkgs.add(pkg)
        let seenValues = ArrayList<String>()
        ci.plugins.add(ProtocolProbe("numcheck", 2, { request =>
            for (d in request.list("declarations")) {
                if (d.text("name") == "sample") {
                    for (arg in d.list("annotations")[0].list("args")) {
                        seenValues.add(arg.text("kind") + ":" + arg.text("value"))
                    }
                }
            }
            "{}"
        }), invocation.globalOptions)
        @Assert(ci.plugins.parse(ci))
        @Expect(seenValues.toArray(), ["int:1000", "int:-42", "float:12.50", "float:0x1.fp2", "int:0xFF", "int:0x1f"])
    }

    @TestCase
    func addMemberOnGenericTypeEmitsGenericExtendHeader(): Unit {
        let invocation = CompilerInvocation()
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("genext")
        let sm = ci.GetSourceManager()
        let src = "class Box<T> where T <: ToString { public init() {} }\n"
        let fid = sm.AddSource("genext.cj", src)
        let file = Parser(fid, src, ci.diag.AsBasicDiagnosticEngine(), sm).EnableCustomAnno().ParseTopLevel()
        pkg.files.add(file)
        ci.srcPkgs.add(pkg)
        ci.plugins.add(ProtocolProbe("genmember", 2, { request =>
            var boxId = ""
            for (d in request.list("declarations")) {
                if (d.text("name") == "Box") { boxId = d.text("id") }
            }
            #"{"patches":[{"op":"member","id":""# + boxId + #"","value":"public func tag(): Int64 { 1 }"}]}"#
        }), invocation.globalOptions)
        @Assert(ci.plugins.parse(ci))
        @Assert(pkg.files.size, 2)
        let generatedSrc = sm.GetSource(pkg.files[1].begin.fileID).buffer
        @Expect(generatedSrc.contains("extend<T> Box<T> where T <: ToString"))
    }

    @TestCase
    func appendParamRejectsVirtualAndOverrideMethods(): Unit {
        let invocation = CompilerInvocation()
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("virtparam")
        let sm = ci.GetSourceManager()
        let src = "open class Base { public open func f(): Int64 { 1 } }\nclass Sub <: Base { public override func f(): Int64 { 2 } }\n"
        let fid = sm.AddSource("virtparam.cj", src)
        let file = Parser(fid, src, ci.diag.AsBasicDiagnosticEngine(), sm).EnableCustomAnno().ParseTopLevel()
        pkg.files.add(file)
        ci.srcPkgs.add(pkg)
        let types = ChirTypeArena()
        let arena = ChirArenaPackage(types, name: "virtparam")
        let subCls = (file.decls[1] as ClassDecl).getOrThrow()
        let subFn = (subCls.GetMemberDecls()[0] as FuncDecl).getOrThrow()
        subFn.fullPackageName = "virtparam"
        subFn.mangledName = "_CN9virtparam3Sub1fHv"
        var frow = FuncSlot()
        frow.name = types.strings.Intern("@" + subFn.mangledName)
        frow.sourceName = types.strings.Intern("f")
        frow.signature = types.GetFuncTy([], types.GetInt64Ty())
        frow.defined = true
        let fidChir = types.AddFunction(frow)
        let body = ChirFuncArena(types, functionId: fidChir)
        let g = body.CreateGroup()
        let e = body.CreateBlock(g)
        body.SetRootGroup(g); body.SetGroupEntry(g, e)
        let ret = body.CreateValue(ARENA_LOCAL, types.GetInt64Ty())
        body.SetGroupParameters(g, [], returnValue: ret)
        body.AppendExpr(e, ChirExprKind.EXIT, [])
        body.Freeze(verify: false)
        arena.AddFunctionBody(fidChir, body)
        let probe = ProtocolProbe("irprobe", 2, { _ =>
            #"{"patches":[{"op":"param","id":""# + fidChir.toString() + #"","name":"$ctx","value":"Int64"}]}"#
        }, stages: Int64(PLUGIN_STAGE_CHIR_PRE_OPT))
        ci.plugins.add(probe, invocation.globalOptions)
        @Expect(ci.plugins.chir(ci, arena, PLUGIN_STAGE_CHIR_PRE_OPT).isNone())
    }

    @TestCase
    func preOptAfterHookInstrumentsExclaveExits(): Unit {
        let invocation = CompilerInvocation()
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("exclhook")
        let sm = ci.GetSourceManager()
        let src = "func hook(): Unit {}\nfunc f(): Unit {}\n"
        let fid = sm.AddSource("exclhook.cj", src)
        let file = Parser(fid, src, ci.diag.AsBasicDiagnosticEngine(), sm).EnableCustomAnno().ParseTopLevel()
        pkg.files.add(file)
        ci.srcPkgs.add(pkg)
        let types = ChirTypeArena()
        let arena = ChirArenaPackage(types, name: "exclhook")
        let hookDecl = (file.decls[0] as FuncDecl).getOrThrow()
        let fDecl = (file.decls[1] as FuncDecl).getOrThrow()
        hookDecl.fullPackageName = "exclhook"
        hookDecl.mangledName = "_CN8exclhook4hookHv"
        fDecl.fullPackageName = "exclhook"
        fDecl.mangledName = "_CN8exclhook1fHv"
        var hrow = FuncSlot()
        hrow.name = types.strings.Intern("@" + hookDecl.mangledName)
        hrow.sourceName = types.strings.Intern("hook")
        hrow.packageName = types.strings.Intern("exclhook")
        hrow.signature = types.GetFuncTy([], types.GetUnitTy())
        hrow.defined = true
        let hookId = types.AddFunction(hrow)
        types.SetPackageInitFuncIds(hookId, hookId)
        let hBody = ChirFuncArena(types, functionId: hookId)
        let hg = hBody.CreateGroup()
        let he = hBody.CreateBlock(hg)
        hBody.SetRootGroup(hg); hBody.SetGroupEntry(hg, he)
        hBody.SetGroupParameters(hg, [], returnValue: hBody.CreateValue(ARENA_LOCAL, types.GetUnitTy()))
        hBody.AppendExpr(he, ChirExprKind.EXIT, [])
        hBody.Freeze(verify: false)
        arena.AddFunctionBody(hookId, hBody)

        var frow = FuncSlot()
        frow.name = types.strings.Intern("@" + fDecl.mangledName)
        frow.sourceName = types.strings.Intern("f")
        frow.packageName = types.strings.Intern("exclhook")
        frow.signature = types.GetFuncTy([], types.GetUnitTy())
        frow.defined = true
        let fId = types.AddFunction(frow)
        let fBody = ChirFuncArena(types, functionId: fId)
        let fg = fBody.CreateGroup()
        let fe = fBody.CreateBlock(fg)
        fBody.SetRootGroup(fg); fBody.SetGroupEntry(fg, fe)
        fBody.SetGroupParameters(fg, [], returnValue: fBody.CreateValue(ARENA_LOCAL, types.GetUnitTy()))
        let exGroup = fBody.CreateGroup()
        let exBlock = fBody.CreateBlock(exGroup)
        fBody.SetGroupEntry(exGroup, exBlock)
        let exExpr = fBody.AppendExpr(fe, ChirExprKind.EXCLAVE, [])
        fBody.SetOwnedGroups(exExpr, [exGroup])
        fBody.AppendExpr(exBlock, ChirExprKind.EXIT, [])
        fBody.Freeze(verify: false)
        arena.AddFunctionBody(fId, fBody)

        let probe = ProtocolProbe("afterprobe", 2, { _ =>
            #"{"patches":[{"op":"after","id":""# + fId.toString() +
                #"","name":"","value":"","args":[{"op":"static","value":"exclhook.hook","owner":"","args":[]}]}]}"#
        }, stages: Int64(PLUGIN_STAGE_CHIR_PRE_OPT))
        ci.plugins.add(probe, invocation.globalOptions)
        let out = ci.plugins.chir(ci, arena, PLUGIN_STAGE_CHIR_PRE_OPT).getOrThrow()
        let patched = out.GetBody(fId).getOrThrow()
        var hookCalls = 0
        for (e in 0..patched.ExprCount() where !patched.IsDeleted(e) &&
            ArenaExprKind(patched.ReadExpr(e).kind) == ChirExprKind.APPLY) {
            hookCalls++
        }
        @Expect(hookCalls, 1)
    }

    @TestCase
    func multiPluginHiddenParamAndTypeRefIdentity(): Unit {
        let invocation = CompilerInvocation()
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("multihook")
        let sm = ci.GetSourceManager()
        let src = "func callee(): Unit {}\nfunc caller(): Unit { callee() }\n"
        let fid = sm.AddSource("multihook.cj", src)
        let file = Parser(fid, src, ci.diag.AsBasicDiagnosticEngine(), sm).EnableCustomAnno().ParseTopLevel()
        pkg.files.add(file)
        ci.srcPkgs.add(pkg)
        let types = ChirTypeArena()
        let arena = ChirArenaPackage(types, name: "multihook")
        // Register two distinct Context types in two packages to verify TypeRef mangledName resolution.
        var d1 = DefSlot()
        d1.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_STRUCT))
        d1.name = types.strings.Intern("@_CN4pkg17ContextE")
        d1.sourceName = types.strings.Intern("Context")
        d1.packageName = types.strings.Intern("pkg1")
        let def1 = types.ReserveDefinition(d1)
        d1.typeId = types.GetStructTy(def1, [])
        types.SetDefinition(def1, d1)

        var d2 = DefSlot()
        d2.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_STRUCT))
        d2.name = types.strings.Intern("@_CN4pkg27ContextE")
        d2.sourceName = types.strings.Intern("Context")
        d2.packageName = types.strings.Intern("pkg2")
        let def2 = types.ReserveDefinition(d2)
        d2.typeId = types.GetStructTy(def2, [])
        types.SetDefinition(def2, d2)

        let calleeDecl = (file.decls[0] as FuncDecl).getOrThrow()
        let callerDecl = (file.decls[1] as FuncDecl).getOrThrow()
        calleeDecl.fullPackageName = "dep"
        calleeDecl.mangledName = "_CN3dep6calleeHv"
        // Imported callee carries a hidden param owned by pluginB with TypeRef targeting pkg2.Context.
        let meta = HashMap<String, String>()
        meta["cjcj.hidden"] = #"[{"name":"$ctx","type":"Context","plugin":"pluginB","stage":"pre-opt","typeRef":{"name":"Context","mangledName":"_CN4pkg27ContextE","typeArgs":[],"isGeneric":false}}]"#
        calleeDecl.pluginMeta = Some(meta)
        callerDecl.fullPackageName = "multihook"
        callerDecl.mangledName = "_CN9multihook6callerHv"

        var crow = FuncSlot()
        crow.name = types.strings.Intern("@" + calleeDecl.mangledName)
        crow.sourceName = types.strings.Intern("callee")
        crow.packageName = types.strings.Intern("dep")
        crow.signature = types.GetFuncTy([], types.GetUnitTy())
        crow.defined = false
        let calleeId = types.AddFunction(crow)

        var rrow = FuncSlot()
        rrow.name = types.strings.Intern("@" + callerDecl.mangledName)
        rrow.sourceName = types.strings.Intern("caller")
        rrow.packageName = types.strings.Intern("multihook")
        rrow.signature = types.GetFuncTy([], types.GetUnitTy())
        rrow.defined = true
        let callerId = types.AddFunction(rrow)
        types.SetPackageInitFuncIds(callerId, callerId)
        let rBody = ChirFuncArena(types, functionId: callerId)
        let rg = rBody.CreateGroup()
        let re = rBody.CreateBlock(rg)
        rBody.SetRootGroup(rg); rBody.SetGroupEntry(rg, re)
        rBody.SetGroupParameters(rg, [], returnValue: rBody.CreateValue(ARENA_LOCAL, types.GetUnitTy()))
        let calleeVal = rBody.CreateValue(ARENA_FUNCTION, crow.signature, meta: calleeId)
        let callExpr = rBody.AppendExpr(re, ChirExprKind.APPLY, [calleeVal],
            result: rBody.CreateValue(ARENA_LOCAL, types.GetUnitTy()),
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        rBody.AppendExpr(re, ChirExprKind.EXIT, [])
        rBody.Freeze(verify: false)
        arena.AddFunctionBody(callerId, rBody)

        // Plugin A (no-op) runs before Plugin B and must NOT fail on B's imported hidden param.
        let pluginA = ProtocolProbe("pluginA", 2, { _ => #"{"patches":[]}"# },
            stages: Int64(PLUGIN_STAGE_CHIR_PRE_OPT))
        let pluginB = ProtocolProbe("pluginB", 2, { _ =>
            let pEdit = #"{"op":"param","id":""# + callerId.toString() +
                #"","name":"$ctx","value":"Context","args":[],"typeRef":{"name":"Context","mangledName":"_CN4pkg27ContextE","typeArgs":[],"isGeneric":false}}"#
            let cEdit = #"{"op":"append","id":""# + "${callerId}.${callExpr}" +
                #"","name":"","value":"","args":[{"op":"param","value":"$ctx","owner":""# + callerId.toString() +
                #"","args":[]}]}"#
            #"{"patches":["# + pEdit + "," + cEdit + #"]}"#
        }, stages: Int64(PLUGIN_STAGE_CHIR_PRE_OPT))
        ci.plugins.add(pluginA, invocation.globalOptions)
        ci.plugins.add(pluginB, invocation.globalOptions)
        let out = ci.plugins.chir(ci, arena, PLUGIN_STAGE_CHIR_PRE_OPT).getOrThrow()
        let calleeSig = out.typeArena.ReadFunction(calleeId).signature
        @Expect(out.typeArena.TypeArgument(calleeSig, 0u32), d2.typeId)
    }

    @TestCase
    func addPluginSourceEnablesCustomAnnoCompileOptionsAndPreservesAnnotations(): Unit {
        let invocation = CompilerInvocation()
        invocation.globalOptions.enableEH = true
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("genpkg")
        ci.srcPkgs.add(pkg)

        let src = "@MyCustomAnno\npublic func generated(): Unit { perform 1 }\n"
        AddPluginSource(ci, pkg, "gen", "gen.cj", src)
        @Expect(ci.diag.GetErrorCount(), 0u64)
        @Assert(pkg.files.size, 1)
        @Assert(pkg.files[0].decls.size, 1)
        let fn = (pkg.files[0].decls[0] as FuncDecl).getOrThrow()
        @Expect(fn.identifier.Val(), "generated")
        let meta = fn.pluginMeta.getOrThrow()
        @Expect(meta.contains("cjcj.annotations"), true)
        @Expect(meta["cjcj.annotations"].contains("MyCustomAnno"), true)
    }

    @TestCase
    func replaceBodyGuardsBodylessDeclAndInvalidSyntax(): Unit {
        let invocation = CompilerInvocation()
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("bodypkg")
        let sm = ci.GetSourceManager()
        let src = "public abstract class A { public func abstractFn(): Unit }\n"
        let fid = sm.AddSource("body.cj", src)
        let file = Parser(fid, src, ci.diag.AsBasicDiagnosticEngine(), sm).EnableCustomAnno().ParseTopLevel()
        file.curPackage = pkg
        pkg.files.add(file)
        ci.srcPkgs.add(pkg)

        ci.plugins.add(ProtocolProbe("badbody", 2, { req =>
            for (d in req.list("declarations")) {
                if (d.text("name") == "abstractFn") {
                    return #"{"patches":[{"op":"body","id":""# + d.text("id") + #"","value":"{ () }"}]}"#
                }
            }
            #"{"patches":[]}"#
        }, stages: Int64(PLUGIN_STAGE_PARSE)), invocation.globalOptions)
        // Must NOT throw uncaught NoneValueException; should report a clean plugin error and return false.
        let ok = ci.plugins.parse(ci)
        @Expect(ok, false)
        @Expect(ci.diag.GetErrorCount() > 0u64, true)
    }

    @TestCase
    func irConstStringResolvesStdCoreStringDespiteUserClassString(): Unit {
        let invocation = CompilerInvocation()
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("strpkg")
        let sm = ci.GetSourceManager()
        let src = "public class String {}\npublic func f(): Unit {}\n"
        let fid = sm.AddSource("str.cj", src)
        let file = Parser(fid, src, ci.diag.AsBasicDiagnosticEngine(), sm).EnableCustomAnno().ParseTopLevel()
        file.curPackage = pkg
        pkg.files.add(file)
        ci.srcPkgs.add(pkg)

        let fnDecl = (file.decls[1] as FuncDecl).getOrThrow()
        fnDecl.mangledName = "_CN6strpkg1fHv"
        fnDecl.fullPackageName = "strpkg"

        let types = ChirTypeArena()
        let arena = ChirArenaPackage(types, name: "strpkg")
        // Register user's `strpkg.String` FIRST, then `std.core.String` SECOND.
        var userStrDef = DefSlot()
        userStrDef.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS))
        userStrDef.name = types.strings.Intern("@_CN6strpkg6StringE")
        userStrDef.sourceName = types.strings.Intern("String")
        userStrDef.packageName = types.strings.Intern("strpkg")
        let userStrId = types.ReserveDefinition(userStrDef)
        userStrDef.typeId = types.GetClassTy(userStrId, [])
        types.SetDefinition(userStrId, userStrDef)

        var coreStrDef = DefSlot()
        coreStrDef.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_STRUCT))
        coreStrDef.name = types.strings.Intern("@_CNat6StringE")
        coreStrDef.sourceName = types.strings.Intern("String")
        coreStrDef.packageName = types.strings.Intern("std.core")
        let coreStrId = types.ReserveDefinition(coreStrDef)
        coreStrDef.typeId = types.GetStructTy(coreStrId, [])
        types.SetDefinition(coreStrId, coreStrDef)

        var sinkRow = FuncSlot()
        sinkRow.name = types.strings.Intern("@_CN6strpkg4sinkHNat6StringE")
        sinkRow.sourceName = types.strings.Intern("sink")
        sinkRow.packageName = types.strings.Intern("strpkg")
        sinkRow.signature = types.GetFuncTy([coreStrDef.typeId], types.GetUnitTy())
        sinkRow.defined = false
        let _ = types.AddFunction(sinkRow)

        var fnRow = FuncSlot()
        fnRow.name = types.strings.Intern("@" + fnDecl.mangledName)
        fnRow.sourceName = types.strings.Intern("f")
        fnRow.packageName = types.strings.Intern("strpkg")
        fnRow.signature = types.GetFuncTy([], types.GetUnitTy())
        fnRow.defined = true
        let fnId = types.AddFunction(fnRow)
        types.SetPackageInitFuncIds(fnId, fnId)
        let body = ChirFuncArena(types, functionId: fnId)
        let g = body.CreateGroup()
        let b = body.CreateBlock(g)
        body.SetRootGroup(g); body.SetGroupEntry(g, b)
        body.SetGroupParameters(g, [], returnValue: body.CreateValue(ARENA_LOCAL, types.GetUnitTy()))
        body.AppendExpr(b, ChirExprKind.EXIT, [])
        body.Freeze(verify: false)
        arena.AddFunctionBody(fnId, body)

        ci.plugins.add(ProtocolProbe("strplug", 2, { _ =>
            #"{"patches":[{"op":"before","id":""# + fnId.toString() +
            #"","name":"","value":"","args":[{"op":"static","value":"strpkg.sink","args":[{"op":"string","value":"tag","args":[]}]}]}]}"#
        }, stages: Int64(PLUGIN_STAGE_CHIR_PRE_OPT)), invocation.globalOptions)
        let out = ci.plugins.chir(ci, arena, PLUGIN_STAGE_CHIR_PRE_OPT).getOrThrow()
        let outBody = out.GetBody(fnId).getOrThrow()
        var foundStrConst = false
        for (e in 0..outBody.ExprCount()) {
            if (ArenaExprKind(outBody.ReadExpr(e).kind) == ChirExprKind.CONSTANT) {
                let resVal = outBody.ReadExpr(e).result
                if (outBody.ReadValue(resVal).typeId == coreStrDef.typeId) {
                    foundStrConst = true
                }
            }
        }
        @Expect(foundStrConst, true)
    }

    @TestCase
    func synthesizePluginEntryEmitsNativeFreeForSharedLib(): Unit {
        let invocation = CompilerInvocation()
        invocation.globalOptions.outputMode = OutputMode.SHARED_LIB
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("myplug")
        let sm = ci.GetSourceManager()
        let src = "@CompilerPlugin\npublic class MyPlugin {}\n"
        let fid = sm.AddSource("myplug.cj", src)
        let file = Parser(fid, src, ci.diag.AsBasicDiagnosticEngine(), sm).EnableCustomAnno().ParseTopLevel()
        file.curPackage = pkg
        pkg.files.add(file)
        ci.srcPkgs.add(pkg)

        @Assert(SynthesizePluginEntry(ci), true)
        @Assert(pkg.files.size, 2)
        var sawDispatch = false
        var sawFree = false
        for (d in pkg.files[1].decls) {
            if (d.identifier.Val() == "cjcj_plugin_v2_dispatch") { sawDispatch = true }
            if (d.identifier.Val() == "cjcj_plugin_v2_free") { sawFree = true }
        }
        @Expect(sawDispatch, true)
        @Expect(sawFree, true)
    }

    @TestCase
    func replaceBodyAllowsCustomAnnoAndEHWithCompileOptions(): Unit {
        let invocation = CompilerInvocation()
        invocation.globalOptions.enableEH = true
        let ci = CompilerInstance(invocation, DiagnosticEngine())
        let pkg = Package("ehbodypkg")
        let sm = ci.GetSourceManager()
        let src = "public func target(): Unit {}\n"
        let fid = sm.AddSource("ehbody.cj", src)
        let file = Parser(fid, src, ci.diag.AsBasicDiagnosticEngine(), sm).EnableCustomAnno().ParseTopLevel()
        file.curPackage = pkg
        pkg.files.add(file)
        ci.srcPkgs.add(pkg)

        ci.plugins.add(ProtocolProbe("ehbody", 2, { req =>
            for (d in req.list("declarations")) {
                if (d.text("name") == "target") {
                    return #"{"patches":[{"op":"body","id":""# + d.text("id") +
                        #"","value":"{ perform 1 }"}]}"#
                }
            }
            #"{"patches":[]}"#
        }, stages: Int64(PLUGIN_STAGE_PARSE)), invocation.globalOptions)
        @Assert(ci.plugins.parse(ci), true)
        @Expect(ci.diag.GetErrorCount(), 0u64)
        let fn = (pkg.files[0].decls[0] as FuncDecl).getOrThrow()
        let bodyText = fn.funcBody.getOrThrow().body.getOrThrow().ToString()
        @Expect(bodyText.contains("perform"), true)
    }

    @TestCase
    func protocolPluginCallNativeUsesPluginFreeHook(): Unit {
        gNativeFreeCount = 0
        let plugin = ProtocolPlugin(testNativeDispatch, release: Some(testNativeFree))
        let desc = plugin.describe()
        @Expect(desc.id, "native_free_probe")
        @Expect(gNativeFreeCount, 1)
    }
}
