package cjcj::ast

import std.collection.*
import std.sort.*

public class InvertedIndex {
    private static let empty = SymbolIdSet()
    private static let kindOrder = SortedKindIndices()
    private let symbols = ArrayList<Symbol>(0)
    private let symbolToLocal = HashMap<UInt32, UInt32>()
    private let namePostings = HashMap<UInt32, SymbolIdSet>()
    private let scopeNamePostings = HashMap<UInt32, SymbolIdSet>()
    private let astKindPostings = Array<Option<SymbolIdSet>>(128, repeat: None)
    private let scopeLevelPostings = Array<Option<SymbolIdSet>>(32, repeat: None)
    private let sparseScopeLevels = HashMap<UInt32, SymbolIdSet>()
    private let scopeGateIds = HashMap<UInt32, UInt32>()
    private let deletedLocalIds = HashSet<UInt32>()
    private let unindexedDeletedIds = HashSet<UInt32>()

    // A read-only spelling lookup for the StrIds used by this index. The
    // collision chain stores IDs, and compares against the canonical spelling.
    private let spellingHeads = HashMap<Int64, UInt32>()
    private let spellingNext = HashMap<UInt32, UInt32>(0)
    private let interner = StringInterner.Global()

    public let nameTrie = Trie()
    public let scopeNameTrie = Trie(recordSuffixes: false)
    public let astKindTrie = Trie()
    public let posBeginTrie = Trie()
    public let posEndTrie = Trie()
    public var minPos: Position = BEGIN_POSITION
    public var maxPos: Position = Position(0, 1000000, 10000)
    internal var generation: UInt64 = 0

    public init() {}

    internal prop SymbolCount: Int64 { get() { symbols.size } }
    internal prop HasScopeNames: Bool { get() { !scopeNamePostings.isEmpty() } }
    internal prop HasPostings: Bool { get() { !namePostings.isEmpty() } }

    public func SymbolAt(local: UInt32): Symbol { symbols[Int64(local)] }
    internal func LocalId(symbol: Symbol): Option<UInt32> { symbolToLocal.get(symbol.symbolId.raw) }

    internal func Register(symbol: Symbol): UInt32 {
        if (let Some(id) <- LocalId(symbol)) { return id }
        let id = UInt32(symbols.size)
        symbols.add(symbol)
        symbolToLocal[symbol.symbolId.raw] = id
        return id
    }

    public func IsDeleted(symbol: Symbol): Bool {
        if (let Some(id) <- LocalId(symbol)) { return deletedLocalIds.contains(id) }
        return unindexedDeletedIds.contains(symbol.symbolId.raw)
    }

    private func FindSpelling(value: String, head: UInt32): UInt32 {
        var id = head
        while (id != 0) {
            if (interner.EqualsString(StrId(id), value)) { return id }
            id = spellingNext.get(id) ?? 0u32
        }
        return 0
    }

    private func Lookup(value: String): UInt32 {
        return FindSpelling(value, spellingHeads.get(value.hashCode()) ?? 0u32)
    }

    private func Intern(value: String): UInt32 {
        let hash = value.hashCode()
        let head = spellingHeads.get(hash) ?? 0u32
        let known = FindSpelling(value, head)
        if (known != 0) { return known }
        let id = interner.Intern(value).raw
        if (head != 0) { spellingNext[id] = head }
        spellingHeads[hash] = id
        return id
    }

    public func GetScopeGate(scopeName: String): Option<Symbol> {
        return scopeGateIds.get(Lookup(scopeName)).map { id => SymbolAt(id) }
    }

    public func IndexScopeName(scopeName: String): Unit {
        scopeNameTrie.Insert(scopeName)
    }

    // Legacy collection access materializes a snapshot on demand.
    public prop nameIndexes: HashMap<String, SymbolSet> {
        get() {
            let out = HashMap<String, SymbolSet>(namePostings.size)
            for ((id, values) in namePostings) {
                out[interner.Materialize(StrId(id))] = MaterializePosting(values)
            }
            return out
        }
    }

    public prop scopeLevelIndexes: HashMap<UInt32, SymbolSet> {
        get() {
            let out = HashMap<UInt32, SymbolSet>()
            for (i in 0..scopeLevelPostings.size) {
                if (let Some(values) <- scopeLevelPostings[i]) { out[UInt32(i)] = MaterializePosting(values) }
            }
            for ((level, values) in sparseScopeLevels) { out[level] = MaterializePosting(values) }
            return out
        }
    }

    private func MaterializePosting(values: SymbolIdSet): SymbolSet {
        let out = SymbolSet(values.size)
        for (offset in 1..=values.size) { out.add(Ptr<Symbol>(SymbolAt(values.IdAt(values.size - offset)))) }
        return out
    }

    internal func ByName(name: String): SymbolIdSet { namePostings.get(Lookup(name)) ?? empty }
    internal func ByScope(name: String): SymbolIdSet { scopeNamePostings.get(Lookup(name)) ?? empty }

    internal func NamesMatching(names: ArrayList<String>, scopes!: Bool = false): SymbolIdSet {
        let map = if (scopes) { scopeNamePostings } else { namePostings }
        let keys = ArrayList<UInt64>(0)
        for (name in names) {
            if (let Some(values) <- map.get(Lookup(name))) { values.AppendTo(keys) }
        }
        return SymbolIdSet.FromKeys(keys)
    }

    internal func AllNames(scopes!: Bool = false): SymbolIdSet {
        let map = if (scopes) { scopeNamePostings } else { namePostings }
        let keys = ArrayList<UInt64>(symbols.size)
        for ((_, values) in map) { values.AppendTo(keys) }
        return SymbolIdSet.FromKeys(keys)
    }

    private static func SortedKindIndices(): Array<Int64> {
        let indices = Array<Int64>(AST_KIND_VALUES.size, { i => i })
        sort(indices, by: { x: Int64, y: Int64 => AST_KIND_VALUES[x].compare(AST_KIND_VALUES[y]) })
        return indices
    }

    internal func ByAstKind(name: String): SymbolIdSet {
        var low: Int64 = 0
        var high = kindOrder.size
        while (low < high) {
            let mid = low + (high - low) / 2
            let kind = kindOrder[mid]
            let spelling = AST_KIND_VALUES[kind]
            if (spelling == name) { return astKindPostings[kind] ?? empty }
            if (spelling < name) { low = mid + 1 } else { high = mid }
        }
        return empty
    }

    internal func AstKindsMatching(suffix: String): SymbolIdSet {
        let keys = ArrayList<UInt64>(0)
        for (i in 0..AST_KIND_VALUES.size) {
            let name = AST_KIND_VALUES[i]
            if (suffix.isEmpty() || (name.size > suffix.size && name.endsWith(suffix))) {
                if (let Some(values) <- astKindPostings[i]) { values.AppendTo(keys) }
            }
        }
        return SymbolIdSet.FromKeys(keys)
    }

    private func ScopeLevel(level: UInt32): Option<SymbolIdSet> {
        return if (Int64(level) < scopeLevelPostings.size) { scopeLevelPostings[Int64(level)] }
            else { sparseScopeLevels.get(level) }
    }

    internal func ByScopeLevel(level: UInt32): SymbolIdSet { ScopeLevel(level) ?? empty }

    internal func MatchingScopeLevels(query: ScopeLevelQuery): SymbolIdSet {
        let keys = ArrayList<UInt64>(0)
        for (i in 0..scopeLevelPostings.size where query.MatchLevel(UInt32(i))) {
            if (let Some(values) <- scopeLevelPostings[i]) { values.AppendTo(keys) }
        }
        for ((level, values) in sparseScopeLevels) {
            if (query.MatchLevel(level)) { values.AppendTo(keys) }
        }
        return SymbolIdSet.FromKeys(keys)
    }

    // Local IDs stay valid across independent copies of the current registry.
    public func Clone(): InvertedIndex {
        let out = InvertedIndex()
        out.symbols.add(all: symbols)
        for ((id, local) in symbolToLocal) { out.symbolToLocal[id] = local }
        for ((id, head) in spellingHeads) { out.spellingHeads[id] = head }
        for ((id, next) in spellingNext) { out.spellingNext[id] = next }
        for ((id, values) in namePostings) { out.namePostings[id] = values.Copy() }
        for ((id, values) in scopeNamePostings) { out.scopeNamePostings[id] = values.Copy() }
        for ((id, values) in sparseScopeLevels) { out.sparseScopeLevels[id] = values.Copy() }
        for (i in 0..astKindPostings.size) { out.astKindPostings[i] = astKindPostings[i].map { values => values.Copy() } }
        for (i in 0..scopeLevelPostings.size) {
            out.scopeLevelPostings[i] = scopeLevelPostings[i].map { values => values.Copy() }
        }
        for ((name, id) in scopeGateIds) { out.scopeGateIds[name] = id }
        for (id in deletedLocalIds) { out.deletedLocalIds.add(id) }
        for (id in unindexedDeletedIds) { out.unindexedDeletedIds.add(id) }
        out.nameTrie.root = nameTrie.Clone().root
        out.scopeNameTrie.root = scopeNameTrie.Clone().root
        out.astKindTrie.root = astKindTrie.Clone().root
        out.posBeginTrie.root = posBeginTrie.Clone().root
        out.posEndTrie.root = posEndTrie.Clone().root
        out.minPos = minPos
        out.maxPos = maxPos
        return out
    }

    public func Reset(): Unit {
        generation++
        symbols.clear()
        symbolToLocal.clear()
        deletedLocalIds.clear()
        unindexedDeletedIds.clear()
        namePostings.clear()
        scopeNamePostings.clear()
        scopeGateIds.clear()
        spellingHeads.clear()
        spellingNext.clear()
        sparseScopeLevels.clear()
        for (i in 0..astKindPostings.size) { astKindPostings[i] = None }
        for (i in 0..scopeLevelPostings.size) { scopeLevelPostings[i] = None }
        nameTrie.Reset()
        scopeNameTrie.Reset(TOPLEVEL_SCOPE_NAME)
        astKindTrie.Reset()
        for (kindName in AST_KIND_VALUES) { astKindTrie.Insert(kindName) }
        posBeginTrie.Reset()
        posEndTrie.Reset()
    }

    private func Posting(map: HashMap<UInt32, SymbolIdSet>, id: UInt32): SymbolIdSet {
        if (let Some(values) <- map.get(id)) { return values }
        let values = SymbolIdSet()
        map[id] = values
        return values
    }

    private func Posting(table: Array<Option<SymbolIdSet>>, i: Int64): SymbolIdSet {
        if (let Some(values) <- table[i]) { return values }
        let values = SymbolIdSet()
        table[i] = Some(values)
        return values
    }

    public func Index(symbol: Symbol, withTrie!: Bool = true): Unit {
        generation++
        let id = Register(symbol)
        deletedLocalIds.remove(id)
        unindexedDeletedIds.remove(symbol.symbolId.raw)
        let key = SymbolIdSet.Key(symbol, id)
        let scopeName = GetScopeNameWithoutTail(symbol.scopeName)
        Posting(namePostings, Intern(symbol.name)).Add(key)
        Posting(scopeNamePostings, Intern(scopeName)).Add(key)
        if (symbol.scopeName.contains(CHILD_SCOPE_SEPARATOR)) {
            scopeGateIds[Intern(symbol.scopeName)] = id
        }
        let level = Int64(symbol.scopeLevel)
        if (level < scopeLevelPostings.size) {
            Posting(scopeLevelPostings, level).Add(key)
        } else {
            Posting(sparseScopeLevels, symbol.scopeLevel).Add(key)
        }
        Posting(astKindPostings, ASTKindIndex(symbol.astKind)).Add(key)
        if (withTrie) {
            nameTrie.Insert(symbol.name, symbol)
            if (let Some(node) <- symbol.node) {
                posBeginTrie.Insert(PosSearchApi.PosToStr(node.begin), symbol)
                posEndTrie.Insert(PosSearchApi.PosToStr(node.end), symbol)
                updatePositionRange(node.begin)
                updatePositionRange(node.end)
            }
        }
    }

    public func Delete(symbol: Symbol): Unit {
        DeleteId(symbol.symbolId.raw)
    }

    internal func DeleteId(symbolId: UInt32): Unit {
        let id = symbolToLocal.get(symbolId) ?? return MarkUnindexedDeleted(symbolId)
        if (!deletedLocalIds.add(id)) { return }
        generation++
        let symbol = SymbolAt(id)
        let key = SymbolIdSet.Key(symbol, id)
        ByName(symbol.name).Remove(key)
        ByScope(GetScopeNameWithoutTail(symbol.scopeName)).Remove(key)
        if (symbol.scopeName.contains(CHILD_SCOPE_SEPARATOR)) {
            scopeGateIds.remove(Lookup(symbol.scopeName))
        }
        ByScopeLevel(symbol.scopeLevel).Remove(key)
        if (let Some(values) <- astKindPostings[ASTKindIndex(symbol.astKind)]) { values.Remove(key) }
        if (nameTrie.root.HasChildren()) { nameTrie.Delete(symbol.name, symbol) }
        if (let Some(node) <- symbol.node) {
            if (posBeginTrie.root.HasChildren()) {
                posBeginTrie.Delete(PosSearchApi.PosToStr(node.begin), symbol)
            }
            if (posEndTrie.root.HasChildren()) {
                posEndTrie.Delete(PosSearchApi.PosToStr(node.end), symbol)
            }
        }
    }

    private func MarkUnindexedDeleted(symbolId: UInt32): Unit {
        if (unindexedDeletedIds.add(symbolId)) { generation++ }
    }

    private func updatePositionRange(pos: Position): Unit {
        if (pos.IsZero()) { return }
        if (pos < minPos) { minPos = pos }
        if (maxPos < pos) { maxPos = pos }
    }
}
