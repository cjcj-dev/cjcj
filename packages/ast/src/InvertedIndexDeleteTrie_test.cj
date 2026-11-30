package cjcj::ast

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func refAt(name: String, begin: Position, end: Position): RefExpr {
    let node = CreateRefExpr(name)
    node.begin = begin
    node.end = end
    return node
}

// InvertedIndex.Delete skips the trie deletes only when a trie is empty. With populated tries
// (withTrie=true, the LSP path) the deleted symbol must still leave the name and position tries.
@Test
class InvertedIndexDeleteTrieTest {
    @TestCase
    func deleteStillRemovesSymbolFromPopulatedTries(): Unit {
        let index = InvertedIndex()
        let begin = Position(1u64, 2, 3)
        let end = Position(1u64, 2, 4)
        let s = Symbol("x", node: Some(refAt("x", begin, end)))
        let keep = Symbol("x", node: Some(refAt("x", begin, end)))
        index.Index(s)
        index.Index(keep)
        @Assert(PosSearchApi.FindCommonRootInPosTrie(index.posBeginTrie, begin).ids.contains(Ptr<Symbol>(s)))
        @Assert(PosSearchApi.FindCommonRootInPosTrie(index.posEndTrie, end).ids.contains(Ptr<Symbol>(s)))
        index.Delete(s)
        let beginIds = PosSearchApi.FindCommonRootInPosTrie(index.posBeginTrie, begin).ids
        let endIds = PosSearchApi.FindCommonRootInPosTrie(index.posEndTrie, end).ids
        @Expect(beginIds.contains(Ptr<Symbol>(s)), false)
        @Expect(endIds.contains(Ptr<Symbol>(s)), false)
        @Expect(beginIds.contains(Ptr<Symbol>(keep)), true)
        @Expect(endIds.contains(Ptr<Symbol>(keep)), true)
        let nameIds = index.nameTrie.root.next.get("x".toArray()[0]).getOrThrow().ids
        @Expect(nameIds.contains(Ptr<Symbol>(s)), false)
        @Expect(nameIds.contains(Ptr<Symbol>(keep)), true)
        @Expect(index.IsDeleted(s), true)
    }

    @TestCase
    func deleteOnTrielessIndexKeepsTriesEmpty(): Unit {
        let index = InvertedIndex()
        let s = Symbol("y", node: Some(refAt("y", Position(1u64, 5, 1), Position(1u64, 5, 2))))
        index.Index(s, withTrie: false)
        index.Delete(s)
        @Expect(index.nameTrie.root.next.isEmpty(), true)
        @Expect(index.posBeginTrie.root.next.isEmpty(), true)
        @Expect(index.posEndTrie.root.next.isEmpty(), true)
        @Expect(index.IsDeleted(s), true)
        @Expect(index.nameIndexes.get("y").map({ v => v.size }) ?? 0, 0)
    }
}
