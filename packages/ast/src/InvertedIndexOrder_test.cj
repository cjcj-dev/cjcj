package cjcj::ast

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// The symbol index must keep every symbol indexed under a key, in ascending Ptr (objectId)
// order, with no duplicates, independently of the insertion order.
private func indexedIdsInOrder(values: TreeSet<Ptr<Symbol>>, expected: Array<Symbol>): Bool {
    if (values.size != expected.size) {
        return false
    }
    var prev: Int64 = Int64.Min
    var first = true
    for (p in values) {
        let id = p.value.objectId
        if (!first && id <= prev) {
            return false
        }
        first = false
        prev = id
        var found = false
        for (e in expected) {
            if (refEq(e, p.value)) { found = true }
        }
        if (!found) {
            return false
        }
    }
    return true
}

@Test
class InvertedIndexOrderTest {
    @TestCase
    func putKeepsAllSymbolsPerKeyInPtrOrder(): Unit {
        let index = InvertedIndex()
        // A node gives each symbol a distinct hashID (objectId); node-less symbols all share id 0.
        let s1 = Symbol("x", node: Some(CreateRefExpr("x")))
        let s2 = Symbol("y", node: Some(CreateRefExpr("y")))
        let s3 = Symbol("x", node: Some(CreateRefExpr("x")))
        let s4 = Symbol("x", node: Some(CreateRefExpr("x")))
        @Expect(s1.objectId != s3.objectId && s3.objectId != s4.objectId && s1.objectId != s4.objectId, true)
        // Insert out of objectId order and re-insert one symbol (set semantics).
        index.Index(s4, withTrie: false)
        index.Index(s1, withTrie: false)
        index.Index(s2, withTrie: false)
        index.Index(s3, withTrie: false)
        index.Index(s1, withTrie: false)
        @Expect(index.nameIndexes.size, 2)
        @Expect(indexedIdsInOrder(index.nameIndexes.get("x").getOrThrow(), [s1, s3, s4]), true)
        @Expect(indexedIdsInOrder(index.nameIndexes.get("y").getOrThrow(), [s2]), true)
        @Expect(index.scopeLevelIndexes.size, 1)
        for ((_, values) in index.scopeLevelIndexes) {
            @Expect(indexedIdsInOrder(values, [s1, s2, s3, s4]), true)
        }
        index.Delete(s3)
        @Expect(indexedIdsInOrder(index.nameIndexes.get("x").getOrThrow(), [s1, s4]), true)
        index.Index(s3, withTrie: false)
        @Expect(indexedIdsInOrder(index.nameIndexes.get("x").getOrThrow(), [s1, s3, s4]), true)
    }
}
