package cjcj::ast

import std.collection.*
import std.sync.{AtomicReference, AtomicUInt32, AtomicUInt64}
import std.sort.*

public struct SymbolId <: Hashable & Equatable<SymbolId> {
    public static let INVALID = SymbolId(0)
    private static let last = AtomicUInt32(0)
    public let raw: UInt32

    internal init(raw: UInt32) { this.raw = raw }

    internal static func Allocate(): SymbolId {
        var old = last.load()
        while (old != UInt32.Max) {
            if (last.compareAndSwap(old, old + 1)) { return SymbolId(old + 1) }
            old = last.load()
        }
        throw IllegalStateException("SymbolId space exhausted")
    }

    public operator func ==(other: SymbolId): Bool { raw == other.raw }
    public operator func !=(other: SymbolId): Bool { raw != other.raw }
    public func hashCode(): Int64 { Int64(raw) }
}

private class SymbolSortKeyWords {
    let bits: Array<AtomicUInt64>

    init(old: Array<AtomicUInt64>, size: Int64) {
        bits = Array<AtomicUInt64>(size, { i => if (i < old.size) { old[i] } else { AtomicUInt64(0) } })
    }
}

// A stripe shares one atomic publication word per 64 symbols. Readers only
// access the inline key after observing its bit. Growing the directory keeps
// existing words so readers holding an older directory see the same bits.
internal class SymbolSortKeyPublication {
    private let words = AtomicReference<SymbolSortKeyWords>(SymbolSortKeyWords([], 0))

    func Contains(slot: Int64): Bool {
        let bits = words.load().bits
        let word = slot >> 6
        return word < bits.size && (bits[word].load() & (1u64 << (slot & 63))) != 0
    }

    // The caller holds the stripe mutex.
    func Publish(slot: Int64): Unit {
        let word = slot >> 6
        var bits = words.load().bits
        if (word >= bits.size) {
            let grown = SymbolSortKeyWords(bits, max(word + 1, bits.size * 2))
            words.store(grown)
            bits = grown.bits
        }
        let _ = bits[word].fetchOr(1u64 << (slot & 63))
    }
}

// The high half is the immutable Ptr key and the low half is the identity
// within one InvertedIndex. Inverting the local ID puts later registrations
// first for equal Ptr keys while keeping each symbol distinct.
internal class SymbolIdSet {
    private let items: ArrayList<UInt64>

    init(capacity!: Int64 = 0) {
        items = ArrayList<UInt64>(capacity)
    }

    static func Key(symbol: Symbol, id: UInt32): UInt64 {
        return (UInt64(symbol.GetPtrSortKey()) << 32) | UInt64(0xFFFFFFFFu32 - id)
    }

    prop size: Int64 { get() { items.size } }
    func IsEmpty(): Bool { items.isEmpty() }
    func IdAt(i: Int64): UInt32 { 0xFFFFFFFFu32 - UInt32(items[i] & 0xFFFFFFFFu64) }

    private func LowerBound(key: UInt64): Int64 {
        var low: Int64 = 0
        var high = items.size
        while (low < high) {
            let mid = low + (high - low) / 2
            if (items[mid] < key) { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func Add(key: UInt64): Unit {
        if (items.isEmpty() || items[items.size - 1] < key) {
            items.add(key)
            return
        }
        let pos = LowerBound(key)
        if (items[pos] != key) { items.add(key, at: pos) }
    }

    func Remove(key: UInt64): Unit {
        let pos = LowerBound(key)
        if (pos < size && items[pos] == key) { items.remove(at: pos) }
    }

    func Copy(): SymbolIdSet {
        let out = SymbolIdSet(capacity: size)
        out.items.add(all: items)
        return out
    }

    func Take(count: Int64): SymbolIdSet {
        let out = SymbolIdSet(capacity: count)
        for (i in 0..count) { out.items.add(items[i]) }
        return out
    }

    func AppendTo(out: ArrayList<UInt64>): Unit {
        out.add(all: items)
    }

    static func FromKeys(keys: ArrayList<UInt64>): SymbolIdSet {
        sort(keys)
        let out = SymbolIdSet(capacity: keys.size)
        for (key in keys) {
            if (out.items.isEmpty() || out.items[out.size - 1] != key) { out.items.add(key) }
        }
        return out
    }

    func Union(right: SymbolIdSet): SymbolIdSet {
        if (IsEmpty()) { return right }
        if (right.IsEmpty()) { return this }
        return Merge(right, keepLeft: true, keepShared: true, keepRight: true, capacity: size + right.size)
    }

    func Intersection(right: SymbolIdSet): SymbolIdSet {
        if (size * 16 < right.size) { return Select(right, true) }
        if (right.size * 16 < size) { return right.Select(this, true) }
        return Merge(right, keepLeft: false, keepShared: true, keepRight: false, capacity: min(size, right.size))
    }

    func Difference(right: SymbolIdSet): SymbolIdSet {
        if (size * 16 < right.size) { return Select(right, false) }
        return Merge(right, keepLeft: true, keepShared: false, keepRight: false, capacity: size)
    }

    private func Select(right: SymbolIdSet, shared: Bool): SymbolIdSet {
        let out = SymbolIdSet(capacity: size)
        for (key in items) {
            let pos = right.LowerBound(key)
            let found = pos < right.size && right.items[pos] == key
            if (found == shared) { out.items.add(key) }
        }
        return out
    }

    private func Merge(right: SymbolIdSet, keepLeft!: Bool, keepShared!: Bool, keepRight!: Bool,
        capacity!: Int64): SymbolIdSet {
        let out = SymbolIdSet(capacity: capacity)
        var i: Int64 = 0
        var j: Int64 = 0
        while (i < size && j < right.size) {
            let leftKey = items[i]
            let rightKey = right.items[j]
            if (leftKey < rightKey) {
                if (keepLeft) { out.items.add(leftKey) }
                i++
            } else if (rightKey < leftKey) {
                if (keepRight) { out.items.add(rightKey) }
                j++
            } else {
                if (keepShared) { out.items.add(leftKey) }
                i++
                j++
            }
        }
        if (keepLeft) {
            for (k in i..size) { out.items.add(items[k]) }
        }
        if (keepRight) {
            for (k in j..right.size) { out.items.add(right.items[k]) }
        }
        return out
    }
}

public struct SymbolSlot {
    public let symbolId: UInt32
    public var parentSymbolId: UInt32 = 0
    public var hash64: UInt64
    public var fieldID: UInt32
    public var scopeLevel: UInt32
    public var astKindRaw: UInt16
    public var flags: UInt16 = 0
    public var childHead: UInt32 = 0
    public var childCount: UInt32 = 0
    public var postingHead: UInt32 = 0
    public var postingCount: UInt32 = 0

    internal init(sym: Symbol) {
        symbolId = sym.symbolId.raw
        hash64 = sym.hashID.hash64
        fieldID = sym.hashID.fieldID
        scopeLevel = sym.scopeLevel
        astKindRaw = UInt16(ASTKindIndex(sym.astKind))
    }
}

// Each head points at the newest edge. Reading backwards into the result
// preserves insertion order even when additions to several owners interleave.
private struct SymbolEdge {
    let value: UInt32
    let previous: UInt32

    init(value: UInt32, previous: UInt32) {
        this.value = value
        this.previous = previous
    }
}

// A context builds the index before publishing it to read-only workers.
// The arena retains only IDs and scalar metadata, never the Symbol adapters.
public class SymbolArena {
    private let rows = ArrayList<SymbolSlot>(0)
    private let indices = HashMap<UInt32, Int64>()
    private let edges = ArrayList<SymbolEdge>(0)

    // Publish the adapter's current metadata. Its public HashID is a mutable
    // value field (including in-place writes to fieldID). Re-indexing refreshes
    // that value while keeping the same row, child edges and candidate postings.
    public func AddSymbol(sym: Symbol): SymbolId {
        let key = sym.symbolId.raw
        if (let Some(i) <- indices.get(key)) {
            var slot = rows[i]
            slot.hash64 = sym.hashID.hash64
            slot.fieldID = sym.hashID.fieldID
            slot.scopeLevel = sym.scopeLevel
            slot.astKindRaw = UInt16(ASTKindIndex(sym.astKind))
            rows[i] = slot
        } else {
            let i = rows.size
            rows.add(SymbolSlot(sym))
            indices[key] = i
        }
        return sym.symbolId
    }

    public func Contains(id: SymbolId): Bool { indices.contains(id.raw) }

    public func Slot(id: SymbolId): SymbolSlot { rows[indices[id.raw]] }

    private func Append(id: SymbolId, previous: UInt32): UInt32 {
        if (edges.size == Int64(UInt32.Max)) { throw IllegalStateException("SymbolArena edge space exhausted") }
        edges.add(SymbolEdge(id.raw, previous))
        return UInt32(edges.size)
    }

    public func AddChild(parent: SymbolId, child: SymbolId): Unit {
        let row = indices[parent.raw]
        let childRow = indices[child.raw]
        var slot = rows[row]
        slot.childHead = Append(child, slot.childHead)
        slot.childCount++
        rows[row] = slot
        var childSlot = rows[childRow]
        childSlot.parentSymbolId = parent.raw
        rows[childRow] = childSlot
    }

    public func AddPosting(owner: SymbolId, candidate: SymbolId): Unit {
        let row = indices[owner.raw]
        if (!Contains(candidate)) { throw IllegalArgumentException("unregistered posting") }
        var slot = rows[row]
        slot.postingHead = Append(candidate, slot.postingHead)
        slot.postingCount++
        rows[row] = slot
    }

    private func Read(head: UInt32, count: UInt32): Array<SymbolId> {
        let ids = Array<SymbolId>(Int64(count), repeat: SymbolId.INVALID)
        var index = ids.size
        var link = head
        while (link != 0) {
            let edge = edges[Int64(link) - 1]
            index--
            ids[index] = SymbolId(edge.value)
            link = edge.previous
        }
        return ids
    }

    public func ChildrenOf(id: SymbolId): Array<SymbolId> {
        let slot = Slot(id)
        return Read(slot.childHead, slot.childCount)
    }

    public func PostingsOf(id: SymbolId): Array<SymbolId> {
        let slot = Slot(id)
        return Read(slot.postingHead, slot.postingCount)
    }

    public func SnapshotView(): SymbolSnapshot { SymbolSnapshot(this) }
}

public class SymbolSnapshot {
    private let base: SymbolArena
    private let deleted = HashSet<UInt32>()

    internal init(base: SymbolArena) { this.base = base }

    public func Contains(id: SymbolId): Bool { base.Contains(id) && !deleted.contains(id.raw) }
    public func Delete(id: SymbolId): Bool { base.Contains(id) && deleted.add(id.raw) }

    private func Visible(ids: Array<SymbolId>): Array<SymbolId> {
        return ids.filter { id => !deleted.contains(id.raw) }
    }

    public func ChildrenOf(id: SymbolId): Array<SymbolId> {
        return if (Contains(id)) { Visible(base.ChildrenOf(id)) } else { [] }
    }

    public func PostingsOf(id: SymbolId): Array<SymbolId> {
        return if (Contains(id)) { Visible(base.PostingsOf(id)) } else { [] }
    }
}
