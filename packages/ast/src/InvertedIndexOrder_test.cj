package cjcj::ast

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// The symbol index must keep every symbol indexed under a key, in ascending Ptr (objectId)
// order, with no duplicates, independently of the insertion order.
private func indexedIdsInOrder(values: SymbolSet, expected: Array<Symbol>): Bool {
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

    @TestCase
    func collisionSymbolsWithSameFieldIdStayDistinctInInvertedIndex(): Unit {
        let ctx = ASTContext(Package())
        let a = Symbol("dup")
        let b = Symbol("dup")
        a.scopeName = "a"
        b.scopeName = "a0b"
        @Assert(a.objectId, 0)
        @Assert(b.objectId, 0)
        @Assert(a.symbolId != b.symbolId)
        ctx.invertedIndex.Index(a, withTrie: false)
        ctx.invertedIndex.Index(b, withTrie: false)
        @Expect(ctx.searcher.Search(ctx, NameQuery("dup")).size, 2)

        let query = CompoundQuery(QueryKind.OR)
        query.children.add(ScopeQuery(a.scopeName))
        query.children.add(ScopeQuery(b.scopeName))
        @Expect(ctx.searcher.Search(ctx, query).size, 2)

        ctx.invertedIndex.Delete(a)
        let remaining = ctx.searcher.Search(ctx, NameQuery("dup"))
        @Assert(remaining.size, 1)
        @Expect(refEq(remaining[0], b))
        @Expect(ctx.invertedIndex.IsDeleted(a))
        @Expect(!ctx.invertedIndex.IsDeleted(b))
    }

    @TestCase
    func equalFieldIdNameSearchMatchesBaselineLifoOrder(): Unit {
        let ctx = ASTContext(Package())
        let a = Symbol("x")
        let b = Symbol("x")
        a.scopeName = "a"
        b.scopeName = a.scopeName
        @Assert(a.objectId, 0)
        @Assert(b.objectId, 0)
        ctx.invertedIndex.Index(a, withTrie: false)
        ctx.invertedIndex.Index(b, withTrie: false)

        let res = ctx.searcher.Search(ctx, NameQuery("x"))
        @Assert(res.size, 2)
        @Expect(refEq(res[0], b) && refEq(res[1], a))

        let names = ctx.invertedIndex.nameIndexes["x"]
        @Assert(names.size, 2)
        @Expect(refEq(names.get(0).value, b) && refEq(names.get(1).value, a))
        let levels = ctx.invertedIndex.scopeLevelIndexes[a.scopeLevel]
        @Assert(levels.size, 2)
        @Expect(refEq(levels.get(0).value, b) && refEq(levels.get(1).value, a))
    }

    @TestCase
    func sparseScopeLevelsAndOverlayDeletionStayIndependent(): Unit {
        let ctx = ASTContext(Package())
        let shallow = Symbol("shallow")
        shallow.scopeLevel = 31
        let node = VarDecl()
        let deep = Symbol("deep", node: Some(node))
        node.symbol = Some(deep)
        deep.scopeName = "a_z"
        deep.scopeLevel = UInt32.Max
        node.scopeLevel = UInt32.Max
        ctx.invertedIndex.Index(shallow, withTrie: false)
        ctx.invertedIndex.Index(deep, withTrie: false)
        @Expect(ctx.searcher.Search(ctx, ScopeLevelQuery(32, comparator: PositionCompare.LT)).size, 1)
        @Expect(ctx.searcher.Search(ctx, ScopeLevelQuery(UInt32.Max, comparator: PositionCompare.LE)).size, 2)
        let above = ScopeLevelQuery(31, comparator: PositionCompare.GT)
        let atLeast = ScopeLevelQuery(UInt32.Max, comparator: PositionCompare.GE)
        let pastEnd = ScopeLevelQuery(UInt32.Max, comparator: PositionCompare.GT)
        @Expect(above.Match(deep) && atLeast.Match(deep) && !pastEnd.Match(deep))
        @Expect(ctx.searcher.Search(ctx, above).size, 1)
        @Expect(ctx.searcher.Search(ctx, atLeast).size, 1)
        @Expect(ctx.searcher.Search(ctx, pastEnd).size, 0)
        @Expect(ctx.searcher.Search(ctx, ScopeLevelQuery(31, comparator: PositionCompare.GE)).size, 2)
        let fork = ctx.ForkForBodyOverlay()
        fork.DeleteCurrentInvertedIndexes(node)
        @Expect(fork.searcher.Search(fork, above).size, 0)
        @Expect(fork.searcher.Search(fork, ScopeLevelQuery(UInt32.Max)).size, 0)
        @Expect(ctx.searcher.Search(ctx, ScopeLevelQuery(UInt32.Max)).size, 1)
        @Expect(GetScopeGate(fork, "a_z").isNone())
        @Expect(refEq(GetScopeGate(ctx, "a_z").getOrThrow(), deep))
    }
}
