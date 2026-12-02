package cjcj::chir

import cjcj::basic.{DiagnosticEngine, Linkage as BasicLinkage, LinkageToInt as BasicLinkageToInt, SourceManager}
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
        let diag = DiagnosticEngine().ForkForBody()
        diag.SetSourceManager(SourceManager())
        let file = UInt32(diag.GetSourceManager().AddSource("metadata.cj", "", packageName: cold.GetName()))
        let location = DebugLocation("metadata.cj", file, Position(4, 1), Position(4, 15))
        let warning = DebugLocation("metadata.cj", file, Position(2, 1), Position(2, 9))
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
        let record = builder.CreateStructDef(cold.GetName(), "Record")
        cold.AddStruct(record)
        record.SetType(context.GetStructTy(record, ArrayList<Type>()))
        let member = MemberVarInfo("field", intTy)
        member.loc = location
        record.AddInstanceVar(member)
        let warned = builder.CreateGlobalVar(intTy, "warned", srcCodeIdentifier: "warned", packageName: cold.GetName())
        let skipped = builder.CreateGlobalVar(intTy, "skipped", srcCodeIdentifier: "skipped", packageName: cold.GetName())
        let external = builder.CreateGlobalVar(intTy, "external", srcCodeIdentifier: "external",
            packageName: cold.GetName())
        for (global in [warned, skipped, external]) {
            global.EnableAttr(Attribute.PRIVATE)
            global.EnableAttr(Attribute.CONST)
            global.SetInitializer(IntLiteral(intTy, 1))
            global.SetDebugLocation(location)
            global.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        }
        warned.SetDebugLocationInfoForWarning(warning)
        skipped.SetSkipCheck(SkipKind.SKIP_DCE_WARNING)
        external.SetLinkTypeInfo(BasicLinkage.EXTERNAL)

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

        let headers = ArenaRuleHeaders(arena)
        @Expect(headers.skips[Int64(hostId)], UInt8(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
        @Expect(types.DecodeFunctionLocation(headers.functionLocations[Int64(hostId)]).GetBeginPos(), warning.GetBeginPos())
        let row = types.ReadDefinition(types.ImportDefinition(record))
        @Expect(headers.memberLines[types.DeclarationIdAt(row.members, 0)], location.GetBeginPos().line)
        let warnedId = Int64(types.PreparedGlobal(warned))
        let skippedId = Int64(types.PreparedGlobal(skipped))
        @Expect(types.DecodeFunctionLocation(headers.globalLocations[warnedId]).GetBeginPos(), warning.GetBeginPos())
        @Expect(types.DecodeFunctionLocation(headers.globalLocations[skippedId]).GetBeginPos(), location.GetBeginPos())
        @Expect(headers.suppressGlobal[warnedId], false)
        @Expect(headers.suppressGlobal[skippedId], true)
        @Expect(headers.suppressGlobal[Int64(types.PreparedGlobal(external))], true)
        @Assert(ArenaRulesChecking(diag).RunOnPackage(arena, 1))
        let reports = diag.TakeBodyEmissions()
        @Assert(reports.size, 1)
        @Expect(reports[0].errorMessage.contains("warned"))
        @Expect(reports[0].mainHint.range.begin.line, Int64(warning.GetBeginPos().line))
    }

    @TestCase
    func capturesSameNameOverloadMetadataAfterWireRoundTrip(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let cold = builder.CreatePackage("wire_overload_metadata")
        let withParam = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([context.GetInt64Ty()]),
            context.GetUnitTy()), "same", rawMangledName: "same", packageName: cold.GetName())
        let noParam = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy()),
            "same", rawMangledName: "same", packageName: cold.GetName())
        let loc = DebugLocation("wire_overload.cj", 1u32, Position(7, 1), Position(7, 9))
        builder.CreateParameter(context.GetInt64Ty(), loc, withParam)
        let source = ChirArenaPackage.BuildFromLegacyPackageParallel(cold, 1)
        try (data = ChirArenaSerializer.Serialize(source.ToWirePackage())) {
            let bytes = Array<UInt8>(data.size, { i => unsafe { data.GetBufferPointer().read(i) } })
            let arena = ChirArenaPackage.BuildFromWirePackage(ChirArenaDeserializer.Deserialize(bytes))
            let types = arena.typeArena
            let bodies = arena.ToWirePackage().functions
            let withParamId = bodies.filter({ body => body.ValueCount() == 1 })[0].FunctionId()
            let noParamId = bodies.filter({ body => body.ValueCount() == 0 })[0].FunctionId()
            @Assert(arena.FindFunctionId(withParam).isNone() && arena.FindFunctionId(noParam).isNone())
            withParam.SetDebugLocation(loc)
            withParam.SetSkipCheck(SkipKind.SKIP_DCE_WARNING)
            noParam.SetAnnoInfo(AnnoInfo("noParamFactory", ArrayList<CustomAnnoInstance>()))
            CaptureArenaDeclarationMetadata(arena, cold)
            let headers = ArenaRuleHeaders(arena)
            @Expect(headers.skips[Int64(withParamId)], UInt8(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
            @Expect(headers.skips[Int64(noParamId)], 0u8)
            @Expect(types.DecodeFunctionLocation(headers.declarationLocations[Int64(withParamId)]).GetBeginPos(),
                loc.GetBeginPos())
            @Expect(headers.declarationLocations[Int64(noParamId)], 0u64)
            @Expect(arena.wireMetadata.Anno(types, arena.wireMetadata.funcs[noParamId]).GetAnnoFactoryFuncMangledName(),
                "noParamFactory")
            @Expect(arena.wireMetadata.Anno(types, arena.wireMetadata.funcs[withParamId]).GetAnnoFactoryFuncMangledName(),
                "none")

            // Two identical candidates must fail before either metadata row is updated.
            types.AddFunction(types.ReadFunction(noParamId))
            withParam.SetSkipCheck(SkipKind.SKIP_VIC)
            var failure = ""
            try { CaptureArenaDeclarationMetadata(arena, cold) } catch (e: IllegalStateException) { failure = e.message }
            @Expect(failure.contains("ambiguous arena function declaration"))
            @Expect(ArenaRuleHeaders(arena).skips[Int64(withParamId)], UInt8(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
        }
    }
}
