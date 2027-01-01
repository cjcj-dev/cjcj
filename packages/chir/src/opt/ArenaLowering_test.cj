package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::flatbuffers.DetachedBuffer
import cjcj::utils.HAS_INITED_IDENT

class LoweringFixture {
    let b: OptIR
    let c: ChirTypeArena
    let pkg: ChirArenaPackage

    init(packageName!: String = "lowering") {
        b = OptIR(packageName)
        c = b.types
        pkg = b.pkg
    }

    func Parent(id: DefId, parent: ChirTypeId, superClass!: Bool = false): Unit {
        var row = c.ReadDefinition(id)
        if (superClass) { row.superClass = parent }
        row.parents = b.Append(row.parents, parent)
        c.SetDefinition(id, row)
    }

    func DefAttr(id: DefId, attr: Attribute): Unit {
        var row = c.ReadDefinition(id)
        row.attrBits |= ArenaAttr(attr)
        c.SetDefinition(id, row)
    }

    func Generic(id: DefId, param: ChirTypeId): Unit {
        var row = c.ReadDefinition(id)
        row.genericParams = b.Append(row.genericParams, param)
        c.SetDefinition(id, row)
    }

    // A separately declared modal parameter shares its name with the
    // original binder, but must exercise substitution across distinct IDs.
    func ModalBinder(ty: ChirTypeId, modal: ModalInfo): ChirTypeId {
        if (modal.local == CHIRMode.NONE) { return ty }
        var row = c.ReadType(ty)
        row.modal = UInt8(modal.HashIndex())
        row.binderId = c.ReserveBinder()
        return c.InternType(row, [])
    }

    func Method(owner: DefId, fn: OptFn): Unit {
        fn.SetOwner(owner)
        c.AddDefMethod(owner, fn.id)
    }

    func MethodName(fn: OptFn, name: String): Unit {
        var row = c.ReadFunction(fn.id)
        row.sourceName = c.InternString(name)
        c.SetFunction(fn.id, row)
    }

    func Table(owner: DefId, parent: ChirTypeId, fn: OptFn): Unit {
        let row = c.ReadFunction(fn.id)
        var slot = ArenaVirtualMethodSlot()
        slot.attrBits = row.attrBits
        slot.attrHigh = row.attrHigh
        slot.name = row.sourceName
        slot.signature = row.signature
        slot.originalType = row.signature
        slot.parent = c.ReadDefinition(owner).typeId
        slot.returnType = c.GetUnitTy()
        slot.implementation = fn.id
        var table = ArenaVTableSlot()
        table.parent = parent
        table.methods = c.StoreDeclarationIds([c.AddVirtualMethod(slot)])
        c.UpdateDefVTable(owner, [c.AddVTable(table)])
    }

    func InitGlobal(id: GlobalId, fn: OptFn, constant!: Bool = true, imported!: Bool = false): Unit {
        var row = c.ReadGlobal(id)
        row.initializerKind = 2
        row.initializer = fn.id
        if (constant) {
            row.attrBits |= ArenaAttr(Attribute.CONST)
            pkg.initFuncsForConstVar.add(fn.id)
        }
        if (imported) {
            row.attrBits |= ArenaAttr(Attribute.IMPORTED)
            pkg.srcCodeImportedVars.add(id)
        }
        c.SetGlobal(id, row)
    }

    func Instance(name: String, loc!: DebugLocation = INVALID_LOCATION, args!: Array<String> = []): WireDeclExtra {
        var instance = WireAnnoInstance()
        instance.name = c.InternString(name)
        instance.loc = c.EncodeFunctionLocation(loc)
        instance.args = c.StoreDeclarationIds(args.map(c.InternString))
        var extra = WireDeclExtra()
        extra.instances = pkg.wireMetadata.instances.Append([instance])
        return extra
    }

    func Targets(id: DefId, targets: Option<Array<GlobalId>>): Unit {
        var extra = WireDeclExtra()
        extra.annotationFlag = true
        extra.annotationTargets = targets.map({ ids => c.StoreDeclarationIds(ids) })
        pkg.wireMetadata.defs[id] = extra
    }

    func Constructor(id: DefId, name: String, args: Array<ChirTypeId>,
        annotation!: Option<WireDeclExtra> = None): Unit {
        var def = c.ReadDefinition(id)
        var ctor = ArenaEnumConstructorSlot()
        ctor.name = c.InternString(name)
        ctor.mangledName = c.InternString("")
        ctor.signature = c.GetFuncTy(args, def.typeId)
        ctor.payloadTypes = c.StoreDeclarationIds(args)
        let index = c.AddEnumConstructor(ctor)
        def.constructors = b.Append(def.constructors, index)
        c.SetDefinition(id, def)
        if (let Some(extra) <- annotation) { pkg.wireMetadata.ctors[index] = extra }
    }

    func ClosureClass(id: DefId): Unit {
        var extra = WireDeclExtra()
        extra.annotations = pkg.wireMetadata.annotations.Append(
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS, 1)])
        pkg.wireMetadata.defs[id] = extra
    }

    func OriginalLambda(fn: OptFn, signature: ChirTypeId, generics!: Array<ChirTypeId> = []): Unit {
        var extra = pkg.wireMetadata.funcs.get(fn.id) ?? WireDeclExtra()
        extra.originalName = c.InternString("sourceLambda")
        extra.originalSig = signature
        extra.originalGenerics = c.StoreDeclarationIds(generics)
        pkg.wireMetadata.funcs[fn.id] = extra
    }

    func Define(name: String, parameters!: Array<ChirTypeId> = [], result!: Option<ChirTypeId> = None,
        cfunc!: Bool = false): (OptFn, OptBlock) {
        let fn = b.Declare(c.GetFuncTy(parameters, result ?? c.GetUnitTy(), isCFunc: cfunc), name,
            srcCodeIdentifier: name, packageName: pkg.name)
        let group = fn.Group()
        let entry = group.Block()
        return (fn, entry)
    }

    func Exit(block: OptBlock): Unit { block.Exit() }

    func Number(block: OptBlock, number: Int64): IrVal {
        return block.Int(c.GetInt64Ty(), number)
    }

    func Finish(): ChirArenaPackage { b.Finish() }
}

func LoweringBody(pkg: ChirArenaPackage, fn: OptFn): ChirFuncArena {
    return pkg.GetBody(fn.id).getOrThrow()
}

func LoweringEntry(body: ChirBodyReader): BlockId {
    return body.ReadGroup(body.RootGroup()).entry
}

func LoweringKinds(body: ChirBodyReader, block: BlockId): Array<Int64> {
    let result = ArrayList<Int64>()
    var expr = body.ReadBlock(block).firstExpr
    while (expr != ARENA_INVALID_ID) {
        result.add(Int64(body.ReadExpr(expr).kind))
        expr = body.ReadLink(expr).next
    }
    return result.toArray()
}

func LoweringRoundTrip(wire: ChirArenaWirePackage): ChirArenaWirePackage {
    return LoweringDecode(ChirArenaSerializer.Serialize(wire))
}

private func LoweringDecode(data: DetachedBuffer): ChirArenaWirePackage {
    try {
        return ChirArenaDeserializer.Deserialize(Array<UInt8>(data.size, { i =>
            unsafe { data.GetBufferPointer().read(i) }
        }))
    } finally {
        data.close()
    }
}

func LoweringFunctionNamed(wire: ChirArenaWirePackage, name: String): ChirFuncArena {
    for (body in wire.functions) {
        if (ArenaSymbolName(wire.types, wire.types.ReadFunction(body.FunctionId()).name) == name) { return body }
    }
    throw IllegalArgumentException("missing CHIR function " + name)
}

private func LoweringSuccessor(body: ChirBodyReader, block: BlockId, index: UInt32): BlockId {
    let term = body.ReadBlock(block).lastExpr
    return body.ReadValue(body.Operand(term, body.FirstSuccessor(term) + index)).meta
}

@Test
public class ArenaLoweringTest {
    private func MemberPathFixture(): (LoweringFixture, ArrayList<OptFn>) {
        let f = LoweringFixture()
        let base = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Parent")
        let baseType = f.c.GetClassTy(base, [])
        f.b.SetNominalType(base, baseType)
        f.b.Field(base, "field", f.c.GetInt64Ty())
        let child = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Child")
        let childType = f.c.GetClassTy(child, [])
        f.b.SetNominalType(child, childType)
        f.Parent(child, baseType, superClass: true)
        f.b.Field(child, "field", f.c.GetInt64Ty())
        let t = f.c.InternGenericType("T", "T")
        let holder = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "Holder")
        f.DefAttr(holder, Attribute.GENERIC)
        f.Generic(holder, t)
        f.b.SetNominalType(holder, f.c.GetStructTy(holder, [t]))
        f.b.Field(holder, "member", t)
        let concrete = f.c.GetStructTy(holder, [childType])
        let ref = f.c.GetRefTy(concrete)
        let names = ["member", "field"]
        let funcs = ArrayList<OptFn>()
        for (i in 0..16) {
            let (fn, block) = f.Define("memberPath${i}", parameters: [concrete, ref])
            let (value, address) = (fn.Param(0), fn.Param(1))
            let field = block.emit.CreateFieldByName(f.c.GetInt64Ty(), value, names, block.id)
            block.emit.CreateGetElementByName(f.c.GetRefTy(f.c.GetInt64Ty()), address, names, block.id)
            block.emit.CreateStoreElementByName(field, address, names, block.id)
            f.Exit(block)
            funcs.add(fn)
        }
        return (f, funcs)
    }

    @TestCase
    public func memberPathsResolveAcrossWorkerCounts(): Unit {
        let (f, funcs) = MemberPathFixture()
        let one = f.Finish()
        let eight = MemberPathFixture()[0].Finish()
        ArenaUpdateMemberVarPath().RunOnPackage(one)
        ArenaUpdateMemberVarPath().RunOnPackage(eight, jobs: 8)
        for (fn in funcs) {
            let a = LoweringBody(one, fn).Freeze(verify: true)
            let b = LoweringBody(eight, fn).Freeze(verify: true)
            @Assert(LoweringKinds(a, LoweringEntry(a)), [ExprKindIndex(ExprKind.FIELD), ExprKindIndex(ExprKind.GET_ELEMENT_REF), ExprKindIndex(ExprKind.STORE_ELEMENT_REF), ExprKindIndex(ExprKind.EXIT)])
            @Assert(LoweringKinds(b, LoweringEntry(b)), [ExprKindIndex(ExprKind.FIELD), ExprKindIndex(ExprKind.GET_ELEMENT_REF), ExprKindIndex(ExprKind.STORE_ELEMENT_REF), ExprKindIndex(ExprKind.EXIT)])
            var left = a.ReadBlock(LoweringEntry(a)).firstExpr
            var right = b.ReadBlock(LoweringEntry(b)).firstExpr
            for (_ in 0..3) {
                @Expect(ArenaExprWords(a, left), [0u64, 1u64])
                @Expect(ArenaExprWords(a, left), ArenaExprWords(b, right))
                @Expect(left, right)
                @Expect(a.ReadExpr(left).result, b.ReadExpr(right).result)
                left = a.ReadLink(left).next
                right = b.ReadLink(right).next
            }
        }
    }

    @TestCase
    public func memberPathsAfterCR01RoundTripResolveGenericNestedFieldsAcrossWorkers(): Unit {
        let (f, funcs) = MemberPathFixture()
        let original = f.Finish()
        let wire = original.ToWirePackage()
        let decodedOne = LoweringRoundTrip(wire)
        let decodedEight = LoweringRoundTrip(wire)
        let one = ChirArenaPackage.BuildFromWirePackage(decodedOne)
        let eight = ChirArenaPackage.BuildFromWirePackage(decodedEight)
        ArenaUpdateMemberVarPath().RunOnPackage(original)
        ArenaUpdateMemberVarPath().RunOnPackage(one)
        ArenaUpdateMemberVarPath().RunOnPackage(eight, jobs: 8)
        for (fn in funcs) {
            let expected = LoweringBody(original, fn).Freeze(verify: true)
            let name = ArenaSymbolName(f.c, f.c.ReadFunction(fn.id).name)
            let left = LoweringFunctionNamed(decodedOne, name).Freeze(verify: true)
            let right = LoweringFunctionNamed(decodedEight, name).Freeze(verify: true)
            @Expect(LoweringKinds(left, LoweringEntry(left)), LoweringKinds(expected, LoweringEntry(expected)))
            @Expect(LoweringKinds(right, LoweringEntry(right)), LoweringKinds(expected, LoweringEntry(expected)))
            var a = left.ReadBlock(LoweringEntry(left)).firstExpr
            var b = right.ReadBlock(LoweringEntry(right)).firstExpr
            for (_ in 0..3) {
                @Expect(ArenaExprWords(left, a), [0u64, 1u64])
                @Expect(ArenaExprWords(right, b), ArenaExprWords(left, a))
                @Expect(a, b)
                @Expect(left.ReadExpr(a).result, right.ReadExpr(b).result)
                a = left.ReadLink(a).next
                b = right.ReadLink(b).next
            }
        }
    }

    @TestCase
    public func flattenRangesAndIteratorsPreserveLoopControlFlow(): Unit {
        let f = LoweringFixture()
        let funcs = ArrayList<OptFn>()
        for (kind in [ExprKind.FORIN_RANGE, ExprKind.FORIN_ITER, ExprKind.FORIN_CLOSED_RANGE]) {
            let (fn, block) = f.Define(ExprKindName(kind), parameters: [
                f.c.GetRefTy(f.c.GetInt64Ty()), f.c.GetRefTy(f.c.GetBoolTy())
            ])
            let induction = fn.Param(0)
            let cond = fn.Param(1)
            let groups = Array<OptGroup>(3, { _ => fn.Group() })
            let ids = groups.map({ g => g.id })
            let ty = f.c.GetUnitTy()
            let emit = block.emit
            match (kind) {
                case ExprKind.FORIN_RANGE => emit.CreateForInRange(ty, induction, cond, ids, block.id)
                case ExprKind.FORIN_ITER => emit.CreateForInIter(ty, induction, cond, ids, block.id)
                case _ => emit.CreateForInClosedRange(ty, induction, cond, ids, block.id)
            }
            for (i in 0..groups.size) {
                let entry = groups[i].Block()
                f.Number(entry, i)
                f.Exit(entry)
            }
            f.Number(block, 42)
            f.Exit(block)
            funcs.add(fn)
        }
        let arena = f.Finish()
        let parts = ArrayList<Array<BlockId>>()
        for (fn in funcs) {
            let body = LoweringBody(arena, fn)
            let loop = body.ReadBlock(LoweringEntry(body)).firstExpr
            let groups = body.OwnedGroups(loop)
            parts.add(Array<BlockId>(3, { i => body.ReadGroup(body.IdAt(groups, UInt32(i))).entry }))
        }
        ArenaFlatForIn().RunOnPackage(arena, jobs: 3)
        for (i in 0..funcs.size) {
            let reader = LoweringBody(arena, funcs[i]).Freeze(verify: true)
            let body = parts[i][0]
            let latch = parts[i][1]
            let cond = parts[i][2]
            let entry = LoweringEntry(reader)
            let first = [cond, latch, body][i]
            @Expect(LoweringSuccessor(reader, entry, 0), first)
            let test = LoweringSuccessor(reader, cond, 0)
            @Expect(LoweringKinds(reader, test), [ExprKindIndex(ExprKind.LOAD), ExprKindIndex(ExprKind.BRANCH)])
            @Expect(LoweringSuccessor(reader, test, 0), if (i == 2) { latch } else { body })
            let done = LoweringSuccessor(reader, test, 1)
            @Expect(LoweringKinds(reader, done), [ExprKindIndex(ExprKind.CONSTANT), ExprKindIndex(ExprKind.EXIT)])
            @Expect(LoweringSuccessor(reader, latch, 0), if (i == 2) { body } else { cond })
            @Expect(LoweringSuccessor(reader, body, 0), if (i == 2) { cond } else { latch })
            if (i == 1) {
                // Drive the flattened graph with a finite iterator, bounding a broken back edge.
                for (count in [0, 1, 3]) {
                    var fetches = 0
                    let visits = ArrayList<Int64>()
                    var pc = entry
                    for (_ in 0..(4 * count + 4) where pc != done) {
                        if (pc == latch) { fetches++ }
                        if (pc == body) { visits.add(fetches) }
                        let edge = if (pc == test && fetches > count) { 1u32 } else { 0u32 }
                        pc = LoweringSuccessor(reader, pc, edge)
                    }
                    @Expect(pc, done)
                    @Expect(fetches, count + 1)
                    @Expect(visits.toArray(), Array<Int64>(count, { n => n + 1 }))
                }
            }
        }
    }

    @TestCase
    public func constructorExclaveExitMarksInitialized(): Unit {
        let f = LoweringFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Resource")
        let ty = f.c.GetClassTy(def, [])
        f.b.SetNominalType(def, ty)
        let receiver = f.c.GetRefTy(ty)
        let (ctor, entry) = f.Define("construct", parameters: [receiver], result: receiver)
        ctor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        f.Method(def, ctor)
        let slot = entry.Allocate(f.c.GetRefTy(receiver), receiver)
        entry.group.ReturnSlot(slot)
        entry.Store(ctor.Param(0), slot)
        let group = ctor.Group()
        entry.emit.CreateExclave(group.id, entry.id)
        let nested = group.Block()
        f.Exit(nested)
        let (finalizer, cleanup) = f.Define("finalize", parameters: [receiver])
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        f.Method(def, finalizer)
        f.Exit(cleanup)
        let arena = f.Finish()
        ArenaMarkClassHasInited().RunOnPackage(arena)
        let constructed = LoweringBody(arena, ctor).Freeze(verify: true)
        @Expect(LoweringKinds(constructed, nested.id).contains(ExprKindIndex(ExprKind.STORE_ELEMENT_BY_NAME)))
    }

    @TestCase
    public func hasInitedGuardsConstructorsAndFinalizers(): Unit {
        let f = LoweringFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Resource")
        let ty = f.c.GetClassTy(def, [])
        f.b.SetNominalType(def, ty)
        let receiver = f.c.GetRefTy(ty)
        let (ctor, entry) = f.Define("construct", parameters: [receiver], result: receiver)
        ctor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        f.Method(def, ctor)
        let (delegate, inner) = f.Define("delegate", parameters: [receiver], result: receiver)
        delegate.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        f.Method(def, delegate)
        let innerSlot = inner.Allocate(f.c.GetRefTy(receiver), receiver)
        inner.group.ReturnSlot(innerSlot)
        inner.Store(delegate.Param(0), innerSlot)
        f.Exit(inner)
        entry.Apply(receiver, delegate, args: [ctor.Param(0)])
        let slot = entry.Allocate(f.c.GetRefTy(receiver), receiver)
        entry.group.ReturnSlot(slot)
        entry.Store(ctor.Param(0), slot)
        f.Exit(entry)
        let (finalizer, cleanup) = f.Define("finalize", parameters: [receiver])
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        f.Method(def, finalizer)
        f.Exit(cleanup)
        let arena = f.Finish()
        ArenaMarkClassHasInited().RunOnPackage(arena, jobs: 2)
        let row = arena.typeArena.ReadDefinition(def)
        @Assert(row.members.len, 1u32)
        let member = arena.typeArena.ReadMember(arena.typeArena.DeclarationIdAt(row.members, 0))
        @Expect(arena.typeArena.ReadString(member.name), HAS_INITED_IDENT)
        let constructed = LoweringBody(arena, ctor).Freeze(verify: true)
        let finalized = LoweringBody(arena, finalizer).Freeze(verify: true)
        let kinds = LoweringKinds(constructed, LoweringEntry(constructed))
        @Expect(kinds.filter({ k => k == ExprKindIndex(ExprKind.STORE_ELEMENT_BY_NAME) }).size, 3)
        @Expect(LoweringKinds(finalized, LoweringEntry(finalized)).contains(ExprKindIndex(ExprKind.GET_ELEMENT_BY_NAME)))
    }

    @TestCase
    public func hasInitedSkipsBodylessConstructorsAndFinalizers(): Unit {
        let f = LoweringFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "BodylessResource")
        let ty = f.c.GetClassTy(def, [])
        f.b.SetNominalType(def, ty)
        let receiver = f.c.GetRefTy(ty)
        let ctorSig = f.c.GetFuncTy([receiver], receiver)
        let emptyCtor = f.b.Declare(ctorSig, "emptyConstruct", srcCodeIdentifier: "emptyConstruct",
            packageName: f.pkg.name)
        emptyCtor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        f.Method(def, emptyCtor)
        let (finalizer, cleanup) = f.Define("bodylessFinalize", parameters: [receiver])
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        f.Method(def, finalizer)
        f.Exit(cleanup)
        let arena = f.Finish()
        let emptyId = emptyCtor.id
        arena.SetBody(emptyId, ChirFuncArena(arena.typeArena, functionId: emptyId))
        @Assert(arena.GetBody(emptyId).getOrThrow().RootGroup(), ARENA_INVALID_ID)
        ArenaMarkClassHasInited().RunOnPackage(arena, jobs: 2)
        @Expect(arena.GetBody(emptyId).getOrThrow().RootGroup(), ARENA_INVALID_ID)
        let finalized = LoweringBody(arena, finalizer).Freeze(verify: true)
        @Expect(LoweringKinds(finalized, LoweringEntry(finalized)).contains(ExprKindIndex(ExprKind.GET_ELEMENT_BY_NAME)))
    }

    @TestCase
    public func noSideEffectWhitelistUsesImportedDeclarations(): Unit {
        let f = LoweringFixture()
        let float = f.c.GetFloat64Ty()
        let signature = f.c.GetFuncTy([float], float)
        let pure = f.b.Declare(signature, "round", srcCodeIdentifier: "round", packageName: "std.math")
        pure.EnableAttr(Attribute.IMPORTED)
        let impure = f.b.Declare(signature, "roundOther", srcCodeIdentifier: "round", packageName: "lowering")
        impure.EnableAttr(Attribute.IMPORTED)
        let arena = f.Finish()
        @Expect(ArenaNoSideEffectMarker().RunOnPackage(arena, jobs: 2), 1)
        let types = arena.typeArena
        @Expect((types.ReadFunction(pure.id).attrBits & ArenaAttr(Attribute.NO_SIDE_EFFECT)) != 0, true)
        @Expect((types.ReadFunction(impure.id).attrBits & ArenaAttr(Attribute.NO_SIDE_EFFECT)) != 0, false)
        @Expect(ArenaNoSideEffectMarker().RunOnPackage(arena, jobs: 2), 0)
    }

    @TestCase
    public func ordinaryBodyStaysFrozenThroughBoxingAndRegionPasses(): Unit {
        let f = LoweringFixture()
        let box = f.c.GetRefTy(f.c.GetBoxTy(f.c.GetInt64Ty()))
        let (fn, entry) = f.Define("ordinary", parameters: [box])
        f.Exit(entry)
        let arena = f.Finish()
        @Assert(ArenaTypeIs(arena.typeArena, ArenaStripRefs(arena.typeArena,
            box), TypeKind.TYPE_BOXTYPE))
        let body = LoweringBody(arena, fn)
        body.Freeze(verify: true)
        let types = arena.typeArena.TypeCount()
        let exit = body.ReadBlock(LoweringEntry(body)).lastExpr
        ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: 2)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = body.SetExprLocation(exit, 0) }))
        ArenaSetMemRegion().RunOnPackage(arena, jobs: 2)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = body.SetExprLocation(exit, 0) }))
        @Expect(arena.typeArena.TypeCount(), types)
        @Expect(ArenaKind(body, exit), ExprKind.EXIT)
    }

    @TestCase
    public func regionPassFlattensAnExclaveWithoutModalTypes(): Unit {
        let f = LoweringFixture()
        let (fn, entry) = f.Define("ordinaryExclave")
        let group = fn.Group()
        entry.emit.CreateExclave(group.id, entry.id)
        let nested = group.Block()
        f.Exit(nested)
        let arena = f.Finish()
        let body = LoweringBody(arena, fn)
        let first = LoweringEntry(body)
        @Assert(ArenaKind(body, body.ReadBlock(first).lastExpr), ExprKind.EXCLAVE)
        ArenaSetMemRegion().RunOnPackage(arena, jobs: 2)
        @Expect(ArenaKind(body, body.ReadBlock(first).lastExpr), ExprKind.GOTO)
        body.Freeze(verify: true)
    }

    @TestCase
    public func recursiveStructFieldBoxesAndUnboxes(): Unit {
        let f = LoweringFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "Recursive")
        let ty = f.c.GetStructTy(def, [])
        f.b.SetNominalType(def, ty)
        f.b.Field(def, "child", ty)
        let (fn, entry) = f.Define("boxRecursive", parameters: [ty, f.c.GetRefTy(ty)])
        let path = [0u64]
        entry.emit.CreateStoreElementRef(fn.Param(0), fn.Param(1), path, entry.id)
        let field = entry.emit.CreateField(ty, fn.Param(0), path, entry.id)
        entry.Debug(f.c.GetUnitTy(), field, "projected")
        f.Exit(entry)
        let arena = f.Finish()
        ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: 2)
        let body = LoweringBody(arena, fn).Freeze(verify: true)
        let rewritten = LoweringKinds(body, LoweringEntry(body))
        @Expect(rewritten.contains(ExprKindIndex(ExprKind.BOX)))
        @Expect(rewritten.contains(ExprKindIndex(ExprKind.UNBOX_TO_VALUE)))
        let defInfo = arena.typeArena.ReadDefinition(def)
        let member = arena.typeArena.ReadMember(arena.typeArena.DeclarationIdAt(defInfo.members, 0))
        @Expect(ArenaTypeIs(arena.typeArena, ArenaStripRefs(arena.typeArena, member.typeId), TypeKind.TYPE_BOXTYPE), true)
    }

    @TestCase
    public func recursiveEnumTupleBoxesPayload(): Unit {
        let f = LoweringFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_ENUM, f.pkg.name, "RecursiveTuple")
        let ty = f.c.GetEnumTy(def, [])
        f.b.SetNominalType(def, ty)
        let payload = [ty]
        f.Constructor(def, "Next", payload)
        let (fn, block) = f.Define("constructRecursiveTuple", parameters: [ty])
        let tag = block.Int(f.c.GetUInt32Ty(), 0)
        block.emit.CreateTuple(ty, [tag, fn.Param(0)], block.id)
        f.Exit(block)
        let arena = f.Finish()
        ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: 8)
        let body = LoweringBody(arena, fn).Freeze(verify: true)
        @Expect(LoweringKinds(body, LoweringEntry(body)), [
            ExprKindIndex(ExprKind.CONSTANT), ExprKindIndex(ExprKind.BOX),
            ExprKindIndex(ExprKind.TUPLE), ExprKindIndex(ExprKind.EXIT)
        ])
    }

    @TestCase
    public func boxRecursionValueTypeHandlesRawArrayElementAccessWithoutCrashing(): Unit {
        let f = LoweringFixture()
        let int = f.c.GetInt64Ty()
        let raw = f.c.GetRawArrayTy(int, 1)
        let va = f.c.GetVArrayTy(int, 2)
        let tuple = f.c.GetTupleTy([int, va])
        let recursive = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "RecursiveArrayItem")
        let item = f.c.GetStructTy(recursive, [])
        f.b.SetNominalType(recursive, item)
        f.b.Field(recursive, "child", item)
        let (fn, entry) = f.Define("arrayElements", parameters: [f.c.GetRefTy(raw), tuple,
            f.c.GetRefTy(f.c.GetRawArrayTy(item, 1)), item])
        let path = [0u64]
        let number = f.Number(entry, 17)
        entry.emit.CreateGetElementRef(f.c.GetRefTy(int), fn.Param(0), path, entry.id)
        entry.emit.CreateStoreElementRef(number, fn.Param(0), path, entry.id)
        entry.emit.CreateField(int, fn.Param(1), [1, 0], entry.id)
        entry.emit.CreateStoreElementRef(fn.Param(3), fn.Param(2), [0, 0], entry.id)
        f.Exit(entry)
        let arena = f.Finish()
        ArenaBoxRecursionValueType().RunOnPackage(arena)
        let body = LoweringBody(arena, fn).Freeze(verify: true)
        @Expect(LoweringKinds(body, LoweringEntry(body)), [
            ExprKindIndex(ExprKind.CONSTANT), ExprKindIndex(ExprKind.GET_ELEMENT_REF), ExprKindIndex(ExprKind.STORE_ELEMENT_REF),
            ExprKindIndex(ExprKind.FIELD), ExprKindIndex(ExprKind.BOX), ExprKindIndex(ExprKind.STORE_ELEMENT_REF),
            ExprKindIndex(ExprKind.EXIT)
        ])
    }

    @TestCase
    public func boxRecursionValueTypeMayHaveBoxHandlesNonBoxedAndGenericBoxedStructs(): Unit {
        let make = { =>
            let f = LoweringFixture()
            let int = f.c.GetInt64Ty()

            // Recursive enum populates boxedDefs so RunOnPackage visits function bodies.
            let tree = f.b.Nominal(CustomDefKind.TYPE_ENUM, f.pkg.name, "Tree")
            let treeTy = f.c.GetEnumTy(tree, [])
            f.b.SetNominalType(tree, treeTy)
            let leafArgs = Array<ChirTypeId>()
            f.Constructor(tree, "Leaf", leafArgs)
            let nodeArgs = [int, treeTy, treeTy]
            f.Constructor(tree, "Node", nodeArgs)

            // Plain non-recursive struct: not in boxedDefs, HasBox must return false without OOB.
            let plain = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "Plain")
            let plainTy = f.c.GetStructTy(plain, [])
            f.b.SetNominalType(plain, plainTy)
            f.b.Field(plain, "value", int)

            // Generic struct instantiated with Ref<Box<Int64>>: defId not in boxedDefs,
            // so MayHaveBox relies on HasBox(types, ty) returning true to unbox FIELD.
            let t = f.c.InternGenericType("T", "T")
            let holder = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "BoxHolder")
            f.DefAttr(holder, Attribute.GENERIC)
            f.Generic(holder, t)
            f.b.SetNominalType(holder, f.c.GetStructTy(holder, [t]))
            f.b.Field(holder, "item", t)
            let boxedHolderTy = f.c.GetStructTy(holder, [f.c.GetRefTy(f.c.GetBoxTy(int))])

            let funcs = ArrayList<OptFn>()
            for (i in 0..8) {
                let (fn, entry) = f.Define("readFields_${i}", parameters: [plainTy, boxedHolderTy])
                let plainField = entry.emit.CreateField(int, fn.Param(0), [0], entry.id)
                let boxedField = entry.emit.CreateField(int, fn.Param(1), [0], entry.id)
                entry.Debug(f.c.GetUnitTy(), plainField, "plain")
                entry.Debug(f.c.GetUnitTy(), boxedField, "boxed")
                f.Exit(entry)
                funcs.add(fn)
            }

            (f.Finish(), funcs)
        }
        let (one, funcs) = make()
        let (eight, _) = make()
        ArenaBoxRecursionValueType().RunOnPackage(one, jobs: 1)
        ArenaBoxRecursionValueType().RunOnPackage(eight, jobs: 8)
        let expected = [
            ExprKindIndex(ExprKind.FIELD),
            ExprKindIndex(ExprKind.FIELD),
            ExprKindIndex(ExprKind.UNBOX_TO_VALUE),
            ExprKindIndex(ExprKind.DEBUGEXPR),
            ExprKindIndex(ExprKind.DEBUGEXPR),
            ExprKindIndex(ExprKind.EXIT)
        ]
        for (fn in funcs) {
            let a = LoweringBody(one, fn).Freeze(verify: true)
            let b = LoweringBody(eight, fn).Freeze(verify: true)
            @Expect(LoweringKinds(a, LoweringEntry(a)), expected)
            @Expect(LoweringKinds(b, LoweringEntry(b)), expected)
        }
    }

    @TestCase
    public func modalCallsOpenAndCloseRegions(): Unit {
        let f = LoweringFixture()
        let cls = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "RegionClass")
        let ty = f.c.GetClassTy(cls, [])
        f.b.SetNominalType(cls, ty)
        let local = f.c.GetRefTy(f.c.WithModal(ty, 2))
        let target = f.b.Declare(f.c.GetFuncTy([local], f.c.GetUnitTy()), "localTarget")
        target.EnableAttr(Attribute.IMPORTED)
        let (fn, block) = f.Define("regionCaller", parameters: [local])
        block.Apply(f.c.GetUnitTy(), target, args: [fn.Param(0)])
        f.Exit(block)
        let arena = f.Finish()
        ArenaSetMemRegion().RunOnPackage(arena)
        let a = LoweringBody(arena, fn).Freeze(verify: true)
        @Expect(LoweringKinds(a, LoweringEntry(a)), [ExprKindIndex(ExprKind.START_REGION), ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.END_REGION), ExprKindIndex(ExprKind.EXIT)])
        @Expect(ArenaExprKind(a.ReadExpr(a.ReadBlock(LoweringEntry(a)).firstExpr).kind), ExprKind.START_REGION)
    }
}
