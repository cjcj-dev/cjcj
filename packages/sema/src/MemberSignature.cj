package cjcj::sema

import std.collection.*
import std.sort.sort
import cjcj::ast.*

public class MemberSignature {
    public var decl: Option<Decl> = None
    public var ty: Option<Ty> = None
    public var structTy: Option<Ty> = None
    public var extendDecl: Option<ExtendDecl> = None
    public let upperBounds: ArrayList<TySet> = ArrayList<TySet>()
    public let inconsistentTypes: TySet = TySet()
    public var shouldBeImplemented: Bool = false
    public var replaceOther: Bool = false
    public var isInheritedInterface: Bool = false

    public init() {}

    public init(decl!: Option<Decl> = None, ty!: Option<Ty> = None, structTy!: Option<Ty> = None,
        extendDecl!: Option<ExtendDecl> = None) {
        this.decl = decl
        this.ty = ty
        this.structTy = structTy
        this.extendDecl = extendDecl
    }

    public func Clone(): MemberSignature {
        let out = MemberSignature(decl: decl, ty: ty, structTy: structTy, extendDecl: extendDecl)
        for (bounds in upperBounds) {
            out.upperBounds.add(bounds.Clone())
        }
        out.inconsistentTypes.AddAll(inconsistentTypes)
        out.shouldBeImplemented = shouldBeImplemented
        out.replaceOther = replaceOther
        out.isInheritedInterface = isInheritedInterface
        return out
    }

    public func HasDecl(): Bool {
        if (let Some(_) <- decl) {
            return true
        }
        return false
    }

    public func IsFunc(): Bool {
        if (let Some(realDecl) <- decl) {
            return realDecl.IsFunc()
        }
        return false
    }

    public func IsProp(): Bool {
        if (let Some(realDecl) <- decl) {
            return realDecl.astKind == ASTKind.PROP_DECL
        }
        return false
    }

    public func Name(): String {
        if (let Some(realDecl) <- decl) {
            return realDecl.identifier.Val()
        }
        return ""
    }
}

public class MemberMapEntry {
    public var name: String
    public var signature: MemberSignature

    public init(name: String, signature: MemberSignature) {
        this.name = name
        this.signature = signature
    }
}

public class MemberMap {
    private let byName = HashMap<String, ArrayList<MemberMapEntry>>()
    private var orderedNames: Option<ArrayList<String>> = None
    private var count: Int64 = 0

    // Whole-map iteration preserves lexicographic order for diagnostics.
    public prop entries: ArrayList<MemberMapEntry> {
        get() {
            let result = ArrayList<MemberMapEntry>(count)
            for (name in SortedNames()) {
                for (entry in byName[name]) { result.add(entry) }
            }
            return result
        }
    }

    private func SortedNames(): ArrayList<String> {
        if (let Some(names) <- orderedNames) { return names }
        let names = ArrayList<String>(byName.size)
        for ((name, _) in byName) { names.add(name) }
        sort(names)
        orderedNames = Some(names)
        return names
    }

    public func Add(name: String, signature: MemberSignature): Unit {
        if (let Some(bucket) <- byName.get(name)) {
            bucket.add(MemberMapEntry(name, signature))
        } else {
            let bucket = ArrayList<MemberMapEntry>()
            bucket.add(MemberMapEntry(name, signature))
            byName[name] = bucket
            orderedNames = None
        }
        count++
    }

    public func Add(signature: MemberSignature): Unit {
        Add(signature.Name(), signature)
    }

    internal func GetEntries(name: String): ArrayList<MemberMapEntry> {
        return byName.get(name) ?? ArrayList<MemberMapEntry>()
    }

    public func Get(name: String): ArrayList<MemberSignature> {
        let out = ArrayList<MemberSignature>()
        if (let Some(bucket) <- byName.get(name)) {
            for (entry in bucket) { out.add(entry.signature) }
        }
        return out
    }

    public func Clear(): Unit {
        byName.clear()
        orderedNames = None
        count = 0
    }

    public func Remove(index: Int64): Unit {
        var remaining = index
        for (name in SortedNames()) {
            let bucket = byName[name]
            if (remaining < bucket.size) {
                bucket.remove(at: remaining)
                count--
                if (bucket.isEmpty()) {
                    byName.remove(name)
                    orderedNames = None
                }
                return
            }
            remaining -= bucket.size
        }
        throw IndexOutOfBoundsException("member index out of range")
    }

    internal func RemoveIf(remove: (MemberSignature) -> Bool): Unit {
        for (name in SortedNames()) {
            let bucket = byName[name]
            var keep: Int64 = 0
            for (index in 0..bucket.size) {
                let entry = bucket[index]
                if (!remove(entry.signature)) {
                    if (keep != index) { bucket[keep] = entry }
                    keep++
                }
            }
            count -= bucket.size - keep
            while (bucket.size > keep) { bucket.remove(at: bucket.size - 1) }
            if (bucket.isEmpty()) {
                byName.remove(name)
                orderedNames = None
            }
        }
    }

    public func Clone(): MemberMap {
        let out = MemberMap()
        for ((name, bucket) in byName) {
            for (entry in bucket) { out.Add(name, entry.signature.Clone()) }
        }
        return out
    }

    public func Size(): Int64 { return count }

    public func IsEmpty(): Bool { return count == 0 }

    public func Names(): ArrayList<String> {
        let result = ArrayList<String>(byName.size)
        for (name in SortedNames()) { result.add(name) }
        return result
    }
}
