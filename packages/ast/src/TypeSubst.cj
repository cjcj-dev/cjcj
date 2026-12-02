package cjcj::ast

import std.collection.*

// C++ include/cangjie/Sema/CommonTypeAlias.h:82,87 stores substitution maps as
// ordered value members. Keep the same Ptr ordering without TreeMap's managed
// EntryView/Option allocation on every traversed element.
public class SubstOrderedMap<V> {
    private let keys: ArrayList<Ptr<GenericsTy>> = ArrayList<Ptr<GenericsTy>>()
    private let values: ArrayList<V> = ArrayList<V>()

    public init() {}

    public prop size: Int64 {
        get() { keys.size }
    }

    public func isEmpty(): Bool {
        return keys.isEmpty()
    }

    public func FindIndex(key: Ptr<GenericsTy>): Int64 {
        var low: Int64 = 0
        var high = keys.size
        while (low < high) {
            let mid = low + (high - low) / 2
            if (keys[mid] < key) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if (low < keys.size && keys[low] == key) {
            return low
        }
        return -1
    }

    public func Set(key: Ptr<GenericsTy>, value: V): Unit {
        var low: Int64 = 0
        var high = keys.size
        while (low < high) {
            let mid = low + (high - low) / 2
            if (keys[mid] < key) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if (low < keys.size && keys[low] == key) {
            values[low] = value
            return
        }
        keys.add(key, at: low)
        values.add(value, at: low)
    }

    public func get(key: Ptr<GenericsTy>): Option<V> {
        let idx = FindIndex(key)
        return if (idx < 0) { None } else { Some(values[idx]) }
    }

    public func contains(key: Ptr<GenericsTy>): Bool {
        return FindIndex(key) >= 0
    }

    public func remove(key: Ptr<GenericsTy>): Unit {
        let idx = FindIndex(key)
        if (idx >= 0) {
            keys.remove(at: idx)
            values.remove(at: idx)
        }
    }

    public func KeyAt(index: Int64): Ptr<GenericsTy> {
        return keys[index]
    }

    public func ValueAt(index: Int64): V {
        return values[index]
    }

    public func SetValueAt(index: Int64, value: V): Unit {
        values[index] = value
    }
}

public class TypeSubst {
    public let entries: SubstOrderedMap<Ty> = SubstOrderedMap<Ty>()

    public init() {}

    public init(entries: Array<(GenericsTy, Ty)>) {
        for ((tyVar, ty) in entries) {
            Put(tyVar, ty)
        }
    }

    public func Put(tyVar: GenericsTy, ty: Ty): Unit {
        entries.Set(Ptr<GenericsTy>(tyVar), ty)
    }

    public func Get(tyVar: GenericsTy): Option<Ty> {
        return entries.get(Ptr<GenericsTy>(tyVar))
    }

    public func Contains(tyVar: GenericsTy): Bool {
        if (let Some(_) <- Get(tyVar)) {
            return true
        }
        return false
    }

    public func IsEmpty(): Bool {
        return entries.isEmpty()
    }

    public func Clone(): TypeSubst {
        let out = TypeSubst()
        var idx: Int64 = 0
        while (idx < entries.size) {
            out.Put(entries.KeyAt(idx).value, entries.ValueAt(idx))
            idx++
        }
        return out
    }
}

// Keys stored in a cache use a snapshot; an ephemeral key may read the lookup
// mapping directly. SubstOrderedMap already orders entries by generic identity.
public struct SubstitutionCacheKey <: Hashable & Equatable<SubstitutionCacheKey> {
    private let ownerId: Int64
    private let variant: Bool
    private let mapping: Option<TypeSubst>
    private let hash: Int64

    public init(ownerId: Int64, subst: TypeSubst, variant!: Bool = false, snapshot!: Bool = false) {
        this.ownerId = ownerId
        this.variant = variant
        this.mapping = if (subst.IsEmpty()) { None } else {
            Some(if (snapshot) { subst.Clone() } else { subst })
        }
        this.hash = ComputeHash(ownerId, subst, variant)
    }

    @OverflowWrapping
    private static func ComputeHash(ownerId: Int64, subst: TypeSubst, variant: Bool): Int64 {
        var hash = ownerId * 31 + (if (variant) { 1 } else { 0 })
        for (i in 0..subst.entries.size) {
            hash = hash * 1315423911 + subst.entries.KeyAt(i).value.objectId
            hash = hash * 1315423911 + subst.entries.ValueAt(i).objectId
        }
        return hash
    }

    public func hashCode(): Int64 { return hash }

    public operator func ==(right: SubstitutionCacheKey): Bool {
        if (hash != right.hash || ownerId != right.ownerId || variant != right.variant) { return false }
        if (let Some(leftSubst) <- mapping) {
            let rightSubst = right.mapping ?? return false
            if (leftSubst.entries.size != rightSubst.entries.size) { return false }
            for (i in 0..leftSubst.entries.size) {
                if (leftSubst.entries.KeyAt(i) != rightSubst.entries.KeyAt(i) ||
                    !refEq(leftSubst.entries.ValueAt(i), rightSubst.entries.ValueAt(i))) {
                    return false
                }
            }
            return true
        }
        return right.mapping.isNone()
    }
}
