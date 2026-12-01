package cjcj::chir

import cjcj::utils.{CJC_ABORT, CJC_ASSERT}
import std.collection.*
import std.sync.*

// C++ ValueDomain.h:26-36 HasEqual checks exactly the three abstract-value
// operations used by ValueDomain.
public interface HasEqual<AV> where AV <: HasEqual<AV> {
    func Join(rhs: AV): Option<Option<AV>>
    func ToString(): String
    func Clone(): AV
}

// C++ ValueDomain.h:99-370 is used as a template argument by State in
// ValueAnalysis.h:43-718. This interface spells out that implicit C++ template
// requirement for Cangjie generic constraints.
public interface ValueDomainAccess<VD> where VD <: AbstractDomain<VD> {
    static func Create(isTop: Bool): VD
    static func Create(refValue: Ref): VD
    func GetKind(): ValueDomainKind
    func GetRef(): Option<Ref>
    func SetRef(refValue: Ref): Unit
    func SetSelfToBound(isTop: Bool): Unit
    func IsRef(): Bool
}

public class AbstractObject <: Value {
    private static let ins = AbstractObject("TopObj")

    public init(identifier: String) {
        super(None, identifier, ValueKind.KIND_LOCALVAR)
    }

    public static func GetTopObjInstance(): AbstractObject {
        return ins
    }

    public func IsTopObjInstance(): Bool {
        return refEq(this, GetTopObjInstance())
    }

    public func CloneObject(): AbstractObject {
        if (IsTopObjInstance()) {
            return GetTopObjInstance()
        }
        return AbstractObject(GetIdentifier())
    }

    public override func ToString(indent: Int64): String {
        let _ = indent
        return GetIdentifier()
    }
}

private class RefRoots {
    let roots = ArrayList<Ref>()
    private var rootIds: Option<HashSet<Int64>> = None

    func Contains(ref: Ref): Bool {
        if (let Some(ids) <- rootIds) {
            return ids.contains(ref.GetIdentity())
        }
        for (root in roots) {
            if (refEq(root, ref)) {
                return true
            }
        }
        return false
    }

    func Add(ref: Ref): Unit {
        if (!Contains(ref)) {
            roots.add(ref)
            if (let Some(ids) <- rootIds) {
                ids.add(ref.GetIdentity())
            } else if (roots.size > 8) {
                let ids = HashSet<Int64>(roots.size * 2)
                for (existing in roots) {
                    ids.add(existing.GetIdentity())
                }
                rootIds = Some(ids)
            }
        }
    }
}

private class RefCache {
    private let cacheKeys = ArrayList<Ref>()
    private let cacheValues = ArrayList<Bool>()
    private var cacheMap: Option<HashMap<Int64, Bool>> = None

    func Get(ref: Ref): Option<Bool> {
        if (let Some(map) <- cacheMap) {
            return map.get(ref.GetIdentity())
        }
        var idx: Int64 = 0
        while (idx < cacheKeys.size) {
            if (refEq(cacheKeys[idx], ref)) {
                return cacheValues[idx]
            }
            idx++
        }
        return None
    }

    func Put(ref: Ref, result: Bool): Unit {
        if (let Some(map) <- cacheMap) {
            if (!map.contains(ref.GetIdentity())) {
                map[ref.GetIdentity()] = result
            }
            return
        }
        var idx: Int64 = 0
        while (idx < cacheKeys.size) {
            if (refEq(cacheKeys[idx], ref)) {
                return
            }
            idx++
        }
        cacheKeys.add(ref)
        cacheValues.add(result)
        if (cacheKeys.size > 8) {
            let map = HashMap<Int64, Bool>(cacheKeys.size * 2)
            var fillIdx: Int64 = 0
            while (fillIdx < cacheKeys.size) {
                map[cacheKeys[fillIdx].GetIdentity()] = cacheValues[fillIdx]
                fillIdx++
            }
            cacheMap = Some(map)
            cacheKeys.clear()
            cacheValues.clear()
        }
    }

}

public class Ref {
    // Process-local identity for RefMap's slot index; declared before `ins` so the
    // TopRef static draws from an initialized counter.
    private static let nextIdentity = AtomicInt64(1)
    private static let ins = Ref("TopRef", false)

    private let uniqueID: String
    // Distinct for every constructed Ref and fixed for its lifetime, so equal identity is exactly
    // refEq even when the GC moves the object. Not part of GetUniqueID or any printed text.
    private let identity: Int64
    // Local refs acquire roots only on a merge, and never allocate a lock.
    private var roots: Option<RefRoots> = None
    private var cache: Option<RefCache> = None
    private let cacheMtx: Option<Mutex>

    public init(uniqueID: String, isStatic: Bool) {
        this.uniqueID = uniqueID
        cacheMtx = if (isStatic) { Some(Mutex()) } else { None }
        identity = nextIdentity.fetchAdd(1)
        // fetchAdd returns each value once across threads; only a wrap past Int64.Max could
        // repeat one, so refuse it instead of aliasing two Refs (release builds drop CJC_ASSERT).
        if (identity <= 0) {
            throw IllegalStateException("Ref identity counter exhausted")
        }
    }

    internal func GetIdentity(): Int64 {
        return identity
    }

    public func GetUniqueID(): String {
        return if (cacheMtx.isSome()) { "s" + uniqueID } else { uniqueID }
    }

    internal func HasAuxiliaryStorage(): Bool {
        return roots.isSome() || cache.isSome() || cacheMtx.isSome()
    }

    public func AddRoots(left: Ref, right: Ref): Unit {
        let dest = roots ?? RefRoots()
        AddRootSet(dest, left)
        AddRootSet(dest, right)
        roots = dest
    }

    private func AddRootSet(dest: RefRoots, ref: Ref): Unit {
        if (let Some(group) <- ref.roots) {
            for (root in group.roots) { dest.Add(root) }
        } else {
            dest.Add(ref)
        }
    }

    public func IsEquivalent(ref: Ref): Bool {
        let left = roots ?? return false
        let right = ref.roots ?? return false
        if (left.roots.size != right.roots.size) { return false }
        for (root in left.roots) {
            if (!right.Contains(root)) { return false }
        }
        return true
    }

    public func CanRepresent(ref: Ref): Bool {
        if (let Some(cached) <- CheckCache(ref)) { return cached }
        let result = RepresentsRoots(ref)
        WriteCache(ref, result)
        return result
    }

    private func RepresentsRoots(ref: Ref): Bool {
        let left = roots ?? return false
        let right = ref.roots ?? return left.Contains(ref)
        if (right.roots.size > left.roots.size) { return false }
        for (root in right.roots) {
            if (!left.Contains(root)) { return false }
        }
        return true
    }

    private func GetCached(ref: Ref): Option<Bool> {
        let storage = cache ?? return None
        return storage.Get(ref)
    }

    private func PutCached(ref: Ref, result: Bool): Unit {
        let storage = cache ?? RefCache()
        storage.Put(ref, result)
        cache = storage
    }

    public func CheckCache(ref: Ref): Option<Bool> {
        if (let Some(mtx) <- cacheMtx) {
            synchronized(mtx) { return GetCached(ref) }
        }
        return GetCached(ref)
    }

    public func WriteCache(ref: Ref, result: Bool): Unit {
        if (let Some(mtx) <- cacheMtx) {
            synchronized(mtx) { PutCached(ref, result) }
        } else {
            PutCached(ref, result)
        }
    }

    public static func GetTopRefInstance(): Ref {
        return ins
    }

    public func IsTopRefInstance(): Bool {
        return refEq(this, GetTopRefInstance())
    }

}

public enum ValueDomainKind {
    | BOTTOM | REF | VAL | TOP
}

public func ValueDomainKindIndex(kind: ValueDomainKind): Int64 {
    return match (kind) {
        case ValueDomainKind.BOTTOM => 0
        case ValueDomainKind.REF => 1
        case ValueDomainKind.VAL => 2
        case ValueDomainKind.TOP => 3
    }
}

extend ValueDomainKind <: Equatable<ValueDomainKind> {
    public operator func ==(right: ValueDomainKind): Bool {
        return ValueDomainKindIndex(this) == ValueDomainKindIndex(right)
    }

    public operator func !=(right: ValueDomainKind): Bool {
        return !(this == right)
    }
}

public class ValueDomain<AV> <: AbstractDomain<ValueDomain<AV>> & ValueDomainAccess<ValueDomain<AV>>
    where AV <: HasEqual<AV> {
    private var valueKind: ValueDomainKind
    private var ref: Option<Ref> = None
    private var absVal: Option<AV> = None

    public init(isTop: Bool) {
        super()
        valueKind = if (isTop) { ValueDomainKind.TOP } else { ValueDomainKind.BOTTOM }
    }

    public init(ref: Ref) {
        super()
        valueKind = ValueDomainKind.REF
        this.ref = ref
    }

    public init(value: AV) {
        super()
        valueKind = ValueDomainKind.VAL
        absVal = value
    }

    public static func Create(isTop: Bool): ValueDomain<AV> {
        return ValueDomain<AV>(isTop)
    }

    public static func Create(refValue: Ref): ValueDomain<AV> {
        return ValueDomain<AV>(refValue)
    }

    public override func Clone(): ValueDomain<AV> {
        if (valueKind == ValueDomainKind.REF) {
            if (let Some(refValue) <- ref) {
                return ValueDomain<AV>(refValue)
            }
        }
        if (valueKind == ValueDomainKind.VAL) {
            if (let Some(value) <- absVal) {
                return ValueDomain<AV>(CloneAbsVal(value))
            }
        }
        return ValueDomain<AV>(valueKind == ValueDomainKind.TOP)
    }

    public func GetKind(): ValueDomainKind { return valueKind }
    public func IsTop(): Bool { return valueKind == ValueDomainKind.TOP }
    public override func IsBottom(): Bool { return valueKind == ValueDomainKind.BOTTOM }
    public func IsRef(): Bool { return valueKind == ValueDomainKind.REF }
    public func IsVal(): Bool { return valueKind == ValueDomainKind.VAL }
    public func GetRef(): Option<Ref> { return ref }
    public func CheckAbsVal(): Option<AV> { return absVal }

    public override func Join(rhs: ValueDomain<AV>): Bool {
        if (IsTop() || rhs.IsBottom()) {
            return false
        }
        if (rhs.IsTop()) {
            SetSelfToBound(true)
            return true
        }
        if (IsBottom()) {
            CopyFrom(rhs)
            return true
        }
        if (IsRef() && rhs.IsRef()) {
            return JoinRef(rhs)
        }
        if (IsVal() && rhs.IsVal()) {
            return JoinValue(rhs)
        }
        CJC_ABORT()
        return false
    }

    public func SetRef(ref: Ref): Unit {
        CJC_ASSERT(valueKind != ValueDomainKind.VAL)
        if (valueKind != ValueDomainKind.REF) {
            valueKind = ValueDomainKind.REF
        }
        this.ref = ref
    }

    public func SetValue(value: AV): Unit {
        CJC_ASSERT(valueKind != ValueDomainKind.REF)
        valueKind = ValueDomainKind.VAL
        absVal = value
    }

    public func SetSelfToBound(isTop: Bool): Unit {
        valueKind = if (isTop) { ValueDomainKind.TOP } else { ValueDomainKind.BOTTOM }
        ref = None
        absVal = None
    }

    public func SetSelfToTopRef(): Unit {
        CJC_ASSERT(valueKind == ValueDomainKind.REF)
        ref = Ref.GetTopRefInstance()
    }

    public override func ToString(): String {
        return match (valueKind) {
            case ValueDomainKind.BOTTOM => "Bottom"
            case ValueDomainKind.TOP => "TOP"
            case ValueDomainKind.REF => if (let Some(refValue) <- ref) {
                refValue.GetUniqueID()
            } else {
                CJC_ABORT()
                ""
            }
            case ValueDomainKind.VAL => if (let Some(value) <- absVal) {
                value.ToString()
            } else {
                CJC_ABORT()
                ""
            }
        }
    }

    public override func CopyFrom(rhs: ValueDomain<AV>): Unit {
        valueKind = rhs.valueKind
        ref = rhs.ref
        if (let Some(value) <- rhs.absVal) {
            absVal = CloneAbsVal(value)
        } else {
            absVal = None
        }
    }

    private func JoinRef(rhs: ValueDomain<AV>): Bool {
        if (let Some(leftRef) <- ref) {
            if (leftRef.IsTopRefInstance()) {
                return false
            }
            if (let Some(rightRef) <- rhs.ref) {
                if (rightRef.IsTopRefInstance()) {
                    SetSelfToTopRef()
                    return true
                }
                if (refEq(leftRef, rightRef)) {
                    return false
                }
                SetSelfToTopRef()
                return true
            }
            CJC_ASSERT(false)
            return false
        }
        CJC_ASSERT(false)
        return false
    }

    private func JoinValue(rhs: ValueDomain<AV>): Bool {
        if (let Some(leftVal) <- absVal) {
            if (let Some(rightVal) <- rhs.absVal) {
                let res = leftVal.Join(rightVal)
                if (let Some(newVal) <- res) {
                    if (let Some(value) <- newVal) {
                        absVal = value
                    } else {
                        SetSelfToBound(true)
                    }
                    return true
                }
                return false
            }
        }
        SetSelfToBound(true)
        return true
    }

    private func CloneAbsVal(value: AV): AV {
        return value.Clone()
    }
}
