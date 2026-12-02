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
        items.add(item)
        if (item.genericDecl is FuncDecl) { funcItems.add(item) }
        else { nominalItems.add(item) }
    }
}
