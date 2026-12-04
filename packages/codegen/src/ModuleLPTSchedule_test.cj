package cjcj::codegen

import std.collection.ArrayList
import std.sort.*
import std.unittest.*
import std.unittest.testmacro.*

// Replays TaskQueue start order: ascending sort by priority, pop from the tail.
private func StartOrder(priorities: Array<UInt64>): ArrayList<Int64> {
    let pending = ArrayList<Int64>()
    for (i in 0..priorities.size) { pending.add(i) }
    sort(pending, by: { a: Int64, b: Int64 => priorities[a].compare(priorities[b]) })
    let started = ArrayList<Int64>()
    while (!pending.isEmpty()) {
        started.add(pending.remove(at: pending.size - 1))
    }
    return started
}

@Test
class ModuleLPTScheduleTest {
    @TestCase func emptyInputHasNoPriorities(): Unit {
        @Expect(ModuleLPTPriorities(Array<Int64>()).size, 0)
    }

    @TestCase func singleModuleGetsPriorityOne(): Unit {
        let p = ModuleLPTPriorities([42])
        @Expect(p.size, 1)
        @Expect(p[0], 1u64)
    }

    @TestCase func loadSortedInputKeepsSplitOrder(): Unit {
        let p = ModuleLPTPriorities([30, 20, 10])
        @Expect(p[0], 3u64)
        @Expect(p[1], 2u64)
        @Expect(p[2], 1u64)
    }

    @TestCase func unsortedInputStartsHeaviestFirst(): Unit {
        let p = ModuleLPTPriorities([10, 30, 20])
        @Expect(p[0], 1u64)
        @Expect(p[1], 3u64)
        @Expect(p[2], 2u64)
        let order = StartOrder(p)
        @Expect(order[0], 1)
        @Expect(order[1], 2)
        @Expect(order[2], 0)
    }

    @TestCase func equalLoadsStartInSplitOrder(): Unit {
        let order = StartOrder(ModuleLPTPriorities([5, 5, 5, 5]))
        for (i in 0..4) { @Expect(order[i], i) }
    }

    @TestCase func mixedTiesBreakByIndex(): Unit {
        let p = ModuleLPTPriorities([7, 9, 7, 9])
        @Expect(p[0], 2u64)
        @Expect(p[1], 4u64)
        @Expect(p[2], 1u64)
        @Expect(p[3], 3u64)
        let order = StartOrder(p)
        @Expect(order[0], 1)
        @Expect(order[1], 3)
        @Expect(order[2], 0)
        @Expect(order[3], 2)
    }

    @TestCase func prioritiesArePermutationOfOneToN(): Unit {
        let p = ModuleLPTPriorities([3, 0, 8, 8, 1, 0, 5])
        let seen = Array<Bool>(p.size + 1, repeat: false)
        for (v in p) {
            @Expect(v >= 1u64 && v <= UInt64(p.size))
            @Expect(!seen[Int64(v)])
            seen[Int64(v)] = true
        }
    }

    @TestCase func repeatedCallsAreDeterministic(): Unit {
        let loads: Array<Int64> = [4, 4, 2, 9, 0, 9, 4]
        let first = ModuleLPTPriorities(loads)
        for (_ in 0..8) {
            let again = ModuleLPTPriorities(loads)
            for (i in 0..loads.size) { @Expect(again[i], first[i]) }
        }
    }
}
