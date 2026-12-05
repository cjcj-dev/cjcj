package cjcj::ast

import std.collection.*

// TypeManager interns concrete types. SubstitutionCacheKey compares every ordered
// (parameter, type) identity after hashing, and snapshots keys stored in the map.
public struct MonoKey <: Equatable<MonoKey> & Hashable {
    private let key: SubstitutionCacheKey

    public init(decl: Decl, subst: TypeSubst) {
        key = SubstitutionCacheKey(decl.objectId, subst, snapshot: true)
    }

    public func hashCode(): Int64 { return key.hashCode() }
    public operator func ==(right: MonoKey): Bool { return key == right.key }
}

public class MonoItem {
    public let genericDecl: Decl
    public let subst: TypeSubst
    public let mangledName: String
    public let instTy: Ty
    public let ownerMono: Option<MonoItem>
    public let isConst: Bool

    public init(decl: Decl, subst: TypeSubst, name: String, ty: Ty, owner: Option<MonoItem>) {
        genericDecl = decl
        this.subst = subst
        mangledName = name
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
    private let byName = HashMap<String, MonoItem>()
    private let resolvedMethods = HashMap<SubstitutionCacheKey, FuncDecl>()
    // Each overload retains its substitution and source identity. Code generation
    // can resolve the duplicate item to the first definition of the symbol.
    public let aliasMap = HashMap<MonoKey, MonoItem>()
    public let usedSrcImportedDecls = HashSet<Decl>()

    // One source call site can select different overrides in different
    // specializations. A dynamically dispatched slot need not emit a clone.
    public func RecordResolvedMethod(ref: NameReferenceExpr, subst: TypeSubst, impl: FuncDecl): Unit {
        resolvedMethods[SubstitutionCacheKey(ref.objectId, subst, snapshot: true)] = impl
    }

    public func FindResolvedMethod(ref: NameReferenceExpr, subst: TypeSubst): Option<FuncDecl> {
        return resolvedMethods.get(SubstitutionCacheKey(ref.objectId, subst))
    }

    public func FindByMangledName(name: String): Option<MonoItem> { return byName.get(name) }

    public func FindByGenericDecl(decl: Decl): ArrayList<MonoItem> {
        return byDecl.get(decl) ?? ArrayList<MonoItem>()
    }

    public func Find(decl: Decl, subst: TypeSubst): Option<MonoItem> {
        return byKey.get(MonoKey(decl, subst))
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
        if (let Some(first) <- byName.get(item.mangledName)) { aliasMap[key] = first }
        else { byName[item.mangledName] = item }
        items.add(item)
        if (item.genericDecl is FuncDecl) { funcItems.add(item) }
        else { nominalItems.add(item) }
    }
}
