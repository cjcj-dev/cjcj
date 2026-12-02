package cjcj::ast

import cjcj::utils.CJC_ASSERT

public let INVALID_IDENTIFIER: String = "<invalid>"

// Position's exceptional-coordinate representation carries a managed reference.
// Keep the complete coordinates and flags inline for both identifier endpoints.
private struct IdentifierPosition {
    var fileID: UInt64
    let line: Int64
    let column: Int64
    let currentFile: Bool
    let ignore: Bool

    init(pos: Position) {
        fileID = pos.fileID
        line = pos.line
        column = pos.column
        currentFile = pos.isCurFile
        ignore = match (pos.GetStatus()) {
            case PositionStatus.IGNORE => true
            case PositionStatus.KEEP => false
        }
    }

    func Value(): Position {
        var pos = Position(fileID, line, column, currentFile)
        if (ignore) { pos.Mark(PositionStatus.IGNORE) }
        return pos
    }
}

public open class Identifier {
    private var strId: StrId = StrId.EMPTY
    private var beginPos = IdentifierPosition(INVALID_POSITION)
    private var endPos = IdentifierPosition(INVALID_POSITION)

    public init() {}

    public init(value: String) {
        strId = StringInterner.Global().Intern(value)
    }

    public init(value: String, begin: Position, end: Position) {
        strId = StringInterner.Global().Intern(value)
        beginPos = IdentifierPosition(begin)
        endPos = IdentifierPosition(end)
    }

    internal init(source: Identifier) {
        strId = source.strId
        beginPos = source.beginPos
        endPos = source.endPos
    }

    public func Val(): String {
        return StringInterner.Global().Materialize(strId)
    }

    public func StrIdValue(): StrId { strId }

    public func Valid(): Bool {
        return strId.raw != StrId.INVALID_IDENT.raw
    }

    public func Empty(): Bool {
        return strId.raw == StrId.EMPTY.raw
    }

    public func Begin(): Position {
        return beginPos.Value()
    }

    public func End(): Position {
        return endPos.Value()
    }

    public func Length(): Int64 {
        CJC_ASSERT(beginPos.line == endPos.line)
        return endPos.column - beginPos.column
    }

    public func ZeroPos(): Bool {
        return beginPos.line == 0 && beginPos.column == 0
    }

    public func SetValue(value: String): Unit {
        strId = StringInterner.Global().Intern(value)
    }

    public func SetPos(begin: Position, end: Position): Unit {
        beginPos = IdentifierPosition(begin)
        endPos = IdentifierPosition(end)
    }

    public func SetFileID(fileID: UInt64): Unit {
        beginPos.fileID = fileID
        endPos.fileID = fileID
    }

    public func Clear(): Unit {
        strId = StrId.EMPTY
        beginPos = IdentifierPosition(INVALID_POSITION)
        endPos = IdentifierPosition(INVALID_POSITION)
    }

    public operator func ==(right: Identifier): Bool {
        return strId.raw == right.strId.raw
    }

    public operator func !=(right: Identifier): Bool {
        return !(this == right)
    }

    public operator func ==(right: String): Bool {
        return StringInterner.Global().EqualsString(strId, right)
    }

    public operator func !=(right: String): Bool {
        return !(this == right)
    }

    public operator func +(postfix: String): String {
        return Val() + postfix
    }

    public func Append(value: String): Unit {
        SetValue(Val() + value)
    }

    public func ToString(): String {
        return "${Val()}, begin = ${Begin().ToString()}, end = ${End().ToString()}"
    }

    public func toString(): String {
        return Val()
    }
}

public class SrcIdentifier <: Identifier {
    private var raw: Bool = false

    public init() {
        super()
    }

    public init(value: String) {
        super(value, INVALID_POSITION, INVALID_POSITION)
    }

    public init(value: String, begin: Position, end: Position, isRaw: Bool) {
        super(value, begin, end)
        raw = isRaw
    }

    internal init(source: SrcIdentifier) {
        super(source)
        raw = source.raw
    }

    /*
     * Convenience constructor matching the historical parse-local SrcIdentifier
     * shape (value, rawValue, begin, end, isRaw). The separate rawValue is the
     * full source text (with backticks for raw identifiers); ast derives the
     * raw text from the stripped value plus the isRaw flag, so rawValue is
     * redundant and intentionally ignored here.
     */
    public init(value: String, rawValue: String, begin: Position, end: Position, isRaw: Bool) {
        super(value, begin, end)
        raw = isRaw
        let _ = rawValue
    }

    public func IsRaw(): Bool {
        return raw
    }

    public func SetRaw(value: Bool): Unit {
        raw = value
    }

    public func GetRawText(): String {
        return if (raw) { "`" + Val() + "`" } else { Val() }
    }

    public func GetRawPos(): Position {
        return if (raw) { Begin() - 1 } else { Begin() }
    }

    public func GetRawEndPos(): Position {
        return if (raw) { End() + 1 } else { End() }
    }
}
