package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList

// `Pair { count: Int64; child: Ref<Child> }` held by `Holder`: the smallest
// aggregate whose slot has to stay visible to the stack maps.
class AggregateSlotIR {
    let ir = OptIR("sroa_aggregate")
    let int: ChirTypeId
    let child: ChirTypeId
    let pairDef: DefId
    let pair: ChirTypeId
    let holderDef: DefId
    let holder: ChirTypeId

    init() {
        int = ir.types.GetInt64Ty()
        let childDef = ir.Nominal(CustomDefKind.TYPE_CLASS, ir.pkg.name, "Child", source: "Child")
        let childTy = ir.types.GetClassTy(childDef, [])
        ir.SetNominalType(childDef, childTy)
        child = ir.types.GetRefTy(childTy)
        pairDef = ir.Nominal(CustomDefKind.TYPE_STRUCT, ir.pkg.name, "Pair", source: "Pair")
        pair = ir.types.GetStructTy(pairDef, [])
        ir.SetNominalType(pairDef, pair)
        ir.Field(pairDef, "count", int)
        ir.Field(pairDef, "child", child)
        holderDef = ir.Nominal(CustomDefKind.TYPE_CLASS, ir.pkg.name, "Holder", source: "Holder")
        holder = ir.types.GetClassTy(holderDef, [])
        ir.SetNominalType(holderDef, holder)
        ir.Field(holderDef, "pair", pair)
    }

    func Ref(ty: ChirTypeId): ChirTypeId { ir.types.GetRefTy(ty) }

    func Declare(params: Array<ChirTypeId>, result: ChirTypeId): OptFn {
        ir.Declare(ir.types.GetFuncTy(params, result), "caller")
    }
}

@Test
class ArenaSroaAggregateSlotsTest {
    private func Exprs(caller: OptFn, kind: ExprKind): Array<ExprId> {
        let found = ArrayList<ExprId>()
        let body = caller.body
        for (expr in 0..body.ExprCount() where !body.IsDeleted(expr) && ArenaKind(body, expr) == kind) {
            found.add(expr)
        }
        return found.toArray()
    }

    private func CheckUnchanged(caller: OptFn): Unit {
        caller.Verify()
        let epoch = caller.body.MutationEpoch()
        @Expect(ArenaScalarReplacement.Run(caller.body), 0)
        caller.Verify()
        @Expect(caller.body.MutationEpoch(), epoch)
    }

    // The only storage left is one entry slot of exactly the aggregate's type.
    private func CheckOneSlot(caller: OptFn, entry: OptBlock, ty: ChirTypeId): ValId {
        caller.Verify()
        let allocs = Exprs(caller, ExprKind.ALLOCATE)
        @Assert(allocs.size, 1)
        @Expect(ArenaPayloadType(caller.body, allocs[0]), ty)
        @Expect(caller.body.ReadLink(allocs[0]).parent, entry.id)
        @Expect(Exprs(caller, ExprKind.FIELD).size, 0)
        return caller.body.ReadExpr(allocs[0]).result
    }

    @TestCase
    func StructWithReferenceKeepsOneTypedSlotAcrossDiamond(): Unit {
        let f = AggregateSlotIR()
        let caller = f.Declare([f.ir.types.GetBoolTy(), f.pair, f.child], f.pair)
        let root = caller.Group()
        let entry = root.Block()
        let update = root.Block()
        let join = root.Block()
        let owner = entry.Allocate(f.Ref(f.holder), f.holder)
        entry.emit.CreateStoreElementRef(caller.Param(1), owner, [0], entry.id)
        entry.Branch(caller.Param(0), update, join)
        update.emit.CreateStoreElementRef(caller.Param(2), owner, [0, 1], update.id)
        update.Jump(join)
        let exit = join.Exit(value: Some(join.emit.CreateField(f.pair, owner, [0], join.id)))
        f.ir.Finish()
        caller.Verify()

        @Assert(ArenaScalarReplacement.Run(caller.body), 1)
        let slot = CheckOneSlot(caller, entry, f.pair)
        let body = caller.body
        let whole = Exprs(caller, ExprKind.STORE)
        @Assert(whole.size, 1)
        @Expect(body.Operand(whole[0], 0), caller.Param(1).id)
        @Expect(body.Operand(whole[0], 1), slot)
        @Expect(body.ReadLink(whole[0]).parent, entry.id)
        // The reference is written through the typed slot, not through a cast.
        let partial = Exprs(caller, ExprKind.STORE_ELEMENT_REF)
        @Assert(partial.size, 1)
        @Expect(body.Operand(partial[0], 0), caller.Param(2).id)
        @Expect(body.Operand(partial[0], 1), slot)
        let path = body.Payload(partial[0])
        @Assert(path.len, 1u32)
        @Expect(body.WordAt(path, 0), 1u64)
        @Expect(body.ReadLink(partial[0]).parent, update.id)
        let load = body.ReadValue(body.Operand(exit, 0)).defExpr
        @Expect(ArenaKind(body, load), ExprKind.LOAD)
        @Expect(body.Operand(load, 0), slot)
    }

    @TestCase
    func ChainedMemberAddressReadsTheSlot(): Unit {
        let f = AggregateSlotIR()
        let caller = f.Declare([f.ir.types.GetBoolTy(), f.pair], f.child)
        let root = caller.Group()
        let entry = root.Block()
        let left = root.Block()
        let right = root.Block()
        let owner = entry.Allocate(f.Ref(f.holder), f.holder)
        entry.emit.CreateStoreElementRef(caller.Param(1), owner, [0], entry.id)
        let whole = entry.emit.CreateGetElementRef(f.Ref(f.pair), owner, [0], entry.id)
        entry.Branch(caller.Param(0), left, right)
        let member = left.emit.CreateGetElementRef(f.Ref(f.child), whole, [1], left.id)
        let exit = left.Exit(value: Some(left.Load(f.child, member)))
        right.Exit(value: Some(right.emit.CreateField(f.child, owner, [0, 1], right.id)))
        f.ir.Finish()
        caller.Verify()

        @Assert(ArenaScalarReplacement.Run(caller.body), 1)
        let slot = CheckOneSlot(caller, entry, f.pair)
        let body = caller.body
        let load = body.ReadValue(body.Operand(exit, 0)).defExpr
        @Assert(ArenaKind(body, load), ExprKind.LOAD)
        let address = body.ReadValue(body.Operand(load, 0))
        @Expect(address.typeId, f.Ref(f.child))
        @Expect(ArenaKind(body, address.defExpr), ExprKind.GET_ELEMENT_REF)
        @Expect(body.Operand(address.defExpr, 0), slot)
    }

    @TestCase
    func LoopAllocationStoresTheAggregateEveryIteration(): Unit {
        let f = AggregateSlotIR()
        let bool = f.ir.types.GetBoolTy()
        let caller = f.Declare([bool, f.pair, f.child], f.pair)
        let root = caller.Group()
        let entry = root.Block()
        let loop = root.Block()
        let update = root.Block()
        let latch = root.Block()
        let done = root.Block()
        entry.Jump(loop)
        let owner = loop.Allocate(f.Ref(f.holder), f.holder)
        loop.emit.CreateStoreElementRef(caller.Param(1), owner, [0], loop.id)
        loop.Branch(caller.Param(0), update, latch)
        update.emit.CreateStoreElementRef(caller.Param(2), owner, [0, 1], update.id)
        update.Jump(latch)
        let last = latch.emit.CreateField(f.pair, owner, [0], latch.id)
        latch.Branch(caller.Param(0), loop, done)
        done.Exit(value: Some(last))
        f.ir.Finish()
        caller.Verify()

        @Assert(ArenaScalarReplacement.Run(caller.body), 1)
        let slot = CheckOneSlot(caller, entry, f.pair)
        let stores = Exprs(caller, ExprKind.STORE)
        @Assert(stores.size, 1)
        @Expect(caller.body.Operand(stores[0], 1), slot)
        @Expect(caller.body.ReadLink(stores[0]).parent, loop.id)
    }

    // Escape analysis does not separate a box from the references in its payload.
    @TestCase
    func BoxedAggregateStays(): Unit {
        let f = AggregateSlotIR()
        let caller = f.Declare([f.ir.types.GetBoolTy(), f.pair], f.child)
        let root = caller.Group()
        let entry = root.Block()
        let left = root.Block()
        let right = root.Block()
        let boxed = entry.emit.CreateBox(f.ir.types.GetBoxTy(f.pair), caller.Param(1), entry.id)
        entry.Branch(caller.Param(0), left, right)
        for (block in [left, right]) {
            let payload = block.emit.CreateUnBoxToRef(f.Ref(f.pair), boxed, block.id)
            let member = block.emit.CreateGetElementRef(f.Ref(f.child), payload, [1], block.id)
            block.Exit(value: Some(block.Load(f.child, member)))
        }
        f.ir.Finish()
        CheckUnchanged(caller)
    }

    // The input is computed in the loop header, the object lives in the body.
    @TestCase
    func DominatingInputForwardsWithoutAnySlot(): Unit {
        let f = AggregateSlotIR()
        let bool = f.ir.types.GetBoolTy()
        let caller = f.Declare([bool, f.int], f.int)
        let root = caller.Group()
        let entry = root.Block()
        let header = root.Block()
        let step = root.Block()
        let done = root.Block()
        let pointTy = f.ir.types.GetTupleTy([f.int, f.int])
        entry.Jump(header)
        let sum = header.Binary(ExprKind.ADD, f.int, caller.Param(1), caller.Param(1))
        header.Branch(caller.Param(0), step, done)
        let point = step.Allocate(f.Ref(pointTy), pointTy)
        step.emit.CreateStoreElementRef(sum, point, [0], step.id)
        let read = step.emit.CreateField(f.int, point, [0], step.id)
        let twice = step.Binary(ExprKind.ADD, f.int, read, read)
        step.Jump(header)
        done.Exit(value: Some(sum))
        f.ir.Finish()
        caller.Verify()

        @Assert(ArenaScalarReplacement.Run(caller.body), 1)
        caller.Verify()
        @Expect(Exprs(caller, ExprKind.ALLOCATE).size, 0)
        let use = caller.body.ReadValue(twice.id).defExpr
        @Expect(caller.body.Operand(use, 0), sum.id)
        @Expect(caller.body.Operand(use, 1), sum.id)
    }

    // `initialize` writes on the way to the join; `touch` adds uses of the owner.
    private func Diamond(f: AggregateSlotIR, params: Array<ChirTypeId>,
        initialize: (OptFn, OptBlock, OptBlock, IrVal) -> Unit,
        touch!: (OptFn, OptBlock, IrVal) -> Unit = { _, _, _ => () }): OptFn {
        let all = ArrayList<ChirTypeId>([f.ir.types.GetBoolTy(), f.pair, f.int, f.child])
        for (ty in params) { all.add(ty) }
        let caller = f.Declare(all.toArray(), f.pair)
        let root = caller.Group()
        let entry = root.Block()
        let left = root.Block()
        let join = root.Block()
        let owner = entry.Allocate(f.Ref(f.holder), f.holder)
        initialize(caller, entry, left, owner)
        touch(caller, left, owner)
        entry.Branch(caller.Param(0), left, join)
        left.Jump(join)
        join.Exit(value: Some(join.emit.CreateField(f.pair, owner, [0], join.id)))
        return caller
    }

    private func StoreFirst(caller: OptFn, entry: OptBlock, _: OptBlock, owner: IrVal): Unit {
        entry.emit.CreateStoreElementRef(caller.Param(1), owner, [0], entry.id)
    }

    // The counterexamples below differ from this rewrite in one property each.
    @TestCase
    func DiamondWithAWholeStoreFirstIsRewritten(): Unit {
        let f = AggregateSlotIR()
        let caller = Diamond(f, [], StoreFirst)
        f.ir.Finish()
        caller.Verify()
        @Expect(ArenaScalarReplacement.Run(caller.body), 1)
        caller.Verify()
        @Expect(Exprs(caller, ExprKind.FIELD).size, 0)
    }

    @TestCase
    func AggregateMissingAStoreOnOnePathStays(): Unit {
        let f = AggregateSlotIR()
        let caller = Diamond(f, [], { caller, _, left, owner =>
            left.emit.CreateStoreElementRef(caller.Param(1), owner, [0], left.id)
        })
        f.ir.Finish()
        CheckUnchanged(caller)
    }

    @TestCase
    func AggregateInitializedByPartsStays(): Unit {
        let f = AggregateSlotIR()
        let caller = Diamond(f, [], { caller, entry, _, owner =>
            entry.emit.CreateStoreElementRef(caller.Param(2), owner, [0, 0], entry.id)
            entry.emit.CreateStoreElementRef(caller.Param(3), owner, [0, 1], entry.id)
        })
        f.ir.Finish()
        CheckUnchanged(caller)
    }

    @TestCase
    func AggregateReadBeforeTheLoopStoresItStays(): Unit {
        let f = AggregateSlotIR()
        let caller = f.Declare([f.ir.types.GetBoolTy(), f.pair], f.pair)
        let root = caller.Group()
        let entry = root.Block()
        let header = root.Block()
        let step = root.Block()
        let done = root.Block()
        let owner = entry.Allocate(f.Ref(f.holder), f.holder)
        entry.Jump(header)
        let seen = header.emit.CreateField(f.pair, owner, [0], header.id)
        header.Branch(caller.Param(0), step, done)
        step.emit.CreateStoreElementRef(caller.Param(1), owner, [0], step.id)
        step.Jump(header)
        done.Exit(value: Some(seen))
        f.ir.Finish()
        CheckUnchanged(caller)
    }

    @TestCase
    func AggregateWiderThanTheSlotLimitStays(): Unit {
        let f = AggregateSlotIR()
        for (i in 2..ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION + 1) {
            f.ir.Field(f.pairDef, "extra" + i.toString(), f.int)
        }
        let caller = Diamond(f, [], StoreFirst)
        f.ir.Finish()
        CheckUnchanged(caller)
    }

    @TestCase
    func EscapingOwnerOfAnAggregateStays(): Unit {
        for (route in 0..4) {
            let f = AggregateSlotIR()
            let ref = f.Ref(f.holder)
            let unit = f.ir.types.GetUnitTy()
            let global = f.ir.Global(f.Ref(ref), "sink")
            let unknown = f.ir.Declare(f.ir.types.GetFuncTy([ref], unit), "unknown")
            let outerDef = f.ir.Nominal(CustomDefKind.TYPE_CLASS, f.ir.pkg.name, "Outer", source: "Outer")
            let outer = f.ir.types.GetClassTy(outerDef, [])
            f.ir.SetNominalType(outerDef, outer)
            f.ir.Field(outerDef, "holder", ref)
            let caller = Diamond(f, [f.Ref(outer)], StoreFirst, touch: { caller, left, owner =>
                match (route) {
                    case 0 => left.Store(owner, global)
                    case 1 => left.Apply(unit, unknown, args: [owner])
                    case 2 => left.emit.CreateStoreElementRef(owner, caller.Param(4), [0], left.id)
                    case _ =>
                        // Published by an object that itself escapes afterwards.
                        let parent = left.Allocate(f.Ref(outer), outer)
                        left.emit.CreateStoreElementRef(owner, parent, [0], left.id)
                        left.emit.CreateStoreElementRef(left.Load(ref, left.emit.CreateGetElementRef(f.Ref(ref),
                            parent, [0], left.id)), caller.Param(4), [0], left.id)
                }
                ()
            })
            f.ir.Finish()
            caller.Verify()
            ArenaScalarReplacement.Run(caller.body)
            caller.Verify()
            // The owner is still a heap object and is still read as one.
            let owners = Exprs(caller, ExprKind.ALLOCATE).filter({ alloc =>
                ArenaPayloadType(caller.body, alloc) == f.holder
            })
            @Expect(owners.size, 1)
            @Expect(Exprs(caller, ExprKind.FIELD).size, 1)
        }
    }

    // The object of one iteration is still read in the next one.
    @TestCase
    func LoopCarriedOwnerOfAnAggregateStays(): Unit {
        let f = AggregateSlotIR()
        let ref = f.Ref(f.holder)
        let caller = f.Declare([f.ir.types.GetBoolTy(), f.pair, ref], f.pair)
        let root = caller.Group()
        let entry = root.Block()
        let loop = root.Block()
        let latch = root.Block()
        let done = root.Block()
        let carried = entry.Allocate(f.Ref(ref), ref)
        entry.Store(caller.Param(2), carried)
        entry.Jump(loop)
        let previous = loop.Load(ref, carried)
        let seen = loop.emit.CreateField(f.pair, previous, [0], loop.id)
        let owner = loop.Allocate(ref, f.holder)
        loop.emit.CreateStoreElementRef(caller.Param(1), owner, [0], loop.id)
        loop.Store(owner, carried)
        loop.Jump(latch)
        latch.emit.CreateStoreElementRef(seen, owner, [0], latch.id)
        latch.Branch(caller.Param(0), loop, done)
        done.Exit(value: Some(seen))
        f.ir.Finish()
        caller.Verify()
        ArenaScalarReplacement.Run(caller.body)
        caller.Verify()
        let owners = Exprs(caller, ExprKind.ALLOCATE).filter({ alloc =>
            ArenaPayloadType(caller.body, alloc) == f.holder
        })
        @Expect(owners.size, 1)
    }

    @TestCase
    func ReturnedOwnerOfAnAggregateStays(): Unit {
        let f = AggregateSlotIR()
        let ref = f.Ref(f.holder)
        let caller = f.Declare([f.pair], ref)
        let root = caller.Group()
        let entry = root.Block()
        let next = root.Block()
        let owner = entry.Allocate(ref, f.holder)
        entry.Jump(next)
        next.emit.CreateStoreElementRef(caller.Param(0), owner, [0], next.id)
        next.Exit(value: Some(owner))
        f.ir.Finish()
        CheckUnchanged(caller)
    }

    @TestCase
    func FinalizableOwnerOfAnAggregateStays(): Unit {
        let f = AggregateSlotIR()
        let finalize = f.ir.Declare(f.ir.types.GetFuncTy([], f.ir.types.GetUnitTy()), "finalize")
        finalize.SetFuncKind(FuncKind.FINALIZER)
        finalize.SetOwner(f.holderDef)
        f.ir.types.AddDefMethod(f.holderDef, finalize.id)
        let caller = Diamond(f, [], StoreFirst)
        f.ir.Finish()
        CheckUnchanged(caller)
    }

    @TestCase
    func ForeignLayoutAggregateStays(): Unit {
        let f = AggregateSlotIR()
        var row = f.ir.types.ReadDefinition(f.pairDef)
        row.isCStruct = true
        f.ir.types.SetDefinition(f.pairDef, row)
        let caller = Diamond(f, [], StoreFirst)
        f.ir.Finish()
        CheckUnchanged(caller)
    }
}
