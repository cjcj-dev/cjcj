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

public class ASTContext {
    public var curPackage: Option<Package> = None
    public var fullPackageName: String = ""
    public let symbolTable: ArrayList<Symbol> = ArrayList<Symbol>()
    public var invertedIndex: InvertedIndex = InvertedIndex()
    public var currentScopeLevel: UInt32 = 0u32
    public var currentMaxDepth: UInt32 = 0u32
    public var currentScopeName: String = TOPLEVEL_SCOPE_NAME
    public let currentCheckingNodes: ArrayList<Node> = ArrayList<Node>()
    public let targetTypeMap: HashMap<Node, Ty> = HashMap<Node, Ty>()
    public let lastTargetTypeMap: HashMap<Node, Ty> = HashMap<Node, Ty>()
    private var nodeTypeCheckCache = HashMap<Node, TypeCheckCache>()
    public prop typeCheckCache: HashMap<Node, TypeCheckCache> {
        get() { return nodeTypeCheckCache }
    }
    public let gcBlames: GCBlames = GCBlames()
    public let funcArgReachable: HashMap<Node, Bool> = HashMap<Node, Bool>()
    public var searcher: Searcher = Searcher()
    public let packageDecls: ArrayList<PackageDecl> = ArrayList<PackageDecl>()
    public let resolvedImportedDeclsMap: HashMap<UInt64, HashMap<String, ArrayList<Decl>>> =
        HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
    public let resolvedPackageMemberDeclsMap: HashMap<String, HashMap<String, ArrayList<Decl>>> =
        HashMap<String, HashMap<String, ArrayList<Decl>>>()
    public let resolvedImplicitPackageMemberDeclsMap: HashMap<String, HashMap<String, Decl>> =
        HashMap<String, HashMap<String, Decl>>()
    public let resolvedImportPackageNameMap: HashMap<Node, (String, Bool)> =
        HashMap<Node, (String, Bool)>()
    public let resolvedPackageDeclMap: HashMap<String, PackageDecl> = HashMap<String, PackageDecl>()
    public let resolvedCjoPackageMemberDeclsMap: HashMap<String, HashMap<String, ArrayList<Decl>>> =
        HashMap<String, HashMap<String, ArrayList<Decl>>>()
    public let resolvedUsedMacroDeclsMap: HashMap<UInt64, HashMap<String, ArrayList<Decl>>> =
        HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
    public let mem2Decls: HashMap<MemSig, ArrayList<Decl>> = HashMap<MemSig, ArrayList<Decl>>()
    public let subtypeDeclsMap: HashMap<Node, ArrayList<Decl>> = HashMap<Node, ArrayList<Decl>>()
    public let declMap: HashMap<Names, ArrayList<Decl>> = HashMap<Names, ArrayList<Decl>>()
    public let enumConstructors: HashMap<String, HashMap<UInt64, ArrayList<Decl>>> =
        HashMap<String, HashMap<UInt64, ArrayList<Decl>>>()
    private let varDeclToVarWithPatternDeclMap: ArrayList<OuterVarWithPatternDecl> = ArrayList<OuterVarWithPatternDecl>()

    public init(pkg: Package) {
        curPackage = pkg
        fullPackageName = pkg.fullPackageName
        Reset()
    }

    // Create at a declaration barrier. This does not copy the AST: callers must
    // own the body/dependency component before mutating its nodes or symbols.
    // No Reset() here: constructing a worker must not reset process symbol IDs.
    private init(parent: ASTContext, closedBody!: Bool = false) {
        curPackage = parent.curPackage
        fullPackageName = parent.fullPackageName
        currentScopeLevel = parent.currentScopeLevel
        currentMaxDepth = parent.currentMaxDepth
        currentScopeName = parent.currentScopeName
        // A closed expression cannot search or edit the package index. Its worker
        // needs only fresh expression caches; constructing it must not reset IDs.
        if (closedBody) { return }
        invertedIndex = parent.invertedIndex.Clone()
        for (symbol in parent.symbolTable) { symbolTable.add(symbol) }
        for (decl in parent.packageDecls) { packageDecls.add(decl) }
        for ((key, value) in parent.targetTypeMap) { targetTypeMap[key] = value }
        for ((key, value) in parent.lastTargetTypeMap) { lastTargetTypeMap[key] = value }
        for ((key, value) in parent.funcArgReachable) { funcArgReachable[key] = value }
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
        for ((key, decls) in parent.subtypeDeclsMap) {
            let copied = ArrayList<Decl>()
            for (decl in decls) { copied.add(decl) }
            subtypeDeclsMap[key] = copied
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

    public func ForkForClosedBody(): ASTContext {
        return ASTContext(this, closedBody: true)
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
                invertedIndex.Delete(symbol)
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
        searcher.InvalidateCache()
    }

    public func DeleteCurrentInvertedIndexes(node: Node): Unit {
        if (let Some(symbol) <- node.symbol) {
            invertedIndex.Delete(symbol)
        }
    }

    // Replacing the map drops the Sema buckets and entries. clear() retains both.
    public func ReleaseTypeCheckCache(): Unit {
        nodeTypeCheckCache = HashMap<Node, TypeCheckCache>(0)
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
        if (!declMap.contains(names)) {
            declMap[names] = ArrayList<Decl>()
        }
        if (let Some(values) <- declMap.get(names)) {
            values.add(decl)
        }
    }

    public func RemoveDeclByName(names: Names, decl: Decl): Unit {
        if (let Some(values) <- declMap.get(names)) {
            var idx: Int64 = 0
            while (idx < values.size) {
                if (values[idx] == decl) {
                    values.remove(at: idx)
                } else {
                    idx++
                }
            }
        }
    }

    public func GetDeclsByName(names: Names): ArrayList<Decl> {
        if (let Some(values) <- declMap.get(names)) {
            return values
        }
        return ArrayList<Decl>()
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
                values.add(decl)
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
