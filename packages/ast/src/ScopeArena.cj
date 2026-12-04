package cjcj::ast

import std.collection.*
import std.sync.{AtomicOptionReference, AtomicReference, Mutex}

public struct ScopeId {
    public let raw: UInt32
    public init(raw: UInt32) { this.raw = raw }
    public static let INVALID = ScopeId(0u32)
    public static let GLOBAL_A = ScopeId(1u32)
    public static let TOPLEVEL = ScopeId(2u32)
}

// Retained as a public layout type verified by StrScopeArenaTest.RuntimeLayout.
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

private class ScopeSpellingsData {
    let nameId: StrId
    let gateNameId: StrId
    let withoutTail: StrId
    let child: StrId

    init(nameId: StrId, gateNameId: StrId, withoutTail: StrId, child: StrId) {
        this.nameId = nameId
        this.gateNameId = gateNameId
        this.withoutTail = withoutTail
        this.child = child
    }
}

private class ScopeEntry {
    let parentRaw: UInt32
    let depth: UInt32
    let fullName: String
    let spellings: AtomicOptionReference<ScopeSpellingsData>

    init(parentRaw: UInt32, depth: UInt32, fullName: String,
        initialSpellings!: Option<ScopeSpellingsData> = None) {
        this.parentRaw = parentRaw
        this.depth = depth
        this.fullName = fullName
        this.spellings = AtomicOptionReference<ScopeSpellingsData>(initialSpellings)
    }
}

private let SCOPE_BLOCK_SIZE: Int64 = 128

private class ScopeBlock {
    let entries = Array<AtomicOptionReference<ScopeEntry>>(SCOPE_BLOCK_SIZE,
        { _ => AtomicOptionReference<ScopeEntry>(None) })
}

private class ScopeDirectory {
    let blocks: Array<ScopeBlock>
    init() { blocks = [ScopeBlock()] }
    init(old: Array<ScopeBlock>) {
        blocks = Array<ScopeBlock>(old.size * 2, { i => if (i < old.size) { old[i] } else { ScopeBlock() } })
    }
}

// IDs describe spelling relationships within this arena. Symbol ownership and
// prefix iteration stay in the compilation context's existing ordered indexes.
// Slot indices grow monotonically and are never reused after PopChild; each
// slot publishes an immutable ScopeEntry via AtomicOptionReference so all read
// queries are lock-free and race-free even alongside concurrent writers.
public class ScopeArena {
    private static let instance = ScopeArena()
    public static func Global(): ScopeArena { instance }
    private let mutex = Mutex()
    private let strings = StringInterner.Global()
    private let directory = AtomicReference<ScopeDirectory>(ScopeDirectory())
    private var nextIndex: Int64 = 0
    private let unindexedStack = ArrayList<UInt32>()
    private let names = HashMap<String, ScopeId>()

    public init() {
        let _ = Append("", ScopeId.INVALID, 0,
            initialSpellings: Some(ScopeSpellingsData(StrId.EMPTY, StrId.EMPTY, StrId.EMPTY, StrId.EMPTY)))
        let globalA = Append("A", ScopeId.INVALID, 0)
        names["A"] = globalA
        let toplevel = Append(TOPLEVEL_SCOPE_NAME, ScopeId.GLOBAL_A, 1)
        names[TOPLEVEL_SCOPE_NAME] = toplevel
    }

    private func Entry(id: ScopeId): ScopeEntry {
        let index = Int64(id.raw)
        let dir = directory.load()
        return dir.blocks[index / SCOPE_BLOCK_SIZE].entries[index % SCOPE_BLOCK_SIZE].load().getOrThrow()
    }

    private func EnsureBlock(index: Int64): (ScopeBlock, Int64) {
        var dir = directory.load()
        let blockIdx = index / SCOPE_BLOCK_SIZE
        while (blockIdx >= dir.blocks.size) {
            dir = ScopeDirectory(dir.blocks)
            directory.store(dir)
        }
        return (dir.blocks[blockIdx], index % SCOPE_BLOCK_SIZE)
    }

    // Caller holds mutex (or is inside init).
    private func Append(name: String, parent: ScopeId, depth: UInt32,
        initialSpellings!: Option<ScopeSpellingsData> = None): ScopeId {
        let index = nextIndex
        nextIndex++
        let id = ScopeId(UInt32(index))
        let (block, offset) = EnsureBlock(index)
        let entry = ScopeEntry(parent.raw, depth, name, initialSpellings: initialSpellings)
        block.entries[offset].store(Some(entry))
        return id
    }

    // The collector already knows both the parent and the new spelling. Defer
    // building the reverse index until a caller actually looks up text.
    public func AppendChild(parent: ScopeId, name: String): ScopeId {
        synchronized(mutex) {
            let parentEntry = Entry(parent)
            let id = Append(name, parent, parentEntry.depth + 1)
            unindexedStack.add(id.raw)
            return id
        }
    }

    // A collector owns its unindexed children and releases them in LIFO order.
    // Scopes published through LookupOrIntern retain their IDs. Popped slot
    // indices are never reused so concurrent readers holding an ID stay safe.
    public func PopChild(child: ScopeId): String {
        synchronized(mutex) {
            if (child.raw <= ScopeId.TOPLEVEL.raw || unindexedStack.isEmpty() ||
                unindexedStack[unindexedStack.size - 1] != child.raw) {
                throw IllegalStateException("expected the last unindexed child")
            }
            let _ = unindexedStack.remove(at: unindexedStack.size - 1)
            let entry = Entry(child)
            return Entry(ScopeId(entry.parentRaw)).fullName
        }
    }

    public func LookupOrIntern(scopeName: String): ScopeId {
        mutex.lock()
        try {
            if (!unindexedStack.isEmpty()) {
                for (raw in unindexedStack) {
                    let id = ScopeId(raw)
                    names[Entry(id).fullName] = id
                }
                unindexedStack.clear()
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
            var depth = Entry(parent).depth
            for (i in 0..missing.size) {
                depth++
                let segName = missing[missing.size - 1 - i]
                parent = Append(segName, parent, depth)
                names[segName] = parent
            }
            return parent
        } finally { mutex.unlock() }
    }

    public func Parent(id: ScopeId): ScopeId { ScopeId(Entry(id).parentRaw) }
    public func Depth(id: ScopeId): UInt32 { Entry(id).depth }
    public func ScopeName(id: ScopeId): String { Entry(id).fullName }

    // Only explicit spelling queries need interned data. The Sema stack reads
    // the stored name directly and never enters the process-wide string pool.
    private func ResolveSpellings(id: ScopeId): ScopeSpellingsData {
        let entry = Entry(id)
        if (let Some(data) <- entry.spellings.load()) { return data }
        synchronized(mutex) {
            if (let Some(data) <- entry.spellings.load()) { return data }
            let name = entry.fullName
            let full = strings.Intern(name)
            let lastTail = name.lastIndexOf(b'_')
            let tail = if (let Some(i) <- lastTail) { name[0..i] } else { name }
            let child = if (let Some(i) <- name.indexOf(b'_')) {
                strings.Intern(name[0..i] + SCOPE_NAME_SPLIT + name[i + 1..])
            } else { full }
            let gate = if (let Some(i) <- tail.lastIndexOf(b'0')) {
                strings.Intern(tail[0..i] + CHILD_SCOPE_SEPARATOR + tail[i + 1..])
            } else { StrId.EMPTY }
            let withoutTail = if (lastTail.isSome()) { strings.Intern(tail) } else { full }
            let data = ScopeSpellingsData(full, gate, withoutTail, child)
            entry.spellings.store(Some(data))
            return data
        }
    }

    public func NameId(id: ScopeId): StrId { ResolveSpellings(id).nameId }
    public func GateNameId(id: ScopeId): StrId { ResolveSpellings(id).gateNameId }
    public func GateName(id: ScopeId): String { strings.Materialize(GateNameId(id)) }
    public func WithoutTail(id: ScopeId): String { strings.Materialize(ResolveSpellings(id).withoutTail) }
    public func ChildScopeName(id: ScopeId): String { strings.Materialize(ResolveSpellings(id).child) }
    public func IsAncestor(ancestor: ScopeId, scope: ScopeId): Bool {
        var current = scope
        while (current.raw != 0) {
            if (current.raw == ancestor.raw) { return true }
            current = Parent(current)
        }
        return false
    }
}
