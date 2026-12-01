package cjcj::chir

import std.collection.*
import std.sync.*

public let INVALID_NAME: String = ""

public struct Position <: Equatable<Position> {
    public var line: UInt32 = 0u32
    public var column: UInt32 = 0u32

    public init() {}

    public init(line: UInt32, column: UInt32) {
        this.line = line
        this.column = column
    }

    public func IsLegal(): Bool {
        return line != 0u32 && column != 0u32
    }

    public func IsZero(): Bool {
        return line == 0u32 && column == 0u32
    }

    public operator func ==(right: Position): Bool {
        return line == right.line && column == right.column
    }

    public operator func !=(right: Position): Bool {
        return !(this == right)
    }
}

// Interned keys own their entries. No caller can mutate an entry after publication.
class DebugScope <: Hashable & Equatable<DebugScope> {
    private let entries: Array<Int64>

    init(entries: Array<Int64>) {
        this.entries = entries
    }

    prop size: Int64 { get() { return entries.size } }

    operator func [](index: Int64): Int64 {
        return entries[index]
    }

    public func hashCode(): Int64 {
        var hash = size
        for (entry in entries) { hash = HashCombine(hash, entry) }
        return hash
    }

    public operator func ==(right: DebugScope): Bool {
        if (size != right.size) { return false }
        for (i in 0..size) {
            if (entries[i] != right[i]) { return false }
        }
        return true
    }

    public operator func !=(right: DebugScope): Bool { return !(this == right) }

    func CopyEntries(): ArrayList<Int64> {
        let copy = ArrayList<Int64>(0)
        for (i in 0..entries.size) { copy.add(entries[i]) }
        return copy
    }
}

private let DEFAULT_SCOPE = DebugScope([0])

// IDs live for the compiler process. The map and its reverse index are always
// observed under the same lock; callers only receive immutable values.
private class DebugInternTable<T> where T <: Hashable & Equatable<T> {
    private let mutex = Mutex()
    private let ids = HashMap<T, UInt32>()
    private let values = ArrayList<T>()
    private let first: UInt32

    init(first: UInt32) { this.first = first }

    func Intern(value: T): UInt32 {
        synchronized(mutex) {
            if (let Some(id) <- ids.get(value)) { return id }
            let id = first + UInt32(values.size)
            values.add(value)
            ids[value] = id
            return id
        }
    }

    func Lookup(id: UInt32): T {
        synchronized(mutex) { return values[Int64(id - first)] }
    }
}

private let debugPaths = DebugInternTable<String>(1u32)
private let debugScopes = DebugInternTable<DebugScope>(2u32)

// A file number is a cache hint only: different packages may reuse it.
// Publishing one immutable entry keeps the string and ID consistent on a hit.
private class DebugPathEntry {
    let path: String
    let id: UInt32
    init(path: String, id: UInt32) { this.path = path; this.id = id }
}

private let pathCache = Array<AtomicOptionReference<DebugPathEntry>>(1024,
    { _ => AtomicOptionReference<DebugPathEntry>(None) })

private func InternPath(path: String, file: UInt32): UInt32 {
    if (path.isEmpty()) { return 0u32 }
    let slot = pathCache[Int64(file % 1024u32)]
    if (let Some(entry) <- slot.load()) {
        if (entry.path == path) { return entry.id }
    }
    let id = debugPaths.Intern(path)
    slot.store(Some(DebugPathEntry(path, id)))
    return id
}

// Seven independent words do not fit in 24 bytes. Keep fileID and all four
// coordinates full width; pack the canonical path and scope IDs into word six.
// Large IDs use a canonical pair in the side table, never truncation.
private let indirectIds = DebugInternTable<UInt64>(0x80000000u32)

private func PackDebugIds(path: UInt32, scope: UInt32): UInt32 {
    if (path < 0x8000u32 && scope < 0x10000u32) { return (path << 16) | scope }
    return indirectIds.Intern((UInt64(path) << 32) | UInt64(scope))
}

public struct DebugLocation <: Equatable<DebugLocation> {
    private var ids: UInt32 = 0u32
    private var fileID: UInt32 = 0u32
    private var beginPos: Position = Position()
    private var endPos: Position = Position()

    public init() {}

    public init(absPath: String, fileId: UInt32, beginPos: Position, endPos: Position) {
        this(absPath, fileId, beginPos, endPos, 1u32)
    }

    private init(absPath: String, fileId: UInt32, beginPos: Position, endPos: Position, scope: UInt32) {
        ids = PackDebugIds(InternPath(absPath, fileId), scope)
        fileID = fileId
        this.beginPos = beginPos
        this.endPos = endPos
    }

    public init(absPath: String, fileId: UInt32, beginPos: Position, endPos: Position,
        scopeInfo!: ArrayList<Int64>) {
        this(absPath, fileId, beginPos, endPos, StoreScope(scopeInfo))
    }

    public func GetBeginPos(): Position {
        return beginPos
    }

    public mut func SetBeginPos(pos: Position): Unit {
        beginPos = pos
    }

    public func GetEndPos(): Position {
        return endPos
    }

    public mut func SetEndPos(pos: Position): Unit {
        endPos = pos
    }

    public func IsInvalidPos(): Bool {
        return beginPos.line == 0u32 || beginPos.column == 0u32 || endPos.line == 0u32 || endPos.column == 0u32
    }

    public func IsInvalidMacroPos(): Bool {
        return beginPos.line == 0u32 || beginPos.column == 0u32
    }

    private func PathId(): UInt32 {
        if (ids < 0x80000000u32) { return ids >> 16 }
        return UInt32(indirectIds.Lookup(ids) >> 32)
    }

    private func ScopeId(): UInt32 {
        if (ids < 0x80000000u32) { return ids & 0xffffu32 }
        return UInt32(indirectIds.Lookup(ids) & 0xffffffffu64)
    }

    @When[test]
    func InternedIds(): (UInt32, UInt32) { return (PathId(), ScopeId()) }

    func GetStoredScope(): Option<DebugScope> {
        let id = ScopeId()
        if (id == 0u32) { return None }
        if (id == 1u32) { return Some(DEFAULT_SCOPE) }
        return Some(debugScopes.Lookup(id))
    }

    public func GetScopeInfo(): ArrayList<Int64> {
        if (let Some(scope) <- GetStoredScope()) { return scope.CopyEntries() }
        return ArrayList<Int64>(0)
    }

    public mut func SetScopeInfo(scope: ArrayList<Int64>): Unit {
        ids = PackDebugIds(PathId(), StoreScope(scope))
    }

    public func GetFileID(): UInt32 {
        return fileID
    }

    public func GetAbsPath(): String {
        let id = PathId()
        if (id == 0u32) { return INVALID_NAME }
        if (let Some(entry) <- pathCache[Int64(fileID % 1024u32)].load()) {
            if (entry.id == id) { return entry.path }
        }
        return debugPaths.Lookup(id)
    }

    public mut func SetAbsPath(path: String): Unit {
        ids = PackDebugIds(InternPath(path, fileID), ScopeId())
    }

    public func GetFileName(): String {
        return DebugLocationFileName(GetAbsPath())
    }

    public func IsValid(): Bool {
        return !IsInvalidPos()
    }

    public func ToString(): String {
        if (fileID == 0u32 && beginPos.IsZero() && endPos.IsZero()) {
            return ""
        }
        var out = "loc: \"" + GetFileName() + "\"-${beginPos.line}-${beginPos.column}"
        if (let Some(scope) <- GetStoredScope()) {
            out += ", scope: " + scope[0].toString()
            var idx: Int64 = 1
            while (idx < scope.size) {
                out += "-" + scope[idx].toString()
                idx++
            }
        }
        return out
    }

    public func Dump(): Unit {
        println(ToString())
    }

    public operator func ==(right: DebugLocation): Bool {
        return ids == right.ids && fileID == right.fileID && beginPos == right.beginPos && endPos == right.endPos
    }

    public operator func !=(right: DebugLocation): Bool {
        return !(this == right)
    }
}

public let INVALID_LOCATION: DebugLocation = DebugLocation()

private func StoreScope(scope: ArrayList<Int64>): UInt32 {
    if (scope.isEmpty()) { return 0u32 }
    if (scope.size == 1 && scope[0] == 0) { return 1u32 }
    return debugScopes.Intern(DebugScope(scope.toArray()))
}

@When[os == "Windows"]
private func DebugLocationFileName(path: String): String {
    if (path.isEmpty()) {
        return ""
    }
    var idx = path.size - 1
    while (idx >= 0) {
        if (path[idx] == b'/' || path[idx] == b'\\') {
            return path[idx + 1..]
        }
        idx--
    }
    return path
}

@When[os != "Windows"]
private func DebugLocationFileName(path: String): String {
    if (path.isEmpty()) {
        return ""
    }
    var idx = path.size - 1
    while (idx >= 0) {
        if (path[idx] == b'/') {
            return path[idx + 1..]
        }
        idx--
    }
    return path
}
