package cjcj::chir.translate

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Direct lowering divides the source items into fixed chunks. The
// windows have to tile the item list in order for every batch size, so batching
// can change neither which items are lowered nor the order they are published in.
private func DirectBatchWindows(total: Int64, batch: Int64): ArrayList<(Int64, Int64)> {
    let out = ArrayList<(Int64, Int64)>()
    var lo = 0i64
    while (true) {
        let hi = ArenaDirectBatchEnd(lo, total, batch)
        out.add((lo, hi))
        lo = hi
        if (lo >= total) { break }
    }
    return out
}

@Test
class ArenaA2CDirectBatchTest {
    @TestCase
    func windowsTileItemsInOrder(): Unit {
        let totals: Array<Int64> = [0, 1, 2, 5, 1023, 1024, 1025, 4097]
        let batches: Array<Int64> = [1, 2, 3, 1024, 5000]
        for (total in totals) {
            for (batch in batches) {
                var expected = 0i64
                for ((lo, hi) in DirectBatchWindows(total, batch)) {
                    @Expect(lo, expected)
                    @Expect(hi - lo <= batch)
                    @Expect(hi > lo || total == 0)
                    expected = hi
                }
                @Expect(expected, total)
            }
        }
    }

    @TestCase
    func windowCountMatchesUnbatchedCoverage(): Unit {
        // One window when the batch covers the list, ceil(total / batch) otherwise.
        @Expect(DirectBatchWindows(0, ARENA_A2C_DIRECT_BATCH).size, 1)
        @Expect(DirectBatchWindows(ARENA_A2C_DIRECT_BATCH, ARENA_A2C_DIRECT_BATCH).size, 1)
        @Expect(DirectBatchWindows(ARENA_A2C_DIRECT_BATCH + 1, ARENA_A2C_DIRECT_BATCH).size, 2)
        @Expect(DirectBatchWindows(7, 2).size, 4)
    }

    @TestCase
    func nonPositiveBatchStillAdvances(): Unit {
        @Expect(ArenaDirectBatchEnd(0, 3, 0), 1)
        @Expect(ArenaDirectBatchEnd(2, 3, -4), 3)
        @Expect(DirectBatchWindows(3, 0).size, 3)
    }
}
