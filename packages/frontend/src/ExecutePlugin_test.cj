package cjcj::frontend

import cjcj::ast.Package as ASTPackage
import cjcj::chir.{ArenaPhase5BWirePackage, BuildArenaPhase5BPackage, CHIRBuilder, CHIRDeserializer, CHIRSerializer,
    ChirArenaDeserializer, ChirArenaSerializer, ChirArenaWirePackage, ChirTypeArena, DebugLocation, ToCHIRPhase,
    ToCHIRPhaseIndex}
import cjcj::chir.Attribute as ChirAttribute
import cjcj::chir.Block as CHIRBlock
import cjcj::chir.CHIRContext as PluginCHIRContext
import cjcj::chir.Expression as CHIRExpression
import cjcj::chir.Function as PluginCHIRFunction
import cjcj::chir.GlobalVar as PluginCHIRGlobal
import cjcj::chir.Package as PluginCHIRPackage
import cjcj::chir.Parameter as PluginCHIRParameter
import cjcj::chir.Position as ChirPosition
import cjcj::chir.Type as PluginCHIRType
import cjcj::option.{CandidateEmitCHIRPhase, TempFileManager}
import std.collection.{ArrayList, HashMap}
import std.fs.{Directory, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ExecutePluginTest {
    private let declarationLocation = DebugLocation("declarations.cj", 1u32, ChirPosition(7, 2), ChirPosition(7, 12))

    private func MakePackageWithInit(builder: CHIRBuilder): PluginCHIRPackage {
        let context = builder.context
        let pkg = builder.CreatePackage("declarations")
        let initFn = builder.CreateFunction(context.GetFuncTy(ArrayList<PluginCHIRType>(), context.GetUnitTy()),
            "init", packageName: pkg.GetName())
        let group = builder.CreateBlockGroup(initFn)
        initFn.InitBody(group)
        let block = builder.CreateBlock(group)
        group.SetEntryBlock(block)
        block.AppendExpression(builder.CreateExit(None, block))
        pkg.SetPackageInitFunc(initFn)
        pkg.SetPackageLiteralInitFunc(initFn)
        return pkg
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
                let body = builder.CreateBlockGroup(imported)
                imported.InitBody(body)
                let entry = builder.CreateBlock(body)
                body.SetEntryBlock(entry)
                entry.AppendExpression(builder.CreateExit(None, entry))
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
                let arena = BuildArenaPhase5BPackage(pkg, detachLegacy: true, context: Some(context))
                @Assert(arena.HasBody(arena.FindFunctionId(imported).getOrThrow()))

                let seen = Box<Option<PluginCHIRPackage>>(None)
                instance.metaTransformPluginBuilder.SetIsCppPlugin(true)
                instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({ _, target =>
                    let restored = target.context.GetCurPackage().getOrThrow()
                    CheckProductionDeclarations(restored, named.GetIdentifier(), signatureOnly.GetIdentifier())
                    CheckImportedParams(restored, imported.GetIdentifier(), importedParams, defaultHelper.GetIdentifier(),
                        true)
                    seen.value = Some(restored)
                })
                let compiler = ToCHIR(instance, ASTPackage(pkg.GetName()))
                @Assert(compiler.RunLoweredArenaPipeline(arena, pkg, 1).isSome())
                @Assert(seen.value.isSome())
                @Expect(!refEq(seen.value.getOrThrow(), pkg))

                let path = if (opts.saveTemps) { root + "/" + pkg.GetName() + ".chir" } else { opts.output }
                let wire = ChirArenaDeserializer.Deserialize(path)
                let expected = if (phase == CandidateEmitCHIRPhase.RAW) { ToCHIRPhase.RAW } else { ToCHIRPhase.OPT }
                @Expect(wire.phase, ToCHIRPhaseIndex(expected))
                let reader = CHIRBuilder(PluginCHIRContext())
                @Assert(ChirArenaDeserializer.RestoreLegacyPackage(wire, reader))
                let restored = reader.context.GetCurPackage().getOrThrow()
                CheckProductionDeclarations(restored, named.GetIdentifier(), signatureOnly.GetIdentifier())
                CheckImportedParams(restored, imported.GetIdentifier(), importedParams, defaultHelper.GetIdentifier(),
                    phase == CandidateEmitCHIRPhase.RAW)
            } finally {
                instance.FreeCHIRData()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    private func CheckImportedParams(pkg: PluginCHIRPackage, name: String, expected: Array<PluginCHIRParameter>,
        defaultHelper: String, hasBody: Bool): Unit {
        let fn = pkg.TryGetGlobalFunc(name).getOrThrow()
        @Expect(fn.GetBody().isSome(), hasBody)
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

        let wire = ArenaPhase5BWirePackage(BuildArenaPhase5BPackage(pkg))
        for (_ in 0..2) {
            let rebindCount = [0]
            @Assert(ChirArenaDeserializer.RestoreLegacyPackage(wire, builder, rebind: { target =>
                rebindCount[0]++
                PrepareRestoredPluginPackage(target)
            }))
            @Expect(rebindCount[0], 1)
            let restored = builder.context.GetCurPackage().getOrThrow()
            let extensions = int.GetExtends()
            @Assert(extensions.size, 1)
            @Expect(other.GetExtends().isEmpty())
            @Expect(restored.GetAllExtendDef().size, 2)
            @Expect(restored.GetAllExtendDef().any({ definition => refEq(extensions[0], definition) }))
            @Expect(extensions[0].GetIdentifier().endsWith("int_extension"))
            @Expect(!refEq(extensions[0], old))
            @Expect(!extensions[0].TestAttr(ChirAttribute.GENERIC_INSTANTIATED))
        }

        let previous = builder.context.GetCurPackage().getOrThrow()
        let previousExtension = int.GetExtends()[0]
        @ExpectThrows[IllegalStateException](ChirArenaDeserializer.RestoreLegacyPackage(wire, builder,
            rebind: { target =>
                PrepareRestoredPluginPackage(target)
                if (refEq(target, builder)) { throw IllegalStateException("injected active rebind failure") }
            }))
        @Expect(refEq(builder.context.GetCurPackage().getOrThrow(), previous))
        @Assert(int.GetExtends().size, 1)
        @Expect(refEq(int.GetExtends()[0], previousExtension))
    }

    @TestCase
    func pluginCanReplaceArenaPackage(): Unit {
        let builder = CHIRBuilder(PluginCHIRContext())
        let input = ChirArenaWirePackage("before", ChirTypeArena(), [])
        let replacement = ChirArenaWirePackage("after", ChirTypeArena(), [])
        try (plugin = ExecutePlugin(builder), bytes = ChirArenaSerializer.Serialize(replacement)) {
            @Assert(plugin.SerializePackage(input))
            @Assert(plugin.Execute({ data, size =>
                @Expect(ChirArenaDeserializer.Deserialize(data, size).name, "before")
                PluginResult(data: bytes.GetBufferPointer(), size: bytes.size, success: true)
            }))
            @Expect(plugin.DeserializePluginResult().getOrThrow().name, "after")
        }
    }

    @TestCase
    func legacyRestoreFailureKeepsOriginalPackageAndReferences(): Unit {
        let builder = CHIRBuilder(PluginCHIRContext())
        let pkg = builder.CreatePackage("before")
        let unit = builder.context.GetUnitTy()
        let signature = builder.context.GetFuncTy(ArrayList<PluginCHIRType>(), unit)
        let fn = builder.CreateFunction(signature, "run", packageName: pkg.GetName())
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        let start = builder.CreateBlock(group)
        let end = builder.CreateBlock(group)
        group.SetEntryBlock(start)
        let jump = builder.CreateGoTo(end, start)
        start.AppendExpression(jump)
        end.AppendExpression(builder.CreateExit(None, end))
        pkg.SetPackageLiteralInitFunc(fn)
        let global = builder.CreateGlobalVar(builder.context.GetRefTy(unit), "state", packageName: pkg.GetName())
        global.SetInitFunc(fn)
        let importedFuncs = ArrayList<PluginCHIRFunction>([fn])
        let importedVars = ArrayList<PluginCHIRGlobal>([global])
        let initFuncs = ArrayList<PluginCHIRFunction>([fn])
        let unreachable = HashMap<CHIRBlock, CHIRExpression>([(end, jump)])

        let replacementBuilder = CHIRBuilder(PluginCHIRContext())
        let replacement = replacementBuilder.CreatePackage("after")
        let replacementContext = replacementBuilder.context
        replacement.SetPackageLiteralInitFunc(replacementBuilder.CreateFunction(
            replacementContext.GetFuncTy(ArrayList<PluginCHIRType>(), replacementContext.GetUnitTy()), "init"))
        replacementBuilder.CreateGlobalVar(replacementContext.GetInt64Ty(), "non_ref_global")
        try (plugin = ExecutePlugin(builder), response = ChirArenaSerializer.SerializeLegacyPackage(replacement)) {
            @Assert(plugin.SerializePackage(pkg))
            @Assert(plugin.Execute({ _, _ =>
                PluginResult(data: response.GetBufferPointer(), size: response.size, success: true)
            }))
            @Assert(plugin.DeserializePluginResult().getOrThrow().name, "after")
            @Expect(plugin.DeserializePluginResult(importedFuncs, importedVars, initFuncs, unreachable).isNone())
            @Expect(refEq(builder.context.GetCurPackage().getOrThrow(), pkg))
            @Assert(importedFuncs.size, 1)
            @Assert(importedVars.size, 1)
            @Assert(initFuncs.size, 1)
            @Assert(unreachable.size, 1)
            @Expect(refEq(importedFuncs[0], fn))
            @Expect(refEq(importedVars[0], global))
            @Expect(refEq(initFuncs[0], fn))
            @Expect(refEq(unreachable[end], jump))
        }
    }

    @TestCase
    func lateRebindFailureRestoresOriginalPackageAndReferences(): Unit {
        let builder = CHIRBuilder(PluginCHIRContext())
        let context = builder.context
        let pkg = builder.CreatePackage("before")
        let unit = context.GetUnitTy()
        let signature = context.GetFuncTy(ArrayList<PluginCHIRType>(), unit)
        let fn = builder.CreateFunction(signature, "run", packageName: pkg.GetName())
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        let start = builder.CreateBlock(group)
        let end = builder.CreateBlock(group)
        group.SetEntryBlock(start)
        let jump = builder.CreateGoTo(end, start)
        start.AppendExpression(jump)
        end.AppendExpression(builder.CreateExit(None, end))
        pkg.SetPackageLiteralInitFunc(fn)
        let global = builder.CreateGlobalVar(context.GetRefTy(unit), "state", packageName: pkg.GetName())
        global.SetInitFunc(fn)
        builder.MergeAllocatedInstance()
        let pending = builder.CreateFunction(signature, "pending", packageName: pkg.GetName())
        let allocations = context.GetAllocatedValues()
        let pendingAllocations = builder.GetUnpublishedValues()
        let nodeCount = context.GetAllNodesNum()
        let types = context.dynamicAllocatedTys
        let typeCount = context.GetTypesNum()
        let sourceFiles = context.GetFileNameMap()
        context.RegisterSourceFileName(1u32, "original.cj")
        let importedFuncs = ArrayList<PluginCHIRFunction>([fn])
        let importedVars = ArrayList<PluginCHIRGlobal>([global])
        let initFuncs = ArrayList<PluginCHIRFunction>([fn])
        let unreachable = HashMap<CHIRBlock, CHIRExpression>([(end, jump)])
        let rebindCount = [0]
        let activeRebound = Box<Bool>(false)
        try (plugin = ExecutePlugin(builder)) {
            @Assert(plugin.SerializePackage(pkg))
            @Assert(plugin.Execute({ data, size => PluginResult(data: data, size: size, success: true) }))
            let result = plugin.DeserializePluginResult(importedFuncs, importedVars, initFuncs, unreachable,
                validateRebind: { target =>
                    rebindCount[0]++
                    if (refEq(target, builder)) {
                        let replayed = context.GetCurPackage().getOrThrow()
                        activeRebound.value = !refEq(replayed, pkg) && replayed.TryGetGlobalFunc(fn.GetIdentifier()).isSome()
                        context.RegisterSourceFileName(1u32, "replacement.cj")
                        let _ = context.GetVArrayTy(unit, 7u64)
                        throw IllegalStateException("injected active rebind failure")
                    }
                })
            @Expect(rebindCount[0], 1)
            @Expect(activeRebound.value)
            @Expect(result.isNone())
            @Expect(refEq(context.GetCurPackage().getOrThrow(), pkg))
            @Expect(refEq(pkg.GetPackageLiteralInitFunc().getOrThrow(), fn))
            @Expect(refEq(context.GetAllocatedValues(), allocations))
            @Assert(allocations.size, 2)
            @Expect(refEq(allocations[0], fn))
            @Expect(refEq(allocations[1], global))
            @Expect(context.GetAllNodesNum(), nodeCount)
            @Expect(refEq(builder.GetUnpublishedValues(), pendingAllocations))
            @Assert(pendingAllocations.size, 1)
            @Expect(refEq(pendingAllocations[0], pending))
            @Expect(refEq(context.dynamicAllocatedTys, types))
            @Expect(context.GetTypesNum(), typeCount)
            @Expect(refEq(context.GetFileNameMap(), sourceFiles))
            @Expect(context.GetSourceFileName(1u32), "original.cj")
            @Assert(importedFuncs.size, 1)
            @Assert(importedVars.size, 1)
            @Assert(initFuncs.size, 1)
            @Assert(unreachable.size, 1)
            @Expect(refEq(importedFuncs[0], fn))
            @Expect(refEq(importedVars[0], global))
            @Expect(refEq(initFuncs[0], fn))
            @Expect(refEq(unreachable[end], jump))
        }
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

        try (plugin = ExecutePlugin(builder)) {
            @Assert(plugin.SerializePackage(pkg))
            @Assert(plugin.Execute({ data, size =>
                let reader = CHIRBuilder(PluginCHIRContext())
                @Assert(CHIRDeserializer.Deserialize(data, size, reader))
                CheckDeclarationParams(reader.context.GetCurPackage().getOrThrow(), named.GetIdentifier(),
                    signatureOnly.GetIdentifier())
                PluginResult(data: data, size: size, success: true)
            }))
            let restored = plugin.DeserializePluginResult(ArrayList<PluginCHIRFunction>(), ArrayList<PluginCHIRGlobal>(),
                ArrayList<PluginCHIRFunction>(), HashMap<CHIRBlock, CHIRExpression>()).getOrThrow()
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

    @TestCase
    func pluginRoundTripRebindsLegacyReferences(): Unit {
        let builder = CHIRBuilder(PluginCHIRContext())
        let pkg = builder.CreatePackage("legacy_plugin")
        let fn = builder.CreateFunction(builder.context.GetFuncTy(ArrayList<PluginCHIRType>(), builder.context.GetUnitTy()),
            "run", packageName: pkg.GetName())
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        let start = builder.CreateBlock(group)
        let end = builder.CreateBlock(group)
        group.SetEntryBlock(start)
        let jump = builder.CreateGoTo(end, start)
        start.AppendExpression(jump)
        end.AppendExpression(builder.CreateExit(None, end))
        pkg.SetPackageInitFunc(fn)
        pkg.SetPackageLiteralInitFunc(fn)
        let global = builder.CreateGlobalVar(builder.context.GetRefTy(builder.context.GetUnitTy()), "state",
            packageName: pkg.GetName())
        global.SetInitFunc(fn)
        fn.AddFeature("function_feature")
        global.AddFeature("global_feature")
        let importedFuncs = ArrayList<PluginCHIRFunction>()
        importedFuncs.add(fn)
        let importedVars = ArrayList<PluginCHIRGlobal>()
        importedVars.add(global)
        let initFuncs = ArrayList<PluginCHIRFunction>()
        initFuncs.add(fn)
        let unreachable = HashMap<CHIRBlock, CHIRExpression>([(end, jump)])
        try (plugin = ExecutePlugin(builder), response = CHIRSerializer.Serialize(pkg)) {
            @Assert(plugin.SerializePackage(pkg))
            @Assert(plugin.Execute({ _, _ => PluginResult(success: true) }))
            @Expect(plugin.DeserializePluginResult(importedFuncs, importedVars, initFuncs, unreachable).isNone())
            @Expect(refEq(builder.context.GetCurPackage().getOrThrow(), pkg))
            @Expect(importedFuncs.size, 1)

            @Assert(plugin.Execute({ data, size =>
                let reader = CHIRBuilder(PluginCHIRContext())
                @Assert(CHIRDeserializer.Deserialize(data, size, reader))
                let outgoing = reader.context.GetCurPackage().getOrThrow()
                @Expect(outgoing.GetName(), "legacy_plugin")
                @Expect(outgoing.GetPackageInitFunc().getOrThrow().GetFeatures().toArray(), ["function_feature"])
                @Expect(outgoing.GetGlobalVarsWithInit()[0].GetFeatures().toArray(), ["global_feature"])
                PluginResult(data: response.GetBufferPointer(), size: response.size, success: true)
            }))
            let result = plugin.DeserializePluginResult(importedFuncs, importedVars, initFuncs, unreachable).getOrThrow()
            let restored = result.GetPackageInitFunc().getOrThrow()
            @Expect(refEq(result.GetPackageLiteralInitFunc().getOrThrow(), restored))
            @Expect(!refEq(restored, fn))
            @Expect(restored.GetFeatures().toArray(), ["function_feature"])
            @Expect(refEq(importedFuncs[0], restored))
            @Expect(refEq(initFuncs[0], restored))
            @Expect(refEq(importedVars[0], result.GetGlobalVarsWithInit()[0]))
            @Expect(importedVars[0].GetFeatures().toArray(), ["global_feature"])
            let blocks = restored.GetBody().getOrThrow().GetAllBlocks()
            @Expect(refEq(unreachable[blocks[1]], blocks[0].GetTerminator().getOrThrow()))
        }
    }
}
