package cjcj::ast

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Symbols with a node get distinct objectIds; return them sorted by objectId.
private func makeSymbols(n: Int64): Array<Symbol> {
    let out = ArrayList<Symbol>()
    for (i in 0..n) {
        out.add(Symbol("s${i}", node: Some(CreateRefExpr("s${i}"))))
    }
    let arr = out.toArray()
    // insertion sort by objectId (small n)
    for (i in 1..arr.size) {
        var j = i
        while (j > 0 && arr[j].objectId < arr[j - 1].objectId) {
            let t = arr[j]
            arr[j] = arr[j - 1]
            arr[j - 1] = t
            j--
        }
    }
    return arr
}

private func setOf(syms: Array<Symbol>, idx: Array<Int64>): SymbolSet {
    let s = SymbolSet()
    for (i in idx) {
        s.add(Ptr<Symbol>(syms[i]))
    }
    return s
}

private func sameAs(s: SymbolSet, syms: Array<Symbol>, idx: Array<Int64>): Bool {
    if (s.size != idx.size) {
        return false
    }
    var k: Int64 = 0
    for (p in s) {
        if (!refEq(p.value, syms[idx[k]])) {
            return false
        }
        k++
    }
    return true
}

@Test
class SymbolSetTest {
    @TestCase
    func addKeepsSortedDedupedOrderForAnyInsertOrder(): Unit {
        let syms = makeSymbols(6)
        @Assert(syms[0].objectId < syms[5].objectId)
        let s = setOf(syms, [4, 1, 5, 0, 3, 1, 2, 4, 0])
        @Expect(sameAs(s, syms, [0, 1, 2, 3, 4, 5]), true)
        @Expect(s.add(Ptr<Symbol>(syms[3])), false)
        @Expect(s.remove(Ptr<Symbol>(syms[2])), true)
        @Expect(s.remove(Ptr<Symbol>(syms[2])), false)
        @Expect(s.contains(Ptr<Symbol>(syms[2])), false)
        @Expect(s.contains(Ptr<Symbol>(syms[5])), true)
        @Expect(sameAs(s, syms, [0, 1, 3, 4, 5]), true)
        s.add(Ptr<Symbol>(syms[2]))
        @Expect(sameAs(s, syms, [0, 1, 2, 3, 4, 5]), true)
        let mono = setOf(syms, [0, 1, 2, 3, 4, 5, 5])
        @Expect(sameAs(mono, syms, [0, 1, 2, 3, 4, 5]), true)
    }

    @TestCase
    func setOperationsMatchTreeSetResults(): Unit {
        let syms = makeSymbols(40)
        let a = setOf(syms, [9, 1, 3, 5, 7])
        let b = setOf(syms, [2, 3, 4, 5, 39])
        @Expect(sameAs(SymbolSet.Union(a, b), syms, [1, 2, 3, 4, 5, 7, 9, 39]), true)
        @Expect(sameAs(SymbolSet.Intersection(a, b), syms, [3, 5]), true)
        @Expect(sameAs(SymbolSet.Difference(a, b), syms, [1, 7, 9]), true)
        @Expect(sameAs(SymbolSet.Difference(b, a), syms, [2, 4, 39]), true)
        let empty = SymbolSet()
        @Expect(sameAs(SymbolSet.Union(empty, a), syms, [1, 3, 5, 7, 9]), true)
        @Expect(SymbolSet.Intersection(a, empty).isEmpty(), true)
        @Expect(sameAs(SymbolSet.Difference(a, empty), syms, [1, 3, 5, 7, 9]), true)
        @Expect(SymbolSet.Difference(empty, a).isEmpty(), true)
        // Small-vs-large (binary-search path: 2 * 16 < 39) in both argument orders.
        let big = SymbolSet()
        for (i in 0..40) {
            if (i != 17) { big.add(Ptr<Symbol>(syms[i])) }
        }
        @Assert(big.size, 39)
        let small = setOf(syms, [30, 17])
        @Expect(sameAs(SymbolSet.Intersection(small, big), syms, [30]), true)
        @Expect(sameAs(SymbolSet.Intersection(big, small), syms, [30]), true)
        @Expect(sameAs(SymbolSet.Difference(small, big), syms, [17]), true)
        @Expect(SymbolSet.Difference(big, small).size, 38)
        @Expect(SymbolSet.Difference(big, small).contains(Ptr<Symbol>(syms[30])), false)
        // Inputs are not aliased by results.
        let u = SymbolSet.Union(a, empty)
        u.add(Ptr<Symbol>(syms[0]))
        @Expect(a.size, 5)
    }

    @TestCase
    func fromListSortsAndKeepsDistinctRefsOfEqualKeys(): Unit {
        let syms = makeSymbols(8)
        let list = ArrayList<Ptr<Symbol>>()
        for (i in [6, 2, 7, 2, 0, 5, 1, 3, 4, 0]) {
            list.add(Ptr<Symbol>(syms[i]))
        }
        @Expect(sameAs(SymbolSet.FromList(list), syms, [0, 1, 2, 3, 4, 5, 6, 7]), true)
        @Expect(SymbolSet.FromList(ArrayList<Ptr<Symbol>>()).isEmpty(), true)
        // Node-less symbols share objectId 0 but are distinct references: both stay members, and
        // only a repeated reference is dropped.
        let n1 = Symbol("a")
        let n2 = Symbol("b")
        @Assert(n1.objectId == n2.objectId)
        let l2 = ArrayList<Ptr<Symbol>>()
        l2.add(Ptr<Symbol>(syms[3]))
        l2.add(Ptr<Symbol>(n1))
        l2.add(Ptr<Symbol>(n2))
        l2.add(Ptr<Symbol>(n1))
        let r = SymbolSet.FromList(l2)
        @Expect(r.size, 3)
        @Expect(refEq(r.get(0).value, n1), true)
        @Expect(refEq(r.get(1).value, n2), true)
        @Expect(refEq(r.get(2).value, syms[3]), true)
    }
}
