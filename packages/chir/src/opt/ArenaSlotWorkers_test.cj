package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ArenaSlotWorkersTest {
    @TestCase
    public func specializedTypesCommitInSlotOrderAcrossWorkerCounts(): Unit {
        for (jobs in [1i64, 8i64]) {
            let types = ChirTypeArena()
            let ctx = CHIRContext()
            let seeds = [types.ImportType(ctx.GetInt64Ty()), types.ImportType(ctx.GetBoolTy())]
            let first = types.TypeCount()
            let ids = Array<ChirTypeId>(32, repeat: ARENA_INVALID_ID)
            types.RunTypeWorkers(ids.size, jobs, { i, _ =>
                let inner = ArenaOptRef(types, seeds[i % 2])
                let outer = ArenaOptRef(types, inner)
                ArenaRequire(types.TypeCount() == first && types.TypeArgument(outer, 0) == inner,
                    "worker must resolve nested types without modifying the snapshot")
                ids[i] = outer
            }, { i, maps => ids[i] = ArenaRemapId(ids[i], maps.typeMap) })
            @Expect(types.TypeCount(), first + 4)
            for (i in 0..ids.size) {
                @Expect(ids[i], first + UInt32(i % 2) * 2 + 1)
                @Expect(types.TypeArgument(types.TypeArgument(ids[i], 0), 0), seeds[i % 2])
            }
        }
    }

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
            { i: Int64 => created[0] += i + 1 }
        })
        @Expect(created[0], 0)
    }

    @TestCase
    public func eachWorkerIsCreatedOncePerRun(): Unit {
        let jobs = 6
        let created = Array<Int64>(jobs, repeat: 0)
        let touched = Array<Int64>(300, repeat: 0)
        ArenaRunSlotWorkers(300, jobs, { w =>
            created[w] += 1
            { i: Int64 => touched[i] = 1 }
        })
        for (w in 0..jobs) { @Expect(created[w], 1) }
        for (i in 0..300) { @Expect(touched[i], 1) }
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

    // Per-slot outputs and commutative per-worker reductions must not depend
    // on the worker count or on which worker claimed a slot.
    private func Outputs(count: Int64, jobs: Int64): (Array<Int64>, Int64) {
        let out = Array<Int64>(count, repeat: 0)
        let width = min(jobs, count)
        let totals = Array<Int64>(if (width > 0) { width } else { 1 }, repeat: 0)
        ArenaRunSlotWorkers(count, jobs, { w =>
            { i: Int64 =>
                let value = (i * 2654435761) % 1009
                out[i] = value
                totals[w] += value
            }
        })
        var sum = 0i64
        for (t in totals) { sum += t }
        return (out, sum)
    }

    @TestCase
    public func outputsMatchAcrossWorkerCounts(): Unit {
        let count = 2311
        let (serial, serialSum) = Outputs(count, 1)
        for (jobs in [2, 3, 8, 48]) {
            let (parallel, parallelSum) = Outputs(count, jobs)
            @Expect(parallelSum, serialSum)
            for (i in 0..count) { @Expect(parallel[i], serial[i]) }
        }
    }
}
