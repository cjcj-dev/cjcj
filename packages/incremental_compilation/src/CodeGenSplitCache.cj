package cjcj::incremental_compilation

import std.collection.*
import cjcj::utils.{CJC_ASSERT, FileUtil}

// CGCA v1: 8-byte header, little-endian split count and optional APC setting
// (all ones = absent), then eight counted tables in CacheSections order.
// Counts and UTF-8 byte lengths are u32. Split indices are nonnegative i64.
public class SplitCacheFile {
    private static let header: Array<UInt8> = [b'C', b'G', b'C', b'A', 1u8, 8u8, 0u8, 0u8]
    public let splitNum: Int64
    public let apc: Option<UInt64>
    public let sections: Array<HashMap<String, Int64>>

    public init(splitNum: Int64, apc: Option<UInt64>, sections!: Array<HashMap<String, Int64>>) {
        this.splitNum = splitNum
        this.apc = apc
        this.sections = sections
    }

    private static func Put(out: ArrayList<UInt8>, n: UInt64, width: Int64): Unit {
        if (width == 4 && n > UInt64(UInt32.Max)) { throw IllegalArgumentException("CGCA field exceeds u32") }
        for (i in 0..width) { out.add(UInt8((n >> (i * 8)) & 255)) }
    }

    public func Encode(): Array<UInt8> {
        CJC_ASSERT(sections.size == Int64(header[5]))
        let out = ArrayList<UInt8>(header)
        Put(out, UInt64(splitNum), 8)
        Put(out, apc ?? UInt64.Max, 8)
        for (table in sections) {
            Put(out, UInt64(table.size), 4)
            let names = TreeSet<String>()
            for ((name, _) in table) { names.add(name) }
            for (name in names) {
                let bytes = name.toArray()
                Put(out, UInt64(bytes.size), 4)
                out.add(all: bytes)
                Put(out, UInt64(table[name]), 8)
            }
        }
        return out.toArray()
    }

    public static func Read(path: String): Option<SplitCacheFile> {
        let (ok, bytes, _) = FileUtil.ReadBinaryFileToBuffer(path)
        if (!ok) { return None }
        return Decode(bytes)
    }

    public static func Decode(bytes: Array<UInt8>): Option<SplitCacheFile> {
        if (bytes.size < header.size || bytes[0..header.size] != header) { return None }
        let cursor = Box<Int64>(header.size)
        let read = { width: Int64 =>
            if (width > bytes.size - cursor.value) { throw IllegalArgumentException("truncated CGCA integer") }
            var n = 0u64
            for (i in 0..width) { n = n | (UInt64(bytes[cursor.value + i]) << (8 * i)) }
            cursor.value += width
            n
        }
        try {
            let splits = read(8)
            let apc = read(8)
            // There is at least one recorded function for every split created.
            if (splits == 0 || splits > UInt64(bytes.size)) { return None }
            let sections = Array<HashMap<String, Int64>>(8, { _ => HashMap<String, Int64>() })
            for (table in sections) {
                let count = Int64(read(4))
                if (count > (bytes.size - cursor.value) / 12) { return None }
                for (_ in 0..count) {
                    let length = Int64(read(4))
                    if (length > bytes.size - cursor.value) { return None }
                    let name = String.fromUtf8(bytes[cursor.value..cursor.value + length])
                    cursor.value += length
                    let index = read(8)
                    if (index >= splits || table.contains(name)) { return None }
                    table[name] = Int64(index)
                }
            }
            if (cursor.value != bytes.size) { return None }
            return Some(SplitCacheFile(Int64(splits), if (apc == UInt64.Max) { None } else { Some(apc) },
                sections: sections))
        } catch (_: Exception) {
            return None
        }
    }
}

// Incremental preflight must validate the entire cache before reusing bitcode.
public func ReadCodeGenSplitCounts(path: String): (Option<UInt64>, Option<UInt64>) {
    let cache = SplitCacheFile.Read(path) ?? return (None, None)
    return (Some(UInt64(cache.splitNum)), cache.apc)
}
