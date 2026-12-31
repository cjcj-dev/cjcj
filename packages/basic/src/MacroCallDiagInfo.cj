package cjcj::basic

import std.collection.*
import std.sort.sort

// Position equality intentionally ignores the file. Macro expansions can combine
// tokens from different files, so compare all three coordinates here.
public struct MacroPositionKey <: Comparable<MacroPositionKey> & Hashable {
    public let pos: Position

    public init(pos: Position) { this.pos = pos }

    public func compare(other: MacroPositionKey): Ordering {
        return pos.CompareFileLineCol(other.pos).compare(0)
    }

    public func hashCode(): Int64 { return pos.hashCode() }
}

private func getMacroCallEndPos(key: Position, first: Position, source: Position): Position {
    if (key.line > first.line) {
        var end = source
        end.line += key.line - first.line
        end.column = key.column
        return end
    }
    return source.addColumns(key.column - first.column)
}

public class DescPositionMap {
    // Origin maps are populated once for every token in a macro input. A TreeMap allocates a
    // managed node per token and makes this write-heavy path disproportionately expensive for
    // large parenthesis-less macro inputs (for example an entire test class). Exact lookups are
    // the common operation; keep a compact key list only for the existing lower-bound scans.
    private let entries: HashMap<MacroPositionKey, Position> = HashMap<MacroPositionKey, Position>()
    private let keys: ArrayList<MacroPositionKey> = ArrayList<MacroPositionKey>()
    private var isSorted: Bool = true
    private var lastKey: MacroPositionKey = MacroPositionKey(INVALID_POSITION)
    private var hasLastKey: Bool = false

    public init() {}

    public func size(): Int64 {
        return entries.size
    }

    public func clear(): Unit {
        entries.clear()
        keys.clear()
        isSorted = true
        lastKey = MacroPositionKey(INVALID_POSITION)
        hasLastKey = false
    }

    public func contains(pos: Position): Bool {
        return entries.contains(MacroPositionKey(pos))
    }

    public func get(pos: Position): Option<Position> {
        return entries.get(MacroPositionKey(pos))
    }

    public func put(pos: Position, value: Position): Unit {
        let key = MacroPositionKey(pos)
        if (!entries.contains(key)) {
            if (hasLastKey && key < lastKey) {
                isSorted = false
            }
            keys.add(key)
            lastKey = key
            hasLastKey = true
        }
        entries[key] = value
    }

    private func EnsureSorted(): Unit {
        if (!isSorted) {
            sort(keys)
            if (!keys.isEmpty()) {
                lastKey = keys[keys.size - 1]
            }
            isSorted = true
        }
    }

    // Return the greatest key that is <= key. The binary search uses a half-open
    // range and therefore remains safe for an empty map.
    private func FloorIndex(key: MacroPositionKey): Int64 {
        EnsureSorted()
        var low: Int64 = 0
        var high: Int64 = keys.size
        while (low < high) {
            let mid = low + (high - low) / 2
            if (keys[mid] <= key) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low - 1
    }

    public func lowerBound(pos: Position): Option<(Position, Position)> {
        let key = MacroPositionKey(pos)
        if (let Some(value) <- entries.get(key)) {
            return Some((pos, value))
        }
        return entryAt(FloorIndex(key), pos.fileID)
    }

    public func afterExactOrLowerBound(pos: Position): Option<(Position, Position)> {
        let key = MacroPositionKey(pos)
        var index = FloorIndex(key)
        if (index > 0 && keys[index] == key && keys[index - 1].pos.fileID == pos.fileID) {
            index--
        }
        return entryAt(index, pos.fileID)
    }

    private func entryAt(index: Int64, file: UInt64): Option<(Position, Position)> {
        if (index < 0 || keys[index].pos.fileID != file) { return None }
        let key = keys[index]
        return Some((key.pos, entries.get(key).getOrThrow()))
    }
}

public class MacroCallDiagInfo {
    public var macroCallBegin: Position = DEFAULT_POSITION
    public var macroCallEnd: Position = DEFAULT_POSITION
    public var identifierPos: Position = DEFAULT_POSITION
    public var identifier: String = ""
    public var fullName: String = ""
    public var mcBegin: Position = DEFAULT_POSITION
    public var mcEnd: Position = DEFAULT_POSITION
    public var isForLSP: Bool = false
    public var isCurFile: Bool = false
    public var isCustom: Bool = false
    public var hasShownCode: Bool = false
    public let new2macroCallPosMap: DescPositionMap = DescPositionMap()
    public let new2originPosMap: DescPositionMap = DescPositionMap()
    public let originPosMap: DescPositionMap = DescPositionMap()

    public init() {}

    public func IsCustomAnnotation(): Bool {
        return isCustom && isCurFile
    }

    public func MacroCallKey(pos: Position): Position {
        return if (isCurFile) { pos } else { Position(0, pos.column) }
    }

    public func MapPos(pos: Position, isLowerBound!: Bool = false): Position {
        if (IsCustomAnnotation()) {
            return pos
        }
        if (macroCallBegin.fileID != pos.fileID) {
            return pos
        }
        // Expanded tokens are repacked onto the call line; other lines retain source positions.
        if (!isCurFile && pos.line != macroCallBegin.line) {
            return pos
        }
        let key = MacroCallKey(pos)
        if (isLowerBound) {
            if (isForLSP) {
                if (let Some(posIt) <- new2originPosMap.afterExactOrLowerBound(pos)) {
                    let sourcePos = getMacroCallEndPos(pos, posIt[0], posIt[1])
                    if (sourcePos.isCurFile) {
                        return sourcePos
                    }
                }
            }
            if (let Some(posIt) <- new2macroCallPosMap.lowerBound(key)) {
                if (isCurFile && posIt[0].line != pos.line) {
                    return pos
                }
                return getMacroCallEndPos(key, posIt[0], posIt[1])
            }
            return pos
        }
        if (isForLSP) {
            if (let Some(sourcePos) <- new2originPosMap.get(pos)) {
                if (sourcePos.isCurFile) {
                    return sourcePos
                }
            } else {
                return pos
            }
        }
        if (let Some(mapped) <- new2macroCallPosMap.get(key)) {
            return mapped
        }
        return pos
    }
}
