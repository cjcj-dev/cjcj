package cjcj::chir

import std.collection.*

private struct ArenaLocationSlot {
    var file: UInt32 = 0
    var path: StrId = ARENA_INVALID_ID
    var firstLine: UInt32 = 0
    var firstColumn: UInt32 = 0
    var lastLine: UInt32 = 0
    var lastColumn: UInt32 = 0
    var scope: ArenaSpan = ArenaSpan()
}

// Each body and the declaration table own their location pools. Paths share the type arena's string table.
class ArenaLocationTable {
    private let strings: ChirStringTable
    private var fullLocations = ArenaBuffer<ArenaLocationSlot>(ArenaLocationSlot())
    private var scopes = ArenaBuffer<Int64>(0)
    // Most functions use one file. Keep that pair inline, including worker-local
    // provisional IDs. Only inlining across files needs the overflow map.
    private var firstFile: UInt32 = 0
    private var firstPath: StrId = ARENA_INVALID_ID
    private var filePaths: Option<HashMap<UInt32, StrId>> = None

    init(strings: ChirStringTable) { this.strings = strings }

    func Clone(newStrings: ChirStringTable): ArenaLocationTable {
        let copy = ArenaLocationTable(newStrings)
        copy.fullLocations = fullLocations.Clone()
        copy.scopes = scopes.Clone()
        copy.firstFile = firstFile
        copy.firstPath = firstPath
        copy.filePaths = filePaths?.clone()
        return copy
    }

    func RegisterFilePath(file: UInt32, path: String): Unit {
        ArenaRequire(RegisterPath(file, strings.Intern(path)), "arena file path already registered")
    }

    private func RegisterPath(file: UInt32, path: StrId): Bool {
        if (firstPath == ARENA_INVALID_ID) {
            firstFile = file
            firstPath = path
            return true
        }
        if (file == firstFile) { return firstPath == path }
        if (let Some(previous) <- SparseGet(filePaths, file)) { return previous == path }
        let table = filePaths ?? HashMap<UInt32, StrId>()
        table[file] = path
        filePaths = Some(table)
        return true
    }

    func CopyFrom(source: ArenaLocationTable, packed: UInt64): UInt64 {
        if (packed == 0 || refEq(this, source)) { return packed }
        if ((packed >> 62) == 1) {
            let file = UInt32((packed >> 48) & 0x3FFFu64)
            let path = source.CompactPath(file)
            if (RegisterPath(file, path)) { return packed }
            // The same numeric file ID can refer to a different imported path.
            return Encode(source.Decode(packed), internedPath: path)
        }
        var row = source.fullLocations[source.FullLocationIndex(packed)]
        let span = row.scope
        let start = scopes.Reserve(span.len)
        for (i in 0..span.len) { scopes[start + i] = source.scopes[span.start + i] }
        row.scope = ArenaSpan(start: start, len: span.len)
        return (2u64 << 62) | UInt64(fullLocations.Add(row))
    }

    func Encode(loc: DebugLocation, internedPath!: Option<StrId> = None): UInt64 {
        if (loc == INVALID_LOCATION) { return 0 }
        let file = loc.GetFileID()
        let begin = loc.GetBeginPos()
        let end = loc.GetEndPos()
        let scope = loc.GetStoredScope()
        let pathId = internedPath ?? strings.Intern(loc.GetAbsPath())
        if ((let Some(entries) <- scope) && entries.size == 1 && entries[0] == 0 &&
            file < (1u32 << 14) && begin.line == end.line && begin.line < (1u32 << 24) &&
            begin.column < (1u32 << 12) && end.column < (1u32 << 12)) {
            if (RegisterPath(file, pathId)) {
                return (1u64 << 62) | (UInt64(file) << 48) | (UInt64(begin.line) << 24) |
                    (UInt64(begin.column) << 12) | UInt64(end.column)
            }
        }
        var row = ArenaLocationSlot()
        row.file = file
        row.path = pathId
        row.firstLine = begin.line
        row.firstColumn = begin.column
        row.lastLine = end.line
        row.lastColumn = end.column
        if (let Some(entries) <- scope) {
            row.scope = scopes.Append(Array<Int64>(entries.size, { i => entries[i] }))
        }
        return (2u64 << 62) | UInt64(fullLocations.Add(row))
    }

    func PatchPaths(mapping: Array<StrId>): Unit {
        firstPath = ArenaRemapId(firstPath, mapping)
        if (let Some(paths) <- filePaths) {
            for (file in paths.keys().toArray()) { paths[file] = ArenaRemapId(paths[file], mapping) }
        }
        for (i in 0..fullLocations.size) {
            var row = fullLocations[i]
            row.path = ArenaRemapId(row.path, mapping)
            fullLocations[i] = row
        }
    }

    private func CompactPath(file: UInt32): StrId {
        if (file == firstFile && firstPath != ARENA_INVALID_ID) { return firstPath }
        return SparseGet(filePaths, file) ?? throw IllegalArgumentException("unregistered compact arena location file")
    }

    private func FullLocationIndex(packed: UInt64): UInt32 {
        ArenaRequire((packed & 0x3FFF_FFFF_0000_0000u64) == 0, "invalid full arena location")
        let index = UInt32(packed & 0xFFFF_FFFFu64)
        ArenaIndex(index, fullLocations.size)
        return index
    }

    func Validate(packed: UInt64): Unit {
        match (packed >> 62) {
            case 0 => ArenaRequire(packed == 0, "invalid absent arena location")
            case 1 => CompactPath(UInt32((packed >> 48) & 0x3FFFu64)); ()
            case 2 => FullLocationIndex(packed); ()
            case _ => throw IllegalArgumentException("invalid arena location tag")
        }
    }

    func Decode(packed: UInt64): DebugLocation { Decode(packed, { id => strings.Read(id) }) }

    func Decode(packed: UInt64, readString: (StrId) -> String): DebugLocation {
        return match (packed >> 62) {
            case 0 =>
                ArenaRequire(packed == 0, "invalid absent arena location")
                INVALID_LOCATION
            case 1 =>
                let file = UInt32((packed >> 48) & 0x3FFFu64)
                let line = UInt32((packed >> 24) & 0xFFFFFFu64)
                let begin = Position(line, UInt32((packed >> 12) & 0xFFFu64))
                let end = Position(line, UInt32(packed & 0xFFFu64))
                DebugLocation(readString(CompactPath(file)), file, begin, end)
            case 2 =>
                let row = fullLocations[FullLocationIndex(packed)]
                let scope = ArrayList<Int64>(Int64(row.scope.len))
                for (i in 0..row.scope.len) { scope.add(scopes[row.scope.start + i]) }
                DebugLocation(readString(row.path), row.file, Position(row.firstLine, row.firstColumn),
                    Position(row.lastLine, row.lastColumn), scopeInfo: scope)
            case _ => throw IllegalArgumentException("invalid arena location tag")
        }
    }
}
