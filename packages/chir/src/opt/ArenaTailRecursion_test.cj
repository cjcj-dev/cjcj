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
}
