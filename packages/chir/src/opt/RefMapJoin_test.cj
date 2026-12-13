package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.testmacro.*

@Test
class RefMapJoinTest {
    private func Facts(left: UInt64, right: UInt64, reachLeft!: Bool = true): (ArenaConstCell, ArenaConstCell) {
        let f = OptPackageFixture()
        let word = f.Ty(TypeKind.TYPE_UINT64)
        let fn = f.Fn("join", params: [f.bool, word])
        let body = fn.body
        let addrType = ArenaOptRef(f.types, word)
        let first = fn.Value(addrType)
        let second = fn.Value(addrType)
        for (slot in [first, second]) {
            body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(word)])
        }

        let other = fn.Block()
        let origin = fn.Block()
        let join = fn.Block()
        if (reachLeft) {
            body.AppendExpr(fn.entry, ExprKind.BRANCH, [fn.params[0], fn.Target(origin), fn.Target(other)], payload: [0u64])
        } else {
            fn.Jump(fn.entry, other)
        }
        for ((block, bits) in [(origin, left), (other, right)]) {
            let literal = body.CreateValue(ARENA_LITERAL, word,
                meta: ArenaScalarConstant(f.types, word, LiteralKind.INT, bits))
            let stable = body.CreateValue(ARENA_LITERAL, word,
                meta: ArenaScalarConstant(f.types, word, LiteralKind.INT, 17))
            let incoming = if (bits == UInt64.Max) { fn.params[1] } else { literal }
            body.AppendExpr(block, ExprKind.STORE, [incoming, first])
            body.AppendExpr(block, ExprKind.STORE, [stable, second])
            fn.Jump(block, join)
        }
        let a = fn.Value(word)
        let b = fn.Value(word)
        body.AppendExpr(join, ExprKind.LOAD, [first], result: a)
        body.AppendExpr(join, ExprKind.LOAD, [second], result: b)
        fn.Exit(join)
        fn.Verify()
        let flow = ArenaConstAnalysis(body)
        return (flow.Value(a), flow.Value(b))
    }

    @TestCase
    func UnknownIsNotOverwrittenByIncomingConstant(): Unit {
        let (merged, independent) = Facts(UInt64.Max, 4)
        @Expect(merged.tag, ArenaConstCell.Top)
        @Expect(independent.value, 17u64)
    }

    @TestCase
    func ConflictingValuesLeaveIndependentAllocationStable(): Unit {
        let (merged, independent) = Facts(4, 9)
        @Expect(merged.tag, ArenaConstCell.Top)
        @Expect(independent.IsConstant())
        @Expect(independent.value, 17u64)
    }

    @TestCase
    func UnreachableInputDoesNotOverwriteFirstReachableValue(): Unit {
        let (merged, independent) = Facts(UInt64.Max, 9, reachLeft: false)
        @Expect(merged.IsConstant())
        @Expect(merged.value, 9u64)
        @Expect(independent.value, 17u64)
    }

    @TestCase
    func IdenticalIncomingValuesStayConstant(): Unit {
        let (merged, independent) = Facts(4, 4)
        @Expect(merged.IsConstant())
        @Expect(merged.value, 4u64)
        @Expect(independent.value, 17u64)
    }
}
