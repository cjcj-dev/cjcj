package cjcj::basic

public enum PositionStatus {
    | KEEP
    | IGNORE
}

private let POSITION_UINT32_MODULUS: Int64 = 4294967296
private let POSITION_UINT32_MASK: UInt64 = 0xffffffffu64
private let POSITION_INT64_SIGN_BIT: UInt64 = 0x8000000000000000u64
private let POSITION_LINE_COL_MASK: UInt64 = 0x3ffffffffffu64
private let POSITION_FILE_LINE_COL_MASK: UInt64 = 0x3fffffffffffffffu64

private func positionSignedInt64Bits(value: Int64): UInt64 {
    if (value >= 0) {
        return UInt64(value)
    }
    return POSITION_INT64_SIGN_BIT + UInt64(value - Int64.Min)
}

private func positionSignedInt32Bits(value: Int64): UInt32 {
    var remainder = value % POSITION_UINT32_MODULUS
    if (remainder < 0) {
        remainder += POSITION_UINT32_MODULUS
    }
    return UInt32(UInt64(remainder) & POSITION_UINT32_MASK)
}

private func addCoordinate(value: Int64, delta: Int64): Int64 {
    if ((delta > 0 && value > Int64.Max - delta) || (delta < 0 && value < Int64.Min - delta)) {
        throw IllegalArgumentException("position coordinate out of range")
    }
    return value + delta
}

private func subtractCoordinate(value: Int64, delta: Int64): Int64 {
    if ((delta > 0 && value < Int64.Min + delta) || (delta < 0 && value > Int64.Max + delta)) {
        throw IllegalArgumentException("position coordinate out of range")
    }
    return value - delta
}

// An exceptional coordinate tuple is immutable so Position copies stay independent.
private class WideCoordinates {
    let file: UInt64
    let row: Int64
    let col: Int64
    init(file: UInt64, row: Int64, col: Int64) {
        this.file = file
        this.row = row
        this.col = col
    }
}

public struct Position <: Hashable & Equatable<Position> {
    // Bits 0..19 hold the column, 20..41 the row, 42..61 the file.
    // The upper two bits carry the flags in both representations.
    private var bits: UInt64 = 0
    private var wide: Option<WideCoordinates> = None

    private mut func setCoordinates(file: UInt64, row: Int64, col: Int64): Unit {
        if (file < 0x100000 && row >= 0 && row < 0x400000 && col >= 0 && col < 0x100000) {
            bits = (bits & (3u64 << 62)) | (file << 42) | (UInt64(row) << 20) | UInt64(col)
            wide = None
        } else {
            wide = WideCoordinates(file, row, col)
        }
    }

    public mut prop fileID: UInt64 {
        get() { if (let Some(p) <- wide) { p.file } else { (bits >> 42) & 0xfffff } }
        set(value) { setCoordinates(value, line, column) }
    }

    public mut prop line: Int64 {
        get() { if (let Some(p) <- wide) { p.row } else { Int64((bits >> 20) & 0x3fffff) } }
        set(value) { setCoordinates(fileID, value, column) }
    }

    public mut prop column: Int64 {
        get() { if (let Some(p) <- wide) { p.col } else { Int64(bits & 0xfffff) } }
        set(value) { setCoordinates(fileID, line, value) }
    }
    public mut prop isCurFile: Bool {
        get() { (bits & (1u64 << 62)) != 0 }
        set(value) {
            let flag = 1u64 << 62
            bits = if (value) { bits | flag } else { bits & (UInt64.Max ^ flag) }
        }
    }

    public init() {}

    public init(fileID: UInt64, line: Int64, column: Int64) {
        setCoordinates(fileID, line, column)
    }

    public init(line: Int64, column: Int64) {
        setCoordinates(0, line, column)
    }

    public init(fileID: UInt64, line: Int64, column: Int64, curfile: Bool) {
        setCoordinates(fileID, line, column)
        this.isCurFile = curfile
    }

    @Frozen
    public operator func ==(rhs: Position): Bool {
        if (wide.isNone() && rhs.wide.isNone()) {
            return (bits & POSITION_LINE_COL_MASK) == (rhs.bits & POSITION_LINE_COL_MASK)
        }
        return line == rhs.line && column == rhs.column
    }

    @Frozen
    public operator func !=(rhs: Position): Bool {
        return !(this == rhs)
    }

    @Frozen
    public operator func <(rhs: Position): Bool {
        if (wide.isNone() && rhs.wide.isNone()) {
            return (bits & POSITION_LINE_COL_MASK) < (rhs.bits & POSITION_LINE_COL_MASK)
        }
        return line < rhs.line || (line == rhs.line && column < rhs.column)
    }

    @Frozen
    public func CompareFileLineCol(rhs: Position): Int64 {
        if (wide.isNone() && rhs.wide.isNone()) {
            let l = bits & POSITION_FILE_LINE_COL_MASK
            let r = rhs.bits & POSITION_FILE_LINE_COL_MASK
            return if (l < r) { -1 } else if (l > r) { 1 } else { 0 }
        }
        return compareFileLineColWide(rhs)
    }

    private func compareFileLineColWide(rhs: Position): Int64 {
        let lf = fileID
        let rf = rhs.fileID
        if (lf != rf) { return if (lf < rf) { -1 } else { 1 } }
        let ll = line
        let rl = rhs.line
        if (ll != rl) { return if (ll < rl) { -1 } else { 1 } }
        let lc = column
        let rc = rhs.column
        if (lc != rc) { return if (lc < rc) { -1 } else { 1 } }
        return 0
    }

    public operator func <=(rhs: Position): Bool {
        return this < rhs || this == rhs
    }

    public operator func >(rhs: Position): Bool {
        return !(this <= rhs)
    }

    public operator func >=(rhs: Position): Bool {
        return !(this < rhs)
    }

    public operator func +(rhs: Position): Position {
        if (fileID > UInt64.Max - rhs.fileID) { throw IllegalArgumentException("position file ID overflow") }
        return Position(fileID + rhs.fileID, addCoordinate(line, rhs.line), addCoordinate(column, rhs.column),
            isCurFile)
    }

    public mut func AddAssign(rhs: Position): Unit {
        let result = this + rhs
        setCoordinates(result.fileID, result.line, result.column)
    }

    public operator func +(width: Int64): Position {
        return addColumns(width)
    }

    public operator func -(rhs: Position): Position {
        if (fileID < rhs.fileID) { throw IllegalArgumentException("position file ID underflow") }
        return Position(fileID - rhs.fileID, subtractCoordinate(line, rhs.line), subtractCoordinate(column, rhs.column),
            isCurFile)
    }

    public mut func SubAssign(rhs: Position): Unit {
        let result = this - rhs
        setCoordinates(result.fileID, result.line, result.column)
    }

    public operator func -(width: Int64): Position {
        return subColumns(width)
    }

    public func addColumns(width: Int64): Position {
        return Position(fileID, line, addCoordinate(column, width), isCurFile)
    }

    public func subColumns(width: Int64): Position {
        return Position(fileID, line, subtractCoordinate(column, width), isCurFile)
    }

    public func toString(): String {
        return "(${fileID}, ${line}, ${column})"
    }

    public func ToString(): String {
        return toString()
    }

    public func IsZero(): Bool {
        return line == 0 && column == 0
    }

    public mut func Mark(newStatus: PositionStatus): Unit {
        match (newStatus) {
            case PositionStatus.IGNORE => bits = bits | (1u64 << 63)
            case PositionStatus.KEEP => bits = bits & (UInt64.Max >> 1)
        }
    }

    public func GetStatus(): PositionStatus {
        return if ((bits >> 63) != 0) { PositionStatus.IGNORE } else { PositionStatus.KEEP }
    }

    public func Hash64(): UInt64 {
        return (fileID << 32) ^ (positionSignedInt64Bits(line) << 16) ^ positionSignedInt64Bits(column)
    }

    public func Hash32(): UInt32 {
        return (positionSignedInt32Bits(line) << 16) ^ positionSignedInt32Bits(column)
    }

    public static func RestorePosFromHash(hash: UInt32): (Int64, Int64) {
        return (Int64(hash >> 16), Int64(hash & 0xffffu32))
    }

    @OverflowWrapping
    public func hashCode(): Int64 {
        return Int64(Hash32())
    }
}

public let INVALID_POSITION: Position = Position(0, 0, 0)
public let BEGIN_POSITION: Position = Position(0, 1, 1)
public let DEFAULT_POSITION: Position = Position(0, -1, -1)
