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
}
