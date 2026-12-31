package cjcj::incremental_compilation

import std.collection.*
@When[os != "JS"]
import std.fs.{File, FileInfo, removeIfExists}
@When[os == "JS"]
import cjcj::basic.{VfsFile as File, VfsFileInfo as FileInfo, VfsRemoveIfExists as removeIfExists}
import cjcj::option.GlobalOptions
import cjcj::utils.{CJC_ASSERT, FileUtil}

@When[os != "Windows"]
foreign func rename(source: CString, destination: CString): Int32

@When[os == "Windows"]
foreign {
    func MultiByteToWideChar(codePage: UInt32, flags: UInt32, input: CString, inputSize: Int32,
        output: CPointer<UInt16>, outputSize: Int32): Int32
    func MoveFileExW(source: CPointer<UInt16>, destination: CPointer<UInt16>, flags: UInt32): Int32
}

@When[os != "Windows"]
private unsafe func AtomicReplaceFile(source: String, destination: String): Bool {
    var replaced = false
    try (src = LibC.mallocCString(source).asResource(), dst = LibC.mallocCString(destination).asResource()) {
        replaced = rename(src.value, dst.value) == 0
    }
    return replaced
}

@When[os == "Windows"]
private unsafe func AtomicReplaceFile(source: String, destination: String): Bool {
    var replaced = false
    try (src = LibC.mallocCString(source).asResource(), dst = LibC.mallocCString(destination).asResource(),
        wideSrc = LibC.malloc<UInt16>(count: source.size + 1).asResource(),
        wideDst = LibC.malloc<UInt16>(count: destination.size + 1).asResource()) {
        let cpUtf8 = 65001u32
        let replaceExisting = 1u32
        replaced = MultiByteToWideChar(cpUtf8, 0, src.value, -1, wideSrc.value, Int32(source.size + 1)) != 0 &&
            MultiByteToWideChar(cpUtf8, 0, dst.value, -1, wideDst.value, Int32(destination.size + 1)) != 0 &&
            MoveFileExW(wideSrc.value, wideDst.value, replaceExisting) != 0
    }
    return replaced
}

// 128-bit content digest computed by two independent domain-separated SipHash-2-4
// lanes (distinct 128-bit keys). 128 bits eliminates birthday collisions across CGU caches.
public struct CGUContentHash <: Equatable<CGUContentHash> {
    public let hi: UInt64
    public let lo: UInt64

    public init(hi: UInt64, lo: UInt64) {
        this.hi = hi
        this.lo = lo
    }

    public operator func ==(rhs: CGUContentHash): Bool {
        return hi == rhs.hi && lo == rhs.lo
    }

    public operator func !=(rhs: CGUContentHash): Bool {
        return hi != rhs.hi || lo != rhs.lo
    }

    public func ToHex(): String {
        return FormatUInt64Hex(hi) + FormatUInt64Hex(lo)
    }

    public static func FromHex(hex: String): Option<CGUContentHash> {
        if (hex.size != 32) { return None }
        let hi = ParseUInt64Hex(hex[0..16]) ?? return None
        let lo = ParseUInt64Hex(hex[16..32]) ?? return None
        return Some(CGUContentHash(hi, lo))
    }
}

private let HEX_DIGITS: Array<UInt8> = [
    b'0', b'1', b'2', b'3', b'4', b'5', b'6', b'7',
    b'8', b'9', b'a', b'b', b'c', b'd', b'e', b'f'
]

private func FormatUInt64Hex(value: UInt64): String {
    let bytes = Array<UInt8>(16, repeat: b'0')
    for (i in 0..16) {
        let shift = UInt64((15 - i) * 4)
        bytes[i] = HEX_DIGITS[Int64((value >> shift) & 0xfu64)]
    }
    return String.fromUtf8(bytes)
}

private func ParseUInt64Hex(hex: String): Option<UInt64> {
    if (hex.size != 16) { return None }
    var acc = 0u64
    for (b in hex.toArray()) {
        let nibble: UInt64 = if (b >= b'0' && b <= b'9') {
            UInt64(b - b'0')
        } else if (b >= b'a' && b <= b'f') {
            UInt64(b - b'a') + 10u64
        } else if (b >= b'A' && b <= b'F') {
            UInt64(b - b'A') + 10u64
        } else {
            return None
        }
        acc = (acc << 4u64) | nibble
    }
    return Some(acc)
}

private struct SipHashLane {
    var v0: UInt64
    var v1: UInt64
    var v2: UInt64
    var v3: UInt64

    init(k0: UInt64, k1: UInt64) {
        v0 = k0 ^ 0x736f6d6570736575u64
        v1 = k1 ^ 0x646f72616e646f6du64
        v2 = k0 ^ 0x6c7967656e657261u64
        v3 = k1 ^ 0x7465646279746573u64
    }

    @OverflowWrapping
    mut func round(): Unit {
        v0 += v1
        v1 = (v1 << 13u64) | (v1 >> 51u64)
        v1 ^= v0
        v0 = (v0 << 32u64) | (v0 >> 32u64)
        v2 += v3
        v3 = (v3 << 16u64) | (v3 >> 48u64)
        v3 ^= v2
        v0 += v3
        v3 = (v3 << 21u64) | (v3 >> 43u64)
        v3 ^= v0
        v2 += v1
        v1 = (v1 << 17u64) | (v1 >> 47u64)
        v1 ^= v2
        v2 = (v2 << 32u64) | (v2 >> 32u64)
    }

    @OverflowWrapping
    mut func compress(m: UInt64): Unit {
        v3 ^= m
        round()
        round()
        v0 ^= m
    }

    @OverflowWrapping
    mut func finish(): UInt64 {
        v2 ^= 0xffu64
        round()
        round()
        round()
        round()
        return v0 ^ v1 ^ v2 ^ v3
    }
}

// Streaming 128-bit SipHash-2-4 hasher with length-prefixed framing for structured inputs.
public class CGUHasher {
    private var laneHi: SipHashLane
    private var laneLo: SipHashLane
    private var tail: UInt64 = 0u64
    private var tailLen: Int64 = 0
    private var totalBytes: UInt64 = 0u64

    public init() {
        laneHi = SipHashLane(0x636a636a5f636775u64, 0x3132386861736830u64)
        laneLo = SipHashLane(0x9e3779b97f4a7c15u64, 0xbf58476d1ce4e5b9u64)
    }

    private func CompressWord(word: UInt64): Unit {
        laneHi.compress(word)
        laneLo.compress(word)
    }

    private func PushByte(b: UInt8): Unit {
        tail |= UInt64(b) << UInt64(tailLen * 8)
        tailLen++
        totalBytes++
        if (tailLen == 8) {
            CompressWord(tail)
            tail = 0u64
            tailLen = 0
        }
    }

    public func UpdateRawBytes(bytes: Array<UInt8>): Unit {
        var i: Int64 = 0
        let n = bytes.size
        while (i < n && tailLen != 0) {
            PushByte(bytes[i])
            i++
        }
        while (i + 8 <= n) {
            let word = UInt64(bytes[i]) |
                (UInt64(bytes[i + 1]) << 8u64) |
                (UInt64(bytes[i + 2]) << 16u64) |
                (UInt64(bytes[i + 3]) << 24u64) |
                (UInt64(bytes[i + 4]) << 32u64) |
                (UInt64(bytes[i + 5]) << 40u64) |
                (UInt64(bytes[i + 6]) << 48u64) |
                (UInt64(bytes[i + 7]) << 56u64)
            CompressWord(word)
            totalBytes += 8u64
            i += 8
        }
        while (i < n) {
            PushByte(bytes[i])
            i++
        }
    }

    public unsafe func UpdateRawPointer(ptr: CPointer<UInt8>, length: Int64): Unit {
        if (ptr.isNull() || length <= 0) { return }
        var i: Int64 = 0
        while (i < length && tailLen != 0) {
            PushByte((ptr + i).read())
            i++
        }
        while (i + 8 <= length) {
            let word = UInt64((ptr + i).read()) |
                (UInt64((ptr + i + 1).read()) << 8u64) |
                (UInt64((ptr + i + 2).read()) << 16u64) |
                (UInt64((ptr + i + 3).read()) << 24u64) |
                (UInt64((ptr + i + 4).read()) << 32u64) |
                (UInt64((ptr + i + 5).read()) << 40u64) |
                (UInt64((ptr + i + 6).read()) << 48u64) |
                (UInt64((ptr + i + 7).read()) << 56u64)
            CompressWord(word)
            totalBytes += 8u64
            i += 8
        }
        while (i < length) {
            PushByte((ptr + i).read())
            i++
        }
    }

    public func UpdateUInt64(value: UInt64): Unit {
        if (tailLen == 0) {
            CompressWord(value)
            totalBytes += 8u64
            return
        }
        for (shift in 0..8) {
            PushByte(UInt8((value >> UInt64(shift * 8)) & 0xffu64))
        }
    }

    @OverflowWrapping
    public func UpdateInt64(value: Int64): Unit {
        UpdateUInt64(UInt64(value))
    }

    @OverflowWrapping
    public func UpdateInt32(value: Int32): Unit {
        UpdateUInt64(UInt64(UInt32(value)))
    }

    public func UpdateBool(value: Bool): Unit {
        PushByte(if (value) { 1u8 } else { 0u8 })
    }

    // Length-prefixed string update prevents boundary ambiguity across concatenated fields.
    public func UpdateString(value: String): Unit {
        let bytes = unsafe { value.rawData() }
        UpdateUInt64(UInt64(bytes.size))
        UpdateRawBytes(bytes)
    }

    public func UpdateLengthPrefixedBytes(bytes: Array<UInt8>): Unit {
        UpdateUInt64(UInt64(bytes.size))
        UpdateRawBytes(bytes)
    }

    public unsafe func UpdateLengthPrefixedPointer(ptr: CPointer<UInt8>, length: Int64): Unit {
        UpdateUInt64(UInt64(if (length > 0) { length } else { 0 }))
        UpdateRawPointer(ptr, length)
    }

    public func Finish(): CGUContentHash {
        let finalWord = tail | ((totalBytes & 0xffu64) << 56u64)
        var hiLane = laneHi
        var loLane = laneLo
        hiLane.compress(finalWord)
        loLane.compress(finalWord)
        hiLane.compress(totalBytes)
        loLane.compress(totalBytes ^ 0x5a5a5a5a5a5a5a5au64)
        return CGUContentHash(hiLane.finish(), loLane.finish())
    }
}

// CGUO v1: 8-byte header, little-endian splitNum (u64), entryCount (u32),
// followed by entryCount records of (cguIdx: u64, hashHi: u64, hashLo: u64) sorted by cguIdx.
public class CGUObjectManifest {
    private static let header: Array<UInt8> = [b'C', b'G', b'U', b'O', 1u8, 0u8, 0u8, 0u8]
    public let splitNum: Int64
    public let entries: HashMap<Int64, CGUContentHash>

    public init(splitNum: Int64, entries!: HashMap<Int64, CGUContentHash> = HashMap<Int64, CGUContentHash>()) {
        this.splitNum = splitNum
        this.entries = entries
    }

    public func Get(cguIdx: Int64): Option<CGUContentHash> {
        return entries.get(cguIdx)
    }

    private static func Put(out: ArrayList<UInt8>, n: UInt64, width: Int64): Unit {
        if (width == 4 && n > UInt64(UInt32.Max)) {
            throw IllegalArgumentException("CGUO field exceeds u32")
        }
        for (i in 0..width) {
            out.add(UInt8((n >> UInt64(i * 8)) & 0xffu64))
        }
    }

    public func Encode(): Array<UInt8> {
        CJC_ASSERT(splitNum > 0)
        let out = ArrayList<UInt8>(header)
        Put(out, UInt64(splitNum), 8)
        Put(out, UInt64(entries.size), 4)
        let indices = TreeSet<Int64>()
        for ((idx, _) in entries) {
            CJC_ASSERT(idx >= 0 && idx < splitNum)
            indices.add(idx)
        }
        for (idx in indices) {
            let hash = entries[idx]
            Put(out, UInt64(idx), 8)
            Put(out, hash.hi, 8)
            Put(out, hash.lo, 8)
        }
        return out.toArray()
    }

    public static func Read(path: String): Option<CGUObjectManifest> {
        let (ok, bytes, _) = FileUtil.ReadBinaryFileToBuffer(path)
        if (!ok) { return None }
        return Decode(bytes)
    }

    public static func Decode(bytes: Array<UInt8>): Option<CGUObjectManifest> {
        if (bytes.size < header.size + 12 || bytes[0..header.size] != header) {
            return None
        }
        let cursor = Box<Int64>(header.size)
        let read = { width: Int64 =>
            if (width > bytes.size - cursor.value) {
                throw IllegalArgumentException("truncated CGUO integer")
            }
            var n = 0u64
            for (i in 0..width) {
                n = n | (UInt64(bytes[cursor.value + i]) << UInt64(8 * i))
            }
            cursor.value += width
            n
        }
        try {
            let splits = read(8)
            let count = Int64(read(4))
            if (splits == 0u64 || splits > UInt64(Int64.Max)) { return None }
            let splitCount = Int64(splits)
            if (count < 0 || count > splitCount || count > (bytes.size - cursor.value) / 24) {
                return None
            }
            let map = HashMap<Int64, CGUContentHash>(count)
            for (_ in 0..count) {
                let idxU64 = read(8)
                let hi = read(8)
                let lo = read(8)
                if (idxU64 >= splits) { return None }
                let idx = Int64(idxU64)
                if (map.contains(idx)) { return None }
                map[idx] = CGUContentHash(hi, lo)
            }
            if (cursor.value != bytes.size) { return None }
            return Some(CGUObjectManifest(splitCount, entries: map))
        } catch (_: Exception) {
            return None
        }
    }

    public func WriteAtomic(path: String): Bool {
        return AtomicWriteBytes(path, Encode())
    }
}

public func CGUObjectManifestPath(options: GlobalOptions, pkgName: String): String {
    return options.GenerateCachedPathNameForCodeGen(pkgName, ".cguObjCache")
}

// Content-addressed object path guarantees crash safety: a file at this path
// is written atomically and can never hold bytes for a different content hash.
public func CGUObjectCachePath(options: GlobalOptions, pkgName: String, cguIdx: Int64, hash: CGUContentHash): String {
    return options.GenerateCachedPathNameForCodeGen("${cguIdx}-${pkgName}_${hash.ToHex()}", ".cgu.o")
}

// A new empty file next to `finalPath`. The OS picks the name, so concurrent processes and
// in-process builds which share a cache path never stage into the same file.
public func CreateCacheStagingFile(finalPath: String): Option<String> {
    let dir = FileUtil.GetDirPath(finalPath)
    try {
        let tmp = File.createTemp(if (dir.isEmpty()) { "." } else { dir })
        let path = tmp.info.path.toString()
        tmp.close()
        return path
    } catch (_: Exception) {
        return None
    }
}

// Moves a complete staged file over `finalPath`. The staged file is removed on failure.
public func AtomicPublishStagedFile(stagedPath: String, finalPath: String): Bool {
    if (unsafe { AtomicReplaceFile(stagedPath, finalPath) }) { return true }
    let _ = FileUtil.Remove(stagedPath)
    return false
}

public func AtomicWriteBytes(path: String, data: Array<UInt8>): Bool {
    let dir = FileUtil.GetDirPath(path)
    var tmpPath = ""
    try {
        if (!dir.isEmpty() && !FileUtil.FileExist(dir) && FileUtil.CreateDirs(dir + "/") != 0) {
            return false
        }
        try (tmp = File.createTemp(if (dir.isEmpty()) { "." } else { dir })) {
            tmpPath = tmp.info.path.toString()
            tmp.write(data)
        }
        if (!unsafe { AtomicReplaceFile(tmpPath, path) }) {
            let _ = removeIfExists(tmpPath)
            return false
        }
        return true
    } catch (_: Exception) {
        if (!tmpPath.isEmpty()) {
            try { let _ = removeIfExists(tmpPath) } catch (_: Exception) {}
        }
        return false
    }
}

public func AtomicCopyFileToCache(sourcePath: String, destPath: String): Bool {
    if (!FileUtil.FileExist(sourcePath)) { return false }
    let (ok, bytes, _) = FileUtil.ReadBinaryFileToBuffer(sourcePath)
    if (!ok || bytes.isEmpty()) { return false }
    return AtomicWriteBytes(destPath, bytes)
}

public func CopyCachedObjectToOutput(cachedPath: String, destPath: String): Bool {
    if (!FileUtil.FileExist(cachedPath)) { return false }
    try {
        if (FileInfo(cachedPath).size <= 0) { return false }
    } catch (_: Exception) {
        return false
    }
    let (ok, bytes, _) = FileUtil.ReadBinaryFileToBuffer(cachedPath)
    if (!ok || bytes.isEmpty()) { return false }
    let dir = FileUtil.GetDirPath(destPath)
    if (!dir.isEmpty() && !FileUtil.FileExist(dir) && FileUtil.CreateDirs(dir + "/") != 0) {
        return false
    }
    return FileUtil.WriteBufferToASTFile(destPath, bytes)
}

public func RemoveSupersededCachedObject(options: GlobalOptions, pkgName: String, cguIdx: Int64,
    oldHash: CGUContentHash, newHash: CGUContentHash): Unit {
    if (oldHash == newHash) { return }
    let oldPath = CGUObjectCachePath(options, pkgName, cguIdx, oldHash)
    try { let _ = removeIfExists(oldPath) } catch (_: Exception) {}
}

public func ShouldUseCGUObjectCache(options: GlobalOptions): Bool {
    return options.enIncrementalCompilation && !options.IsLTOEnabled() &&
        !options.target.IsWasm() && !options.saveTemps && !options.NeedDumpIRToScreen()
}

// Per-invocation in-memory CGU object cache record for out-of-process opt+llc compilation.
// Produced by frontend codegen emission for dirty CGUs and consumed by CJNATIVEBackend
// after llc finishes, so objects are cached only once compilation succeeds and no pending
// metadata is ever persisted in the cache directory.
public struct CGUPendingEntry {
    public let bcFilePath: String
    public let pkgName: String
    public let cguIdx: Int64
    public let splitNum: Int64
    public let hash: Option<CGUContentHash>
    public let oldHash: Option<CGUContentHash>

    public init(bcFilePath: String, pkgName: String, cguIdx: Int64, splitNum: Int64,
        hash: Option<CGUContentHash>, oldHash!: Option<CGUContentHash> = None) {
        this.bcFilePath = bcFilePath
        this.pkgName = pkgName
        this.cguIdx = cguIdx
        this.splitNum = splitNum
        this.hash = hash
        this.oldHash = oldHash
    }
}

// Commits per-package CGU manifests after out-of-process CGUCacheStore copies finish.
// Entries with hash == None explicitly remove that cguIdx from the manifest instead of
// inheriting a stale digest from a prior build, and clean up any superseded .cgu.o files.
public func CommitPendingCGUEntries(options: GlobalOptions, entries: ArrayList<CGUPendingEntry>): Bool {
    if (entries.isEmpty()) { return true }
    let byPkg = HashMap<String, ArrayList<CGUPendingEntry>>()
    for (entry in entries) {
        if (!byPkg.contains(entry.pkgName)) {
            byPkg[entry.pkgName] = ArrayList<CGUPendingEntry>()
        }
        byPkg[entry.pkgName].add(entry)
    }
    var allOk = true
    for ((pkgName, pkgEntries) in byPkg) {
        if (pkgEntries.isEmpty()) { continue }
        let splitNum = pkgEntries[0].splitNum
        if (splitNum <= 0 || pkgEntries.any({ entry => entry.splitNum != splitNum })) {
            allOk = false
            continue
        }
        let manifestPath = CGUObjectManifestPath(options, pkgName)
        let merged = HashMap<Int64, CGUContentHash>()
        if (FileUtil.FileExist(manifestPath)) {
            if (let Some(existing) <- CGUObjectManifest.Read(manifestPath) && existing.splitNum == splitNum) {
                for ((k, v) in existing.entries) { merged[k] = v }
            }
        }
        for (entry in pkgEntries) {
            if (entry.cguIdx < 0 || entry.cguIdx >= splitNum) { continue }
            if (let Some(newHash) <- entry.hash) {
                merged[entry.cguIdx] = newHash
            } else {
                let _ = merged.remove(entry.cguIdx)
            }
        }
        if (merged.isEmpty()) {
            try {
                let _ = removeIfExists(manifestPath)
            } catch (_: Exception) {
                allOk = false
                continue
            }
        } else if (!CGUObjectManifest(splitNum, entries: merged).WriteAtomic(manifestPath)) {
            allOk = false
            continue
        }
        // A later update to the same slot may have restored an earlier hash.
        for (entry in pkgEntries) {
            if (entry.cguIdx < 0 || entry.cguIdx >= splitNum) { continue }
            if (let Some(oldHash) <- entry.oldHash && merged.get(entry.cguIdx) != entry.oldHash) {
                let oldPath = CGUObjectCachePath(options, pkgName, entry.cguIdx, oldHash)
                try { let _ = removeIfExists(oldPath) } catch (_: Exception) {}
            }
        }
    }
    return allOk
}
