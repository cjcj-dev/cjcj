package cjcj::ast

import std.collection.*
import std.sync.Mutex

// TypeManager interns concrete types. SubstitutionCacheKey compares every ordered
// (parameter, type) identity after hashing, and snapshots keys stored in the map.
public struct MonoKey <: Equatable<MonoKey> & Hashable {
    private let key: SubstitutionCacheKey

    public init(decl: Decl, subst: TypeSubst, snapshot!: Bool = true) {
        key = SubstitutionCacheKey(decl.objectId, subst, snapshot: snapshot)
    }

    public func hashCode(): Int64 { return key.hashCode() }
    public operator func ==(right: MonoKey): Bool { return key == right.key }
}

public open class MonoItem {
    public let genericDecl: Decl
    public let subst: TypeSubst
    private let name: String
    public open prop mangledName: String { get() { name } }
    public let instTy: Ty
    public let ownerMono: Option<MonoItem>
    public let isConst: Bool

    public init(decl: Decl, subst: TypeSubst, name: String, ty: Ty, owner: Option<MonoItem>) {
        genericDecl = decl
        this.subst = subst
        this.name = name
        instTy = ty
        ownerMono = owner
        isConst = decl.IsConst()
    }
}

public class MonoCatalog {
    public let items = ArrayList<MonoItem>()
    public let nominalItems = ArrayList<MonoItem>()
    public let funcItems = ArrayList<MonoItem>()
    private let byKey = HashMap<MonoKey, MonoItem>()

    private let byDecl = HashMap<Decl, ArrayList<MonoItem>>()
    private let nameLock = Mutex()
    private var indexedNames = 0
    private let byName = HashMap<String, MonoItem>()
    public let methodTargets = HashMap<Int64, ArrayList<FuncDecl>>()
    private let resolvedMethods = HashMap<SubstitutionCacheKey, FuncDecl>()
    // Each overload retains its substitution and source identity. Code generation
    // can resolve the duplicate item to the first definition of the symbol.
    private let aliases = HashMap<MonoKey, MonoItem>()

    public func BuildFunctionAliases(): HashMap<MonoKey, MonoItem> {
        let names = HashMap<String, MonoItem>()
        let result = HashMap<MonoKey, MonoItem>()
        for (item in funcItems) {
            let name = item.mangledName
            if (let Some(first) <- names.get(name)) { result[MonoKey(item.genericDecl, item.subst)] = first }
            else { names[name] = item }
        }
        return result
    }

    // Lowering needs only the function index. Build the complete symbol index
    // on demand for clients querying names of nominal specializations.
    private func IndexNames(): Unit {
        while (indexedNames < items.size) {
            let item = items[indexedNames]
            let name = item.mangledName
            if (let Some(first) <- byName.get(name)) { aliases[MonoKey(item.genericDecl, item.subst)] = first }
            else { byName[name] = item }
            indexedNames++
        }
    }

    public prop aliasMap: HashMap<MonoKey, MonoItem> {
        get() { synchronized(nameLock) { IndexNames(); return aliases } }
    }
    public let usedSrcImportedDecls = HashSet<Decl>()

    // One source call site can select different overrides in different
    // specializations. A dynamically dispatched slot need not emit a clone.
    public func RecordResolvedMethod(ref: NameReferenceExpr, subst: TypeSubst, impl: FuncDecl): Unit {
        resolvedMethods[SubstitutionCacheKey(ref.objectId, subst, snapshot: true)] = impl
        if (!methodTargets.contains(ref.objectId)) { methodTargets[ref.objectId] = ArrayList<FuncDecl>() }
        let targets = methodTargets[ref.objectId]
        if (!targets.contains(impl)) { targets.add(impl) }
    }

    public func FindResolvedMethod(ref: NameReferenceExpr, subst: TypeSubst): Option<FuncDecl> {
        return resolvedMethods.get(SubstitutionCacheKey(ref.objectId, subst))
    }

    public let patternInputTypes = HashMap<Int64, Ty>()
    public let mockCalls = ArrayList<(CallExpr, TypeSubst)>()
    public let mockReplacements = HashMap<SubstitutionCacheKey, Expr>()

    private let callees = HashMap<SubstitutionCacheKey, MonoItem>()

    public func RecordCallee(node: Node, subst: TypeSubst, item: MonoItem): Unit {
        callees[SubstitutionCacheKey(node.objectId, subst, snapshot: true)] = item
    }

    public func FindCallee(node: Node, subst: TypeSubst): Option<MonoItem> {
        callees.get(SubstitutionCacheKey(node.objectId, subst))
    }

    private let defaultHelpers = HashMap<MonoKey, HashMap<Decl, MonoItem>>()

    public func RecordDefaultHelper(host: MonoItem, helper: MonoItem): Unit {
        let key = MonoKey(host.genericDecl, host.subst)
        if (!defaultHelpers.contains(key)) { defaultHelpers[key] = HashMap<Decl, MonoItem>() }
        defaultHelpers[key][helper.genericDecl] = helper
    }

    public func DefaultHelper(host: MonoItem, helper: Decl): Option<MonoItem> {
        defaultHelpers.get(MonoKey(host.genericDecl, host.subst)).flatMap({ helpers => helpers.get(helper) })
    }

    public func FindByMangledName(name: String): Option<MonoItem> {
        synchronized(nameLock) { IndexNames(); return byName.get(name) }
    }

    public func FindByGenericDecl(decl: Decl): ArrayList<MonoItem> {
        return byDecl.get(decl) ?? ArrayList<MonoItem>()
    }

    public func Find(decl: Decl, subst: TypeSubst): Option<MonoItem> {
        return byKey.get(MonoKey(decl, subst, snapshot: false))
    }

    public func FindNominal(decl: Decl, subst: TypeSubst): Option<MonoItem> {
        return if (decl.IsNominalDecl()) { Find(decl, subst) } else { None }
    }

    public func FindFunc(decl: Decl, subst: TypeSubst): Option<MonoItem> {
        return if (decl is FuncDecl) { Find(decl, subst) } else { None }
    }

    public func Add(item: MonoItem): Unit {
        let key = MonoKey(item.genericDecl, item.subst)
        if (byKey.contains(key)) { return }
        byKey[key] = item
        if (let Some(group) <- byDecl.get(item.genericDecl)) { group.add(item) }
        else {
            let group = ArrayList<MonoItem>()
            group.add(item)
            byDecl[item.genericDecl] = group
        }
        items.add(item)
        if (item.genericDecl is FuncDecl) { funcItems.add(item) }
        else { nominalItems.add(item) }
    }
}
