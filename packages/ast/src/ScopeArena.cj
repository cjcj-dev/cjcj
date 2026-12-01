package cjcj::ast

import std.collection.*
import std.sync.Mutex

public struct ScopeId {
    public let raw: UInt32
    public init(raw: UInt32) { this.raw = raw }
    public static let INVALID = ScopeId(0u32)
    public static let GLOBAL_A = ScopeId(1u32)
    public static let TOPLEVEL = ScopeId(2u32)
}

public struct ScopeSlot {
    public let parentRaw: UInt32
    public let depth: UInt32
    public let flags: UInt16
    public var nameId: StrId
    public var gateNameId: StrId
    public var childCount: UInt32 = 0
    init(parent: ScopeId, depth: UInt32, name: StrId, gate: StrId) {
        parentRaw = parent.raw
        this.depth = depth
        flags = 0
        nameId = name
        gateNameId = gate
    }
}

private struct ScopeSpellings {
    let withoutTail: StrId
    let child: StrId
    init(withoutTail: StrId, child: StrId) { this.withoutTail = withoutTail; this.child = child }
}

// IDs describe spelling relationships within this arena. Symbol ownership and
// prefix iteration stay in the compilation context's existing ordered indexes.
public class ScopeArena {
    private static let instance = ScopeArena()
    public static func Global(): ScopeArena { instance }
    private let mutex = Mutex()
    private let strings = StringInterner.Global()
    private let fullNames = ArrayList<String>()
    private var indexed: Int64 = 1
    private let names = HashMap<String, ScopeId>()
    private let spellings = ArrayList<ScopeSpellings>()
    private let slots = ArrayList<ScopeSlot>()

    public init() {
        spellings.add(ScopeSpellings(StrId.EMPTY, StrId.EMPTY))
        fullNames.add("")
        slots.add(ScopeSlot(ScopeId.INVALID, 0, StrId.EMPTY, StrId.EMPTY))
        Append("A", ScopeId.INVALID, 0)
        Append(TOPLEVEL_SCOPE_NAME, ScopeId.GLOBAL_A, 1)
    }

    private func Append(name: String, parent: ScopeId, depth: UInt32): ScopeId {
        let id = ScopeId(UInt32(slots.size))
        fullNames.add(name)
        spellings.add(ScopeSpellings(StrId.INVALID, StrId.INVALID))
        slots.add(ScopeSlot(parent, depth, StrId.INVALID, StrId.INVALID))
        if (parent.raw != 0) {
            var row = slots[Int64(parent.raw)]
            row.childCount++
            slots[Int64(parent.raw)] = row
        }
        return id
    }

    // The collector already knows both the parent and the new spelling. Defer
    // building the reverse index until a caller actually looks up text.
    public func AppendChild(parent: ScopeId, name: String): ScopeId {
        synchronized(mutex) {
            return Append(name, parent, slots[Int64(parent.raw)].depth + 1)
        }
    }

    // A collector owns its unindexed children and releases them in LIFO order.
    // Scopes published through LookupOrIntern retain their IDs.
    public func PopChild(child: ScopeId): String {
        synchronized(mutex) {
            let i = Int64(child.raw)
            if (i <= Int64(ScopeId.TOPLEVEL.raw) || i < indexed || i != slots.size - 1) {
                throw IllegalStateException("expected the last unindexed child")
            }
            let parent = Int64(slots.remove(at: i).parentRaw)
            fullNames.remove(at: i)
            spellings.remove(at: i)
            var row = slots[parent]
            row.childCount--
            slots[parent] = row
            return fullNames[parent]
        }
    }

    public func LookupOrIntern(scopeName: String): ScopeId {
        mutex.lock()
        try {
            while (indexed < fullNames.size) {
                names[fullNames[indexed]] = ScopeId(UInt32(indexed))
                indexed++
            }
            if (let Some(id) <- names.get(scopeName)) { return id }
            let missing = ArrayList<String>()
            var name = scopeName
            var parent = ScopeId.TOPLEVEL
            while (true) {
                missing.add(name)
                if (let Some(i) <- name.lastIndexOf(b'0')) {
                    name = name[0..i]
                    if (let Some(existing) <- names.get(name)) { parent = existing; break }
                } else { break }
            }
            var depth = slots[Int64(parent.raw)].depth
            for (i in 0..missing.size) {
                depth++
                parent = Append(missing[missing.size - 1 - i], parent, depth)
                names[fullNames[indexed]] = parent; indexed++
            }
            return parent
        } finally { mutex.unlock() }
    }

    private func Row(id: ScopeId): ScopeSlot {
        mutex.lock()
        try { return slots[Int64(id.raw)] } finally { mutex.unlock() }
    }
    public func Parent(id: ScopeId): ScopeId { ScopeId(Row(id).parentRaw) }
    public func Depth(id: ScopeId): UInt32 { Row(id).depth }
    public func ScopeName(id: ScopeId): String {
        synchronized(mutex) { return fullNames[Int64(id.raw)] }
    }
    // Only explicit spelling queries need interned data. The Sema stack reads
    // the stored name directly and never enters the process-wide string pool.
    private func Resolve(id: ScopeId): ScopeSlot {
        synchronized(mutex) {
            let index = Int64(id.raw)
            var row = slots[index]
            if (row.nameId.raw != StrId.INVALID.raw) { return row }
            let name = fullNames[index]
            let full = strings.Intern(name)
            let lastTail = name.lastIndexOf(b'_')
            let tail = if (let Some(i) <- lastTail) { name[0..i] } else { name }
            let child = if (let Some(i) <- name.indexOf(b'_')) {
                strings.Intern(name[0..i] + SCOPE_NAME_SPLIT + name[i + 1..])
            } else { full }
            let gate = if (let Some(i) <- tail.lastIndexOf(b'0')) {
                strings.Intern(tail[0..i] + CHILD_SCOPE_SEPARATOR + tail[i + 1..])
            } else { StrId.EMPTY }
            row.nameId = full
            row.gateNameId = gate
            spellings[index] = ScopeSpellings(if (lastTail.isSome()) { strings.Intern(tail) } else { full }, child)
            slots[index] = row
            return row
        }
    }
    private func Spellings(id: ScopeId): ScopeSpellings {
        Resolve(id)
        synchronized(mutex) { return spellings[Int64(id.raw)] }
    }
    public func NameId(id: ScopeId): StrId { Resolve(id).nameId }
    public func GateNameId(id: ScopeId): StrId { Resolve(id).gateNameId }
    public func GateName(id: ScopeId): String { strings.Materialize(GateNameId(id)) }
    public func WithoutTail(id: ScopeId): String { strings.Materialize(Spellings(id).withoutTail) }
    public func ChildScopeName(id: ScopeId): String { strings.Materialize(Spellings(id).child) }
    public func IsAncestor(ancestor: ScopeId, scope: ScopeId): Bool {
        var current = scope
        while (current.raw != 0) {
            if (current.raw == ancestor.raw) { return true }
            current = Parent(current)
        }
        return false
    }
}
