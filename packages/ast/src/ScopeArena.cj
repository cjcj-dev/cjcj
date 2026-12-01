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
    public let depth: UInt16
    public let flags: UInt16
    public let nameId: StrId
    public let gateNameId: StrId
    public var childCount: UInt32 = 0
    init(parent: ScopeId, depth: UInt16, name: StrId, gate: StrId) {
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
    private let names = HashMap<String, ScopeId>()
    private let slots = ArrayList<ScopeSlot>()
    private let spellings = ArrayList<ScopeSpellings>()

    public init() {
        slots.add(ScopeSlot(ScopeId.INVALID, 0, StrId.EMPTY, StrId.EMPTY))
        spellings.add(ScopeSpellings(StrId.EMPTY, StrId.EMPTY))
        Add("A", ScopeId.INVALID, 0)
        Add(TOPLEVEL_SCOPE_NAME, ScopeId.GLOBAL_A, 1)
    }

    private func Add(name: String, parent: ScopeId, depth: UInt16): ScopeId {
        let id = ScopeId(UInt32(slots.size))
        let full = strings.Intern(name)
        let lastTail = name.lastIndexOf(b'_')
        let tail = if (let Some(i) <- lastTail) { name[0..i] } else { name }
        let child = if (let Some(i) <- name.indexOf(b'_')) {
            strings.Intern(name[0..i] + SCOPE_NAME_SPLIT + name[i + 1..])
        } else { full }
        let gate = if (let Some(i) <- tail.lastIndexOf(b'0')) {
            strings.Intern(tail[0..i] + CHILD_SCOPE_SEPARATOR + tail[i + 1..])
        } else { StrId.EMPTY }
        slots.add(ScopeSlot(parent, depth, full, gate))
        spellings.add(ScopeSpellings(if (lastTail.isSome()) { strings.Intern(tail) } else { full }, child))
        names[strings.Materialize(full)] = id
        if (parent.raw != 0) {
            var row = slots[Int64(parent.raw)]
            row.childCount++
            slots[Int64(parent.raw)] = row
        }
        return id
    }

    public func LookupOrIntern(scopeName: String): ScopeId {
        mutex.lock()
        try {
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
            var depth = UInt64(slots[Int64(parent.raw)].depth)
            if (depth + UInt64(missing.size) > UInt64(UInt16.Max)) {
                throw IllegalStateException("scope depth exceeds UInt16")
            }
            for (i in 0..missing.size) {
                depth++
                parent = Add(missing[missing.size - 1 - i], parent, UInt16(depth))
            }
            return parent
        } finally { mutex.unlock() }
    }

    private func Row(id: ScopeId): ScopeSlot {
        mutex.lock()
        try { return slots[Int64(id.raw)] } finally { mutex.unlock() }
    }
    private func Spellings(id: ScopeId): ScopeSpellings {
        mutex.lock()
        try { return spellings[Int64(id.raw)] } finally { mutex.unlock() }
    }
    public func Parent(id: ScopeId): ScopeId { ScopeId(Row(id).parentRaw) }
    public func Depth(id: ScopeId): UInt16 { Row(id).depth }
    public func NameId(id: ScopeId): StrId { Row(id).nameId }
    public func GateNameId(id: ScopeId): StrId { Row(id).gateNameId }
    public func ScopeName(id: ScopeId): String { strings.Materialize(NameId(id)) }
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
