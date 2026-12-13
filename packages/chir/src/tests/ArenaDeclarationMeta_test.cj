package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.opt.{ArenaRuleHeaders, ArenaRulesChecking, ArenaSetMemRegion, OptBodyFixture, RebindArenaPipelineMetadata}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::basic.{DiagnosticEngine, Linkage as BasicLinkage, LinkageToInt as BasicLinkageToInt, SourceManager}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaDeclarationMetaTest {
    @TestCase
    func pluginMetadataRebindsOverloadsAfterDeclarationReordering(): Unit {
        let original = ChirArenaPackage(ChirTypeArena(), name: "overloads")
        let restored = ChirArenaPackage(ChirTypeArena(), name: "overloads")
        let oldIntId = MakeOverload(original, original.typeArena.GetInt64Ty())
        let oldBoolId = MakeOverload(original, original.typeArena.GetBoolTy())
        let newBoolId = MakeOverload(restored, restored.typeArena.GetBoolTy())
        let newIntId = MakeOverload(restored, restored.typeArena.GetInt64Ty())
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

    private func MakeOverload(pkg: ChirArenaPackage, param: ChirTypeId): FuncId {
        let types = pkg.typeArena
        let signature = types.GetFuncTy([param], types.GetUnitTy())
        let id = AddArenaFunc(types, "@overloaded", pkg.name, signature)
        let body = ChirFuncArena(types, functionId: id)
        let pool = ArenaLocalInternPool(types)
        let builder = ArenaBodyBuilder(body, types, pool)
        let group = builder.CreateBlockGroup()
        body.SetRootGroup(group)
        builder.CreateParameter(param, DebugLocation(), group)
        let entry = builder.CreateBlock(group)
        let target = builder.CreateBlock(group)
        body.SetGroupEntry(group, entry)
        builder.CreateGoTo(target, entry)
        builder.CreateExit(None, target)
        body.PatchProvisionalIds(pool.CommitTo(types))
        pkg.AddFunctionBody(id, body)
        return id
    }

    private func RoundTrip(pkg: ChirArenaPackage): ChirArenaPackage {
        let bytes = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(pkg))
        try {
            return ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
        } finally {
            bytes.close()
        }
    }

    private func Declare(pkg: ChirArenaPackage, name: String, params: Array<ChirTypeId>,
        result!: ChirTypeId = ARENA_INVALID_ID, owner!: DefId = ARENA_INVALID_ID,
        linkage!: BasicLinkage = BasicLinkage.EXTERNAL, attrs!: UInt64 = 0): FuncId {
        let types = pkg.typeArena
        var row = FuncSlot()
        row.name = types.InternString("@" + name)
        row.sourceName = types.InternString(name)
        row.linkageName = row.sourceName
        row.packageName = types.InternString(pkg.name)
        row.signature = types.GetFuncTy(params, if (result == ARENA_INVALID_ID) { types.GetUnitTy() } else { result })
        row.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
        row.owner = owner
        row.linkage = UInt8(BasicLinkageToInt(linkage))
        row.attrBits = attrs
        let id = types.AddFunction(row)
        if (owner != ARENA_INVALID_ID) { types.AddDefMethod(owner, id) }
        return id
    }

    private func Nominal(pkg: ChirArenaPackage, name: String, isClass!: Bool = false): DefId {
        let types = pkg.typeArena
        var row = DefSlot()
        row.name = types.InternString(name)
        row.sourceName = row.name
        row.packageName = types.InternString(pkg.name)
        row.kind = UInt8(CustomDefKindIndex(if (isClass) { CustomDefKind.TYPE_CLASS } else { CustomDefKind.TYPE_STRUCT }))
        let id = types.ReserveDefinition(row)
        row.typeId = if (isClass) { types.GetClassTy(id, []) } else { types.GetStructTy(id, []) }
        types.SetDefinition(id, row)
        pkg.definitions.add(id)
        return id
    }

    private func CustomAnnotation(pkg: ChirArenaPackage, factory: String, name: String, args: Array<String>,
        location: DebugLocation): WireDeclExtra {
        let types = pkg.typeArena
        var instance = WireAnnoInstance()
        instance.name = types.InternString(name)
        instance.args = types.StoreDeclarationIds(args.map(types.InternString))
        instance.loc = types.EncodeFunctionLocation(location)
        var extra = WireDeclExtra()
        extra.factory = types.InternString(factory)
        extra.instances = pkg.wireMetadata.instances.Append([instance])
        return extra
    }

    private func ParamKey(id: FuncId, param: ValId): UInt64 { (UInt64(id) << 32) | UInt64(param) }

    private func Skip(kind: SkipKind): ArenaAnnotationSlot {
        ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(kind)))
    }

    private func Warning(types: ChirTypeArena, loc: DebugLocation): ArenaAnnotationSlot {
        ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, types.EncodeFunctionLocation(loc))
    }

    private func Link(linkage: BasicLinkage): ArenaAnnotationSlot {
        ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(BasicLinkageToInt(linkage)))
    }

    private func CheckLocation(actual: DebugLocation, expected: DebugLocation): Unit {
        @Expect(actual.GetAbsPath(), expected.GetAbsPath())
        @Expect(actual.GetBeginPos(), expected.GetBeginPos())
        @Expect(actual.GetEndPos(), expected.GetEndPos())
    }

    @TestCase
    func customTypeBaseAnnotationsSurviveArenaAndCR01Projection(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "type_base_annotations")
        let id = Nominal(pkg, "Env", isClass: true)
        let warning = DebugLocation("env.cj", 1u32, Position(7, 1), Position(8, 9))
        var extra = WireDeclExtra()
        extra.annotations = pkg.wireMetadata.annotations.Append([
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS, 1),
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_IS_CAPTURED_CLASS_IN_CC, 1),
            Link(BasicLinkage.LINKONCE_ODR), Skip(SkipKind.SKIP_DCE_WARNING), Warning(types, warning)
        ])
        pkg.wireMetadata.defs[id] = extra

        for (arena in [pkg, RoundTrip(pkg)]) {
            let def = arena.definitions[0]
            @Expect(arena.IsAutoEnvClass(def))
            @Expect(arena.IsCapturedClass(def))
            @Expect(arena.DefinitionLinkTypeInfo(def), BasicLinkage.LINKONCE_ODR)
            let metadata = arena.wireMetadata
            let span = metadata.defs[def].annotations
            var skip = 0u64
            var loc = 0u64
            for (i in 0..span.len) {
                let entry = metadata.annotations[span.start + i]
                if (!entry.present) { continue }
                if (entry.kind == CHIRFB_ANNOTATION_SKIP_CHECK) { skip = entry.bits }
                if (entry.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING) { loc = entry.bits }
            }
            @Expect(skip, UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
            CheckLocation(arena.typeArena.DecodeFunctionLocation(loc), warning)
        }
    }

    @TestCase
    func declaredParameterBaseAnnotationsSurviveArenaAndCR01Projection(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "parameter_base_annotations")
        let int = types.GetInt64Ty()
        let id = Declare(pkg, "declared", [int], attrs: ArenaAttr(Attribute.IMPORTED))
        let warning = DebugLocation("parameter.cj", 1u32, Position(4, 2), Position(4, 11))
        let span = pkg.wireMetadata.annotations.Append([
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1),
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_ENUM_CASE_INDEX, 3), Warning(types, warning)
        ])
        pkg.wireMetadata.declarationParams[id] = [
            WireParameter(int, types.InternString("%arg"), types.InternString("arg"), 0, annotations: span)
        ]
        for (arena in [pkg, RoundTrip(pkg)]) {
            @Expect(!arena.HasBody(id))
            let body = arena.ToWirePackage().functions[0]
            @Assert(body.ValueCount(), 1u32)
            let param = body.ValueIdAt(0)
            @Assert(ArenaValueTag(param), ARENA_PARAMETER)
            let annotations = body.ValueAnnotations(param)
            @Expect(ArenaAnnotationBits(body, annotations, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0), 1u64)
            @Expect(ArenaAnnotationBits(body, annotations, CHIRFB_ANNOTATION_ENUM_CASE_INDEX, 0), 3u64)
            let loc = ArenaAnnotationBits(body, annotations, CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, 0)
            CheckLocation(body.DecodeLocation(loc), warning)
        }
    }

    private func NamedParam(types: ChirTypeArena, name: String, source: String, loc!: UInt64 = 0): WireParameter {
        WireParameter(types.GetInt64Ty(), types.InternString("%" + name), types.InternString(source), loc)
    }

    @TestCase
    func arenaWireUsesPhysicalParamsForTypeOnlyMethods(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "type_only_methods")
        let record = Nominal(pkg, "Record")
        let int = types.GetInt64Ty()
        let named = Declare(pkg, "named", [int], owner: record)
        let empty = Declare(pkg, "empty", [int], owner: record)
        pkg.wireMetadata.declarationParams[named] = [NamedParam(types, "method_value", "value")]
        pkg.wireMetadata.declarationParams[empty] = []
        let loc = DebugLocation("method.cj", 1u32, Position(7, 1), Position(7, 9))
        let param = pkg.ToWirePackage().functions[Int64(named)].ValueIdAt(0)
        pkg.wireMetadata.params[ParamKey(named, param)] = CustomAnnotation(pkg, "methodFactory",
            "MethodParameterAnnotation", ["argument"], loc)

        let decoded = RoundTrip(pkg)
        let wire = decoded.ToWirePackage()
        let methods = wire.types.ReadDefinition(wire.definitions[0]).methods
        @Assert(methods.len, 2u32)
        let namedId = wire.types.DeclarationIdAt(methods, 0)
        let emptyId = wire.types.DeclarationIdAt(methods, 1)
        let namedBody = wire.functions[Int64(namedId)]
        @Assert(namedBody.ValueCount(), 1u32)
        @Expect(WireParamNames(wire.types, namedBody), ["%method_value", "value"])
        let key = ParamKey(namedId, namedBody.ValueIdAt(0))
        let anno = wire.metadata.Anno(wire.types, wire.metadata.params[key])
        @Expect(anno.GetAnnoFactoryFuncMangledName(), "methodFactory")
        @Assert(anno.GetCustomAnnoInstances().size, 1)
        let instance = anno.GetCustomAnnoInstances()[0]
        @Expect(instance.GetAnnoClassName(), "MethodParameterAnnotation")
        @Expect(instance.GetArgValues().toArray(), ["argument"])
        CheckLocation(instance.GetDebugLocation(), loc)
        @Expect(wire.functions[Int64(emptyId)].ValueCount(), 0u32)
    }

    private func WireParamNames(types: ChirTypeArena, body: ChirFuncArena): Array<String> {
        let param = body.ValueIdAt(0)
        @Assert(ArenaValueTag(param), ARENA_PARAMETER)
        let (identifier, sourceName) = body.ValueNames(param)
        return [types.ReadString(identifier), types.ReadString(sourceName)]
    }

    @TestCase
    func arenaWirePrefersPhysicalParamsInEitherDeclarationOrder(): Unit {
        for (emptyFirst in [true, false]) {
            let types = ChirTypeArena()
            let pkg = ChirArenaPackage(types, name: "duplicate_declarations")
            let int = types.GetInt64Ty()
            let id = Declare(pkg, "shared", [int])
            let body = ChirFuncArena(types, functionId: id)
            let param = body.CreateValue(ARENA_PARAMETER, int)
            body.SetValueMetadata(param, int, ArenaAttr(Attribute.READONLY), 0,
                name: types.InternString("%shared_value"), sourceName: types.InternString("value"))
            // The physical parameter must win over the empty declaration snapshot.
            if (emptyFirst) { pkg.wireMetadata.declarationParams[id] = [] }
            pkg.AddFunctionBody(id, body)
            if (!emptyFirst) { pkg.wireMetadata.declarationParams[id] = [] }
            let features = if (emptyFirst) { ["first", "shared", "second"] } else { ["second", "shared", "first"] }
            ArenaWireFixture.SetFeatures(pkg, id, features)

            let decoded = RoundTrip(pkg)
            let wire = decoded.ToWirePackage()
            @Assert(wire.functions.size, 1)
            let restored = wire.functions[0]
            @Assert(restored.ValueCount(), 1u32)
            @Expect(WireParamNames(wire.types, restored), ["%shared_value", "value"])
            @Expect(ArenaWireFixture.Features(decoded, restored.FunctionId()), features)
        }
    }

    private func SetDefaults(pkg: ChirArenaPackage, host: FuncId, helpers: Array<FuncId>): ChirFuncArena {
        let types = pkg.typeArena
        var row = types.ReadFunction(host)
        row.defaultHelpers = types.StoreDeclarationIds(helpers)
        types.SetFunction(host, row)
        let body = pkg.ToWirePackage().functions[Int64(host)]
        for (index in 0..body.ValueCount()) {
            let param = body.ValueIdAt(index)
            if (ArenaValueTag(param) != ARENA_PARAMETER) { continue }
            let helper = helpers[Int64(body.ReadValue(param).meta)]
            if (helper != ARENA_INVALID_ID) { ArenaWireFixture.SetDefaultHost(pkg, helper, host, param) }
        }
        return body
    }

    @TestCase
    func arenaWirePreservesTwoDefaultHelperHostsInEitherDeclarationOrder(): Unit {
        for (hostFirst in [true, false]) {
            let types = ChirTypeArena()
            let pkg = ChirArenaPackage(types, name: "duplicate_default_declarations")
            let int = types.GetInt64Ty()
            var host = ARENA_INVALID_ID
            if (hostFirst) { host = Declare(pkg, "shared", [int, int]) }
            let first = Declare(pkg, "defaultFirst", [], result: int)
            let second = Declare(pkg, "defaultSecond", [], result: int)
            if (!hostFirst) { host = Declare(pkg, "shared", [int, int]) }
            let names = ["first", "second"]
            pkg.wireMetadata.declarationParams[host] = names.map({ name => NamedParam(types, name, name) })
            let body = SetDefaults(pkg, host, [first, second])
            for (i in 0..names.size) {
                var extra = WireDeclExtra()
                extra.factory = types.InternString(names[i] + "Factory")
                let param = body.ValueIdAt(UInt32(2 * i))
                pkg.wireMetadata.params[ParamKey(host, param)] = extra
            }

            // The wire decoder packs parameters first. Detached declarations interleave helper values.
            try (bytes = ChirArenaSerializer.Serialize(pkg.ToWirePackage())) {
                let wire = ChirArenaDeserializer.Deserialize(bytes.GetBufferPointer(), bytes.size)
                CheckDefaultHosts(wire, detached: false)
                let decoded = ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
                CheckDefaultHosts(decoded.ToWirePackage(), detached: true)
            }
        }
    }

    private func CheckDefaultHosts(wire: ChirArenaWirePackage, detached!: Bool): Unit {
        let names = ["first", "second"]
        @Assert(wire.functions.size, 3)
        let restored = wire.functions.filter({ fn => fn.ValueCount() == 4 })[0]
        let id = restored.FunctionId()
        let helpers = wire.types.ReadFunction(id).defaultHelpers
        @Assert(helpers.len, 2u32)
        let symbols = ["@defaultFirst", "@defaultSecond"]
        for (i in 0..names.size) {
            let param = restored.ValueIdAt(if (detached) { UInt32(2 * i) } else { UInt32(i) })
            @Assert(ArenaValueTag(param), ARENA_PARAMETER)
            let (identifier, sourceName) = restored.ValueNames(param)
            @Expect(wire.types.ReadString(identifier), "%" + names[i])
            @Expect(wire.types.ReadString(sourceName), names[i])
            let helper = wire.types.DeclarationIdAt(helpers, UInt32(i))
            @Expect(wire.types.ReadString(wire.types.ReadFunction(helper).name), symbols[i])
            @Expect(restored.ReadValue(restored.ParameterDefaultValue(param)).meta, helper)
            @Expect(wire.metadata.funcs[helper].hostFunc, id)
            @Expect(wire.metadata.funcs[helper].hostParam, param)
            let anno = wire.metadata.Anno(wire.types, wire.metadata.params[ParamKey(id, param)])
            @Expect(anno.GetAnnoFactoryFuncMangledName(), names[i] + "Factory")
        }
    }

    @TestCase
    func arenaWirePreservesDuplicateDefaultHelperHostInEitherDeclarationOrder(): Unit {
        for (featuresFirst in [true, false]) {
            let types = ChirTypeArena()
            let pkg = ChirArenaPackage(types, name: "duplicate_default_helpers")
            let int = types.GetInt64Ty()
            let helper = Declare(pkg, "helper", [], result: int)
            let host = Declare(pkg, "host", [int])
            if (featuresFirst) { ArenaWireFixture.SetFeatures(pkg, helper, ["f"]) }
            var row = types.ReadFunction(host)
            row.defaultHelpers = types.StoreDeclarationIds([helper])
            types.SetFunction(host, row)
            let param = pkg.ToWirePackage().functions[Int64(host)].ValueIdAt(0)
            var extra = pkg.wireMetadata.funcs.get(helper) ?? WireDeclExtra()
            extra.hostFunc = host
            extra.hostParam = param
            pkg.wireMetadata.funcs[helper] = extra
            if (!featuresFirst) { ArenaWireFixture.SetFeatures(pkg, helper, ["f"]) }

            let decoded = RoundTrip(pkg)
            let wire = decoded.ToWirePackage()
            @Assert(wire.functions.size, 2)
            let hostBody = wire.functions.filter({ body => body.ValueCount() == 2 })[0]
            let hostId = hostBody.FunctionId()
            let restored = hostBody.ValueIdAt(0)
            let helperId = hostBody.ReadValue(hostBody.ParameterDefaultValue(restored)).meta
            @Expect(ArenaWireFixture.Features(decoded, helperId), ["f"])
            @Expect(wire.metadata.funcs[helperId].hostFunc, hostId)
            @Expect(wire.metadata.funcs[helperId].hostParam, restored)
        }
    }

    @TestCase
    func arenaWirePreservesMethodOwnerWhenGlobalDeclarationAddsParams(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "duplicate_method_owner")
        let record = Nominal(pkg, "Record")
        let int = types.GetInt64Ty()
        let method = Declare(pkg, "shared", [int], owner: record)
        pkg.wireMetadata.declarationParams[method] = [NamedParam(types, "arg", "value")]
        let helper = Declare(pkg, "helper", [], result: int)
        SetDefaults(pkg, method, [helper])

        let wire = RoundTrip(pkg).ToWirePackage()
        @Assert(wire.functions.size, 2)
        @Assert(wire.definitions.size, 1)
        let recordId = wire.definitions[0]
        let methods = wire.types.ReadDefinition(recordId).methods
        let namedId = wire.functions.filter({ body => body.ValueCount() == 2 })[0].FunctionId()
        @Assert(methods.len, 1u32)
        @Expect(wire.types.DeclarationIdAt(methods, 0), namedId)
        @Expect(wire.types.ReadFunction(namedId).owner, recordId)
    }

    @TestCase
    func arenaSetMemRegionIgnoresBodylessWrapperDuplicate(): Unit {
        CheckDuplicateRegionDeclarations(roundTrip: false, definingWrapper: false)
    }

    @TestCase
    func detachedDefinitionIgnoresBodylessWrapperDuplicate(): Unit {
        CheckDuplicateRegionDeclarations(roundTrip: true, definingWrapper: false)
    }

    @TestCase
    func detachedWrapperWinsOverBodylessPlainDuplicate(): Unit {
        CheckDuplicateRegionDeclarations(roundTrip: true, definingWrapper: true)
    }

    private func CheckDuplicateRegionDeclarations(roundTrip!: Bool, definingWrapper!: Bool): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "duplicate_region_declarations")
        let record = Nominal(pkg, "RegionClass", isClass: true)
        let local = types.GetRefTy(types.WithModal(types.ReadDefinition(record).typeId, 2))
        let target = Declare(pkg, "localTarget", [local], attrs: ArenaAttr(Attribute.IMPORTED))
        let stub = Declare(pkg, "caller", [local], linkage: BasicLinkage.EXTERNAL_WEAK)
        let caller = Declare(pkg, "caller", [local], linkage: BasicLinkage.INTERNAL)
        var fn = types.ReadFunction(caller)
        fn.defined = true
        types.SetFunction(caller, fn)
        let wrapped = ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(target))
        for (id in [stub, caller]) {
            let link = ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(types.ReadFunction(id).linkage))
            var extra = WireDeclExtra()
            extra.annotations = pkg.wireMetadata.annotations.Append(
                if ((id == caller) == definingWrapper) { [link, wrapped] } else { [link] })
            pkg.wireMetadata.funcs[id] = extra
        }
        let host = OptBodyFixture(pkg, caller, [local])
        host.Apply(host.entry, target, args: host.params, result: host.Value(types.GetUnitTy()))
        host.Exit(host.entry)
        host.Verify()
        types.SetPackageInitFuncIds(caller, ARENA_INVALID_ID)

        let arena = if (roundTrip) { RoundTrip(pkg) } else { pkg }
        let id = arena.initFunc
        @Assert(arena.HasBody(id))
        @Assert(!arena.HasBody(stub))
        @Expect(arena.typeArena.ReadFunction(id).linkage, UInt8(BasicLinkageToInt(BasicLinkage.INTERNAL)))
        @Expect(arena.WrappedRawMethod(id).isSome(), definingWrapper)
        @Expect(arena.WrappedRawMethod(stub).isSome(), !definingWrapper)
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

    private func AddGlobal(pkg: ChirArenaPackage, name: String, location: DebugLocation,
        annotations!: Array<ArenaAnnotationSlot> = [], linkage!: BasicLinkage = BasicLinkage.INTERNAL): GlobalId {
        let types = pkg.typeArena
        var row = GlobalSlot()
        row.name = types.InternString("@" + name)
        row.sourceName = types.InternString(name)
        row.packageName = types.InternString(pkg.name)
        row.typeId = types.GetInt64Ty()
        row.attrBits = ArenaAttr(Attribute.PRIVATE) | ArenaAttr(Attribute.CONST)
        row.linkage = UInt8(BasicLinkageToInt(linkage))
        row.initializerKind = 1
        row.initializer = types.InternIntConstant(row.typeId, 1)
        let id = types.AddGlobal(row)
        pkg.globals.add(id)
        var extra = WireDeclExtra()
        extra.loc = types.EncodeFunctionLocation(location)
        extra.annotations = pkg.wireMetadata.annotations.Append(annotations.concat([Link(linkage)]))
        pkg.wireMetadata.globals[id] = extra
        return id
    }

    @TestCase
    func capturesBodylessOverloadsByRegisteredIdAndPreservesParameterABI(): Unit {
        let source = ChirTypeArena()
        let pkg = ChirArenaPackage(source, name: "arena_declaration_metadata")
        let int = source.GetInt64Ty()
        let hostId = Declare(pkg, "overload", [int, int], linkage: BasicLinkage.EXTERNAL_WEAK)
        let overloadId = Declare(pkg, "overload", [])
        let helperId = Declare(pkg, "defaultHelper", [])
        let diag = DiagnosticEngine().ForkForBody()
        diag.SetSourceManager(SourceManager())
        let file = UInt32(diag.GetSourceManager().AddSource("metadata.cj", "", packageName: pkg.name))
        let location = DebugLocation("metadata.cj", file, Position(4, 1), Position(4, 15))
        let warning = DebugLocation("metadata.cj", file, Position(2, 1), Position(2, 9))
        let loc = source.EncodeFunctionLocation(location)
        pkg.wireMetadata.declarationParams[hostId] = [
            NamedParam(source, "first", "first", loc: loc), NamedParam(source, "second", "second", loc: loc)
        ]
        let host = SetDefaults(pkg, hostId, [helperId, ARENA_INVALID_ID])
        var extra = CustomAnnotation(pkg, "hostFactory", "HostAnnotation", ["argument"], location)
        extra.loc = loc
        extra.annotations = pkg.wireMetadata.annotations.Append([
            Link(BasicLinkage.EXTERNAL_WEAK), Warning(source, warning), Skip(SkipKind.SKIP_DCE_WARNING)
        ])
        pkg.wireMetadata.funcs[hostId] = extra
        pkg.wireMetadata.params[ParamKey(hostId, host.ValueIdAt(2))] =
            CustomAnnotation(pkg, "paramFactory", "ParameterAnnotation", [], location)

        let record = Nominal(pkg, "Record")
        var def = source.ReadDefinition(record)
        var field = ArenaMemberSlot()
        field.name = source.InternString("field")
        field.owner = record
        field.typeId = int
        let member = source.AddMember(field)
        def.members = source.StoreDeclarationIds([member])
        source.SetDefinition(record, def)
        var memberExtra = WireDeclExtra()
        memberExtra.loc = loc
        pkg.wireMetadata.members[member] = memberExtra
        let warned = AddGlobal(pkg, "warned", location, annotations: [Warning(source, warning)])
        let skipped = AddGlobal(pkg, "skipped", location, annotations: [Skip(SkipKind.SKIP_DCE_WARNING)])
        let external = AddGlobal(pkg, "external", location, linkage: BasicLinkage.EXTERNAL)

        let arena = RoundTrip(pkg)
        let types = arena.typeArena
        @Assert(hostId != overloadId)
        @Assert(arena.FunctionCount(), 3u32)
        for (id in [hostId, overloadId, helperId]) {
            @Expect(!types.ReadFunction(id).defined)
            @Expect(!arena.HasBody(id))
        }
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
        let secondKey = ParamKey(hostId, declaration.ValueIdAt(2))
        let paramAnno = metadata.Anno(types, metadata.params[secondKey])
        @Expect(paramAnno.GetAnnoFactoryFuncMangledName(), "paramFactory")
        @Expect(paramAnno.GetAnnotations().toArray(), ["ParameterAnnotation"])
        CheckLocation(paramAnno.GetCustomAnnoInstances()[0].GetDebugLocation(), location)

        let headers = ArenaRuleHeaders(arena)
        @Expect(headers.skips[Int64(hostId)], UInt8(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
        @Expect(types.DecodeFunctionLocation(headers.functionLocations[Int64(hostId)]).GetBeginPos(), warning.GetBeginPos())
        let row = types.ReadDefinition(record)
        @Expect(headers.memberLines[types.DeclarationIdAt(row.members, 0)], location.GetBeginPos().line)
        let warnedId = Int64(warned)
        let skippedId = Int64(skipped)
        @Expect(types.DecodeFunctionLocation(headers.globalLocations[warnedId]).GetBeginPos(), warning.GetBeginPos())
        @Expect(types.DecodeFunctionLocation(headers.globalLocations[skippedId]).GetBeginPos(), location.GetBeginPos())
        @Expect(headers.suppressGlobal[warnedId], false)
        @Expect(headers.suppressGlobal[skippedId], true)
        @Expect(headers.suppressGlobal[Int64(external)], true)
        @Assert(ArenaRulesChecking(diag).RunOnPackage(arena, 1))
        let reports = diag.TakeBodyEmissions()
        @Assert(reports.size, 1)
        @Expect(reports[0].errorMessage.contains("warned"))
        @Expect(reports[0].mainHint.range.begin.line, Int64(warning.GetBeginPos().line))
    }

    @TestCase
    func unusedArenaGlobalWithFileOnlyWarningLocationUsesDeclarationLine(): Unit {
        let types = ChirTypeArena()
        let arena = ChirArenaPackage(types, name: "arena_global_warning_location")
        let diag = DiagnosticEngine().ForkForBody()
        diag.SetSourceManager(SourceManager())
        let file = UInt32(diag.GetSourceManager().AddSource("global.cj", "", packageName: arena.name))
        let location = DebugLocation("global.cj", file, Position(6, 1), Position(6, 12))
        let warning = DebugLocation("global.cj", file, Position(), Position())
        AddGlobal(arena, "unused", location, annotations: [Warning(types, warning)])
        @Assert(types.EncodeFunctionLocation(warning) != 0)
        @Assert(ArenaRulesChecking(diag).RunOnPackage(arena, 1))
        let reports = diag.TakeBodyEmissions()
        @Assert(reports.size, 1)
        @Expect(reports[0].errorMessage.contains("unused"))
        @Expect(reports[0].mainHint.range.begin.line, 6)
    }

    @TestCase
    func unusedArenaGlobalWithFileOnlyDeclarationLocationIsIgnored(): Unit {
        let types = ChirTypeArena()
        let arena = ChirArenaPackage(types, name: "arena_global_missing_range")
        let diag = DiagnosticEngine().ForkForBody()
        diag.SetSourceManager(SourceManager())
        let file = UInt32(diag.GetSourceManager().AddSource("global.cj", "", packageName: arena.name))
        let location = DebugLocation("global.cj", file, Position(), Position())
        AddGlobal(arena, "generated", location)
        @Assert(types.EncodeFunctionLocation(location) != 0)
        @Assert(ArenaRulesChecking(diag).RunOnPackage(arena, 1))
        @Expect(diag.TakeBodyEmissions().size, 0)
    }

    @TestCase
    func capturesSameNameGenericOverloadsByBinderSharingAfterWireRoundTrip(): Unit {
        let source = ChirTypeArena()
        let pkg = ChirArenaPackage(source, name: "wire_generic_overload_metadata")
        let shared = source.InternGenericType("T", "T")
        var binder = source.ReadType(shared)
        binder.binderId = source.ReserveBinder()
        let input = source.InternType(binder, [])
        binder.binderId = source.ReserveBinder()
        let output = source.InternType(binder, [])
        let same = Declare(pkg, "same", [shared], result: shared)
        let distinct = Declare(pkg, "same", [input], result: output)
        let loc = DebugLocation("wire_generic.cj", 1u32, Position(7, 1), Position(7, 9))
        for ((id, skip) in [(same, SkipKind.SKIP_DCE_WARNING), (distinct, SkipKind.SKIP_VIC)]) {
            let paramTy = source.TypeArgument(source.ReadFunction(id).signature, 0)
            pkg.wireMetadata.declarationParams[id] = [
                WireParameter(paramTy, source.InternString("%0"), source.InternString("arg"), source.EncodeFunctionLocation(loc))
            ]
            var extra = WireDeclExtra()
            extra.annotations = pkg.wireMetadata.annotations.Append([Skip(skip)])
            pkg.wireMetadata.funcs[id] = extra
        }
        pkg.initFuncsForConstVar.add(all: [distinct, same])
        let arena = RoundTrip(pkg)
        let types = arena.typeArena
        @Assert(types.FunctionCount(), 2u32)
        RebindArenaPipelineMetadata(pkg, arena)
        let headers = ArenaRuleHeaders(arena)
        for (id in 0..types.FunctionCount()) {
            let sig = types.ReadFunction(id).signature
            let repeatsBinder = types.TypeArgument(sig, 0) == types.TypeArgument(sig, 1)
            let skip = if (repeatsBinder) { SkipKind.SKIP_DCE_WARNING } else { SkipKind.SKIP_VIC }
            @Expect(headers.skips[Int64(id)], UInt8(SkipKindIndex(skip)))
            @Expect(arena.initFuncsForConstVar[if (repeatsBinder) { 1 } else { 0 }], id)
        }
    }

    @TestCase
    func capturesSameNameOverloadMetadataAfterWireRoundTrip(): Unit {
        let source = ChirTypeArena()
        let pkg = ChirArenaPackage(source, name: "wire_overload_metadata")
        let withParam = Declare(pkg, "same", [source.GetInt64Ty()])
        let noParam = Declare(pkg, "same", [])
        let loc = DebugLocation("wire_overload.cj", 1u32, Position(7, 1), Position(7, 9))
        var named = WireDeclExtra()
        named.loc = source.EncodeFunctionLocation(loc)
        named.annotations = pkg.wireMetadata.annotations.Append([Skip(SkipKind.SKIP_DCE_WARNING)])
        pkg.wireMetadata.declarationParams[withParam] = [NamedParam(source, "arg", "arg", loc: named.loc)]
        pkg.wireMetadata.funcs[withParam] = named
        var empty = WireDeclExtra()
        empty.factory = source.InternString("noParamFactory")
        pkg.wireMetadata.funcs[noParam] = empty
        pkg.initFuncsForConstVar.add(all: [noParam, withParam])

        let arena = RoundTrip(pkg)
        let types = arena.typeArena
        let bodies = arena.ToWirePackage().functions
        let withParamId = bodies.filter({ body => body.ValueCount() == 1 })[0].FunctionId()
        let noParamId = bodies.filter({ body => body.ValueCount() == 0 })[0].FunctionId()
        RebindArenaPipelineMetadata(pkg, arena)
        @Expect(arena.initFuncsForConstVar.toArray(), [noParamId, withParamId])
        let headers = ArenaRuleHeaders(arena)
        @Expect(headers.skips[Int64(withParamId)], UInt8(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
        @Expect(headers.skips[Int64(noParamId)], 0u8)
        CheckLocation(types.DecodeFunctionLocation(headers.declarationLocations[Int64(withParamId)]), loc)
        @Expect(headers.declarationLocations[Int64(noParamId)], 0u64)
        @Expect(arena.FunctionAnnotationFactory(noParamId), "noParamFactory")
        @Expect(arena.FunctionAnnotationFactory(withParamId), "none")

        types.AddFunction(types.ReadFunction(noParamId))
        var failure = ""
        try { RebindArenaPipelineMetadata(pkg, arena) } catch (e: IllegalArgumentException) { failure = e.message }
        @Expect(failure.contains("ambiguous arena function declaration"))
        @Expect(ArenaRuleHeaders(arena).skips[Int64(withParamId)], UInt8(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
    }
}
