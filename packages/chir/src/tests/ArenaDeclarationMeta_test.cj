package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.opt.{ArenaRuleHeaders, ArenaRulesChecking, ArenaSetMemRegion, RebindArenaPipelineMetadata}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::basic.{DiagnosticEngine, Linkage as BasicLinkage, LinkageToInt as BasicLinkageToInt, SourceManager}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaDeclarationMetaTest {
    @TestCase
    func pluginMetadataRebindsOverloadsAfterDeclarationReordering(): Unit {
        let beforeBuilder = CHIRBuilder(CHIRContext())
        let afterBuilder = CHIRBuilder(CHIRContext())
        let before = beforeBuilder.CreatePackage("overloads")
        let after = afterBuilder.CreatePackage("overloads")
        let oldInt = MakeOverload(beforeBuilder, before, beforeBuilder.context.GetInt64Ty())
        let oldBool = MakeOverload(beforeBuilder, before, beforeBuilder.context.GetBoolTy())
        let newBool = MakeOverload(afterBuilder, after, afterBuilder.context.GetBoolTy())
        let newInt = MakeOverload(afterBuilder, after, afterBuilder.context.GetInt64Ty())
        let original = FixturePackage(before)
        let restored = FixturePackage(after)
        let oldIntId = original.FindFunctionId(oldInt).getOrThrow()
        let oldBoolId = original.FindFunctionId(oldBool).getOrThrow()
        let newIntId = restored.FindFunctionId(newInt).getOrThrow()
        let newBoolId = restored.FindFunctionId(newBool).getOrThrow()
        @Assert(oldIntId != newIntId && oldBoolId != newBoolId)
        original.initFuncsForConstVar.add(all: [oldIntId, oldBoolId])
        for (id in [oldIntId, oldBoolId]) {
            let body = original.GetBody(id).getOrThrow()
            original.maybeUnreachable[(UInt64(id) << 32) | 1u64] = body.ReadBlock(0).lastExpr
        }

        RebindArenaPipelineMetadata(original, restored)

        @Expect(restored.initFuncsForConstVar.toArray(), [newIntId, newBoolId])
        @Expect(restored.maybeUnreachable.size, 2)
        for (id in [newIntId, newBoolId]) {
            let body = restored.GetBody(id).getOrThrow()
            @Expect(restored.maybeUnreachable.get((UInt64(id) << 32) | 1u64), Some(body.ReadBlock(0).lastExpr))
        }
    }

    private func AddArenaFunc(types: ChirTypeArena, name: String, pkg: String, signature: ChirTypeId,
        defined!: Bool = true): FuncId {
        var row = FuncSlot()
        row.name = types.InternString(name)
        row.packageName = types.InternString(pkg)
        row.signature = signature
        row.defined = defined
        return types.AddFunction(row)
    }

    private func AddArenaStruct(types: ChirTypeArena, name: String, pkg: String): DefId {
        var row = DefSlot()
        row.name = types.InternString(name)
        row.packageName = types.InternString(pkg)
        row.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_STRUCT))
        return types.ReserveDefinition(row)
    }

    @TestCase
    func pluginMetadataDoesNotFalseBindDeletedOverloadOrInvalidSignature(): Unit {
        let oldTypes = ChirTypeArena()
        let before = ChirArenaPackage(oldTypes, name: "overloads")
        let intSig = oldTypes.GetFuncTy([oldTypes.GetInt64Ty()], oldTypes.GetUnitTy())
        let boolSig = oldTypes.GetFuncTy([oldTypes.GetBoolTy()], oldTypes.GetUnitTy())
        let oldInt = AddArenaFunc(oldTypes, "overloaded", "overloads", intSig)
        let _ = AddArenaFunc(oldTypes, "overloaded", "overloads", boolSig)
        let oldPkgADef = AddArenaStruct(oldTypes, "Box", "pkg_a")
        let oldPkgBDef = AddArenaStruct(oldTypes, "Box", "pkg_b")
        let oldBoxASig = oldTypes.GetFuncTy([oldTypes.GetStructTy(oldPkgADef, [])], oldTypes.GetUnitTy())
        let oldBoxBSig = oldTypes.GetFuncTy([oldTypes.GetStructTy(oldPkgBDef, [])], oldTypes.GetUnitTy())
        let oldBoxA = AddArenaFunc(oldTypes, "takeBox", "overloads", oldBoxASig)
        let oldBoxB = AddArenaFunc(oldTypes, "takeBox", "overloads", oldBoxBSig)
        let oldInvalid = AddArenaFunc(oldTypes, "nosig", "overloads", ARENA_INVALID_ID, defined: false)
        // Put ONLY deleted oldInt (not oldBool) in initFuncsForConstVar and localFrozenFuncs
        // so any sole-survivor false bind to newBool would visibly pollute both collections.
        before.initFuncsForConstVar.add(all: [oldInt, oldBoxA, oldBoxB, oldInvalid])
        before.nativeTypeGuards = true
        before.localFrozenFuncs.add(all: [oldInt, oldBoxB])

        let newTypes = ChirTypeArena()
        let after = ChirArenaPackage(newTypes, name: "overloads")
        let newBoolSig = newTypes.GetFuncTy([newTypes.GetBoolTy()], newTypes.GetUnitTy())
        // Only the Bool overload survives; oldInt must NOT false-bind to newBool.
        let newBool = AddArenaFunc(newTypes, "overloaded", "overloads", newBoolSig)
        let newPkgBDef = AddArenaStruct(newTypes, "Box", "pkg_b")
        let newPkgADef = AddArenaStruct(newTypes, "Box", "pkg_a")
        let newBoxB = AddArenaFunc(newTypes, "takeBox", "overloads",
            newTypes.GetFuncTy([newTypes.GetStructTy(newPkgBDef, [])], newTypes.GetUnitTy()))
        let newBoxA = AddArenaFunc(newTypes, "takeBox", "overloads",
            newTypes.GetFuncTy([newTypes.GetStructTy(newPkgADef, [])], newTypes.GetUnitTy()))
        let newInvalid = AddArenaFunc(newTypes, "nosig", "overloads", ARENA_INVALID_ID, defined: false)
        let _ = AddArenaFunc(newTypes, "nosig", "overloads",
            newTypes.GetFuncTy([], newTypes.GetUnitTy()), defined: false)

        RebindArenaPipelineMetadata(before, after)

        @Expect(after.initFuncsForConstVar.toArray(), [newBoxA, newBoxB, newInvalid])
        @Expect(after.nativeTypeGuards)
        @Expect(after.localFrozenFuncs.size, 1)
        @Expect(!after.localFrozenFuncs.contains(newBool))
        @Expect(after.localFrozenFuncs.contains(newBoxB))
    }

    @TestCase
    func pluginMetadataRebindsModalGenericViewsAcrossCR01RoundTrip(): Unit {
        let types = ChirTypeArena()
        let before = ChirArenaPackage(types, name: "modal_generic")
        let baseT = types.InternGenericType("T", "T")
        let localT = ArenaOptWithModal(types, baseT, 2u8)
        @Assert(types.ReadType(baseT).binderId == types.ReadType(localT).binderId)
        let sig = types.GetFuncTy([baseT, localT], types.GetUnitTy())
        let fnId = AddArenaFunc(types, "@modal_fn", "modal_generic", sig)
        let body = ChirFuncArena(types, functionId: fnId)
        let group = body.CreateGroup()
        body.SetRootGroup(group)
        let entry = body.CreateBlock(group)
        body.SetGroupEntry(group, entry)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        body.Freeze(verify: true)
        before.AddFunctionBody(fnId, body)
        types.SetPackageInitFuncIds(fnId, fnId)
        before.initFuncsForConstVar.add(fnId)
        before.localFrozenFuncs.add(fnId)
        before.nativeTypeGuards = true

        try (wire = ChirArenaSerializer.Serialize(before.ToWirePackage())) {
            let after = ChirArenaDeserializer.DeserializePackage(wire.GetBufferPointer(), wire.size)
            let afterSig = after.typeArena.ReadFunction(after.initFunc).signature
            let p0 = after.typeArena.TypeArgument(afterSig, 0)
            let p1 = after.typeArena.TypeArgument(afterSig, 1)
            @Assert(after.typeArena.ReadType(p0).binderId != after.typeArena.ReadType(p1).binderId)
            RebindArenaPipelineMetadata(before, after)
            @Expect(after.initFuncsForConstVar.toArray(), [after.initFunc])
            @Expect(after.localFrozenFuncs.contains(after.initFunc))
            @Expect(after.nativeTypeGuards)
        }
    }

    private func MakeOverload(builder: CHIRBuilder, pkg: Package, param: Type): Function {
        let signature = builder.context.GetFuncTy(ArrayList<Type>([param]), builder.context.GetUnitTy())
        let fn = builder.CreateFunction(signature, "overloaded", packageName: pkg.GetName())
        let _ = builder.CreateParameter(param, DebugLocation(), fn)
        let group = FixtureGroup(builder, fn)
        let entry = group.Block()
        let target = group.Block()
        group.SetEntryBlock(entry)
        entry.Jump(target)
        target.Exit()
        return fn
    }

    @TestCase
    func customTypeBaseAnnotationsSurviveArenaAndCR01Projection(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let pkg = builder.CreatePackage("type_base_annotations")
        let def = builder.CreateClass(INVALID_LOCATION, "Env", "Env", pkg.GetName(), true, false)
        def.SetType(builder.context.GetClassTy(def, ArrayList<Type>()))
        let warning = DebugLocation("env.cj", 1u32, Position(7, 1), Position(8, 9))
        def.Set<IsAutoEnvClass, Bool>(true)
        def.Set<IsCapturedClassInCC, Bool>(true)
        def.Set<LinkTypeInfo, BasicLinkage>(BasicLinkage.LINKONCE_ODR)
        def.SetSkipCheck(SkipKind.SKIP_DCE_WARNING)
        def.SetDebugLocationInfoForWarning(warning)

        for (arena in [FixturePackage(pkg), ChirArenaPackage.BuildFromWirePackage(DecodeFixture(pkg))]) {
            let freshBuilder = CHIRBuilder(CHIRContext())
            let fresh = freshBuilder.CreatePackage(pkg.GetName())
            SyncArenaDeclarationsToColdPackage(arena, fresh, freshBuilder)
            let restored = fresh.TryGetClassDef(def.GetIdentifier()).getOrThrow()
            @Expect(restored.Get<IsAutoEnvClass, Bool>())
            @Expect(restored.Get<IsCapturedClassInCC, Bool>())
            @Expect(restored.Get<LinkTypeInfo, BasicLinkage>(), BasicLinkage.LINKONCE_ODR)
            @Expect(restored.GetSkipCheck(), SkipKind.SKIP_DCE_WARNING)
            let loc = restored.GetDebugLocationInfoForWarning()
            @Expect(loc.GetAbsPath(), warning.GetAbsPath())
            @Expect(loc.GetBeginPos(), warning.GetBeginPos())
            @Expect(loc.GetEndPos(), warning.GetEndPos())
        }
    }

    @TestCase
    func declaredParameterBaseAnnotationsSurviveArenaAndCR01Projection(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let pkg = builder.CreatePackage("parameter_base_annotations")
        let int = builder.context.GetInt64Ty()
        let signature = builder.context.GetFuncTy(ArrayList<Type>([int]), builder.context.GetUnitTy())
        let fn = builder.CreateFunction(signature, "declared", packageName: pkg.GetName())
        fn.EnableAttr(Attribute.IMPORTED)
        let param = builder.CreateParameter(int, INVALID_LOCATION, fn)
        let warning = DebugLocation("parameter.cj", 1u32, Position(4, 2), Position(4, 11))
        param.SetNeverOverflowInfo(true)
        param.SetEnumCaseIndex(Some(3))
        param.SetDebugLocationInfoForWarning(warning)
        @Assert(!fn.hasPendingBody)

        for (arena in [FixturePackage(pkg), ChirArenaPackage.BuildFromWirePackage(DecodeFixture(pkg))]) {
            let freshBuilder = CHIRBuilder(CHIRContext())
            let fresh = freshBuilder.CreatePackage(pkg.GetName())
            SyncArenaDeclarationsToColdPackage(arena, fresh, freshBuilder)
            let restored = fresh.TryGetGlobalFunc(fn.GetIdentifier()).getOrThrow()
            @Expect(!restored.hasPendingBody)
            @Assert(restored.GetNumOfParams(), 1)
            let restoredParam = restored.GetParam(0)
            @Expect(restoredParam.GetNeverOverflowInfo())
            @Expect(restoredParam.GetEnumCaseIndex(), Some(3i64))
            let loc = restoredParam.GetDebugLocationInfoForWarning()
            @Expect(loc.GetAbsPath(), warning.GetAbsPath())
            @Expect(loc.GetBeginPos(), warning.GetBeginPos())
            @Expect(loc.GetEndPos(), warning.GetEndPos())
        }
    }

    @TestCase
    func arenaWireUsesPhysicalParamsForTypeOnlyMethods(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("type_only_methods")
        let record = builder.CreateStructDef(pkg.GetName(), "Record")
        record.SetType(context.GetStructTy(record, ArrayList<Type>()))
        pkg.AddStruct(record)
        let int = context.GetInt64Ty()
        let signature = context.GetFuncTy(ArrayList<Type>([int]), context.GetUnitTy())
        let named = Function(signature, "@named", "named", "", pkg.GetName())
        let empty = Function(signature, "@empty", "empty", "", pkg.GetName())
        record.AddMethod(named)
        record.AddMethod(empty)
        let param = builder.CreateParameter(int, DebugLocation(), named)
        param.SetIdentifier("%method_value")
        param.SetSrcCodeIdentifier("value")
        let loc = DebugLocation("method.cj", 1u32, Position(7, 1), Position(7, 9))
        param.SetAnnoInfo(AnnoInfo("methodFactory", ArrayList<CustomAnnoInstance>([
            CustomAnnoInstance("MethodParameterAnnotation", ArrayList<String>(["argument"]), loc)
        ])))
        @Assert(pkg.GetGlobalFunctionsRef().isEmpty())

        let wire = DecodeFixture(pkg)
        let methods = wire.types.ReadDefinition(wire.definitions[0]).methods
        @Assert(methods.len, 2u32)
        let namedId = wire.types.DeclarationIdAt(methods, 0)
        let emptyId = wire.types.DeclarationIdAt(methods, 1)
        let decoded = ChirArenaPackage.BuildFromWirePackage(wire)
        let namedBody = decoded.GetBody(namedId).getOrThrow()
        @Assert(namedBody.ValueCount(), 1u32)
        @Expect(WireParamNames(wire.types, namedBody), ["%method_value", "value"])
        let key = (UInt64(namedId) << 32) | UInt64(namedBody.ValueIdAt(0))
        let anno = wire.metadata.Anno(wire.types, wire.metadata.params[key])
        @Expect(anno.GetAnnoFactoryFuncMangledName(), "methodFactory")
        @Assert(anno.GetCustomAnnoInstances().size, 1)
        let instance = anno.GetCustomAnnoInstances()[0]
        @Expect(instance.GetAnnoClassName(), "MethodParameterAnnotation")
        @Expect(instance.GetArgValues().toArray(), ["argument"])
        @Expect(instance.GetDebugLocation().GetBeginPos(), loc.GetBeginPos())
        @Expect(decoded.GetBody(emptyId).getOrThrow().ValueCount(), 0u32)
    }

    @TestCase
    func arenaWirePrefersPhysicalParamsInEitherDeclarationOrder(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("duplicate_declarations")
        let int = context.GetInt64Ty()
        let signature = context.GetFuncTy(ArrayList<Type>([int]), context.GetUnitTy())
        let empty = builder.CreateFunction(signature, "shared", packageName: pkg.GetName())
        let named = builder.CreateFunction(signature, "shared", packageName: pkg.GetName())
        empty.AddFeature("first")
        empty.AddFeature("shared")
        named.AddFeature("second")
        named.AddFeature("shared")
        let param = builder.CreateParameter(int, DebugLocation(), named)
        param.SetIdentifier("%shared_value")
        param.SetSrcCodeIdentifier("value")

        let emptyFirst = DecodeFixture(pkg)
        pkg.SetAllGlobalFuncs(ArrayList<Function>([named, empty]))
        let namedFirst = DecodeFixture(pkg)
        @Assert(emptyFirst.functions.size, 1)
        @Assert(namedFirst.functions.size, 1)
        let first = emptyFirst.functions[0]
        let second = namedFirst.functions[0]
        @Assert(first.ValueCount(), 1u32)
        @Assert(second.ValueCount(), 1u32)
        @Expect(WireParamNames(emptyFirst.types, first), WireParamNames(namedFirst.types, second))
        @Expect(WireParamNames(namedFirst.types, second), ["%shared_value", "value"])
        @Expect(WireFunctionFeatures(emptyFirst, first.FunctionId()), ["first", "shared", "second"])
        @Expect(WireFunctionFeatures(namedFirst, second.FunctionId()), ["second", "shared", "first"])
    }

    @TestCase
    func arenaWirePreservesTwoDefaultHelperHostsInEitherDeclarationOrder(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("duplicate_default_declarations")
        let int = context.GetInt64Ty()
        let signature = context.GetFuncTy(ArrayList<Type>([int, int]), context.GetUnitTy())
        let empty = builder.CreateFunction(signature, "shared", packageName: pkg.GetName())
        let named = builder.CreateFunction(signature, "shared", packageName: pkg.GetName())
        let helperSignature = context.GetFuncTy(ArrayList<Type>(), int)
        let first = builder.CreateFunction(helperSignature, "defaultFirst", packageName: pkg.GetName())
        let second = builder.CreateFunction(helperSignature, "defaultSecond", packageName: pkg.GetName())
        for ((helper, name) in [(first, "first"), (second, "second")]) {
            let param = builder.CreateParameter(int, DebugLocation(), named)
            param.SetIdentifier("%" + name)
            param.SetSrcCodeIdentifier(name)
            param.SetAnnoInfo(AnnoInfo(name + "Factory", ArrayList<CustomAnnoInstance>()))
            helper.SetParamDftValHostParam(param)
        }

        for (shells in [[named, empty, first, second], [empty, named, first, second]]) {
            pkg.SetAllGlobalFuncs(ArrayList<Function>(shells))
            let wire = DecodeFixture(pkg)
            @Assert(wire.functions.size, 3)
            let host = wire.functions[0]
            let id = host.FunctionId()
            let types = wire.types
            let helpers = types.ReadFunction(id).defaultHelpers
            @Assert(helpers.len, 2u32)
            @Assert(host.ValueCount(), 4u32)
            let names = ["first", "second"]
            let helperDecls = [first, second]
            for (i in 0..names.size) {
                let param = host.ValueIdAt(UInt32(i))
                @Assert(ArenaValueTag(param), ARENA_PARAMETER)
                let (identifier, sourceName) = host.ValueNames(param)
                let name = names[i]
                @Expect(types.ReadString(identifier), "%" + name)
                @Expect(types.ReadString(sourceName), name)
                let helper = types.DeclarationIdAt(helpers, UInt32(i))
                @Expect(types.ReadString(types.ReadFunction(helper).name), helperDecls[i].GetIdentifier())
                @Expect(host.ReadValue(host.ParameterDefaultValue(param)).meta, helper)
                @Expect(wire.metadata.funcs[helper].hostFunc, id)
                @Expect(wire.metadata.funcs[helper].hostParam, param)
                let key = (UInt64(id) << 32) | UInt64(param)
                let anno = wire.metadata.Anno(types, wire.metadata.params[key])
                @Expect(anno.GetAnnoFactoryFuncMangledName(), name + "Factory")
            }
        }
    }

    @TestCase
    func arenaWirePreservesDuplicateDefaultHelperHostInEitherDeclarationOrder(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("duplicate_default_helpers")
        let int = context.GetInt64Ty()
        let helperSignature = context.GetFuncTy(ArrayList<Type>(), int)
        let stub = builder.CreateFunction(helperSignature, "helper", packageName: pkg.GetName())
        stub.AddFeature("f")
        let helper = builder.CreateFunction(helperSignature, "helper", packageName: pkg.GetName())
        let hostSignature = context.GetFuncTy(ArrayList<Type>([int]), context.GetUnitTy())
        let host = builder.CreateFunction(hostSignature, "host", packageName: pkg.GetName())
        helper.SetParamDftValHostParam(builder.CreateParameter(int, DebugLocation(), host))

        for (shells in [[stub, helper, host], [helper, stub, host]]) {
            pkg.SetAllGlobalFuncs(ArrayList<Function>(shells))
            let wire = DecodeFixture(pkg)
            @Assert(wire.functions.size, 2)
            let hostBody = wire.functions.filter({ body => body.ValueCount() == 2 })[0]
            let hostId = hostBody.FunctionId()
            let param = hostBody.ValueIdAt(0)
            let helperId = hostBody.ReadValue(hostBody.ParameterDefaultValue(param)).meta
            @Expect(WireFunctionFeatures(wire, helperId), ["f"])
            @Expect(wire.metadata.funcs[helperId].hostFunc, hostId)
            @Expect(wire.metadata.funcs[helperId].hostParam, param)
        }
    }

    @TestCase
    func arenaWirePreservesMethodOwnerWhenGlobalDeclarationAddsParams(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("duplicate_method_owner")
        let record = builder.CreateStructDef(pkg.GetName(), "Record")
        record.SetType(context.GetStructTy(record, ArrayList<Type>()))
        pkg.AddStruct(record)
        let int = context.GetInt64Ty()
        let signature = context.GetFuncTy(ArrayList<Type>([int]), context.GetUnitTy())
        let empty = Function(signature, "@shared", "", "", pkg.GetName())
        record.AddMethod(empty)
        let named = builder.CreateFunction(signature, "shared", packageName: pkg.GetName())
        let param = builder.CreateParameter(int, DebugLocation(), named)
        let helper = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), int), "helper", packageName: pkg.GetName())
        helper.SetParamDftValHostParam(param)

        let wire = DecodeFixture(pkg)
        @Assert(wire.functions.size, 2)
        @Assert(wire.definitions.size, 1)
        let recordId = wire.definitions[0]
        let types = wire.types
        let methods = types.ReadDefinition(recordId).methods
        let namedId = wire.functions.filter({ body => body.ValueCount() == 2 })[0].FunctionId()
        @Assert(methods.len, 1u32)
        @Expect(types.DeclarationIdAt(methods, 0), namedId)
        @Expect(types.ReadFunction(namedId).owner, recordId)
    }

    @TestCase
    func arenaSetMemRegionIgnoresBodylessWrapperDuplicate(): Unit {
        CheckDuplicateRegionDeclarations(releaseFixture: false, definingWrapper: false)
    }

    @TestCase
    func detachedDefinitionIgnoresBodylessWrapperDuplicate(): Unit {
        CheckDuplicateRegionDeclarations(releaseFixture: true, definingWrapper: false)
    }

    @TestCase
    func detachedWrapperWinsOverBodylessPlainDuplicate(): Unit {
        CheckDuplicateRegionDeclarations(releaseFixture: true, definingWrapper: true)
    }

    private func CheckDuplicateRegionDeclarations(releaseFixture!: Bool, definingWrapper!: Bool): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("duplicate_region_declarations")
        let record = builder.CreateClassDef(pkg.GetName(), "RegionClass")
        pkg.AddClass(record)
        record.SetType(context.GetClassTy(record, ArrayList<Type>()))
        let local = context.GetRefTy(context.GetClassTy(record, ArrayList<Type>(), modal: ModalInfo(CHIRMode.MUST)))
        let unit = context.GetUnitTy()
        let signature = context.GetFuncTy(ArrayList<Type>([local]), unit)
        let target = builder.CreateFunction(signature, "localTarget", packageName: pkg.GetName())
        target.EnableAttr(Attribute.IMPORTED)
        builder.CreateParameter(local, DebugLocation(), target)
        let stub = builder.CreateFunction(signature, "caller", packageName: pkg.GetName())
        builder.CreateParameter(local, DebugLocation(), stub)
        stub.SetLinkTypeInfo(BasicLinkage.EXTERNAL_WEAK)
        let caller = builder.CreateFunction(signature, "caller", packageName: pkg.GetName())
        caller.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        if (definingWrapper) { caller.SetWrappedRawMethod(target) } else { stub.SetWrappedRawMethod(target) }
        let param = builder.CreateParameter(local, DebugLocation(), caller)
        let group = FixtureGroup(builder, caller)
        let entry = group.Block()
        group.SetEntryBlock(entry)
        entry.Apply(unit, target, args: ArrayList<FixtureOperand>([param]))
        entry.Exit()

        let arena = FixturePackage(pkg, metadata: false)
        let types = arena.typeArena
        let id = types.PreparedFunction(caller)
        @Assert(types.PreparedFunction(stub), id)
        if (releaseFixture) { ReleaseFixtureBodies(pkg) }
        @Assert(!stub.hasPendingBody)
        @Assert(caller.hasPendingBody, !releaseFixture)
        CaptureArenaDeclarationMetadata(arena, pkg)
        @Expect(types.ReadFunction(id).linkage, UInt8(BasicLinkageToInt(BasicLinkage.INTERNAL)))
        if (!definingWrapper) {
            let metadata = arena.wireMetadata
            let annotations = metadata.funcs[id].annotations
            for (i in 0..annotations.len) {
                let annotation = metadata.annotations[annotations.start + i]
                @Expect(!(annotation.kind == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD && annotation.present))
            }
        }
        ArenaSetMemRegion().RunOnPackage(arena)
        let body = arena.GetBody(id).getOrThrow().Freeze(verify: true)
        let block = body.ReadBlock(body.ReadGroup(body.RootGroup()).entry)
        let beforeExit = body.ReadLink(block.lastExpr).prev
        if (definingWrapper) {
            @Expect(ArenaExprKind(body.ReadExpr(block.firstExpr).kind), ExprKind.APPLY)
            @Expect(block.firstExpr, beforeExit)
        } else {
            @Expect(ArenaExprKind(body.ReadExpr(block.firstExpr).kind), ExprKind.START_REGION)
            @Expect(ArenaExprKind(body.ReadExpr(beforeExit).kind), ExprKind.END_REGION)
        }
    }

    private func DecodeFixture(pkg: Package): ChirArenaWirePackage {
        let buffer = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(pkg)))
        try {
            return ChirArenaDeserializer.Deserialize(buffer.GetBufferPointer(), buffer.size)
        } finally {
            buffer.close()
        }
    }

    private func WireParamNames(types: ChirTypeArena, body: ChirFuncArena): Array<String> {
        let param = body.ValueIdAt(0)
        @Assert(ArenaValueTag(param), ARENA_PARAMETER)
        let (identifier, sourceName) = body.ValueNames(param)
        return [types.ReadString(identifier), types.ReadString(sourceName)]
    }

    private func WireFunctionFeatures(wire: ChirArenaWirePackage, id: FuncId): Array<String> {
        let features = wire.metadata.funcs[id].features
        return Array<String>(Int64(features.len), { i =>
            wire.types.ReadString(wire.types.DeclarationIdAt(features, UInt32(i)))
        })
    }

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

        let arena = FixturePackage(cold, metadata: false)
        let types = arena.typeArena
        let hostId = types.PreparedFunction(host)
        let overloadId = types.PreparedFunction(overload)
        let helperId = types.PreparedFunction(helper)
        @Assert(hostId != overloadId)
        @Assert(arena.FindFunctionId(host).isNone())
        for ((fn, id) in [(host, hostId), (overload, overloadId), (helper, helperId)]) {
            arena.RegisterFunctionId(fn, id)
            @Expect(arena.FindFunctionId(fn), Some(id))
            @Assert(!fn.hasPendingBody)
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
    func unusedArenaGlobalWithFileOnlyWarningLocationUsesDeclarationLine(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let cold = builder.CreatePackage("arena_global_warning_location")
        let diag = DiagnosticEngine().ForkForBody()
        diag.SetSourceManager(SourceManager())
        let file = UInt32(diag.GetSourceManager().AddSource("global.cj", "", packageName: cold.GetName()))
        let intTy = context.GetInt64Ty()
        let global = builder.CreateGlobalVar(intTy, "unused", srcCodeIdentifier: "unused", packageName: cold.GetName())
        global.EnableAttr(Attribute.PRIVATE)
        global.EnableAttr(Attribute.CONST)
        global.SetInitializer(IntLiteral(intTy, 1))
        global.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        global.SetDebugLocation(DebugLocation("global.cj", file, Position(6, 1), Position(6, 12)))
        let warning = DebugLocation("global.cj", file, Position(), Position())
        global.SetDebugLocationInfoForWarning(warning)
        let arena = FixturePackage(cold)
        @Assert(arena.typeArena.EncodeFunctionLocation(warning) != 0)
        @Assert(ArenaRulesChecking(diag).RunOnPackage(arena, 1))
        let reports = diag.TakeBodyEmissions()
        @Assert(reports.size, 1)
        @Expect(reports[0].errorMessage.contains("unused"))
        @Expect(reports[0].mainHint.range.begin.line, 6)
    }

    @TestCase
    func unusedArenaGlobalWithFileOnlyDeclarationLocationIsIgnored(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let cold = builder.CreatePackage("arena_global_missing_range")
        let diag = DiagnosticEngine().ForkForBody()
        diag.SetSourceManager(SourceManager())
        let file = UInt32(diag.GetSourceManager().AddSource("global.cj", "", packageName: cold.GetName()))
        let intTy = context.GetInt64Ty()
        let global = builder.CreateGlobalVar(intTy, "generated", srcCodeIdentifier: "generated", packageName: cold.GetName())
        global.EnableAttr(Attribute.PRIVATE)
        global.EnableAttr(Attribute.CONST)
        global.SetInitializer(IntLiteral(intTy, 1))
        global.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        let location = DebugLocation("global.cj", file, Position(), Position())
        global.SetDebugLocation(location)
        let arena = FixturePackage(cold)
        @Assert(arena.typeArena.EncodeFunctionLocation(location) != 0)
        @Assert(ArenaRulesChecking(diag).RunOnPackage(arena, 1))
        @Expect(diag.TakeBodyEmissions().size, 0)
    }

    @TestCase
    func capturesSameNameGenericOverloadsByBinderSharingAfterWireRoundTrip(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let cold = builder.CreatePackage("wire_generic_overload_metadata")
        let shared = GenericType("T")
        let input = GenericType("T")
        let output = GenericType("T")
        let sameBinder = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([shared]), shared),
            "same", rawMangledName: "same", packageName: cold.GetName())
        let distinctBinders = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([input]), output),
            "same", rawMangledName: "same", packageName: cold.GetName())
        let loc = DebugLocation("wire_generic.cj", 1u32, Position(7, 1), Position(7, 9))
        builder.CreateParameter(shared, loc, sameBinder)
        builder.CreateParameter(input, loc, distinctBinders)
        let source = FixturePackage(cold, metadata: false)
        try (data = ChirArenaSerializer.Serialize(source.ToWirePackage())) {
            let bytes = Array<UInt8>(data.size, { i => unsafe { data.GetBufferPointer().read(i) } })
            let arena = ChirArenaPackage.BuildFromWirePackage(ChirArenaDeserializer.Deserialize(bytes))
            let types = arena.typeArena
            @Assert(arena.FindFunctionId(sameBinder).isNone() && arena.FindFunctionId(distinctBinders).isNone())
            @Assert(types.FunctionCount(), 2u32)
            sameBinder.SetSkipCheck(SkipKind.SKIP_DCE_WARNING)
            distinctBinders.SetSkipCheck(SkipKind.SKIP_VIC)
            CaptureArenaDeclarationMetadata(arena, cold)
            @Expect(types.FunctionCount(), 2u32)
            let headers = ArenaRuleHeaders(arena)
            for (id in 0..types.FunctionCount()) {
                let sig = types.ReadFunction(id).signature
                let repeatsBinder = types.TypeArgument(sig, 0) == types.TypeArgument(sig, 1)
                let skip = if (repeatsBinder) { SkipKind.SKIP_DCE_WARNING } else { SkipKind.SKIP_VIC }
                @Expect(headers.skips[Int64(id)], UInt8(SkipKindIndex(skip)))
            }
        }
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
        let source = FixturePackage(cold, metadata: false)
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
