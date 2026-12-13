package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{ASTMode, Ty as AstTy, TypeKind as AstTypeKind, PrimitiveTy, GenericsTy, GenericParamDecl,
    TupleTy, FuncTy, FuncTyConfig, ClassTy, ClassThisTy, InterfaceTy, EnumTy, StructTy, ArrayTy, VArrayTy, PointerTy,
    ClassDecl, InterfaceDecl, EnumDecl, StructDecl}

private func FoundationTypes(types: ChirTypeInterner): Array<ChirTypeId> {
    let intTy = types.GetInt64Ty()
    let generic = types.InternGenericType("owner.T", "T")
    let cls = types.GetClassTy(0, [generic])
    let ref = types.GetRefTy(cls)
    types.SetGenericBounds(generic, [ref])
    let boxed = types.GetRefTy(types.GetBoxTy(generic))
    return [types.GetInt8Ty(), types.GetInt16Ty(), types.GetInt32Ty(), intTy, types.GetIntNativeTy(),
        types.GetUInt8Ty(), types.GetUInt16Ty(), types.GetUInt32Ty(), types.GetUInt64Ty(), types.GetUIntNativeTy(),
        types.GetFloat16Ty(), types.GetFloat32Ty(), types.GetFloat64Ty(), types.GetRuneTy(), types.GetBoolTy(),
        types.GetUnitTy(), types.GetNothingTy(), types.GetVoidTy(), types.GetCStringTy(), types.GetThisTy(),
        generic, cls, ref, types.GetStructTy(1, [intTy]), types.GetEnumTy(2, []), types.GetRawArrayTy(intTy, 3),
        types.GetVArrayTy(intTy, 32), types.GetCPointerTy(intTy), types.GetTupleTy([intTy, ref]), boxed,
        types.WithModal(boxed, 2), types.GetFuncTy([intTy, ref], generic, isCFunc: true, hasVarArg: true)]
}

private func FoundationConstants(types: ChirTypeInterner): Array<ConstId> {
    [types.InternIntConstant(types.GetInt64Ty(), -1), types.InternUIntConstant(types.GetUInt64Ty(), UInt64.Max),
        types.InternFloatConstant(types.GetFloat32Ty(), -2.5), types.InternBoolConstant(types.GetBoolTy(), true),
        types.InternRuneConstant(types.GetRuneTy(), r'界'), types.InternStringConstant(types.GetCStringTy(), "hello"),
        types.InternUnitConstant(types.GetUnitTy()), types.InternNullConstant(types.GetCPointerTy(types.GetInt8Ty()))]
}

@Test
class ArenaFoundationTest {
    @TestCase
    func WorkerTypesAndConstantsCommitInOrder(): Unit {
        let arena = ChirTypeArena()
        for (kind in [CustomDefKind.TYPE_CLASS, CustomDefKind.TYPE_STRUCT, CustomDefKind.TYPE_ENUM]) {
            var row = DefSlot()
            row.kind = UInt8(CustomDefKindIndex(kind))
            arena.ReserveDefinition(row)
        }
        let unit = arena.GetUnitTy()
        let before = arena.TypeCount()
        let pools = [ArenaLocalInternPool(arena), ArenaLocalInternPool(arena)]
        let run = { pool: ArenaLocalInternPool =>
            (FoundationTypes(pool), FoundationConstants(pool))
        }
        let results = arena.WithReadOnlyTypes({ =>
            let other = spawn { run(pools[1]) }
            [run(pools[0]), other.get()]
        })
        @Expect(arena.TypeCount(), before)
        for (i in 0..pools.size) {
            let pool = pools[i]
            let (ids, constants) = results[i]
            @Expect(ids[15], unit)
            @Expect(ArenaIsProvisionalId(ids[20]))
            let local = pool.TypeArgument(StripRef(pool, ids[30]), 0)
            @Expect(pool.ReadType(local).modal, 2u8)
            @Expect(pool.ReadType(local).auxLen, 1u32)
            @Expect(pool.ReadType(ids[31]).flags, 3u16)
            @Expect(ReturnTypeOf(pool, ids[31]), ids[20])
            @Expect(pool.ReadConstant(constants[0]).bits, UInt64.Max)
            @Expect(pool.ReadConstant(constants[2]).bits, (-2.5f64).toBits())
            @Expect(pool.ReadString(UInt32(pool.ReadConstant(constants[5]).bits)), "hello")
            let maps = pool.CommitTo(arena)
            let committed = ids.map({ id => ArenaRemapId(id, maps.typeMap) })
            let literals = constants.map({ id => ArenaRemapId(id, maps.constMap) })
            @Expect(arena.TypeAuxiliary(committed[20], 0), committed[22])
            @Expect(arena.TypeArgument(committed[21], 0), committed[20])
            let modal = arena.TypeArgument(StripRef(arena, committed[30]), 0)
            @Expect(arena.ReadType(modal).binderId, arena.ReadType(committed[20]).binderId)
            @Expect(arena.ReadString(arena.ReadType(modal).nameId), "owner.T")
            @Expect(arena.ReadString(UInt32(arena.ReadConstant(literals[5]).bits)), "hello")
            @Expect(committed, FoundationTypes(arena))
            @Expect(literals, FoundationConstants(arena))
            for (j in 0..18) { @Expect(arena.ReadType(committed[j]).kind, UInt8(j + 1)) }
        }
        let next = ArenaLocalInternPool(arena)
        @Expect(FoundationTypes(next), FoundationTypes(arena))
        @Expect(next.localTypeCount, 0)
    }

    @TestCase
    func DeclarationsAndExtensions(): Unit {
        let types = ChirTypeArena()
        var row = DefSlot()
        row.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS))
        let objectId = types.ReserveDefinition(row)
        row.typeId = types.GetClassTy(objectId, [])
        types.SetDefinition(objectId, row)
        types.SetObjectDef(objectId)
        let anyId = types.ReserveDefinition(row)
        row.typeId = types.GetClassTy(anyId, [])
        row.isInterface = true
        types.SetDefinition(anyId, row)
        types.SetAnyDef(anyId)
        types.RegisterSourceFileName(7, "example.cj")
        var ext = DefSlot()
        ext.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))
        ext.extendedType = types.GetObjectTy()
        ext.parents = types.StoreDeclarationIds([row.typeId])
        let extension = types.ReserveDefinition(ext)
        @Expect(types.ExtendsOf(objectId), [extension])
        ext.extendedType = types.GetInt64Ty()
        types.SetDefinition(extension, ext)
        let pool = ArenaLocalInternPool(types)
        types.WithReadOnlyTypes({ =>
            @Expect(IsObject(pool, pool.GetObjectTy()))
            @Expect(IsAny(pool, pool.GetAnyTy()))
            @Expect(pool.GetSourceFileName(7), "example.cj")
            @Expect(pool.GetSourceFileName(8), INVALID_NAME)
            @Expect(pool.ExtendsOf(objectId).isEmpty())
            @Expect(pool.ExtendsOfBuiltin(TypeKind.TYPE_INT64), [extension])
            @Expect(ArenaParents(pool, pool.GetInt64Ty()), [pool.GetAnyTy()])
        })
    }

    @TestCase
    func InstantiatedMembersMethodsAndParents(): Unit {
        let types = ChirTypeArena()
        let generic = types.InternGenericType("Parent.T", "T")
        var parent = DefSlot()
        parent.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS))
        parent.name = types.InternString("@_C6Parent")
        let owner = types.ReserveDefinition(parent)
        parent.typeId = types.GetClassTy(owner, [generic])
        parent.genericParams = types.StoreDeclarationIds([generic])
        var member = ArenaMemberSlot()
        member.name = types.InternString("item")
        member.typeId = generic
        member.attrBits = ArenaAttr(Attribute.READONLY)
        parent.members = types.StoreDeclarationIds([types.AddMember(member)])
        var fn = FuncSlot()
        fn.owner = owner
        fn.sourceName = types.InternString("apply")
        fn.signature = types.GetFuncTy([types.GetRefTy(parent.typeId), generic], types.GetUnitTy())
        let method = types.AddFunction(fn)
        parent.methods = types.StoreDeclarationIds([method])
        types.SetDefinition(owner, parent)
        let declared = parent
        let param = types.InternGenericType("Child.U", "U")
        var child = DefSlot()
        child.kind = parent.kind
        let childId = types.ReserveDefinition(child)
        child.typeId = types.GetClassTy(childId, [param])
        child.genericParams = types.StoreDeclarationIds([param])
        child.superClass = types.GetClassTy(owner, [param])
        types.SetDefinition(childId, child)

        let pool = ArenaLocalInternPool(types)
        types.WithReadOnlyTypes({ =>
            let intTy = pool.GetInt64Ty()
            let actual = pool.GetClassTy(childId, [intTy])
            let base = pool.GetClassTy(owner, [intTy])
            let bindings = ArenaGetInstMap(pool, actual)
            @Expect(bindings[param], intTy)
            @Expect(bindings[generic], intTy)
            @Expect(ArenaIsSubtype(pool, actual, base))
            @Expect(ArenaOptSubstitute(pool, declared.typeId, bindings), base)
            @Expect(ArenaGetInstMemberTypeByName(pool, actual, ["item"]), intTy)
            @Expect(ArenaGetInstMemberTypeByPath(pool, actual, [0u64]), intTy)
            @Expect(IsValueOrGenericTypeWithRefDims(pool, pool.GetRefTy(intTy), 1))
            @Expect(IsReferenceTypeWithRefDims(pool, pool.GetRefTy(actual), 1))
            let (ty, readOnly) = ArenaGetInstMemberTypeByNameCheckingReadOnly(pool, pool.WithModal(actual, 1),
                ArrayList<String>(["item"]))
            @Expect(ty, pool.WithModal(intTy, 1))
            @Expect(readOnly)
            let sig = pool.GetFuncTy([pool.GetRefTy(actual), ty], pool.GetUnitTy())
            @Expect(ArenaGetExpectedFunc(pool, actual, "apply", sig, false, [], false), Some(method))
            @Expect(ArenaGetExpectedFunc(pool, actual, "apply", sig, true, [], false).isNone())
            @Expect(ArenaMangleType(pool, base), "C6Parentl")
            @Expect(ArenaMangleType(pool, generic, declared.genericParams), "G_")
            @Expect(ArenaMangleType(pool, pool.GetFuncTy([intTy], ty, isCFunc: true)), "FClQlElE")
        })
    }

    @TestCase
    func CastAndOverflowDecisions(): Unit {
        let types = ChirTypeArena()
        let intTy = types.GetInt32Ty()
        let ref = types.GetRefTy(intTy)
        let box = types.GetRefTy(types.GetBoxTy(intTy))
        let generic = types.InternGenericType("T", "T")
        let emitted = ArrayList<ExprKind>()
        let emit = { kind: ExprKind, _: ChirTypeId, operand: ValId, _: DebugLocation =>
            emitted.add(kind)
            operand + 1
        }
        let cast = { from: ChirTypeId, to: ChirTypeId => ArenaLowerCastOrBox(types, 0, from, to, INVALID_LOCATION, emit) }
        @Expect(cast(intTy, intTy), 0u32)
        @Expect(cast(ref, box), 2u32)
        @Expect(cast(box, intTy), 1u32)
        @Expect(cast(box, ref), 1u32)
        @Expect(cast(intTy, generic), 1u32)
        @Expect(cast(generic, intTy), 1u32)
        @Expect(cast(intTy, types.GetFloat64Ty()), 1u32)
        let expected = [ExprKind.LOAD, ExprKind.BOX, ExprKind.UNBOX_TO_VALUE, ExprKind.UNBOX_TO_REF,
            ExprKind.CAST_TO_GENERIC, ExprKind.CAST_TO_CONCRETE, ExprKind.NUMERIC_CAST]
        @Expect(emitted.size, expected.size)
        for (i in 0..expected.size) { @Expect(emitted[i] == expected[i]) }
        @Expect(IsOverflowOperator("+", types, types.GetFuncTy([generic], intTy)))
        @Expect(IsOverflowOperator("-", types, types.GetFuncTy([], intTy)))
        @Expect(!IsOverflowOperator("+", types, types.GetFuncTy([types.GetFloat32Ty()], generic)))
    }

    @TestCase
    func AnnotationsRoundTripThroughConstructor(): Unit {
        let types = ChirTypeArena()
        let args = ArrayList<String>(["arg"])
        let item = CustomAnnoInstance("Marker", args, DebugLocation())
        let info = AnnoInfo("factory", ArrayList<CustomAnnoInstance>([item]))
        args.clear()
        info.Add("Other")
        info.GetCustomAnnoInstances().clear()
        let id = types.AddEnumConstructor(ArenaEnumConstructorSlot(), info)
        let decoded = types.DecodeEnumConstructorAnnoInfo(id)
        @Expect(decoded.GetAnnoFactoryFuncMangledName(), "factory")
        @Expect(decoded.GetAnnotations().toArray(), ["Marker", "Other"])
        @Expect(decoded.GetCustomAnnoInstances()[0].GetArgValues()[0], "arg")
        @Expect(SkipKindIndex(SkipKind.NO_SKIP), 0)
        @Expect(SkipKindIndex(SkipKind.SKIP_DCE_WARNING), 1)
        @Expect(SkipKindIndex(SkipKind.SKIP_FORIN_EXIT), 2)
        @Expect(SkipKindIndex(SkipKind.SKIP_VIC), 3)
    }

    @TestCase
    func AstTypesAndWorkerForkMatchLegacy(): Unit {
        let types = ChirTypeArena()
        let translator = ArenaCHIRType(types, localSlots: true)
        let builder = CHIRBuilder(CHIRContext())
        let legacy = CHIRType(builder, CHIRTypeCache(), localSlots: true)
        let cls = ClassDecl()
        let iface = InterfaceDecl()
        let record = StructDecl()
        let choice = EnumDecl()
        let classDef = builder.CreateClassDef("test", "_C4Node")
        let ifaceDef = builder.CreateClassDef("test", "_C5Bound", isClass: false)
        let recordDef = builder.CreateStructDef("test", "_C4Pair")
        let choiceDef = builder.CreateEnumDef("test", "_C6Choice")
        legacy.SetGlobalNominalCache(cls, classDef)
        legacy.SetGlobalNominalCache(iface, ifaceDef)
        legacy.SetGlobalNominalCache(record, recordDef)
        legacy.SetGlobalNominalCache(choice, choiceDef)
        translator.SetGlobalNominalCache(cls, types.ImportDefinition(classDef))
        translator.SetGlobalNominalCache(iface, types.ImportDefinition(ifaceDef))
        translator.SetGlobalNominalCache(record, types.ImportDefinition(recordDef))
        translator.SetGlobalNominalCache(choice, types.ImportDefinition(choiceDef))
        let decl = GenericParamDecl()
        decl.mangledName = "Node.T"
        let generic = GenericsTy("T", decl)
        let recursive = ClassTy("Node", cls, [generic])
        let bound = InterfaceTy("Bound", iface, [generic])
        generic.upperBounds.add(recursive)
        generic.upperBounds.add(bound)
        let genericId = translator.TranslateType(generic)
        legacy.TranslateType(generic)
        translator.FillGenericArgType(generic)
        legacy.FillGenericArgType(generic)
        let local = translator.TranslateType(generic, ASTMode.FULL)
        let old = (legacy.TranslateType(generic, ASTMode.FULL) as GenericType).getOrThrow()
        for (i in 0..2) {
            let upper = types.TypeAuxiliary(local, UInt32(i))
            @Expect(ArenaTypeName(types, upper), old.GetUpperBounds()[i].ToString())
            @Expect(types.TypeArgument(StripRef(types, upper), 0), genericId)
        }

        let intTy = PrimitiveTy(AstTypeKind.TYPE_INT32)
        let varray = VArrayTy(intTy, 5)
        let node = ClassTy("Node", cls, [intTy])
        let pair = StructTy("Pair", record, [node, intTy])
        let tuple = TupleTy([pair, EnumTy("Choice", choice, []), ArrayTy(node, 2), PointerTy(intTy)])
        let cfg = FuncTyConfig()
        cfg.isC = true
        cfg.hasVariableLenArg = true
        cfg.paramModes = [ASTMode.FULL, ASTMode.NOT]
        cfg.retMode = ASTMode.HALF
        let fn = FuncTy([varray, node], pair, cfg: cfg)
        let cases: Array<AstTy> = [intTy, node, pair, tuple, fn, varray, generic, recursive, bound,
            ClassThisTy("Node", cls, [intTy]), PrimitiveTy(AstTypeKind.TYPE_IDEAL_INT),
            PrimitiveTy(AstTypeKind.TYPE_IDEAL_FLOAT)]
        let pool = ArenaLocalInternPool(types)
        let worker = translator.Fork(pool)
        let ids = types.WithReadOnlyTypes({ =>
            worker.FillGenericArgType(generic)
            cases.map({ ty => worker.TranslateType(ty) })
        })
        @Expect(ArenaIsProvisionalId(ids[4]))
        @Expect(pool.ReadType(ids[4]).flags, 3u16)
        @Expect(IsRef(pool, pool.TypeArgument(ids[4], 0)))
        @Expect(pool.ReadType(ReturnTypeOf(pool, ids[4])).modal, 1u8)
        for (i in 0..cases.size) {
            @Expect(ArenaTypeName(pool, ids[i]), legacy.TranslateType(cases[i]).ToString())
        }
        let maps = pool.CommitTo(types)
        for (i in 0..cases.size) {
            @Expect(ArenaRemapId(ids[i], maps.typeMap), translator.TranslateType(cases[i]))
        }
        translator.MergeFrom(worker, maps)
        @Expect(translator.TranslateType(fn), ArenaRemapId(ids[4], maps.typeMap))
        @Expect(ArenaTypeName(types, translator.TranslateType(node, ASTMode.HALF)),
            legacy.TranslateType(node, ASTMode.HALF).ToString())
    }
}
