package cjcj::sema.TypeCheckExpr

import std.collection.ArrayList
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BodyNodeBudgetTest {
    @TestCase
    public func inFlightNodeBudgetCapsConcurrentLargeBodiesAndCompletesAllWork(): Unit {
        let sizes = [100, 100, 100, 3, 3, 3, 3, 3, 3]
        let scheduler = BodyNodeBudget(sizes, 100, 3)
        let rounds = [SyncCounter(3), SyncCounter(3)]
        let workers = ArrayList<Future<ArrayList<Int64>>>()
        for (_ in 0..3) {
            workers.add(spawn {
                let claimed = ArrayList<Int64>()
                while (let Some(index) <- scheduler.Claim()) {
                    try {
                        if (claimed.size < rounds.size) {
                            let round = rounds[claimed.size]
                            round.dec()
                            round.waitUntilZero()
                        }
                        claimed.add(index)
                    } finally {
                        scheduler.Release(index)
                    }
                }
                claimed
            })
        }
        let visits = Array<Int64>(sizes.size, repeat: 0)
        let largeByRound = [0, 0]
        for (worker in workers) {
            let claimed = worker.get()
            @Assert(claimed.size >= rounds.size)
            for (i in 0..claimed.size) {
                let index = claimed[i]
                visits[index]++
                if (i < rounds.size && sizes[index] == 100) { largeByRound[i]++ }
            }
        }
        @Expect(visits, Array<Int64>(sizes.size, repeat: 1))
        @Expect(largeByRound[0] <= 1 && largeByRound[1] <= 1)
        @Expect(largeByRound[0] <= 1 || largeByRound[1] <= 1)

        let oversized = BodyNodeBudget([101, 1], 10, 2)
        @Assert(oversized.Claim(), Some(0))
        @Assert(oversized.Claim(), Some(1))
        oversized.Release(1)
        oversized.Release(0)
        @Expect(oversized.Claim().isNone())
    }
}
