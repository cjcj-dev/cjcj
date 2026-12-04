package cjcj::sema.Desugar

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func listOf(items: Array<Int64>): ArrayList<Int64> {
    let out = ArrayList<Int64>()
    for (item in items) { out.add(item) }
    return out
}

private func sameItems(actual: ArrayList<Int64>, expected: Array<Int64>): Bool {
    if (actual.size != expected.size) { return false }
    for (i in 0..expected.size) {
        if (actual[i] != expected[i]) { return false }
    }
    return true
}

// Reference behaviour: the per-element `remove(at:)` loop CompactInPlace replaced.
private func eraseOneByOne(values: ArrayList<Int64>, keep: (Int64) -> Bool): Unit {
    var idx: Int64 = 0
    while (idx < values.size) {
        if (!keep(values[idx])) {
            values.remove(at: idx)
            continue
        }
        idx++
    }
}

@Test
class CompactInPlaceTest {
    @TestCase
    func emptyListStaysEmpty(): Unit {
        let values = ArrayList<Int64>()
        CompactInPlace<Int64>(values, { _: Int64 => false })
        @Expect(values.size, 0)
    }

    @TestCase
    func keepsEverythingUntouched(): Unit {
        let values = listOf([4, 1, 3, 2])
        CompactInPlace<Int64>(values, { _: Int64 => true })
        @Expect(sameItems(values, [4, 1, 3, 2]))
    }

    @TestCase
    func dropsEverything(): Unit {
        let values = listOf([4, 1, 3, 2])
        CompactInPlace<Int64>(values, { _: Int64 => false })
        @Expect(values.size, 0)
    }

    @TestCase
    func keepsSurvivorOrderWhenInterleaved(): Unit {
        let values = listOf([9, 2, 7, 4, 5, 6, 3, 8, 1])
        CompactInPlace<Int64>(values, { item: Int64 => item % 2 == 1 })
        @Expect(sameItems(values, [9, 7, 5, 3, 1]))
    }

    @TestCase
    func dropsLeadingAndTrailingRuns(): Unit {
        let values = listOf([0, 0, 5, 6, 0, 7, 0, 0])
        CompactInPlace<Int64>(values, { item: Int64 => item != 0 })
        @Expect(sameItems(values, [5, 6, 7]))
    }

    @TestCase
    func evaluatesPredicateOncePerElement(): Unit {
        let values = listOf([1, 2, 3, 4, 5, 6])
        let seen = ArrayList<Int64>()
        CompactInPlace<Int64>(values, { item: Int64 =>
            seen.add(item)
            item > 3
        })
        @Expect(sameItems(seen, [1, 2, 3, 4, 5, 6]))
        @Expect(sameItems(values, [4, 5, 6]))
    }

    @TestCase
    func matchesOneByOneEraseOnLargeInput(): Unit {
        let compacted = ArrayList<Int64>()
        let erased = ArrayList<Int64>()
        for (i in 0..4096) {
            let item = (i * 7919) % 1013
            compacted.add(item)
            erased.add(item)
        }
        let keep = { item: Int64 => item % 5 == 0 || item % 11 == 3 }
        CompactInPlace<Int64>(compacted, keep)
        eraseOneByOne(erased, keep)
        @Expect(compacted.size, erased.size)
        var same = true
        for (i in 0..erased.size) {
            if (compacted[i] != erased[i]) { same = false }
        }
        @Expect(same)
    }
}
