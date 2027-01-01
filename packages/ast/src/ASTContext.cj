package cjcj::ast

import std.collection.*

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
    // Drop oversized maps so one large body does not pin capacity across the worker lifetime.
    func ClearBodyTargets(): Unit {
        if (let Some(values) <- sparse) {
            if (values.size > 256) {
                sparse = None
            } else {
                values.clear()
            }
        }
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
}

public class NodeReachabilityMap {
    private let owner: UInt32
    // Each pair holds the presence bits and then the values for 64 node IDs.
    private var local = Array<UInt64>()
    private var sparse: Option<HashMap<Node, Bool>> = None

    init(owner: UInt32) {
        this.owner = owner
    }

    @When[test]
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
}

public class ASTContext {
    public var semaTable: Option<PackageSemaTable> = None

    public func GetSemaTable(): Option<PackageSemaTable> {
        if (let Some(table) <- semaTable) { return table }
        if (let Some(parent) <- bodyParent) { return parent.GetSemaTable() }
        return None
    }

    public var curPackage: Option<Package> = None
    public var fullPackageName: String = ""
    public let symbolTable: ArrayList<Symbol>
    public var invertedIndex: InvertedIndex
    public var currentScopeLevel: UInt32 = 0u32
    public var currentMaxDepth: UInt32 = 0u32
    public var currentScopeName: String = TOPLEVEL_SCOPE_NAME
    public let currentCheckingNodes: ArrayList<Node> = ArrayList<Node>()
    let nodeIds: ASTNodeIdOwner
    private let factOwner: UInt32
    // Only the root context can extend this package's shared NodeId space.
    let nodeIdPackage: Option<Package>
    public let targetTypeMap: NodeFactMap<Ty>
    private let bodyLastTargetTypes: NodeFactMap<Ty>
    public prop lastTargetTypeMap: NodeFactMap<Ty> { get() { bodyLastTargetTypes } }
    private var nodeTypeCheckCache: NodeFactMap<TypeCheckCache>
    public prop typeCheckCache: NodeFactMap<TypeCheckCache> { get() { nodeTypeCheckCache } }
    public let gcBlames: GCBlames
    private let bodyFuncArgReachable: NodeReachabilityMap
    public prop funcArgReachable: NodeReachabilityMap { get() { bodyFuncArgReachable } }
    public var searcher: Searcher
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
    // The list above preserves insertion order for legacy consumers. Lookups during
    // name resolution are keyed by the stable declaration identity, so keep a direct
    // index to avoid rescanning every previously seen pattern declaration.
    private let varDeclToVarWithPatternDeclIndex: HashMap<Int64, VarWithPatternDecl>

    public init(pkg: Package) {
        nodeIds = ASTNodeIdOwner()
        factOwner = nodeIds.id
        nodeIdPackage = Some(pkg)
        invertedIndex = InvertedIndex()
        searcher = Searcher(invertedIndex)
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
        varDeclToVarWithPatternDeclIndex = HashMap<Int64, VarWithPatternDecl>()
        curPackage = pkg
        fullPackageName = pkg.fullPackageName
        Reset()
    }

    // Create at the declaration barrier. Body workers install BodyTypeckResults
    // to isolate AST edits along with the local compiler facts below.
    // No Reset() here: constructing a worker must not reset process symbol IDs.
    private init(parent: ASTContext) {
        nodeIds = parent.nodeIds
        factOwner = SPARSE_FACT_OWNER
        nodeIdPackage = None
        invertedIndex = parent.invertedIndex
        searcher = Searcher(invertedIndex)
        targetTypeMap = NodeFactMap<Ty>(factOwner)
        bodyLastTargetTypes = NodeFactMap<Ty>(factOwner)
        nodeTypeCheckCache = NodeFactMap<TypeCheckCache>(factOwner)
        bodyFuncArgReachable = NodeReachabilityMap(factOwner)
        symbolTable = parent.symbolTable
        packageDecls = parent.packageDecls
        gcBlames = parent.gcBlames
        resolvedImportedDeclsMap = parent.resolvedImportedDeclsMap
        resolvedPackageMemberDeclsMap = parent.resolvedPackageMemberDeclsMap
        resolvedImplicitPackageMemberDeclsMap = parent.resolvedImplicitPackageMemberDeclsMap
        resolvedImportPackageNameMap = parent.resolvedImportPackageNameMap
        resolvedPackageDeclMap = parent.resolvedPackageDeclMap
        resolvedCjoPackageMemberDeclsMap = parent.resolvedCjoPackageMemberDeclsMap
        resolvedUsedMacroDeclsMap = parent.resolvedUsedMacroDeclsMap
        mem2Decls = parent.mem2Decls
        subtypeDeclsMap = parent.subtypeDeclsMap
        declMap = parent.declMap
        enumConstructors = parent.enumConstructors
        varDeclToVarWithPatternDeclMap = parent.varDeclToVarWithPatternDeclMap
        varDeclToVarWithPatternDeclIndex = parent.varDeclToVarWithPatternDeclIndex
        curPackage = parent.curPackage
        fullPackageName = parent.fullPackageName
        currentScopeLevel = parent.currentScopeLevel
        currentMaxDepth = parent.currentMaxDepth
        currentScopeName = parent.currentScopeName
        bodyParent = Some(parent)
    }

    public func ForkForBodyOverlay(): ASTContext {
        return ASTContext(this)
    }

    private var bodyParent: Option<ASTContext> = None
    private let localDeletedIds = HashSet<UInt32>()
    private var bodyDeletedIds = ArrayList<UInt32>(0)
    private let localDeclMap = HashMap<Names, ArrayList<Decl>>()
    private var localDeclEdits = ArrayList<(Bool, Names, Decl)>(0)

    public func IsSymbolDeleted(symbol: Symbol): Bool {
        return localDeletedIds.contains(symbol.symbolId.raw) || invertedIndex.IsDeleted(symbol)
    }

    private func DeleteSymbolId(id: UInt32): Unit {
        if (bodyParent.isNone()) {
            invertedIndex.DeleteId(id)
        } else if (localDeletedIds.add(id)) {
            bodyDeletedIds.add(id)
            searcher.InvalidateCache()
        }
    }

    public func TakeBodyEdits(replayTypeCheckCache!: Bool = true): (ASTContext) -> Unit {
        if (bodyParent.isNone()) {
            throw IllegalStateException("Body edits require a body overlay")
        }
        let deleted = bodyDeletedIds
        let declEdits = localDeclEdits
        let caches: Option<HashMap<Node, TypeCheckCache>> = if (replayTypeCheckCache) {
            nodeTypeCheckCache.TakeSparse()
        } else {
            let _ = nodeTypeCheckCache.TakeSparse()
            None
        }
        let reachable = bodyFuncArgReachable.TakeSparse()
        let lastTargets: Option<HashMap<Node, Ty>> = if (replayTypeCheckCache) {
            bodyLastTargetTypes.TakeSparse()
        } else {
            let _ = bodyLastTargetTypes.TakeSparse()
            None
        }
        bodyDeletedIds = ArrayList<UInt32>(0)
        localDeclEdits = ArrayList<(Bool, Names, Decl)>(0)
        targetTypeMap.ClearBodyTargets()
        if (!localDeletedIds.isEmpty()) { searcher.InvalidateCache() }
        localDeletedIds.clear()
        localDeclMap.clear()
        return { parent: ASTContext =>
            for (id in deleted) { parent.DeleteSymbolId(id) }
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
        varDeclToVarWithPatternDeclIndex.clear()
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
                DeleteSymbolId(symbol.symbolId.raw)
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
        searcher.InvalidateCache()
    }

    public func DeleteCurrentInvertedIndexes(node: Node): Unit {
        if (let Some(symbol) <- node.symbol) {
            DeleteSymbolId(symbol.symbolId.raw)
        }
    }

    // Run at the package declaration barrier, before any body workers start.
    // Callers can inspect and update facts after the IDs and fact tables are ready.
    public func AssignPackageNodeIds(pkg: Package, visit!: Option<(Node) -> Unit> = None): Unit {
        if (nodeIdPackage.isNone() || pkg.objectId != curPackage.getOrThrow().objectId) {
            throw IllegalStateException("Only the package coordinator can assign node IDs")
        }
        if (!nodeIds.seeded) {
            AssignSyntaxNodeIds(pkg, pkg)
            nodeIds.seeded = true
        }
        if (let Some(callback) <- visit) {
            let _ = Walker(pkg, visitPre: { node: Node =>
                callback(node)
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
    }

    public func AssignOwnedSubtreeNodeIds(owner: Node): Unit {
        if (nodeIdPackage.isNone() || GetNodeId(owner).raw == NodeId.INVALID.raw) { return }
        let pkg = curPackage ?? return ()
        AssignSyntaxNodeIds(pkg, owner)
    }

    private func AssignSyntaxNodeIds(pkg: Package, root: Node): Unit {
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

    static func IsForeignSyntax(pkg: Package, node: Node): Bool {
        if ((let Some(file) <- node.curFile) && (let Some(filePackage) <- file.curPackage)) {
            return filePackage.objectId != pkg.objectId
        }
        return false
    }

    public func GetPackageSemaNodes(pkg: Package): Array<Node> {
        let nodes = Array<Node>(GetAssignedNodeCount(), repeat: pkg)
        WalkBodySyntax(pkg, { node: Node =>
            let id = GetNodeId(node)
            if (id.raw == NodeId.INVALID.raw) { return VisitAction.SKIP_CHILDREN }
            nodes[Int64(id.raw)] = node
            VisitAction.WALK_CHILDREN
        }, localVisits: false)
        return nodes
    }

    public func AttachPackageSemaTable(nodes: Array<Node>, owners: Array<Int32>, slots: Int32): PackageSemaTable {
        if (semaTable.isSome()) { throw IllegalStateException("Package Sema table already attached") }
        let table = PackageSemaTable(this, nodes, owners, slots)
        table.Attach(nodes)
        semaTable = Some(table)
        return table
    }

    public func DetachPackageSemaTable(nodes: Array<Node>): Unit {
        if (let Some(table) <- semaTable) {
            table.Detach(nodes)
            semaTable = None
        }
    }

    func AssignNodeId(node: Node): Unit {
        if (node.astIdentity != 0) { return }
        if ((let Some(pkg) <- nodeIdPackage) && (let Some(table) <- pkg.semaTable)) {
            let _ = table.AllocSyntheticId(node)
        } else {
            if (nodeIdPackage.isNone()) { throw IllegalStateException("Only the package coordinator can assign node IDs") }
            node.astIdentity = nodeIds.Allocate()
        }
    }

    public func GetAssignedNodeCount(): Int64 {
        if (nodeIdPackage.isNone()) { throw IllegalStateException("Assigned node count belongs to the package coordinator") }
        return nodeIds.Count()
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

    private static let emptyDecls = ArrayList<Decl>(0)

    public func GetDeclsByName(names: Names): ArrayList<Decl> {
        if (let Some(values) <- localDeclMap.get(names)) { return values }
        return declMap.get(names) ?? emptyDecls
    }

    public func StoreOuterVarWithPatternDecl(vd: VarDecl, vpd: VarWithPatternDecl): Unit {
        var idx: Int64 = 0
        while (idx < varDeclToVarWithPatternDeclMap.size) {
            let entry = varDeclToVarWithPatternDeclMap[idx]
            if (entry.varDecl == vd) {
                entry.patternDecl = vpd
                varDeclToVarWithPatternDeclIndex[vd.objectId] = vpd
                return
            }
            idx++
        }
        varDeclToVarWithPatternDeclMap.add(OuterVarWithPatternDecl(vd, vpd))
        varDeclToVarWithPatternDeclIndex[vd.objectId] = vpd
    }

    public func GetOuterVarDeclAbstract(vd: VarDecl): VarDeclAbstract {
        return varDeclToVarWithPatternDeclIndex.get(vd.objectId) ?? vd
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
                refEq(leftNode, rightNode)
        }
        return false
    }
    if (right.node.isSome()) {
        return false
    }
    return left.name == right.name && left.scopeName == right.scopeName && left.astKind == right.astKind
}

public func SameDecl(left: Decl, right: Decl): Bool {
    return left == right
}
