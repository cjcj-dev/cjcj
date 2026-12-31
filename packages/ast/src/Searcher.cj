package cjcj::ast

import cjcj::utils.{CJC_ASSERT, FileUtil}
import std.collection.*
import std.sort.*

public class TrieNode {
    public var c: UInt8 = 0u8
    public var value: String = ""
    public var prefix: String = ""
    public var depth: UInt32 = 0u32
    public var parent: Option<TrieNode> = None
    public var next: Option<TreeMap<UInt8, TrieNode>> = None
    public var suffixes: Option<HashSet<String>> = None
    public var ids: Option<SymbolSet> = None

    public init() {}

    public init(c: UInt8) {
        this.c = c
    }

    internal func HasChildren(): Bool { !next.isEmpty() }

    internal func GetOrAddChild(byte: UInt8): TrieNode {
        let children = if (let Some(values) <- next) {
            values
        } else {
            let values = TreeMap<UInt8, TrieNode>()
            next = Some(values)
            values
        }
        if (let Some(child) <- children.get(byte)) { return child }
        let child = TrieNode(byte)
        children[byte] = child
        return child
    }

    internal func AddId(symbol: Ptr<Symbol>): Unit {
        if (let Some(values) <- ids) {
            values.add(symbol)
        } else {
            let values = SymbolSet()
            values.add(symbol)
            ids = Some(values)
        }
    }

    internal func AddSuffix(suffix: String): Unit {
        if (let Some(values) <- suffixes) {
            values.add(suffix)
        } else {
            let values = HashSet<String>()
            values.add(suffix)
            suffixes = Some(values)
        }
    }
}

// Collection reads remain usable when the backing collection is absent.
extend Option<TreeMap<UInt8, TrieNode>> {
    public func get(byte: UInt8): Option<TrieNode> {
        if (let Some(children) <- this) { return children.get(byte) }
        return None
    }

    public func isEmpty(): Bool {
        if (let Some(children) <- this) { return children.isEmpty() }
        return true
    }
}

@When[test]
extend Option<SymbolSet> {
    public func contains(value: Ptr<Symbol>): Bool {
        if (let Some(values) <- this) { return values.contains(value) }
        return false
    }
}

public class Trie {
    public var root: TrieNode = TrieNode(82u8)
    private let recordSuffixes: Bool

    public init(recordSuffixes!: Bool = true) {
        this.recordSuffixes = recordSuffixes
    }

    public func Clone(): Trie {
        let out = Trie(recordSuffixes: recordSuffixes)
        out.root = CloneNode(root, None)
        return out
    }

    private func CloneNode(node: TrieNode, parent: Option<TrieNode>): TrieNode {
        let out = TrieNode(node.c)
        out.value = node.value
        out.prefix = node.prefix
        out.depth = node.depth
        if (node.parent.isSome()) { out.parent = parent }
        if (let Some(suffixes) <- node.suffixes) {
            out.suffixes = Some(HashSet<String>(suffixes))
        }
        out.ids = node.ids.map { values => values.Copy() }
        if (let Some(children) <- node.next) {
            let copied = TreeMap<UInt8, TrieNode>()
            for ((key, child) in children) { copied[key] = CloneNode(child, Some(out)) }
            out.next = Some(copied)
        }
        return out
    }

    public func Reset(): Unit {
        root = TrieNode(82u8)
    }

    public func Reset(value: String): Unit {
        Reset()
        Insert(value)
    }

    public func Insert(value: String): Unit {
        Insert(value, None)
    }

    public func Insert(value: String, symbol: Symbol): Unit {
        Insert(value, Some(Ptr<Symbol>(symbol)))
    }

    private func Insert(value: String, id: Option<Ptr<Symbol>>): Unit {
        var node = root
        for (idx in 0..value.size) {
            let child = node.GetOrAddChild(value[idx])
            if (let Some(symbol) <- id) {
                child.depth = node.depth + 1u32
                child.parent = node
                child.AddId(symbol)
            }
            child.prefix = value[..idx + 1]
            if (recordSuffixes && idx + 1 < value.size) {
                child.AddSuffix(value[idx + 1..])
            }
            node = child
        }
        node.value = value
    }

    public func Delete(value: String, symbol: Symbol): Unit {
        var node = root
        let id = Ptr<Symbol>(symbol)
        for (idx in 0..value.size) {
            node = node.next.get(value[idx]) ?? return ()
            if (let Some(values) <- node.ids) { values.remove(id) }
        }
    }

    public func PrefixMatch(prefix: String): ArrayList<String> {
        let out = ArrayList<String>()
        if (let Some(node) <- GetPrefixRootNode(prefix)) { collect(node, out) }
        return out
    }

    public func GetPrefixRootNode(prefix: String): Option<TrieNode> {
        var node = root
        for (idx in 0..prefix.size) {
            node = node.next.get(prefix[idx]) ?? return None
        }
        return node
    }

    public func SuffixMatch(suffix: String): ArrayList<String> {
        let out = ArrayList<String>()
        if (recordSuffixes) { collectSuffix(root, suffix, out) }
        return out
    }

    private func collect(node: TrieNode, out: ArrayList<String>): Unit {
        if (!node.value.isEmpty()) { out.add(node.value) }
        if (let Some(children) <- node.next) {
            for ((_, child) in children) { collect(child, out) }
        }
    }

    private func collectSuffix(node: TrieNode, suffix: String, out: ArrayList<String>): Unit {
        if (let Some(values) <- node.suffixes) {
            if (values.contains(suffix)) { out.add(node.prefix + suffix) }
        }
        if (let Some(children) <- node.next) {
            for ((_, child) in children) { collectSuffix(child, suffix, out) }
        }
    }
}

public class PosSearchApi {
    public static var MAX_DIGITS_FILE: Int64 = 4
    public static var MAX_DIGITS_LINE: Int64 = 5
    public static var MAX_DIGITS_COLUMN: Int64 = 5
    public static let MAX_LINE: Int64 = 1000000
    public static let MAX_COLUMN: Int64 = 10000

    public init() {}

    public static func UpdatePosLimit(fileId: UInt64, line: Int64, column: Int64): Unit {
        let fileDigits = countDigitsUInt(fileId)
        let lineDigits = countDigitsInt(line)
        let columnDigits = countDigitsInt(column)
        if (fileDigits > MAX_DIGITS_FILE) {
            MAX_DIGITS_FILE = fileDigits
        }
        if (lineDigits > MAX_DIGITS_LINE) {
            MAX_DIGITS_LINE = lineDigits
        }
        if (columnDigits > MAX_DIGITS_COLUMN) {
            MAX_DIGITS_COLUMN = columnDigits
        }
    }

    public static func GetMaxDigitsPostion(): Int64 {
        return MAX_DIGITS_FILE + MAX_DIGITS_LINE + MAX_DIGITS_COLUMN
    }

    public static func PosToStr(pos: Position): String {
        return fillZeroUInt(pos.fileID, MAX_DIGITS_FILE) +
            fillZeroInt(pos.line, MAX_DIGITS_LINE) +
            fillZeroInt(pos.column, MAX_DIGITS_COLUMN)
    }

    public static func FindCommonRootInPosTrie(posTrie: Trie, pos: Position): TrieNode {
        return FindCommonRootInPosTrie(posTrie, PosToStr(pos))
    }

    public static func FindCommonRootInPosTrie(posTrie: Trie, pos: String): TrieNode {
        var node = posTrie.root
        for (byte in pos.toArray()) {
            if (let Some(child) <- node.next.get(byte)) {
                node = child
            } else {
                return node
            }
        }
        return node
    }

    public static func GetIDsWithinPosXByRange(posTrie: Trie, startPos: Position, endPos: Position,
        isLeftClose!: Bool = true, isRightClose!: Bool = false): SymbolSet {
        let out = SymbolSet()
        if (endPos <= startPos) {
            return out
        }
        let left = GetIDsGreaterThanPos(posTrie, startPos, isClose: isLeftClose)
        let right = GetIDsLessThanPos(posTrie, endPos, isClose: isRightClose)
        for (symbol in left) {
            if (right.contains(symbol)) {
                out.add(symbol)
            }
        }
        return out
    }

    public static func GetIDsGreaterThanPos(posTrie: Trie, pos: Position,
        isClose!: Bool = true): SymbolSet {
        let out = SymbolSet()
        VisitGreaterThan(posTrie, pos, isClose, { values => for (symbol in values) { out.add(symbol) } })
        return out
    }

    internal static func VisitGreaterThan(posTrie: Trie, pos: Position, isClose: Bool,
        visit: (SymbolSet) -> Unit): Unit {
        let posStr = PosToStr(pos)
        var node = FindCommonRootInPosTrie(posTrie, posStr)
        var close = isClose
        while (Int64(node.depth) > MAX_DIGITS_FILE) {
            if (Int64(node.depth) != GetMaxDigitsPostion()) {
                let target = posStr[Int64(node.depth)]
                if (let Some(children) <- node.next) {
                    for ((key, child) in children) {
                        if (if (close) { key >= target } else { key > target }) {
                            if (let Some(values) <- child.ids) { visit(values) }
                        }
                    }
                }
                close = false
            }
            node = node.parent ?? return ()
        }
    }

    public static func GetIDsLessThanPos(posTrie: Trie, pos: Position,
        isClose!: Bool = true): SymbolSet {
        let out = SymbolSet()
        VisitLessThan(posTrie, pos, isClose, { values => for (symbol in values) { out.add(symbol) } })
        return out
    }

    internal static func VisitLessThan(posTrie: Trie, pos: Position, isClose: Bool,
        visit: (SymbolSet) -> Unit): Unit {
        let posStr = PosToStr(pos)
        var node = FindCommonRootInPosTrie(posTrie, posStr)
        let close = Box<Bool>(isClose)
        while (Int64(node.depth) > MAX_DIGITS_FILE) {
            if (Int64(node.depth) == GetMaxDigitsPostion()) {
                CJC_ASSERT(!node.HasChildren())
            } else {
                VisitLessThanOfDepth(node, posStr, close, visit)
            }
            node = node.parent ?? return ()
        }
    }

    public static func GetIDsLessThanPosOfDepth(
        n: TrieNode, posStr: String, ids: SymbolSet, isClose: Box<Bool>): Unit {
        VisitLessThanOfDepth(n, posStr, isClose, { values => for (symbol in values) { ids.add(symbol) } })
    }

    private static func VisitLessThanOfDepth(
        n: TrieNode, posStr: String, isClose: Box<Bool>, visit: (SymbolSet) -> Unit): Unit {
        let target = posStr[Int64(n.depth)]
        if (let Some(children) <- n.next) {
            for ((key, child) in children) {
                if (key >= target) {
                    if (isClose.value && key == target) {
                        if (let Some(values) <- child.ids) { visit(values) }
                    }
                    isClose.value = false
                    break
                }
                if (let Some(values) <- child.ids) { visit(values) }
            }
        }
    }

    private static func fillZeroUInt(value: UInt64, width: Int64): String {
        var out = "${value}"
        while (out.size < width) {
            out = "0" + out
        }
        return out
    }

    private static func fillZeroInt(value: Int64, width: Int64): String {
        var out = "${value}"
        while (out.size < width) {
            out = "0" + out
        }
        return out
    }

    private static func countDigitsUInt(value: UInt64): Int64 {
        return "${value}".size
    }

    private static func countDigitsInt(value: Int64): Int64 {
        return "${value}".size
    }
}

public class Sort {
    public init() {}

    public static func PosAsc(left: Symbol, right: Symbol): Bool {
        if (let Some(leftNode) <- left.node) {
            if (let Some(rightNode) <- right.node) {
                let leftIsCjmp = if (let Some(leftFile) <- leftNode.curFile) {
                    leftFile.isCommon || leftFile.isSpecific
                } else {
                    false
                }
                let rightIsCjmp = if (let Some(rightFile) <- rightNode.curFile) {
                    rightFile.isCommon || rightFile.isSpecific
                } else {
                    false
                }
                if (leftIsCjmp != rightIsCjmp) {
                    return !leftIsCjmp
                }
                if (leftIsCjmp) {
                    let leftPath = leftNode.curFile.getOrThrow().filePath
                    let rightPath = rightNode.curFile.getOrThrow().filePath
                    if (leftPath != rightPath) {
                        return leftPath < rightPath
                    }
                } else if (leftNode.begin.fileID != rightNode.begin.fileID) {
                    return leftNode.begin.fileID < rightNode.begin.fileID
                }
                if (leftNode.begin < rightNode.begin) {
                    return true
                }
                if (rightNode.begin < leftNode.begin) {
                    return false
                }
                if (leftNode.end == rightNode.end) {
                    return ASTKindIndex(left.astKind) < ASTKindIndex(right.astKind)
                }
                return rightNode.end < leftNode.end
            }
            return false
        }
        if (let Some(_) <- right.node) {
            return true
        }
        if (left.hashID != right.hashID) {
            return left.hashID < right.hashID
        }
        if (left.name != right.name) {
            return left.name < right.name
        }
        return left.scopeName < right.scopeName
    }

    public static func PosDesc(left: Symbol, right: Symbol): Bool {
        return Sort.PosAsc(right, left)
    }
}

public enum SearchOrder {
    | POS_ASC
    | POS_DESC
}

private func SearchOrderIndex(order: SearchOrder): Int64 {
    return match (order) {
        case SearchOrder.POS_ASC => 0
        case SearchOrder.POS_DESC => 1
    }
}

extend SearchOrder <: Equatable<SearchOrder> {
    public operator func ==(right: SearchOrder): Bool {
        return SearchOrderIndex(this) == SearchOrderIndex(right)
    }

    public operator func !=(right: SearchOrder): Bool {
        return !(this == right)
    }
}

// Normally the index owns every candidate. Fallback scans may also encounter
// entries added directly to symbolTable. Give those entries temporary IDs
// without mutating the index shared by body workers.
private class SearchSymbols {
    let index: InvertedIndex
    private let table: ArrayList<Symbol>
    private let indexedCount: Int64

    init(ctx: ASTContext) {
        index = ctx.invertedIndex
        table = ctx.symbolTable
        indexedCount = index.SymbolCount
    }

    func At(id: UInt32): Symbol {
        let i = Int64(id)
        return if (i < indexedCount) { index.SymbolAt(id) } else { table[i - indexedCount] }
    }

    func Match(ctx: ASTContext, query: Option<Query>): SymbolIdSet {
        let keys = ArrayList<UInt64>(0)
        let unindexed = HashMap<UInt32, UInt32>(0)
        for (i in 0..table.size) {
            let symbol = table[i]
            if (ctx.IsSymbolDeleted(symbol)) { continue }
            if ((let Some(matcher) <- query) && !matcher.Match(symbol)) { continue }
            var id = index.LocalId(symbol) ?? unindexed.get(symbol.symbolId.raw) ?? UInt32.Max
            if (id == UInt32.Max) {
                id = UInt32(indexedCount + i)
                unindexed[symbol.symbolId.raw] = id
            }
            keys.add(SymbolIdSet.Key(symbol, id))
        }
        return SymbolIdSet.FromKeys(keys)
    }
}

public class Searcher {
    private var cache = HashMap<String, Array<UInt32>>()
    private var cacheIndex: Option<InvertedIndex> = None
    private var cacheGeneration: UInt64 = 0
    private var hasDetachedCache = false

    public init() {}

    internal init(index: InvertedIndex) {
        cacheIndex = Some(index)
        cacheGeneration = index.generation
    }

    public func Search(ctx: ASTContext, query: String, order!: SearchOrder = SearchOrder.POS_DESC): ArrayList<Symbol> {
        let parsed = ParseQuery(query)
        return Search(ctx, parsed, order: order)
    }

    public func Search(ctx: ASTContext, query: String, fileHashes: HashSet<UInt64>,
        order!: SearchOrder = SearchOrder.POS_DESC): ArrayList<Symbol> {
        let parsed = ParseQuery(query)
        parsed.AddFileHashes(fileHashes)
        return Search(ctx, parsed, order: order)
    }

    public func Search(ctx: ASTContext, query: String, fileHashes: ArrayList<UInt64>,
        order!: SearchOrder = SearchOrder.POS_DESC): ArrayList<Symbol> {
        let parsed = ParseQuery(query)
        for (fileHash in fileHashes) {
            parsed.AddFileHash(fileHash)
        }
        return Search(ctx, parsed, order: order)
    }

    public func Search(ctx: ASTContext, query: Query, order!: SearchOrder = SearchOrder.POS_DESC): ArrayList<Symbol> {
        let index = ctx.invertedIndex
        BindCache(index)
        let key = NormalizeQuery(query, order: order)
        if (let Some(ids) <- cache.get(key)) {
            let out = ArrayList<Symbol>(ids.size)
            for (id in ids) {
                let symbol = index.SymbolAt(id)
                if (!ctx.IsSymbolDeleted(symbol) && InFiles(query, symbol)) { out.add(symbol) }
            }
            return out
        }
        let symbols = SearchSymbols(ctx)
        let ids = PerformSearch(ctx, symbols, query)
        let out = FilterAndSortSearchResult(ctx, symbols, ids, query, order: order)
        if (let Some(encoded) <- EncodeCacheEntry(index, out)) { cache[key] = encoded }
        return out
    }

    private func BindCache(index: InvertedIndex): Unit {
        if (let Some(previous) <- cacheIndex) {
            if (refEq(previous, index) && cacheGeneration == index.generation) { return }
        }
        let detached: Option<HashMap<String, ArrayList<Symbol>>> = if (hasDetachedCache) {
            Some(GetCache())
        } else {
            None
        }
        cache.clear()
        cacheIndex = Some(index)
        cacheGeneration = index.generation
        hasDetachedCache = false
        if (let Some(values) <- detached) { SetCache(values) }
    }

    private func EncodeCacheEntry(index: InvertedIndex, values: ArrayList<Symbol>): Option<Array<UInt32>> {
        let ids = Array<UInt32>(values.size, repeat: 0u32)
        for (i in 0..values.size) {
            ids[i] = index.LocalId(values[i]) ?? return None
        }
        return ids
    }

    public func CacheSize(): Int64 {
        return cache.size
    }

    public func TrimCacheIfLarge(limit!: Int64 = 1024): Unit {
        if (cache.size > limit) {
            InvalidateCache()
        }
    }

    public func InvalidateCache(): Unit {
        cache = HashMap<String, Array<UInt32>>()
        if (hasDetachedCache) {
            cacheIndex = None
            hasDetachedCache = false
        }
    }

    public func InvalidateCacheBut(query: String): Unit {
        let keysToRemove = ArrayList<String>()
        for ((key, _) in cache) {
            if (!key.contains(query)) {
                keysToRemove.add(key)
            }
        }
        for (key in keysToRemove) {
            cache.remove(key)
        }
    }

    public func SetCache(newCache: HashMap<String, ArrayList<Symbol>>): Unit {
        cache.clear()
        let index = if ((let Some(bound) <- cacheIndex) && !hasDetachedCache) {
            bound
        } else {
            let detached = InvertedIndex()
            cacheIndex = Some(detached)
            hasDetachedCache = true
            detached
        }
        cacheGeneration = index.generation
        for ((key, values) in newCache) {
            if (hasDetachedCache) {
                for (symbol in values) { let _ = index.Register(symbol) }
            }
            if (let Some(ids) <- EncodeCacheEntry(index, values)) { cache[key] = ids }
        }
    }

    public func GetCache(): HashMap<String, ArrayList<Symbol>> {
        let out = HashMap<String, ArrayList<Symbol>>()
        if ((let Some(index) <- cacheIndex) && cacheGeneration == index.generation) {
            for ((key, ids) in cache) {
                let values = ArrayList<Symbol>(ids.size)
                for (id in ids) { values.add(index.SymbolAt(id)) }
                out[key] = values
            }
        }
        return out
    }

    public func GetScopeNamesByPrefix(ctx: ASTContext, prefix: String): ArrayList<String> {
        if (ctx.invertedIndex.HasScopeNames) {
            return ctx.invertedIndex.scopeNameTrie.PrefixMatch(prefix)
        }
        let out = ArrayList<String>()
        for (symbol in ctx.symbolTable) {
            if (!ctx.IsSymbolDeleted(symbol) && symbol.scopeName.startsWith(prefix)) {
                AddUniqueString(out, symbol.scopeName)
            }
        }
        return out
    }

    private func NormalizeQuery(query: Query, order!: SearchOrder = SearchOrder.POS_DESC): String {
        var normalized = query.PrettyPrint()
        for (fileHash in query.fileHashes) {
            normalized += "|fileHash:" + FileUtil.GetShortHash(fileHash)
        }
        if (order == SearchOrder.POS_ASC) {
            normalized += "|sort:asc"
        } else {
            normalized += "|sort:desc"
        }
        return normalized
    }

    private func FilterAndSortSearchResult(ctx: ASTContext, symbols: SearchSymbols, ids: SymbolIdSet, query: Query,
        order!: SearchOrder = SearchOrder.POS_DESC): ArrayList<Symbol> {
        let out = ArrayList<Symbol>(ids.size)
        for (i in 0..ids.size) {
            let symbol = symbols.At(ids.IdAt(i))
            if (!ctx.IsSymbolDeleted(symbol) && InFiles(query, symbol)) { out.add(symbol) }
        }
        sort(out, by: { left: Symbol, right: Symbol =>
            let leftBeforeRight = if (order == SearchOrder.POS_ASC) {
                Sort.PosAsc(left, right)
            } else {
                Sort.PosDesc(left, right)
            }
            if (leftBeforeRight) {
                Ordering.LT
            } else {
                let rightBeforeLeft = if (order == SearchOrder.POS_ASC) {
                    Sort.PosAsc(right, left)
                } else {
                    Sort.PosDesc(right, left)
                }
                if (rightBeforeLeft) { Ordering.GT } else { Ordering.EQ }
            }
        }, stable: true)
        return out
    }

    private func InFiles(query: Query, symbol: Symbol): Bool {
        return !query.HasFileHashFilter() || query.fileHashes.contains(symbol.hashID.hash64)
    }

    private func PerformSearch(ctx: ASTContext, symbols: SearchSymbols, query: Query): SymbolIdSet {
        if (let Some(compound) <- (query as CompoundQuery)) {
            if (compound.children.isEmpty()) {
                return symbols.Match(ctx, None)
            }
            if (compound.kind == QueryKind.AND) {
                var out = PerformSearch(ctx, symbols, compound.children[0])
                for (i in 1..compound.children.size) {
                    if (out.IsEmpty()) { break }
                    out = out.Intersection(PerformSearch(ctx, symbols, compound.children[i]))
                }
                return out
            }
            if (compound.kind == QueryKind.OR) {
                var out = SymbolIdSet()
                for (child in compound.children) { out = out.Union(PerformSearch(ctx, symbols, child)) }
                return out
            }
            if (compound.kind == QueryKind.NOT) {
                if (compound.children.size == 1) {
                    return symbols.Match(ctx, None).Difference(PerformSearch(ctx, symbols, compound.children[0]))
                }
                return PerformSearch(ctx, symbols, compound.children[0])
                    .Difference(PerformSearch(ctx, symbols, compound.children[1]))
            }
            return symbols.Match(ctx, Some(query))
        }
        return GetIDs(ctx, symbols, query)
    }

    private func GetIDs(ctx: ASTContext, symbols: SearchSymbols, query: Query): SymbolIdSet {
        let index = symbols.index
        if (let Some(positionQuery) <- (query as PositionQuery)) {
            if (index.posBeginTrie.root.HasChildren() && index.posEndTrie.root.HasChildren()) {
                return GetIDsByPos(index, positionQuery)
            }
        } else if (index.HasPostings) {
            if (let Some(nameQuery) <- (query as NameQuery)) { return GetIDsByName(index, nameQuery) }
            if (let Some(scopeQuery) <- (query as ScopeQuery)) { return GetIDsByScopeName(index, scopeQuery) }
            if (let Some(kindQuery) <- (query as ASTKindQuery)) { return GetIDsByASTKind(index, kindQuery) }
            if (let Some(levelQuery) <- (query as ScopeLevelQuery)) { return GetIDsByScopeLevel(index, levelQuery) }
        }
        return symbols.Match(ctx, Some(query))
    }

    private func GetIDsByName(index: InvertedIndex, query: NameQuery): SymbolIdSet {
        if (query.value.isEmpty()) { return index.AllNames() }
        if (query.matchKind == MatchKind.PRECISE) { return index.ByName(query.value) }
        let names = if (query.matchKind == MatchKind.PREFIX) {
            index.nameTrie.PrefixMatch(query.value)
        } else {
            index.nameTrie.SuffixMatch(query.value)
        }
        return index.NamesMatching(names)
    }

    private func GetIDsByScopeName(index: InvertedIndex, query: ScopeQuery): SymbolIdSet {
        if (query.matchKind == MatchKind.SUFFIX) { return SymbolIdSet() }
        if (query.value.isEmpty()) { return index.AllNames(scopes: true) }
        if (query.matchKind == MatchKind.PRECISE) { return index.ByScope(query.value) }
        return index.NamesMatching(index.scopeNameTrie.PrefixMatch(query.value), scopes: true)
    }

    private func GetIDsByScopeLevel(index: InvertedIndex, query: ScopeLevelQuery): SymbolIdSet {
        if (query.comparator == PositionCompare.EQ) { return index.ByScopeLevel(query.level) }
        if (query.comparator == PositionCompare.LT) { return index.BelowScopeLevel(UInt64(query.level)) }
        if (query.comparator == PositionCompare.LE) { return index.BelowScopeLevel(UInt64(query.level) + 1) }
        return SymbolIdSet()
    }

    private func GetIDsByASTKind(index: InvertedIndex, query: ASTKindQuery): SymbolIdSet {
        if (query.matchKind == MatchKind.PREFIX) { return SymbolIdSet() }
        if (query.matchKind == MatchKind.PRECISE && !query.valueText.isEmpty()) {
            return index.ByAstKind(query.valueText)
        }
        return index.AstKindsMatching(query.valueText)
    }

    private func GetIDsByPos(index: InvertedIndex, query: PositionQuery): SymbolIdSet {
        if (query.comparator == PositionCompare.EQ) { return GetIDsByPosEQ(index, query.pos) }
        let less = query.comparator == PositionCompare.LT || query.comparator == PositionCompare.LE
        let out = CollectPositionIds(index, query.pos, less, false)
        if (query.comparator == PositionCompare.LE || query.comparator == PositionCompare.GE) {
            return out.Union(GetIDsByPosEQ(index, query.pos))
        }
        return out
    }

    private func CollectPositionIds(index: InvertedIndex, pos: Position, less: Bool, close: Bool): SymbolIdSet {
        let keys = ArrayList<UInt64>(0)
        let visit = { values: SymbolSet =>
            for (ptr in values) {
                if (let Some(id) <- index.LocalId(ptr.value)) { keys.add(SymbolIdSet.Key(ptr.value, id)) }
            }
        }
        if (less) {
            PosSearchApi.VisitLessThan(if (close) { index.posBeginTrie } else { index.posEndTrie }, pos, close, visit)
        } else {
            PosSearchApi.VisitGreaterThan(if (close) { index.posEndTrie } else { index.posBeginTrie }, pos, close, visit)
        }
        return SymbolIdSet.FromKeys(keys)
    }

    private func GetIDsByPosEQ(index: InvertedIndex, pos: Position): SymbolIdSet {
        let beginIDs = CollectPositionIds(index, pos, true, true)
        let endIDs = CollectPositionIds(index, pos, false, true)
        if (!endIDs.IsEmpty()) { return beginIDs.Intersection(endIDs) }
        if (beginIDs.IsEmpty()) { return beginIDs }
        let count = min(beginIDs.size, Int64(index.SymbolAt(beginIDs.IdAt(0)).scopeLevel) + 1)
        return beginIDs.Take(count)
    }

    private func AddUniqueString(out: ArrayList<String>, value: String): Unit {
        for (item in out) {
            if (item == value) {
                return
            }
        }
        out.add(value)
    }

}
