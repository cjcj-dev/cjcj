package cjcj::ast

import std.collection.*
import std.sync.{AtomicBool, AtomicInt64, AtomicReference, Mutex}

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

private let SCOPE_BLOCK_SIZE: Int64 = 128

private class ScopeBlock {
    let fullNames = Array<String>(SCOPE_BLOCK_SIZE, repeat: "")
    let spellings = Array<ScopeSpellings>(SCOPE_BLOCK_SIZE, repeat: ScopeSpellings(StrId.EMPTY, StrId.EMPTY))
    let slots = Array<ScopeSlot>(SCOPE_BLOCK_SIZE, repeat: ScopeSlot(ScopeId.INVALID, 0, StrId.EMPTY, StrId.EMPTY))
    let resolved = Array<AtomicBool>(SCOPE_BLOCK_SIZE, { _ => AtomicBool(false) })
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
// Fixed-size blocks published through an atomic directory keep all read queries
// completely lock-free while writers remain serialized under mutex.
public class ScopeArena {
    private static let instance = ScopeArena()
    public static func Global(): ScopeArena { instance }
    private let mutex = Mutex()
    private let strings = StringInterner.Global()
    private let directory = AtomicReference<ScopeDirectory>(ScopeDirectory())
    private let published = AtomicInt64(0)
    private var indexed: Int64 = 1
    private let names = HashMap<String, ScopeId>()

    public init() {
        let dir = directory.load()
        let block0 = dir.blocks[0]
        block0.fullNames[0] = ""
        block0.spellings[0] = ScopeSpellings(StrId.EMPTY, StrId.EMPTY)
        block0.slots[0] = ScopeSlot(ScopeId.INVALID, 0, StrId.EMPTY, StrId.EMPTY)
        block0.resolved[0].store(true)
        published.store(1)
        Append("A", ScopeId.INVALID, 0)
        Append(TOPLEVEL_SCOPE_NAME, ScopeId.GLOBAL_A, 1)
    }

    private func BlockAndOffset(index: Int64): (ScopeBlock, Int64) {
        let dir = directory.load()
        return (dir.blocks[index / SCOPE_BLOCK_SIZE], index % SCOPE_BLOCK_SIZE)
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

    private func Append(name: String, parent: ScopeId, depth: UInt32): ScopeId {
        let index = published.load()
        let id = ScopeId(UInt32(index))
        let (block, offset) = EnsureBlock(index)
        block.fullNames[offset] = name
        block.spellings[offset] = ScopeSpellings(StrId.INVALID, StrId.INVALID)
        block.slots[offset] = ScopeSlot(parent, depth, StrId.INVALID, StrId.INVALID)
        block.resolved[offset].store(false)
        if (parent.raw != 0) {
            let (pBlock, pOffset) = BlockAndOffset(Int64(parent.raw))
            var row = pBlock.slots[pOffset]
            row.childCount++
            pBlock.slots[pOffset] = row
        }
        published.store(index + 1)
        return id
    }

    // The collector already knows both the parent and the new spelling. Defer
    // building the reverse index until a caller actually looks up text.
    public func AppendChild(parent: ScopeId, name: String): ScopeId {
        synchronized(mutex) {
            let (pBlock, pOffset) = BlockAndOffset(Int64(parent.raw))
            return Append(name, parent, pBlock.slots[pOffset].depth + 1)
        }
    }

    // A collector owns its unindexed children and releases them in LIFO order.
    // Scopes published through LookupOrIntern retain their IDs.
    public func PopChild(child: ScopeId): String {
        synchronized(mutex) {
            let i = Int64(child.raw)
            let count = published.load()
            if (i <= Int64(ScopeId.TOPLEVEL.raw) || i < indexed || i != count - 1) {
                throw IllegalStateException("expected the last unindexed child")
            }
            let (block, offset) = BlockAndOffset(i)
            let parent = Int64(block.slots[offset].parentRaw)
            block.resolved[offset].store(false)
            published.store(i)
            let (pBlock, pOffset) = BlockAndOffset(parent)
            var row = pBlock.slots[pOffset]
            row.childCount--
            pBlock.slots[pOffset] = row
            return pBlock.fullNames[pOffset]
        }
    }

    public func LookupOrIntern(scopeName: String): ScopeId {
        mutex.lock()
        try {
            let count = published.load()
            while (indexed < count) {
                let (block, offset) = BlockAndOffset(indexed)
                names[block.fullNames[offset]] = ScopeId(UInt32(indexed))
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
            let (pBlock, pOffset) = BlockAndOffset(Int64(parent.raw))
            var depth = pBlock.slots[pOffset].depth
            for (i in 0..missing.size) {
                depth++
                parent = Append(missing[missing.size - 1 - i], parent, depth)
                let (newBlock, newOffset) = BlockAndOffset(indexed)
                names[newBlock.fullNames[newOffset]] = parent
                indexed++
            }
            return parent
        } finally { mutex.unlock() }
    }

    private func Row(id: ScopeId): ScopeSlot {
        let (block, offset) = BlockAndOffset(Int64(id.raw))
        return block.slots[offset]
    }
    public func Parent(id: ScopeId): ScopeId { ScopeId(Row(id).parentRaw) }
    public func Depth(id: ScopeId): UInt32 { Row(id).depth }
    public func ScopeName(id: ScopeId): String {
        let (block, offset) = BlockAndOffset(Int64(id.raw))
        return block.fullNames[offset]
    }
    // Only explicit spelling queries need interned data. The Sema stack reads
    // the stored name directly and never enters the process-wide string pool.
    private func Resolve(id: ScopeId): ScopeSlot {
        let index = Int64(id.raw)
        let (block, offset) = BlockAndOffset(index)
        if (block.resolved[offset].load()) { return block.slots[offset] }
        synchronized(mutex) {
            if (block.resolved[offset].load()) { return block.slots[offset] }
            var row = block.slots[offset]
            let name = block.fullNames[offset]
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
            block.spellings[offset] = ScopeSpellings(if (lastTail.isSome()) { strings.Intern(tail) } else { full }, child)
            block.slots[offset] = row
            block.resolved[offset].store(true)
            return row
        }
    }
    private func Spellings(id: ScopeId): ScopeSpellings {
        let index = Int64(id.raw)
        let (block, offset) = BlockAndOffset(index)
        if (!block.resolved[offset].load()) { let _ = Resolve(id) }
        return block.spellings[offset]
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
