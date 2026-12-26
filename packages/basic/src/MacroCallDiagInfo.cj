package cjcj::basic

import std.collection.*
import std.sort.sort

private func getMacroCallEndPos(isCurFile: Bool, key: UInt32, first: UInt32, second: Position): Position {
    var end = second
    if (!isCurFile) {
        let columnOffset = if (key > first) { key - first } else { 0u32 }
        return end.addColumns(Int64(columnOffset))
    }
    let keyPos = Position.RestorePosFromHash(key)
    let firstPos = Position.RestorePosFromHash(first)
    let lineOffset = if (keyPos[0] > firstPos[0]) { keyPos[0] - firstPos[0] } else { 0 }
    if (lineOffset > 0) {
        end.line += lineOffset
        end.column = keyPos[1]
        return end
    }
    let columnOffset = if (key > first) { key - first } else { 0u32 }
    return end.addColumns(Int64(columnOffset))
}

private func getMacroCallEndPosForLsp(newPos: UInt32, first: UInt32, second: Position): Position {
    var end = second
    let keyPos = Position.RestorePosFromHash(newPos)
    let firstPos = Position.RestorePosFromHash(first)
    let lineOffset = if (keyPos[0] > firstPos[0]) { keyPos[0] - firstPos[0] } else { 0 }
    if (lineOffset > 0) {
        end.line += lineOffset
        end.column = keyPos[1]
        return end
    }
    let columnOffset = if (newPos > first) { newPos - first } else { 0u32 }
    return end.addColumns(Int64(columnOffset))
}

public class DescPositionMap {
    // Origin maps are populated once for every token in a macro input. A TreeMap allocates a
    // managed node per token and makes this write-heavy path disproportionately expensive for
    // large parenthesis-less macro inputs (for example an entire test class). Exact lookups are
    // the common operation; keep a compact key list only for the existing lower-bound scans.
    private let entries: HashMap<UInt32, Position> = HashMap<UInt32, Position>()
    private let keys: ArrayList<UInt32> = ArrayList<UInt32>()
    private var isSorted: Bool = true
    private var lastKey: UInt32 = 0u32
    private var hasLastKey: Bool = false

    public init() {}

    public func size(): Int64 {
        return entries.size
    }

    public func clear(): Unit {
        entries.clear()
        keys.clear()
        isSorted = true
        lastKey = 0u32
        hasLastKey = false
    }

    public func contains(key: UInt32): Bool {
        return entries.contains(key)
    }

    public func get(key: UInt32): Option<Position> {
        return entries.get(key)
    }

    public func put(key: UInt32, value: Position): Unit {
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
    // range and therefore remains safe for an empty map and UInt32 boundary keys.
    private func FloorIndex(key: UInt32): Int64 {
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

    public func lowerBound(key: UInt32): Option<(UInt32, Position)> {
        if (let Some(value) <- entries.get(key)) {
            return Some((key, value))
        }
        let index = FloorIndex(key)
        if (index < 0) {
            return None
        }
        let entryKey = keys[index]
        return Some((entryKey, entries.get(entryKey).getOrThrow()))
    }

    public func afterExactOrLowerBound(key: UInt32): Option<(UInt32, Position)> {
        EnsureSorted()
        var low: Int64 = 0
        var high: Int64 = keys.size
        while (low < high) {
            let mid = low + (high - low) / 2
            if (keys[mid] < key) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if (low < keys.size && keys[low] == key && low > 0) {
            let entryKey = keys[low - 1]
            return Some((entryKey, entries.get(entryKey).getOrThrow()))
        }
        if (low < keys.size && keys[low] == key) {
            let entryKey = keys[low]
            return Some((entryKey, entries.get(entryKey).getOrThrow()))
        }
        let index = FloorIndex(key)
        if (index < 0) {
            return None
        }
        let entryKey = keys[index]
        return Some((entryKey, entries.get(entryKey).getOrThrow()))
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
        let key = if (isCurFile) { pos.Hash32() } else { UInt32(pos.column) }
        if (isLowerBound) {
            if (isForLSP) {
                if (let Some(posIt) <- new2originPosMap.afterExactOrLowerBound(pos.Hash32())) {
                    let sourcePos = getMacroCallEndPosForLsp(pos.Hash32(), posIt[0], posIt[1])
                    if (sourcePos.isCurFile) {
                        return sourcePos
                    }
                }
            }
            if (let Some(posIt) <- new2macroCallPosMap.lowerBound(key)) {
                if (isCurFile && Position.RestorePosFromHash(posIt[0])[0] != pos.line) {
                    return pos
                }
                return getMacroCallEndPos(isCurFile, key, posIt[0], posIt[1])
            }
            return pos
        }
        if (isForLSP) {
            if (let Some(sourcePos) <- new2originPosMap.get(pos.Hash32())) {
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
