package cjcj::sema

import std.collection.*
import std.sort.sort
import cjcj::ast.*

// A member type together with its local mode: the mode of a function's return or of a property.
public class ModalMemberTy {
    public let ty: Ty
    public let mode: ASTMode

    public init(ty: Ty, mode: ASTMode) {
        this.ty = ty
        this.mode = mode
    }
}

// Types differing only in mode are distinct. The sets hold the few types two supers disagree on.
public class ModalTySet {
    public let values: ArrayList<ModalMemberTy> = ArrayList<ModalMemberTy>(0)

    public init() {}

    public func Contains(ty: Ty, mode!: ASTMode = ASTMode.NOT): Bool {
        return values.any({ value => value.mode == mode && SameTy(value.ty, ty) })
    }

    public func Add(ty: Ty, mode!: ASTMode = ASTMode.NOT): Unit {
        if (!Contains(ty, mode: mode)) { values.add(ModalMemberTy(ty, mode)) }
    }

    public func AddAll(other: ModalTySet): Unit {
        for (value in other.values) { Add(value.ty, mode: value.mode) }
    }

    public func IsEmpty(): Bool { return values.isEmpty() }

    public func Clear(): Unit { values.clear() }
}

public class MemberSignature {
    public var decl: Option<Decl> = None
    public var ty: Option<Ty> = None
    public var structTy: Option<Ty> = None
    public var extendDecl: Option<ExtendDecl> = None
    public let upperBounds: ArrayList<TySet> = ArrayList<TySet>()
    public let inconsistentTypes: ModalTySet = ModalTySet()
    public var hasInheritedDefault: Bool = false
    public var conflictingMutFunc: Option<Decl> = None
    public var conflictingProp: Option<PropDecl> = None
    public var shouldBeImplemented: Bool = false
    public var replaceOther: Bool = false
    public var isInheritedInterface: Bool = false
    // Unrelated modal interface defaults competing for this entry, `decl` included. Empty unless they conflict.
    public let modalConflicts: ArrayList<Decl> = ArrayList<Decl>()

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
        out.hasInheritedDefault = hasInheritedDefault
        out.conflictingMutFunc = conflictingMutFunc
        out.conflictingProp = conflictingProp
        out.shouldBeImplemented = shouldBeImplemented
        out.replaceOther = replaceOther
        out.isInheritedInterface = isInheritedInterface
        out.modalConflicts.add(all: modalConflicts)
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

internal class OrderedMemberIterator <: Iterator<MemberMapEntry> {
    private let names: ArrayList<String>
    private let byName: HashMap<String, ArrayList<MemberMapEntry>>
    private var nextName: Int64 = 0
    private var bucket: Option<ArrayList<MemberMapEntry>> = None
    private var index: Int64 = 0

    init(names: ArrayList<String>, byName: HashMap<String, ArrayList<MemberMapEntry>>) {
        this.names = names
        this.byName = byName
    }

    public override func next(): Option<MemberMapEntry> {
        if (let Some(current) <- bucket) {
            if (index < current.size) {
                let entry = current[index]
                index++
                return Some(entry)
            }
        }
        if (nextName == names.size) { return None }
        let current = byName[names[nextName]]
        nextName++
        bucket = current
        index = 1
        return Some(current[0])
    }
}

public class MemberMap {
    private let byName = HashMap<String, ArrayList<MemberMapEntry>>()
    private var orderedNames: Option<ArrayList<String>> = None
    private var count: Int64 = 0

    // Ordered snapshot of the list and entry records; signatures are shared.
    // Use Add/Remove/Clear for structural changes. Renaming or replacing a
    // snapshot entry does not change the map.
    public prop entries: ArrayList<MemberMapEntry> {
        get() {
            let result = ArrayList<MemberMapEntry>(count)
            for (entry in OrderedEntries()) {
                result.add(MemberMapEntry(entry.name, entry.signature))
            }
            return result
        }
    }

    // Borrow entries without copying; do not change the map's structure or
    // entry names during iteration. Signatures may be updated in place.
    // The concrete return type lets for-in call next directly.
    internal func OrderedEntries(): OrderedMemberIterator {
        return OrderedMemberIterator(SortedNames(), byName)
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
        RemoveEntriesIf({ entry => remove(entry.signature) })
    }

    // Inspect each original entry once, in diagnostic order. Compact each
    // bucket stably, allowing the predicate to collect entries for a second pass.
    internal func RemoveEntriesIf(remove: (MemberMapEntry) -> Bool): Unit {
        for (name in SortedNames()) {
            let bucket = byName[name]
            var keep: Int64 = 0
            for (index in 0..bucket.size) {
                let entry = bucket[index]
                if (!remove(entry)) {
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
