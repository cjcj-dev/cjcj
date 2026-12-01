package cjcj::ast

import std.collection.*
import std.sync.AtomicUInt32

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
