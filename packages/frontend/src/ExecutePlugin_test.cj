package cjcj::frontend

import cjcj::chir.{CHIRBuilder, CHIRDeserializer, CHIRSerializer, ChirArenaDeserializer, ChirArenaSerializer,
    ChirArenaWirePackage, ChirTypeArena, DebugLocation}
import cjcj::chir.Block as CHIRBlock
import cjcj::chir.CHIRContext as PluginCHIRContext
import cjcj::chir.Expression as CHIRExpression
import cjcj::chir.Function as PluginCHIRFunction
import cjcj::chir.GlobalVar as PluginCHIRGlobal
import cjcj::chir.Package as PluginCHIRPackage
import cjcj::chir.Type as PluginCHIRType
import std.collection.{ArrayList, HashMap}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ExecutePluginTest {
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
        let stagedRebound = Box<Bool>(false)
        let activeRebound = Box<Bool>(false)
        try (plugin = ExecutePlugin(builder)) {
            @Assert(plugin.SerializePackage(pkg))
            @Assert(plugin.Execute({ data, size => PluginResult(data: data, size: size, success: true) }))
            let result = plugin.DeserializePluginResult(importedFuncs, importedVars, initFuncs, unreachable,
                validateRebind: { target =>
                    if (refEq(target, builder)) {
                        let replayed = context.GetCurPackage().getOrThrow()
                        activeRebound.value = !refEq(replayed, pkg) && replayed.TryGetGlobalFunc(fn.GetIdentifier()).isSome()
                        context.RegisterSourceFileName(1u32, "replacement.cj")
                        let _ = context.GetVArrayTy(unit, 7u64)
                        throw IllegalStateException("injected active rebind failure")
                    }
                    stagedRebound.value = target.context.GetCurPackage().getOrThrow().TryGetGlobalFunc(fn.GetIdentifier()).isSome()
                })
            @Expect(stagedRebound.value)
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
