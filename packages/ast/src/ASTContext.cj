package cjcj::ast

import std.collection.*

public class InvertedIndex {
    public let nameIndexes: HashMap<String, SymbolSet> = HashMap<String, SymbolSet>()
    public let scopeNameIndexes: HashMap<String, SymbolSet> = HashMap<String, SymbolSet>()
    public let astKindIndexes: HashMap<String, SymbolSet> = HashMap<String, SymbolSet>()
    public let scopeGateMap: HashMap<String, Symbol> = HashMap<String, Symbol>()
    public let scopeLevelIndexes: HashMap<UInt32, SymbolSet> = HashMap<UInt32, SymbolSet>()
    public let nameTrie: Trie = Trie()
    public let scopeNameTrie: Trie = Trie()
    public let astKindTrie: Trie = Trie()
    public let posBeginTrie: Trie = Trie()
    public let posEndTrie: Trie = Trie()
    public var minPos: Position = BEGIN_POSITION
    public var maxPos: Position = Position(0, 1000000, 10000)

    private let deletedSymbols = HashSet<Ptr<Symbol>>()

    public init() {}

    public func IsDeleted(symbol: Symbol): Bool {
        return deletedSymbols.contains(Ptr<Symbol>(symbol))
    }

    // Each checking context owns index membership. Symbol/declaration identities
    // stay shared, but deleting from a body snapshot cannot hide a sibling's name.
    public func Clone(): InvertedIndex {
        let out = InvertedIndex()
        CopyStringIndex(nameIndexes, out.nameIndexes)
        CopyStringIndex(scopeNameIndexes, out.scopeNameIndexes)
        CopyStringIndex(astKindIndexes, out.astKindIndexes)
        for ((name, symbol) in scopeGateMap) { out.scopeGateMap[name] = symbol }
        for ((level, values) in scopeLevelIndexes) {
            let copied = values.Copy()
            out.scopeLevelIndexes[level] = copied
        }
        out.nameTrie.root = nameTrie.Clone().root
        out.scopeNameTrie.root = scopeNameTrie.Clone().root
        out.astKindTrie.root = astKindTrie.Clone().root
        out.posBeginTrie.root = posBeginTrie.Clone().root
        out.posEndTrie.root = posEndTrie.Clone().root
        out.minPos = minPos
        out.maxPos = maxPos
        for (symbol in deletedSymbols) { out.deletedSymbols.add(symbol) }
        return out
    }

    private func CopyStringIndex(source: HashMap<String, SymbolSet>,
        target: HashMap<String, SymbolSet>): Unit {
        for ((name, values) in source) {
            let copied = values.Copy()
            target[name] = copied
        }
    }

    public func Reset(): Unit {
        deletedSymbols.clear()
        nameIndexes.clear()
        scopeNameIndexes.clear()
        astKindIndexes.clear()
        scopeGateMap.clear()
        scopeLevelIndexes.clear()
        nameTrie.Reset()
        scopeNameTrie.Reset(TOPLEVEL_SCOPE_NAME)
        astKindTrie.Reset()
        for (kindName in AST_KIND_VALUES) {
            astKindTrie.Insert(kindName)
        }
        posBeginTrie.Reset()
        posEndTrie.Reset()
    }

    public func Index(symbol: Symbol, withTrie!: Bool = true): Unit {
        deletedSymbols.remove(Ptr<Symbol>(symbol))
        let scopeName = GetScopeNameWithoutTail(symbol.scopeName)
        putString(nameIndexes, symbol.name, symbol)
        putString(scopeNameIndexes, scopeName, symbol)
        if (symbol.scopeName.contains(CHILD_SCOPE_SEPARATOR)) {
            scopeGateMap[symbol.scopeName] = symbol
        }
        putLevel(scopeLevelIndexes, symbol.scopeLevel, symbol)
        let astKindName = ASTKindName(symbol.astKind)
        putString(astKindIndexes, astKindName, symbol)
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
        if (IsDeleted(symbol)) {
            return
        }
        let scopeName = GetScopeNameWithoutTail(symbol.scopeName)
        removeString(nameIndexes, symbol.name, symbol)
        removeString(scopeNameIndexes, scopeName, symbol)
        if (symbol.scopeName.contains(CHILD_SCOPE_SEPARATOR)) {
            scopeGateMap.remove(symbol.scopeName)
        }
        removeLevel(scopeLevelIndexes, symbol.scopeLevel, symbol)
        removeString(astKindIndexes, ASTKindName(symbol.astKind), symbol)
        // Trie.Delete returns before touching any node when root.next is empty (Searcher.cj Trie.Delete),
        // and the tries stay empty when symbols are indexed with withTrie=false (buildTrie=false in normal
        // compiles). Skip the call there so Delete does not build two PosToStr keys per deleted symbol.
        if (!nameTrie.root.next.isEmpty()) {
            nameTrie.Delete(symbol.name, symbol)
        }
        if (let Some(node) <- symbol.node) {
            if (!posBeginTrie.root.next.isEmpty()) {
                posBeginTrie.Delete(PosSearchApi.PosToStr(node.begin), symbol)
            }
            if (!posEndTrie.root.next.isEmpty()) {
                posEndTrie.Delete(PosSearchApi.PosToStr(node.end), symbol)
            }
        }
        deletedSymbols.add(Ptr<Symbol>(symbol))
    }

    private func putString(map: HashMap<String, SymbolSet>, key: String, symbol: Symbol): Unit {
        // One hash lookup on the hit path instead of contains + get (+ insert on miss).
        if (let Some(values) <- map.get(key)) {
            values.add(Ptr<Symbol>(symbol))
        } else {
            let values = SymbolSet()
            values.add(Ptr<Symbol>(symbol))
            map[key] = values
        }
    }

    private func putLevel(map: HashMap<UInt32, SymbolSet>, key: UInt32, symbol: Symbol): Unit {
        // One hash lookup on the hit path instead of contains + get (+ insert on miss).
        if (let Some(values) <- map.get(key)) {
            values.add(Ptr<Symbol>(symbol))
        } else {
            let values = SymbolSet()
            values.add(Ptr<Symbol>(symbol))
            map[key] = values
        }
    }

    private func removeString(map: HashMap<String, SymbolSet>, key: String, symbol: Symbol): Unit {
        if (let Some(values) <- map.get(key)) {
            values.remove(Ptr<Symbol>(symbol))
        }
    }

    private func removeLevel(map: HashMap<UInt32, SymbolSet>, key: UInt32, symbol: Symbol): Unit {
        if (let Some(values) <- map.get(key)) {
            values.remove(Ptr<Symbol>(symbol))
        }
    }

    private func updatePositionRange(pos: Position): Unit {
        if (pos.IsZero()) {
            return
        }
        if (pos < minPos) {
            minPos = pos
        }
        if (maxPos < pos) {
            maxPos = pos
        }
    }
}

public class Names <: Hashable & Equatable<Names> {
    public var name: String = ""
    public var scopeName: String = ""

    public init() {}

    public init(name: String, scopeName: String) {
        this.name = name
        this.scopeName = scopeName
    }

    public operator func ==(right: Names): Bool {
        return name == right.name && scopeName == right.scopeName
    }

    public operator func !=(right: Names): Bool {
        return !(this == right)
    }

    public func hashCode(): Int64 {
        return name.hashCode() ^ (scopeName.hashCode() << 1)
    }
}

// Diagnostic blame remains a sparse relation between types and source nodes.
public type GCBlames = HashMap<Ptr<Ty>, HashMap<Ptr<Ty>, HashSet<Node>>>

public class Candidate {
    public let decls: ArrayList<Decl> = ArrayList<Decl>()
    public let tys: ArrayList<Ty> = ArrayList<Ty>()
    public var hasDecl: Bool = true
    public init() {}

    public init(decls: ArrayList<Decl>) {
        for (decl in decls) {
            this.decls.add(decl)
        }
        hasDecl = true
    }

    public init(tys: ArrayList<Ty>) {
        for (ty in tys) {
            this.tys.add(ty)
        }
        hasDecl = false
    }
}

private class OuterVarWithPatternDecl {
    public var varDecl: VarDecl
    public var patternDecl: VarWithPatternDecl

    public init(varDecl: VarDecl, patternDecl: VarWithPatternDecl) {
        this.varDecl = varDecl
        this.patternDecl = patternDecl
    }
}

// The reserved owner lets overlays use the same API with sparse storage only.
private let SPARSE_FACT_OWNER = UInt32.Max

public class NodeFactMap<T> {
    private let owner: UInt32
    private var local = Array<Option<T>>()
    private var sparse: Option<HashMap<Node, T>> = None

    init(owner: UInt32) {
        this.owner = owner
    }

    public prop capacity: Int64 { get() { local.size } }

    public func get(node: Node): Option<T> {
        if (!local.isEmpty()) {
            let identity = node.astIdentity
            if (UInt32(identity >> 32) == owner) {
                let index = ASTNodeIdOwner.LocalIndex(identity)
                return if (index < local.size) { local[index] } else { None }
            }
        }
        if (let Some(values) <- sparse) { return values.get(node) }
        return None
    }

    public func contains(node: Node): Bool {
        return get(node).isSome()
    }

    public operator func [](node: Node): T {
        return match (get(node)) {
            case Some(value) => value
            case None => throw NoneValueException("Value does not exist.")
        }
    }

    public operator func [](node: Node, value!: T): Unit {
        let identity = node.astIdentity
        if (UInt32(identity >> 32) == owner) {
            let index = ASTNodeIdOwner.LocalIndex(identity)
            SetLocal(index, value)
        } else if (let Some(values) <- sparse) {
            values[node] = value
        } else {
            let values = HashMap<Node, T>()
            values[node] = value
            sparse = Some(values)
        }
    }

    public func remove(node: Node): Option<T> {
        let identity = node.astIdentity
        if (UInt32(identity >> 32) == owner) {
            let index = ASTNodeIdOwner.LocalIndex(identity)
            if (index >= local.size) { return None }
            let old = local[index]
            if (old.isSome()) { local[index] = None }
            return old
        }
        if (let Some(values) <- sparse) { return values.remove(node) }
        return None
    }

    public func clear(): Unit {
        local = Array<Option<T>>()
        sparse = None
    }

    // A worker can reuse its temporary target table for the next body.
    func ClearBodyTargets(): Unit {
        if (let Some(values) <- sparse) { values.clear() }
    }

    func TakeSparse(): Option<HashMap<Node, T>> {
        let values = sparse
        sparse = None
        return values
    }

    private func SetLocal(index: Int64, value: T): Unit {
        if (index >= local.size) {
            let size = min(Int64(NodeId.INVALID.raw), max(index + 1, local.size * 2))
            let grown = Array<Option<T>>(size, repeat: None)
            local.copyTo(grown, 0, 0, local.size)
            local = grown
        }
        local[index] = Some(value)
    }

    func PromoteLocalFacts(): Unit {
        // Facts recorded before package seeding were keyed by the node itself.
        if (let Some(values) <- sparse) {
            sparse = None
            for ((node, value) in values) { this[node] = value }
        }
    }

    func CopyTo(target: NodeFactMap<T>): Unit {
        // Only full forks copy dense facts. Body deltas have sparse storage.
        if (!local.isEmpty()) {
            if (owner != target.owner) { throw IllegalStateException("Cannot copy dense facts between owners") }
            for (index in 0..local.size) {
                if (let Some(value) <- local[index]) { target.SetLocal(index, value) }
            }
        }
        if (let Some(values) <- sparse) {
            for ((node, value) in values) { target[node] = value }
        }
    }
}

public class NodeReachabilityMap {
    private let owner: UInt32
    // Each pair holds the presence bits and then the values for 64 node IDs.
    private var local = Array<UInt64>()
    private var sparse: Option<HashMap<Node, Bool>> = None

    init(owner: UInt32) {
        this.owner = owner
    }

    prop capacity: Int64 { get() { local.size * 32 } }

    public func get(node: Node): Option<Bool> {
        let identity = node.astIdentity
        if (UInt32(identity >> 32) == owner) {
            let index = ASTNodeIdOwner.LocalIndex(identity)
            let word = (index >> 6) * 2
            let bit = 1u64 << (index & 63)
            if (word < local.size && (local[word] & bit) != 0) {
                return Some((local[word + 1] & bit) != 0)
            }
        } else if (let Some(values) <- sparse) { return values.get(node) }
        return None
    }

    public func contains(node: Node): Bool {
        return get(node).isSome()
    }

    public operator func [](node: Node): Bool {
        return match (get(node)) {
            case Some(value) => value
            case None => throw NoneValueException("Value does not exist.")
        }
    }

    public operator func [](node: Node, value!: Bool): Unit {
        let identity = node.astIdentity
        if (UInt32(identity >> 32) == owner) {
            let index = ASTNodeIdOwner.LocalIndex(identity)
            let bit = 1u64 << (index & 63)
            MergeWord((index >> 6) * 2, bit, if (value) { bit } else { 0u64 })
        } else if (let Some(values) <- sparse) {
            values[node] = value
        } else {
            let values = HashMap<Node, Bool>(4)
            values[node] = value
            sparse = Some(values)
        }
    }

    public func remove(node: Node): Option<Bool> {
        let identity = node.astIdentity
        if (UInt32(identity >> 32) == owner) {
            let index = ASTNodeIdOwner.LocalIndex(identity)
            let word = (index >> 6) * 2
            let bit = 1u64 << (index & 63)
            if (word < local.size && (local[word] & bit) != 0) {
                local[word] &= UInt64.Max ^ bit
                return Some((local[word + 1] & bit) != 0)
            }
        } else if (let Some(values) <- sparse) { return values.remove(node) }
        return None
    }

    public func clear(): Unit {
        local = Array<UInt64>()
        sparse = None
    }

    func TakeSparse(): Option<HashMap<Node, Bool>> {
        let values = sparse
        sparse = None
        return values
    }

    private func MergeWord(word: Int64, present: UInt64, value: UInt64): Unit {
        if (word >= local.size) {
            let limit = ((Int64(NodeId.INVALID.raw) + 63) / 64) * 2
            let grown = Array<UInt64>(min(limit, max(word + 2, local.size * 2)), repeat: 0u64)
            local.copyTo(grown, 0, 0, local.size)
            local = grown
        }
        local[word] |= present
        local[word + 1] = (local[word + 1] & (UInt64.Max ^ present)) | value
    }

    func PromoteLocalFacts(): Unit {
        if (let Some(values) <- sparse) {
            sparse = None
            for ((node, value) in values) { this[node] = value }
        }
    }

    func CopyTo(target: NodeReachabilityMap): Unit {
        if (!local.isEmpty()) {
            if (owner != target.owner) { throw IllegalStateException("Cannot copy dense facts between owners") }
            for (pair in 0..(local.size / 2)) {
                let word = pair * 2
                let present = local[word]
                if (present != 0) { target.MergeWord(word, present, local[word + 1] & present) }
            }
        }
        if (let Some(values) <- sparse) {
            for ((node, value) in values) { target[node] = value }
        }
    }
}

public class ASTContext {
    public var curPackage: Option<Package> = None
    public var fullPackageName: String = ""
    public let symbolTable: ArrayList<Symbol>
    public var invertedIndex: InvertedIndex
    public var currentScopeLevel: UInt32 = 0u32
    public var currentMaxDepth: UInt32 = 0u32
    public var currentScopeName: String = TOPLEVEL_SCOPE_NAME
    public let currentCheckingNodes: ArrayList<Node> = ArrayList<Node>()
    private let nodeIds: ASTNodeIdOwner
    private let factOwner: UInt32
    private let isBodyFork: Bool
    public let targetTypeMap: NodeFactMap<Ty>
    private let bodyLastTargetTypes: NodeFactMap<Ty>
    public prop lastTargetTypeMap: NodeFactMap<Ty> { get() { bodyLastTargetTypes } }
    private var nodeTypeCheckCache: NodeFactMap<TypeCheckCache>
    public prop typeCheckCache: NodeFactMap<TypeCheckCache> { get() { nodeTypeCheckCache } }
    public let gcBlames: GCBlames
    private let bodyFuncArgReachable: NodeReachabilityMap
    public prop funcArgReachable: NodeReachabilityMap { get() { bodyFuncArgReachable } }
    public var searcher: Searcher = Searcher()
    public let packageDecls: ArrayList<PackageDecl>
    public let resolvedImportedDeclsMap: HashMap<UInt64, HashMap<String, ArrayList<Decl>>>
    public let resolvedPackageMemberDeclsMap: HashMap<String, HashMap<String, ArrayList<Decl>>>
    public let resolvedImplicitPackageMemberDeclsMap: HashMap<String, HashMap<String, Decl>>
    public let resolvedImportPackageNameMap: HashMap<Node, (String, Bool)>
    public let resolvedPackageDeclMap: HashMap<String, PackageDecl>
    public let resolvedCjoPackageMemberDeclsMap: HashMap<String, HashMap<String, ArrayList<Decl>>>
    public let resolvedUsedMacroDeclsMap: HashMap<UInt64, HashMap<String, ArrayList<Decl>>>
    public let mem2Decls: HashMap<MemSig, ArrayList<Decl>>
    public let subtypeDeclsMap: HashMap<Node, ArrayList<Decl>>
    public let declMap: HashMap<Names, ArrayList<Decl>>
    public let enumConstructors: HashMap<String, HashMap<UInt64, ArrayList<Decl>>>
    private let varDeclToVarWithPatternDeclMap: ArrayList<OuterVarWithPatternDecl>

    public init(pkg: Package) {
        nodeIds = ASTNodeIdOwner()
        factOwner = nodeIds.id
        isBodyFork = false
        invertedIndex = InvertedIndex()
        targetTypeMap = NodeFactMap<Ty>(factOwner)
        bodyLastTargetTypes = NodeFactMap<Ty>(factOwner)
        nodeTypeCheckCache = NodeFactMap<TypeCheckCache>(factOwner)
        bodyFuncArgReachable = NodeReachabilityMap(factOwner)
        symbolTable = ArrayList<Symbol>()
        packageDecls = ArrayList<PackageDecl>()
        gcBlames = GCBlames()
        resolvedImportedDeclsMap = HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
        resolvedPackageMemberDeclsMap = HashMap<String, HashMap<String, ArrayList<Decl>>>()
        resolvedImplicitPackageMemberDeclsMap = HashMap<String, HashMap<String, Decl>>()
        resolvedImportPackageNameMap = HashMap<Node, (String, Bool)>()
        resolvedPackageDeclMap = HashMap<String, PackageDecl>()
        resolvedCjoPackageMemberDeclsMap = HashMap<String, HashMap<String, ArrayList<Decl>>>()
        resolvedUsedMacroDeclsMap = HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
        mem2Decls = HashMap<MemSig, ArrayList<Decl>>()
        subtypeDeclsMap = HashMap<Node, ArrayList<Decl>>()
        declMap = HashMap<Names, ArrayList<Decl>>()
        enumConstructors = HashMap<String, HashMap<UInt64, ArrayList<Decl>>>()
        varDeclToVarWithPatternDeclMap = ArrayList<OuterVarWithPatternDecl>()
        curPackage = pkg
        fullPackageName = pkg.fullPackageName
        Reset()
    }

    // Create at a declaration barrier. This does not copy the AST: callers must
    // own the body/dependency component before mutating its nodes or symbols.
    // No Reset() here: constructing a worker must not reset process symbol IDs.
    private init(parent: ASTContext, overlay!: Bool = false) {
        nodeIds = parent.nodeIds
        // A snapshot made before seeding keeps its rows sparse even if the
        // coordinator later assigns IDs to the same nodes.
        factOwner = if (overlay || !nodeIds.seeded) { SPARSE_FACT_OWNER } else { parent.factOwner }
        isBodyFork = true
        invertedIndex = if (overlay) { parent.invertedIndex } else { parent.invertedIndex.Clone() }
        targetTypeMap = NodeFactMap<Ty>(factOwner)
        bodyLastTargetTypes = NodeFactMap<Ty>(factOwner)
        nodeTypeCheckCache = NodeFactMap<TypeCheckCache>(factOwner)
        bodyFuncArgReachable = NodeReachabilityMap(factOwner)
        symbolTable = if (overlay) { parent.symbolTable } else { ArrayList<Symbol>() }
        packageDecls = if (overlay) { parent.packageDecls } else { ArrayList<PackageDecl>() }
        gcBlames = if (overlay) { parent.gcBlames } else { GCBlames() }
        resolvedImportedDeclsMap = if (overlay) { parent.resolvedImportedDeclsMap } else { HashMap<UInt64, HashMap<String, ArrayList<Decl>>>() }
        resolvedPackageMemberDeclsMap = if (overlay) { parent.resolvedPackageMemberDeclsMap } else { HashMap<String, HashMap<String, ArrayList<Decl>>>() }
        resolvedImplicitPackageMemberDeclsMap = if (overlay) { parent.resolvedImplicitPackageMemberDeclsMap } else { HashMap<String, HashMap<String, Decl>>() }
        resolvedImportPackageNameMap = if (overlay) { parent.resolvedImportPackageNameMap } else { HashMap<Node, (String, Bool)>() }
        resolvedPackageDeclMap = if (overlay) { parent.resolvedPackageDeclMap } else { HashMap<String, PackageDecl>() }
        resolvedCjoPackageMemberDeclsMap = if (overlay) { parent.resolvedCjoPackageMemberDeclsMap } else { HashMap<String, HashMap<String, ArrayList<Decl>>>() }
        resolvedUsedMacroDeclsMap = if (overlay) { parent.resolvedUsedMacroDeclsMap } else { HashMap<UInt64, HashMap<String, ArrayList<Decl>>>() }
        mem2Decls = if (overlay) { parent.mem2Decls } else { HashMap<MemSig, ArrayList<Decl>>() }
        subtypeDeclsMap = if (overlay) { parent.subtypeDeclsMap } else { HashMap<Node, ArrayList<Decl>>() }
        declMap = if (overlay) { parent.declMap } else { HashMap<Names, ArrayList<Decl>>() }
        enumConstructors = if (overlay) { parent.enumConstructors } else { HashMap<String, HashMap<UInt64, ArrayList<Decl>>>() }
        varDeclToVarWithPatternDeclMap = if (overlay) { parent.varDeclToVarWithPatternDeclMap } else { ArrayList<OuterVarWithPatternDecl>() }
        curPackage = parent.curPackage
        fullPackageName = parent.fullPackageName
        currentScopeLevel = parent.currentScopeLevel
        currentMaxDepth = parent.currentMaxDepth
        currentScopeName = parent.currentScopeName
        if (overlay) {
            bodyParent = Some(parent)
            return
        }
        for (symbol in parent.symbolTable) { symbolTable.add(symbol) }
        for (decl in parent.packageDecls) { packageDecls.add(decl) }
        parent.targetTypeMap.CopyTo(targetTypeMap)
        parent.lastTargetTypeMap.CopyTo(lastTargetTypeMap)
        parent.funcArgReachable.CopyTo(funcArgReachable)
        for ((key, value) in parent.resolvedImportPackageNameMap) { resolvedImportPackageNameMap[key] = value }
        for ((key, value) in parent.resolvedPackageDeclMap) { resolvedPackageDeclMap[key] = value }
        for ((key, values) in parent.resolvedImportedDeclsMap) {
            let copied = HashMap<String, ArrayList<Decl>>()
            for ((name, decls) in values) {
                let copiedDecls = ArrayList<Decl>()
                for (decl in decls) { copiedDecls.add(decl) }
                copied[name] = copiedDecls
            }
            resolvedImportedDeclsMap[key] = copied
        }
        for ((key, values) in parent.resolvedPackageMemberDeclsMap) {
            let copied = HashMap<String, ArrayList<Decl>>()
            for ((name, decls) in values) {
                let copiedDecls = ArrayList<Decl>()
                for (decl in decls) { copiedDecls.add(decl) }
                copied[name] = copiedDecls
            }
            resolvedPackageMemberDeclsMap[key] = copied
        }
        for ((key, values) in parent.resolvedCjoPackageMemberDeclsMap) {
            let copied = HashMap<String, ArrayList<Decl>>()
            for ((name, decls) in values) {
                let copiedDecls = ArrayList<Decl>()
                for (decl in decls) { copiedDecls.add(decl) }
                copied[name] = copiedDecls
            }
            resolvedCjoPackageMemberDeclsMap[key] = copied
        }
        for ((key, values) in parent.resolvedUsedMacroDeclsMap) {
            let copied = HashMap<String, ArrayList<Decl>>()
            for ((name, decls) in values) {
                let copiedDecls = ArrayList<Decl>()
                for (decl in decls) { copiedDecls.add(decl) }
                copied[name] = copiedDecls
            }
            resolvedUsedMacroDeclsMap[key] = copied
        }
        for ((key, values) in parent.enumConstructors) {
            let copied = HashMap<UInt64, ArrayList<Decl>>()
            for ((name, decls) in values) {
                let copiedDecls = ArrayList<Decl>()
                for (decl in decls) { copiedDecls.add(decl) }
                copied[name] = copiedDecls
            }
            enumConstructors[key] = copied
        }
        for ((key, values) in parent.resolvedImplicitPackageMemberDeclsMap) {
            let copied = HashMap<String, Decl>()
            for ((name, decl) in values) { copied[name] = decl }
            resolvedImplicitPackageMemberDeclsMap[key] = copied
        }
        for ((key, decls) in parent.mem2Decls) {
            let copied = ArrayList<Decl>()
            for (decl in decls) { copied.add(decl) }
            mem2Decls[key] = copied
        }
        for ((node, decls) in parent.subtypeDeclsMap) {
            let copied = ArrayList<Decl>()
            for (decl in decls) { copied.add(decl) }
            subtypeDeclsMap[node] = copied
        }
        for ((key, decls) in parent.declMap) {
            let copied = ArrayList<Decl>()
            for (decl in decls) { copied.add(decl) }
            declMap[key] = copied
        }
        for ((ty, blames) in parent.gcBlames) {
            let copied = HashMap<Ptr<Ty>, HashSet<Node>>()
            for ((bound, nodes) in blames) {
                let copiedNodes = HashSet<Node>()
                for (node in nodes) { copiedNodes.add(node) }
                copied[bound] = copiedNodes
            }
            gcBlames[ty] = copied
        }
        for (entry in parent.varDeclToVarWithPatternDeclMap) {
            varDeclToVarWithPatternDeclMap.add(OuterVarWithPatternDecl(entry.varDecl, entry.patternDecl))
        }
    }

    public func ForkForBodyOverlay(): ASTContext {
        return ASTContext(this, overlay: true)
    }

    private var bodyParent: Option<ASTContext> = None
    private let localDeletedSymbols = HashSet<Ptr<Symbol>>()
    private var bodyDeletedSymbols = ArrayList<Symbol>(0)
    private let localDeclMap = HashMap<Names, ArrayList<Decl>>()
    private var localDeclEdits = ArrayList<(Bool, Names, Decl)>(0)

    public func IsSymbolDeleted(symbol: Symbol): Bool {
        return localDeletedSymbols.contains(Ptr<Symbol>(symbol)) || invertedIndex.IsDeleted(symbol)
    }

    private func DeleteSymbol(symbol: Symbol): Unit {
        if (bodyParent.isNone()) {
            invertedIndex.Delete(symbol)
        } else if (localDeletedSymbols.add(Ptr<Symbol>(symbol))) {
            bodyDeletedSymbols.add(symbol)
            searcher.InvalidateCache()
        }
    }

    public func TakeBodyEdits(): (ASTContext) -> Unit {
        if (bodyParent.isNone()) {
            throw IllegalStateException("Body edits require a body overlay")
        }
        let deleted = bodyDeletedSymbols
        let declEdits = localDeclEdits
        let caches = nodeTypeCheckCache.TakeSparse()
        let reachable = bodyFuncArgReachable.TakeSparse()
        let lastTargets = bodyLastTargetTypes.TakeSparse()
        bodyDeletedSymbols = ArrayList<Symbol>(0)
        localDeclEdits = ArrayList<(Bool, Names, Decl)>(0)
        targetTypeMap.ClearBodyTargets()
        if (!localDeletedSymbols.isEmpty()) { searcher.InvalidateCache() }
        localDeletedSymbols.clear()
        localDeclMap.clear()
        return { parent: ASTContext =>
            for (symbol in deleted) { parent.DeleteSymbol(symbol) }
            if (!deleted.isEmpty()) { parent.searcher.InvalidateCache() }
            for ((add, name, decl) in declEdits) {
                if (add) { parent.AddDeclName(name, decl) } else { parent.RemoveDeclByName(name, decl) }
            }
            if (let Some(values) <- caches) {
                for ((node, value) in values) { parent.typeCheckCache[node] = value }
            }
            if (let Some(values) <- reachable) {
                for ((node, value) in values) { parent.funcArgReachable[node] = value }
            }
            if (let Some(values) <- lastTargets) {
                for ((node, value) in values) { parent.lastTargetTypeMap[node] = value }
            }
        }
    }

    private func EditDecls(names: Names): ArrayList<Decl> {
        if (let Some(parent) <- bodyParent) {
            if (let Some(values) <- localDeclMap.get(names)) { return values }
            let values = ArrayList<Decl>()
            for (decl in parent.GetDeclsByName(names)) { values.add(decl) }
            localDeclMap[names] = values
            return values
        }
        if (let Some(values) <- declMap.get(names)) { return values }
        let values = ArrayList<Decl>()
        declMap[names] = values
        return values
    }

    // A deferred body can replace its local syntax nodes without changing the
    // name or source position of any existing binding.
    public func RestoreBodyBinding(old: Node, replacement: Node): Unit {
        if (let Some(symbol) <- old.symbol) {
            if (symbol.node == Some(old)) { symbol.node = Some(replacement) }
        }
        if ((let Some(decl) <- (old as Decl)) && (let Some(copy) <- (replacement as Decl))) {
            let names = Names(decl.identifier.Val(), GetScopeNameWithoutTail(decl.scopeName))
            if (let Some(values) <- declMap.get(names)) {
                for (idx in 0..values.size) {
                    if (values[idx] == decl) { values[idx] = copy }
                }
            }
        }
    }

    public func ForkForBody(): ASTContext {
        return ASTContext(this)
    }

    public func Reset(): Unit {
        currentScopeLevel = 0u32
        currentScopeName = TOPLEVEL_SCOPE_NAME
        currentCheckingNodes.clear()
        SymbolApi.ResetID()
        symbolTable.clear()
        invertedIndex.Reset()
        declMap.clear()
        enumConstructors.clear()
        varDeclToVarWithPatternDeclMap.clear()
    }

    public static func GetPackageName(node: Option<Node>): String {
        if (let Some(value) <- node) {
            return ASTContext.GetPackageName(value)
        }
        return ""
    }

    public static func GetPackageName(value: Node): String {
        if (let Some(refExpr) <- (value as RefExpr)) {
            return refExpr.ref.identifier.Val()
        }
        if (let Some(member) <- (value as MemberAccess)) {
            var base = ""
            if (let Some(baseExpr) <- member.baseExpr) {
                base = ASTContext.GetPackageName(baseExpr)
            }
            return if (base.isEmpty()) { member.field.Val() } else { base + "." + member.field.Val() }
        }
        if (let Some(refType) <- (value as RefType)) {
            return refType.ref.identifier.Val()
        }
        if (let Some(qualified) <- (value as QualifiedType)) {
            var base = ""
            if (let Some(baseType) <- qualified.baseType) {
                base = ASTContext.GetPackageName(baseType)
            }
            return if (base.isEmpty()) { qualified.field.Val() } else { base + "." + qualified.field.Val() }
        }
        return ""
    }

    public func DeleteDesugarExpr(expr: Expr): Unit {
        DeleteInvertedIndexes(expr)
        expr.desugarExpr = None
    }

    public func DeleteInvertedIndexes(root: Node): Unit {
        let walker = Walker(root, visitPre: { node: Node =>
            if (let Some(symbol) <- node.symbol) {
                DeleteSymbol(symbol)
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
        searcher.InvalidateCache()
    }

    public func DeleteCurrentInvertedIndexes(node: Node): Unit {
        if (let Some(symbol) <- node.symbol) {
            DeleteSymbol(symbol)
        }
    }

    // Run at the package declaration barrier, before any body workers start.
    // Callers can inspect and update facts after the IDs and fact tables are ready.
    public func AssignPackageNodeIds(pkg: Package, visit!: Option<(Node) -> Unit> = None): Unit {
        if (isBodyFork || pkg.objectId != curPackage.getOrThrow().objectId) {
            throw IllegalStateException("Only the package coordinator can assign node IDs")
        }
        if (!nodeIds.seeded) {
            AssignSubtreeNodeIds(pkg, pkg)
            nodeIds.seeded = true
        }
        if (let Some(callback) <- visit) {
            let _ = Walker(pkg, visitPre: { node: Node =>
                callback(node)
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
    }

    public func AssignSubtreeNodeIds(pkg: Package, root: Node): Unit {
        let owner = curPackage ?? return ()
        if (pkg.objectId != owner.objectId || (root is Package && root.objectId != owner.objectId)) { return }
        if (isBodyFork) { throw IllegalStateException("Only the package coordinator can assign node IDs") }
        WalkBodySyntax(root, { node: Node =>
            if (node.TestAttr(Attribute.IMPORTED) || IsForeignSyntax(pkg, node)) { return VisitAction.SKIP_CHILDREN }
            AssignNodeId(node)
            VisitAction.WALK_CHILDREN
        }, localVisits: false)
        targetTypeMap.PromoteLocalFacts()
        bodyLastTargetTypes.PromoteLocalFacts()
        nodeTypeCheckCache.PromoteLocalFacts()
        bodyFuncArgReachable.PromoteLocalFacts()
    }

    private func IsForeignSyntax(pkg: Package, node: Node): Bool {
        if ((let Some(file) <- node.curFile) && (let Some(filePackage) <- file.curPackage)) {
            return filePackage.objectId != pkg.objectId
        }
        return false
    }

    func AssignNodeId(node: Node): Unit {
        if (node.astIdentity == 0) { node.astIdentity = nodeIds.Allocate() }
    }

    public func GetNodeId(node: Node): NodeId {
        let identity = node.astIdentity
        if (UInt32(identity >> 32) == nodeIds.id) { return NodeId(UInt32(ASTNodeIdOwner.LocalIndex(identity))) }
        return NodeId.INVALID
    }

    public func GetDeclId(decl: Decl): DeclId {
        return DeclId(GetNodeId(decl).raw)
    }

    // Retire the dense cache and its sparse rows together.
    public func ReleaseTypeCheckCache(): Unit {
        nodeTypeCheckCache = NodeFactMap<TypeCheckCache>(factOwner)
    }

    public func ClearTypeCheckCache(root: Node): Unit {
        let walker = Walker(root, visitPre: { node: Node =>
            typeCheckCache.remove(node)
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
    }

    public func RemoveTypeCheckCache(node: Node): Unit {
        typeCheckCache.remove(node)
    }

    public func SkipSynForCorrectTy(node: Node): Unit {
        var isDesugared = false
        if (let Some(expr) <- (node as Expr)) {
            if (let Some(_) <- expr.desugarExpr) {
                isDesugared = true
            }
        }
        if (let Some(cache) <- typeCheckCache.get(node)) {
            cache.lastKey = CacheKey(node.GetTy(), isDesugared, 0)
            return
        }
        let newCache = TypeCheckCache()
        newCache.lastKey = CacheKey(node.GetTy(), isDesugared, 0)
        typeCheckCache[node] = newCache
    }

    public func IsSynSkippedForCorrectTy(node: Node): Bool {
        if (!Ty.IsTyCorrect(node.GetTy()) || node.TyKind() == TypeKind.TYPE_QUEST) {
            return false
        }
        if (let Some(cache) <- typeCheckCache.get(node)) {
            if (let Some(_) <- cache.lastKey) {
                return true
            }
        }
        return false
    }

    public func SkipSynForCorrectTyRec(root: Node): Unit {
        let walker = Walker(root, visitPre: { node: Node =>
            if (Ty.IsTyCorrect(node.GetTy())) {
                SkipSynForCorrectTy(node)
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
    }

    public func HasTargetTy(node: Node): Bool {
        return targetTypeMap.contains(node)
    }

    public func AddDeclName(names: Names, decl: Decl): Unit {
        if (bodyParent.isSome()) { localDeclEdits.add((true, names, decl)) }
        EditDecls(names).add(decl)
    }

    public func RemoveDeclByName(names: Names, decl: Decl): Unit {
        if (bodyParent.isSome()) { localDeclEdits.add((false, names, decl)) }
        let values = if (bodyParent.isSome()) { Some(EditDecls(names)) } else { declMap.get(names) }
        if (let Some(decls) <- values) {
            var idx: Int64 = 0
            while (idx < decls.size) {
                if (decls[idx] == decl) { decls.remove(at: idx) } else { idx++ }
            }
        }
    }

    public func GetDeclsByName(names: Names): ArrayList<Decl> {
        if (let Some(values) <- localDeclMap.get(names)) { return values }
        return declMap.get(names) ?? ArrayList<Decl>()
    }

    public func StoreOuterVarWithPatternDecl(vd: VarDecl, vpd: VarWithPatternDecl): Unit {
        var idx: Int64 = 0
        while (idx < varDeclToVarWithPatternDeclMap.size) {
            let entry = varDeclToVarWithPatternDeclMap[idx]
            if (entry.varDecl == vd) {
                entry.patternDecl = vpd
                return
            }
            idx++
        }
        varDeclToVarWithPatternDeclMap.add(OuterVarWithPatternDecl(vd, vpd))
    }

    public func GetOuterVarDeclAbstract(vd: VarDecl): VarDeclAbstract {
        for (entry in varDeclToVarWithPatternDeclMap) {
            if (entry.varDecl == vd) {
                return entry.patternDecl
            }
        }
        return vd
    }

    public func IsEnumConstructor(name: String): Bool {
        return enumConstructors.contains(name)
    }

    public func FindEnumConstructor(name: String, argSize: UInt64): ArrayList<Decl> {
        if (let Some(argSizeToDecls) <- enumConstructors.get(name)) {
            if (let Some(values) <- argSizeToDecls.get(argSize)) {
                return values
            }
        }
        return ArrayList<Decl>()
    }

    public func InsertEnumConstructor(name: String, argSize: UInt64, decl: Decl,
        enableMacroInLsp!: Bool = false): Unit {
        if (enableMacroInLsp && IsNodeInOriginalMacroCallNodes(decl)) {
            return
        }
        if (!enumConstructors.contains(name)) {
            enumConstructors[name] = HashMap<UInt64, ArrayList<Decl>>()
        }
        if (let Some(argSizeToDecls) <- enumConstructors.get(name)) {
            if (!argSizeToDecls.contains(argSize)) {
                argSizeToDecls[argSize] = ArrayList<Decl>()
            }
            if (let Some(values) <- argSizeToDecls.get(argSize)) {
                addDeclUnique(values, decl)
            }
        }
    }

    public func IsNodeInOriginalMacroCallNodes(decl: Decl): Bool {
        if (let Some(file) <- decl.curFile) {
            for (node in file.originalMacroCallNodes) {
                if (let Some(med) <- (node as MacroExpandDecl)) {
                    if (let Some(invocationDecl) <- med.invocation.decl) {
                        if (let Some(enumDecl) <- (invocationDecl as EnumDecl)) {
                            for (constructor in enumDecl.constructors) {
                                if (constructor == decl) {
                                    return true
                                }
                            }
                        }
                    }
                }
            }
        }
        return false
    }

    public func AddMemDecl(memSig: MemSig, decl: Decl): Unit {
        if (!mem2Decls.contains(memSig)) {
            mem2Decls[memSig] = ArrayList<Decl>()
        }
        if (let Some(values) <- mem2Decls.get(memSig)) {
            addDeclUnique(values, decl)
        }
    }

    public func Mem2Decls(memSig: MemSig): ArrayList<Decl> {
        let out = ArrayList<Decl>()
        if (let Some(values) <- mem2Decls.get(memSig)) {
            for (decl in values) {
                addDeclUnique(out, decl)
                if (let Some(subtypes) <- subtypeDeclsMap.get(decl)) {
                    for (subtype in subtypes) {
                        addDeclUnique(out, subtype)
                    }
                }
            }
        }
        return out
    }

    private func addDeclUnique(values: ArrayList<Decl>, decl: Decl): Unit {
        for (value in values) {
            if (value == decl) {
                return
            }
        }
        values.add(decl)
    }
}

public func SameSymbol(left: Symbol, right: Symbol): Bool {
    let leftHasHashID = left.hashID.hash64 != 0u64 || left.hashID.fieldID != 0u32
    let rightHasHashID = right.hashID.hash64 != 0u64 || right.hashID.fieldID != 0u32
    if (leftHasHashID || rightHasHashID) {
        return leftHasHashID && rightHasHashID && left.hashID == right.hashID
    }
    if (let Some(leftNode) <- left.node) {
        if (let Some(rightNode) <- right.node) {
            return left.name == right.name && left.scopeName == right.scopeName &&
                leftNode.begin == rightNode.begin && leftNode.end == rightNode.end &&
                leftNode.astKind == rightNode.astKind
        }
    }
    return left.name == right.name && left.scopeName == right.scopeName && left.astKind == right.astKind
}

public func SameDecl(left: Decl, right: Decl): Bool {
    return left == right
}

// Set membership is reference identity (Ptr.== is refEq, SafePointer.cj), as in TreeSet<Ptr<Symbol>>,
// whose TreeMap.Node.searchEntry tests `key == midKey`. Ptr.< orders by objectId only, so distinct
// symbols with the same objectId form a contiguous order-equal run in a SymbolSet.
private func symbolSetSameRef(x: Ptr<Symbol>, y: Ptr<Symbol>): Bool {
    return x == y
}

// End (exclusive) of the order-equal run that starts at list[from].
private func symbolSetRunEnd(list: ArrayList<Ptr<Symbol>>, from: Int64): Int64 {
    let head = list[from]
    var k = from + 1
    while (k < list.size && !(head < list[k])) {
        k++
    }
    return k
}

// Whether list[from..to) holds the same reference as value.
private func symbolSetRunHas(list: ArrayList<Ptr<Symbol>>, from: Int64, to: Int64, value: Ptr<Symbol>): Bool {
    var k = from
    while (k < to) {
        if (symbolSetSameRef(list[k], value)) {
            return true
        }
        k++
    }
    return false
}

// Sorted symbol set backed by a flat array, without duplicate references. Elements are kept in
// the Ptr<Symbol>.compare order (cached objectId, SafePointer.cj), the order TreeSet<Ptr<Symbol>>
// iterated in; distinct symbols that share an objectId stay distinct members.
// Collector indexes symbols in creation order, so add() is almost always an O(1) append.
public class SymbolSet <: Iterable<Ptr<Symbol>> {
    private let items: ArrayList<Ptr<Symbol>>

    public init() {
        items = ArrayList<Ptr<Symbol>>()
    }

    public init(capacity: Int64) {
        items = ArrayList<Ptr<Symbol>>(capacity)
    }

    public prop size: Int64 {
        get() {
            items.size
        }
    }

    public func isEmpty(): Bool {
        return items.isEmpty()
    }

    public func clear(): Unit {
        items.clear()
    }

    public func iterator(): Iterator<Ptr<Symbol>> {
        return items.iterator()
    }

    public func toArray(): Array<Ptr<Symbol>> {
        return items.toArray()
    }

    public func get(index: Int64): Ptr<Symbol> {
        return items[index]
    }

    // First position whose element is not ordered before value.
    private func lowerBound(value: Ptr<Symbol>): Int64 {
        var lo: Int64 = 0
        var hi: Int64 = items.size
        while (lo < hi) {
            let mid = lo + (hi - lo) / 2
            if (items[mid] < value) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    // Position of the element that is the same reference as value, or -1. Only the run of
    // order-equal elements starting at lowerBound is scanned (length 0 or 1 unless several
    // symbols share an objectId, e.g. node-less symbols, which all have objectId 0).
    private func indexOf(value: Ptr<Symbol>): Int64 {
        var k = lowerBound(value)
        while (k < items.size && !(value < items[k])) {
            if (symbolSetSameRef(items[k], value)) {
                return k
            }
            k++
        }
        return -1
    }

    // A new element goes in front of its order-equal run, where TreeMap.Node.searchEntry
    // inserts a key that is not == to any key on its probe path.
    public func add(value: Ptr<Symbol>): Bool {
        let n = items.size
        if (n == 0 || items[n - 1] < value) {
            items.add(value)
            return true
        }
        let pos = lowerBound(value)
        var k = pos
        while (k < n && !(value < items[k])) {
            if (symbolSetSameRef(items[k], value)) {
                return false
            }
            k++
        }
        items.add(value, at: pos)
        return true
    }

    public func contains(value: Ptr<Symbol>): Bool {
        return indexOf(value) >= 0
    }

    public func remove(value: Ptr<Symbol>): Bool {
        let pos = indexOf(value)
        if (pos < 0) {
            return false
        }
        items.remove(at: pos)
        return true
    }

    public func Copy(): SymbolSet {
        let out = SymbolSet(items.size)
        out.items.add(all: items)
        return out
    }

    // Builds a set from values in arbitrary order. Strictly increasing runs are merged pairwise
    // with Union, so the cost is O(n log runs) instead of O(n^2) array inserts; a value that is
    // the same reference as an earlier one is dropped, distinct references with equal ids are kept.
    public static func FromList(values: ArrayList<Ptr<Symbol>>): SymbolSet {
        var runs = ArrayList<SymbolSet>()
        var current = SymbolSet()
        for (value in values) {
            let n = current.items.size
            if (n == 0 || current.items[n - 1] < value) {
                current.items.add(value)
            } else {
                runs.add(current)
                current = SymbolSet()
                current.items.add(value)
            }
        }
        if (!current.isEmpty()) {
            runs.add(current)
        }
        if (runs.isEmpty()) {
            return SymbolSet()
        }
        while (runs.size > 1) {
            let next = ArrayList<SymbolSet>((runs.size + 1) / 2)
            var k: Int64 = 0
            while (k + 1 < runs.size) {
                next.add(Union(runs[k], runs[k + 1]))
                k += 2
            }
            if (k < runs.size) {
                next.add(runs[k])
            }
            runs = next
        }
        return runs[0]
    }

    // Two-pointer merge; the result is a fresh set (never aliases an input). For an order-equal
    // run the left run is kept, followed by each right element that is not the same reference as
    // a left one.
    public static func Union(left: SymbolSet, right: SymbolSet): SymbolSet {
        let a = left.items
        let b = right.items
        let out = SymbolSet(a.size + b.size)
        let res = out.items
        var i: Int64 = 0
        var j: Int64 = 0
        while (i < a.size && j < b.size) {
            let x = a[i]
            let y = b[j]
            if (x < y) {
                res.add(x)
                i++
            } else if (y < x) {
                res.add(y)
                j++
            } else {
                let iEnd = symbolSetRunEnd(a, i)
                let jEnd = symbolSetRunEnd(b, j)
                var k = i
                while (k < iEnd) {
                    res.add(a[k])
                    k++
                }
                k = j
                while (k < jEnd) {
                    if (!symbolSetRunHas(a, i, iEnd, b[k])) {
                        res.add(b[k])
                    }
                    k++
                }
                i = iEnd
                j = jEnd
            }
        }
        while (i < a.size) {
            res.add(a[i])
            i++
        }
        while (j < b.size) {
            res.add(b[j])
            j++
        }
        return out
    }

    // Elements of right that are the same reference as an element of left (the old loop
    // iterated right and kept items left.contains). Small-vs-large binary-searches the large side
    // (O(n log m)); comparable sizes use a linear merge (O(n + m)).
    public static func Intersection(left: SymbolSet, right: SymbolSet): SymbolSet {
        let out = SymbolSet()
        if (left.isEmpty() || right.isEmpty()) {
            return out
        }
        if (right.size * 16 < left.size) {
            for (value in right.items) {
                if (left.indexOf(value) >= 0) {
                    out.items.add(value)
                }
            }
            return out
        }
        if (left.size * 16 < right.size) {
            for (value in left.items) {
                let k = right.indexOf(value)
                if (k >= 0) {
                    out.items.add(right.items[k])
                }
            }
            return out
        }
        let a = left.items
        let b = right.items
        var i: Int64 = 0
        var j: Int64 = 0
        while (i < a.size && j < b.size) {
            let x = a[i]
            let y = b[j]
            if (x < y) {
                i++
            } else if (y < x) {
                j++
            } else {
                let iEnd = symbolSetRunEnd(a, i)
                let jEnd = symbolSetRunEnd(b, j)
                var k = j
                while (k < jEnd) {
                    if (symbolSetRunHas(a, i, iEnd, b[k])) {
                        out.items.add(b[k])
                    }
                    k++
                }
                i = iEnd
                j = jEnd
            }
        }
        return out
    }

    // Elements of left that are not the same reference as an element of right.
    public static func Difference(left: SymbolSet, right: SymbolSet): SymbolSet {
        let a = left.items
        let b = right.items
        let out = SymbolSet(a.size)
        if (b.isEmpty()) {
            out.items.add(all: a)
            return out
        }
        if (a.size * 16 < b.size) {
            for (value in a) {
                if (right.indexOf(value) < 0) {
                    out.items.add(value)
                }
            }
            return out
        }
        var i: Int64 = 0
        var j: Int64 = 0
        while (i < a.size) {
            let x = a[i]
            while (j < b.size && b[j] < x) {
                j++
            }
            if (j < b.size && !(x < b[j])) {
                let iEnd = symbolSetRunEnd(a, i)
                let jEnd = symbolSetRunEnd(b, j)
                var k = i
                while (k < iEnd) {
                    if (!symbolSetRunHas(b, j, jEnd, a[k])) {
                        out.items.add(a[k])
                    }
                    k++
                }
                i = iEnd
                j = jEnd
                continue
            }
            out.items.add(x)
            i++
        }
        return out
    }
}

private func WalkBodyChild<T>(walker: Walker, child: Option<T>): Unit where T <: Node {
    if (let Some(node) <- child) { let _ = walker.WalkNode(node) }
}

// Walker already visits direct clones such as while/try blocks and IfAvailable
// arguments. Add syntax Clone.cj copies that the normal semantic walk can skip.
private func WalkExtraBodyChildren(walker: Walker, node: Node): VisitAction {
    if (let Some(decl) <- (node as Decl)) {
        match (node.astKind) {
            case ASTKind.FUNC_DECL | ASTKind.MACRO_DECL | ASTKind.PRIMARY_CTOR_DECL | ASTKind.PROP_DECL |
                ASTKind.VAR_DECL | ASTKind.CLASS_DECL | ASTKind.STRUCT_DECL | ASTKind.INTERFACE_DECL => ()
            case _ => for (modifier in decl.modifiers) { let _ = walker.WalkNode(modifier) }
        }
        match (node.astKind) {
            case ASTKind.CLASS_DECL | ASTKind.STRUCT_DECL | ASTKind.INTERFACE_DECL | ASTKind.ENUM_DECL |
                ASTKind.EXTEND_DECL | ASTKind.TYPE_ALIAS_DECL | ASTKind.BUILTIN_DECL => ()
            case _ => WalkBodyChild(walker, decl.generic)
        }
    }
    match (node.astKind) {
        case ASTKind.OPTION_TYPE =>
            let option = (node as OptionType).getOrThrow()
            WalkBodyChild(walker, option.desugarType)
            WalkBodyChild(walker, option.componentType)
            return VisitAction.SKIP_CHILDREN
        case ASTKind.CALL_EXPR =>
            let call = (node as CallExpr).getOrThrow()
            if (call.desugarArgs.isSome()) {
                for (arg in call.args) { let _ = walker.WalkNode(arg) }
                for (arg in call.defaultArgs) { let _ = walker.WalkNode(arg) }
            }
        case ASTKind.IF_EXPR =>
            let cond = (node as IfExpr).getOrThrow()
            if (!cond.hasElse) { WalkBodyChild(walker, cond.elseBody) }
        case ASTKind.LIT_CONST_EXPR =>
            let lit = (node as LitConstExpr).getOrThrow()
            if (lit.desugarExpr.isSome()) { WalkBodyChild(walker, lit.siExpr) }
        case ASTKind.RETURN_EXPR =>
            let ret = (node as ReturnExpr).getOrThrow()
            if (ret.desugarExpr.isSome()) { WalkBodyChild(walker, ret.expr) }
        case ASTKind.OPTIONAL_CHAIN_EXPR =>
            let chain = (node as OptionalChainExpr).getOrThrow()
            if (chain.desugarExpr.isSome()) { WalkBodyChild(walker, chain.expr) }
        case ASTKind.SYNCHRONIZED_EXPR =>
            let sync = (node as SynchronizedExpr).getOrThrow()
            if (sync.desugarExpr.isSome()) { WalkBodyChild(walker, sync.body) }
        case ASTKind.TRY_EXPR =>
            let attempt = (node as TryExpr).getOrThrow()
            if (attempt.desugarExpr.isSome()) {
                for (handler in attempt.handlers) {
                    WalkBodyChild(walker, handler.commandPattern)
                    WalkBodyChild(walker, handler.block)
                    WalkBodyChild(walker, handler.desugaredLambda)
                }
            }
        case ASTKind.MATCH_EXPR =>
            let matchExpr = (node as MatchExpr).getOrThrow()
            if (matchExpr.matchMode) {
                for (other in matchExpr.matchCaseOthers) { let _ = walker.WalkNode(other) }
            } else {
                WalkBodyChild(walker, matchExpr.selector)
                for (branch in matchExpr.matchCases) { let _ = walker.WalkNode(branch) }
            }
        case ASTKind.VAR_PATTERN => WalkBodyChild(walker, (node as VarPattern).getOrThrow().desugarExpr)
        case ASTKind.TYPE_PATTERN =>
            let pattern = (node as TypePattern).getOrThrow()
            WalkBodyChild(walker, pattern.desugarExpr)
            WalkBodyChild(walker, pattern.desugarVarPattern)
        case ASTKind.FUNC_PARAM_LIST => WalkBodyChild(walker, (node as FuncParamList).getOrThrow().thisParam)
        case ASTKind.FUNC_PARAM => WalkBodyChild(walker, (node as FuncParam).getOrThrow().initializer)
        case ASTKind.PROP_DECL => WalkBodyChild(walker, (node as PropDecl).getOrThrow().initializer)
        case ASTKind.ENUM_DECL => WalkBodyChild(walker, (node as EnumDecl).getOrThrow().bodyScope)
        case ASTKind.EXTEND_DECL => WalkBodyChild(walker, (node as ExtendDecl).getOrThrow().bodyScope)
        case ASTKind.CLASS_DECL | ASTKind.INTERFACE_DECL =>
            for (decl in (node as ClassLikeDecl).getOrThrow().subDecls) { let _ = walker.WalkNode(decl) }
        case ASTKind.ANNOTATION => WalkBodyChild(walker, (node as Annotation).getOrThrow().condExpr)
        case ASTKind.MACRO_EXPAND_EXPR =>
            let macroExpr = (node as MacroExpandExpr).getOrThrow()
            for (annotation in macroExpr.annotations) { let _ = walker.WalkNode(annotation) }
            for (modifier in macroExpr.modifiers) { let _ = walker.WalkNode(modifier) }
        case _ => ()
    }
    return VisitAction.WALK_CHILDREN
}

public func WalkBodySyntax(root: Node, visit: (Node) -> VisitAction, localVisits!: Bool = true): Unit {
    let active: Array<Option<Walker>> = [None]
    let walker = Walker(root, localVisits: localVisits, visitPre: { node: Node =>
        let action = visit(node)
        if (action.isWalkChildren()) { WalkExtraBodyChildren(active[0].getOrThrow(), node) } else { action }
    })
    active[0] = Some(walker)
    let _ = walker.Walk()
    active[0] = None
}
