package cjcj::ast

import std.collection.*
import std.sync.{AtomicUInt32, AtomicReference, Mutex}

// IDs belong to their interner. Their numeric order depends on insertion order.
public struct StrId {
    public let raw: UInt32
    public init(raw: UInt32) { this.raw = raw }
    public static let INVALID = StrId(0u32)
    public static let EMPTY = StrId(1u32)
    public static let INVALID_IDENT = StrId(2u32)
}

public struct StrSpan {
    public let chunkIdx: UInt32
    public let offset: UInt32
    public let len: UInt32
    public let hash: UInt64
    public let next: UInt32
    init(chunk: UInt32, offset: UInt32, len: UInt32, hash: UInt64, next: UInt32) {
        chunkIdx = chunk
        this.offset = offset
        this.len = len
        this.hash = hash
        this.next = next
    }
}

private let LOCAL_MASK: UInt32 = 0x03ffffff
private let BLOCK_SIZE: Int64 = 128
private class StringBlock {
    let strings = Array<String>(BLOCK_SIZE, repeat: "")
    let spans = Array<StrSpan>(BLOCK_SIZE, repeat: StrSpan(0, 0, 0, 0, 0))
}

private class StringDirectory {
    let blocks: Array<StringBlock>
    init() { blocks = [StringBlock()] }
    init(old: Array<StringBlock>) {
        blocks = Array<StringBlock>(old.size * 2, { i => if (i < old.size) { old[i] } else { StringBlock() } })
    }
}

private class StringShard {
    private let mutex = Mutex()
    private let heads = HashMap<UInt64, UInt32>()
    private let chunks = ArrayList<Array<UInt8>>()
    private var used: Int64 = 0
    private let directory = AtomicReference<StringDirectory>(StringDirectory())
    private let published = AtomicUInt32(0)
    // A hit in this direct-mapped cache needs no shard mutex. Hash bits 0..5
    // already select the shard, so use the next six to select a cache slot.
    private let recent = Array<AtomicUInt32>(64, { _ => AtomicUInt32(0) })

    // Writers fill each slot once, then publish the count. Old and new directory
    // snapshots point at the same fixed blocks for every previously issued ID.
    func Block(local: UInt32): StringBlock {
        if (local == 0 || local > published.load()) { throw IllegalArgumentException("unknown StrId") }
        return directory.load().blocks[Int64(local) / BLOCK_SIZE]
    }

    private func Matches(block: StringBlock, row: Int64, hash: UInt64, bytes: Array<UInt8>, off: Int64, len: Int64): Bool {
        let span = block.spans[row]
        if (span.hash != hash || Int64(span.len) != len) { return false }
        // The published canonical spelling views chunk[span.offset..span.offset + len].
        let stored = unsafe { block.strings[row].rawData() }
        for (i in 0..len) {
            if (stored[i] != bytes[off + i]) { return false }
        }
        return true
    }

    func Intern(bytes: Array<UInt8>, off: Int64, len: Int64, hash: UInt64): UInt32 {
        let cache = recent[Int64((hash >> 6) & 63)]
        let cached = cache.load()
        if (cached != 0 && Matches(Block(cached), Int64(cached) % BLOCK_SIZE, hash, bytes, off, len)) { return cached }
        mutex.lock()
        try {
            var table = directory.load()
            let head = heads.get(hash) ?? 0u32
            var local = head
            while (local != 0) {
                let block = table.blocks[Int64(local) / BLOCK_SIZE]
                let offset = Int64(local) % BLOCK_SIZE
                if (Matches(block, offset, hash, bytes, off, len)) {
                    cache.store(local)
                    return local
                }
                local = block.spans[offset].next
            }

            local = published.load() + 1
            if (local > LOCAL_MASK || len > Int64(UInt32.Max)) {
                throw IllegalStateException("string interner capacity exceeded")
            }
            let blockIndex = Int64(local) / BLOCK_SIZE
            if (blockIndex == table.blocks.size) {
                table = StringDirectory(table.blocks)
                directory.store(table)
            }
            if (chunks.isEmpty() || chunks[chunks.size - 1].size - used < len) {
                chunks.add(Array<UInt8>(max(4096, len), repeat: 0))
                used = 0
            }
            let chunkIndex = chunks.size - 1
            let chunk = chunks[chunkIndex]
            bytes.copyTo(chunk, off, used, len)
            let block = table.blocks[blockIndex]
            let offset = Int64(local) % BLOCK_SIZE
            block.strings[offset] = unsafe { String.withRawData(chunk[used..used + len]) }
            block.spans[offset] = StrSpan(UInt32(chunkIndex), UInt32(used), UInt32(len), hash, head)
            used += len
            heads[hash] = local
            published.store(local)
            cache.store(local)
            return local
        } finally { mutex.unlock() }
    }
}

public class StringInterner {
    private static let instance = StringInterner()
    private let shards = Array<StringShard>(64, { _ => StringShard() })
    private let invalidHash: UInt64
    public static func Global(): StringInterner { instance }

    public init() {
        let invalid = unsafe { INVALID_IDENTIFIER.rawData() }
        invalidHash = HashBytes(invalid)
        shards[0].Intern([], 0, 0, HashBytes([]))
        shards[0].Intern(invalid, 0, invalid.size, invalidHash)
    }

    @OverflowWrapping
    private static func HashBytes(bytes: Array<UInt8>): UInt64 {
        var hash = 14695981039346656037u64
        for (i in 0..bytes.size) { hash = (hash ^ UInt64(bytes[i])) * 1099511628211u64 }
        return hash
    }

    // Package-visible injection point for exercising real collision chains.
    func InternHashed(bytes: Array<UInt8>, off: Int64, len: Int64, hash: UInt64): StrId {
        let shard = if (hash == invalidHash || len == 0) { 0u32 } else { UInt32(hash & 63) }
        return StrId((shard << 26) | shards[Int64(shard)].Intern(bytes, off, len, hash))
    }

    public func Intern(s: String): StrId {
        if (s.isEmpty()) { return StrId.EMPTY }
        let bytes = unsafe { s.rawData() }
        return InternHashed(bytes, 0, bytes.size, HashBytes(bytes))
    }

    public func InternBytes(bytes: Array<UInt8>, off: Int64, len: Int64): StrId {
        if (off < 0 || len < 0 || off > bytes.size || len > bytes.size - off) {
            throw IllegalArgumentException("invalid interned byte range")
        }
        if (len == 0) { return StrId.EMPTY }
        let slice = bytes[off..off + len]
        if (!String.checkUtf8Encoding(slice)) { throw IllegalArgumentException("invalid UTF-8") }
        return InternHashed(bytes, off, len, HashBytes(slice))
    }

    private func Block(id: StrId): StringBlock { shards[Int64(id.raw >> 26)].Block(id.raw & LOCAL_MASK) }
    public func Materialize(id: StrId): String {
        return Block(id).strings[Int64(id.raw) % BLOCK_SIZE]
    }
    public func ByteLen(id: StrId): Int64 { Int64(Block(id).spans[Int64(id.raw) % BLOCK_SIZE].len) }
    public func HashOf(id: StrId): UInt64 { Block(id).spans[Int64(id.raw) % BLOCK_SIZE].hash }
    public func EqualsString(id: StrId, s: String): Bool { Materialize(id) == s }
}
