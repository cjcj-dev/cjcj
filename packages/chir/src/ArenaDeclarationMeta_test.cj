package cjcj::chir

import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageToInt}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaDeclarationMetaTest {
    @TestCase
    func capturesBodylessOverloadsByRegisteredIdAndPreservesParameterABI(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let cold = builder.CreatePackage("arena_declaration_metadata")
        let intTy = context.GetInt64Ty()
        let unitTy = context.GetUnitTy()
        let hostType = context.GetFuncTy(ArrayList<Type>([intTy, intTy]), unitTy)
        let host = builder.CreateFunction(hostType, "overload", packageName: cold.GetName())
        let overloadType = context.GetFuncTy(ArrayList<Type>(), unitTy)
        let overload = builder.CreateFunction(overloadType, "overload", packageName: cold.GetName())
        let helper = builder.CreateFunction(overloadType, "defaultHelper", packageName: cold.GetName())
        let location = DebugLocation("metadata.cj", 1u32, Position(4, 1), Position(4, 15))
        let warning = DebugLocation("metadata.cj", 1u32, Position(2, 1), Position(2, 9))
        let first = builder.CreateParameter(intTy, location, host)
        let second = builder.CreateParameter(intTy, location, host)
        helper.SetParamDftValHostParam(first)
        host.SetLinkTypeInfo(BasicLinkage.EXTERNAL_WEAK)
        host.SetDebugLocation(location)
        host.SetDebugLocationInfoForWarning(warning)
        host.SetSkipCheck(SkipKind.SKIP_DCE_WARNING)
        host.SetAnnoInfo(AnnoInfo("hostFactory", ArrayList<CustomAnnoInstance>([
            CustomAnnoInstance("HostAnnotation", ArrayList<String>(["argument"]), location)
        ])))
        second.SetAnnoInfo(AnnoInfo("paramFactory", ArrayList<CustomAnnoInstance>([
            CustomAnnoInstance("ParameterAnnotation", ArrayList<String>(), location)
        ])))

        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(cold, 1)
        let types = arena.typeArena
        let hostId = types.PreparedFunction(host)
        let overloadId = types.PreparedFunction(overload)
        let helperId = types.PreparedFunction(helper)
        @Assert(hostId != overloadId)
        @Assert(arena.FindFunctionId(host).isNone())
        for ((fn, id) in [(host, hostId), (overload, overloadId), (helper, helperId)]) {
            arena.RegisterFunctionId(fn, id)
            @Expect(arena.FindFunctionId(fn), Some(id))
            @Assert(fn.GetBody().isNone())
        }
        CaptureArenaDeclarationMetadata(arena, cold)

        let metadata = arena.wireMetadata
        let hostExtra = metadata.funcs[hostId]
        let annotations = metadata.Anno(types, hostExtra)
        @Expect(annotations.GetAnnoFactoryFuncMangledName(), "hostFactory")
        let instance = annotations.GetCustomAnnoInstances()[0]
        @Expect(instance.GetAnnoClassName(), "HostAnnotation")
        @Expect(instance.GetArgValues().toArray(), ["argument"])
        @Expect(metadata.funcs[overloadId].instances.len, 0u32)
        @Expect(types.ReadFunction(hostId).linkage, UInt8(BasicLinkageToInt(BasicLinkage.EXTERNAL_WEAK)))
        @Expect(types.DecodeFunctionLocation(hostExtra.loc).GetBeginPos(), location.GetBeginPos())
        @Expect(metadata.funcs[helperId].hostFunc, hostId)
        let declaration = arena.ToWirePackage().functions[Int64(hostId)]
        @Expect(metadata.funcs[helperId].hostParam, declaration.ValueIdAt(0))
        let secondKey = (UInt64(hostId) << 32) | UInt64(declaration.ValueIdAt(2))
        @Expect(metadata.Anno(types, metadata.params[secondKey]).GetAnnotations().toArray(), ["ParameterAnnotation"])

        let headers = ArenaRuleHeaders.FromDeclarations(arena, cold)
        @Expect(headers.skips[Int64(hostId)], UInt8(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
        @Expect(types.DecodeFunctionLocation(headers.functionLocations[Int64(hostId)]).GetBeginPos(), warning.GetBeginPos())
    }
}
