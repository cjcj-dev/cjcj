package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaRangeBitsTest {
    @TestCase
    func refinedJoinPreservesEffectiveBitsInEveryOrder(): Unit {
        let num = ArenaNumber(6) // UInt8
        let inputs = [ArenaInterval(0, 0), ArenaInterval(1, 1), ArenaInterval(4, 4)]
        func join(a: ArenaInterval, b: ArenaInterval): ArenaInterval {
            ArenaJoinFact(num, a, b, true, false)[0]
        }
        for (i in 0..3) {
            for (j in 0..3) {
                if (i == j) { continue }
                let a = inputs[i]
                let b = inputs[j]
                let c = inputs[3 - i - j]
                let left = join(join(a, b), c)
                @Expect(left.Same(join(a, join(b, c))))
                @Expect(left.Same(ArenaInterval(0, 4, 5)))
            }
        }
    }

    // acc = seed; while (flag) { acc = acc & (value & low) }. Returns the type,
    // acc at the loop header, and the reduction result inside the loop.
    private func Reduction(kind: TypeKind, seed: UInt64, low: UInt64): (ArenaNumber, ArenaInterval, ArenaInterval) {
        let f = OptPackageFixture()
        let ty = f.Ty(kind)
        let fn = f.Fn("reduction", params: [f.bool, ty])
        let addr = fn.Value(ArenaOptRef(f.types, ty))
        let start = ArenaOptLiteral(fn.body, ty, LiteralKind.INT, bits: seed)
        let mask = ArenaOptLiteral(fn.body, ty, LiteralKind.INT, bits: low)
        let header = fn.Block()
        let loop = fn.Block()
        let exit = fn.Block()
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: addr, payload: [UInt64(ty)])
        fn.body.AppendExpr(fn.entry, ExprKind.STORE, [start, addr])
        fn.Jump(fn.entry, header)
        let acc = fn.Value(ty)
        let atHeader = fn.body.AppendExpr(header, ExprKind.LOAD, [addr], result: acc)
        fn.body.AppendExpr(header, ExprKind.BRANCH, [fn.params[0], fn.Target(loop), fn.Target(exit)], payload: [0u64])
        let masked = fn.Value(ty)
        fn.body.AppendExpr(loop, ExprKind.BITAND, [fn.params[1], mask], result: masked, payload: [0u64])
        let next = fn.Value(ty)
        let reduce = fn.body.AppendExpr(loop, ExprKind.BITAND, [acc, masked], result: next, payload: [0u64])
        fn.body.AppendExpr(loop, ExprKind.STORE, [next, addr])
        fn.Jump(loop, header)
        fn.Exit(exit)
        fn.Verify()

        let flow = ArenaRangeAnalysis(fn.body)
        let observed = [ArenaInterval(1, 0), ArenaInterval(1, 0)]
        flow.Visit({ e =>
            if (e == atHeader) { observed[0] = flow.Range(acc) }
            if (e == reduce) { observed[1] = flow.Range(next) }
        })
        return (ArenaNumberFor(fn.body, acc), observed[0], observed[1])
    }

    @TestCase
    func disjointReductionFoldsAndKeepsZeroTripSeed(): Unit {
        let (num, header, reduced) = Reduction(TypeKind.TYPE_INT64, 0x1_0000_0000, 0xFF)
        @Expect(reduced.Single())
        @Expect(num.Bits(reduced.lo), 0u64)
        // The loop may run zero times, so the header still admits the seed.
        @Expect(num.PossibleBits(header), 0x1_0000_0000u64)
        @Expect(header.lo <= num.Rank(0x1_0000_0000) && num.Rank(0x1_0000_0000) <= header.hi)
    }

    @TestCase
    func overlappingReductionStaysUnknown(): Unit {
        let (_, _, reduced) = Reduction(TypeKind.TYPE_INT64, 0x1FF, 0xFF)
        @Expect(!reduced.Single())
    }

    @TestCase
    func negativeSeedsKeepTheirSignBit(): Unit {
        let negative = 0xFFFF_FFFF_FFFF_FFF0u64
        let (signed, header, reduced) = Reduction(TypeKind.TYPE_INT64, negative, 0x0F)
        @Expect(signed.Bits(reduced.lo), 0u64)
        @Expect(reduced.Single())
        // -16 stays inside the header range, below every non-negative rank.
        @Expect(header.lo <= signed.Rank(negative))
        @Expect(header.lo < signed.sign)
        @Expect((signed.PossibleBits(header) & negative), negative)

        let (unsigned, uheader, ureduced) = Reduction(TypeKind.TYPE_UINT64, negative, 0x0F)
        @Expect(ureduced.Single())
        @Expect(unsigned.Bits(ureduced.lo), 0u64)
        @Expect(uheader.hi, negative)
        @Expect(unsigned.PossibleBits(uheader), negative)
    }

    @TestCase
    func subWordTopDropsItsMask(): Unit {
        for (kind in [3u8, 8u8, 1u8, 6u8]) {
            let num = ArenaNumber(kind)
            let full = num.Normalize(ArenaInterval(0, num.mask, num.mask))
            @Expect(full.Same(num.Top()))
            // A sparse mask is still information and must survive.
            let sparse = num.Normalize(ArenaInterval(num.sign, num.sign + 0x41, 0x41))
            @Expect(sparse.possibleBits, 0x41u64)
            // Joining a sub-word Top keeps the canonical Top, as initial[i] does.
            let (joined, _) = ArenaJoinFact(num, sparse, num.Top(), true, false)
            @Expect(joined.Same(num.Top()))
        }
    }

    @TestCase
    func singletonNeverCarriesAMask(): Unit {
        let num = ArenaNumber(4)
        let five = num.Rank(5)
        // On an infeasible EQUAL edge the operand masks can exclude the value.
        let met = num.Normalize(ArenaInterval(five, five, 0b1010))
        @Expect(met.possibleBits, UInt64.Max)
        @Expect(num.PossibleBits(met), 5u64)
    }

    @TestCase
    func equalEdgeKeepsAnExactValueWithoutAMask(): Unit {
        let f = OptPackageFixture()
        let ty = f.Ty(TypeKind.TYPE_INT64)
        let fn = f.Fn("equal", params: [ty])
        let masked = fn.Value(ty)
        let mask = ArenaOptLiteral(fn.body, ty, LiteralKind.INT, bits: 5u64)
        let four = ArenaOptLiteral(fn.body, ty, LiteralKind.INT, bits: 4u64)
        fn.body.AppendExpr(fn.entry, ExprKind.BITAND, [fn.params[0], mask], result: masked, payload: [0u64])
        let condition = fn.Value(f.bool)
        fn.body.AppendExpr(fn.entry, ExprKind.EQUAL, [masked, four], result: condition, payload: [0u64])
        let yes = fn.Block()
        let no = fn.Block()
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [condition, fn.Target(yes), fn.Target(no)], payload: [0u64])
        fn.Exit(yes)
        fn.Exit(no)
        fn.Verify()

        let flow = ArenaRangeAnalysis(fn.body)
        let num = ArenaNumberFor(fn.body, masked)
        let onEqual = [num.Top()]
        flow.Visit({ expr =>
            if (fn.body.ReadLink(expr).parent == yes) { onEqual[0] = flow.Range(masked) }
        })
        @Expect(onEqual[0].Same(ArenaInterval(num.Rank(4), num.Rank(4))))
    }

    private func Changes(widen: Bool): Int64 {
        let num = ArenaNumber(4)
        let (start, _) = ArenaJoinFact(num, ArenaInterval(num.Rank(1), num.Rank(1)),
            ArenaInterval(num.Rank(1u64 << 62), num.Rank(1u64 << 62)), true, false)
        var fact = start
        var changes = 0
        // Every value stays inside the interval but sets a new bit.
        for (bit in 1..62) {
            let value = num.Rank(1u64 << UInt64(bit))
            let (next, _) = ArenaJoinFact(num, fact, ArenaInterval(value, value), true, widen)
            if (!next.Same(fact)) { changes++ }
            fact = next
        }
        return changes
    }

    @TestCase
    func backedgeWideningBoundsMaskGrowth(): Unit {
        @Expect(Changes(true) <= 1)
        // Forward edges keep the exact mask.
        @Expect(Changes(false), 61)
    }
}
