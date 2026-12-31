package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaTailRecursionTest {
    private func Build(accumulator!: Bool = false, wrapping!: Bool = true): (OptPackageFixture, OptBodyFixture) {
        let f = OptPackageFixture()
        let fn = f.Fn("tail", params: [f.int], ret: f.int)
        let body = fn.body
        let ret = fn.Value(ArenaOptRef(f.types, f.int))
        body.SetGroupParameters(body.RootGroup(), fn.params, returnValue: ret)
        let base = fn.Block()
        let recurse = fn.Block()
        let zero = ArenaOptLiteral(body, f.int, LiteralKind.INT)
        let one = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 1)
        let test = fn.Value(f.bool)
        body.AppendExpr(fn.entry, ExprKind.LE, [fn.params[0], one], result: test, payload: [0u64])
        body.AppendExpr(fn.entry, ExprKind.BRANCH, [test, fn.Target(base), fn.Target(recurse)], payload: [0u64])
        let baseValue = if (accumulator) { one } else { zero }
        body.AppendExpr(base, ExprKind.STORE, [baseValue, ret])
        body.AppendExpr(base, ExprKind.EXIT, [])
        let next = fn.Value(f.int)
        body.AppendExpr(recurse, ExprKind.SUB, [fn.params[0], one], result: next,
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
        let called = fn.Value(f.int)
        fn.Apply(recurse, fn.id, args: [next], result: called)
        if (accumulator) {
            let combined = fn.Value(f.int)
            body.AppendExpr(recurse, ExprKind.ADD, [called, fn.params[0]], result: combined,
                payload: [UInt64(OverflowStrategyIndex(if (wrapping) { OverflowStrategy.WRAPPING }
                    else { OverflowStrategy.THROWING }))])
            body.AppendExpr(recurse, ExprKind.STORE, [combined, ret])
        } else {
            body.AppendExpr(recurse, ExprKind.STORE, [called, ret])
        }
        body.AppendExpr(recurse, ExprKind.EXIT, [])
        fn.Verify()
        (f, fn)
    }

    @TestCase
    func recursiveTryApplyPreventsPartialRewrite(): Unit {
        let (f, fn) = Build()
        let body = fn.body
        body.Unfreeze()
        let entry = fn.Block()
        let handler = fn.Block()
        body.SetGroupEntry(fn.group, entry)
        body.AppendExpr(entry, ExprKind.TRY_APPLY, [fn.Ref(fn.id), fn.params[0], fn.Target(fn.entry), fn.Target(handler)],
            result: fn.Value(f.int), payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        fn.Exit(handler)
        fn.Verify()
        let before = Snapshot(body)
        @Expect(ArenaTailRecursion.RunOnPackage(f.pkg, 1), 0)
        @Expect(Snapshot(body), before)
    }

    @TestCase
    func entrySlotStaysOutsideLoopButClassAllocationRepeats(): Unit {
        let (f, fn) = Build()
        let body = fn.body
        body.Unfreeze()
        let first = body.ReadBlock(fn.entry).firstExpr
        let slot = body.ReadGroup(fn.group).returnValue
        let local = body.InsertBefore(first, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(f.int)])
        let cls = f.Nominal("Object")
        let obj = body.InsertBefore(first, ExprKind.ALLOCATE, [], result: fn.Value(ArenaOptRef(f.types, cls)),
            payload: [UInt64(cls)])
        fn.Verify()
        @Expect(ArenaTailRecursion.RunOnPackage(f.pkg, 1), 1)
        @Expect(body.ReadLink(local).parent, fn.entry)
        @Expect(body.ReadLink(obj).parent != fn.entry)
        @Expect(body.ReadLink(obj).parent, body.ReadLink(first).parent)
        fn.Verify()
    }

    @TestCase
    func accumulatorRejectsReloadAndRestorationOfReturnSlot(): Unit {
        let (f, fn) = Build(accumulator: true)
        let body = fn.body
        body.Unfreeze()
        let exit = fn.First(ExprKind.EXIT)
        let slot = body.ReadGroup(fn.group).returnValue
        let loaded = fn.Value(f.int)
        body.InsertBefore(exit, ExprKind.LOAD, [slot], result: loaded)
        body.InsertBefore(exit, ExprKind.STORE, [loaded, slot])
        fn.Verify()
        let before = Snapshot(body)
        @Expect(ArenaTailRecursion.RunOnPackage(f.pkg, 1), 0)
        @Expect(Snapshot(body), before)
    }

    @TestCase
    func directSelfTailCallBecomesBackEdge(): Unit {
        let (f, fn) = Build()
        @Expect(ArenaTailRecursion.RunOnPackage(f.pkg, 1), 1)
        @Expect(fn.Count(ExprKind.APPLY), 0)
        @Assert(fn.Count(ExprKind.GOTO) >= 1)
        fn.Verify()
    }

    @TestCase
    func wrappingAccumulatorBecomesLoopWithAccumulatorStorage(): Unit {
        let (f, fn) = Build(accumulator: true)
        @Expect(ArenaTailRecursion.RunOnPackage(f.pkg, 1), 1)
        @Expect(fn.Count(ExprKind.APPLY), 0)
        @Assert(fn.Count(ExprKind.LOAD) >= 2)
        fn.Verify()
    }

    @TestCase
    func potentiallyTrappingAccumulatorRemainsRecursive(): Unit {
        let (f, fn) = Build(accumulator: true, wrapping: false)
        @Expect(ArenaTailRecursion.RunOnPackage(f.pkg, 1), 0)
        @Expect(fn.Count(ExprKind.APPLY), 1)
        fn.Verify()
    }

    // f(n, k, same) = n <= 1 ? 1 : f(n - 1, k + k, same) op other, with either operand order.
    private func Accumulate(op: ExprKind, operandFirst: Bool, other: (OptBodyFixture, BlockId) -> ValId):
        (OptBodyFixture, ExprId) {
        let f = OptPackageFixture()
        let fn = f.Fn("accumulate", params: [f.int, f.int, f.int], ret: f.int)
        let body = fn.body
        let ret = fn.Value(ArenaOptRef(f.types, f.int))
        body.SetGroupParameters(body.RootGroup(), fn.params, returnValue: ret)
        let base = fn.Block()
        let recurse = fn.Block()
        let one = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 1)
        let wrapping = [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))]
        let test = fn.Value(f.bool)
        body.AppendExpr(fn.entry, ExprKind.LE, [fn.params[0], one], result: test, payload: [0u64])
        body.AppendExpr(fn.entry, ExprKind.BRANCH, [test, fn.Target(base), fn.Target(recurse)], payload: [0u64])
        body.AppendExpr(base, ExprKind.STORE, [one, ret])
        body.AppendExpr(base, ExprKind.EXIT, [])
        let next = fn.Value(f.int)
        body.AppendExpr(recurse, ExprKind.SUB, [fn.params[0], one], result: next, payload: wrapping)
        let doubled = fn.Value(f.int)
        body.AppendExpr(recurse, ExprKind.ADD, [fn.params[1], fn.params[1]], result: doubled, payload: wrapping)
        let called = fn.Value(f.int)
        fn.Apply(recurse, fn.id, args: [next, doubled, fn.params[2]], result: called)
        let operand = other(fn, recurse)
        let combined = fn.Value(f.int)
        body.AppendExpr(recurse, op, if (operandFirst) { [operand, called] } else { [called, operand] },
            result: combined, payload: wrapping)
        body.AppendExpr(recurse, ExprKind.STORE, [combined, ret])
        body.AppendExpr(recurse, ExprKind.EXIT, [])
        fn.Verify()
        @Expect(ArenaTailRecursion.RunOnPackage(f.pkg, 1), 1)
        @Expect(fn.Count(ExprKind.APPLY), 0)
        fn.Verify()
        // The accumulator update is the only store of a combined value in the recursive block.
        var update = ARENA_INVALID_ID
        var expr = body.ReadBlock(recurse).firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (ArenaKind(body, expr) == ExprKind.LOAD) { update = body.ReadLink(expr).next }
            expr = body.ReadLink(expr).next
        }
        @Assert(update != ARENA_INVALID_ID)
        @Assert(ArenaKind(body, update) == op)
        return (fn, update)
    }

    @TestCase
    func changingParameterOperandUsesTheValueOfThisIteration(): Unit {
        for (op in [ExprKind.ADD, ExprKind.MUL, ExprKind.BITAND, ExprKind.BITOR, ExprKind.BITXOR]) {
            for (operandFirst in [false, true]) {
                let (fn, update) = Accumulate(op, operandFirst, { fn, _ => fn.params[1] })
                let operand = fn.body.Operand(update, 1)
                @Assert(operand != fn.params[1])
                @Assert(ArenaKind(fn.body, fn.body.ReadValue(operand).defExpr) == ExprKind.LOAD)
            }
        }
    }

    @TestCase
    func unchangedParameterOperandIsKept(): Unit {
        for (operandFirst in [false, true]) {
            let (fn, update) = Accumulate(ExprKind.ADD, operandFirst, { fn, _ => fn.params[2] })
            @Assert(fn.body.Operand(update, 1) == fn.params[2])
        }
    }

    @TestCase
    func constantDefinedAfterTheCallPrecedesTheAccumulatorUpdate(): Unit {
        let (fn, update) = Accumulate(ExprKind.ADD, false, { fn, block =>
            let value = fn.Value(fn.body.ReadValue(fn.params[0]).typeId)
            fn.body.AppendExpr(block, ExprKind.CONSTANT,
                [ArenaOptLiteral(fn.body, fn.body.ReadValue(fn.params[0]).typeId, LiteralKind.INT, bits: 2)], result: value)
            value
        })
        let constant = fn.body.ReadValue(fn.body.Operand(update, 1)).defExpr
        var expr = constant
        while (expr != ARENA_INVALID_ID && expr != update) { expr = fn.body.ReadLink(expr).next }
        @Assert(expr == update)
    }

    // f(n) = n <= 1 ? n0 : <tail>, where `tail` gets the block and result of f(n - 1) and builds the rest.
    // Returns the number of rewritten calls. A refused function must be left as it was.
    private func Rewritten(kind: TypeKind, tail: (OptPackageFixture, OptBodyFixture, BlockId, ValId, ValId) -> Unit): Int64 {
        let f = OptPackageFixture()
        let ty = if (kind == TypeKind.TYPE_INT64) { f.int } else { f.Ty(kind) }
        let fn = f.Fn("tail", params: [f.int], ret: ty)
        let body = fn.body
        let ret = fn.Value(ArenaOptRef(f.types, ty))
        body.SetGroupParameters(body.RootGroup(), fn.params, returnValue: ret)
        let base = fn.Block()
        let recurse = fn.Block()
        let one = ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 1)
        let test = fn.Value(f.bool)
        body.AppendExpr(fn.entry, ExprKind.LE, [fn.params[0], one], result: test, payload: [0u64])
        body.AppendExpr(fn.entry, ExprKind.BRANCH, [test, fn.Target(base), fn.Target(recurse)], payload: [0u64])
        body.AppendExpr(base, ExprKind.STORE, [Literal(fn, ty), ret])
        fn.Exit(base)
        let next = fn.Value(f.int)
        body.AppendExpr(recurse, ExprKind.SUB, [fn.params[0], one], result: next, payload: Wrapping())
        let called = fn.Value(ty)
        fn.Apply(recurse, fn.id, args: [next], result: called)
        tail(f, fn, recurse, called, ret)
        fn.Verify()
        let before = Snapshot(body)
        let count = ArenaTailRecursion.RunOnPackage(f.pkg, 1)
        if (count == 0) { @Expect(Snapshot(body), before) } else { @Expect(fn.Count(ExprKind.APPLY), 0) }
        fn.Verify()
        return count
    }

    private func Wrapping(): Array<UInt64> { [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))] }

    private func Literal(fn: OptBodyFixture, ty: ChirTypeId): ValId {
        ArenaOptLiteral(fn.body, ty, if (IsInteger(fn.body.Types(), ty)) { LiteralKind.INT } else { LiteralKind.FLOAT })
    }

    private func Snapshot(body: ChirFuncArena): String {
        let text = StringBuilder()
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            let link = body.ReadLink(expr)
            text.append("${expr}:${body.ReadExpr(expr).kind}@${link.parent}>${link.next}")
            for (i in 0..body.OperandCount(expr)) { text.append(" ${body.Operand(expr, UInt32(i))}") }
            text.append("\n")
        }
        return text.toString()
    }

    private func Combine(fn: OptBodyFixture, block: BlockId, called: ValId, op!: ExprKind = ExprKind.ADD): ValId {
        let ty = fn.body.ReadValue(called).typeId
        let combined = fn.Value(ty)
        fn.body.AppendExpr(block, op, [called, Literal(fn, ty)], result: combined, payload: Wrapping())
        return combined
    }

    private func Effect(f: OptPackageFixture, fn: OptBodyFixture, block: BlockId): Unit {
        fn.Apply(block, f.Decl("effect", [], f.unit), result: fn.Value(f.unit))
    }

    // An expression that the loop may move the call across.
    private func Inert(fn: OptBodyFixture, block: BlockId, constant!: Bool): Unit {
        if (constant) {
            let ty = fn.body.ReadValue(fn.params[0]).typeId
            fn.body.AppendExpr(block, ExprKind.CONSTANT, [Literal(fn, ty)], result: fn.Value(ty))
        }
        fn.body.AppendExpr(block, ExprKind.DEBUGEXPR, [fn.params[0]], payload: [UInt64(ARENA_INVALID_ID)])
    }

    @TestCase
    func effectNextToTheCombineKeepsTheCall(): Unit {
        for (position in 0..3) {
            @Expect(Rewritten(TypeKind.TYPE_INT64, { f, fn, block, called, ret =>
                if (position == 0) { Effect(f, fn, block) }
                let combined = Combine(fn, block, called)
                if (position == 1) { Effect(f, fn, block) }
                fn.body.AppendExpr(block, ExprKind.STORE, [combined, ret])
                if (position == 2) { Effect(f, fn, block) }
                fn.Exit(block)
            }), 0)
        }
    }

    @TestCase
    func loadBetweenTheCallAndTheCombineKeepsTheCall(): Unit {
        @Expect(Rewritten(TypeKind.TYPE_INT64, { f, fn, block, called, ret =>
            fn.body.AppendExpr(block, ExprKind.LOAD, [ret], result: fn.Value(f.int))
            fn.body.AppendExpr(block, ExprKind.STORE, [Combine(fn, block, called), ret])
            fn.Exit(block)
        }), 0)
    }

    @TestCase
    func effectNextToTheReturnStoreKeepsTheCall(): Unit {
        for (position in 0..2) {
            @Expect(Rewritten(TypeKind.TYPE_INT64, { f, fn, block, called, ret =>
                if (position == 0) { Effect(f, fn, block) }
                fn.body.AppendExpr(block, ExprKind.STORE, [called, ret])
                if (position == 1) { Effect(f, fn, block) }
                fn.Exit(block)
            }), 0)
        }
    }

    @TestCase
    func returnInAnotherBlockKeepsTheCall(): Unit {
        @Expect(Rewritten(TypeKind.TYPE_INT64, { _, fn, block, called, ret =>
            let last = fn.Block()
            fn.Jump(block, last)
            fn.body.AppendExpr(last, ExprKind.STORE, [called, ret])
            fn.Exit(last)
        }), 0)
        for (combineFirst in [false, true]) {
            @Expect(Rewritten(TypeKind.TYPE_INT64, { _, fn, block, called, ret =>
                let last = fn.Block()
                let combined = if (combineFirst) { Combine(fn, block, called) } else { Combine(fn, last, called) }
                fn.Jump(block, last)
                fn.body.AppendExpr(last, ExprKind.STORE, [combined, ret])
                fn.Exit(last)
            }), 0)
        }
    }

    @TestCase
    func inertExpressionsDoNotStopTheRewrite(): Unit {
        for (accumulate in [false, true]) {
            @Expect(Rewritten(TypeKind.TYPE_INT64, { _, fn, block, called, ret =>
                Inert(fn, block, constant: accumulate)
                let value = if (accumulate) { Combine(fn, block, called) } else { called }
                if (accumulate) { Inert(fn, block, constant: false) }
                fn.body.AppendExpr(block, ExprKind.STORE, [value, ret])
                Inert(fn, block, constant: true)
                fn.Exit(block)
            }), 1)
        }
    }

    @TestCase
    func wrappingFloatAccumulatorRemainsRecursive(): Unit {
        for (kind in [TypeKind.TYPE_FLOAT16, TypeKind.TYPE_FLOAT32, TypeKind.TYPE_FLOAT64]) {
            for (op in [ExprKind.ADD, ExprKind.MUL]) {
                @Expect(Rewritten(kind, { _, fn, block, called, ret =>
                    fn.body.AppendExpr(block, ExprKind.STORE, [Combine(fn, block, called, op: op), ret])
                    fn.Exit(block)
                }), 0)
            }
        }
    }
}
