package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, BCHIRDefinition, BCHIRPushOpWithName, BCHIRSClassInfo}
import cjcj::chir.ser.{ArenaTestWireBytes, ChirArenaDeserializer, ChirArenaSerializer}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagCategory
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::basic.Linkage as BasicLinkage
import cjcj::flatbuffers.DetachedBuffer
import cjcj::option.GlobalOptions
import cjcj::utils.{CFFI_FUNC_SUFFIX, HAS_INITED_IDENT, OverflowStrategy}

private class Phase5BFixture {
    let b: OptIR
    let c: ChirTypeArena
    let pkg: ChirArenaPackage

    init(packageName!: String = "phase5b") {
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

private func Phase5BBody(pkg: ChirArenaPackage, fn: OptFn): ChirFuncArena {
    return pkg.GetBody(fn.id).getOrThrow()
}

private func Phase5BEntry(body: ChirBodyReader): BlockId {
    return body.ReadGroup(body.RootGroup()).entry
}

private func Phase5BKinds(body: ChirBodyReader, block: BlockId): Array<Int64> {
    let result = ArrayList<Int64>()
    var expr = body.ReadBlock(block).firstExpr
    while (expr != ARENA_INVALID_ID) {
        result.add(Int64(body.ReadExpr(expr).kind))
        expr = body.ReadLink(expr).next
    }
    return result.toArray()
}

private func Phase5BRoundTrip(wire: ChirArenaWirePackage): ChirArenaWirePackage {
    return Phase5BDecode(ChirArenaSerializer.Serialize(wire))
}

private func Phase5BDecode(data: DetachedBuffer): ChirArenaWirePackage {
    try {
        return ChirArenaDeserializer.Deserialize(Array<UInt8>(data.size, { i =>
            unsafe { data.GetBufferPointer().read(i) }
        }))
    } finally {
        data.close()
    }
}

private func Phase5BFunctionNamed(wire: ChirArenaWirePackage, name: String): ChirFuncArena {
    for (body in wire.functions) {
        if (ArenaSymbolName(wire.types, wire.types.ReadFunction(body.FunctionId()).name) == name) { return body }
    }
    throw IllegalArgumentException("missing CHIR function " + name)
}

private func Phase5BSuccessor(body: ChirBodyReader, block: BlockId, index: UInt32): BlockId {
    let term = body.ReadBlock(block).lastExpr
    return body.ReadValue(body.Operand(term, body.FirstSuccessor(term) + index)).meta
}

@Test
public class ArenaPhase5BTest {
    private func MemberPathFixture(): (Phase5BFixture, ArrayList<OptFn>) {
        let f = Phase5BFixture()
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
            let a = Phase5BBody(one, fn).Freeze(verify: true)
            let b = Phase5BBody(eight, fn).Freeze(verify: true)
            @Assert(Phase5BKinds(a, Phase5BEntry(a)), [ExprKindIndex(ExprKind.FIELD), ExprKindIndex(ExprKind.GET_ELEMENT_REF), ExprKindIndex(ExprKind.STORE_ELEMENT_REF), ExprKindIndex(ExprKind.EXIT)])
            @Assert(Phase5BKinds(b, Phase5BEntry(b)), [ExprKindIndex(ExprKind.FIELD), ExprKindIndex(ExprKind.GET_ELEMENT_REF), ExprKindIndex(ExprKind.STORE_ELEMENT_REF), ExprKindIndex(ExprKind.EXIT)])
            var left = a.ReadBlock(Phase5BEntry(a)).firstExpr
            var right = b.ReadBlock(Phase5BEntry(b)).firstExpr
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
        let decodedOne = Phase5BRoundTrip(wire)
        let decodedEight = Phase5BRoundTrip(wire)
        let one = ChirArenaPackage.BuildFromWirePackage(decodedOne)
        let eight = ChirArenaPackage.BuildFromWirePackage(decodedEight)
        ArenaUpdateMemberVarPath().RunOnPackage(original)
        ArenaUpdateMemberVarPath().RunOnPackage(one)
        ArenaUpdateMemberVarPath().RunOnPackage(eight, jobs: 8)
        for (fn in funcs) {
            let expected = Phase5BBody(original, fn).Freeze(verify: true)
            let name = ArenaSymbolName(f.c, f.c.ReadFunction(fn.id).name)
            let left = Phase5BFunctionNamed(decodedOne, name).Freeze(verify: true)
            let right = Phase5BFunctionNamed(decodedEight, name).Freeze(verify: true)
            @Expect(Phase5BKinds(left, Phase5BEntry(left)), Phase5BKinds(expected, Phase5BEntry(expected)))
            @Expect(Phase5BKinds(right, Phase5BEntry(right)), Phase5BKinds(expected, Phase5BEntry(expected)))
            var a = left.ReadBlock(Phase5BEntry(left)).firstExpr
            var b = right.ReadBlock(Phase5BEntry(right)).firstExpr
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
        let f = Phase5BFixture()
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
            let body = Phase5BBody(arena, fn)
            let loop = body.ReadBlock(Phase5BEntry(body)).firstExpr
            let groups = body.OwnedGroups(loop)
            parts.add(Array<BlockId>(3, { i => body.ReadGroup(body.IdAt(groups, UInt32(i))).entry }))
        }
        ArenaFlatForIn().RunOnPackage(arena, jobs: 3)
        for (i in 0..funcs.size) {
            let reader = Phase5BBody(arena, funcs[i]).Freeze(verify: true)
            let body = parts[i][0]
            let latch = parts[i][1]
            let cond = parts[i][2]
            let entry = Phase5BEntry(reader)
            let first = [cond, latch, body][i]
            @Expect(Phase5BSuccessor(reader, entry, 0), first)
            let test = Phase5BSuccessor(reader, cond, 0)
            @Expect(Phase5BKinds(reader, test), [ExprKindIndex(ExprKind.LOAD), ExprKindIndex(ExprKind.BRANCH)])
            @Expect(Phase5BSuccessor(reader, test, 0), if (i == 2) { latch } else { body })
            let done = Phase5BSuccessor(reader, test, 1)
            @Expect(Phase5BKinds(reader, done), [ExprKindIndex(ExprKind.CONSTANT), ExprKindIndex(ExprKind.EXIT)])
            @Expect(Phase5BSuccessor(reader, latch, 0), if (i == 2) { body } else { cond })
            @Expect(Phase5BSuccessor(reader, body, 0), if (i == 2) { cond } else { latch })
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
                        pc = Phase5BSuccessor(reader, pc, edge)
                    }
                    @Expect(pc, done)
                    @Expect(fetches, count + 1)
                    @Expect(visits.toArray(), Array<Int64>(count, { n => n + 1 }))
                }
            }
        }
    }

    @TestCase
    public func hasInitedGuardsConstructorsAndFinalizers(): Unit {
        let f = Phase5BFixture()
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
        let constructed = Phase5BBody(arena, ctor).Freeze(verify: true)
        let finalized = Phase5BBody(arena, finalizer).Freeze(verify: true)
        let kinds = Phase5BKinds(constructed, Phase5BEntry(constructed))
        @Expect(kinds.filter({ k => k == ExprKindIndex(ExprKind.STORE_ELEMENT_BY_NAME) }).size, 3)
        @Expect(Phase5BKinds(finalized, Phase5BEntry(finalized)).contains(ExprKindIndex(ExprKind.GET_ELEMENT_BY_NAME)))
    }

    @TestCase
    public func hasInitedSkipsBodylessConstructorsAndFinalizers(): Unit {
        let f = Phase5BFixture()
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
        let finalized = Phase5BBody(arena, finalizer).Freeze(verify: true)
        @Expect(Phase5BKinds(finalized, Phase5BEntry(finalized)).contains(ExprKindIndex(ExprKind.GET_ELEMENT_BY_NAME)))
    }

    @TestCase
    public func noSideEffectWhitelistUsesImportedDeclarations(): Unit {
        let f = Phase5BFixture()
        let float = f.c.GetFloat64Ty()
        let signature = f.c.GetFuncTy([float], float)
        let pure = f.b.Declare(signature, "round", srcCodeIdentifier: "round", packageName: "std.math")
        pure.EnableAttr(Attribute.IMPORTED)
        let impure = f.b.Declare(signature, "roundOther", srcCodeIdentifier: "round", packageName: "phase5b")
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
        let f = Phase5BFixture()
        let box = f.c.GetRefTy(f.c.GetBoxTy(f.c.GetInt64Ty()))
        let (fn, entry) = f.Define("ordinary", parameters: [box])
        f.Exit(entry)
        let arena = f.Finish()
        @Assert(ArenaTypeIs(arena.typeArena, ArenaStripRefs(arena.typeArena,
            box), TypeKind.TYPE_BOXTYPE))
        let body = Phase5BBody(arena, fn)
        body.Freeze(verify: true)
        let types = arena.typeArena.TypeCount()
        let exit = body.ReadBlock(Phase5BEntry(body)).lastExpr
        ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: 2)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = body.SetExprLocation(exit, 0) }))
        ArenaSetMemRegion().RunOnPackage(arena, jobs: 2)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = body.SetExprLocation(exit, 0) }))
        @Expect(arena.typeArena.TypeCount(), types)
        @Expect(ArenaKind(body, exit), ExprKind.EXIT)
    }

    @TestCase
    public func regionPassFlattensAnExclaveWithoutModalTypes(): Unit {
        let f = Phase5BFixture()
        let (fn, entry) = f.Define("ordinaryExclave")
        let group = fn.Group()
        entry.emit.CreateExclave(group.id, entry.id)
        let nested = group.Block()
        f.Exit(nested)
        let arena = f.Finish()
        let body = Phase5BBody(arena, fn)
        let first = Phase5BEntry(body)
        @Assert(ArenaKind(body, body.ReadBlock(first).lastExpr), ExprKind.EXCLAVE)
        ArenaSetMemRegion().RunOnPackage(arena, jobs: 2)
        @Expect(ArenaKind(body, body.ReadBlock(first).lastExpr), ExprKind.GOTO)
        body.Freeze(verify: true)
    }

    @TestCase
    public func recursiveStructFieldBoxesAndUnboxes(): Unit {
        let f = Phase5BFixture()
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
        let body = Phase5BBody(arena, fn).Freeze(verify: true)
        let rewritten = Phase5BKinds(body, Phase5BEntry(body))
        @Expect(rewritten.contains(ExprKindIndex(ExprKind.BOX)))
        @Expect(rewritten.contains(ExprKindIndex(ExprKind.UNBOX_TO_VALUE)))
        let defInfo = arena.typeArena.ReadDefinition(def)
        let member = arena.typeArena.ReadMember(arena.typeArena.DeclarationIdAt(defInfo.members, 0))
        @Expect(ArenaTypeIs(arena.typeArena, ArenaStripRefs(arena.typeArena, member.typeId), TypeKind.TYPE_BOXTYPE), true)
    }

    @TestCase
    public func wave5dRecursiveEnumTupleBoxesPayload(): Unit {
        let f = Phase5BFixture()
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
        let body = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), [
            ExprKindIndex(ExprKind.CONSTANT), ExprKindIndex(ExprKind.BOX),
            ExprKindIndex(ExprKind.TUPLE), ExprKindIndex(ExprKind.EXIT)
        ])
    }

    @TestCase
    public func boxRecursionValueTypeHandlesRawArrayElementAccessWithoutCrashing(): Unit {
        let f = Phase5BFixture()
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
        let body = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), [
            ExprKindIndex(ExprKind.CONSTANT), ExprKindIndex(ExprKind.GET_ELEMENT_REF), ExprKindIndex(ExprKind.STORE_ELEMENT_REF),
            ExprKindIndex(ExprKind.FIELD), ExprKindIndex(ExprKind.BOX), ExprKindIndex(ExprKind.STORE_ELEMENT_REF),
            ExprKindIndex(ExprKind.EXIT)
        ])
    }

    @TestCase
    public func boxRecursionValueTypeMayHaveBoxHandlesNonBoxedAndGenericBoxedStructs(): Unit {
        let make = { =>
            let f = Phase5BFixture()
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
            let a = Phase5BBody(one, fn).Freeze(verify: true)
            let b = Phase5BBody(eight, fn).Freeze(verify: true)
            @Expect(Phase5BKinds(a, Phase5BEntry(a)), expected)
            @Expect(Phase5BKinds(b, Phase5BEntry(b)), expected)
        }
    }

    @TestCase
    public func modalCallsOpenAndCloseRegions(): Unit {
        let f = Phase5BFixture()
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
        let a = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(a, Phase5BEntry(a)), [ExprKindIndex(ExprKind.START_REGION), ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.END_REGION), ExprKindIndex(ExprKind.EXIT)])
        @Expect(ArenaExprKind(a.ReadExpr(a.ReadBlock(Phase5BEntry(a)).firstExpr).kind), ExprKind.START_REGION)
    }

    @TestCase
    public func vtableUpdateResolvesVirtualOffset(): Unit {
        let f = Phase5BFixture()
        let cls = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Dispatch")
        let ty = f.c.GetClassTy(cls, [])
        f.b.SetNominalType(cls, ty)
        f.DefAttr(cls, Attribute.VIRTUAL)
        let ref = f.c.GetRefTy(ty)
        let (method, entry) = f.Define("target", parameters: [ref])
        f.Exit(entry)
        method.EnableAttr(Attribute.VIRTUAL)
        method.EnableAttr(Attribute.PUBLIC)
        f.Method(cls, method)
        let (host, block) = f.Define("callVirtual", parameters: [ref])
        block.emit.CreateInvoke(f.c.GetUnitTy(), ArenaInvokeContext(host.Ref(method), host.Param(0),
            ArenaCallContext(thisType: Some(ref))), block.id)
        f.Exit(block)
        let arena = f.Finish()
        let pass = ArenaVTable(arena)
        pass.CreateDeclarationTables(arena.definitions, 8)
        pass.UpdateFuncCall()
        let body = Phase5BBody(arena, host).Freeze(verify: true)
        let expr = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let payload = ArenaExprWords(body, expr)
        @Expect(payload[3], 1u64)
        @Expect(payload[4], 0u64)
    }

    private func GenericVTableInterface(f: Phase5BFixture, name: String): (ChirTypeId, ChirTypeId) {
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, name, source: name, isClass: false)
        let param = f.c.InternGenericType(name + "_T", "T")
        f.Generic(def, param)
        f.DefAttr(def, Attribute.GENERIC)
        let ty = f.c.GetClassTy(def, [param])
        f.b.SetNominalType(def, ty)
        (ty, param)
    }

    @TestCase
    func vtableAncestorCacheReusesInstantiationsWithinTheirTypeScope(): Unit {
        let f = Phase5BFixture()
        let types = f.c
        let (parent, _) = GenericVTableInterface(f, "CacheParent")
        let (child, param) = GenericVTableInterface(f, "CacheChild")
        let parentDef = types.ReadType(parent).defId
        let childDef = types.ReadType(child).defId
        let declaredParent = types.GetClassTy(parentDef, [param])
        f.Parent(childDef, declaredParent)
        let int = types.GetInt64Ty()
        let bool = types.GetBoolTy()
        let otherArg = types.GetInt32Ty()
        let childInt = types.GetClassTy(childDef, [int])
        let childBool = types.GetClassTy(childDef, [bool])
        let modalChildInt = types.WithModal(childInt, 1)
        let parentInt = types.GetClassTy(parentDef, [int])
        let parentBool = types.GetClassTy(parentDef, [bool])
        let hierarchy = ArenaTypeHierarchy(types, pkg: f.pkg)
        let lookup = { ty: ChirTypeId => VTableInstantiatedAncestors(types, hierarchy, ty) }
        let stable = ArrayList<ArrayList<ChirTypeId>>()
        let provisionalIds = ArrayList<ChirTypeId>()

        types.RunTypeWorkers(4, 1, { i, _ =>
            if (i == 0) {
                let ancestors = lookup(childInt)
                @Expect(ancestors.toArray(), [parentInt])
                @Expect(refEq(ancestors, lookup(childInt)))
                @Expect(lookup(childBool).toArray(), [parentBool])
                @Expect(lookup(modalChildInt).toArray(), [declaredParent])
                stable.add(ancestors)
            } else if (i == 1) {
                @Expect(refEq(stable[0], lookup(childInt)))
            } else if (i == 2) {
                let provisional = types.WithModal(childInt, 2)
                @Expect(ArenaIsProvisionalId(provisional))
                @Expect(lookup(provisional).toArray(), [declaredParent])
                provisionalIds.add(provisional)
            } else {
                let other = types.GetClassTy(childDef, [otherArg])
                @Assert(other, provisionalIds[0])
                @Expect(lookup(other).toArray(), [types.GetClassTy(parentDef, [otherArg])])
            }
        }, { _, _ => () })
    }

    private func VTableTestMethod(f: Phase5BFixture, owner: ChirTypeId, name: String, symbol: String, param: ChirTypeId,
        modal!: ModalInfo = ModalInfo(), abstractMethod!: Bool = false): OptFn {
        let receiver = f.c.GetRefTy(f.c.WithModal(owner, UInt8(modal.HashIndex())))
        let sig = f.c.GetFuncTy([receiver, param], f.c.GetBoolTy())
        let method = f.b.Declare(sig, symbol, srcCodeIdentifier: name)
        method.EnableAttr(Attribute.PUBLIC)
        if (abstractMethod) { method.EnableAttr(Attribute.ABSTRACT) }
        f.Method(f.c.ReadType(owner).defId, method)
        method
    }

    private func VTableImplementations(types: ChirTypeArena, owner: ChirTypeId, parent: ChirTypeId): Array<FuncId> {
        VTableImplementations(types, types.ReadDefinition(types.ReadType(owner).defId), parent)
    }

    private func VTableImplementations(types: ChirTypeArena, def: DefSlot, parent: ChirTypeId): Array<FuncId> {
        for (i in 0..def.vtables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, i))
            if (table.parent == parent) {
                return Array<FuncId>(Int64(table.methods.len), { j =>
                    types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, UInt32(j))).implementation
                })
            }
        }
        []
    }

    @TestCase
    public func vtableValueAbiChecksNominalIdentityArraySizeAndFunctionFlags(): Unit {
        let types = ChirTypeArena()
        let int = types.GetInt64Ty()
        let left = types.GetStructTy(0, [int])
        let right = types.GetStructTy(1, [int])
        @Expect(!VTableAbiMatch(types, left, right, false))
        @Expect(!VTableAbiMatch(types, types.GetEnumTy(2, []), types.GetEnumTy(3, []), true))
        @Expect(!VTableAbiMatch(types, types.GetTupleTy([types.GetVArrayTy(int, 2)]),
            types.GetTupleTy([types.GetVArrayTy(int, 8)]), true))
        @Expect(!VTableAbiMatch(types, types.GetFuncTy([int], int, isCFunc: true),
            types.GetFuncTy([int], int, isCFunc: true, hasVarArg: true), false))
        @Expect(VTableAbiMatch(types, types.GetRefTy(left), types.GetRefTy(right), false))
    }

    private func SiblingExtension(f: Phase5BFixture, owner: DefId, name: String, bounds: Array<ChirTypeId>,
        parent: ChirTypeId): DefId {
        let param = f.c.InternGenericType(name + "_T", "T")
        if (!bounds.isEmpty()) { f.c.SetGenericBounds(param, bounds) }
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, name)
        f.DefAttr(ext, Attribute.GENERIC)
        f.Generic(ext, param)
        f.b.SetNominalType(ext, f.c.GetClassTy(owner, [param]))
        f.Parent(ext, parent)
        ext
    }

    private func SiblingMethod(f: Phase5BFixture, owner: DefId, name: String, symbol: String,
        abstractMethod!: Bool = false): FuncId {
        let receiver = f.c.GetRefTy(f.c.ReadDefinition(owner).typeId)
        let method = f.b.Declare(f.c.GetFuncTy([receiver], f.c.GetInt64Ty()), symbol, srcCodeIdentifier: name)
        method.EnableAttr(Attribute.PUBLIC)
        if (abstractMethod) { method.EnableAttr(Attribute.ABSTRACT) }
        f.Method(owner, method)
        method.id
    }

    private func GenericBox(f: Phase5BFixture, name: String): DefId {
        let owner = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, name)
        let param = f.c.InternGenericType(name + "_T", "T")
        f.DefAttr(owner, Attribute.GENERIC)
        f.Generic(owner, param)
        f.b.SetNominalType(owner, f.c.GetClassTy(owner, [param]))
        owner
    }

    @TestCase
    public func multiBoundExtensionInheritsSiblingImplementationFromEitherBound(): Unit {
        let f = Phase5BFixture()
        let a = InterfaceType(f, "A", f.pkg.name)
        let b = InterfaceType(f, "B", f.pkg.name)
        let foo = InterfaceType(f, "HasFoo", f.pkg.name)
        let bar = InterfaceType(f, "HasBar", f.pkg.name)
        f.Parent(f.c.ReadType(bar).defId, foo)
        SiblingMethod(f, f.c.ReadType(foo).defId, "foo", "abstractFoo", abstractMethod: true)
        SiblingMethod(f, f.c.ReadType(bar).defId, "bar", "abstractBar", abstractMethod: true)
        let box = GenericBox(f, "Box")
        let sibling = SiblingExtension(f, box, "BoxFoo", [a], foo)
        let implementation = SiblingMethod(f, sibling, "foo", "boxFoo")
        let ext = SiblingExtension(f, box, "BoxBar", [a, b], bar)
        let own = SiblingMethod(f, ext, "bar", "boxBar")
        let pkg = f.Finish()
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let def = f.c.ReadDefinition(ext)
        @Expect(VTableImplementations(f.c, def, foo), [implementation])
        @Expect(VTableImplementations(f.c, def, bar), [own])
        @Expect(ArenaIsSubtype(f.c, f.c.TypeArgument(def.extendedType, 0), b))
    }

    @TestCase
    public func unboundedExtensionKeepsDefaultInsteadOfConstrainedSiblingOverride(): Unit {
        let f = Phase5BFixture()
        let special = InterfaceType(f, "Special", f.pkg.name)
        let base = InterfaceType(f, "Base", f.pkg.name)
        let sub = InterfaceType(f, "Sub", f.pkg.name)
        f.Parent(f.c.ReadType(sub).defId, base)
        let fallback = SiblingMethod(f, f.c.ReadType(base).defId, "pick", "defaultPick")
        let wrap = GenericBox(f, "Wrap")
        let sibling = SiblingExtension(f, wrap, "WrapBase", [special], base)
        SiblingMethod(f, sibling, "pick", "specialPick")
        let ext = SiblingExtension(f, wrap, "WrapSub", [], sub)
        let pkg = f.Finish()
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        @Expect(VTableImplementations(f.c, f.c.ReadDefinition(ext), base), [fallback])
    }

    @TestCase
    public func modalGenericOperatorsReuseEqualAndNotEqualSlots(): Unit {
        let f = Phase5BFixture()
        let (equal, equalT) = GenericVTableInterface(f, "Equal")
        let (notEqual, notEqualT) = GenericVTableInterface(f, "NotEqual")
        let (equatable, equatableT) = GenericVTableInterface(f, "Equatable")
        let (comparable, comparableT) = GenericVTableInterface(f, "Comparable")
        let inheritedEqual = f.c.GetClassTy(f.c.ReadType(equal).defId, [comparableT])
        let inheritedNotEqual = f.c.GetClassTy(f.c.ReadType(notEqual).defId, [equatableT])
        f.Parent(f.c.ReadType(comparable).defId, inheritedEqual)
        f.Parent(f.c.ReadType(equatable).defId, inheritedNotEqual)

        let modes = [ModalInfo(), ModalInfo(CHIRMode.MUST), ModalInfo(CHIRMode.MAYBE)]
        let comparableArgs = modes.map({ mode => f.ModalBinder(comparableT, mode) })
        let equalMethods = ArrayList<OptFn>()
        let equatableMethods = ArrayList<OptFn>()
        for (i in 0..modes.size) {
            let mode = modes[i]
            let suffix = i.toString()
            equalMethods.add(VTableTestMethod(f, equal, "==", "equal" + suffix, f.ModalBinder(equalT, mode),
                modal: mode, abstractMethod: true))
            VTableTestMethod(f, notEqual, "!=", "notEqual" + suffix, f.ModalBinder(notEqualT, mode),
                modal: mode, abstractMethod: true)
            equatableMethods.add(VTableTestMethod(f, equatable, "!=", "equatable" + suffix,
                f.ModalBinder(equatableT, mode), modal: mode))
            VTableTestMethod(f, comparable, "<", "less" + suffix, comparableArgs[i],
                modal: mode, abstractMethod: true)
            VTableTestMethod(f, comparable, ">", "greater" + suffix, comparableArgs[i],
                modal: mode, abstractMethod: true)
        }
        let localT = comparableArgs[2]
        let equalMaybe = VTableTestMethod(f, comparable, "==", "comparableEqual", localT, modal: modes[2])

        let pkg = f.Finish()
        let types = pkg.typeArena
        let local = types.ReadType(localT)
        let plain = types.ReadType(comparableT)
        @Assert(local.binderId != plain.binderId)
        @Assert(local.nameId, plain.nameId)
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)

        @Expect(VTableImplementations(types, comparable, comparable).size, 6)
        @Expect(VTableImplementations(types, comparable, inheritedEqual),
            [equalMethods[0].id, equalMethods[1].id,
                equalMaybe.id])
        @Expect(VTableImplementations(types, equatable, equatable).size, 0)
        @Expect(VTableImplementations(types, equatable, inheritedNotEqual),
            equatableMethods.toArray().map({ method => method.id }))
    }

    @TestCase
    public func nestedModalGenericOverridesKeepDistinctOverloads(): Unit {
        let f = Phase5BFixture()
        let (base, baseT) = GenericVTableInterface(f, "NestedBase")
        let (child, childT) = GenericVTableInterface(f, "NestedChild")
        let inherited = f.c.GetClassTy(f.c.ReadType(base).defId, [childT])
        f.Parent(f.c.ReadType(child).defId, inherited)
        let option = f.b.Nominal(CustomDefKind.TYPE_ENUM, f.pkg.name, "Option")
        let optionT = f.c.InternGenericType("Option_T", "T")
        f.Generic(option, optionT)
        f.b.SetNominalType(option, f.c.GetEnumTy(option, [optionT]))
        let nested = { ty: ChirTypeId =>
            f.c.GetTupleTy([f.c.GetEnumTy(option, [ty]), f.c.GetRawArrayTy(ty, 1),
                f.c.GetFuncTy([ty], f.c.GetBoolTy()), f.c.GetRefTy(ty), f.c.GetBoxTy(ty)])
        }
        let maybe = ModalInfo(CHIRMode.MAYBE)
        let declared = nested(f.ModalBinder(baseT, maybe))
        let local = f.ModalBinder(childT, maybe)
        let other = f.ModalBinder(f.c.InternGenericType("NestedChild_U", "U"), maybe)
        let names = ["same", "must", "plain", "otherName"]
        let params: Array<ChirTypeId> = [nested(local), nested(f.ModalBinder(childT, ModalInfo(CHIRMode.MUST))),
            nested(childT), nested(other)]
        let originals = ArrayList<OptFn>()
        let overrides = ArrayList<OptFn>()
        for (i in 0..names.size) {
            let name = names[i]
            originals.add(VTableTestMethod(f, base, name, "base_" + name, declared, abstractMethod: true))
            overrides.add(VTableTestMethod(f, child, name, "child_" + name, params[i]))
        }

        let pkg = f.Finish()
        let types = pkg.typeArena
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let own = VTableImplementations(types, child, child)
        let inheritedMethods = VTableImplementations(types, child, inherited)
        @Assert(inheritedMethods.size, names.size)
        @Expect(inheritedMethods[0], overrides[0].id)
        @Expect(!own.contains(overrides[0].id))
        for (i in 1..names.size) {
            @Expect(inheritedMethods[i], originals[i].id)
            @Expect(own.contains(overrides[i].id))
        }
    }

    @TestCase
    public func genericOverrideThroughInterfaceExtendKeepsOffsetAndSourceAbi(): Unit {
        let compile = { jobs: Int64 =>
            let f = Phase5BFixture()
            let api = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN3ApiE", source: "Api", isClass: false)
            let t = f.c.InternGenericType("Api_T", "T")
            f.Generic(api, t)
            f.DefAttr(api, Attribute.GENERIC)
            let apiType = f.c.GetClassTy(api, [t])
            f.b.SetNominalType(api, apiType)
            let addAbstract = { owner: DefId, ty: ChirTypeId, name: String =>
                let signature = f.c.GetFuncTy([f.c.GetRefTy(ty)], f.c.GetUnitTy())
                let fn = f.b.Declare(signature, "_CN" + name, srcCodeIdentifier: name)
                fn.EnableAttr(Attribute.ABSTRACT)
                fn.EnableAttr(Attribute.PUBLIC)
                f.Method(owner, fn)
                fn
            }
            let size = addAbstract(api, apiType, "size")
            let u = f.c.InternGenericType("Api_map_U", "U")
            let sig = f.c.GetFuncTy([f.c.GetRefTy(apiType), t, u], t)
            let raw = f.b.Declare(sig, "_CN3Api3mapH", srcCodeIdentifier: "map",
                generics: [u])
            raw.EnableAttr(Attribute.ABSTRACT)
            raw.EnableAttr(Attribute.PUBLIC)
            f.Method(api, raw)

            let marker = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN4MarkE", source: "Mark", isClass: false)
            let markerType = f.c.GetClassTy(marker, [])
            f.b.SetNominalType(marker, markerType)
            let enabled = addAbstract(marker, markerType, "enabled")
            let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "MarkApi")
            f.b.SetNominalType(ext, markerType)
            let int = f.c.GetInt64Ty()
            let concreteApi = f.c.GetClassTy(api, [int])
            f.Parent(ext, concreteApi)
            let child = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN5ChildE")
            let childType = f.c.GetClassTy(child, [])
            f.b.SetNominalType(child, childType)
            f.Parent(child, markerType)
            let v = f.c.InternGenericType("Child_map_V", "V")
            let (impl, block) = f.Define("_CN3mapH", parameters: [f.c.GetRefTy(childType), int, v], result: int)
            f.MethodName(impl, "map")
            var implRow = f.c.ReadFunction(impl.id)
            implRow.genericParams = f.c.StoreDeclarationIds([v])
            f.c.SetFunction(impl.id, implRow)
            impl.EnableAttr(Attribute.PUBLIC)
            f.Method(child, impl)
            f.Exit(block)
            let pkg = f.Finish()
            let types = pkg.typeArena
            let pass = ArenaVTable(pkg)
            pass.CreateDeclarationTables(pkg.definitions, jobs)
            let childId = child
            let readSlot = { =>
                let def = types.ReadDefinition(childId)
                @Assert(def.vtables.len, 2u32)
                let apiTable = types.ReadVTable(types.DeclarationIdAt(def.vtables, 0))
                @Assert(apiTable.parent, concreteApi)
                @Assert(apiTable.methods.len, 2u32)
                let first = types.ReadVirtualMethod(types.DeclarationIdAt(apiTable.methods, 0))
                @Expect(first.implementation, size.id)
                let markerTable = types.ReadVTable(types.DeclarationIdAt(def.vtables, 1))
                @Assert(markerTable.parent, markerType)
                @Assert(markerTable.methods.len, 1u32)
                let last = types.ReadVirtualMethod(types.DeclarationIdAt(markerTable.methods, 0))
                @Expect(last.implementation, enabled.id)
                types.ReadVirtualMethod(types.DeclarationIdAt(apiTable.methods, 1))
            }
            let slot = readSlot()
            @Expect(types.ReadString(slot.name), "map")
            @Assert(slot.implementation, impl.id)
            @Expect(slot.parent, childType)
            @Expect(slot.returnType, int)
            @Expect(types.TypeArgument(slot.signature, 1), int)
            @Expect(types.DeclarationIdAt(slot.genericParams, 0), u)
            @Expect((types.ReadFunction(slot.implementation).attrBits & ArenaAttr(Attribute.FINAL)) != 0)
            pass.CreateWrapperBodiesForDefs(pkg.definitions, jobs: jobs)
            let wire = ArenaTestWireBytes(pkg)
            let decoded = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
            let decodedChild = decoded.definitions.filter({ id =>
                decoded.types.ReadString(decoded.types.ReadDefinition(id).name) == types.ReadString(types.ReadDefinition(childId).name)
            })
            @Assert(decodedChild.size, 1)
            @Expect(decoded.types.ReadDefinition(decodedChild[0]).vtables.len, 2u32)
            let wrappedSlot = readSlot()
            @Expect(types.ReadString(wrappedSlot.name), "map")
            let wrapper = types.ReadFunction(wrappedSlot.implementation)
            @Expect(types.ReadString(wrapper.name), "@_CVN3mapH$N5ChildE$CN3ApiEl")
            @Expect(wrapper.sourceSignature, sig)
            @Expect(wrapper.genericParams.len, 1u32)
            @Expect(pkg.WrappedRawMethod(wrappedSlot.implementation), Some(impl.id))
            let restored = ChirArenaPackage.BuildFromWirePackage(decoded)
            let restoredId = Phase5BFunctionNamed(decoded, "_CVN3mapH$N5ChildE$CN3ApiEl").FunctionId()
            let rawId = restored.WrappedRawMethod(restoredId).getOrThrow()
            @Expect(restored.typeArena.ReadString(restored.typeArena.ReadFunction(rawId).name), "@_CN3mapH")
            let sourceId = Phase5BFunctionNamed(decoded, "_CN3Api3mapH").FunctionId()
            @Expect(restored.typeArena.ReadFunction(restoredId).sourceSignature, restored.typeArena.ReadFunction(sourceId).signature)
            wire
        }
        @Expect(compile(1) == compile(8))
    }

    private func InterfaceType(f: Phase5BFixture, name: String, packageName: String): ChirTypeId {
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, packageName, name, source: name, isClass: false)
        let ty = f.c.GetClassTy(def, [])
        f.b.SetNominalType(def, ty)
        ty
    }

    // extend<T> Carrier<T> <: Enabled where T <: bound. Observe the Enabled slot on
    // a separate class implementing each Carrier<argument>, through the production pass.
    private func ConditionalExtensionTables(f: Phase5BFixture, bound: ChirTypeId, arguments: Array<ChirTypeId>): Array<Bool> {
        let enabled = InterfaceType(f, "Enabled", f.pkg.name)
        let sig = f.c.GetFuncTy([f.c.GetRefTy(enabled)], f.c.GetUnitTy())
        let method = f.b.Declare(sig, "enabled", srcCodeIdentifier: "enabled")
        method.EnableAttr(Attribute.PUBLIC)
        method.EnableAttr(Attribute.ABSTRACT)
        f.Method(f.c.ReadType(enabled).defId, method)

        let carrier = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Carrier", isClass: false)
        let u = f.c.InternGenericType("Carrier_U", "U")
        f.DefAttr(carrier, Attribute.GENERIC)
        f.Generic(carrier, u)
        f.b.SetNominalType(carrier, f.c.GetClassTy(carrier, [u]))
        let t = f.c.InternGenericType("Extend_T", "T")
        f.c.SetGenericBounds(t, [bound])
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "EnabledCarrier")
        f.DefAttr(ext, Attribute.GENERIC)
        f.Generic(ext, t)
        f.b.SetNominalType(ext, f.c.GetClassTy(carrier, [t]))
        f.Parent(ext, enabled)
        let children = Array<DefId>(arguments.size, { i =>
            let child = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Child" + i.toString())
            f.b.SetNominalType(child, f.c.GetClassTy(child, []))
            f.Parent(child, f.c.GetClassTy(carrier, [arguments[i]]))
            child
        })
        let pkg = ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(ArenaPhase5BWirePackage(f.Finish())))
        let types = pkg.typeArena
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let defs = HashMap<String, DefSlot>()
        for (id in pkg.definitions) {
            let def = types.ReadDefinition(id)
            defs[types.ReadString(def.name)] = def
        }
        let enabledId = defs[f.c.ReadString(f.c.ReadDefinition(f.c.ReadType(enabled).defId).name)].typeId
        return children.map({ child =>
            let tables = defs[f.c.ReadString(f.c.ReadDefinition(child).name)].vtables
            for (i in 0..tables.len) {
                if (types.ReadVTable(types.DeclarationIdAt(tables, i)).parent == enabledId) { return true }
            }
            false
        })
    }

    @TestCase
    public func conditionalExtensionChecksReferenceInterfaceBoundOnClassesAndValues(): Unit {
        let f = Phase5BFixture()
        let iface = InterfaceType(f, "I", f.pkg.name)
        let cls = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "MyClass")
        let clsTy = f.c.GetClassTy(cls, [])
        f.b.SetNominalType(cls, clsTy)
        f.Parent(cls, iface)
        let int = f.c.GetInt64Ty()
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "IntI")
        f.b.SetNominalType(ext, int)
        f.Parent(ext, iface)
        let generic = f.c.InternGenericType("Bounded", "Bounded")
        f.c.SetGenericBounds(generic, [f.c.GetRefTy(clsTy)])
        let results = ConditionalExtensionTables(f, f.c.GetRefTy(iface), [
            f.c.GetRefTy(clsTy), int, f.c.WithModal(int, 2), generic, f.c.GetBoolTy(), iface
        ])
        @Expect(results, [true, true, true, true, false, false])
    }

    @TestCase
    public func conditionalExtensionChecksReferenceAnyBound(): Unit {
        let f = Phase5BFixture()
        let any = InterfaceType(f, "Any", "std.core")
        f.c.SetAnyDef(f.c.ReadType(any).defId)
        @Expect(ConditionalExtensionTables(f, f.c.GetRefTy(any), [f.c.GetInt64Ty(), f.c.GetRefTy(any), any]),
            [true, true, false])
    }

    @TestCase
    public func conditionalExtensionChecksReferenceCTypeBound(): Unit {
        let f = Phase5BFixture()
        let ctype = InterfaceType(f, "CType", "std.core")
        let int = f.c.GetInt64Ty()
        let ref = f.c.GetRefTy(int)
        @Expect(ConditionalExtensionTables(f, f.c.GetRefTy(ctype), [int, ref, f.c.GetRefTy(ref)]), [true, true, false])
    }

    @TestCase
    public func conditionalExtensionForwardsThroughClassSlot(): Unit {
        let f = Phase5BFixture()
        let iface = InterfaceType(f, "I", f.pkg.name)
        let int = f.c.GetInt64Ty()
        VTableTestMethod(f, iface, "f", "_CN1I1fHl", int, abstractMethod: true)
        let base = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Base")
        let t = f.c.InternGenericType("Base_T", "T")
        f.Generic(base, t)
        f.DefAttr(base, Attribute.GENERIC)
        f.DefAttr(base, Attribute.VIRTUAL)
        let ty = f.c.GetClassTy(base, [t])
        f.b.SetNominalType(base, ty)
        VTableTestMethod(f, ty, "other", "_CN4Base5otherHl", int).EnableAttr(Attribute.VIRTUAL)
        let method = VTableTestMethod(f, ty, "f", "_CN4Base1fHl", int)
        method.EnableAttr(Attribute.VIRTUAL)
        let u = f.c.InternGenericType("Extend_U", "U")
        f.c.SetGenericBounds(u, [InterfaceType(f, "Bound", f.pkg.name)])
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "ExtendBase")
        f.DefAttr(ext, Attribute.GENERIC)
        f.Generic(ext, u)
        let receiver = f.c.GetClassTy(base, [u])
        f.b.SetNominalType(ext, receiver)
        f.Parent(ext, iface)

        let pkg = f.Finish()
        let pass = ArenaVTable(pkg)
        pass.CreateDeclarationTables(pkg.definitions, 8)
        pass.CreateWrapperBodiesForDefs(pkg.definitions)
        pass.UpdateFuncCall()
        let tables = f.c.ReadDefinition(ext).vtables
        let table = f.c.ReadVTable(f.c.DeclarationIdAt(tables, 0))
        let wrapper = f.c.ReadVirtualMethod(f.c.DeclarationIdAt(table.methods, 0)).implementation
        @Assert(wrapper != method.id)
        let body = pkg.GetBody(wrapper).getOrThrow().Freeze(verify: true)
        for (expr in 0..body.ExprCount()) {
            if (ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.INVOKE) { continue }
            @Expect(body.ReadValue(body.Operand(expr, 0)).meta, method.id)
            let payload = ArenaExprWords(body, expr)
            @Expect(payload[1], UInt64(receiver))
            @Expect(payload[4], 1u64)
            return
        }
        @Fail("expected virtual dispatch in conditional extension wrapper")
    }

    @TestCase
    public func conditionalExtensionRejectsUnrelatedGenericBound(): Unit {
        let f = Phase5BFixture()
        let parent = InterfaceType(f, "Parent", f.pkg.name)
        let child = InterfaceType(f, "ChildInterface", f.pkg.name)
        f.Parent(f.c.ReadType(child).defId, parent)
        let u = f.c.InternGenericType("U", "U")
        @Expect(ConditionalExtensionTables(f, u, [u, child]), [true, false])
    }

    @TestCase
    public func conditionalExtensionUsesFunctionVarianceInTuplesAndClosureEnvironments(): Unit {
        let f = Phase5BFixture()
        let parent = InterfaceType(f, "Parent", f.pkg.name)
        let child = InterfaceType(f, "ChildInterface", f.pkg.name)
        f.Parent(f.c.ReadType(child).defId, parent)
        let env = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "ClosureBase")
        f.ClosureClass(env)
        f.DefAttr(env, Attribute.GENERIC)
        f.DefAttr(env, Attribute.ABSTRACT)
        let param = f.c.InternGenericType("Param", "Param")
        let ret = f.c.InternGenericType("Ret", "Ret")
        f.Generic(env, param)
        f.Generic(env, ret)
        f.b.SetNominalType(env, f.c.GetClassTy(env, [param, ret]))
        let narrow = f.c.GetFuncTy([child], parent)
        let wide = f.c.GetFuncTy([parent], child)
        let envType = { arg: ChirTypeId, result: ChirTypeId =>
            f.c.GetClassTy(env, [arg, f.c.GetTupleTy([result])])
        }
        let narrowEnv = envType(child, narrow)
        let closure = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Closure")
        f.ClosureClass(closure)
        let closureTy = f.c.GetClassTy(closure, [])
        f.b.SetNominalType(closure, closureTy)
        f.Parent(closure, envType(parent, wide), superClass: true)
        let wrongParam = f.c.GetFuncTy([f.c.GetInt64Ty()], child)
        let cFunc = f.c.GetFuncTy([parent], child, isCFunc: true)
        @Expect(ConditionalExtensionTables(f, f.c.GetRefTy(narrowEnv), [
            f.c.GetRefTy(closureTy), f.c.GetRefTy(envType(parent, wrongParam)), f.c.GetRefTy(envType(parent, cFunc)), child
        ]), [true, false, false, false])
    }

    @TestCase
    public func pointerExtensionFindsSiblingRegisteredOnGenericPointer(): Unit {
        let f = Phase5BFixture()
        let iface = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN4ReadE", isClass: false)
        let interfaceType = f.c.GetClassTy(iface, [])
        f.b.SetNominalType(iface, interfaceType)
        let declSig = f.c.GetFuncTy([f.c.GetRefTy(interfaceType)], f.c.GetInt64Ty())
        let decl = f.b.Declare(declSig, "_CN4Read4loadH", srcCodeIdentifier: "load")
        decl.EnableAttr(Attribute.PUBLIC)
        decl.EnableAttr(Attribute.ABSTRACT)
        f.Method(iface, decl)
        let t = f.c.InternGenericType("Ptr_T", "T")
        let ptrT = f.c.GetCPointerTy(t)
        let sibling = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "GenericPtr")
        f.DefAttr(sibling, Attribute.GENERIC)
        f.Generic(sibling, t)
        f.b.SetNominalType(sibling, ptrT)
        let (load, block) = f.Define("_CN4loadH", parameters: [ptrT], result: f.c.GetInt64Ty())
        load.EnableAttr(Attribute.PUBLIC)
        f.MethodName(load, "load")
        f.Method(sibling, load)
        f.Exit(block)
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "IntPtrRead")
        let intPtr = f.c.GetCPointerTy(f.c.GetInt64Ty())
        f.b.SetNominalType(ext, intPtr)
        f.Parent(ext, interfaceType)

        let pkg = f.Finish()
        let types = pkg.typeArena
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let def = types.ReadDefinition(ext)
        @Assert(def.vtables.len, 1u32)
        let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, 0))
        @Assert(table.parent, interfaceType)
        @Assert(table.methods.len, 1u32)
        let slot = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(slot.implementation, load.id)
        @Expect(slot.parent, intPtr)
    }

    private func VirtualWrapperFixture(extraImplementations!: Int64 = 0): (Phase5BFixture, DefId, DefId) {
        let f = Phase5BFixture()
        let any = f.b.Nominal(CustomDefKind.TYPE_CLASS, "std.core", "Any", source: "Any", isClass: false)
        let anyType = f.c.GetClassTy(any, [])
        f.b.SetNominalType(any, anyType)
        f.c.SetAnyDef(f.c.ReadType(anyType).defId)
        let base = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Readable", source: "Readable", isClass: false)
        let baseTy = f.c.GetClassTy(base, [])
        f.b.SetNominalType(base, baseTy)
        let shape = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "_CN6ReaderE")
        let shapeTy = f.c.GetStructTy(shape, [])
        f.b.SetNominalType(shape, shapeTy)
        f.Parent(shape, baseTy)
        let abstractSig = f.c.GetFuncTy([f.c.GetRefTy(baseTy)], f.c.GetUnitTy())
        let method = f.b.Declare(abstractSig, "baseRead", srcCodeIdentifier: "read", packageName: f.pkg.name)
        method.EnableAttr(Attribute.ABSTRACT)
        method.EnableAttr(Attribute.PUBLIC)
        f.Method(base, method)
        let (raw, block) = f.Define("_CN4readHv", parameters: [shapeTy])
        f.MethodName(raw, "read")
        f.Method(shape, raw)
        raw.EnableAttr(Attribute.PUBLIC)
        f.Exit(block)
        f.Table(base, baseTy, method)
        f.Table(shape, baseTy, raw)
        for (i in 0..extraImplementations) {
            let suffix = i.toString()
            let another = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "_CN7Reader" + suffix + "E")
            let ty = f.c.GetStructTy(another, [])
            f.b.SetNominalType(another, ty)
            f.Parent(another, baseTy)
            let (implementation, entry) = f.Define("_CN4readH" + suffix, parameters: [ty])
            f.Method(another, implementation)
            f.MethodName(implementation, "read")
            implementation.EnableAttr(Attribute.PUBLIC)
            f.Exit(entry)
            f.Table(another, baseTy, implementation)
        }
        return (f, shape, base)
    }

    @TestCase
    public func wave5dWrapperBodiesAndMetadataMatchAcrossJobs(): Unit {
        let compile = { jobs: Int64 =>
            let (f, _, _) = VirtualWrapperFixture(extraImplementations: 7)
            let pkg = f.Finish()
            let first = pkg.typeArena.FunctionCount()
            let pass = ArenaVTable(pkg)
            pass.CreateDeclarationTables(pkg.definitions, jobs)
            pass.CreateWrapperBodiesForDefs(pkg.definitions, jobs: jobs)
            @Assert(pkg.typeArena.FunctionCount(), first + 8)
            let wire = ArenaTestWireBytes(pkg)
            for (id in first..pkg.typeArena.FunctionCount()) {
                let wrapper = pkg.GetBody(id).getOrThrow().Freeze(verify: true)
                @Expect(Phase5BKinds(wrapper, Phase5BEntry(wrapper)).contains(ExprKindIndex(ExprKind.APPLY)))
                let extra = pkg.wireMetadata.funcs[id]
                @Expect(pkg.typeArena.ReadString(extra.factory), "none")
                @Expect(extra.instances.len, 0u32)
                @Expect(pkg.WrappedRawMethod(id).isSome())
                let annotations = Array<UInt8>(Int64(extra.annotations.len), { i =>
                    pkg.wireMetadata.annotations[extra.annotations.start + UInt32(i)].kind
                })
                @Expect(annotations.contains(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD))
                @Expect(annotations.contains(CHIRFB_ANNOTATION_SKIP_CHECK))
            }
            wire
        }
        @Expect(compile(1) == compile(8))
    }

    @TestCase
    public func vtableCreatesArenaWrapperForAbstractInterfaceSlot(): Unit {
        let (f, structDef, _) = VirtualWrapperFixture()
        let arena = f.Finish()
        ArenaVTable(arena).CreateWrapperBodiesForDefs(arena.definitions)
        let types = arena.typeArena
        let row = types.ReadDefinition(structDef)
        let table = types.ReadVTable(types.DeclarationIdAt(row.vtables, 0))
        let method = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(method.implementation != ARENA_INVALID_ID)
        @Expect(types.ReadFunction(method.implementation).defined)
        @Expect(row.methods.len, 2u32)
        let body = arena.GetBody(method.implementation).getOrThrow().Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)).contains(ExprKindIndex(ExprKind.APPLY)))
    }

    @TestCase
    public func vtableWrapperFollowedByCffiDeclarationsRunsWithoutLegacyBodyProbe(): Unit {
        let (f, _, _) = VirtualWrapperFixture()
        let pkg = f.Finish()
        let before = pkg.typeArena.FunctionCount()
        ArenaVTable(pkg).CreateWrapperBodiesForDefs(pkg.definitions)
        let count = pkg.typeArena.FunctionCount()
        @Assert(count, before + 1)
        let wrapper = pkg.GetBody(before).getOrThrow()
        let name = pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(before).name)
        @Assert(Phase5BFunctionNamed(pkg.ToWirePackage(), ArenaSymbolName(pkg.typeArena,
            pkg.typeArena.ReadFunction(before).name)).FunctionId(), before)
        @Expect(pkg.wireMetadata.funcs[before].factory != ARENA_INVALID_ID)
        ArenaCFFIFuncWrapper().RunOnPackage(pkg)
        @Expect(ArenaAnnotationChecker(pkg, BasicDiagnosticEngine()).Run(), true)
        @Expect(pkg.typeArena.FunctionCount(), count)
        @Expect(refEq(pkg.GetBody(before).getOrThrow(), wrapper))
        @Expect(pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(before).name), name)
        @Expect(pkg.wireMetadata.funcs.contains(before))
    }

    @TestCase
    public func vtableWrapperFollowedBySetMemRegionSucceedsWithoutBodyProbe(): Unit {
        let (f, _, _) = VirtualWrapperFixture()
        let pkg = f.Finish()
        let id = pkg.typeArena.FunctionCount()
        ArenaVTable(pkg).CreateWrapperBodiesForDefs(pkg.definitions)
        let wrapper = pkg.GetBody(id).getOrThrow()
        let name = pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(id).name)
        @Assert(Phase5BFunctionNamed(pkg.ToWirePackage(), ArenaSymbolName(pkg.typeArena,
            pkg.typeArena.ReadFunction(id).name)).FunctionId(), id)
        let extra = pkg.wireMetadata.funcs[id]
        let annotation = pkg.wireMetadata.annotations[extra.annotations.start]
        @Assert(annotation.kind, CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD)
        let completed = try {
            ArenaSetMemRegion().RunOnPackage(pkg)
            true
        } catch (_: Exception) { false }
        @Assert(completed)
        @Expect(pkg.typeArena.FunctionCount(), id + 1)
        @Expect(refEq(pkg.GetBody(id).getOrThrow(), wrapper))
        wrapper.Freeze(verify: true)
        @Expect(pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(id).name), name)
    }

    @TestCase
    public func mutWrapperDispatchesInstantiatedApplyAndTryApplyAndWritesBackFields(): Unit {
        let f = Phase5BFixture()
        let any = f.b.Nominal(CustomDefKind.TYPE_CLASS, "std.core", "Any", source: "Any", isClass: false)
        let anyType = f.c.GetClassTy(any, [])
        f.b.SetNominalType(any, anyType)
        f.c.SetAnyDef(f.c.ReadType(anyType).defId)
        let iface = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN7MutableE", source: "Mutable", isClass: false)
        let ifaceType = f.c.GetClassTy(iface, [])
        f.b.SetNominalType(iface, ifaceType)
        let shape = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "_CN5ShapeE")
        let t = f.c.InternGenericType("T", "T")
        f.Generic(shape, t)
        let self = f.c.GetStructTy(shape, [t])
        f.b.SetNominalType(shape, self)
        f.b.Field(shape, "value", t)
        f.Parent(shape, ifaceType)
        let (raw, rawEntry) = f.Define("_CN6updateHv", parameters: [f.c.GetRefTy(ifaceType)])
        f.Method(iface, raw)
        f.MethodName(raw, "update")
        raw.EnableAttr(Attribute.MUT)
        raw.EnableAttr(Attribute.VIRTUAL)
        raw.EnableAttr(Attribute.PUBLIC)
        raw.EnableAttr(Attribute.CONST)
        let replacement = f.Number(rawEntry, 99)
        rawEntry.emit.CreateStoreElementRef(replacement, raw.Param(0), [0, 0], rawEntry.id)
        f.Exit(rawEntry)
        let concrete = f.c.GetRefTy(f.c.GetStructTy(shape, [f.c.GetInt64Ty()]))
        let (host, entry) = f.Define("callInstantiatedMut", parameters: [concrete])
        let call = ArenaCallContext(args: [host.Param(0)], thisType: Some(concrete))
        entry.Apply(f.c.GetUnitTy(), raw, call)
        let group = entry.group
        let success = group.Block()
        let failure = group.Block()
        entry.TryApply(f.c.GetUnitTy(), raw, call, success, failure)
        f.Exit(success)
        f.Exit(failure)
        let (runner, runBlock) = f.Define("observeMutWriteback")
        runner.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        runner.EnableAttr(Attribute.CONST)
        let observed = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "observed")
        f.InitGlobal(observed, runner)
        let object = runBlock.Allocate(concrete, f.c.TypeArgument(concrete, 0))
        let place = object
        let path = [0u64]
        runBlock.emit.CreateStoreElementRef(f.Number(runBlock, 7), place, path, runBlock.id)
        runBlock.Apply(f.c.GetUnitTy(), raw, args: [place], thisType: Some(concrete))
        let address = runBlock.emit.CreateGetElementRef(f.c.GetRefTy(f.c.GetInt64Ty()), place, path, runBlock.id)
        let loaded = runBlock.Load(f.c.GetInt64Ty(), address)
        runBlock.Store(loaded, observed)
        f.Exit(runBlock)
        let pkg = f.Finish()
        let pass = ArenaVTable(pkg)
        pass.CreateDeclarationTables(pkg.definitions, 8)
        pass.CreateWrapperBodiesForDefs(pkg.definitions, jobs: 8)
        let types = pkg.typeArena
        let shapeRow = types.ReadDefinition(shape)
        @Assert(shapeRow.vtables.len, 1u32)
        let table = types.ReadVTable(types.DeclarationIdAt(shapeRow.vtables, 0))
        @Assert(table.methods.len, 1u32)
        let slot = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(types.ReadString(slot.name), "update")
        @Expect(types.ReadString(types.ReadFunction(slot.implementation).name), "@_CVN6updateHv$N5ShapeE$CN7MutableE")
        pass.UpdateFuncCall(jobs: 8)
        let body = Phase5BBody(pkg, host).Freeze(verify: true)
        let first = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let second = body.ReadLink(first).next
        let wrapper = body.ReadValue(body.Operand(first, 0)).meta
        @Expect(types.ReadString(types.ReadFunction(wrapper).name), "@_CMN6updateHv$N5ShapeE$CN7MutableE")
        @Expect(body.ReadValue(body.Operand(second, 0)).meta, wrapper)
        let wrapped = pkg.GetBody(wrapper).getOrThrow().Freeze(verify: true)
        let root = wrapped.ReadGroup(wrapped.RootGroup())
        let receiver = wrapped.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 0)
        let write = wrapped.ReadLink(wrapped.ReadBlock(root.entry).lastExpr).prev
        @Assert(ArenaExprKind(wrapped.ReadExpr(write).kind), ExprKind.STORE_ELEMENT_REF)
        @Expect(wrapped.Operand(write, 1), receiver)
        @Expect(ArenaExprWords(wrapped, write), [0u64])
        let projected = wrapped.ReadValue(wrapped.Operand(write, 0)).defExpr
        @Expect(ArenaExprKind(wrapped.ReadExpr(projected).kind), ExprKind.FIELD)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())
        let row = pkg.typeArena.ReadGlobal(observed)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 99u64)
    }

    @TestCase
    public func overflowOperatorWrappersKeepInternalLinkageAcrossCR01(): Unit {
        let f = Phase5BFixture()
        let iface = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN7NumericE", source: "Numeric", isClass: false)
        let ifaceType = f.c.GetClassTy(iface, [])
        f.b.SetNominalType(iface, ifaceType)
        let int = f.c.GetInt64Ty()
        let raw = f.b.Declare(f.c.GetFuncTy([f.c.GetRefTy(ifaceType), int], int),
            "_CN3addHll", srcCodeIdentifier: "+", packageName: f.pkg.name)
        f.Method(iface, raw)
        raw.EnableAttr(Attribute.ABSTRACT)
        raw.EnableAttr(Attribute.OPERATOR)
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "NumericInt64")
        f.b.SetNominalType(ext, int)
        f.Parent(ext, ifaceType)
        raw.EnableAttr(Attribute.PUBLIC)
        let pkg = f.Finish()
        // CR01 permits an extension with only extendedType populated.
        let extId = ext
        var extRow = pkg.typeArena.ReadDefinition(extId)
        extRow.typeId = ARENA_INVALID_ID
        pkg.typeArena.SetDefinition(extId, extRow)
        let pass = ArenaVTable(pkg)
        pass.CreateDeclarationTables(pkg.definitions, 8)
        pass.UpdateOperatorVirFunc()
        let types = pkg.typeArena
        let def = types.ReadDefinition(extId)
        @Assert(def.vtables.len, 1u32)
        let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, 0))
        @Expect(table.parent, ifaceType)
        @Assert(table.methods.len, 3u32)
        let prefixes = ["%", "&", "~"]
        for (i in 0..prefixes.size) {
            let method = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, UInt32(i)))
            @Expect(types.ReadString(method.name), prefixes[i] + "+")
            @Expect(types.ReadString(types.ReadFunction(method.implementation).name), "@_CO" + prefixes[i] + "plHll")
            @Assert(method.parent, int)
        }
        let decoded = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
        let strategies = HashSet<UInt64>()
        for (body in decoded.functions) {
            let row = decoded.types.ReadFunction(body.FunctionId())
            if (!row.defined || (row.attrBits & ArenaAttr(Attribute.OPERATOR)) == 0) { continue }
            @Expect(row.linkage, UInt8(LinkageToInt(Linkage.LINKONCE_ODR)))
            @Expect((row.attrBits & ArenaAttr(Attribute.INTERNAL)) != 0, true)
            @Expect(row.sourceSignature, ARENA_INVALID_ID)
            let op = body.ReadLink(body.ReadBlock(Phase5BEntry(body)).firstExpr).next
            @Expect(ArenaExprKind(body.ReadExpr(op).kind), ExprKind.ADD)
            strategies.add(body.WordAt(body.Payload(op), 0))
        }
        @Expect(strategies.size, 3)
    }

    @TestCase
    public func constEvalRewritesScalarGlobalAndDetachesInitializer(): Unit {
        let f = Phase5BFixture()
        let (fn, block) = f.Define("answerInit")
        fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fn.EnableAttr(Attribute.CONST)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "answer")
        f.InitGlobal(global, fn)
        block.Store(f.Number(block, -67), global)
        f.Exit(block)
        let (packageInit, entry) = f.Define("packageInit")
        f.c.SetPackageInitFuncIds(packageInit.id, packageInit.id)
        entry.Apply(f.c.GetUnitTy(), fn)
        f.Exit(entry)
        let arena = f.Finish()
        let id = fn.id
        let globalId = global
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(arena, ArrayList<BCHIR>())
        let row = arena.typeArena.ReadGlobal(globalId)
        @Expect(row.initializerKind, 1u8)
        @Expect(arena.typeArena.ReadConstant(row.initializer).bits, BCHIRUInt64FromCell(-67i64))
        @Expect(arena.HasBody(id), false)
        let body = Phase5BBody(arena, packageInit).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), [ExprKindIndex(ExprKind.EXIT)])
    }

    @TestCase
    public func constEvalScalarTryApplyRewritesToGotoNormalSuccessor(): Unit {
        let f = Phase5BFixture()
        let (fn, block, global) = ScalarConstInitializer(f, "answer")
        block.Store(f.Number(block, 67), global)
        f.Exit(block)

        let (packageInit, entry) = f.Define("packageInit")
        f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
        let group = entry.group
        let normal = group.Block()
        let exception = group.Block()
        entry.TryApply(f.c.GetUnitTy(), fn, ArenaCallContext(), normal, exception)
        f.Exit(normal)
        f.Exit(exception)

        let pkg = f.Finish()
        let body = Phase5BBody(pkg, packageInit)
        let entryId = Phase5BEntry(body)
        let before = body.ReadBlock(entryId).lastExpr
        @Assert(ArenaExprKind(body.ReadExpr(before).kind), ExprKind.TRY_APPLY)
        let first = body.FirstSuccessor(before)
        let normalId = body.ReadValue(body.Operand(before, first)).meta
        let exceptionId = body.ReadValue(body.Operand(before, first + 1)).meta
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())

        let row = pkg.typeArena.ReadGlobal(global)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 67u64)
        @Expect(!pkg.HasBody(fn.id))
        ChirArenaVerifier.Verify(body)
        let after = body.ReadBlock(entryId).lastExpr
        @Assert(after != ARENA_INVALID_ID)
        @Assert(ArenaExprKind(body.ReadExpr(after).kind), ExprKind.GOTO)
        @Expect(body.ReadValue(body.Operand(after, body.FirstSuccessor(after))).meta, normalId)
        @Expect(body.ReadBlock(normalId).predLen, 1u32)
        @Expect(body.Predecessor(normalId, 0), entryId)
        @Expect(body.ReadBlock(exceptionId).predLen, 0u32)
    }

    @TestCase
    public func wave5dScalarRewritePreservesSpawnPayload(): Unit {
        CheckScalarRewrite(ExprKind.SPAWN)
    }

    @TestCase
    public func wave5dScalarRewritePreservesTrySpawnPayload(): Unit {
        CheckScalarRewrite(ExprKind.TRY_SPAWN)
    }

    @TestCase
    public func wave5dScalarRewritePreservesWrappedRawMethod(): Unit {
        CheckScalarRewrite(ExprKind.APPLY)
    }

    private func CheckScalarRewrite(kind: ExprKind): Unit {
        let f = Phase5BFixture()
        let (referenced, entry, global) = ScalarConstInitializer(f, "referenced")
        entry.Store(f.Number(entry, 41), global)
        f.Exit(entry)
        let (dead, deadEntry, deadGlobal) = ScalarConstInitializer(f, "unreferenced")
        deadEntry.Store(f.Number(deadEntry, 42), deadGlobal)
        f.Exit(deadEntry)
        let (host, block) = f.Define("loadScalars")
        block.Apply(f.c.GetUnitTy(), dead)
        block.Apply(f.c.GetUnitTy(), referenced)
        if (kind == ExprKind.APPLY) {
            // A direct callee occurrence alone is removable. A second reference in
            // its annotation requires the declaration to remain addressable.
            let call = block.Apply(f.c.GetUnitTy(), referenced)
            block.body.SetExprAnnotations(block.emit.DefExpr(call),
                [ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(referenced.id))])
            f.Exit(block)
        } else {
            let value = f.Number(block, 0)
            if (kind == ExprKind.SPAWN) {
                block.emit.CreateSpawn(f.c.GetUnitTy(), value, block.id, closure: referenced.id)
                f.Exit(block)
            } else {
                let group = block.group
                let normal = group.Block()
                let failure = group.Block()
                block.emit.CreateTrySpawn(f.c.GetUnitTy(), value, normal.id, failure.id, block.id, closure: referenced.id)
                f.Exit(normal)
                f.Exit(failure)
            }
        }
        let pkg = f.Finish()
        let types = pkg.typeArena
        let target = referenced.id
        let unreferenced = dead.id
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>(), initFuncs: Some([target, unreferenced]), jobs: 8)
        @Assert(types.ReadGlobal(global).initializerKind, 1u8)
        @Expect(types.ReadGlobal(deadGlobal).initializerKind, 1u8)
        @Expect(!pkg.HasBody(unreferenced))
        @Assert(pkg.HasBody(target))
        let body = Phase5BBody(pkg, host).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body))[0], ExprKindIndex(ExprKind.APPLY))
        @Expect(!pkg.funcUses.contains(unreferenced))
        @Expect(pkg.funcUses[target].size, if (kind == ExprKind.APPLY) { 3 } else { 2 })
    }

    private func ScalarConstInitializer(f: Phase5BFixture, name: String): (OptFn, OptBlock, GlobalId) {
        let (fn, entry) = f.Define(name + "Init")
        fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fn.EnableAttr(Attribute.CONST)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), name)
        f.InitGlobal(global, fn)
        return (fn, entry, global)
    }

    @TestCase
    public func constEvalWireRoundTripPreservesNonNullConstValueAndSkipsUnrunInitializer(): Unit {
        let f = Phase5BFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_ConstCell")
        let cell = f.c.GetClassTy(def, [])
        let ref = f.c.GetRefTy(cell)
        f.b.SetNominalType(def, cell)
        f.b.Field(def, "value", f.c.GetInt64Ty())
        for ((name, number) in [("runInit", 67i64), ("unrunInit", 85i64)]) {
            let (fn, entry) = f.Define(name)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            let global = f.b.Global(f.c.GetRefTy(ref), name + "Storage")
            f.InitGlobal(global, fn)
            let value = entry.Allocate(ref, cell)
            let object = value
            entry.emit.CreateStoreElementRef(f.Number(entry, number), object, [0], entry.id)
            entry.Store(object, global)
            f.Exit(entry)
        }
        let wire = f.Finish().ToWirePackage()
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (explicitOrder in [false, true]) {
            let decoded = Phase5BRoundTrip(wire)
            let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
            let run = Phase5BFunctionNamed(decoded, "runInit")
            let unrun = Phase5BFunctionNamed(decoded, "unrunInit")
            @Assert(pkg.initFuncsForConstVar.isEmpty())
            if (explicitOrder) { pkg.initFuncsForConstVar.add(run.FunctionId()) }
            pass.RunOnPackage(pkg, ArrayList<BCHIR>())
            let rewritten = pkg.GetBody(run.FunctionId()).getOrThrow()
            @Expect(!refEq(rewritten, run))
            let body = rewritten.Freeze(verify: true)
            let allocate = body.ReadBlock(Phase5BEntry(body)).firstExpr
            let number = body.ReadLink(allocate).next
            let fieldStore = body.ReadLink(number).next
            let globalStore = body.ReadLink(fieldStore).next
            @Assert(ArenaExprKind(body.ReadExpr(allocate).kind), ExprKind.ALLOCATE)
            @Expect(ArenaConstOf(body, body.Operand(fieldStore, 0)).getOrThrow().bits, 67u64)
            @Expect(body.Operand(globalStore, 0), body.ReadExpr(allocate).result)
            @Expect(refEq(pkg.GetBody(unrun.FunctionId()).getOrThrow(), unrun), explicitOrder)
        }
    }

    private func ConstEvalDependencyFixture(call!: String = "", producerDispatch!: Bool = false):
        (Phase5BFixture, OptFn, OptFn) {
        let f = Phase5BFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_ConstDependency")
        let cell = f.c.GetClassTy(def, [])
        let ref = f.c.GetRefTy(cell)
        f.b.SetNominalType(def, cell)
        f.b.Field(def, "value", f.c.GetInt64Ty())
        let a = f.b.Global(f.c.GetRefTy(ref), "A")
        let b = f.b.Global(f.c.GetRefTy(ref), "B")
        let (initA, entryA) = f.Define("initA")
        let (initB, entryB) = f.Define("initB")
        for ((global, fn) in [(a, initA), (b, initB)]) {
            f.InitGlobal(global, fn)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
        }
        if (producerDispatch || call == "invoke" || call == "tryInvoke") {
            let (method, methodEntry) = f.Define("readVirtual", parameters: [ref])
            method.EnableAttr(Attribute.VIRTUAL)
            method.EnableAttr(Attribute.CONST)
            f.Method(def, method)
            f.Exit(methodEntry)
            let (helper, entry) = f.Define("dispatchB")
            helper.EnableAttr(Attribute.CONST)
            let receiver = entry.Allocate(ref, cell)
            let context = ArenaInvokeContext(helper.Ref(method), receiver, ArenaCallContext(thisType: Some(ref)))
            if (call == "tryInvoke") {
                let group = entry.group
                let success = group.Block()
                let failure = group.Block()
                entry.emit.CreateTryInvoke(f.c.GetUnitTy(), context, success.id, failure.id, entry.id)
                f.Exit(success)
                f.Exit(failure)
            } else {
                entry.emit.CreateInvoke(f.c.GetUnitTy(), context, entry.id)
                f.Exit(entry)
            }
            let caller = if (producerDispatch) { entryB } else { entryA }
            caller.Apply(f.c.GetUnitTy(), helper)
        }
        if (call == "functionArg") {
            let signature = f.c.GetFuncTy([], ref)
            let external = f.b.Declare(signature, "externalReadB")
            let (helper, entry) = f.Define("acceptFunction", parameters: [signature])
            helper.EnableAttr(Attribute.CONST)
            f.Exit(entry)
            let ctx = ArenaCallContext(args: [initA.Ref(external)])
            entryA.Apply(f.c.GetUnitTy(), helper, ctx)
        }
        let read: IrVal = if (call == "helper" || call == "callback") {
            let (helper, entry) = f.Define("readB", result: Some(ref))
            helper.EnableAttr(Attribute.CONST)
            let slot = entry.Allocate(f.c.GetRefTy(ref), ref)
            let result = slot
            entry.group.ReturnSlot(result)
            let load = entry.Load(ref, b)
            entry.Store(load, result)
            f.Exit(entry)
            if (call == "callback") {
                let callback = f.b.Declare(f.c.GetFuncTy([f.c.ReadFunction(helper.id).signature], ref),
                    "callNow")
                callback.EnableAttr(Attribute.IMPORTED)
                entryA.Apply(ref, callback, args: [initA.Ref(helper)])
            } else {
                entryA.Apply(ref, helper)
            }
        } else if (call == "unknown") {
            let external = f.b.Declare(f.c.GetFuncTy([], ref), "externalReadB")
            entryA.Apply(ref, external)
        } else {
            entryA.Load(ref, b)
        }
        entryA.Store(read, a)
        f.Exit(entryA)
        let allocate = entryB.Allocate(ref, cell)
        let object = allocate
        entryB.emit.CreateStoreElementRef(f.Number(entryB, 67), object, [0], entryB.id)
        entryB.Store(object, b)
        f.Exit(entryB)
        return (f, initA, initB)
    }

    private func ExpectConstDependency(pkg: ChirArenaPackage, id: FuncId): Unit {
        let body = pkg.GetBody(id).getOrThrow().Freeze(verify: true)
        let alloc = body.ReadBlock(Phase5BEntry(body)).firstExpr
        @Assert(ArenaExprKind(body.ReadExpr(alloc).kind), ExprKind.ALLOCATE)
        let number = body.ReadLink(alloc).next
        let fieldStore = body.ReadLink(number).next
        let store = body.ReadLink(fieldStore).next
        @Expect(ArenaConstOf(body, body.Operand(fieldStore, 0)).getOrThrow().bits, 67u64)
        @Expect(body.Operand(store, 0), body.ReadExpr(alloc).result)
    }

    @TestCase
    public func constEvalWireOrderFollowsPackageInitDependencyWhenDirectoryReversed(): Unit {
        let (f, initA, initB) = ConstEvalDependencyFixture()
        let (fileInit, fileEntry) = f.Define("fileInit")
        fileInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fileInit.EnableAttr(Attribute.INITIALIZER)
        fileEntry.Apply(f.c.GetUnitTy(), initB)
        f.Exit(fileEntry)
        let (packageInit, entry) = f.Define("packageInit")
        for (callee in [fileInit, initA]) {
            entry.Apply(f.c.GetUnitTy(), callee)
        }
        f.Exit(entry)
        f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
        let wire = f.Finish().ToWirePackage()
        let initless = ChirArenaWirePackage(wire.name, wire.types, wire.functions, globals: wire.globals,
            definitions: wire.definitions, initFunc: ARENA_INVALID_ID)
        for (input in [wire, initless]) {
            let decoded = Phase5BRoundTrip(input)
            let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
            let types = pkg.typeArena
            @Assert(pkg.initFuncsForConstVar.isEmpty())
            @Assert(decoded.globals.map({ id => ArenaSymbolName(types, types.ReadGlobal(id).name) }), ["A", "B"])
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(BasicSourceManager())
            ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())
            ExpectConstDependency(pkg, Phase5BFunctionNamed(decoded, "initA").FunctionId())
        }
    }

    @TestCase
    public func constEvalDirectImportAndNonLinearCfgPackageInitPreserveDependencyOrder(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (nonLinear in [false, true]) {
            let (f, initA, initB) = ConstEvalDependencyFixture()
            let (packageInit, entry) = f.Define("packageInit")
            f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
            if (nonLinear) {
                let group = entry.group
                let callA = group.Block()
                let callB = group.Block()
                entry.Jump(callB)
                callB.Apply(f.c.GetUnitTy(), initB)
                callB.Jump(callA)
                callA.Apply(f.c.GetUnitTy(), initA)
                f.Exit(callA)
                let wire = Phase5BRoundTrip(ArenaPhase5BWirePackage(f.Finish()))
                let pkg = ChirArenaPackage.BuildFromWirePackage(wire)
                @Assert(pkg.initFuncsForConstVar.isEmpty())
                pass.RunOnPackage(pkg, ArrayList<BCHIR>())
                ExpectConstDependency(pkg, Phase5BFunctionNamed(wire, "initA").FunctionId())
            } else {
                for (fn in [initB, initA]) {
                    entry.Apply(f.c.GetUnitTy(), fn)
                }
                f.Exit(entry)
                let pkg = f.Finish()
                let idA = initA.id
                let idB = initB.id
                @Assert(pkg.initFuncsForConstVar.toArray(), [idA, idB])
                pass.RunOnPackage(pkg, ArrayList<BCHIR>())
                ExpectConstDependency(pkg, idA)
            }
        }
        for (call in ["helper", "unknown"]) {
            let (f, initA, initB) = ConstEvalDependencyFixture(call: call)
            let pkg = f.Finish()
            let idA = initA.id
            let idB = initB.id
            let original = Phase5BBody(pkg, initA)
            let originalB = Phase5BBody(pkg, initB)
            @Assert(pkg.initFunc, ARENA_INVALID_ID)
            @Assert(pkg.initFuncsForConstVar.toArray(), [idA, idB])
            pass.RunOnPackage(pkg, ArrayList<BCHIR>())
            if (call == "helper") {
                ExpectConstDependency(pkg, idA)
            } else {
                @Expect(refEq(Phase5BBody(pkg, initA), original))
                @Expect(!refEq(Phase5BBody(pkg, initB), originalB))
            }
        }
    }

    @TestCase
    public func constEvalTryApplyAndDiamondCfgPackageInitPreserveDependencyOrder(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (shape in ["tryApply", "diamond", "empty"]) {
            let (f, initA, initB) = ConstEvalDependencyFixture()
            let (packageInit, entry) = f.Define("packageInit")
            f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
            let group = entry.group
            if (shape == "tryApply") {
                let callA = group.Block()
                let success = group.Block()
                let failure = group.Block()
                entry.TryApply(f.c.GetUnitTy(), initB, ArenaCallContext(), callA, failure)
                callA.TryApply(f.c.GetUnitTy(), initA, ArenaCallContext(), success, failure)
                f.Exit(success)
                f.Exit(failure)
            } else if (shape == "diamond") {
                let join = group.Block()
                let callB = group.Block()
                let condition = entry.BoolConst(false)
                entry.Branch(condition, join, callB)
                callB.Apply(f.c.GetUnitTy(), initB)
                callB.Jump(join)
                join.Apply(f.c.GetUnitTy(), initA)
                f.Exit(join)
            } else {
                f.Exit(entry)
            }
            let pkg = f.Finish()
            let idA = initA.id
            @Assert(pkg.initFuncsForConstVar.toArray(), [idA, initB.id])
            // A fallback seeded only with B cannot mask a missed TRY_APPLY to A.
            if (shape == "tryApply") { pkg.initFuncsForConstVar.remove(at: 0) }
            let dependencies = ArrayList<BCHIR>()
            pass.RunOnPackage(pkg, dependencies)
            ExpectConstDependency(pkg, idA)
            @Expect(dependencies[0].initFuncsForConsts.toArray(), ["initB", "initA"])
        }
    }

    @TestCase
    public func constEvalUniformUnresolvedAndInvokeFilteringPreservesIndependentInit(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (call in ["unknown", "invoke", "tryInvoke"]) {
            for (mode in ["packageInit", "explicit", "fallback"]) {
                let (f, initA, initB) = ConstEvalDependencyFixture(call: call)
                if (mode == "packageInit") {
                    let (packageInit, entry) = f.Define("packageInit")
                    for (fn in [initB, initA]) {
                        entry.Apply(f.c.GetUnitTy(), fn)
                    }
                    f.Exit(entry)
                    f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
                }
                let pkg = f.Finish()
                let originalA = Phase5BBody(pkg, initA)
                let originalB = Phase5BBody(pkg, initB)
                let idB = originalB.FunctionId()
                let dependencies = ArrayList<BCHIR>()
                let explicit: Option<Array<FuncId>> = if (mode == "explicit") { Some([idB]) } else { None }
                pass.RunOnPackage(pkg, dependencies, initFuncs: explicit)
                @Expect(refEq(Phase5BBody(pkg, initA), originalA))
                @Expect(!refEq(Phase5BBody(pkg, initB), originalB))
                @Expect(dependencies[0].initFuncsForConsts.toArray(), ["initB"])
                @Expect(!dependencies[0].GetFunctions().any({ entry => entry.name == "initA" || entry.name == "dispatchB" }))
                ExpectConstDependency(pkg, idB)
            }
        }
    }

    @TestCase
    public func constEvalDiamondBranchTrueSkipsUntakenInitializer(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (shape in ["true", "runtimeBranch", "runtimeSwitch", "conditionalOnly"]) {
            let f = Phase5BFixture()
            let (initA, entryA, a) = ScalarConstInitializer(f, "a")
            let (initB, entryB, b) = ScalarConstInitializer(f, "b")
            entryA.Store(f.Number(entryA, 67), a)
            entryB.Store(f.Number(entryB, 85), b)
            f.Exit(entryA)
            f.Exit(entryB)
            let conditionType = if (shape == "runtimeSwitch") { f.c.GetInt64Ty() } else { f.c.GetBoolTy() }
            let (packageInit, entry) = f.Define("packageInit", parameters: [conditionType])
            f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
            let group = entry.group
            let join = group.Block()
            let callB = group.Block()
            let condition: IrVal = if (shape == "true") {
                let literal = entry.BoolConst(true)
                literal
            } else {
                packageInit.Param(0)
            }
            if (shape == "runtimeSwitch") {
                entry.emit.CreateMultiBranch(condition, join.id, [1], [callB.id], entry.id)
            } else {
                entry.Branch(condition, join, callB)
            }
            callB.Apply(f.c.GetUnitTy(), initB)
            callB.Jump(join)
            if (shape != "conditionalOnly") {
                join.Apply(f.c.GetUnitTy(), initA)
            }
            f.Exit(join)

            let pkg = f.Finish()
            let originalB = Phase5BBody(pkg, initB)
            let dependencies = ArrayList<BCHIR>()
            pass.RunOnPackage(pkg, dependencies)
            let expectA = shape != "conditionalOnly"
            @Expect(dependencies[0].initFuncsForConsts.toArray(), if (expectA) { ["aInit"] } else { [] })
            @Expect(pkg.typeArena.ReadGlobal(a).initializerKind,
                if (expectA) { 1u8 } else { 2u8 })
            @Expect(pkg.typeArena.ReadGlobal(b).initializerKind, 2u8)
            @Expect(refEq(Phase5BBody(pkg, initB), originalB))
        }
    }

    @TestCase
    public func constEvalExcludesDependentConsumersFunctionArgOperandsAndAllowsDependencyImports(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (mode in ["packageInit", "explicit", "fallback", "lateProducer", "unscheduledProducer", "functionArg"]) {
            let blockedProducer = mode == "packageInit" || mode == "explicit" || mode == "fallback"
            let call = if (mode == "functionArg") { "functionArg" } else { "helper" }
            let (f, initA, initB) = ConstEvalDependencyFixture(call: call, producerDispatch: blockedProducer)
            let (initC, entryC, c) = ScalarConstInitializer(f, "c")
            entryC.Store(f.Number(entryC, 23), c)
            f.Exit(entryC)
            if (mode == "packageInit" || mode == "unscheduledProducer") {
                let parameters: Array<ChirTypeId> = if (mode == "packageInit") { [] } else { [f.c.GetBoolTy()] }
                let (packageInit, entry) = f.Define("packageInit", parameters: parameters)
                f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
                var join = entry
                if (mode == "packageInit") {
                    entry.Apply(f.c.GetUnitTy(), initB)
                } else {
                    let group = entry.group
                    join = group.Block()
                    let callB = group.Block()
                    entry.Branch(packageInit.Param(0), join, callB)
                    callB.Apply(f.c.GetUnitTy(), initB)
                    callB.Jump(join)
                }
                for (fn in [initA, initC]) {
                    join.Apply(f.c.GetUnitTy(), fn)
                }
                f.Exit(join)
            }

            let pkg = f.Finish()
            let originalA = Phase5BBody(pkg, initA)
            let originalB = Phase5BBody(pkg, initB)
            let idA = originalA.FunctionId()
            let idB = originalB.FunctionId()
            let idC = initC.id
            let explicit: Option<Array<FuncId>> = match (mode) {
                case "explicit" => Some([idB, idA, idC])
                case "lateProducer" => Some([idA, idB, idC])
                case "functionArg" => Some([idB, idC])
                case _ => None
            }
            let dependencies = ArrayList<BCHIR>()
            pass.RunOnPackage(pkg, dependencies, initFuncs: explicit)
            let evaluatesB = !blockedProducer && mode != "unscheduledProducer"
            let bchir = dependencies[0]
            @Expect(bchir.initFuncsForConsts.toArray(), if (evaluatesB) { ["initB", "cInit"] } else { ["cInit"] })
            @Expect(!bchir.GetFunctions().any({ fn => fn.name == "initA" }))
            @Expect(refEq(Phase5BBody(pkg, initA), originalA))
            if (evaluatesB) {
                ExpectConstDependency(pkg, idB)
            } else {
                @Expect(refEq(Phase5BBody(pkg, initB), originalB))
            }
            if (blockedProducer) {
                @Expect(!bchir.GetFunctions().any({ fn => fn.name == "initB" || fn.name == "dispatchB" ||
                    fn.name == "readB" }))
            }
            let row = pkg.typeArena.ReadGlobal(c)
            @Assert(row.initializerKind, 1u8)
            @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 23u64)
        }

        let f = Phase5BFixture()
        let int = f.c.GetInt64Ty()
        let (initializer, entry, global) = ScalarConstInitializer(f, "imported")
        let imported = f.b.Declare(f.c.GetFuncTy([], int), "readDependency")
        imported.EnableAttr(Attribute.IMPORTED)
        let call = entry.Apply(int, imported)
        entry.Store(call, global)
        f.Exit(entry)
        let pkg = f.Finish()
        let dependency = BCHIR()
        dependency.packageName = "dependency"
        let bytecode = BCHIRDefinition()
        bytecode.PushOp(OpCode.DROP)
        bytecode.PushOp(OpCode.INT64)
        bytecode.Push8Bytes(67)
        bytecode.PushOp(OpCode.RETURN)
        dependency.AddFunction("readDependency", bytecode)
        let dependencies = ArrayList<BCHIR>([dependency])
        pass.RunOnPackage(pkg, dependencies)
        @Expect(dependencies[1].initFuncsForConsts.toArray(), ["importedInit"])
        @Expect(!pkg.HasBody(initializer.id))
        let row = pkg.typeArena.ReadGlobal(global)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 67u64)
    }

    @TestCase
    public func constEvalExcludedTryApplyKeepsExceptionEdgeAndSkipsNormalOnlySuccessor(): Unit {
        let (f, _, initB) = ConstEvalDependencyFixture(producerDispatch: true)
        let (initC, entryC, c) = ScalarConstInitializer(f, "c")
        entryC.Store(f.Number(entryC, 23), c)
        f.Exit(entryC)
        let (packageInit, entry) = f.Define("packageInit")
        f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
        let group = entry.group
        let normal = group.Block()
        let exception = group.Block()
        entry.TryApply(f.c.GetUnitTy(), initB, ArenaCallContext(), normal, exception)
        normal.Apply(f.c.GetUnitTy(), initC)
        f.Exit(normal)
        f.Exit(exception)

        let pkg = f.Finish()
        let body = Phase5BBody(pkg, packageInit)
        let originalC = Phase5BBody(pkg, initC)
        let dependencies = ArrayList<BCHIR>()
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, dependencies)
        @Expect(dependencies[0].initFuncsForConsts.isEmpty())
        @Assert(pkg.HasBody(originalC.FunctionId()))
        @Expect(refEq(Phase5BBody(pkg, initC), originalC))
        @Expect(pkg.typeArena.ReadGlobal(c).initializerKind, 2u8)
        let term = body.ReadBlock(Phase5BEntry(body)).lastExpr
        @Assert(ArenaExprKind(body.ReadExpr(term).kind), ExprKind.TRY_APPLY)
        let exc = body.ReadValue(body.Operand(term, body.FirstSuccessor(term) + 1)).meta
        @Expect(body.ReadBlock(exc).predLen, 1u32)
        ChirArenaVerifier.Verify(body)
    }

    @TestCase
    public func constEvalCrossPackagePlaceholderGlobalExcludesConsumer(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let dependencies = ArrayList<BCHIR>()
        let p = Phase5BFixture(packageName: "producer")
        let int = p.c.GetInt64Ty()
        let ref = p.c.GetRefTy(int)
        let b = p.b.Global(p.c.GetRefTy(ref), "B", packageName: p.pkg.name)
        let (initB, entryB) = p.Define("initB")
        initB.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initB.EnableAttr(Attribute.CONST)
        p.InitGlobal(b, initB)
        let external = p.b.Declare(p.c.GetFuncTy([], ref), "unresolvedProducer")
        let create = entryB.Apply(ref, external)
        entryB.Store(create, b)
        p.Exit(entryB)
        let literal = p.b.Global(ref, "literal", packageName: p.pkg.name)
        var literalRow = p.c.ReadGlobal(literal)
        literalRow.attrBits = ArenaAttr(Attribute.CONST)
        literalRow.initializerKind = 1
        literalRow.initializer = p.c.InternIntConstant(int, 67)
        p.c.SetGlobal(literal, literalRow)
        pass.RunOnPackage(p.Finish(), dependencies)
        @Expect(dependencies[0].GetGlobalVars().any({ entry => entry.name == "B" &&
            entry.definition.Get(0) == OpCodeIndex(OpCode.NULLPTR) &&
            entry.definition.GetMangledNameAnnotation(0) == "initB" }))

        let q = Phase5BFixture(packageName: "consumer")
        let qInt = q.c.GetInt64Ty()
        let qRef = q.c.GetRefTy(qInt)
        let (initA, entryA) = q.Define("initA")
        initA.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initA.EnableAttr(Attribute.CONST)
        let a = q.b.Global(q.c.GetRefTy(qRef), "A")
        q.InitGlobal(a, initA)
        let (initC, entryC, c) = ScalarConstInitializer(q, "c")
        for ((name, ty, entry, target) in [("B", qRef, entryA, a), ("literal", qInt, entryC, c)]) {
            let imported = q.b.Global(q.c.GetRefTy(ty), name, packageName: p.pkg.name)
            var importedRow = q.c.ReadGlobal(imported)
            importedRow.attrBits = ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.CONST)
            q.c.SetGlobal(imported, importedRow)
            let load = entry.Load(ty, imported)
            entry.Store(load, target)
            q.Exit(entry)
        }
        let pkg = q.Finish()
        let originalA = Phase5BBody(pkg, initA)
        pass.RunOnPackage(pkg, dependencies)
        @Expect(dependencies[1].initFuncsForConsts.toArray(), ["cInit"])
        @Expect(refEq(Phase5BBody(pkg, initA), originalA))
        @Expect(pkg.typeArena.ReadGlobal(a).initializerKind, 2u8)
        @Expect(!pkg.HasBody(initC.id))
        let row = pkg.typeArena.ReadGlobal(c)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 67u64)
    }

    @TestCase
    public func constEvalCrossPackageDepFuncPlaceholderExcludedAndEvaluatedScalarPropagates(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let dependencies = ArrayList<BCHIR>()
        let p = Phase5BFixture(packageName: "producer")
        let int = p.c.GetInt64Ty()
        let def = p.b.Nominal(CustomDefKind.TYPE_CLASS, p.pkg.name, "_CrossPackageCell")
        let cell = p.c.GetClassTy(def, [])
        p.b.SetNominalType(def, cell)
        p.b.Field(def, "value", int)
        let ref = p.c.GetRefTy(cell)
        let b = p.b.Global(p.c.GetRefTy(ref), "B", packageName: p.pkg.name)
        let (initB, entryB) = p.Define("initB")
        initB.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initB.EnableAttr(Attribute.CONST)
        p.InitGlobal(b, initB)
        let allocate = entryB.Allocate(ref, cell)
        let object = allocate
        entryB.emit.CreateStoreElementRef(p.Number(entryB, 67), object, [0], entryB.id)
        entryB.Store(object, b)
        p.Exit(entryB)

        let (_, entryS, s) = ScalarConstInitializer(p, "S")
        let sum = entryS.Binary(ExprKind.ADD, int, p.Number(entryS, 40), p.Number(entryS, 27))
        entryS.Store(sum, s)
        p.Exit(entryS)
        let (readB, bodyB) = p.Define("readB", result: Some(ref))
        let (readS, bodyS) = p.Define("readS", result: Some(int))
        let (readBAgain, bodyBAgain) = p.Define("readBAgain", result: Some(ref))
        let loadB = bodyB.Load(ref, b)
        let loadS = bodyS.Load(int, s)
        let callB = bodyBAgain.Apply(ref, readB)
        for ((fn, entry, ty, read) in [(readB, bodyB, ref, loadB),
            (readS, bodyS, int, loadS), (readBAgain, bodyBAgain, ref, callB)]) {
            fn.EnableAttr(Attribute.CONST)
            fn.EnableAttr(Attribute.PUBLIC)
            let slot = entry.Allocate(p.c.GetRefTy(ty), ty)
            let ret = slot
            entry.group.ReturnSlot(ret)
            let value = read
            entry.Store(value, ret)
            p.Exit(entry)
        }
        let producer = p.Finish()
        let originalB = Phase5BBody(producer, initB)
        pass.RunOnPackage(producer, dependencies)
        @Expect(!refEq(Phase5BBody(producer, initB), originalB))
        ExpectConstDependency(producer, initB.id)

        let q = Phase5BFixture(packageName: "consumer")
        let qInt = q.c.GetInt64Ty()
        let qDef = q.b.Nominal(CustomDefKind.TYPE_CLASS, p.pkg.name, "_CrossPackageCell")
        q.DefAttr(qDef, Attribute.IMPORTED)
        let qCell = q.c.GetClassTy(qDef, [])
        q.b.SetNominalType(qDef, qCell)
        let qRef = q.c.GetRefTy(qCell)
        let (initA, entryA) = q.Define("initA")
        let (initIndirect, entryIndirect) = q.Define("initIndirect")
        let a = q.b.Global(q.c.GetRefTy(qRef), "A")
        let indirect = q.b.Global(q.c.GetRefTy(qRef), "Indirect")
        for ((fn, entry, target, name) in [(initA, entryA, a, "readB"),
            (initIndirect, entryIndirect, indirect, "readBAgain")]) {
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            q.InitGlobal(target, fn)
            let reader = q.b.Declare(q.c.GetFuncTy([], qRef), name, packageName: p.pkg.name)
            reader.EnableAttr(Attribute.IMPORTED)
            reader.EnableAttr(Attribute.CONST)
            let call = entry.Apply(qRef, reader)
            entry.Store(call, target)
            q.Exit(entry)
        }
        let (initDirectS, entryDirectS, directS) = ScalarConstInitializer(q, "DirectS")
        let (initCallS, entryCallS, callS) = ScalarConstInitializer(q, "CallS")
        let importedS = q.b.Global(q.c.GetRefTy(qInt), "S", packageName: p.pkg.name)
        var importedRow = q.c.ReadGlobal(importedS)
        importedRow.attrBits = ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.CONST)
        q.c.SetGlobal(importedS, importedRow)
        let importedReadS = q.b.Declare(q.c.GetFuncTy([], qInt), "readS", packageName: p.pkg.name)
        importedReadS.EnableAttr(Attribute.IMPORTED)
        importedReadS.EnableAttr(Attribute.CONST)
        let load = entryDirectS.Load(qInt, importedS)
        entryDirectS.Store(load, directS)
        q.Exit(entryDirectS)
        let call = entryCallS.Apply(qInt, importedReadS)
        entryCallS.Store(call, callS)
        q.Exit(entryCallS)
        let consumer = q.Finish()
        let originalA = Phase5BBody(consumer, initA)
        let originalIndirect = Phase5BBody(consumer, initIndirect)
        pass.RunOnPackage(consumer, dependencies)
        @Expect(refEq(Phase5BBody(consumer, initA), originalA))
        @Expect(refEq(Phase5BBody(consumer, initIndirect), originalIndirect))
        for (target in [a, indirect]) {
            @Expect(consumer.typeArena.ReadGlobal(target).initializerKind, 2u8)
        }
        for ((fn, target) in [(initDirectS, directS), (initCallS, callS)]) {
            @Expect(!consumer.HasBody(fn.id))
            let row = consumer.typeArena.ReadGlobal(target)
            @Assert(row.initializerKind, 1u8)
            @Expect(consumer.typeArena.ReadConstant(row.initializer).bits, 67u64)
        }
    }

    @TestCase
    public func constEvalCrossPackageDepFuncWithInvokeExcludedWhileSafeScalarFolds(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let className = "_CrossPackageDispatchCell"
        let dependency = BCHIR()
        dependency.packageName = "producer"
        let cellInfo = BCHIRSClassInfo()
        cellInfo.finalizerKnown = true
        cellInfo.vtable["get"] = "getImpl"
        dependency.AddSClass(className, cellInfo)
        let placeholder = BCHIRDefinition()
        BCHIRPushOpWithName(placeholder, OpCode.NULLPTR, "initB")
        dependency.AddGlobalVar("B", placeholder)
        let scalar = BCHIRDefinition()
        scalar.PushOp(OpCode.INT64)
        scalar.Push8Bytes(67)
        dependency.AddGlobalVar("S", scalar)
        for ((name, global) in [("getImpl", "B"), ("readS", "S")]) {
            let reader = BCHIRDefinition()
            reader.PushOp(OpCode.DROP)
            BCHIRPushOpWithName(reader, OpCode.GVAR, global)
            reader.PushCell(0)
            reader.PushOp(OpCode.DEREF)
            reader.PushOp(OpCode.RETURN)
            dependency.AddFunction(name, reader)
        }

        for (op in [OpCode.INVOKE, OpCode.INVOKE_EXC]) {
            let dispatch = BCHIRDefinition()
            dispatch.PushOp(OpCode.DROP)
            BCHIRPushOpWithName(dispatch, OpCode.ALLOCATE_CLASS, className)
            dispatch.PushCell(0)
            dispatch.PushCell(0)
            BCHIRPushOpWithName(dispatch, op, "get")
            dispatch.PushCell(1)
            dispatch.PushCell(0)
            if (op == OpCode.INVOKE_EXC) { dispatch.PushCell(dispatch.NextIndex() + 2) }
            dispatch.PushOp(OpCode.RETURN)
            if (op == OpCode.INVOKE_EXC) { dispatch.PushOp(OpCode.ABORT) }
            dependency.AddFunction("dispatch", dispatch)

            let q = Phase5BFixture(packageName: "consumer")
            let def = q.b.Nominal(CustomDefKind.TYPE_CLASS, dependency.packageName, className)
            q.DefAttr(def, Attribute.IMPORTED)
            let cell = q.c.GetClassTy(def, [])
            q.b.SetNominalType(def, cell)
            let ref = q.c.GetRefTy(cell)
            let (initA, entryA) = q.Define("initA")
            initA.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            initA.EnableAttr(Attribute.CONST)
            let a = q.b.Global(q.c.GetRefTy(ref), "A")
            q.InitGlobal(a, initA)
            let (initS, entryS, s) = ScalarConstInitializer(q, "resultS")
            for ((name, ty, entry, target) in [("dispatch", ref, entryA, a),
                ("readS", q.c.GetInt64Ty(), entryS, s)]) {
                let reader = q.b.Declare(q.c.GetFuncTy([], ty), name,
                    packageName: dependency.packageName)
                reader.EnableAttr(Attribute.IMPORTED)
                reader.EnableAttr(Attribute.CONST)
                let call = entry.Apply(ty, reader)
                entry.Store(call, target)
                q.Exit(entry)
            }
            let consumer = q.Finish()
            let originalA = Phase5BBody(consumer, initA)
            let dependencies = ArrayList<BCHIR>([dependency])
            pass.RunOnPackage(consumer, dependencies)
            @Expect(dependencies[1].initFuncsForConsts.toArray(), ["resultSInit"])
            @Expect(refEq(Phase5BBody(consumer, initA), originalA))
            @Expect(consumer.typeArena.ReadGlobal(a).initializerKind, 2u8)
            @Expect(!consumer.HasBody(initS.id))
            let row = consumer.typeArena.ReadGlobal(s)
            @Assert(row.initializerKind, 1u8)
            @Expect(consumer.typeArena.ReadConstant(row.initializer).bits, 67u64)
        }
    }

    @TestCase
    public func constEvalFunctionArgGlobalReadRespectsProducerScheduleOrder(): Unit {
        let dependency = BCHIR()
        dependency.packageName = "dependency"
        let bytecode = BCHIRDefinition()
        bytecode.SetNumArgs(1)
        bytecode.SetNumLVars(1)
        bytecode.PushOp(OpCode.LVAR_SET)
        bytecode.PushCell(0)
        bytecode.PushOp(OpCode.DROP)
        bytecode.PushOp(OpCode.LVAR)
        bytecode.PushCell(0)
        bytecode.PushOp(OpCode.APPLY)
        bytecode.PushCell(1)
        bytecode.PushOp(OpCode.RETURN)
        dependency.AddFunction("callNow", bytecode)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (producerFirst in [false, true]) {
            let (f, initA, initB) = ConstEvalDependencyFixture(call: "callback")
            let pkg = f.Finish()
            let originalA = Phase5BBody(pkg, initA)
            let idA = originalA.FunctionId()
            let idB = initB.id
            let dependencies = ArrayList<BCHIR>([dependency])
            pass.RunOnPackage(pkg, dependencies, initFuncs: Some(if (producerFirst) { [idB, idA] } else { [idA, idB] }))
            ExpectConstDependency(pkg, idB)
            if (producerFirst) {
                @Expect(dependencies[1].initFuncsForConsts.toArray(), ["initB", "initA"])
                ExpectConstDependency(pkg, idA)
            } else {
                @Expect(dependencies[1].initFuncsForConsts.toArray(), ["initB"])
                @Expect(refEq(Phase5BBody(pkg, initA), originalA))
            }
        }
    }

    @TestCase
    public func constEvalNonConstLocalHelperExcludedWithoutAbortingIndependentInit(): Unit {
        let f = Phase5BFixture()
        let (helper, helperEntry) = f.Define("ordinaryHelper")
        f.Exit(helperEntry)
        let (special, specialEntry) = f.Define("_CNat6String7toArrayHv")
        f.Exit(specialEntry)
        let (initA, entryA, a) = ScalarConstInitializer(f, "a")
        let (_, entryC, c) = ScalarConstInitializer(f, "c")
        for ((callee, entry, output) in [(helper, entryA, a), (special, entryC, c)]) {
            entry.Apply(f.c.GetUnitTy(), callee)
            entry.Store(f.Number(entry, 23), output)
            f.Exit(entry)
        }
        let pkg = f.Finish()
        let originalA = Phase5BBody(pkg, initA)
        let dependencies = ArrayList<BCHIR>()
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, dependencies)
        @Expect(dependencies[0].initFuncsForConsts.toArray(), ["cInit"])
        @Expect(refEq(Phase5BBody(pkg, initA), originalA))
        let row = pkg.typeArena.ReadGlobal(c)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 23u64)
    }

    @TestCase
    public func constEvalDoesNotPublishPartialResultsAfterAnInitializerAborts(): Unit {
        let f = Phase5BFixture()
        let (external, externalEntry) = f.Define("unsupportedConstCall", cfunc: true)
        external.EnableAttr(Attribute.CONST)
        f.Exit(externalEntry)
        for ((name, aborts) in [("completeInit", false), ("abortInit", true)]) {
            let (fn, entry) = f.Define(name)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), name + "Storage")
            f.InitGlobal(global, fn)
            entry.Store(f.Number(entry, 67), global)
            if (aborts) { entry.Apply(f.c.GetUnitTy(), external) }
            f.Exit(entry)
        }
        let wire = Phase5BRoundTrip(f.Finish().ToWirePackage())
        let pkg = ChirArenaPackage.BuildFromWirePackage(wire)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())
        for (id in pkg.globals) {
            let row = pkg.typeArena.ReadGlobal(id)
            @Expect(row.initializerKind, 2u8)
            let fn = pkg.typeArena.ReadFunction(row.initializer)
            let body = Phase5BFunctionNamed(wire, ArenaSymbolName(pkg.typeArena, fn.name))
            @Expect(refEq(pkg.GetBody(row.initializer).getOrThrow(), body))
        }
    }

    @TestCase
    public func constEvalPreservesOverflowStrategyOnTryDiv(): Unit {
        let cases: Array<(String, OverflowStrategy, Int64, Int64, Option<Int64>)> = [
            ("wrapMinDivNeg1", OverflowStrategy.WRAPPING, Int64.Min, -1, Some(Int64.Min)),
            ("satMinDivNeg1", OverflowStrategy.SATURATING, Int64.Min, -1, Some(Int64.Max)),
            ("throwMinDivNeg1", OverflowStrategy.THROWING, Int64.Min, -1, None),
            ("wrapDivZero", OverflowStrategy.WRAPPING, 1, 0, None)
        ]
        for ((name, strategy, lhsVal, rhsVal, expected) in cases) {
            let f = Phase5BFixture(packageName: "trydiv_" + name)
            let (fn, entry) = f.Define(name + "Init")
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), name + "Storage")
            f.InitGlobal(global, fn)
            let group = entry.group
            let success = group.Block()
            let errorBlock = group.Block()
            let div = entry.emit.CreateTryBinaryExpression(f.c.GetInt64Ty(), ExprKind.DIV, f.Number(entry, lhsVal),
                f.Number(entry, rhsVal), success.id, errorBlock.id, entry.id, overflowStrategy: strategy)
            success.Store(div, global)
            f.Exit(success)
            let exc = errorBlock.emit.CreateGetException(f.c.GetRefTy(f.c.GetInt64Ty()), errorBlock.id)
            errorBlock.emit.CreateRaiseException(exc, errorBlock.id)
            let (packageInit, pkgEntry) = f.Define("packageInit")
            f.c.SetPackageInitFuncIds(packageInit.id, packageInit.id)
            pkgEntry.Apply(f.c.GetUnitTy(), fn)
            f.Exit(pkgEntry)

            let arena = f.Finish()
            let globalId = global
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(BasicSourceManager())
            ArenaConstEval(diag).RunOnPackage(arena, ArrayList<BCHIR>())
            let row = arena.typeArena.ReadGlobal(globalId)
            match (expected) {
                case Some(want) =>
                    @Expect(diag.GetErrorCount(), 0)
                    @Assert(row.initializerKind, 1u8)
                    @Expect(arena.typeArena.ReadConstant(row.initializer).bits, BCHIRUInt64FromCell(want))
                case None =>
                    @Expect(diag.GetErrorCount() > 0, true)
                    @Expect(row.initializerKind, 2u8)
            }
        }
    }

    @TestCase
    public func importedBodiesDetachAndGlobalUsesAreRebuilt(): Unit {
        let f = Phase5BFixture()
        let (fn, body) = f.Define("importedBody")
        fn.EnableAttr(Attribute.IMPORTED)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "importedStorage")
        body.Store(f.Number(body, 17), global)
        f.Exit(body)
        let (user, entry) = f.Define("useImported")
        entry.Apply(f.c.GetUnitTy(), fn)
        f.Exit(entry)
        let arena = f.Finish()
        let old = Phase5BBody(arena, fn)
        let count = old.ExprCount()
        ArenaReplaceSrcCodeImportedVal().Run(arena)
        let id = fn.id
        @Expect(arena.HasBody(id), false)
        @Expect(arena.typeArena.ReadFunction(id).defined, false)
        @Expect(old.Freeze(verify: true).ExprCount(), count)
        @Expect(arena.funcUses[id].size, 1)
        @Expect(arena.globalUses.contains(global), false)
        let verified = Phase5BBody(arena, user).Freeze(verify: true)
        @Expect(Phase5BKinds(verified, Phase5BEntry(verified)), [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.EXIT)])
    }

    @TestCase
    public func importedCleanupExportsRetainedDeclarationsAndDropsDeadRows(): Unit {
        let f = Phase5BFixture()
        let (keep, keepEntry) = f.Define("retainImportedDeclaration")
        keep.EnableAttr(Attribute.IMPORTED)
        f.Exit(keepEntry)
        let (dead, deadEntry) = f.Define("deadLambda")
        dead.SetFuncKind(FuncKind.LAMBDA)
        f.Exit(deadEntry)
        let (initializer, initEntry) = f.Define("deadInitializer")
        initializer.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        f.Exit(initEntry)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "retainImportedGlobal")
        f.InitGlobal(global, initializer, constant: false, imported: true)
        let cls = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "DeadClass")
        f.b.SetNominalType(cls, f.c.GetClassTy(cls, []))
        let (method, methodEntry) = f.Define("deadMethod")
        f.Method(cls, method)
        f.Exit(methodEntry)
        let (_, userEntry) = f.Define("keepUser")
        for (callee in [keep, dead, initializer, method]) {
            userEntry.Apply(f.c.GetUnitTy(), callee)
        }
        f.Exit(userEntry)
        let original = f.Finish()
        for (pkg in [original, ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(original.ToWirePackage()))]) {
            let wire = pkg.ToWirePackage()
            let deadId = Phase5BFunctionNamed(wire, "deadLambda").FunctionId()
            ArenaReplaceSrcCodeImportedVal().Run(pkg, uselessClasses: wire.definitions, uselessLambda: [deadId])
            let out = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
            let keepRow = Phase5BFunctionNamed(out, "retainImportedDeclaration")
            @Expect(keepRow.RootGroup(), ARENA_INVALID_ID)
            @Expect(out.functions.size, 2)
            @Expect(out.definitions.isEmpty())
            @Expect(out.types.ReadGlobal(out.globals[0]).initializerKind, 0u8)
            let surviving = Phase5BFunctionNamed(out, "keepUser")
            @Expect(Phase5BKinds(surviving, Phase5BEntry(surviving)),
                [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.EXIT)])
            @Expect(pkg.funcUses.contains(deadId), false)
        }
    }

    private func ImportedDefaultHostFixture(bodyless!: Bool = false): (ChirArenaPackage, FuncId) {
        let f = Phase5BFixture()
        let int = f.c.GetInt64Ty()
        let signature = f.c.GetFuncTy([int, int], f.c.GetUnitTy())
        let host = f.b.Declare(signature, "importedDefaultHost", packageName: f.pkg.name)
        host.EnableAttr(Attribute.IMPORTED)
        if (!bodyless) { host.Group().Block().Exit() }
        let helpers = Array<FuncId>(2, { i =>
            let (helper, entry) = f.Define("defaultHelper${i}", result: Some(int))
            let result = entry.Allocate(f.c.GetRefTy(int), int)
            entry.group.ReturnSlot(result)
            entry.Store(f.Number(entry, i), result)
            entry.Exit()
            if (!bodyless) { host.body.SetParameterDefaultValue(host.Param(i).id, host.Ref(helper).id) }
            helper.id
        })
        var row = f.c.ReadFunction(host.id)
        row.defaultHelpers = f.c.StoreDeclarationIds(helpers)
        f.c.SetFunction(host.id, row)
        let pkg = f.Finish()
        let decl = Phase5BFunctionNamed(ArenaPhase5BWirePackage(pkg), "importedDefaultHost")
        let params = ArrayList<ValId>()
        for (i in 0..decl.ValueCount()) {
            let value = decl.ValueIdAt(i)
            if (ArenaValueTag(value) == ARENA_PARAMETER) { params.add(value) }
        }
        @Assert(params.size, helpers.size)
        for (i in 0..helpers.size) {
            let param = params[i]
            ArenaWireFixture.SetDefaultHost(pkg, helpers[i], host.id, param)
            let key = (UInt64(host.id) << 32) | UInt64(param)
            pkg.wireMetadata.params[key] = f.Instance("ParamAnno${i}")
        }
        return (pkg, host.id)
    }

    private func ExpectDetachedDefaultHostLinks(pkg: ChirArenaPackage): Unit {
        let original = Phase5BFunctionNamed(ArenaPhase5BWirePackage(pkg), "importedDefaultHost")
        @Assert(original.RootGroup() != ARENA_INVALID_ID)
        ArenaReplaceSrcCodeImportedVal().Run(pkg)
        @Expect(pkg.HasBody(original.FunctionId()), false)
        ExpectDefaultHostLinks(Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg)))
    }

    private func ExpectDefaultHostLinks(out: ChirArenaWirePackage): Unit {
        let decl = Phase5BFunctionNamed(out, "importedDefaultHost")
        @Assert(decl.RootGroup(), ARENA_INVALID_ID)
        for (i in 0..2) {
            let helper = Phase5BFunctionNamed(out, "defaultHelper${i}").FunctionId()
            let extra = out.metadata.funcs[helper]
            let param = extra.hostParam
            @Expect(extra.hostFunc, decl.FunctionId())
            @Expect(decl.ReadValue(param).meta, UInt32(i))
            @Expect(decl.ParameterDefault(param), helper)
            let key = (UInt64(decl.FunctionId()) << 32) | UInt64(param)
            let annotations = out.metadata.Anno(out.types, out.metadata.params[key]).GetCustomAnnoInstances()
            @Assert(annotations.size, 1)
            @Expect(annotations[0].GetAnnoClassName(), "ParamAnno${i}")
        }
    }

    @TestCase
    public func cleanupImportedFunctionWithDefaultHelperRemapsHostParamAcrossCR01(): Unit {
        let (pkg, _) = ImportedDefaultHostFixture()
        let decoded = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
        ExpectDetachedDefaultHostLinks(ChirArenaPackage.BuildFromWirePackage(decoded))
    }

    @TestCase
    public func cleanupDirectImportedFunctionWithDefaultHelperPreservesReverseHostLink(): Unit {
        let (pkg, _) = ImportedDefaultHostFixture()
        ExpectDetachedDefaultHostLinks(pkg)
    }

    @TestCase
    public func bodylessDeclaredImportedHostPreservesPhysicalParamAnnotationsAcrossCR01(): Unit {
        let (pkg, id) = ImportedDefaultHostFixture(bodyless: true)
        @Assert(!pkg.HasBody(id))
        let wire = ArenaPhase5BWirePackage(pkg)
        let decl = Phase5BFunctionNamed(wire, "importedDefaultHost")
        for (i in 0..2) {
            let helper = Phase5BFunctionNamed(wire, "defaultHelper${i}").FunctionId()
            let param = wire.metadata.funcs[helper].hostParam
            @Expect(ArenaValueIndex(param), UInt32(2 * i))
            @Expect(decl.ParameterDefault(param), helper)
        }
        ExpectDefaultHostLinks(Phase5BRoundTrip(wire))
    }

    @TestCase
    public func eraseDebugMatchesLegacyAndKeepsRuntimeParameter(): Unit {
        let f = Phase5BFixture()
        let (fn, entry) = f.Define("debugValues", parameters: [f.c.GetInt64Ty()])
        let constant = f.Number(entry, 23)
        let global = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "globalDebug")
        entry.Debug(f.c.GetUnitTy(), constant, "constant")
        entry.Debug(f.c.GetUnitTy(), fn.Global(global), "global")
        entry.Debug(f.c.GetUnitTy(), fn.Param(0), "parameter")
        f.Exit(entry)
        let arena = f.Finish()
        ArenaEraseDebugExpr().RunOnPackage(arena)
        let body = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), [ExprKindIndex(ExprKind.CONSTANT),
            ExprKindIndex(ExprKind.DEBUGEXPR), ExprKindIndex(ExprKind.EXIT)])
        let param = body.IdAt(ArenaSpan(start: body.ReadGroup(body.RootGroup()).paramStart, len: 1), 0)
        @Expect(body.GetDebugExpr(param) != ARENA_INVALID_ID, true)
    }

    @TestCase
    public func cffiWrapsAddressUsesAndRetainsDirectCallee(): Unit {
        let f = Phase5BFixture()
        let (raw, ret) = f.Define("cExport", cfunc: true)
        raw.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        f.Exit(ret)
        let (user, entry) = f.Define("cffiUser")
        entry.Apply(f.c.GetUnitTy(), raw)
        entry.Debug(f.c.GetUnitTy(), entry.group.fn.Ref(raw), "address")
        f.Exit(entry)
        let arena = f.Finish()
        ArenaCFFIFuncWrapper().RunOnPackage(arena)
        let body = Phase5BBody(arena, user).Freeze(verify: true)
        let rawId = raw.id
        let apply = body.ReadBlock(Phase5BEntry(body)).firstExpr
        @Expect(body.ReadValue(body.Operand(apply, 0)).meta, rawId)
        let debug = body.ReadLink(apply).next
        let wrapper = body.ReadValue(body.Operand(debug, 0)).meta
        @Expect(wrapper != rawId, true)
        @Expect(arena.typeArena.ReadFunction(wrapper).isCFFIWrapper, true)
        @Expect(arena.typeArena.ReadFunction(rawId).attrBits & ArenaAttr(Attribute.NO_INLINE), ArenaAttr(Attribute.NO_INLINE))
        let wrapped = arena.GetBody(wrapper).getOrThrow().Freeze(verify: true)
        @Expect(Phase5BKinds(wrapped, Phase5BEntry(wrapped)),
            [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.ALLOCATE),
                ExprKindIndex(ExprKind.STORE), ExprKindIndex(ExprKind.EXIT)])
        @Expect(arena.funcUses[rawId].size, 2)
    }

    @TestCase
    public func cffiDefaultEntryKeepsInternalDirectCalleeUnwrapped(): Unit {
        let f = Phase5BFixture()
        let (raw, rawEntry) = f.Define("internalC", cfunc: true)
        raw.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        f.Exit(rawEntry)
        let (_, entry) = f.Define("callInternalC")
        entry.Apply(f.c.GetUnitTy(), raw)
        f.Exit(entry)
        let pkg = f.Finish()
        let count = pkg.typeArena.FunctionCount()
        pkg.EnsureGlobalUses(jobs: 2)
        let rawId = raw.id
        let uses = pkg.funcUses[rawId]
        ArenaCFFIFuncWrapper().RunOnPackage(pkg, jobs: 2)
        @Expect(pkg.typeArena.FunctionCount(), count)
        pkg.EnsureGlobalUses(jobs: 2)
        @Expect(refEq(uses, pkg.funcUses[rawId]))
    }

    @TestCase
    public func cffiLambdaRetainsOriginalSignatureAndInternalLinkageAcrossCR01(): Unit {
        let f = Phase5BFixture()
        let captured = f.c.GetInt64Ty()
        let (raw, rawEntry) = f.Define("liftedC" + CFFI_FUNC_SUFFIX, parameters: [captured], cfunc: true)
        raw.SetFuncKind(FuncKind.LAMBDA)
        raw.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        f.OriginalLambda(raw, f.c.GetFuncTy([], f.c.GetUnitTy(), isCFunc: true))
        f.Exit(rawEntry)
        let (_, entry) = f.Define("takeCAddress")
        entry.Debug(f.c.GetUnitTy(), entry.group.fn.Ref(raw), "address")
        f.Exit(entry)
        let imported = f.Finish()
        let decoded = Phase5BRoundTrip(ArenaPhase5BWirePackage(imported))
        let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
        ArenaCFFIFuncWrapper().RunOnPackage(pkg)
        let result = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
        let wrappers = ArrayList<FuncId>()
        for (fn in result.functions) {
            if (result.types.ReadFunction(fn.FunctionId()).isCFFIWrapper) { wrappers.add(fn.FunctionId()) }
        }
        @Assert(wrappers.size, 1)
        let wrapper = result.types.ReadFunction(wrappers[0])
        let extra = result.metadata.funcs[wrappers[0]]
        @Expect(wrapper.kind, UInt8(FuncKindIndex(FuncKind.LAMBDA)))
        @Expect(wrapper.linkage, UInt8(LinkageToInt(Linkage.INTERNAL)))
        @Assert(extra.originalSig != ARENA_INVALID_ID)
        @Expect(result.types.ReadType(extra.originalSig).argLen, 1u32)
        @Expect(result.types.ReadType(wrapper.signature).argLen, 2u32)
    }

    @TestCase
    public func rawCLambdaPreservesOriginalLambdaInfoAcross5BRoundTrip(): Unit {
        let f = Phase5BFixture()
        let name = "liftedRaw" + CFFI_FUNC_SUFFIX
        let (raw, block) = f.Define(name, parameters: [f.c.GetInt64Ty()], cfunc: true)
        raw.SetFuncKind(FuncKind.LAMBDA)
        var rawRow = f.c.ReadFunction(raw.id)
        rawRow.genericParams = f.c.StoreDeclarationIds([f.c.InternGenericType("Lifted", "Lifted")])
        f.c.SetFunction(raw.id, rawRow)
        let original = f.c.InternGenericType("Original", "Original")
        let signature = f.c.GetFuncTy([original], f.c.GetUnitTy(), isCFunc: true)
        f.OriginalLambda(raw, signature, generics: [original])
        f.Exit(block)
        let before = ArenaPhase5BWirePackage(f.Finish())
        for (wire in [before, Phase5BRoundTrip(before)]) {
            let id = Phase5BFunctionNamed(wire, name).FunctionId()
            let extra = wire.metadata.funcs[id]
            @Expect(wire.types.ReadString(extra.originalName), "sourceLambda")
            @Assert(extra.originalGenerics.len, 1u32)
            let generic = wire.types.DeclarationIdAt(extra.originalGenerics, 0)
            let lowered = wire.types.DeclarationIdAt(wire.types.ReadFunction(id).genericParams, 0)
            @Expect(generic != lowered)
            @Expect(wire.types.TypeArgument(extra.originalSig, 0), generic)
            @Expect(wire.types.ReadType(extra.originalSig).flags & 2u16, 2u16)
        }
    }

    @TestCase
    public func annotationTargetPresenceSurvivesRoundTrip(): Unit {
        for (specified in [false, true]) {
            CheckAnnotationTargetPresence(specified)
        }
    }

    private func CheckAnnotationTargetPresence(specified: Bool): Unit {
        let f = Phase5BFixture()
        let annotation = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Allowed", source: "Allowed")
        f.b.SetNominalType(annotation, f.c.GetClassTy(annotation, []))
        f.Targets(annotation, if (specified) { Some(Array<GlobalId>()) } else { None })
        let (fn, entry) = f.Define("annotated")
        let sources = BasicSourceManager()
        let path = "annotation_targets.cj"
        let file = UInt32(sources.AddSource(path, "@Allowed func annotated() {}"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 9))
        f.pkg.wireMetadata.funcs[fn.id] = f.Instance("Allowed", loc: loc)
        f.Exit(entry)
        let pkg = f.Finish()
        let decoded = ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg)))
        for (current in [pkg, decoded]) {
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(sources)
            @Expect(ArenaAnnotationChecker(current, diag).Run(), !specified)
        }
        Phase5BBody(pkg, fn).Freeze(verify: true)
    }

    private func ParameterOnlyAnnotationFixture(): Phase5BFixture {
        let f = Phase5BFixture()
        let kinds = f.b.Nominal(CustomDefKind.TYPE_ENUM, "std.core", "AnnotationKind", source: "AnnotationKind")
        f.DefAttr(kinds, Attribute.IMPORTED)
        let kind = f.c.GetEnumTy(kinds, [])
        f.b.SetNominalType(kinds, kind)
        f.Constructor(kinds, "Parameter", [])
        let annotation = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "ParameterOnly", source: "ParameterOnly")
        f.b.SetNominalType(annotation, f.c.GetClassTy(annotation, []))
        let (initializer, entry) = f.Define("initAnnotationTarget")
        let target = f.b.Global(f.c.GetRefTy(kind), "annotationTarget")
        f.InitGlobal(target, initializer, constant: false)
        f.Targets(annotation, [target])
        let selector = entry.Int(f.c.GetUInt32Ty(), 0)
        let cast = entry.emit.CreateClassStaticCast(kind, selector, entry.id)
        entry.Store(cast, target)
        f.Exit(entry)
        return f
    }

    @TestCase
    public func annotationCheckerReportsParameterOnlyAnnotationOnFunctionAcrossImports(): Unit {
        let f = ParameterOnlyAnnotationFixture()
        let (fn, block) = f.Define("badAnnotationTarget", parameters: [f.c.GetInt64Ty()])
        let sources = BasicSourceManager()
        let path = "phase5b_annotation.cj"
        let file = UInt32(sources.AddSource(path, "@ParameterOnly func annotated() {}"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 15))
        let instance = f.Instance("ParameterOnly", loc: loc)
        f.pkg.wireMetadata.funcs[fn.id] = instance
        f.pkg.wireMetadata.params[(UInt64(fn.id) << 32) | UInt64(fn.Param(0).id)] = instance
        f.Exit(block)
        let imported = f.Finish()
        let decoded = ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(ArenaPhase5BWirePackage(imported)))
        for (pkg in [imported, decoded]) {
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(sources)
            @Expect(ArenaAnnotationChecker(pkg, diag).Run(), false)
            @Expect(diag.GetErrorCount(), 1)
            let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
            @Assert(reports.size, 1)
            @Expect(reports[0].GetBegin(), ToRangeIfNotZero(loc)[1].begin)
        }
    }

    @TestCase
    public func boxRecursiveEnumCtorPreservesIllegalAnnotationDiagnosticAndExport(): Unit {
        let f = ParameterOnlyAnnotationFixture()
        let recursive = f.b.Nominal(CustomDefKind.TYPE_ENUM, f.pkg.name, "Recursive", source: "Recursive")
        let enumType = f.c.GetEnumTy(recursive, [])
        f.b.SetNominalType(recursive, enumType)
        let sources = BasicSourceManager()
        let path = "phase5b_recursive_enum.cj"
        let file = UInt32(sources.AddSource(path, "@ParameterOnly Next(Recursive)"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 15))
        let annotation = f.Instance("ParameterOnly", loc: loc, args: ["argument"])
        f.Constructor(recursive, "Next", [enumType], annotation: annotation)
        let imported = f.Finish()
        let pkg = ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(ArenaPhase5BWirePackage(imported)))
        let constructor = { current: ChirArenaPackage =>
            let types = current.typeArena
            for (id in current.definitions) {
                let def = types.ReadDefinition(id)
                if (types.ReadString(def.sourceName) == "Recursive") { return types.DeclarationIdAt(def.constructors, 0) }
            }
            throw IllegalArgumentException("missing recursive enum")
        }
        let before = constructor(pkg)
        @Assert(pkg.wireMetadata.ctors[before].instances.len, 1u32)
        ArenaBoxRecursionValueType().RunOnPackage(pkg)
        @Assert(before != constructor(pkg))
        let signature = pkg.typeArena.ReadEnumConstructor(constructor(pkg)).signature
        let payloadType = pkg.typeArena.TypeArgument(signature, 0)
        @Expect(ArenaTypeIs(pkg.typeArena, ArenaStripRefs(pkg.typeArena, payloadType), TypeKind.TYPE_BOXTYPE))
        let boxed = constructor(pkg)
        ArenaBoxRecursionValueType().RunOnPackage(pkg)
        @Expect(constructor(pkg), boxed)
        for (current in [pkg, ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg)))]) {
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(sources)
            @Expect(ArenaAnnotationChecker(current, diag).Run(), false)
            let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
            @Assert(reports.size, 1)
            @Expect(reports[0].GetBegin(), ToRangeIfNotZero(loc)[1].begin)
            let extra = current.wireMetadata.ctors[constructor(current)]
            let instances = current.wireMetadata.Anno(current.typeArena, extra).GetCustomAnnoInstances()
            @Assert(instances.size, 1)
            @Expect(instances[0].GetArgValues().toArray(), ["argument"])
        }
    }

    @TestCase
    public func sanitizerStringEqualityTracesOnlyCommonBytes(): Unit {
        let f = Phase5BFixture()
        let def = f.b.Nominal(CustomDefKind.TYPE_STRUCT, "std.core", "String", source: "String")
        let stringTy = f.c.GetStructTy(def, [])
        f.b.SetNominalType(def, stringTy)
        let dataTy = f.c.GetRefTy(f.c.GetRawArrayTy(f.c.GetUInt8Ty(), 1))
        let sizeTy = f.c.GetUInt32Ty()
        f.b.Field(def, "data", dataTy)
        f.b.Field(def, "start", sizeTy)
        f.b.Field(def, "size", sizeTy)
        let equals = f.b.Declare(f.c.GetFuncTy([stringTy, stringTy], f.c.GetBoolTy()), "stringEquals",
            srcCodeIdentifier: "==", packageName: "std.core")
        let (fn, entry) = f.Define("compareStrings", parameters: [dataTy, dataTy])
        let slice = { index: Int64, size: Int64 =>
            entry.emit.CreateTuple(stringTy, [fn.Param(index), entry.Int(sizeTy, index + 3),
                entry.Int(sizeTy, size)], entry.id)
        }
        let cases = [(2, 1, 1), (1, 2, 1), (7, 7, 7), (0, 4, 0), (4, 0, 0), (4294967295, 1, 1)]
        let calls = ArrayList<ExprId>()
        for ((left, right, _) in cases) {
            let call = entry.Apply(f.c.GetBoolTy(), equals, args: [slice(0, left), slice(1, right)])
            calls.add(fn.emit.DefExpr(call))
        }
        f.Exit(entry)
        let pkg = f.Finish()
        let options = GlobalOptions()
        options.sancovOption.traceMemCmp = true
        @Assert(ArenaSanitizerCoverage(options).RunOnPackage(pkg, BasicDiagnosticEngine()))
        let body = Phase5BBody(pkg, fn)
        body.Freeze(verify: true)
        let facts = ArenaConstAnalysis(body)
        for (i in 0..cases.size) {
            let hook = body.ReadLink(calls[i]).prev
            @Assert(ArenaKind(body, hook) == ExprKind.APPLY)
            let callee = body.ReadValue(body.Operand(hook, 0)).meta
            @Expect(ArenaSymbolName(f.c, f.c.ReadFunction(callee).name), "__cj_sanitizer_weak_hook_memcmp")
            let size = body.Operand(hook, 3)
            @Expect(body.ReadValue(size).typeId, sizeTy)
            @Assert(facts.Value(size).IsConstant())
            @Expect(facts.Value(size).value, UInt64(cases[i][2]))
        }
    }

    @TestCase
    public func sanitizerStackDepthInstrumentsFunctionEntry(): Unit {
        let f = Phase5BFixture()
        let (fn, entry) = f.Define("stackProbe")
        f.Exit(entry)
        f.c.SetPackageInitFuncIds(fn.id, f.pkg.literalInit)
        let pkg = f.Finish()
        let options = GlobalOptions()
        options.sancovOption.stackDepth = true
        @Expect(ArenaSanitizerCoverage(options).RunOnPackage(pkg, BasicDiagnosticEngine()), true)
        let body = Phase5BBody(pkg, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.EXIT)])
        let call = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let callee = body.ReadValue(body.Operand(call, 0)).meta
        @Expect(ArenaSymbolName(pkg.typeArena, pkg.typeArena.ReadFunction(callee).name), "__cj_sancov_update_stack_depth")
    }

    @TestCase
    public func sanitizerCountersHaveInitializerBodies(): Unit {
        let f = Phase5BFixture()
        let (fn, entry) = f.Define("instrumented")
        f.Exit(entry)
        let (packageInit, block) = f.Define("packageInit")
        packageInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let flag = f.b.Global(f.c.GetRefTy(f.c.GetBoolTy()), GV_PKG_INIT_ONCE_FLAG,
            srcCodeIdentifier: GV_PKG_INIT_ONCE_FLAG)
        let yes = block.BoolConst(true)
        block.Store(yes, flag)
        f.Exit(block)
        f.c.SetPackageInitFuncIds(packageInit.id, f.pkg.literalInit)
        let arena = f.Finish()
        let options = GlobalOptions()
        options.sancovOption.inline8bitCounters = true
        options.sancovOption.inlineBoolFlag = true
        options.sancovOption.tracePCGuard = true
        @Expect(ArenaSanitizerCoverage(options).RunOnPackage(arena, BasicDiagnosticEngine()), true)
        let actual = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(actual.ReadBlock(Phase5BEntry(actual)).exprCount > 1)
        let initialize = Phase5BBody(arena, packageInit).Freeze(verify: true)
        @Expect(initialize.ReadBlock(Phase5BEntry(initialize)).exprCount > 3)
        @Expect(arena.globals.size, 4)
        for (id in arena.globals) {
            let row = arena.typeArena.ReadGlobal(id)
            if (id == flag) { continue }
            let body = arena.GetBody(row.initializer).getOrThrow().Freeze(verify: true)
            @Expect(Phase5BKinds(body, Phase5BEntry(body)).contains(ExprKindIndex(ExprKind.APPLY)))
        }
    }

    @TestCase
    public func sanitizerExportsCounterAddedToCR01Package(): Unit {
        let f = Phase5BFixture()
        let (_, entry) = f.Define("wireInstrumented")
        f.Exit(entry)
        let (initializer, block) = f.Define("packageInit")
        let flag = f.b.Global(f.c.GetRefTy(f.c.GetBoolTy()), GV_PKG_INIT_ONCE_FLAG,
            srcCodeIdentifier: GV_PKG_INIT_ONCE_FLAG)
        let yes = block.BoolConst(true)
        block.Store(yes, flag)
        f.Exit(block)
        f.c.SetPackageInitFuncIds(initializer.id, f.pkg.literalInit)
        let decoded = Phase5BRoundTrip(f.Finish().ToWirePackage())
        let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
        let options = GlobalOptions()
        options.sancovOption.tracePCGuard = true
        @Assert(ArenaSanitizerCoverage(options).RunOnPackage(pkg, BasicDiagnosticEngine()))
        let out = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
        @Expect(out.globals.size, decoded.globals.size + 1)
        let body = Phase5BFunctionNamed(out, "wireInstrumented").Freeze(verify: true)
        let counter = out.globals[1]
        let row = out.types.ReadGlobal(counter)
        @Expect(ArenaSymbolName(out.types, row.name), "sancov$_pc_guard")
        @Expect(row.initializerKind, 2u8)
        let exported = ChirArenaPackage.BuildFromWirePackage(out)
        exported.RebuildGlobalUses()
        @Expect(exported.globalUses[counter].any({ use => use[0] == body.FunctionId() }))
    }

    @TestCase
    public func runtimeCheckersFollowDirectCallsAndDeduplicateReports(): Unit {
        let f = Phase5BFixture()
        let (root, block) = f.Define("constrained")
        let (callee, entry) = f.Define("callee")
        root.EnableAttr(Attribute.NO_HEAP_ALLOC)
        root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        block.Apply(f.c.GetUnitTy(), callee)
        let cycle = entry.Apply(f.c.GetUnitTy(), root)
        let sources = BasicSourceManager()
        let path = "arena_runtime_checks.cj"
        let file = UInt32(sources.AddSource(path, "constrained()"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 14))
        entry.Locate(cycle, loc)
        root.SetLocation(loc)
        var rootRow = f.c.ReadFunction(root.id)
        rootRow.propLoc = f.c.EncodeFunctionLocation(loc)
        f.c.SetFunction(root.id, rootRow)
        callee.SetLocation(loc)
        var calleeRow = f.c.ReadFunction(callee.id)
        calleeRow.propLoc = f.c.EncodeFunctionLocation(loc)
        f.c.SetFunction(callee.id, calleeRow)
        let (unrelated, other) = f.Define("unrelated")
        f.Exit(other)
        f.Exit(block)
        f.Exit(entry)
        let arena = f.Finish()
        let body = Phase5BBody(arena, callee).Freeze(verify: true)
        let id = callee.id
        let outside = unrelated.id
        let expr = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let arenaDiag = BasicDiagnosticEngine()
        arenaDiag.SetSourceManager(sources)
        let arenaHeap = ArenaNoHeapAllocChecker(arenaDiag)
        arenaHeap.RunOnPackage(arena)
        let arenaBarrierDiag = BasicDiagnosticEngine()
        arenaBarrierDiag.SetSourceManager(sources)
        let arenaBarrier = ArenaNoWriteBarrierRecChecker(arenaBarrierDiag)
        arenaBarrier.RunOnPackage(arena)
        for (_ in 0..2) {
            arenaHeap.CheckFunction(id, Some(expr), "allocation")
            arenaBarrier.CheckFunction(id, Some(expr))
        }
        arenaHeap.CheckFunction(outside, None, "allocation")
        arenaBarrier.CheckFunction(outside, None)
        @Expect(arenaDiag.GetErrorCount(), 1)
        @Expect(arenaBarrierDiag.GetErrorCount(), 1)
    }

    @TestCase
    public func runtimeCheckersSkipDeclarationOnlyCalleesAndSortDeferredSitesByLocation(): Unit {
        let f = Phase5BFixture()
        let (root, entry) = f.Define("runtimeRoot")
        root.EnableAttr(Attribute.NO_HEAP_ALLOC)
        root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        let signature = f.c.GetFuncTy([], f.c.GetUnitTy())
        let declaration = f.b.Declare(signature, "declarationOnly", packageName: f.pkg.name)
        declaration.EnableAttr(Attribute.FAST_NATIVE)
        let (leaf, block) = f.Define("runtimeLeaf")
        let sources = BasicSourceManager()
        let path = "phase5b_runtime.cj"
        let file = UInt32(sources.AddSource(path, "one\ntwo\nthree\nfour\nfive\n"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 2))
        for (fn in [root, leaf, declaration]) {
            fn.SetLocation(loc)
            var fnRow = f.c.ReadFunction(fn.id)
            fnRow.propLoc = f.c.EncodeFunctionLocation(loc)
            f.c.SetFunction(fn.id, fnRow)
        }
        leaf.Annotate(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING,
            f.c.EncodeFunctionLocation(DebugLocation(path, file, Position(4, 1), Position(4, 2))))
        for (callee in [declaration, leaf]) {
            entry.Apply(f.c.GetUnitTy(), callee)
        }
        let later = block.Int(f.c.GetInt64Ty(), 1)
        block.Locate(later, DebugLocation(path, file, Position(2, 1), Position(2, 2)))
        block.body.SetExprAnnotations(block.emit.DefExpr(later), [ArenaAnnotationSlot(
            CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, block.emit.Encode(DebugLocation(path, file, Position(5, 1), Position(5, 2))))])
        let earlier = block.Int(f.c.GetInt64Ty(), 2)
        block.Locate(earlier, DebugLocation(path, file, Position(3, 1), Position(3, 2)))
        f.Exit(entry)
        f.Exit(block)
        let imported = f.Finish()
        let decoded = Phase5BRoundTrip(ArenaPhase5BWirePackage(imported))
        let rootId = Phase5BFunctionNamed(decoded, "runtimeRoot").FunctionId()
        var decodedRoot = decoded.types.ReadFunction(rootId)
        // CR01 serializes only FAST_NATIVE from the high function attributes.
        decodedRoot.attrHigh |= ArenaAttr(Attribute.NO_HEAP_ALLOC) | ArenaAttr(Attribute.NO_WRITE_BARRIER_REC)
        decoded.types.SetFunction(rootId, decodedRoot)
        for (pkg in [imported, ChirArenaPackage.BuildFromWirePackage(decoded)]) {
            let wire = pkg.ToWirePackage()
            let body = Phase5BFunctionNamed(wire, "runtimeLeaf")
            let id = body.FunctionId()
            let declId = Phase5BFunctionNamed(wire, "declarationOnly").FunctionId()
            let first = body.ReadBlock(Phase5BEntry(body)).firstExpr
            let second = body.ReadLink(first).next
            let heapDiag = BasicDiagnosticEngine()
            heapDiag.SetSourceManager(sources)
            let heap = ArenaNoHeapAllocChecker(heapDiag)
            let barrierDiag = BasicDiagnosticEngine()
            barrierDiag.SetSourceManager(sources)
            let barrier = ArenaNoWriteBarrierRecChecker(barrierDiag)
            heap.RunOnPackage(pkg)
            barrier.RunOnPackage(pkg)
            heap.BeginDeferredReports()
            barrier.BeginDeferredReports()
            heap.CheckFunction(declId, None, "allocation")
            barrier.CheckFunction(declId, None)
            heap.CheckFunction(id, None, "allocation")
            barrier.CheckFunction(id, None)
            for (site in [first, second]) {
                heap.CheckFunction(id, Some(site), "allocation")
                barrier.CheckFunction(id, Some(site))
            }
            heap.FlushDeferredReports()
            barrier.FlushDeferredReports()
            for (diag in [heapDiag, barrierDiag]) {
                @Expect(diag.GetErrorCount(), 3)
                let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
                @Expect(reports.map({ report => report.GetBegin().line }), [5i64, 4i64, 3i64])
            }
        }
    }
}
