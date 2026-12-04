package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ArenaSlotWorkersTest {
    private func VisitCounts(count: Int64, jobs: Int64): (Array<Int64>, Array<Int64>) {
        let seen = Array<Int64>(count, repeat: 0)
        let owner = Array<Int64>(count, repeat: -1)
        ArenaRunSlotWorkers(count, jobs, { w =>
            { i: Int64 =>
                seen[i] += 1
                owner[i] = w
            }
        })
        return (seen, owner)
    }

    private func CheckExactlyOnce(count: Int64, jobs: Int64): Unit {
        let (seen, owner) = VisitCounts(count, jobs)
        let width = min(jobs, count)
        for (i in 0..count) {
            @Expect(seen[i], 1)
            @Expect(owner[i] >= 0 && owner[i] < width)
        }
    }

    @TestCase
    public func serialVisitsEverySlotOnce(): Unit { CheckExactlyOnce(37, 1) }

    @TestCase
    public func twoWorkersVisitEverySlotOnce(): Unit { CheckExactlyOnce(1000, 2) }

    @TestCase
    public func moreJobsThanSlotsVisitsEverySlotOnce(): Unit { CheckExactlyOnce(5, 8) }

    @TestCase
    public func largeChunkedRangeVisitsEverySlotOnce(): Unit { CheckExactlyOnce(4099, 7) }

    @TestCase
    public func emptyRangeNeverCreatesWorker(): Unit {
        let created = Array<Int64>(1, repeat: 0)
        ArenaRunSlotWorkers(0, 4, { _ =>
            created[0] += 1
            { i: Int64 => let _ = i }
        })
        @Expect(created[0], 0)
    }

    @TestCase
    public func eachWorkerIsCreatedOncePerRun(): Unit {
        let jobs = 6
        let created = Array<Int64>(jobs, repeat: 0)
        ArenaRunSlotWorkers(300, jobs, { w =>
            created[w] += 1
            { i: Int64 => let _ = i }
        })
        for (w in 0..jobs) { @Expect(created[w], 1) }
    }

    @TestCase
    public func failureIsRethrownAfterAllWorkersJoin(): Unit {
        let count = 200
        let seen = Array<Int64>(count, repeat: 0)
        var thrown = false
        try {
            ArenaRunSlotWorkers(count, 4, { _ =>
                { i: Int64 =>
                    seen[i] += 1
                    if (i == 17) { throw IllegalStateException("slot 17") }
                }
            })
        } catch (_: IllegalStateException) {
            thrown = true
        }
        @Expect(thrown)
        @Expect(seen[17], 1)
        for (i in 0..count) { @Expect(seen[i] <= 1) }
    }
}
