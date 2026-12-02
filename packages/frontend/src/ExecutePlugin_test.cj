package cjcj::frontend

import cjcj::chir.{CHIRBuilder, CHIRDeserializer, CHIRSerializer, ChirArenaDeserializer, ChirArenaSerializer,
    ChirArenaWirePackage, ChirTypeArena}
import cjcj::chir.Block as CHIRBlock
import cjcj::chir.CHIRContext as PluginCHIRContext
import cjcj::chir.Expression as CHIRExpression
import cjcj::chir.Function as PluginCHIRFunction
import cjcj::chir.GlobalVar as PluginCHIRGlobal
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
