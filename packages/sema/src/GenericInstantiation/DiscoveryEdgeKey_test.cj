package cjcj::sema.GenericInstantiation

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DiscoveryEdgeKeyTest {
    @TestCase
    func keyEqualityIsOrderedPairEquality(): Unit {
        let a = DiscoveryEdgeKey(7, 11)
        let b = DiscoveryEdgeKey(7, 11)
        @Expect(a == b)
        @Expect(a.hashCode(), b.hashCode())
        @Expect(!(a == DiscoveryEdgeKey(11, 7)))
        @Expect(!(a == DiscoveryEdgeKey(7, 12)))
        @Expect(!(a == DiscoveryEdgeKey(8, 11)))
    }

    @TestCase
    func wrappingHashKeepsExtremeIdsDistinct(): Unit {
        let set = HashSet<DiscoveryEdgeKey>()
        @Expect(set.add(DiscoveryEdgeKey(Int64.Max, Int64.Max)))
        @Expect(set.add(DiscoveryEdgeKey(Int64.Min, 0)))
        @Expect(set.add(DiscoveryEdgeKey(0, Int64.Min)))
        @Expect(!set.add(DiscoveryEdgeKey(Int64.Max, Int64.Max)))
        @Expect(set.size, 3)
    }

    // The flat set must accept exactly the same first-seen (parent, target) edges, in the
    // same order, as the per-parent HashMap<Int64, HashSet<Int64>> it replaces.
    @TestCase
    func flatDedupMatchesPerParentDedup(): Unit {
        let edges = ArrayList<(Int64, Int64)>()
        var seed: Int64 = 12345
        for (_ in 0..4000) {
            seed = (seed * 1103515245 + 12345) % 2147483648
            let parent = seed % 37
            seed = (seed * 1103515245 + 12345) % 2147483648
            edges.add((parent, seed % 53))
        }
        let legacy = HashMap<Int64, HashSet<Int64>>()
        let legacyAccepted = ArrayList<(Int64, Int64)>()
        for ((parent, target) in edges) {
            let seen = if (let Some(existing) <- legacy.get(parent)) {
                existing
            } else {
                let created = HashSet<Int64>()
                legacy[parent] = created
                created
            }
            if (seen.add(target)) { legacyAccepted.add((parent, target)) }
        }
        let flat = HashSet<DiscoveryEdgeKey>()
        let flatAccepted = ArrayList<(Int64, Int64)>()
        for ((parent, target) in edges) {
            if (flat.add(DiscoveryEdgeKey(parent, target))) { flatAccepted.add((parent, target)) }
        }
        @Expect(flatAccepted.size, legacyAccepted.size)
        for (i in 0..legacyAccepted.size) {
            @Expect(flatAccepted[i][0], legacyAccepted[i][0])
            @Expect(flatAccepted[i][1], legacyAccepted[i][1])
        }
    }
}
