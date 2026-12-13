package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.ser.ArenaTestWireBytes
import cjcj::option.{GlobalOptions, OptimizationFlag}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaPerf6C2Test {
    @TestCase
    func simultaneousSlotsKeepIndependentFactsAtMergeAndOverwrite(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("I", interfaceDef: true)
        let a = f.Nominal("A", parents: [iface])
        let b = f.Nominal("B", parents: [iface])
        let virtual = f.Decl("run", [iface], f.int, owner: f.types.ReadType(iface).defId)
        for (cls in [a, b]) {
            let method = f.Decl("run", [cls], f.int, owner: f.types.ReadType(cls).defId)
            f.Table(cls, iface, virtual, method)
        }
        let fn = f.Fn("caller", params: [f.bool, a, b])
        let slots = Array<ValId>(2, { _ =>
            let addr = fn.Value(ArenaOptRef(f.types, iface))
            fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: addr, payload: [UInt64(iface)])
            addr
        })
        let left = fn.Block()
        let right = fn.Block()
        let merge = fn.Block()
        let asA = fn.Value(iface)
        let asB = fn.Value(iface)
        fn.body.AppendExpr(fn.entry, ExprKind.CLASS_STATIC_CAST, [fn.params[1]], result: asA)
        fn.body.AppendExpr(fn.entry, ExprKind.CLASS_STATIC_CAST, [fn.params[2]], result: asB)
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [fn.params[0], fn.Target(left), fn.Target(right)], payload: [0u64])
        for ((arm, source) in [(left, asA), (right, asB)]) {
            fn.body.AppendExpr(arm, ExprKind.STORE, [source, slots[0]])
            fn.body.AppendExpr(arm, ExprKind.STORE, [asA, slots[1]])
            fn.Jump(arm, merge)
        }
        let load = { slot: ValId =>
            let value = fn.Value(iface)
            fn.body.AppendExpr(merge, ExprKind.LOAD, [slot], result: value)
            value
        }
        let conflict = load(slots[0])
        let agreed = load(slots[1])
        fn.body.AppendExpr(merge, ExprKind.STORE, [agreed, slots[0]])
        fn.body.AppendExpr(merge, ExprKind.STORE, [asB, slots[1]])
        let copied = load(slots[0])
        let overwritten = load(slots[1])
        let call = fn.body.AppendExpr(merge, ExprKind.INVOKE, [fn.Ref(virtual), conflict], result: fn.Value(f.int),
            payload: [0u64, UInt64(iface), 0u64, 1u64, 0u64])
        fn.Exit(merge)
        fn.Verify()
        let flow = ArenaTypeAnalysis(fn.body)
        @Expect(flow.ConcreteType(conflict), ARENA_INVALID_ID)
        @Expect(flow.ConcreteType(agreed), a)
        @Expect(flow.ConcreteType(copied), a)
        @Expect(flow.ConcreteType(overwritten), b)
        @Expect(ArenaDevirtualization.RunOnPackage(f.pkg, closedWorld: true), 0)
        @Expect(!fn.body.IsDeleted(call))
    }

    private func ClosedWorld(jobs: Int64): Array<UInt8> {
        let f = OptPackageFixture()
        let root = f.Nominal("Root", interfaceDef: true)
        let middle = f.Nominal("Middle", interfaceDef: true, parents: [root])
        let leaf = f.Nominal("Leaf", parents: [middle])
        let slot = f.Decl("run", [root], f.int, owner: f.types.ReadType(root).defId)
        let method = f.Decl("run", [leaf], f.int, owner: f.types.ReadType(leaf).defId)
        f.Table(leaf, root, slot, method)
        let callers = Array<OptBodyFixture>(24, { i =>
            let fn = f.Fn("caller" + i.toString(), params: [root])
            fn.Invoke(slot, fn.params[0], root, fn.Value(f.int))
            fn.Exit(fn.entry)
            fn
        })
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, closedWorld: true, jobs: jobs), callers.size)
        for (fn in callers) {
            @Assert(fn.Count(ExprKind.APPLY), 1)
            let apply = fn.First(ExprKind.APPLY)
            @Assert(fn.body.ReadValue(fn.body.Operand(apply, 0)).meta, method)
        }
        return ArenaTestWireBytes(f.pkg)
    }

    @TestCase
    func parallelClosedWorldIncludesTransitiveImplementor(): Unit {
        @Expect(ClosedWorld(1), ClosedWorld(4))
    }

    @TestCase
    func rangeVisitsEachDiamondBlockOnce(): Unit {
        let f = OptPackageFixture()
        let depth = 24i64
        let fn = f.Fn("diamonds", params: Array<ChirTypeId>(depth, repeat: f.bool))
        let addr = fn.Value(ArenaOptRef(f.types, f.int))
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: addr, payload: [UInt64(f.int)])
        let zero = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT)
        let one = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)
        fn.body.AppendExpr(fn.entry, ExprKind.STORE, [zero, addr])
        var head = fn.entry
        for (i in 0..depth) {
            let left = fn.Block()
            let right = fn.Block()
            let merge = fn.Block()
            fn.body.AppendExpr(head, ExprKind.BRANCH, [fn.params[i], fn.Target(left), fn.Target(right)], payload: [0u64])
            fn.Jump(left, merge)
            let old = fn.Value(f.int)
            let next = fn.Value(f.int)
            fn.body.AppendExpr(right, ExprKind.LOAD, [addr], result: old)
            fn.body.AppendExpr(right, ExprKind.ADD, [old, one], result: next, payload: [0u64])
            fn.body.AppendExpr(right, ExprKind.STORE, [next, addr])
            fn.Jump(right, merge)
            head = merge
        }
        let result = fn.Value(f.int)
        let load = fn.body.AppendExpr(head, ExprKind.LOAD, [addr], result: result)
        fn.Exit(head)
        let flow = ArenaRangeAnalysis(fn.body)
        @Expect(fn.body.BlockCount(), 73u32)
        for (b in 0..fn.body.BlockCount()) { @Expect(flow.VisitCount(b), 1) }
        let observed = [ArenaInterval(1, 0)]
        flow.Visit({ e => if (e == load) { observed[0] = flow.Range(result) } })
        let num = ArenaNumberFor(fn.body, result)
        @Expect(observed[0].lo, num.Rank(0))
        @Expect(observed[0].hi, num.Rank(UInt64(depth)))
    }

    @TestCase
    func rangeKeepsBoundFromBothLoopBackedges(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("boundedLoop", params: [f.bool, f.bool])
        let addr = fn.Value(ArenaOptRef(f.types, f.int))
        let zero = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT)
        let one = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)
        let eight = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 8)
        let header = fn.Block()
        let b = fn.Block()
        let a = fn.Block()
        let c = fn.Block()
        let d = fn.Block()
        let exit = fn.Block()
        let branch = { from: BlockId, cond: ValId, yes: BlockId, no: BlockId =>
            fn.body.AppendExpr(from, ExprKind.BRANCH, [cond, fn.Target(yes), fn.Target(no)], payload: [0u64])
        }
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: addr, payload: [UInt64(f.int)])
        fn.body.AppendExpr(fn.entry, ExprKind.STORE, [zero, addr])
        fn.Jump(fn.entry, header)
        let i = fn.Value(f.int)
        let bounded = fn.Value(f.bool)
        fn.body.AppendExpr(header, ExprKind.LOAD, [addr], result: i)
        let check = fn.body.AppendExpr(header, ExprKind.LE, [i, eight], result: bounded, payload: [0u64])
        branch(header, fn.params[0], b, a)
        branch(b, fn.params[1], a, c)
        fn.body.AppendExpr(a, ExprKind.STORE, [eight, addr])
        fn.Jump(a, header)
        let less = fn.Value(f.bool)
        fn.body.AppendExpr(c, ExprKind.LT, [i, eight], result: less, payload: [0u64])
        branch(c, less, d, exit)
        let next = fn.Value(f.int)
        fn.body.AppendExpr(d, ExprKind.ADD, [i, one], result: next, payload: [0u64])
        fn.body.AppendExpr(d, ExprKind.STORE, [next, addr])
        fn.Jump(d, header)
        fn.Exit(exit)
        fn.Verify()

        let flow = ArenaRangeAnalysis(fn.body)
        let num = ArenaNumberFor(fn.body, i)
        let observed = [ArenaInterval(1, 0), ArenaInterval(1, 0)]
        flow.Visit({ e => if (e == check) {
            observed[0] = flow.Range(i)
            observed[1] = flow.Range(bounded)
        } })
        @Expect(num.Bits(observed[0].lo), 0u64)
        @Expect(num.Bits(observed[0].hi), 8u64)
        @Expect(observed[1].lo, 1u64)
        @Expect(observed[1].hi, 1u64)
    }

    @TestCase
    func rangeKeepsBoundInChainedLoops(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("chainedLoops", params: [f.bool])
        let addr = fn.Value(ArenaOptRef(f.types, f.int))
        let zero = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT)
        let one = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)
        let four = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 4)
        let header = fn.Block()
        let left = fn.Block()
        let right = fn.Block()
        let inc = fn.Block()
        let exit = fn.Block()
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: addr, payload: [UInt64(f.int)])
        fn.body.AppendExpr(fn.entry, ExprKind.STORE, [zero, addr])
        fn.Jump(fn.entry, header)
        fn.body.AppendExpr(header, ExprKind.BRANCH, [fn.params[0], fn.Target(left), fn.Target(right)], payload: [0u64])
        fn.body.AppendExpr(right, ExprKind.STORE, [one, addr])
        fn.Jump(right, header)

        let i = fn.Value(f.int)
        let bounded = fn.Value(f.bool)
        let less = fn.Value(f.bool)
        fn.body.AppendExpr(left, ExprKind.LOAD, [addr], result: i)
        let check = fn.body.AppendExpr(left, ExprKind.LE, [i, four], result: bounded, payload: [0u64])
        fn.body.AppendExpr(left, ExprKind.LT, [i, four], result: less, payload: [0u64])
        fn.body.AppendExpr(left, ExprKind.BRANCH, [less, fn.Target(inc), fn.Target(exit)], payload: [0u64])
        let next = fn.Value(f.int)
        fn.body.AppendExpr(inc, ExprKind.ADD, [i, one], result: next, payload: [0u64])
        fn.body.AppendExpr(inc, ExprKind.STORE, [next, addr])
        fn.Jump(inc, left)
        fn.Exit(exit)
        fn.Verify()

        let flow = ArenaRangeAnalysis(fn.body)
        let num = ArenaNumberFor(fn.body, i)
        let observed = [ArenaInterval(1, 0), ArenaInterval(1, 0)]
        flow.Visit({ e => if (e == check) {
            observed[0] = flow.Range(i)
            observed[1] = flow.Range(bounded)
        } })
        @Expect(num.Bits(observed[0].lo), 0u64)
        @Expect(num.Bits(observed[0].hi), 4u64)
        @Expect(observed[1].lo, 1u64)
        @Expect(observed[1].hi, 1u64)
    }

    @TestCase
    func rangeDropsStrictEdgeAfterLoopTightensUInt64Bound(): Unit {
        let f = OptPackageFixture()
        let u64 = f.Ty(TypeKind.TYPE_UINT64)
        let fn = f.Fn("strictEdge", params: [u64, u64, f.bool])
        let x = fn.params[0]
        let y = fn.params[1]
        let zero = ArenaOptLiteral(fn.body, u64, LiteralKind.INT)
        let one = ArenaOptLiteral(fn.body, u64, LiteralKind.INT, bits: 1)
        let eight = ArenaOptLiteral(fn.body, u64, LiteralKind.INT, bits: 8)
        let compare = { block: BlockId, kind: ExprKind, lhs: ValId, rhs: ValId =>
            let cond = fn.Value(f.bool)
            fn.body.AppendExpr(block, kind, [lhs, rhs], result: cond, payload: [0u64])
            cond
        }
        let branch = { from: BlockId, cond: ValId, yes: BlockId, no: BlockId =>
            fn.body.AppendExpr(from, ExprKind.BRANCH, [cond, fn.Target(yes), fn.Target(no)], payload: [0u64])
        }
        let header = fn.Block()
        let step = fn.Block()
        let reset = fn.Block()
        let inc = fn.Block()
        let exit = fn.Block()
        let checkSaved = fn.Block()
        let impossible = fn.Block()
        let witness = fn.Block()
        let feasible = fn.Block()
        let done = fn.Block()
        let addr = fn.Value(ArenaOptRef(f.types, u64))
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: addr, payload: [UInt64(u64)])
        fn.body.AppendExpr(fn.entry, ExprKind.STORE, [zero, addr])
        let saved = compare(fn.entry, ExprKind.LT, x, y)
        branch(fn.entry, compare(fn.entry, ExprKind.LE, y, one), header, done)

        let i = fn.Value(u64)
        let load = fn.body.AppendExpr(header, ExprKind.LOAD, [addr], result: i)
        branch(header, compare(header, ExprKind.LT, i, eight), step, exit)
        branch(step, fn.params[2], reset, inc)
        fn.body.AppendExpr(reset, ExprKind.STORE, [eight, addr])
        fn.Jump(reset, header)
        let next = fn.Value(u64)
        fn.body.AppendExpr(inc, ExprKind.ADD, [i, one], result: next, payload: [0u64])
        fn.body.AppendExpr(inc, ExprKind.STORE, [next, addr])
        fn.Jump(inc, header)

        let limit = fn.Value(u64)
        let sub = fn.body.AppendExpr(exit, ExprKind.SUB, [i, eight], result: limit, payload: [0u64])
        branch(exit, compare(exit, ExprKind.LE, y, limit), checkSaved, done)
        let check = branch(checkSaved, saved, impossible, feasible)
        branch(impossible, compare(impossible, ExprKind.EQUAL, y, zero), witness, done)
        fn.Exit(witness)
        fn.Exit(feasible)
        fn.Exit(done)
        fn.Verify()

        let flow = ArenaRangeAnalysis(fn.body)
        @Expect(flow.VisitCount(impossible) > 0)
        @Expect(flow.IsReachable(checkSaved))
        @Expect(flow.IsReachable(feasible))
        @Expect(!flow.IsReachable(impossible))
        @Expect(!flow.IsReachable(witness))
        flow.Visit({ e =>
            if (e == load) {
                @Expect(flow.Range(i).lo, 0u64)
                @Expect(flow.Range(i).hi, 8u64)
            } else if (e == sub) {
                @Expect(flow.Range(i).lo, 8u64)
                @Expect(flow.Range(i).hi, 8u64)
            } else if (e == check) {
                @Expect(flow.Range(saved).lo, 0u64)
                @Expect(flow.Range(saved).hi, 1u64)
                @Expect(flow.Range(y).lo, 0u64)
                @Expect(flow.Range(y).hi, 0u64)
            }
        })
    }

    @TestCase
    func rangeDropsStrictEdgesAtInt64Limits(): Unit {
        for ((op, bound) in [(ExprKind.LT, Int64.Min), (ExprKind.GT, Int64.Max)]) {
            let f = OptPackageFixture()
            let fn = f.Fn("signedLimit", params: [f.int])
            let limit = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: BCHIRUInt64FromCell(bound))
            let cond = fn.Value(f.bool)
            let impossible = fn.Block()
            let feasible = fn.Block()
            fn.body.AppendExpr(fn.entry, op, [fn.params[0], limit], result: cond, payload: [0u64])
            fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [cond, fn.Target(impossible), fn.Target(feasible)],
                payload: [0u64])
            fn.Exit(impossible)
            fn.Exit(feasible)
            fn.Verify()
            let flow = ArenaRangeAnalysis(fn.body)
            @Expect(!flow.IsReachable(impossible))
            @Expect(flow.IsReachable(feasible))
        }
    }

    @TestCase
    func escapedScalarKeepsReachingStoresUntilClobbered(): Unit {
        for (differs in [false, true]) {
            let f = OptPackageFixture()
            let fn = f.Fn("caller", params: [f.bool])
            let refType = ArenaOptRef(f.types, f.int)
            let clobber = f.Decl("clobber", [refType], f.unit)
            let addr = fn.Value(refType)
            fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: addr, payload: [UInt64(f.int)])
            let left = fn.Block()
            let right = fn.Block()
            let merge = fn.Block()
            fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [fn.params[0], fn.Target(left), fn.Target(right)], payload: [0u64])
            for (arm in [left, right]) {
                let bits = if (differs && arm == right) { 9u64 } else { 7u64 }
                fn.body.AppendExpr(arm, ExprKind.STORE, [ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: bits), addr])
                fn.Jump(arm, merge)
            }
            let before = fn.Value(f.int)
            let after = fn.Value(f.int)
            fn.body.AppendExpr(merge, ExprKind.LOAD, [addr], result: before)
            fn.Apply(merge, clobber, args: [addr], result: fn.Value(f.unit))
            fn.body.AppendExpr(merge, ExprKind.LOAD, [addr], result: after)
            fn.Exit(merge)
            let facts = ArenaConstAnalysis(fn.body)
            if (differs) {
                @Expect(facts.Value(before).tag, ArenaConstCell.Top)
            } else {
                @Expect(facts.Value(before).tag, ArenaConstCell.Int)
                @Expect(facts.Value(before).value, 7u64)
            }
            @Expect(facts.Value(after).tag, ArenaConstCell.Top)
        }
    }

    @TestCase
    func parallelCleanupPublishesEveryChangedBody(): Unit {
        for (jobs in [1, 4]) {
            let f = CleanupFixture()
            for (_ in 0..96) { f.BranchOnNot(f.Body()) }
            f.pkg.RebuildGlobalUses()
            @Assert(f.pkg.funcUses.contains(f.never))
            let opts = GlobalOptions()
            opts.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION)
            ArenaRunConstantPropagation(f.pkg, jobs, opts: opts)
            for (id in 1u32..f.types.FunctionCount()) {
                let body = f.pkg.GetBody(id).getOrThrow()
                @Expect(body.ReadGroup(body.RootGroup()).blockLen, 1u32)
                @Expect(body.ReadBlock(2).group, ARENA_INVALID_ID)
            }
            @Expect(!f.pkg.funcUses.contains(f.never))
        }
    }
}
