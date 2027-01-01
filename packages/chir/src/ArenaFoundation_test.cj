package cjcj::chir

import std.collection.*
import std.sync.SyncCounter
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

private class FoundationLookup {
    let types = ChirTypeArena()

    func Nominal(kind!: CustomDefKind = CustomDefKind.TYPE_CLASS, params!: Array<ChirTypeId> = [],
        parents!: Array<ChirTypeId> = [], superClass!: ChirTypeId = ARENA_INVALID_ID,
        isInterface!: Bool = false): ChirTypeId {
        var def = DefSlot()
        def.kind = UInt8(CustomDefKindIndex(kind))
        def.genericParams = types.StoreDeclarationIds(params)
        def.parents = types.StoreDeclarationIds(parents)
        def.superClass = superClass
        def.isInterface = isInterface
        let owner = types.ReserveDefinition(def)
        def.typeId = match (kind) {
            case CustomDefKind.TYPE_CLASS => types.GetClassTy(owner, params)
            case CustomDefKind.TYPE_STRUCT => types.GetStructTy(owner, params)
            case CustomDefKind.TYPE_ENUM => types.GetEnumTy(owner, params)
            case _ => throw IllegalArgumentException("expected nominal definition")
        }
        types.SetDefinition(owner, def)
        return def.typeId
    }

    func Extension(target: ChirTypeId, parents: Array<ChirTypeId>): DefId {
        var def = DefSlot()
        def.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))
        def.extendedType = target
        def.parents = types.StoreDeclarationIds(parents)
        return types.ReserveDefinition(def)
    }

    func Method(owner: DefId, name: String, params!: Array<ChirTypeId> = []): FuncId {
        var fn = FuncSlot()
        fn.owner = owner
        fn.sourceName = types.InternString(name)
        fn.attrBits = ArenaAttr(Attribute.STATIC)
        fn.signature = types.GetFuncTy(params, types.GetUnitTy())
        let id = types.AddFunction(fn)
        types.AddDefMethod(owner, id)
        return id
    }

    func Lookup(receiver: ChirTypeId, name: String, pkg!: Option<ChirArenaPackage> = None): Option<FuncId> {
        let signature = types.GetFuncTy([], types.GetUnitTy())
        ArenaGetExpectedFunc(types, receiver, name, signature, true, [], false, pkg: pkg)
    }
}

@Test
class ArenaFoundationTest {
    @TestCase
    func ancestorArgumentsMustMatchAfterSubstitution(): Unit {
        let env = FoundationLookup()
        let types = env.types
        let t = types.InternGenericType("I.T", "T")
        let iface = env.Nominal(params: [t], isInterface: true)
        let concrete = types.GetClassTy(types.ReadType(iface).defId, [types.GetInt64Ty()])
        let child = env.Nominal(parents: [concrete])
        @Expect(ArenaIsSubtype(types, child, concrete))
        @Expect(!ArenaIsSubtype(types, child, iface))

        let u = types.InternGenericType("Child.U", "U")
        let parent = types.GetClassTy(types.ReadType(iface).defId, [u])
        let genericChild = env.Nominal(params: [u], parents: [parent])
        @Expect(ArenaIsSubtype(types, genericChild, parent))
        @Expect(!ArenaIsSubtype(types, genericChild, iface))
        let instance = types.GetClassTy(types.ReadType(genericChild).defId, [types.GetInt64Ty()])
        @Expect(ArenaIsSubtype(types, instance, concrete))
    }

    @TestCase
    func RepeatedBindersRespectIdentityInEqualSubtrees(): Unit {
        let types = ChirTypeArena()
        let t = types.InternGenericType("f.T", "T")
        let pair = types.GetTupleTy([t, t])
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        @Expect(!ArenaOptBind(types, pair, types.GetTupleTy([t, types.GetInt64Ty()]), bindings))
        bindings.clear()
        @Expect(ArenaOptBind(types, pair, pair, bindings))
        @Expect(bindings.get(t), Some(t))
        @Expect(!ArenaOptBind(types, t, types.GetInt64Ty(), bindings))
    }

    @TestCase
    func ExtensionBindingsAcceptSelfGenericWithCTypeAndMultipleBounds(): Unit {
        let env = FoundationLookup()
        let types = env.types
        let ctype = env.Nominal(isInterface: true)
        let ctypeDef = types.ReadType(ctype).defId
        var ctypeRow = types.ReadDefinition(ctypeDef)
        ctypeRow.packageName = types.InternString("std.core")
        ctypeRow.sourceName = types.InternString("CType")
        types.SetDefinition(ctypeDef, ctypeRow)
        let i1 = env.Nominal(isInterface: true)
        let i2 = env.Nominal(isInterface: true)
        let i3 = env.Nominal(isInterface: true)

        let cParam = types.InternGenericType("ext.c.T", "T")
        types.SetGenericBounds(cParam, [ctype])
        let ptrType = types.GetCPointerTy(cParam)
        let ptrExt = env.Extension(ptrType, [i3])

        let bParam = types.InternGenericType("ext.b.T", "T")
        types.SetGenericBounds(bParam, [i1, i2])
        let boxType = env.Nominal(kind: CustomDefKind.TYPE_STRUCT, params: [bParam])
        let boxExt = env.Extension(boxType, [i3])

        let hierarchy = ArenaTypeHierarchy(types)
        @Expect(hierarchy.ExtensionBindings(ptrType, ptrExt, HashSet<UInt64>()).isSome())
        @Expect(hierarchy.ExtensionBindings(boxType, boxExt, HashSet<UInt64>()).isSome())
        @Expect(ArenaIsSubtype(types, boxType, i3))
    }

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
    func ConcurrentAnnotationSnapshotsPreserveEveryWriter(): Unit {
        let info = AnnoInfo()
        let writers = 4
        let readers = 3
        let count = 128
        let ready = SyncCounter(writers + readers)
        let workers = Array<Future<Unit>>(writers + readers, { worker =>
            spawn {
                ready.dec()
                ready.waitUntilZero()
                if (worker < writers) {
                    for (i in 0..count) { info.Add("${worker}.${i}") }
                } else {
                    var previous = ArrayList<String>()
                    for (_ in 0..count) {
                        let names = info.GetAnnotations()
                        let instances = info.GetCustomAnnoInstances()
                        ArenaRequire(previous.size <= names.size && names.size <= instances.size, "lost annotations")
                        for (i in 0..previous.size) {
                            ArenaRequire(previous[i] == names[i], "annotation order changed")
                        }
                        for (i in 0..names.size) {
                            ArenaRequire(names[i] == instances[i].GetAnnoClassName(), "inconsistent annotation snapshot")
                        }
                        previous = names
                    }
                }
            }
        })
        for (worker in workers) { worker.get() }
        let names = info.GetAnnotations()
        @Expect(names.size, writers * count)
        let unique = HashSet<String>(names)
        for (worker in 0..writers) {
            for (i in 0..count) { @Expect(unique.contains("${worker}.${i}")) }
        }
    }

    @TestCase
    func ModalReceiversBindExtensionsAndOnlyDeclaredParameters(): Unit {
        for (kind in [CustomDefKind.TYPE_CLASS, CustomDefKind.TYPE_STRUCT, CustomDefKind.TYPE_ENUM]) {
            let lookup = FoundationLookup()
            let types = lookup.types
            let param = types.InternGenericType("Owner.T", "T")
            let declaredParam = types.InternGenericType("Declared.D", "D")
            let extensionParam = types.InternGenericType("Extension.E", "E")
            let extraParam = types.InternGenericType("Extra.X", "X")
            let declared = lookup.Nominal(params: [declaredParam], isInterface: true)
            let extra = lookup.Nominal(params: [extraParam], isInterface: true)
            let direct = types.GetClassTy(DefOf(types, declared), [param])
            let template = lookup.Nominal(kind: kind, params: [param], parents: [direct])
            // Exercise the inferred owner bindings used by shells without a parameter span.
            let owner = DefOf(types, template)
            var shell = types.ReadDefinition(owner)
            shell.genericParams = ArenaSpan()
            types.SetDefinition(owner, shell)
            let pattern = ArenaOptSubstitute(types, template, HashMap<ChirTypeId, ChirTypeId>([(param, extensionParam)]))
            let extension = lookup.Extension(pattern, [types.GetClassTy(DefOf(types, extra), [extensionParam])])
            let method = lookup.Method(extension, "consume", params: [extensionParam])
            let pool = ArenaLocalInternPool(types)
            types.WithReadOnlyTypes({ =>
                let intTy = pool.GetInt64Ty()
                let actual = ArenaOptSubstitute(pool, template, HashMap<ChirTypeId, ChirTypeId>([(param, intTy)]))
                let implemented = pool.GetClassTy(DefOf(pool, declared), [intTy])
                let extended = pool.GetClassTy(DefOf(pool, extra), [intTy])
                let sig = pool.GetFuncTy([intTy], pool.GetUnitTy())
                for (mode in [1u8, 2u8]) {
                    let local = pool.WithModal(actual, mode)
                    @Expect(ArenaExtensions(pool, pool.GetRefTy(local)), [extension])
                    @Expect(ArenaGetExpectedFunc(pool, local, "consume", sig, true, [], false), Some(method))
                    @Expect(ArenaOptParents(pool, local).toArray(), [implemented])
                    @Expect(ArenaParents(pool, local), [extended, implemented])
                    @Expect(ArenaIsSubtype(pool, local, extended))
                    @Expect(ArenaIsSubtype(pool, local, implemented))
                    let map = ArenaGetInstMap(pool, local)
                    @Expect(map[param], intTy)
                    @Expect(map[declaredParam], intTy)
                    @Expect(!map.contains(extensionParam))
                    @Expect(!map.contains(extraParam))
                }
            })
        }
    }

    @TestCase
    func NothingCastsPreserveBoxingAndGenericConversions(): Unit {
        let lookup = FoundationLookup()
        let types = lookup.types
        let nothing = types.GetNothingTy()
        let address = types.GetRefTy(nothing)
        let object = types.GetRefTy(lookup.Nominal())
        let box = types.GetRefTy(types.GetBoxTy(nothing))
        let generic = types.InternGenericType("T", "T")
        let check = { src: ChirTypeId, dst: ChirTypeId, expected: Array<ExprKind> =>
            let emitted = ArrayList<ExprKind>()
            let result = ArenaLowerCastOrBox(types, 0, src, dst, INVALID_LOCATION, { kind, ty, operand, _ =>
                @Expect(ty, if (kind == ExprKind.LOAD) { nothing } else { dst })
                @Expect(operand, UInt32(emitted.size))
                emitted.add(kind)
                operand + 1
            })
            @Expect(result, UInt32(expected.size))
            @Expect(emitted.size, expected.size)
            for (i in 0..expected.size) { @Expect(emitted[i] == expected[i]) }
        }
        check(nothing, object, [ExprKind.BOX])
        check(nothing, box, [ExprKind.BOX])
        check(address, object, [ExprKind.LOAD, ExprKind.BOX])
        check(object, nothing, [ExprKind.UNBOX_TO_VALUE])
        check(object, address, [ExprKind.UNBOX_TO_REF])
        check(box, nothing, [ExprKind.UNBOX_TO_VALUE])
        check(nothing, generic, [ExprKind.CAST_TO_GENERIC])
        check(generic, nothing, [ExprKind.CAST_TO_CONCRETE])
        check(nothing, types.GetInt64Ty(), [])
        check(nothing, nothing, [])
    }

    @TestCase
    func LookupVisitsBoundsAndInterfacesInDeclarationOrder(): Unit {
        let lookup = FoundationLookup()
        let types = lookup.types
        let first = lookup.Nominal(isInterface: true)
        let second = lookup.Nominal(isInterface: true)
        let firstMethod = lookup.Method(DefOf(types, first), "pick")
        lookup.Method(DefOf(types, second), "pick")
        let generic = types.InternGenericType("T", "T")
        types.SetGenericBounds(generic, [types.GetRefTy(first), types.GetRefTy(second)])
        @Expect(lookup.Lookup(generic, "pick"), Some(firstMethod))
        let receiver = lookup.Nominal(parents: [first, second])
        @Expect(lookup.Lookup(receiver, "pick"), Some(firstMethod))

        let extra = lookup.Nominal(isInterface: true)
        let extraMethod = lookup.Method(DefOf(types, extra), "pick")
        let extension = lookup.Extension(receiver, [extra, second])
        @Expect(lookup.Lookup(receiver, "pick"), Some(extraMethod))
        let parent = lookup.Nominal()
        let inherited = lookup.Method(DefOf(types, parent), "pick")
        let owner = DefOf(types, receiver)
        var def = types.ReadDefinition(owner)
        def.superClass = parent
        def.parents = types.StoreDeclarationIds([parent, first, second])
        types.SetDefinition(owner, def)
        @Expect(lookup.Lookup(receiver, "pick"), Some(inherited))
        let extended = lookup.Method(extension, "pick")
        @Expect(lookup.Lookup(receiver, "pick"), Some(extended))
        let own = lookup.Method(owner, "pick")
        @Expect(lookup.Lookup(receiver, "pick"), Some(own))
    }

    @TestCase
    func BuiltinsSkipWrappersAndStopAfterExtensions(): Unit {
        let lookup = FoundationLookup()
        let types = lookup.types
        let pkg = ChirArenaPackage(types)
        let builtin = types.GetInt32Ty()
        let iface = lookup.Nominal(isInterface: true)
        let raw = lookup.Method(DefOf(types, iface), "wrapped")
        lookup.Method(DefOf(types, iface), "inherited")
        let extension = lookup.Extension(types.GetRefTy(builtin), [iface])
        let wrapper = lookup.Method(extension, "wrapped")
        var extra = WireDeclExtra()
        extra.annotations = pkg.wireMetadata.annotations.Append([
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(raw))])
        pkg.wireMetadata.funcs[wrapper] = extra
        let ref = types.GetRefTy(types.WithModal(builtin, 1))
        @Expect(ArenaExtensions(types, ref), [extension])
        @Expect(ArenaParents(types, ref), [iface])
        @Expect(lookup.Lookup(ref, "inherited").isNone())
        @Expect(lookup.Lookup(ref, "wrapped", pkg: pkg).isNone())
        let other = lookup.Extension(builtin, [])
        let fallback = lookup.Method(other, "wrapped")
        @Expect(lookup.Lookup(ref, "wrapped", pkg: pkg), Some(fallback))
    }

    @TestCase
    func MethodIndexMatchesDeclarationScan(): Unit {
        let env = FoundationLookup()
        let types = env.types
        let pkg = ChirArenaPackage(types)
        let intTy = types.GetInt64Ty()
        let boolTy = types.GetBoolTy()
        let owner = DefOf(types, env.Nominal())
        let sibling = DefOf(types, env.Nominal())
        let t = types.InternGenericType("m.T", "T")

        let relaxedFirst = env.Method(owner, "pick", params: [types.WithModal(intTy, 1)])
        let exact = env.Method(owner, "pick", params: [intTy])
        env.Method(owner, "pick", params: [intTy])
        let other = env.Method(owner, "pick", params: [boolTy])
        let nullary = env.Method(owner, "pick")
        let elsewhere = env.Method(sibling, "pick", params: [intTy])
        let generic = env.Method(owner, "pick", params: [t])
        var row = types.ReadFunction(generic)
        row.genericParams = types.StoreDeclarationIds([t])
        types.SetFunction(generic, row)
        let instance = env.Method(owner, "pick", params: [intTy])
        row = types.ReadFunction(instance)
        row.attrBits = 0
        types.SetFunction(instance, row)
        let abstractFirst = env.Method(owner, "gap")
        row = types.ReadFunction(abstractFirst)
        row.attrBits = row.attrBits | ArenaAttr(Attribute.ABSTRACT)
        types.SetFunction(abstractFirst, row)
        env.Method(owner, "gap")
        env.Method(owner, "unsigned")
        // A wrapper is found by the name of the method it wraps, and yields that
        // method only when the queried owner declares it.
        let ownRaw = env.Method(owner, "ownRaw")
        let foreignRaw = env.Method(sibling, "foreignRaw")
        let wrappers = [(env.Method(owner, "w0"), ownRaw), (env.Method(owner, "w1"), foreignRaw)]
        for ((wrapper, raw) in wrappers) {
            var extra = WireDeclExtra()
            extra.annotations = pkg.wireMetadata.annotations.Append([
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(raw))])
            pkg.wireMetadata.funcs[wrapper] = extra
        }

        let unit = types.GetUnitTy()
        let signatures = [types.GetFuncTy([], unit), types.GetFuncTy([intTy], unit), types.GetFuncTy([boolTy], unit),
            types.GetFuncTy([types.WithModal(intTy, 2)], unit), types.GetFuncTy([t], unit),
            types.GetFuncTy([intTy, intTy], unit)]
        let empty = HashMap<ChirTypeId, ChirTypeId>()
        let answers = { reader: ChirTypeInterner =>
            let out = ArrayList<Option<FuncId>>()
            for (def in [owner, sibling]) {
                for (name in ["pick", "gap", "w0", "w1", "ownRaw", "foreignRaw", "absent"]) {
                    for (signature in signatures) {
                        for (isStatic in [true, false]) {
                            for (args in [Array<ChirTypeId>(), [intTy], [boolTy]]) {
                                for (allowAbstract in [true, false]) {
                                    out.add(ArenaGetExpectedFunc(reader, def, name, signature, isStatic, empty, args,
                                        allowAbstract, pkg: pkg))
                                }
                            }
                        }
                    }
                }
            }
            out
        }
        let check = { reader: ChirTypeInterner =>
            let find = { def: DefId, name: String, signature: ChirTypeId, args: Array<ChirTypeId>, allowAbstract: Bool =>
                ArenaGetExpectedFunc(reader, def, name, signature, true, empty, args, allowAbstract, pkg: pkg)
            }
            // The exact pass sees every overload before a modal is relaxed.
            @Expect(find(owner, "pick", signatures[1], [], false), Some(exact))
            @Expect(find(owner, "pick", signatures[3], [], false), Some(relaxedFirst))
            @Expect(find(owner, "pick", signatures[2], [], false), Some(other))
            @Expect(find(owner, "pick", signatures[0], [], false), Some(nullary))
            @Expect(find(owner, "pick", signatures[2], [boolTy], false), Some(generic))
            @Expect(find(sibling, "pick", signatures[1], [], false), Some(elsewhere))
            @Expect(find(sibling, "pick", signatures[2], [], false).isNone())
            // The first match decides, even when it is an unwanted abstract method.
            @Expect(find(owner, "gap", signatures[0], [], false).isNone())
            @Expect(find(owner, "gap", signatures[0], [], true), Some(abstractFirst))
            @Expect(find(owner, "foreignRaw", signatures[0], [], false), Some(wrappers[1][0]))
            @Expect(find(owner, "w1", signatures[0], [], false).isNone())
        }
        @Expect(pkg.methodIndex.isNone())
        check(types)
        let scanned = answers(types)
        let indexed = pkg.WithMethodIndex({ =>
            @Expect(pkg.methodIndex.isSome())
            let pool = ArenaLocalInternPool(types)
            check(pool)
            answers(pool)
        })
        @Expect(indexed, scanned)

        // The index must not outlive the freeze: later declarations are visible.
        @Expect(pkg.methodIndex.isNone())
        let late = env.Method(owner, "late")
        @Expect(ArenaGetExpectedFunc(types, owner, "late", signatures[0], true, empty, [], false, pkg: pkg), Some(late))
    }

    @TestCase
    func DefinitionMethodsAccumulateInOrder(): Unit {
        let env = FoundationLookup()
        let types = env.types
        let read = { from: ChirTypeArena, def: DefId =>
            let methods = from.ReadDefinition(def).methods
            Array<FuncId>(Int64(methods.len), { i => from.DeclarationIdAt(methods, UInt32(i)) })
        }
        let first = DefOf(types, env.Nominal())
        let second = DefOf(types, env.Nominal())
        let expected = [ArrayList<FuncId>(), ArrayList<FuncId>()]
        for (i in 0..7) {
            expected[0].add(env.Method(first, "a${i}"))
            expected[1].add(env.Method(second, "b${i}"))
        }
        let early = types.ReadDefinition(first)
        @Expect(read(types, first), expected[0].toArray())
        for (i in 0..5) {
            expected[0].add(env.Method(first, "c${i}"))
            @Expect(read(types, first), expected[0].toArray())
        }
        // A span handed out earlier is immutable.
        @Expect(early.methods.len, 7u32)
        @Expect(types.DeclarationIdAt(early.methods, 6), expected[0][6])

        // Rewriting another column keeps the list; a stale row replaces it.
        var row = types.ReadDefinition(first)
        row.isInterface = true
        types.SetDefinition(first, row)
        expected[0].add(env.Method(first, "d"))
        @Expect(read(types, first), expected[0].toArray())
        env.Method(first, "dropped")
        types.SetDefinition(first, early)
        @Expect(read(types, first), expected[0].toArray().slice(0, 7))
        // Two definitions that start from one span grow independently.
        types.SetDefinition(second, early)
        let left = env.Method(first, "left")
        let right = env.Method(second, "right")
        @Expect(read(types, first)[7], left)
        @Expect(read(types, second)[7], right)

        let pending = env.Method(second, "pending")
        let copy = types.Clone()
        @Expect(read(copy, second)[8], pending)
        let last = env.Method(second, "last")
        @Expect(read(copy, second).size, 9)
        types.WithReadOnlyTypes({ => @Expect(read(types, second)[9], last) })
        let after = env.Method(second, "after")
        @Expect(read(types, second)[10], after)
    }

    @TestCase
    func DefinitionMethodStorageGrowsLinearly(): Unit {
        for (readBack in [false, true]) {
            let env = FoundationLookup()
            let types = env.types
            let owner = DefOf(types, env.Nominal())
            let fn = env.Method(owner, "m")
            let before = types.StoreDeclarationIds([0]).start
            for (_ in 1..1000) {
                types.AddDefMethod(owner, fn)
                if (readBack) { types.ReadDefinition(owner) }
            }
            @Expect(types.ReadDefinition(owner).methods.len, 1000u32)
            let used = types.StoreDeclarationIds([0]).start - before
            // Copying the list on every addition would take about 500000 slots.
            @Expect(used <= if (readBack) { 4000u32 } else { 1001u32 })
        }
    }

    @TestCase
    func MissingDefinitionsAndSpecificImplementations(): Unit {
        let lookup = FoundationLookup()
        let types = lookup.types
        @Expect(!IsCopyable(types, ARENA_INVALID_ID))
        let error = @ExpectThrows[IllegalArgumentException](ArenaGetInstMemberTypeByPath(types, types.GetBoolTy(), [0u64]))
        @Expect(error.getOrThrow().message, "member index out of range")
        let translator = ArenaCHIRType(types)
        let common = ClassDecl()
        let specific = ClassDecl()
        common.specificImplementation = Some(specific)
        let original = lookup.Nominal()
        translator.SetGlobalNominalCache(common, DefOf(types, original))
        translator.SetGlobalNominalCache(specific, DefOf(types, lookup.Nominal()))
        let worker = translator.Fork(ArenaLocalInternPool(types))
        let ast = ClassTy("Common", common, [])
        @Expect(StripRef(worker.types, worker.TranslateType(ast)), original)
        @Expect(StripRef(types, translator.TranslateType(ast)), original)
    }

    @TestCase
    func AstTypesAndWorkerForkMatchExpectedNames(): Unit {
        let types = ChirTypeArena()
        let translator = ArenaCHIRType(types, localSlots: true)
        let cls = ClassDecl()
        let iface = InterfaceDecl()
        let record = StructDecl()
        let choice = EnumDecl()
        let nominal = { kind: CustomDefKind, name: String, isInterface: Bool =>
            var def = DefSlot()
            def.kind = UInt8(CustomDefKindIndex(kind))
            def.name = types.InternString(name)
            def.packageName = types.InternString("test")
            def.isInterface = isInterface
            types.ReserveDefinition(def)
        }
        translator.SetGlobalNominalCache(cls, nominal(CustomDefKind.TYPE_CLASS, "_C4Node", false))
        translator.SetGlobalNominalCache(iface, nominal(CustomDefKind.TYPE_CLASS, "_C5Bound", true))
        translator.SetGlobalNominalCache(record, nominal(CustomDefKind.TYPE_STRUCT, "_C4Pair", false))
        translator.SetGlobalNominalCache(choice, nominal(CustomDefKind.TYPE_ENUM, "_C6Choice", false))
        let decl = GenericParamDecl()
        decl.mangledName = "Node.T"
        let generic = GenericsTy("T", decl)
        let recursive = ClassTy("Node", cls, [generic])
        let bound = InterfaceTy("Bound", iface, [generic])
        generic.upperBounds.add(recursive)
        generic.upperBounds.add(bound)
        let genericId = translator.TranslateType(generic)
        translator.FillGenericArgType(generic)
        let local = translator.TranslateType(generic, ASTMode.FULL)
        let bounds = ["Class-C4Node<Generic-Node.T> @local!&", "Class-C5Bound<Generic-Node.T> @local!&"]
        @Expect(types.ReadType(local).auxLen, 2u32)
        for (i in 0..2) {
            let upper = types.TypeAuxiliary(local, UInt32(i))
            @Expect(ArenaTypeName(types, upper), bounds[i])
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
        let nodeName = "Class-C4Node<Int32>&"
        let pairName = "Struct-C4Pair<" + nodeName + ", Int32>"
        let expected = ["Int32", nodeName, pairName,
            "Tuple(" + pairName + ",Enum-C6Choice,RawArray<RawArray<" + nodeName + ">>&,CPointer<Int32>)",
            "CFunc<(VArray<Int32, $5> @local!&, " + nodeName + ", ...) -> " + pairName + " @local?>",
            "VArray<Int32, $5>", "Generic-Node.T", "Class-C4Node<Generic-Node.T>&", "Class-C5Bound<Generic-Node.T>&",
            nodeName, "Int64", "Float64"]
        for (i in 0..cases.size) {
            @Expect(ArenaTypeName(pool, ids[i]), expected[i])
        }
        let maps = pool.CommitTo(types)
        for (i in 0..cases.size) {
            @Expect(ArenaRemapId(ids[i], maps.typeMap), translator.TranslateType(cases[i]))
        }
        translator.MergeFrom(worker, maps)
        @Expect(translator.TranslateType(fn), ArenaRemapId(ids[4], maps.typeMap))
        @Expect(ArenaTypeName(types, translator.TranslateType(node, ASTMode.HALF)), "Class-C4Node<Int32> @local?&")
    }

    @TestCase
    func ChirArenaPackageCloneIsolatesMutationsFromSource(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "clone_pkg")
        let unitTy = types.GetUnitTy()
        let fnSig = types.GetFuncTy([], unitTy)
        var row = FuncSlot()
        row.name = types.strings.Intern("@f0")
        row.sourceName = types.strings.Intern("f0")
        row.packageName = types.strings.Intern("clone_pkg")
        row.signature = fnSig
        row.defined = true
        let fnId = types.AddFunction(row)
        let body = ChirFuncArena(types, functionId: fnId)
        let root = body.CreateGroup()
        let entry = body.CreateBlock(root)
        body.SetGroupEntry(root, entry)
        body.SetRootGroup(root)
        let _ = body.AppendExpr(entry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(fnId, body)
        pkg.dependentInitPackages.add(("std.core", fnId))

        let cloned = pkg.Clone()
        @Expect(cloned.name, "clone_pkg")
        @Expect(cloned.FunctionCount(), 1u32)
        @Expect(cloned.dependentInitPackages.size, 1)
        @Expect(cloned.GetBody(fnId).isSome(), true)

        // Mutate the clone and verify the source package is completely unchanged.
        var extraRow = FuncSlot()
        extraRow.name = cloned.typeArena.strings.Intern("@f1")
        extraRow.signature = fnSig
        let _ = cloned.typeArena.AddFunction(extraRow)
        cloned.dependentInitPackages.clear()
        let clonedBody = cloned.GetBody(fnId).getOrThrow()
        let _ = clonedBody.CreateBlock(clonedBody.RootGroup())

        @Expect(pkg.FunctionCount(), 1u32)
        @Expect(cloned.FunctionCount(), 2u32)
        @Expect(pkg.dependentInitPackages.size, 1)
        @Expect(pkg.GetBody(fnId).getOrThrow().BlockCount(), 1u32)
        @Expect(clonedBody.BlockCount(), 2u32)
    }

    @TestCase
    func ExtensionBoundsImpliedByNominalAndUnconditionalParents(): Unit {
        let lookup = FoundationLookup()
        let types = lookup.types
        let boundIface = lookup.Nominal(isInterface: true)
        let extraBound = lookup.Nominal(isInterface: true)
        let targetIface = lookup.Nominal(params: [types.InternGenericType("I", "I")], isInterface: true)
        let condIface = lookup.Nominal(params: [types.InternGenericType("C", "C")], isInterface: true)

        let nomK = types.InternGenericType("nom.K", "K")
        types.SetGenericBounds(nomK, [boundIface])
        let nom = lookup.Nominal(params: [nomK])

        // Extension whose bound matches the nominal's own bound is implied.
        let impliedK = types.InternGenericType("implied.K", "K")
        types.SetGenericBounds(impliedK, [boundIface])
        let impliedPattern = ArenaOptSubstitute(types, nom, HashMap<ChirTypeId, ChirTypeId>([(nomK, impliedK)]))
        let impliedExt = lookup.Extension(impliedPattern,
            [types.GetClassTy(DefOf(types, targetIface), [impliedK])])
        var impliedRow = types.ReadDefinition(impliedExt)
        impliedRow.genericParams = types.StoreDeclarationIds([impliedK])
        types.SetDefinition(impliedExt, impliedRow)

        // Conditional extension adding a stricter bound must NOT be treated as implied.
        let strictK = types.InternGenericType("strict.K", "K")
        types.SetGenericBounds(strictK, [boundIface, extraBound])
        let strictPattern = ArenaOptSubstitute(types, nom, HashMap<ChirTypeId, ChirTypeId>([(nomK, strictK)]))
        let strictExt = lookup.Extension(strictPattern,
            [types.GetClassTy(DefOf(types, condIface), [strictK])])
        var strictRow = types.ReadDefinition(strictExt)
        strictRow.genericParams = types.StoreDeclarationIds([strictK])
        types.SetDefinition(strictExt, strictRow)

        @Expect(ArenaExtensionBoundsImpliedByNominal(types, types.ReadDefinition(impliedExt)), true)
        @Expect(ArenaExtensionBoundsImpliedByNominal(types, types.ReadDefinition(strictExt)), false)

        let concreteArg = types.GetInt64Ty()
        let concreteNom = ArenaOptSubstitute(types, nom, HashMap<ChirTypeId, ChirTypeId>([(nomK, concreteArg)]))
        let expectedTarget = types.GetClassTy(DefOf(types, targetIface), [concreteArg])
        let unexpectedCond = types.GetClassTy(DefOf(types, condIface), [concreteArg])
        // Direct-only ArenaOptParents stays empty; unconditional-extends helper includes impliedExt only.
        @Expect(ArenaOptParents(types, concreteNom).isEmpty(), true)
        @Expect(ArenaOptParentsWithUnconditionalExtends(types, concreteNom).toArray(), [expectedTarget])
        @Expect(ArenaOptSubtype(types, concreteNom, expectedTarget), true)
        @Expect(ArenaOptSubtype(types, concreteNom, unexpectedCond), false)
    }

    @TestCase
    func CopyableExtensionBoundsMatchPrimitivesAndComposites(): Unit {
        let lookup = FoundationLookup()
        let types = lookup.types
        var copyDef = DefSlot()
        copyDef.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS))
        copyDef.name = types.InternString("_CNat8CopyableE")
        copyDef.packageName = types.InternString("std.core")
        copyDef.sourceName = types.InternString("Copyable")
        copyDef.isInterface = true
        let copyDefId = types.ReserveDefinition(copyDef)
        let copyIface = types.GetClassTy(copyDefId, [])

        let elemT = types.InternGenericType("arr.T", "T")
        let arrNom = lookup.Nominal(kind: CustomDefKind.TYPE_STRUCT, params: [elemT])
        let extT = types.InternGenericType("ext.T", "T")
        types.SetGenericBounds(extT, [copyIface])
        let extPattern = ArenaOptSubstitute(types, arrNom, HashMap<ChirTypeId, ChirTypeId>([(elemT, extT)]))
        let extDef = lookup.Extension(extPattern, [])
        var extRow = types.ReadDefinition(extDef)
        extRow.genericParams = types.StoreDeclarationIds([extT])
        types.SetDefinition(extDef, extRow)

        let nonCopyClass = types.GetRefTy(lookup.Nominal(kind: CustomDefKind.TYPE_CLASS))
        let arrU8 = ArenaOptSubstitute(types, arrNom, HashMap<ChirTypeId, ChirTypeId>([(elemT, types.GetUInt8Ty())]))
        let arrU8Modal = types.WithModal(arrU8, 2u8)
        let arrTupleOk = ArenaOptSubstitute(types, arrNom, HashMap<ChirTypeId, ChirTypeId>(
            [(elemT, types.GetTupleTy([types.GetUInt8Ty(), types.GetInt64Ty()]))]))
        let arrTupleBad = ArenaOptSubstitute(types, arrNom, HashMap<ChirTypeId, ChirTypeId>(
            [(elemT, types.GetTupleTy([types.GetUInt8Ty(), nonCopyClass]))]))
        let arrClass = ArenaOptSubstitute(types, arrNom, HashMap<ChirTypeId, ChirTypeId>([(elemT, nonCopyClass)]))

        @Expect(ArenaApplicableExtension(types, arrU8, extDef), true)
        @Expect(ArenaApplicableExtension(types, arrU8Modal, extDef), true)
        @Expect(ArenaApplicableExtension(types, arrTupleOk, extDef), true)
        @Expect(ArenaApplicableExtension(types, arrTupleBad, extDef), false)
        @Expect(ArenaApplicableExtension(types, arrClass, extDef), false)
    }
}
