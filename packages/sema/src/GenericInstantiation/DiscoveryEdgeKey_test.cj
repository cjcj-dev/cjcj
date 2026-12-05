package cjcj::sema.GenericInstantiation

import std.collection.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import std.unittest.*
import std.unittest.testmacro.*

private func discoveryKey(owner: Int64, ty: Ty, parameter: GenericsTy): SubstitutionCacheKey {
    return SubstitutionCacheKey(owner, TypeSubst([(parameter, ty)]), snapshot: true)
}

@Test
class DiscoveryEdgeKeyTest {
    @TestCase
    func keyEqualityIsOrderedPairEquality(): Unit {
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let x = TypeManager.GetBoolTy()
        let y = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let a = discoveryKey(7, x, t)
        let b = discoveryKey(7, x, t)
        @Expect(a == b)
        @Expect(a.hashCode(), b.hashCode())
        @Expect(!(a == discoveryKey(11, y, t)))
        @Expect(!(a == discoveryKey(7, y, t)))
        @Expect(!(a == discoveryKey(8, x, t)))
    }

    @TestCase
    func wrappingHashKeepsExtremeIdsDistinct(): Unit {
        let set = HashSet<SubstitutionCacheKey>()
        @Expect(set.add(SubstitutionCacheKey(Int64.Max, TypeSubst())))
        @Expect(set.add(SubstitutionCacheKey(Int64.Min, TypeSubst())))
        @Expect(set.add(SubstitutionCacheKey(0, TypeSubst())))
        @Expect(!set.add(SubstitutionCacheKey(Int64.Max, TypeSubst())))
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
        let t = TypeManager().GetGenericsTy(GenericParamDecl())
        let targets = Array<Ty>(53, { _ => Ty(TypeKind.TYPE_UNIT) })
        let flat = HashSet<SubstitutionCacheKey>()
        let flatAccepted = ArrayList<(Int64, Int64)>()
        for ((parent, target) in edges) {
            if (flat.add(discoveryKey(parent, targets[target], t))) { flatAccepted.add((parent, target)) }
        }
        @Expect(flatAccepted.size, legacyAccepted.size)
        for (i in 0..legacyAccepted.size) {
            @Expect(flatAccepted[i][0], legacyAccepted[i][0])
            @Expect(flatAccepted[i][1], legacyAccepted[i][1])
        }
    }
}
