package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaA2CW5eTest {
    @TestCase
    func lastPathIdMatchesPreparedIdAcrossFileSwitches(): Unit {
        let table = ChirStringTable()
        let a = table.Intern("/src/a.cj")
        let b = table.Intern("/src/b.cj")
        let cache = ArenaLastPathId()
        let sequence = ["/src/a.cj", "/src/a.cj", "/src/b.cj", "/src/a.cj", "/src/b.cj", "/src/b.cj"]
        for (path in sequence) {
            @Expect(cache.Resolve(path, table), table.PreparedId(path))
        }
        @Expect(cache.Resolve("/src/a.cj", table), a)
        @Expect(cache.Resolve("/src/b.cj", table), b)
    }

    @TestCase
    func lastPathIdKeepsUnpreparedFailureAndRecovers(): Unit {
        let table = ChirStringTable()
        let a = table.Intern("/src/a.cj")
        let cache = ArenaLastPathId()
        @Expect(cache.Resolve("/src/a.cj", table), a)
        var threw = false
        try {
            let _ = cache.Resolve("/src/missing.cj", table)
        } catch (_: IllegalArgumentException) {
            threw = true
        }
        @Expect(threw, true)
        // A failed lookup must not poison the memo.
        @Expect(cache.Resolve("/src/a.cj", table), a)
        threw = false
        try {
            let _ = cache.Resolve("/src/missing.cj", table)
        } catch (_: IllegalArgumentException) {
            threw = true
        }
        @Expect(threw, true)
    }

    @TestCase
    func lastPathIdHandlesEmptyPathOnFirstUse(): Unit {
        let table = ChirStringTable()
        let empty = table.Intern("")
        let other = table.Intern("/src/c.cj")
        let cache = ArenaLastPathId()
        @Expect(cache.Resolve("", table), empty)
        @Expect(cache.Resolve("/src/c.cj", table), other)
        @Expect(cache.Resolve("", table), empty)
    }
}
