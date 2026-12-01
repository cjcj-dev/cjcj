package cjcj::chir

import cjcj::utils.CJC_ASSERT
import std.collection.*

func IsInstanceOfValue<VD, Pool>(): Bool where VD <: AbstractDomain<VD> & ValueDomainAccess<VD>,
    Pool <: ValueStatePool<VD, Pool> {
    return Pool.IsInstanceOfValue()
}

public func GetRefName(index: Int64): String {
    return "Ref" + index.toString()
}

public func GetObjName(index: Int64): String {
    return "Obj" + index.toString()
}

public func GetObjChildName(parentName: String, fieldIdx: Int64): String {
    return parentName + "." + fieldIdx.toString()
}

public interface ValueStatePool<VD, Pool> where VD <: AbstractDomain<VD> & ValueDomainAccess<VD> {
    static func IsInstanceOfValue(): Bool
    static func Create(): Pool
    static func Create(owner: ChildrenMap): Pool
    func Clone(): Pool
    func CopyFrom(rhs: Pool): Unit
    func Size(): Int64
    func Clear(): Unit
    func Find(value: Value): Option<VD>
    func Contains(value: Value): Bool
    func At(value: Value): VD
    func GetAt(index: Int64): (Value, VD)
    func Insert(value: Value, domain: VD): Unit
    func SetRef(value: Value, refValue: Ref): Unit
    func SetBound(value: Value, isTop: Bool): Unit
    func Join(rhs: Pool): Bool
}

// Only integers participate in membership tests. Buckets contain positions in
// insertion order; an unused bucket is -1. Empty and small orders need no buckets.
private struct SlotPositions {
    private var ids: Array<Int64> = []
    private var buckets: Array<Int64> = []

    func Id(i: Int64): Int64 { return ids[i] }

    @OverflowWrapping
    private func Bucket(id: Int64): Int64 {
        let mixed = UInt64(id) * 0x9e3779b97f4a7c15u64
        return Int64((mixed ^ (mixed >> 32u64)) & UInt64(buckets.size - 1))
    }

    func Find(id: Int64, count: Int64): Int64 {
        if (count == 0) { return -1 }
        if (buckets.size == 0) {
            for (i in 0..count) { if (ids[i] == id) { return i } }
            return -1
        }
        var b = Bucket(id)
        while (buckets[b] >= 0) {
            let pos = buckets[b]
            if (ids[pos] == id) { return if (pos < count) { pos } else { -1 } }
            b = (b + 1) & (buckets.size - 1)
        }
        return -1
    }

    private func Index(pos: Int64): Unit {
        var b = Bucket(ids[pos])
        while (buckets[b] >= 0) { b = (b + 1) & (buckets.size - 1) }
        buckets[b] = pos
    }

    private mut func Reindex(count: Int64): Unit {
        var cap = 32
        while (cap < 2 * count) { cap *= 2 }
        buckets = Array<Int64>(cap, repeat: -1)
        for (i in 0..count) { Index(i) }
    }

    mut func Append(id: Int64, pos: Int64): Unit {
        if (pos == ids.size) {
            let next = Array<Int64>(if (pos == 0) { 4 } else { 2 * pos }, repeat: 0)
            ids.copyTo(next, 0, 0, pos)
            ids = next
        }
        ids[pos] = id
        if (pos >= 8) {
            if (2 * (pos + 1) > buckets.size) { Reindex(pos + 1) } else { Index(pos) }
        }
    }

    mut func CopyPrefix(rhs: SlotPositions, count: Int64): Unit {
        ids = Array<Int64>(count + 1, repeat: 0)
        rhs.ids.copyTo(ids, 0, 0, count)
        if (count > 8) { Reindex(count) }
    }
}

// States on the same path share an append-only order and own only the first
// values.size entries. A different insertion at a fork copies the live prefix.
internal class SlotOrder<K> {
    private var positions = SlotPositions()
    private var keys: Array<K> = []
    private var count = 0

    func Key(i: Int64): K { return keys[i] }
    func Id(i: Int64): Int64 { return positions.Id(i) }
    func Find(id: Int64, live: Int64): Int64 { return positions.Find(id, live) }
    func FindAt(id: Int64, i: Int64, live: Int64): Int64 {
        if (i < live && positions.Id(i) == id) { return i }
        return positions.Find(id, live)
    }

    private func Append(id: Int64, key: K): Unit {
        if (count == keys.size) {
            let next = Array<K>(if (count == 0) { 4 } else { 2 * count }, repeat: key)
            keys.copyTo(next, 0, 0, count)
            keys = next
        }
        keys[count] = key
        positions.Append(id, count)
        count++
    }

    func Prefix(n: Int64): SlotOrder<K> {
        let copy = SlotOrder<K>()
        if (n > 0) {
            copy.positions.CopyPrefix(positions, n)
            copy.keys = Array<K>(n + 1, repeat: keys[0])
            keys.copyTo(copy.keys, 0, 0, n)
            copy.count = n
        }
        return copy
    }

    func WithNext(pos: Int64, id: Int64, key: K): SlotOrder<K> {
        if (pos == count) {
            Append(id, key)
            return this
        }
        if (positions.Id(pos) == id) { return this }
        let copy = Prefix(pos)
        copy.Append(id, key)
        return copy
    }
}

public class FullStatePool<VD> <: ValueStatePool<VD, FullStatePool<VD>>
    where VD <: AbstractDomain<VD> & ValueDomainAccess<VD> {
    private let owner: SlotOrder<Value>
    private var order: SlotOrder<Value>
    private var vals: ArrayList<VD>

    public init() { this(SlotOrder<Value>()) }
    private init(owner: SlotOrder<Value>) {
        this.owner = owner
        order = owner
        vals = ArrayList<VD>(0)
    }
    public init(other: FullStatePool<VD>) {
        owner = other.owner
        order = other.order
        vals = ArrayList<VD>(other.Size())
        for (i in 0..other.Size()) { vals.add(other.vals[i].Clone()) }
    }

    public static func IsInstanceOfValue(): Bool { return false }
    public static func Create(): FullStatePool<VD> { return FullStatePool<VD>() }
    public static func Create(owner: ChildrenMap): FullStatePool<VD> { return FullStatePool<VD>(owner.valueSlots) }
    public func Clone(): FullStatePool<VD> { return FullStatePool<VD>(this) }
    public func Size(): Int64 { return vals.size }
    internal func ValueCapacity(): Int64 { return vals.capacity }

    public func Clear(): Unit {
        vals.clear()
        order = owner
    }

    public func Find(value: Value): Option<VD> {
        let i = order.Find(value.nodeId, vals.size)
        return if (i >= 0) { Some(vals[i]) } else { None }
    }
    public func Contains(value: Value): Bool { return order.Find(value.nodeId, vals.size) >= 0 }
    public func At(value: Value): VD {
        return Find(value) ?? throw IllegalStateException("ValueAnalysis state missing value: " + value.GetIdentifier())
    }
    public func GetAt(i: Int64): (Value, VD) { return (order.Key(i), vals[i]) }

    private func Append(value: Value, domain: VD): Unit {
        order = order.WithNext(vals.size, value.nodeId, value)
        vals.add(domain)
    }
    public func Insert(value: Value, domain: VD): Unit {
        if (!Contains(value)) { Append(value, domain.Clone()) }
    }
    public func SetRef(value: Value, refValue: Ref): Unit {
        let i = order.Find(value.nodeId, vals.size)
        if (i >= 0) { vals[i] = VD.Create(refValue) } else { Append(value, VD.Create(refValue)) }
    }
    public func SetBound(value: Value, isTop: Bool): Unit {
        let i = order.Find(value.nodeId, vals.size)
        if (i >= 0) { vals[i].SetSelfToBound(isTop) } else { Append(value, VD.Create(isTop)) }
    }

    public func CopyFrom(rhs: FullStatePool<VD>): Unit {
        if (refEq(this, rhs)) { return }
        let n = rhs.Size()
        if (refEq(order, rhs.order) || vals.isEmpty()) {
            let common = if (vals.size < n) { vals.size } else { n }
            for (i in 0..common) { vals[i].CopyFrom(rhs.vals[i]) }
            if (vals.capacity < n) { vals.reserve(n) }
            for (i in common..n) { vals.add(rhs.vals[i].Clone()) }
            while (vals.size > n) { vals.remove(at: vals.size - 1) }
        } else {
            // Reordering must preserve the mutable domain object for each retained key.
            let next = ArrayList<VD>(n)
            for (i in 0..n) {
                let pos = order.FindAt(rhs.order.Id(i), i, vals.size)
                if (pos >= 0) {
                    vals[pos].CopyFrom(rhs.vals[i])
                    next.add(vals[pos])
                } else {
                    next.add(rhs.vals[i].Clone())
                }
            }
            vals = next
        }
        order = if (refEq(owner, rhs.owner)) { rhs.order } else { rhs.order.Prefix(n) }
    }

    public func Join(rhs: FullStatePool<VD>): Bool {
        var changed = false
        let n = rhs.Size()
        if (refEq(order, rhs.order)) {
            let common = if (vals.size < n) { vals.size } else { n }
            for (i in 0..common) { changed = vals[i].Join(rhs.vals[i]) || changed }
            for (i in common..n) { vals.add(rhs.vals[i].Clone()) }
            return changed || common < n
        }
        for (i in 0..n) {
            let pos = order.FindAt(rhs.order.Id(i), i, vals.size)
            if (pos >= 0) {
                changed = vals[pos].Join(rhs.vals[i]) || changed
            } else {
                Append(rhs.order.Key(i), rhs.vals[i].Clone())
                changed = true
            }
        }
        return changed
    }
}

public class ActiveStateNode {
    public var prev: Option<ActiveStateNode> = None
    public var next: Option<ActiveStateNode> = None
    public let value: Value

    public init(value: Value) {
        this.value = value
    }
}

public class ActiveStatePool<VD> <: ValueStatePool<VD, ActiveStatePool<VD>>
    where VD <: AbstractDomain<VD> & ValueDomainAccess<VD> {
    private static let MAX_STATE_POOL_SIZE: Int64 = 120
    private static let BASE_STATE_POOL_SIZE: Int64 = 80

    private let data: HashMap<Value, VD> = HashMap<Value, VD>()
    private let keys: ArrayList<Value> = ArrayList<Value>()
    private let obj2StateNode: HashMap<Value, ActiveStateNode> = HashMap<Value, ActiveStateNode>()
    private var first: Option<ActiveStateNode> = None
    private var tails: Option<ActiveStateNode> = None
    private let topState: VD = VD.Create(true)
    private let topRefState: VD = VD.Create(Ref.GetTopRefInstance())

    public init() {}

    public init(other: ActiveStatePool<VD>) {
        if (other.first.isNone()) {
            return
        }
        // C++ ActiveStatePool copy ctor (ActiveStatePool.h:187-211) bulk-copies
        // data and obj2StateNode (L193-194), each an implicit reserve. Preallocate
        // keys/obj2StateNode to cut rehash/realloc churn. data is intentionally NOT
        // reserved: it is the only map iterated directly (in Join, below), where a
        // changed bucket layout would alter insertion order into keys -> eviction
        // victims -> emitted bytes. keys is insertion-ordered (capacity-independent);
        // obj2StateNode is never iterated (keyed lookup/remove only).
        let count = other.keys.size
        keys.reserve(count)
        obj2StateNode.reserve(count)
        for (key in other.keys) {
            data[key] = other.data[key].Clone()
            keys.add(key)
            obj2StateNode[key] = ActiveStateNode(key)
        }
        for (key in other.keys) {
            let newNode = obj2StateNode[key]
            let node = other.obj2StateNode[key]
            if (let Some(prevNode) <- node.prev) {
                newNode.prev = Some(obj2StateNode[prevNode.value])
            }
            if (let Some(nextNode) <- node.next) {
                newNode.next = Some(obj2StateNode[nextNode.value])
            }
        }
        if (let Some(firstNode) <- other.first) {
            first = Some(obj2StateNode[firstNode.value])
        }
        if (let Some(tailNode) <- other.tails) {
            tails = Some(obj2StateNode[tailNode.value])
        }
    }

    public static func IsInstanceOfValue(): Bool { return true }

    public static func Create(): ActiveStatePool<VD> {
        return ActiveStatePool<VD>()
    }

    public static func Create(owner: ChildrenMap): ActiveStatePool<VD> { return ActiveStatePool<VD>() }

    public func Clone(): ActiveStatePool<VD> {
        return ActiveStatePool<VD>(this)
    }

    public func CopyFrom(rhs: ActiveStatePool<VD>): Unit {
        Clear()
        if (rhs.first.isNone()) {
            return
        }
        for (key in rhs.keys) {
            data[key] = rhs.data[key].Clone()
            keys.add(key)
            obj2StateNode[key] = ActiveStateNode(key)
        }
        for (key in rhs.keys) {
            let newNode = obj2StateNode[key]
            let node = rhs.obj2StateNode[key]
            if (let Some(prevNode) <- node.prev) {
                newNode.prev = Some(obj2StateNode[prevNode.value])
            }
            if (let Some(nextNode) <- node.next) {
                newNode.next = Some(obj2StateNode[nextNode.value])
            }
        }
        if (let Some(firstNode) <- rhs.first) {
            first = Some(obj2StateNode[firstNode.value])
        }
        if (let Some(tailNode) <- rhs.tails) {
            tails = Some(obj2StateNode[tailNode.value])
        }
    }

    public func Size(): Int64 {
        return data.size
    }

    public func Clear(): Unit {
        first = None
        tails = None
        data.clear()
        keys.clear()
        obj2StateNode.clear()
    }

    public func Find(value: Value): Option<VD> {
        return data.get(value)
    }

    public func Contains(value: Value): Bool {
        return data.contains(value)
    }

    public func At(value: Value): VD {
        if (let Some(domain) <- data.get(value)) {
            return domain
        }
        return GetTopState(value)
    }

    public func GetAt(index: Int64): (Value, VD) {
        let key = keys[index]
        return (key, data[key])
    }

    public func Insert(value: Value, domain: VD): Unit {
        if (data.contains(value)) {
            return
        }
        data[value] = domain.Clone()
        keys.add(value)
        let stateNode = ActiveStateNode(value)
        obj2StateNode[value] = stateNode
        stateNode.next = None
        stateNode.prev = tails
        if (tails.isNone()) {
            CJC_ASSERT(first.isNone())
            tails = Some(stateNode)
            first = Some(stateNode)
        } else {
            tails.getOrThrow().next = Some(stateNode)
            tails = Some(stateNode)
        }
        CheckPoolOverflow()
    }

    public func SetRef(value: Value, refValue: Ref): Unit {
        if (let Some(domain) <- data.get(value)) {
            domain.SetRef(refValue)
        } else {
            Insert(value, VD.Create(refValue))
        }
    }

    public func SetBound(value: Value, isTop: Bool): Unit {
        if (let Some(domain) <- data.get(value)) {
            domain.SetSelfToBound(isTop)
        } else {
            Insert(value, VD.Create(isTop))
        }
    }

    public func Join(other: ActiveStatePool<VD>): Bool {
        // Missing entries are TOP because they may have been evicted; only entries present in both pools keep a
        // precise value after the join (upstream ActiveStatePool.h Join, cangjie_compiler !2357). Entries only
        // present in `other` are not inserted: absence already means TOP here.
        var changed = false
        for ((key, value) in data) {
            if (let Some(incoming) <- other.data.get(key)) {
                changed = value.Join(incoming) || changed
            } else if (value.IsRef()) {
                // AbstractObject keys have no type; keep the REF kind of the existing domain.
                changed = value.Join(VD.Create(Ref.GetTopRefInstance())) || changed
            } else {
                changed = value.Join(VD.Create(true)) || changed
            }
        }
        return changed
    }

    private func CheckPoolOverflow(): Unit {
        if (data.size < MAX_STATE_POOL_SIZE) {
            return
        }
        while (data.size > BASE_STATE_POOL_SIZE) {
            let stateFirst = first.getOrThrow()
            let stateNext = stateFirst.next.getOrThrow()
            stateNext.prev = None
            first = Some(stateNext)
            let value = stateFirst.value
            obj2StateNode.remove(value)
            data.remove(value)
            var keyIndex: Int64 = 0
            while (keyIndex < keys.size) {
                if (keys[keyIndex] == value) {
                    keys.remove(at: keyIndex)
                    break
                }
                keyIndex++
            }
        }
    }

    private func GetTopState(value: Value): VD {
        if (let Some(typeValue) <- value.GetType()) {
            if (typeValue.IsRef()) {
                return topRefState
            }
        }
        return topState
    }
}

public enum RefMapValue {
    | RefTarget(Ref)
    | ObjectTarget(AbstractObject)
}

public class RefMap {
    private let owner: SlotOrder<Ref>
    private var order: SlotOrder<Ref>
    private let values: ArrayList<RefMapValue>

    public init() { this(SlotOrder<Ref>()) }
    internal init(owner: SlotOrder<Ref>) {
        this.owner = owner
        order = owner
        values = ArrayList<RefMapValue>(0)
    }
    public init(other: RefMap) {
        owner = other.owner
        order = other.order
        values = ArrayList<RefMapValue>(other.Size())
        values.add(all: other.values)
    }

    public func Clone(): RefMap { return RefMap(this) }
    public func Size(): Int64 { return values.size }
    internal func ValueCapacity(): Int64 { return values.capacity }

    public func CopyFrom(rhs: RefMap): Unit {
        if (refEq(this, rhs)) { return }
        order = if (refEq(owner, rhs.owner)) { rhs.order } else { rhs.order.Prefix(rhs.Size()) }
        values.clear()
        values.add(all: rhs.values)
    }
    public func Clear(): Unit {
        values.clear()
        order = owner
    }
    public func Find(key: Ref): Option<Int64> {
        let i = order.Find(key.GetIdentity(), values.size)
        return if (i >= 0) { Some(i) } else { None }
    }
    public func Get(key: Ref): Option<RefMapValue> {
        let i = order.Find(key.GetIdentity(), values.size)
        return if (i >= 0) { Some(values[i]) } else { None }
    }
    public func GetAt(i: Int64): (Ref, RefMapValue) { return (order.Key(i), values[i]) }

    public func Set(key: Ref, value: RefMapValue): Unit {
        if (let Some(i) <- FindOrInsert(key, value)) { values[i] = value }
    }
    internal func FindOrInsert(key: Ref, value: RefMapValue): Option<Int64> {
        let id = key.GetIdentity()
        let i = order.Find(id, values.size)
        if (i >= 0) { return Some(i) }
        order = order.WithNext(values.size, id, key)
        values.add(value)
        return None
    }

    internal func JoinEntry(rhs: RefMap, i: Int64): (Option<Int64>, RefMapValue) {
        let value = rhs.values[i]
        if (refEq(order, rhs.order)) {
            if (i < values.size) { return (Some(i), value) }
            values.add(value)
            return (None, value)
        }
        let id = rhs.order.Id(i)
        let pos = order.FindAt(id, i, values.size)
        if (pos >= 0) { return (Some(pos), value) }
        order = order.WithNext(values.size, id, rhs.order.Key(i))
        values.add(value)
        return (None, value)
    }
    public func SetAt(i: Int64, value: RefMapValue): Unit { values[i] = value }
}

private let SMALL_NODE_MAP_LIMIT: Int64 = 16

public class ChildrenMap {
    // ValueAnalysis owns this object and passes it to each Bottom() state. Its
    // global state has a separate owner; copies never adopt another owner's index.
    internal let valueSlots = SlotOrder<Value>()
    internal let refSlots = SlotOrder<Ref>()
    private let keys: ArrayList<Value> = ArrayList<Value>()
    private let values: ArrayList<ArrayList<AbstractObject>> = ArrayList<ArrayList<AbstractObject>>()
    private var slots: Option<HashMap<Int64, Int64>> = None

    public init() {}

    public func Clear(): Unit {
        keys.clear()
        values.clear()
        slots = None
    }

    public func Size(): Int64 {
        return keys.size
    }

    public func Find(key: Value): Option<Int64> {
        if (let Some(map) <- slots) {
            return map.get(key.nodeId)
        }
        var idx: Int64 = 0
        while (idx < keys.size) {
            if (refEq(keys[idx], key)) {
                return idx
            }
            idx++
        }
        return None
    }

    public func Get(key: Value): Option<ArrayList<AbstractObject>> {
        if (let Some(idx) <- Find(key)) {
            return values[idx]
        }
        return None
    }

    public func Set(key: Value, value: ArrayList<AbstractObject>): Unit {
        if (let Some(idx) <- Find(key)) {
            values[idx] = value
            return
        }
        let newIdx = keys.size
        keys.add(key)
        values.add(value)
        if (let Some(map) <- slots) {
            map[key.nodeId] = newIdx
        } else if (keys.size > SMALL_NODE_MAP_LIMIT) {
            let map = HashMap<Int64, Int64>(keys.size * 2)
            var idx: Int64 = 0
            while (idx < keys.size) {
                map[keys[idx].nodeId] = idx
                idx++
            }
            slots = Some(map)
        }
    }
}

public class AllocatedRefMap {
    private let keys: ArrayList<Expression> = ArrayList<Expression>()
    private let values: ArrayList<Ref> = ArrayList<Ref>()
    private var slots: Option<HashMap<Int64, Int64>> = None

    public init() {}

    public func Clear(): Unit {
        keys.clear()
        values.clear()
        slots = None
    }

    public func Find(key: Expression): Option<Ref> {
        if (let Some(map) <- slots) {
            if (let Some(idx) <- map.get(key.nodeId)) {
                return values[idx]
            }
            return None
        }
        var idx: Int64 = 0
        while (idx < keys.size) {
            if (refEq(keys[idx], key)) {
                return values[idx]
            }
            idx++
        }
        return None
    }

    public func Set(key: Expression, value: Ref): Unit {
        if (let Some(map) <- slots) {
            if (let Some(idx) <- map.get(key.nodeId)) {
                values[idx] = value
                return
            }
            let newIdx = keys.size
            keys.add(key)
            values.add(value)
            map[key.nodeId] = newIdx
            return
        }
        var idx: Int64 = 0
        while (idx < keys.size) {
            if (refEq(keys[idx], key)) {
                values[idx] = value
                return
            }
            idx++
        }
        keys.add(key)
        values.add(value)
        if (keys.size > SMALL_NODE_MAP_LIMIT) {
            let map = HashMap<Int64, Int64>(keys.size * 2)
            var fillIdx: Int64 = 0
            while (fillIdx < keys.size) {
                map[keys[fillIdx].nodeId] = fillIdx
                fillIdx++
            }
            slots = Some(map)
        }
    }
}

public class AllocatedObjMap {
    private let keys: ArrayList<Expression> = ArrayList<Expression>()
    private let values: ArrayList<AbstractObject> = ArrayList<AbstractObject>()
    private var slots: Option<HashMap<Int64, Int64>> = None

    public init() {}

    public func Clear(): Unit {
        keys.clear()
        values.clear()
        slots = None
    }

    public func Size(): Int64 {
        return keys.size
    }

    public func Find(key: Expression): Option<AbstractObject> {
        if (let Some(map) <- slots) {
            if (let Some(idx) <- map.get(key.nodeId)) {
                return values[idx]
            }
            return None
        }
        var idx: Int64 = 0
        while (idx < keys.size) {
            if (refEq(keys[idx], key)) {
                return values[idx]
            }
            idx++
        }
        return None
    }

    public func Set(key: Expression, value: AbstractObject): Unit {
        if (let Some(map) <- slots) {
            if (let Some(idx) <- map.get(key.nodeId)) {
                values[idx] = value
                return
            }
            let newIdx = keys.size
            keys.add(key)
            values.add(value)
            map[key.nodeId] = newIdx
            return
        }
        var idx: Int64 = 0
        while (idx < keys.size) {
            if (refEq(keys[idx], key)) {
                values[idx] = value
                return
            }
            idx++
        }
        keys.add(key)
        values.add(value)
        if (keys.size > SMALL_NODE_MAP_LIMIT) {
            let map = HashMap<Int64, Int64>(keys.size * 2)
            var fillIdx: Int64 = 0
            while (fillIdx < keys.size) {
                map[keys[fillIdx].nodeId] = fillIdx
                fillIdx++
            }
            slots = Some(map)
        }
    }
}

public class State<VD, Pool> <: AbstractDomain<State<VD, Pool>> where VD <: AbstractDomain<VD> & ValueDomainAccess<VD>,
    Pool <: ValueStatePool<VD, Pool> {
    public var programState: Pool
    public var refMap: RefMap
    public let childrenMap: ChildrenMap
    public let allocatedRefMap: AllocatedRefMap
    public let allocatedTwoLevelRefMap: Option<AllocatedRefMap>
    public let allocatedObjMap: AllocatedObjMap
    public let refPool: ArrayList<Ref>
    public let absObjPool: ArrayList<AbstractObject>
    private let isGlobalState: Bool

    public init(childrenMap: ChildrenMap, allocatedRefMap: AllocatedRefMap,
        allocatedTwoLevelRefMap: Option<AllocatedRefMap>, allocatedObjMap: AllocatedObjMap,
        refPool: ArrayList<Ref>, absObjPool: ArrayList<AbstractObject>, isGlobalState!: Bool = false) {
        super()
        programState = Pool.Create(childrenMap)
        refMap = RefMap(childrenMap.refSlots)
        this.childrenMap = childrenMap
        this.allocatedRefMap = allocatedRefMap
        this.allocatedTwoLevelRefMap = allocatedTwoLevelRefMap
        this.allocatedObjMap = allocatedObjMap
        this.refPool = refPool
        this.absObjPool = absObjPool
        this.isGlobalState = isGlobalState
    }

    public init(other: State<VD, Pool>) {
        super()
        kind = other.kind
        programState = other.programState.Clone()
        refMap = other.refMap.Clone()
        childrenMap = other.childrenMap
        allocatedRefMap = other.allocatedRefMap
        allocatedTwoLevelRefMap = other.allocatedTwoLevelRefMap
        allocatedObjMap = other.allocatedObjMap
        refPool = other.refPool
        absObjPool = other.absObjPool
        isGlobalState = other.isGlobalState
    }

    public override func Clone(): State<VD, Pool> {
        return State<VD, Pool>(this)
    }

    public func SetReachable(value: Bool): Unit {
        kind = if (value) { ReachableKind.REACHABLE } else { ReachableKind.UNREACHABLE }
    }

    public override func CopyFrom(rhs: State<VD, Pool>): Unit {
        kind = rhs.kind
        if (IsInstanceOfValue<VD, Pool>()) {
            // ActiveStatePool.Join iterates its HashMap directly. Keep the old
            // fresh-clone path so retained bucket capacity cannot change eviction.
            programState = rhs.programState.Clone()
        } else {
            programState.CopyFrom(rhs.programState)
        }
        refMap.CopyFrom(rhs.refMap)
    }

    public override func Join(rhs: State<VD, Pool>): Bool {
        if (rhs.IsBottom()) {
            return false
        }
        if (IsBottom()) {
            CopyFrom(rhs)
            return true
        }
        let changed = programState.Join(rhs.programState)
        return RefMapJoin(rhs) || changed
    }

    public override func ToString(): String {
        if (IsBottom()) {
            return "Unreachable"
        }
        var out = "programState: { "
        var idx: Int64 = 0
        while (idx < programState.Size()) {
            let entry = programState.GetAt(idx)
            out += entry[0].GetIdentifier() + " -> " + entry[1].ToString() + ", "
            idx++
        }
        out += "}\nrefMap: { "
        var refIdx: Int64 = 0
        while (refIdx < refMap.Size()) {
            let entry = refMap.GetAt(refIdx)
            out += entry[0].GetUniqueID() + " -> "
            match (entry[1]) {
                case RefMapValue.RefTarget(refValue) => out += refValue.GetUniqueID()
                case RefMapValue.ObjectTarget(obj) => out += obj.GetIdentifier()
            }
            out += ", "
            refIdx++
        }
        return out + "}"
    }

    public func Update(dest: Value, refValue: Ref): Unit {
        programState.SetRef(dest, refValue)
    }

    public func Update(dest: Value, domain: VD): Unit {
        if (let Some(current) <- programState.Find(dest)) {
            current.CopyFrom(domain)
        } else {
            programState.Insert(dest, domain)
        }
    }

    public func SetToBound(dest: Value, isTop: Bool): Unit {
        programState.SetBound(dest, isTop)
    }

    public func TrySetToTopOrTopRef(dest: Value, isRef: Bool): Unit {
        if (programState.Contains(dest)) {
            return
        }
        InitToTopOrTopRef(dest, isRef)
    }

    public func SetToTopOrTopRef(dest: Value, isRef: Bool): Unit {
        if (isRef) {
            programState.SetRef(dest, Ref.GetTopRefInstance())
        } else {
            programState.SetBound(dest, true)
        }
    }

    // Forget the storage binding shared by address aliases, not the object
    // previously loaded from that storage. Loaded object snapshots keep their
    // own reference and must retain their facts after a field is overwritten.
    public func InvalidateReferenceTarget(address: Value): Unit {
        if (let Some(domain) <- CheckAbstractValueWithTopBottom(address)) {
            if (let Some(refValue) <- domain.GetRef()) {
                if (refValue.IsTopRefInstance()) { return }
                if (let Some(pos) <- refMap.Find(refValue)) {
                    match (refMap.GetAt(pos)[1]) {
                        case RefMapValue.RefTarget(_) =>
                            refMap.SetAt(pos, RefMapValue.RefTarget(Ref.GetTopRefInstance()))
                        case RefMapValue.ObjectTarget(_) =>
                            refMap.SetAt(pos, RefMapValue.ObjectTarget(AbstractObject.GetTopObjInstance()))
                    }
                }
            }
        }
    }

    public func GetAbstractDomain(obj: Value): Option<VD> {
        var absObj: Option<Value> = obj
        if (let Some(ty) <- obj.GetType()) {
            if (ty.IsRef()) {
                absObj = match (CheckAbstractObjectRefBy(obj)) {
                    case Some(realObj) => Some(realObj)
                    case None => None
                }
            }
        }
        if (let Some(value) <- absObj) {
            return CheckAbstractValueWithTopBottom(value)
        }
        return None
    }

    public func CheckAbstractValueWithTopBottom(obj: Value): Option<VD> {
        return programState.Find(obj)
    }

    public func Propagate(src: Value, dest: Value, state!: Option<State<VD, Pool>> = None): Unit {
        let targetState = state ?? this
        targetState.PropagateWithoutChildren(src, dest, targetProgramState: Some(targetState.programState))

        let destChildrenOpt = targetState.childrenMap.Get(dest)
        let srcChildrenOpt = childrenMap.Get(src)
        if (let Some(destChildren) <- destChildrenOpt) {
            if (let Some(srcChildren) <- srcChildrenOpt) {
                CJC_ASSERT(srcChildren.size >= destChildren.size)
                var idx: Int64 = 0
                while (idx < destChildren.size) {
                    targetState.PropagateWithoutChildren(srcChildren[idx], destChildren[idx],
                        targetProgramState: Some(targetState.programState))
                    idx++
                }
            } else {
                targetState.SetNonTopChildrenStateToTop(destChildren)
            }
        } else if (let Some(srcChildren) <- srcChildrenOpt) {
            let setChildState = { child: AbstractObject, index: Int64 =>
                targetState.programState.Insert(child, programState.At(srcChildren[index]))
            }
            targetState.CreateChildren(dest, srcChildren.size, setChildState)
        }
    }

    public func CheckAbstractObjectRefBy(refVal: Value): Option<AbstractObject> {
        if (let Some(domain) <- CheckAbstractValueWithTopBottom(refVal)) {
            CJC_ASSERT(domain.GetKind() == ValueDomainKind.REF)
            if (let Some(refValue) <- domain.GetRef()) {
                if (let Some(target) <- refMap.Get(refValue)) {
                    match (target) {
                        case RefMapValue.ObjectTarget(obj) => return obj
                        case RefMapValue.RefTarget(innerRef) =>
                            if (let Some(innerTarget) <- refMap.Get(innerRef)) {
                                match (innerTarget) {
                                    case RefMapValue.ObjectTarget(obj) => return obj
                                    case RefMapValue.RefTarget(_) => return None
                                }
                            }
                    }
                }
            }
        }
        return None
    }

    public func GetChildren(obj: Value): ArrayList<AbstractObject> {
        if (let Some(children) <- childrenMap.Get(obj)) {
            return children
        }
        if (let Some(domain) <- CheckAbstractValueWithTopBottom(obj)) {
            if (domain.GetKind() == ValueDomainKind.REF) {
                if (let Some(refValue) <- domain.GetRef()) {
                    if (let Some(target) <- refMap.Get(refValue)) {
                        match (target) {
                            case RefMapValue.ObjectTarget(innerObj) => return GetChildren(innerObj)
                            case RefMapValue.RefTarget(_) => return ArrayList<AbstractObject>()
                        }
                    }
                }
            }
        }
        return ArrayList<AbstractObject>()
    }

    public func GetChild(obj: Value, index: Int64): Option<AbstractObject> {
        let children = GetChildren(obj)
        if (index < children.size) {
            return children[index]
        }
        return None
    }

    public func GetReferencedObjAndSetToTop(dest: Value, expr!: Option<Expression> = None): AbstractObject {
        if (let Some(ty) <- dest.GetType()) {
            CJC_ASSERT(ty.IsRef() || ty.IsGeneric())
        }
        let refValue = CreateNewRef(expr: expr)
        Update(dest, refValue)
        let obj = CreateNewObject(GetObjName(absObjPool.size), expr: expr)
        SetToBound(obj, true)
        refMap.Set(refValue, RefMapValue.ObjectTarget(obj))
        return obj
    }

    public func GetTwoLevelRefAndSetToTop(dest: Value, expr: Expression): AbstractObject {
        if (let Some(ty) <- dest.GetType()) {
            CJC_ASSERT(ty.IsRef())
        }
        let refOuter = CreateNewRef(expr: Some(expr))
        Update(dest, refOuter)
        let refInner = CreateNewRef(expr: Some(expr), createTwoLevelRef: true)
        refMap.Set(refOuter, RefMapValue.RefTarget(refInner))
        let obj = CreateNewObject(GetObjName(absObjPool.size), expr: Some(expr))
        refMap.Set(refInner, RefMapValue.ObjectTarget(obj))
        SetToBound(obj, true)
        return obj
    }

    public func CheckValueIsBottom(value: Value): Bool {
        if (let Some(domain) <- CheckAbstractValueWithTopBottom(value)) {
            return domain.GetKind() == ValueDomainKind.BOTTOM
        }
        return false
    }

    public func CheckValueIsTop(value: Value): Bool {
        if (let Some(domain) <- CheckAbstractValueWithTopBottom(value)) {
            return domain.GetKind() == ValueDomainKind.TOP
        }
        return false
    }

    public func CheckValueIsObject(value: Value): Bool {
        if (let Some(domain) <- CheckAbstractValueWithTopBottom(value)) {
            return domain.GetKind() == ValueDomainKind.VAL
        }
        return false
    }

    public func CheckValueIsRef(value: Value): Bool {
        if (let Some(domain) <- CheckAbstractValueWithTopBottom(value)) {
            return domain.GetKind() == ValueDomainKind.REF
        }
        return false
    }

    public func ClearState(): Unit {
        var idx: Int64 = 0
        while (idx < programState.Size()) {
            let entry = programState.GetAt(idx)
            if (entry[1].GetKind() == ValueDomainKind.VAL) {
                programState.SetBound(entry[0], true)
            }
            idx++
        }
    }

    public func CreateNewRef(expr!: Option<Expression> = None, createTwoLevelRef!: Bool = false): Ref {
        let allocateMap = if (createTwoLevelRef) { allocatedTwoLevelRefMap.getOrThrow() } else { allocatedRefMap }
        if (let Some(expression) <- expr) {
            if (let Some(existing) <- allocateMap.Find(expression)) {
                return existing
            }
            let refValue = Ref(GetRefName(refPool.size), isGlobalState)
            refPool.add(refValue)
            allocateMap.Set(expression, refValue)
            return refValue
        }
        let refValue = Ref(GetRefName(refPool.size), isGlobalState)
        refPool.add(refValue)
        return refValue
    }

    public func CreateNewObject(objectName: String, expr!: Option<Expression> = None): AbstractObject {
        let realName = if (isGlobalState) { "s" + objectName } else { objectName }
        if (let Some(expression) <- expr) {
            if (let Some(existing) <- allocatedObjMap.Find(expression)) {
                return existing
            }
            let obj = AbstractObject(realName)
            absObjPool.add(obj)
            allocatedObjMap.Set(expression, obj)
            return obj
        }
        let obj = AbstractObject(realName)
        absObjPool.add(obj)
        return obj
    }

    public func InitToTopOrTopRef(dest: Value, isRef: Bool): Unit {
        CJC_ASSERT(!programState.Contains(dest))
        if (isRef) {
            programState.SetRef(dest, Ref.GetTopRefInstance())
        } else {
            programState.SetBound(dest, true)
        }
    }

    public func PropagateWithoutChildren(src: Value, dest: Value,
        targetProgramState!: Option<Pool> = None): Unit {
        let state = targetProgramState ?? programState
        if (!src.IsParameter() && !src.IsLocalVar()) {
            CJC_ASSERT(src.IsFunc())
            if (!state.Contains(dest)) {
                state.SetBound(dest, true)
            }
            return
        }
        if (IsInstanceOfValue<VD, Pool>() && !state.Contains(src)) {
            return
        }
        if (let Some(current) <- state.Find(dest)) {
            current.CopyFrom(programState.At(src))
        } else {
            state.Insert(dest, programState.At(src))
        }
    }

    public func CreateChildren(obj: Value, childrenNum: Int64,
        setChildState: (AbstractObject, Int64) -> Unit): Unit {
        let objName = obj.GetIdentifier()
        let children = ArrayList<AbstractObject>()
        var idx: Int64 = 0
        while (idx < childrenNum) {
            let child = CreateNewObject(GetObjChildName(objName, idx))
            setChildState(child, idx)
            children.add(child)
            idx++
        }
        if (!children.isEmpty()) {
            childrenMap.Set(obj, children)
        }
    }

    public func SetSelfAndChildrenStateToTop(value: Value): Unit {
        let obj: Option<Value> = if (value.GetType().getOrThrow().IsRef()) {
            match (CheckAbstractObjectRefBy(value)) {
                case Some(realObj) => Some(realObj)
                case None => None
            }
        } else {
            value
        }
        if (let Some(realObj) <- obj) {
            SetToBound(realObj, true)
            SetNonTopChildrenStateToTop(GetChildren(realObj))
        }
    }

    public func SetNonTopChildrenStateToTop(children: ArrayList<AbstractObject>): Unit {
        for (child in children) {
            let domain = match (CheckAbstractValueWithTopBottom(child)) {
                case Some(value) => value
                case None =>
                    if (IsInstanceOfValue<VD, Pool>()) {
                        continue
                    }
                    throw IllegalStateException("ValueAnalysis child state missing")
            }
            if (domain.GetKind() == ValueDomainKind.VAL) {
                programState.SetBound(child, true)
            }
        }
    }

    public func StoreGVChildrenState(src: Value, dest: AbstractObject, globalState: State<VD, Pool>): Unit {
        let srcChildren = childrenMap.Get(src) ?? return
        let destChildren = globalState.GetChildren(dest)
        CJC_ASSERT(srcChildren.size == destChildren.size)
        var idx: Int64 = 0
        while (idx < srcChildren.size) {
            let objState = programState.At(srcChildren[idx])
            if (objState.GetKind() == ValueDomainKind.VAL) {
                globalState.Update(destChildren[idx], objState)
            } else if (objState.GetKind() == ValueDomainKind.REF) {
                if (let Some(srcObj) <- CheckAbstractObjectRefBy(srcChildren[idx])) {
                    let targetObj = globalState.GetReferencedObjAndSetToTop(destChildren[idx])
                    PropagateWithoutChildren(srcObj, targetObj, targetProgramState: Some(globalState.programState))
                }
            }
            idx++
        }
    }

    public func LoadGVChildrenState(src: AbstractObject, dest: LocalVar, globalState: State<VD, Pool>): Unit {
        let objChildren = globalState.childrenMap.Get(src) ?? return
        let setChildState = { child: AbstractObject, index: Int64 =>
            let srcState = globalState.programState.At(objChildren[index])
            programState.Insert(child, srcState)
            if (srcState.GetKind() == ValueDomainKind.REF) {
                if (let Some(refValue) <- srcState.GetRef()) {
                    if (!refValue.IsTopRefInstance() && refMap.Get(refValue).isNone()) {
                        if (let Some(target) <- globalState.refMap.Get(refValue)) {
                            refMap.Set(refValue, target)
                            match (target) {
                                case RefMapValue.ObjectTarget(obj) =>
                                    programState.Insert(obj, globalState.programState.At(obj))
                                case RefMapValue.RefTarget(_) => ()
                            }
                        }
                    }
                }
            }
        }
        if (let Some(destChildren) <- childrenMap.Get(dest)) {
            CJC_ASSERT(objChildren.size == destChildren.size)
            var idx: Int64 = 0
            while (idx < destChildren.size) {
                setChildState(destChildren[idx], idx)
                idx++
            }
        } else {
            CreateChildren(dest, objChildren.size, setChildState)
        }
    }

    private func RefMapJoin(rhs: State<VD, Pool>): Bool {
        var changed = false
        var idx: Int64 = 0
        while (idx < rhs.refMap.Size()) {
            let (pos, value) = refMap.JoinEntry(rhs.refMap, idx)
            if (let Some(lhsIdx) <- pos) {
                changed = JoinRefMapValue(lhsIdx, value, rhs) || changed
            } else {
                changed = true
            }
            idx++
        }
        return changed
    }

    private func JoinRefMapValue(lhsIdx: Int64, rhsValue: RefMapValue, rhs: State<VD, Pool>): Bool {
        let lhsEntry = refMap.GetAt(lhsIdx)
        match (lhsEntry[1]) {
            case RefMapValue.RefTarget(ref1) =>
                if (ref1.IsTopRefInstance()) {
                    return false
                }
                let ref2 = match (rhsValue) {
                    case RefMapValue.RefTarget(value) => value
                    case RefMapValue.ObjectTarget(_) =>
                        throw IllegalStateException("ValueAnalysis ref-map kind mismatch")
                }
                if (ref2.IsTopRefInstance()) {
                    refMap.SetAt(lhsIdx, RefMapValue.RefTarget(Ref.GetTopRefInstance()))
                    return true
                }
                if (!refEq(ref1, ref2)) {
                    if (ref1.IsEquivalent(ref2)) {
                        return false
                    } else if (ref2.CanRepresent(ref1)) {
                        refMap.SetAt(lhsIdx, RefMapValue.RefTarget(ref2))
                        return true
                    } else if (ref1.CanRepresent(ref2)) {
                        return false
                    } else {
                        refMap.SetAt(lhsIdx, RefMapValue.RefTarget(MergeRef(ref1, ref2, rhs.programState, rhs.refMap)))
                        return true
                    }
                }
            case RefMapValue.ObjectTarget(obj1) =>
                let obj2 = match (rhsValue) {
                    case RefMapValue.ObjectTarget(value) => value
                    case RefMapValue.RefTarget(_) =>
                        throw IllegalStateException("ValueAnalysis ref-map kind mismatch")
                }
                if (!IsInstanceOfValue<VD, Pool>()) {
                    CJC_ASSERT(refEq(obj1, obj2))
                }
        }
        return false
    }

    private func MergeRef(lhs: Ref, rhs: Ref, rhsProgramState: Pool, rhsRefMap: RefMap): Ref {
        let lhsObj = GetAbsObject(refMap, lhs)
        let rhsObj = GetAbsObject(rhsRefMap, rhs)
        CJC_ASSERT(lhsObj.isSome() && rhsObj.isSome())
        let newRef = CreateNewRef()
        newRef.AddRoots(lhs, rhs)
        let newObj = CreateNewObject(GetObjName(absObjPool.size))
        let newAbsVal = programState.At(lhsObj.getOrThrow()).Clone()
        newAbsVal.Join(rhsProgramState.At(rhsObj.getOrThrow()))
        programState.Insert(newObj, newAbsVal)
        refMap.Set(newRef, RefMapValue.ObjectTarget(newObj))
        return newRef
    }

    private static func GetAbsObject(refMap: RefMap, refValue: Ref): Option<AbstractObject> {
        if (let Some(target) <- refMap.Get(refValue)) {
            match (target) {
                case RefMapValue.ObjectTarget(obj) => return obj
                case RefMapValue.RefTarget(_) => return None
            }
        }
        return None
    }
}

// C++ State::Update and State::CheckAbstractValue at ValueAnalysis.h:166-179,
// :226-232 preserve the concrete AbstractValue type carried by ValueDomain.
extend<AV, Pool> State<ValueDomain<AV>, Pool> where AV <: HasEqual<AV>,
    Pool <: ValueStatePool<ValueDomain<AV>, Pool> {
    public func Update(dest: Value, absVal: AV): Unit {
        // C++ ValueAnalysis.h:171-178 overwrites an existing abstract value
        // and emplaces only when the destination has not been seen before.
        if (let Some(current) <- programState.Find(dest)) {
            current.CopyFrom(ValueDomain<AV>(absVal))
        } else {
            programState.Insert(dest, ValueDomain<AV>(absVal))
        }
    }

    public func CheckAbstractValue(obj: Value): Option<AV> {
        if (let Some(domain) <- programState.Find(obj)) {
            return domain.CheckAbsVal()
        }
        return None
    }
}
