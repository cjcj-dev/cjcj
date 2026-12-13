package cjcj::frontend

import cjcj::ast.Package as ASTPackage
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.{ArenaPhase5BWirePackage, FixtureGroup, FixturePackage, CHIRBuilder, ChirArenaPackage,
    ChirArenaVerifier, ChirArenaWirePackage, ChirFuncArena, ChirTypeArena, DebugLocation, ExprKind, ExtendDef,
    FuncSlot, ToCHIRPhase, ToCHIRPhaseIndex}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::chir.Attribute as ChirAttribute
import cjcj::chir.Linkage as ChirLinkage
import cjcj::chir.LinkageToInt as ChirLinkageToInt
import cjcj::chir.CHIRContext as PluginCHIRContext
import cjcj::chir.Package as PluginCHIRPackage
import cjcj::chir.Parameter as PluginCHIRParameter
import cjcj::chir.Position as ChirPosition
import cjcj::chir.Type as PluginCHIRType
import cjcj::meta_transformation.MetaTransform
import cjcj::option.{CandidateEmitCHIRPhase, TempFileManager}
import std.collection.{ArrayList}
import std.fs.{Directory, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

private class PluginBodyProbe <: MetaTransform<ChirFuncArena> {
    let names = ArrayList<String>()

    public init() { super() }

    public func Run(body: ChirFuncArena): Unit {
        let types = body.Types()
        names.add(types.ReadString(types.ReadFunction(body.FunctionId()).name))
    }
}

private class SplitPluginEntry <: MetaTransform<ChirFuncArena> {
    public init() { super() }

    public func Run(body: ChirFuncArena): Unit {
        let group = body.RootGroup()
        let entry = body.ReadGroup(group).entry
        let target = body.CreateBlock(group)
        body.RemoveExpr(body.ReadBlock(entry).lastExpr)
        body.AppendExpr(entry, ExprKind.GOTO, [body.ReadBlock(target).value])
        body.AppendExpr(target, ExprKind.EXIT, [])
    }
}

private class EditPluginPackage <: MetaTransform<ChirArenaPackage> {
    let invalid: Bool
    var edited = false

    public init(invalid: Bool) {
        super()
        this.invalid = invalid
    }

    public func Run(pkg: ChirArenaPackage): Unit {
        let types = pkg.typeArena
        var fn = types.ReadFunction(pkg.initFunc)
        fn.sourceName = types.strings.Intern("editedInit")
        types.SetFunction(pkg.initFunc, fn)
        let id = pkg.globals[0]
        var global = types.ReadGlobal(id)
        // Replace the initializer through the body directory alone.
        pkg.DetachBody(global.initializer)
        var added = FuncSlot()
        added.name = types.strings.Intern("@pluginInit")
        added.signature = fn.signature
        added.packageName = fn.packageName
        let newId = types.AddFunction(added)
        let initializer = ChirFuncArena(types, functionId: newId)
        let group = initializer.CreateGroup()
        initializer.SetRootGroup(group)
        let block = initializer.CreateBlock(group)
        initializer.SetGroupEntry(group, block)
        initializer.AppendExpr(block, ExprKind.EXIT, [])
        pkg.AddFunctionBody(newId, initializer)
        global.initializer = newId
        types.SetGlobal(id, global)

        let body = pkg.GetBody(pkg.initFunc).getOrThrow()
        let entry = body.ReadGroup(body.RootGroup()).entry
        body.RemoveExpr(body.ReadBlock(entry).lastExpr)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        // An unattached group is legal during editing but fails verification.
        if (invalid) { body.CreateGroup() }
        edited = true
    }
}

@Test
class ExecutePluginTest {
    private let declarationLocation = DebugLocation("declarations.cj", 1u32, ChirPosition(7, 2), ChirPosition(7, 12))

    private func MakePackageWithInit(builder: CHIRBuilder): PluginCHIRPackage {
        let context = builder.context
        let pkg = builder.CreatePackage("declarations")
        let initFn = builder.CreateFunction(context.GetFuncTy(ArrayList<PluginCHIRType>(), context.GetUnitTy()),
            "init", packageName: pkg.GetName())
        let group = FixtureGroup(builder, initFn)
        let block = group.Block()
        group.SetEntryBlock(block)
        block.Exit()
        pkg.SetPackageInitFunc(initFn)
        pkg.SetPackageLiteralInitFunc(initFn)
        return pkg
    }

    private func RawPluginInstance(root: String): CompilerInstance {
        let invocation = CompilerInvocation()
        let opts = invocation.globalOptions
        opts.output = root + "/edited.chir"
        opts.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
        opts.pluginPaths.add("edit")
        let instance = CompilerInstance(invocation, DiagnosticEngine())
        instance.metaTransformPluginBuilder.SetIsCppPlugin(true)
        return instance
    }

    @TestCase
    func functionPluginEditsPrivateBodyAndPublishesFrozenResult(): Unit {
        let root = Directory.createTemp(".").toString()
        let instance = RawPluginInstance(root)
        try {
            let data = instance.chirData.getOrThrow()
            let pkg = MakePackageWithInit(CHIRBuilder(data.GetRealCHIRContext()))
            let input = FixturePackage(pkg, freeze: true)
            instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ manager, _ =>
                manager.AddMetaTransform(SplitPluginEntry())
            })
            let compiler = ToCHIR(instance, ASTPackage(pkg.GetName()))
            let result = compiler.RunLoweredArenaPipeline(input, pkg, 1).getOrThrow()
            data.AppendNewRealPackage(result)
            let updated = data.GetArenaPackage().getOrThrow()
            let body = updated.GetBody(updated.initFunc).getOrThrow()
            @Expect(input.GetBody(input.initFunc).getOrThrow().BlockCount(), 1u32)
            @Assert(body.BlockCount(), 2u32)
            ChirArenaVerifier.Verify(body)
            let term = body.ReadBlock(body.ReadGroup(body.RootGroup()).entry).lastExpr
            let frozen = try {
                body.SetExprLocation(term, 0)
                false
            } catch (_: IllegalStateException) { true }
            @Expect(frozen)
            let wire = ChirArenaDeserializer.Deserialize(instance.invocation.globalOptions.output)
            @Expect(wire.functions[0].BlockCount(), 2u32)
        } finally {
            instance.FreeCHIRData()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func packagePluginRefreshesDeclarationsAndMetadataOrRollsBack(): Unit {
        for (invalid in [false, true]) {
            let root = Directory.createTemp(".").toString()
            let instance = RawPluginInstance(root)
            try {
                let data = instance.chirData.getOrThrow()
                let context = data.GetRealCHIRContext()
                let builder = CHIRBuilder(context)
                let pkg = MakePackageWithInit(builder)
                let fn = pkg.GetPackageInitFunc().getOrThrow()
                let oldInit = builder.CreateFunction(fn.GetFuncType().getOrThrow(), "oldInit", packageName: pkg.GetName())
                FixtureGroup(builder, oldInit).Block().Exit()
                let global = builder.CreateGlobalVar(context.GetRefTy(context.GetInt64Ty()), "answer")
                global.EnableAttr(ChirAttribute.CONST)
                global.SetInitFunc(oldInit)
                let input = FixturePackage(pkg, freeze: true)
                @Assert(input.initFuncsForConstVar.toArray(), [input.FindFunctionId(oldInit).getOrThrow()])
                let original = input.GetBody(input.initFunc).getOrThrow()
                let entry = original.ReadGroup(original.RootGroup()).entry
                input.maybeUnreachable[(UInt64(input.initFunc) << 32) | UInt64(entry)] = original.ReadBlock(entry).lastExpr
                let transform = EditPluginPackage(invalid)
                instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ manager, _ =>
                    manager.AddMetaTransform(transform)
                })
                let compiler = ToCHIR(instance, ASTPackage(pkg.GetName()))
                let result = compiler.RunLoweredArenaPipeline(input, pkg, 1)
                @Assert(transform.edited)
                @Expect(refEq(global.GetInitFunc().getOrThrow(), oldInit))
                @Expect(original.ExprCount(), 1u32)
                if (invalid) {
                    @Expect(result.isNone())
                    @Expect(instance.diag.GetErrorCount() > 0)
                    @Expect(refEq(context.GetCurPackage().getOrThrow(), pkg))
                    continue
                }
                let cold = result.getOrThrow()
                data.AppendNewRealPackage(cold)
                let updated = data.GetArenaPackage().getOrThrow()
                let initFn = cold.GetPackageInitFunc().getOrThrow()
                @Expect(initFn.GetSrcCodeIdentifier(), "editedInit")
                let pluginInit = cold.TryGetGlobalFunc("@pluginInit").getOrThrow()
                let newId = updated.typeArena.BoundFunction(pluginInit).getOrThrow()
                @Expect(updated.GetBody(newId).isSome())
                @Expect(updated.typeArena.ReadFunction(newId).defined)
                @Expect(refEq(cold.GetGlobalVarsRef()[0].GetInitFunc().getOrThrow(), pluginInit))
                @Expect(updated.initFuncsForConstVar.toArray(), [newId])
                let detached = cold.TryGetGlobalFunc(oldInit.GetIdentifier()).getOrThrow()
                let oldId = updated.typeArena.BoundFunction(detached).getOrThrow()
                @Expect(updated.GetBody(oldId).isNone())
                @Expect(!updated.typeArena.ReadFunction(oldId).defined)
                let body = updated.GetBody(updated.initFunc).getOrThrow()
                let block = body.ReadGroup(body.RootGroup()).entry
                let key = (UInt64(updated.initFunc) << 32) | UInt64(block)
                @Expect(updated.maybeUnreachable[key], body.ReadBlock(block).lastExpr)
                let wire = ChirArenaDeserializer.Deserialize(instance.invocation.globalOptions.output)
                @Expect(wire.types.ReadString(wire.types.ReadFunction(wire.initFunc).sourceName), "editedInit")
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    @TestCase
    func productionPluginAndEmissionPreserveBodylessDeclarations(): Unit {
        for (phase in [CandidateEmitCHIRPhase.RAW, CandidateEmitCHIRPhase.OPT, CandidateEmitCHIRPhase.NA]) {
            let root = Directory.createTemp(".").toString()
            let invocation = CompilerInvocation()
            let opts = invocation.globalOptions
            opts.output = root + "/emitted.chir"
            opts.emitCHIRPhase = phase
            opts.pluginPaths.add("declaration-probe")
            let manager = TempFileManager.Instance()
            if (phase == CandidateEmitCHIRPhase.NA) {
                opts.saveTemps = true
                opts.tempFolderPath = root
                @Assert(manager.Init(opts, false))
            }
            let instance = CompilerInstance(invocation, DiagnosticEngine())
            try {
                let context = instance.chirData.getOrThrow().GetRealCHIRContext()
                let builder = CHIRBuilder(context)
                let pkg = MakePackageWithInit(builder)
                let int = context.GetInt64Ty()
                let signature = context.GetFuncTy(ArrayList<PluginCHIRType>([int, int]), context.GetUnitTy())
                let named = builder.CreateFunction(signature, "named", packageName: pkg.GetName())
                let signatureOnly = builder.CreateFunction(signature, "signature_only", packageName: pkg.GetName())
                for (name in ["left", "right"]) {
                    let param = builder.CreateParameter(int, declarationLocation, named)
                    param.SetIdentifier("%" + name + "_arg")
                    param.SetSrcCodeIdentifier(name)
                    param.EnableAttr(ChirAttribute.NO_DEBUG_INFO)
                }
                let imported = builder.CreateFunction(signature, "imported", packageName: pkg.GetName())
                imported.EnableAttr(ChirAttribute.IMPORTED)
                let body = FixtureGroup(builder, imported)
                let entry = body.Block()
                body.SetEntryBlock(entry)
                entry.Exit()
                for (i in 0..2) {
                    let line = UInt32(11 + i)
                    let loc = DebugLocation("imported.cj", 2u32, ChirPosition(line, 3), ChirPosition(line, 8),
                        scopeInfo: ArrayList<Int64>([0, i + 1]))
                    let param = builder.CreateParameter(int, loc, imported)
                    param.SetIdentifier("%imported_arg" + i.toString())
                    param.SetSrcCodeIdentifier("arg" + i.toString())
                    param.EnableAttr(if (i == 0) { ChirAttribute.NO_DEBUG_INFO } else { ChirAttribute.CONST })
                    param.SetDebugLocationInfoForWarning(declarationLocation)
                }
                let defaultHelper = builder.CreateFunction(context.GetFuncTy(ArrayList<PluginCHIRType>(), int),
                    "default_arg", packageName: pkg.GetName())
                defaultHelper.SetParamDftValHostParam(imported.GetParam(0))
                let importedParams = imported.GetParams().toArray()
                let global = builder.CreateGlobalVar(context.GetRefTy(int), "state", packageName: pkg.GetName())
                global.AddFeature("global_feature")
                let record = builder.CreateStructDef(pkg.GetName(), "Record")
                record.SetType(context.GetStructTy(record, ArrayList<PluginCHIRType>()))
                record.SetDebugLocation(declarationLocation)
                pkg.AddStruct(record)
                let arena = FixturePackage(pkg)
                @Assert(arena.HasBody(arena.FindFunctionId(imported).getOrThrow()))

                let seen = Box<Option<PluginCHIRPackage>>(None)
                let probe = PluginBodyProbe()
                instance.metaTransformPluginBuilder.SetIsCppPlugin(true)
                instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ transforms, target =>
                    transforms.AddMetaTransform(probe)
                    let restored = target.context.GetCurPackage().getOrThrow()
                    CheckProductionDeclarations(restored, named.GetIdentifier(), signatureOnly.GetIdentifier())
                    CheckImportedParams(restored, imported.GetIdentifier(), importedParams, defaultHelper.GetIdentifier())
                    seen.value = Some(restored)
                })
                let compiler = ToCHIR(instance, ASTPackage(pkg.GetName()))
                @Assert(compiler.RunLoweredArenaPipeline(arena, pkg, 1).isSome())
                @Assert(seen.value.isSome())
                @Expect(probe.names.size, 2)
                @Expect(probe.names.contains(imported.GetIdentifier()))
                @Expect(!refEq(seen.value.getOrThrow(), pkg))

                let path = if (opts.saveTemps) { root + "/" + pkg.GetName() + ".chir" } else { opts.output }
                let wire = ChirArenaDeserializer.Deserialize(path)
                let expected = if (phase == CandidateEmitCHIRPhase.RAW) { ToCHIRPhase.RAW } else { ToCHIRPhase.OPT }
                @Expect(wire.phase, ToCHIRPhaseIndex(expected))
                let reader = CHIRBuilder(PluginCHIRContext())
                let decoded = ChirArenaDeserializer.BuildPackage(wire)
                let restored = ChirArenaDeserializer.ProjectPluginDeclarations(decoded, reader)
                let restoredFn = restored.TryGetGlobalFunc(imported.GetIdentifier()).getOrThrow()
                @Expect(decoded.typeArena.ReadFunction(decoded.typeArena.BoundFunction(restoredFn).getOrThrow()).defined,
                    phase == CandidateEmitCHIRPhase.RAW)
                CheckProductionDeclarations(restored, named.GetIdentifier(), signatureOnly.GetIdentifier())
                CheckImportedParams(restored, imported.GetIdentifier(), importedParams, defaultHelper.GetIdentifier())
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    private func CheckImportedParams(pkg: PluginCHIRPackage, name: String, expected: Array<PluginCHIRParameter>,
        defaultHelper: String): Unit {
        let fn = pkg.TryGetGlobalFunc(name).getOrThrow()
        @Assert(fn.GetNumOfParams(), expected.size)
        for (i in 0..expected.size) {
            let param = fn.GetParam(i)
            @Expect(param.GetIdentifier(), expected[i].GetIdentifier())
            @Expect(param.GetSrcCodeIdentifier(), expected[i].GetSrcCodeIdentifier())
            @Expect(param.GetAttributeInfo().GetRawAttrs(), expected[i].GetAttributeInfo().GetRawAttrs())
            @Expect(param.GetDebugLocation() == expected[i].GetDebugLocation())
            @Expect(param.GetDebugLocationInfoForWarning() == expected[i].GetDebugLocationInfoForWarning())
            @Expect(param.GetType().getOrThrow().ToString(), expected[i].GetType().getOrThrow().ToString())
        }
        let helper = pkg.TryGetGlobalFunc(defaultHelper).getOrThrow()
        @Expect(refEq(fn.GetParam(0).paramDftValFunc.getOrThrow(), helper))
        @Expect(refEq(helper.GetParamDftValHostParam().getOrThrow(), fn.GetParam(0)))
        @Expect(fn.GetParam(1).paramDftValFunc.isNone())
    }

    private func CheckProductionDeclarations(pkg: PluginCHIRPackage, named: String, signatureOnly: String): Unit {
        CheckDeclarationParams(pkg, named, signatureOnly)
        let params = pkg.TryGetGlobalFunc(named).getOrThrow().GetParams()
        @Expect(params[0].TestAttr(ChirAttribute.READONLY))
        @Expect(params[0].TestAttr(ChirAttribute.NO_DEBUG_INFO))
        @Expect(params[0].GetDebugLocation().GetAbsPath(), declarationLocation.GetAbsPath())
        @Expect(params[0].GetDebugLocation().GetBeginPos(), declarationLocation.GetBeginPos())
        @Expect(params[0].GetDebugLocation().GetEndPos(), declarationLocation.GetEndPos())
        @Expect(pkg.GetGlobalVarsRef()[0].GetFeatures().toArray(), ["global_feature"])
        let record = pkg.GetAllStructDef()[0]
        @Expect(record.GetDebugLocation().GetAbsPath(), declarationLocation.GetAbsPath())
        @Expect(record.GetDebugLocation().GetBeginPos(), declarationLocation.GetBeginPos())
        @Expect(record.GetDebugLocation().GetEndPos(), declarationLocation.GetEndPos())
    }

    @TestCase
    func pluginRestorationReplacesBuiltinExtendsAndSkipsGenericInstances(): Unit {
        let builder = CHIRBuilder(PluginCHIRContext())
        let pkg = MakePackageWithInit(builder)
        let int = builder.context.GetInt64Ty()
        let old = builder.CreateExtendDef(pkg.GetName(), "int_extension")
        old.SetExtendedType(int)
        pkg.AddExtend(old)
        int.AddExtend(old)
        let generic = builder.CreateExtendDef(pkg.GetName(), "instantiated_extension")
        generic.SetExtendedType(int)
        generic.EnableAttr(ChirAttribute.GENERIC_INSTANTIATED)
        pkg.AddExtend(generic)
        let other = builder.context.GetUInt64Ty()
        let stale = builder.CreateExtendDef(pkg.GetName(), "removed_extension")
        stale.SetExtendedType(other)
        other.AddExtend(stale)

        let wire = ArenaPhase5BWirePackage(FixturePackage(pkg))
        for (_ in 0..2) {
            let restored = ChirArenaDeserializer.ProjectPluginDeclarations(
                ChirArenaDeserializer.BuildPackage(wire), builder)
            CheckBuiltinExtension(restored, int.GetExtends().toArray(), old)
            @Expect(other.GetExtends().isEmpty())
        }

        let previous = builder.context.GetCurPackage().getOrThrow()
        let previousExtension = int.GetExtends()[0]
        let rejected = try {
            ChirArenaDeserializer.ProjectPluginDeclarations(ChirArenaDeserializer.BuildPackage(wire), builder,
                onReady: { => throw IllegalStateException("injected plugin failure") })
            false
        } catch (_: IllegalStateException) { true }
        @Expect(rejected)
        @Expect(refEq(builder.context.GetCurPackage().getOrThrow(), previous))
        @Assert(int.GetExtends().size, 1)
        @Expect(refEq(int.GetExtends()[0], previousExtension))

        other.AddExtend(stale)
        try (plugin = ExecutePlugin()) {
            @Assert(plugin.SerializePackage(wire))
            @Assert(plugin.Execute({ data, size => PluginResult(data: data, size: size, success: true) }))
            let decoded = plugin.DeserializePluginResult().getOrThrow()
            let restored = ChirArenaDeserializer.ProjectPluginDeclarations(decoded, builder)
            CheckBuiltinExtension(restored, int.GetExtends().toArray(), previousExtension)
            @Expect(other.GetExtends().isEmpty())
        }
    }

    private func CheckBuiltinExtension(pkg: PluginCHIRPackage, extensions: Array<ExtendDef>, old: ExtendDef): Unit {
        @Assert(extensions.size, 1)
        @Expect(pkg.GetAllExtendDef().size, 2)
        @Expect(pkg.GetAllExtendDef().any({ definition => refEq(extensions[0], definition) }))
        @Expect(extensions[0].GetIdentifier().endsWith("int_extension"))
        @Expect(!refEq(extensions[0], old))
        @Expect(!extensions[0].TestAttr(ChirAttribute.GENERIC_INSTANTIATED))
    }

    @TestCase
    func pluginCanReplaceArenaPackage(): Unit {
        let input = ChirArenaWirePackage("before", ChirTypeArena(), [])
        let replacement = ChirArenaWirePackage("after", ChirTypeArena(), [])
        try (plugin = ExecutePlugin(), bytes = ChirArenaSerializer.Serialize(replacement)) {
            @Assert(plugin.SerializePackage(input))
            @Assert(plugin.Execute({ data, size =>
                @Expect(ChirArenaDeserializer.Deserialize(data, size).name, "before")
                PluginResult(data: bytes.GetBufferPointer(), size: bytes.size, success: true)
            }))
            let result = plugin.DeserializePluginResult().getOrThrow()
            bytes.close()
            @Expect(result.name, "after")
            let builder = CHIRBuilder(PluginCHIRContext())
            let original = builder.CreatePackage("before")
            let rejected = try {
                ChirArenaDeserializer.ProjectPluginDeclarations(result, builder)
                false
            } catch (_: IllegalArgumentException) { true }
            @Expect(rejected)
            @Expect(refEq(builder.context.GetCurPackage().getOrThrow(), original))
            @Assert(plugin.Execute({ data, _ => PluginResult(data: data, size: 3, success: true) }))
            @Expect(plugin.DeserializePluginResult().isNone())
            @Assert(plugin.Execute({ _, _ => PluginResult(success: true) }))
            @Expect(plugin.DeserializePluginResult().isNone())
        }
    }

    @TestCase
    func pluginAddedDeclarationsKeepLinkageAndFeatures(): Unit {
        let builder = CHIRBuilder(PluginCHIRContext())
        let pkg = MakePackageWithInit(builder)
        try (plugin = ExecutePlugin()) {
            @Assert(plugin.SerializePackage(ArenaPhase5BWirePackage(FixturePackage(pkg))))
            let pluginBuilder = CHIRBuilder(PluginCHIRContext())
            @Assert(plugin.Execute({ data, size =>
                let input = ChirArenaDeserializer.DeserializePackage(data, size)
                ChirArenaDeserializer.ProjectPluginDeclarations(input, pluginBuilder)
                PluginResult(data: data, size: size, success: true)
            }))
            let updated = pluginBuilder.context.GetCurPackage().getOrThrow()
            let context = pluginBuilder.context
            let signature = context.GetFuncTy(ArrayList<PluginCHIRType>(), context.GetUnitTy())
            let ref = context.GetRefTy(context.GetInt64Ty())
            let externalFn = pluginBuilder.CreateFunction(signature, "plugin_external", packageName: updated.GetName())
            let internalFn = pluginBuilder.CreateFunction(signature, "plugin_internal", packageName: updated.GetName())
            let externalVar = pluginBuilder.CreateGlobalVar(ref, "plugin_external_state", packageName: updated.GetName())
            let internalVar = pluginBuilder.CreateGlobalVar(ref, "plugin_internal_state", packageName: updated.GetName())
            internalFn.SetLinkage(ChirLinkage.INTERNAL)
            internalFn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
            internalVar.SetLinkage(ChirLinkage.INTERNAL)
            internalVar.SetLinkTypeInfo(BasicLinkage.INTERNAL)
            externalFn.AddFeature("function_feature")
            externalVar.AddFeature("global_feature")

            let initFn = updated.GetPackageInitFunc().getOrThrow()
            FixtureGroup(pluginBuilder, initFn).Block().Exit()
            try (response = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(updated)))) {
                @Assert(plugin.Execute({ _, _ =>
                    PluginResult(data: response.GetBufferPointer(), size: response.size, success: true)
                }))
                let decoded = plugin.DeserializePluginResult().getOrThrow()
                let restored = ChirArenaDeserializer.ProjectPluginDeclarations(decoded, builder)
                let fn = restored.TryGetGlobalFunc(externalFn.GetIdentifier()).getOrThrow()
                let state = restored.TryGetGlobalVar(externalVar.GetIdentifier()).getOrThrow()
                @Expect(ChirLinkageToInt(fn.GetLinkage()), ChirLinkageToInt(ChirLinkage.EXTERNAL))
                @Expect(ChirLinkageToInt(state.GetLinkage()), ChirLinkageToInt(ChirLinkage.EXTERNAL))
                let internalFunc = restored.TryGetGlobalFunc(internalFn.GetIdentifier()).getOrThrow()
                let internalState = restored.TryGetGlobalVar(internalVar.GetIdentifier()).getOrThrow()
                @Expect(ChirLinkageToInt(internalFunc.GetLinkage()), ChirLinkageToInt(ChirLinkage.INTERNAL))
                @Expect(ChirLinkageToInt(internalState.GetLinkage()), ChirLinkageToInt(ChirLinkage.INTERNAL))
                @Expect(fn.GetFeatures().toArray(), ["function_feature"])
                @Expect(state.GetFeatures().toArray(), ["global_feature"])
            }
        }
    }

    @TestCase
    func responseOwnsImportedBodyAfterPluginCloses(): Unit {
        let builder = CHIRBuilder(PluginCHIRContext())
        let pkg = MakePackageWithInit(builder)
        let fn = pkg.GetPackageInitFunc().getOrThrow()
        fn.EnableAttr(ChirAttribute.IMPORTED)
        let global = builder.CreateGlobalVar(builder.context.GetRefTy(builder.context.GetInt64Ty()), "state")
        global.EnableAttr(ChirAttribute.IMPORTED)
        global.SetInitFunc(fn)
        let wire = ArenaPhase5BWirePackage(FixturePackage(pkg))
        let result = Box<Option<ChirArenaPackage>>(None)
        try (plugin = ExecutePlugin()) {
            @Assert(plugin.SerializePackage(wire))
            @Assert(plugin.Execute({ data, size => PluginResult(data: data, size: size, success: true) }))
            result.value = plugin.DeserializePluginResult()
        }
        let updated = result.value.getOrThrow()
        @Expect(updated.srcCodeImportedFuncs.toArray(), [updated.initFunc])
        @Expect(updated.srcCodeImportedVars.size, 1)
        @Expect(updated.GetBody(updated.initFunc).getOrThrow().ExprCount(), 1u32)
        let cold = ChirArenaDeserializer.ProjectPluginDeclarations(updated, builder)
        @Expect(updated.FindFunctionId(cold.GetPackageInitFunc().getOrThrow()), Some(updated.initFunc))
        @Expect(updated.GetBody(updated.initFunc).getOrThrow().ExprCount(), 1u32)
    }

    @TestCase
    func pluginRoundTripPreservesBodylessDeclarationParameters(): Unit {
        let builder = CHIRBuilder(PluginCHIRContext())
        let pkg = builder.CreatePackage("declarations")
        let unit = builder.context.GetUnitTy()
        let int64 = builder.context.GetInt64Ty()
        let signature = builder.context.GetFuncTy(ArrayList<PluginCHIRType>([int64, int64]), unit)
        let named = builder.CreateFunction(signature, "named", packageName: pkg.GetName())
        let signatureOnly = builder.CreateFunction(signature, "signature_only", packageName: pkg.GetName())
        pkg.SetPackageLiteralInitFunc(builder.CreateFunction(builder.context.GetFuncTy(ArrayList<PluginCHIRType>(), unit),
            "init", packageName: pkg.GetName()))
        let left = builder.CreateParameter(int64, DebugLocation(), named)
        left.SetIdentifier("%left_arg")
        left.SetSrcCodeIdentifier("left")
        let right = builder.CreateParameter(int64, DebugLocation(), named)
        right.SetIdentifier("%right_arg")
        right.SetSrcCodeIdentifier("right")

        try (plugin = ExecutePlugin()) {
            @Assert(plugin.SerializePackage(ArenaPhase5BWirePackage(FixturePackage(pkg))))
            @Assert(plugin.Execute({ data, size =>
                let reader = CHIRBuilder(PluginCHIRContext())
                let parsed = ChirArenaDeserializer.DeserializePackage(data, size)
                let cold = ChirArenaDeserializer.ProjectPluginDeclarations(parsed, reader)
                CheckDeclarationParams(cold, named.GetIdentifier(),
                    signatureOnly.GetIdentifier())
                PluginResult(data: data, size: size, success: true)
            }))
            let decoded = plugin.DeserializePluginResult().getOrThrow()
            let restored = ChirArenaDeserializer.ProjectPluginDeclarations(decoded, builder)
            CheckDeclarationParams(restored, named.GetIdentifier(), signatureOnly.GetIdentifier())
        }
    }

    private func CheckDeclarationParams(pkg: PluginCHIRPackage, named: String, signatureOnly: String): Unit {
        let params = pkg.TryGetGlobalFunc(named).getOrThrow().GetParams()
        @Assert(params.size, 2)
        @Expect(params[0].GetIdentifier(), "%left_arg")
        @Expect(params[0].GetSrcCodeIdentifier(), "left")
        @Expect(params[1].GetIdentifier(), "%right_arg")
        @Expect(params[1].GetSrcCodeIdentifier(), "right")
        @Expect(pkg.TryGetGlobalFunc(signatureOnly).getOrThrow().GetParams().size, 0)
    }

}
