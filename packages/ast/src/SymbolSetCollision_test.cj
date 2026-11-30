package cjcj::ast

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Distinct node-less symbols all have objectId 0, so Ptr.< cannot order them, but Ptr.== (refEq) tells
// them apart. These cases pin set membership by reference for such equal-id, distinct-reference symbols.
// Each result is described as "<labels of the id-0 symbols in iteration order>|<filler count>".

// ==== arm adapter: the ONLY block that differs between the TreeSet baseline arm and the SymbolSet arm ====
type CollSet = SymbolSet

func collArmOld(): Bool { false }

func collNew(): CollSet { SymbolSet() }

func collUnion(left: CollSet, right: CollSet): CollSet { SymbolSet.Union(left, right) }

func collIntersection(left: CollSet, right: CollSet): CollSet { SymbolSet.Intersection(left, right) }

func collDifference(left: CollSet, right: CollSet): CollSet { SymbolSet.Difference(left, right) }

func collFromList(values: ArrayList<Ptr<Symbol>>): CollSet { SymbolSet.FromList(values) }
// ==== end arm adapter ====

func collLabel(p: Ptr<Symbol>, a: Symbol, b: Symbol, c: Symbol): String {
    if (refEq(p.value, a)) {
        return "a"
    }
    if (refEq(p.value, b)) {
        return "b"
    }
    if (refEq(p.value, c)) {
        return "c"
    }
    return "f"
}

func collDesc(s: CollSet, a: Symbol, b: Symbol, c: Symbol): String {
    var out = ""
    var fillers: Int64 = 0
    for (p in s) {
        let l = collLabel(p, a, b, c)
        if (l == "f") {
            fillers++
        } else if (out.isEmpty()) {
            out = l
        } else {
            out = out + "," + l
        }
    }
    return out + "|" + fillers.toString()
}

// Expected value per arm; equal arguments mean both arms must agree.
func collExpect(oldArm: String, newArm: String): String {
    if (collArmOld()) {
        oldArm
    } else {
        newArm
    }
}

@Test
class SymbolSetCollisionTest {
    private let a = Symbol("x")
    private let b = Symbol("x")
    private let c = Symbol("x")

    private func d(s: CollSet): String {
        collDesc(s, a, b, c)
    }

    // syms first (in order), then n fillers with distinct non-zero ids.
    private func setOf(syms: Array<Symbol>, n: Int64): CollSet {
        let s = collNew()
        for (sym in syms) {
            s.add(Ptr<Symbol>(sym))
        }
        for (_ in 0..n) {
            s.add(Ptr<Symbol>(Symbol("f", node: Some(CreateRefExpr("f")))))
        }
        return s
    }

    @TestCase
    func fixtureIdsCollide(): Unit {
        @Expect(a.objectId, 0)
        @Expect(b.objectId, 0)
        @Expect(c.objectId, 0)
        @Expect(refEq(a, b) || refEq(b, c) || refEq(a, c), false)
        let f = setOf([], 40)
        @Expect(f.size, 40)
        @Expect(d(f), "|40")
    }

    @TestCase
    func indexBucketKeepsDistinctRefs(): Unit {
        let index = InvertedIndex()
        index.Index(a, withTrie: false)
        index.Index(b, withTrie: false)
        @Expect(d(index.nameIndexes.get("x").getOrThrow()), collExpect("b,a|0", "b,a|0"))
        index.Index(b, withTrie: false)
        @Expect(d(index.nameIndexes.get("x").getOrThrow()), collExpect("b,a|0", "b,a|0"))
        // Old TreeMap probe for `a` in [b, a] stops at b (mid = 0, a > b is false) and misses `a`,
        // so the old set stores `a` a second time.
        index.Index(a, withTrie: false)
        @Expect(d(index.nameIndexes.get("x").getOrThrow()), collExpect("a,b,a|0", "b,a|0"))
        index.Index(c, withTrie: false)
        @Expect(d(index.nameIndexes.get("x").getOrThrow()), collExpect("c,a,b,a|0", "c,b,a|0"))
    }

    @TestCase
    func containsRemoveByReference(): Unit {
        let one = setOf([a], 0)
        @Expect(one.contains(Ptr<Symbol>(b)), false)
        @Expect(one.remove(Ptr<Symbol>(b)), false)
        @Expect(d(one), "a|0")
        @Expect(one.contains(Ptr<Symbol>(a)), true)
        let two = setOf([a, b], 0)
        @Expect(d(two), collExpect("b,a|0", "b,a|0"))
        @Expect(two.contains(Ptr<Symbol>(b)), true)
        // Same old probe miss: `a` is stored but not found.
        @Expect(two.contains(Ptr<Symbol>(a)).toString(), collExpect("false", "true"))
        @Expect(two.contains(Ptr<Symbol>(c)), false)
        @Expect(two.remove(Ptr<Symbol>(c)), false)
        @Expect(two.remove(Ptr<Symbol>(a)).toString(), collExpect("false", "true"))
        @Expect(d(two), collExpect("b,a|0", "b|0"))
        let big = setOf([a], 17)
        @Expect(big.contains(Ptr<Symbol>(b)), false)
        @Expect(big.remove(Ptr<Symbol>(b)), false)
        @Expect(d(big), "a|17")
    }

    @TestCase
    func unionKeepsBothRefs(): Unit {
        @Expect(d(collUnion(setOf([a], 0), setOf([b], 0))), collExpect("b,a|0", "a,b|0"))
        @Expect(d(collUnion(setOf([a], 0), setOf([a], 0))), "a|0")
        @Expect(d(collUnion(setOf([a, b], 3), setOf([b, c], 2))), collExpect("c,a,b|5", "b,a,c|5"))
    }

    @TestCase
    func intersectionLinearMergeByReference(): Unit {
        @Expect(d(collIntersection(setOf([a], 0), setOf([b], 0))), "|0")
        @Expect(d(collIntersection(setOf([a, b], 0), setOf([b], 0))), "b|0")
    }

    @TestCase
    func intersectionRightSmallByReference(): Unit {
        @Expect(d(collIntersection(setOf([a], 17), setOf([b], 0))), "|0")
        @Expect(d(collIntersection(setOf([a, b], 17), setOf([b], 0))), "b|0")
    }

    @TestCase
    func intersectionLeftSmallByReference(): Unit {
        @Expect(d(collIntersection(setOf([a], 0), setOf([b], 17))), "|0")
        @Expect(d(collIntersection(setOf([a, b], 0), setOf([b], 40))), "b|0")
    }

    @TestCase
    func differenceByReference(): Unit {
        // linear merge
        @Expect(d(collDifference(setOf([a], 0), setOf([b], 0))), "a|0")
        @Expect(d(collDifference(setOf([a, b], 0), setOf([b], 0))), "a|0")
        // binary search (left at least 16x smaller)
        @Expect(d(collDifference(setOf([a], 0), setOf([b], 17))), "a|0")
        @Expect(d(collDifference(setOf([a, b], 0), setOf([b], 40))), "a|0")
    }

    @TestCase
    func fromListDedupsOnlySameRef(): Unit {
        let values = ArrayList<Ptr<Symbol>>()
        values.add(Ptr<Symbol>(a))
        values.add(Ptr<Symbol>(b))
        values.add(Ptr<Symbol>(a))
        @Expect(d(collFromList(values)), collExpect("a,b,a|0", "a,b|0"))
    }
}
