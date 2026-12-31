package cjcj::ast

import std.collection.*
import cjcj::utils.TaskQueue
import std.unittest.*
import std.unittest.testmacro.*

@Test
class SearchTest {
    // PORT-DEFERRED: all compiler-instance, sema, collector, and source parsing SearchTest cases need parser/harness wave.

    @TestCase
    func bodyContextsKeepSearchMembershipAndIdsIndependent(): Unit {
        let parent = ASTContext(Package())
        let node = VarDecl()
        node.scopeName = "a"
        let symbol = Symbol("shared", node: Some(node))
        node.symbol = Some(symbol)
        parent.symbolTable.add(symbol)
        parent.invertedIndex.Index(symbol)
        let firstId = SymbolApi.NextHashID(0u64)
        let left = parent.ForkForBodyOverlay()
        let right = parent.ForkForBodyOverlay()
        let secondId = SymbolApi.NextHashID(0u64)
        @Expect(secondId.fieldID, firstId.fieldID + 1u32)
        @Expect(left.searcher.Search(left, "name: shared").size, 1)
        @Expect(right.searcher.Search(right, "name: shared").size, 1)
        let queue = TaskQueue(2)
        let deleted = queue.AddTask<Int64>({ =>
            left.DeleteCurrentInvertedIndexes(node)
            left.searcher.Search(left, "name: shared").size
        })
        let retained = queue.AddTask<Int64>({ =>
            right.searcher.InvalidateCache()
            right.searcher.Search(right, "name: shared").size
        })
        queue.RunAndWaitForAllTasksCompleted()
        @Expect(deleted.get(), 0)
        @Expect(retained.get(), 1)
        @Expect(parent.searcher.Search(parent, "name: shared").size, 1)
        @Expect(parent.invertedIndex.IsDeleted(symbol), false)
        let replay = left.TakeBodyEdits()
        replay(parent)
        @Expect(parent.searcher.Search(parent, "name: shared").size, 0)
    }

    @TestCase
    func queryParserTest(): Unit {
        let query = ParseQuery("id : 1 ! id : 2")
        @Expect(query.kind == QueryKind.NOT)
    }

    @TestCase
    func scopeName(): Unit {
        @Expect(GetScopeGateName("a0b"), "a_b")
        @Expect(GetScopeGateName("a0b_a"), "a_b")
        @Expect(GetScopeGateName("a"), "")
        @Expect(GetScopeGateName("a_a"), "")
        @Expect(GetChildScopeName("a_a"), "a0a")
    }

    private func equalStrings(actual: ArrayList<String>, expected: Array<String>): Bool {
        if (actual.size != expected.size) {
            return false
        }
        for (idx in 0..actual.size) {
            if (actual[idx] != expected[idx]) {
                return false
            }
        }
        return true
    }

    private func sortStrings(values: ArrayList<String>): Unit {
        var idx: Int64 = 1
        while (idx < values.size) {
            let value = values[idx]
            var cursor = idx
            while (cursor > 0 && value < values[cursor - 1]) {
                values[cursor] = values[cursor - 1]
                cursor--
            }
            values[cursor] = value
            idx++
        }
    }

    @TestCase
    func prefixTrie(): Unit {
        let prefixTrie = Trie()
        prefixTrie.Insert("a0b")
        prefixTrie.Insert("a0b0c0e")
        prefixTrie.Insert("a0b")
        prefixTrie.Insert("a0c")
        prefixTrie.Insert("a0b0d")
        prefixTrie.Insert("a0d")
        @Expect(equalStrings(prefixTrie.PrefixMatch("a0b"), ["a0b", "a0b0c0e", "a0b0d"]))

        prefixTrie.Reset()
        prefixTrie.Insert("a0b0c")
        prefixTrie.Insert("a0c")
        prefixTrie.Insert("a0b0d")
        prefixTrie.Insert("a0d")
        @Expect(equalStrings(prefixTrie.PrefixMatch("a0b"), ["a0b0c", "a0b0d"]))
    }

    @TestCase
    func scopeNameTrieDoesNotAllocateSuffixesOrLeafMaps(): Unit {
        let index = InvertedIndex()
        let names = Array<String>(100, { i => "a0scope" + (100 + i).toString() })
        for (name in names) { index.IndexScopeName(name) }
        let trie = index.scopeNameTrie
        @Expect(equalStrings(trie.PrefixMatch("a0scope"), names))
        @Expect(trie.root.suffixes.isNone())
        for (name in names) {
            let leaf = trie.GetPrefixRootNode(name).getOrThrow()
            @Expect(leaf.suffixes.isNone())
            @Expect(leaf.next.isNone())
            @Expect(leaf.ids.isNone())
        }
        // In a suffix-recording trie only the interior nodes would hold suffixes.
        @Expect(trie.GetPrefixRootNode("a0scope").getOrThrow().suffixes.isNone())
    }

    @TestCase
    func searcherOverlayDeleteIsolationWithSymbolIdCache(): Unit {
        let parent = ASTContext(Package())
        let node = VarDecl()
        let symbol = Symbol("anchor", node: Some(node))
        node.symbol = Some(symbol)
        parent.symbolTable.add(symbol)
        parent.invertedIndex.Index(symbol, withTrie: false)
        let overlay = parent.ForkForBodyOverlay()
        let query = NameQuery("anchor")
        @Expect(parent.searcher.Search(parent, query).size, 1)
        overlay.searcher.SetCache(parent.searcher.GetCache())
        @Expect(overlay.searcher.GetCache().size, 1)
        @Expect(overlay.searcher.Search(overlay, query).size, 1)
        overlay.DeleteCurrentInvertedIndexes(node)
        @Expect(overlay.searcher.Search(overlay, query).size, 0)
        @Expect(parent.searcher.Search(parent, query).size, 1)

        let apply = overlay.TakeBodyEdits()
        @Expect(parent.searcher.Search(parent, query).size, 1)
        apply(parent)
        @Expect(parent.searcher.Search(parent, query).size, 0)
        @Expect(overlay.searcher.Search(overlay, query).size, 0)
    }

    @TestCase
    func overlayDeleteHidesScopeGateInOverlayOnly(): Unit {
        let parent = ASTContext(Package())
        let node = VarDecl()
        node.scopeName = "a_gate"
        let gate = Symbol("gate", node: Some(node))
        node.symbol = Some(gate)
        parent.invertedIndex.Index(gate, withTrie: false)
        let overlay = parent.ForkForBodyOverlay()
        @Assert(refEq(GetScopeGate(overlay, node.scopeName).getOrThrow(), gate))

        overlay.DeleteCurrentInvertedIndexes(node)
        @Expect(GetScopeGate(overlay, node.scopeName).isNone())
        @Expect(refEq(GetScopeGate(parent, node.scopeName).getOrThrow(), gate))
    }

    @TestCase
    func positionQueriesCombineWithPrimitiveNamePostings(): Unit {
        let ctx = ASTContext(Package())
        let first = VarDecl()
        first.begin = Position(1, 2, 3)
        first.end = Position(1, 2, 5)
        let second = VarDecl()
        second.begin = Position(1, 2, 8)
        second.end = Position(1, 2, 10)
        let a = Symbol("v", node: Some(first))
        let b = Symbol("v", node: Some(second))
        ctx.invertedIndex.Index(a)
        ctx.invertedIndex.Index(b)
        let query = CompoundQuery(QueryKind.AND)
        query.children.add(NameQuery("v"))
        query.children.add(PositionQuery(Position(1, 2, 4)))
        let matches = ctx.searcher.Search(ctx, query)
        @Assert(matches.size, 1)
        @Expect(refEq(matches[0], a))
    }

    @TestCase
    func equalFieldIdPositionEqFallbackMatchesBaselineMembers(): Unit {
        let ctx = ASTContext(Package())
        let first = VarDecl()
        first.begin = Position(1, 2, 1)
        first.end = Position(1, 2, 2)
        first.scopeLevel = 0
        let second = VarDecl()
        second.begin = Position(1, 2, 2)
        second.end = Position(1, 2, 2)
        second.scopeLevel = 1
        let a = Symbol("v", node: Some(first))
        let b = Symbol("v", node: Some(second))
        b.hashID.fieldID = a.hashID.fieldID
        ctx.invertedIndex.Index(a, withTrie: true)
        ctx.invertedIndex.Index(b, withTrie: true)

        let res = ctx.searcher.Search(ctx, PositionQuery(Position(1, 2, 3), comparator: PositionCompare.EQ))
        @Assert(res.size, 2)
        @Expect(refEq(res[0], b) && refEq(res[1], a))
    }

    @TestCase
    func suffixTrie(): Unit {
        let suffixTrie = Trie()
        suffixTrie.Insert("var_decl")
        suffixTrie.Insert("ref_type")
        suffixTrie.Insert("member_access")
        suffixTrie.Insert("func_decl")
        suffixTrie.Insert("ref_expr")
        suffixTrie.Insert("record_decl")
        suffixTrie.Insert("class_decl")
        let results = suffixTrie.SuffixMatch("decl")
        sortStrings(results)
        @Expect(equalStrings(results, ["class_decl", "func_decl", "record_decl", "var_decl"]))
    }

    @TestCase
    func searchBigColumn(): Unit {
        PosSearchApi.MAX_DIGITS_FILE = 4
        PosSearchApi.MAX_DIGITS_LINE = 5
        PosSearchApi.MAX_DIGITS_COLUMN = 5
        PosSearchApi.UpdatePosLimit(0u64, 1, 224650)
        @Expect(PosSearchApi.MAX_DIGITS_FILE, 4)
        @Expect(PosSearchApi.MAX_DIGITS_LINE, 5)
        @Expect(PosSearchApi.MAX_DIGITS_COLUMN, 6)
    }

    @TestCase
    func posAscIsStrictWeakOrderAcrossMixedCjmpAndOrdinaryFiles(): Unit {
        func makeSym(fileID: UInt64, path: String, isCommon: Bool, isSpecific: Bool, line: Int64): Symbol {
            let file = File()
            file.filePath = path
            file.isCommon = isCommon
            file.isSpecific = isSpecific
            let node = VarDecl()
            node.curFile = Some(file)
            node.begin = Position(fileID, line, 1)
            node.end = Position(fileID, line, 5)
            return Symbol(path, node: Some(node))
        }

        let commonZ = makeSym(1u64, "z.cj", true, false, 1)
        let ordinaryM = makeSym(2u64, "m.cj", false, false, 1)
        let specificA = makeSym(3u64, "a.cj", false, true, 1)
        let ordinaryA = makeSym(1u64, "a.cj", false, false, 2)
        let specificA2 = makeSym(4u64, "a.cj", false, true, 2)
        let noNode = Symbol("none", node: None)
        let items = [commonZ, ordinaryM, specificA, ordinaryA, specificA2, noNode]

        // Irreflexivity, asymmetry, and transitivity across all triples.
        for (a in items) {
            @Expect(Sort.PosAsc(a, a), false)
            for (b in items) {
                if (Sort.PosAsc(a, b)) {
                    @Expect(Sort.PosAsc(b, a), false)
                }
                for (c in items) {
                    if (Sort.PosAsc(a, b) && Sort.PosAsc(b, c)) {
                        @Expect(Sort.PosAsc(a, c), true)
                    }
                }
            }
        }
        // Within CJMP bucket, filePath order holds: specificA ("a.cj") < commonZ ("z.cj").
        @Expect(Sort.PosAsc(specificA, commonZ), true)
        // Within ordinary bucket, fileID order holds: ordinaryA (1) < ordinaryM (2).
        @Expect(Sort.PosAsc(ordinaryA, ordinaryM), true)
    }
}
