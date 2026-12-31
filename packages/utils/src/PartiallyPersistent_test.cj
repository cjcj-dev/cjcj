package cjcj::utils

import std.unittest.*
import std.unittest.testmacro.*

@Test
class PersistentSetTest {
    @TestCase
    func invalidVersionsFailBeforeIndexing(): Unit {
        let set = PSet<Int64>()
        set.apply(0)
        for (id in [Int64.Min, -1, 1]) {
            @ExpectThrows[IllegalArgumentException](set.apply(id))
        }
    }

    @TestCase
    func selfMergePreservesMembershipAndLog(): Unit {
        let set = PSet<Int64>([1])
        set.insert(2)
        set.merge(set)
        @Expect(set.size(), 2)
        set.reset()
        @Expect(set.contains(1))
        @Expect(!set.contains(2))
    }

    @TestCase
    func resetUndoesReplayedInsertionsAndErasures(): Unit {
        let set = PSet<Int64>([1])
        set.erase(1)
        set.insert(2)
        let id = set.stash()
        set.apply(id)
        @Expect(!set.contains(1))
        @Expect(set.contains(2))
        set.reset()
        @Expect(set.contains(1))
        @Expect(!set.contains(2))
    }
}
