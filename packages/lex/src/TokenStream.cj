package cjcj::lex

import cjcj::basic.{Position, PositionStatus, INVALID_POSITION, BEGIN_POSITION}
import std.collection.*

private const NO_INDEX: UInt32 = 0xffff_ffffu32
private const SOURCE_TEXT: UInt16 = 1
private const COOKED_TEXT: UInt16 = 2
private const SINGLE_QUOTE: UInt16 = 4
private const MACRO_COMMENT: UInt16 = 8
private const EXTENDED_SPAN: UInt16 = 16
private const RAW_TEXT: UInt16 = 32

public struct TokenId {
    public let raw: UInt32
    public init(raw: UInt32) { this.raw = raw }
    public init() { raw = NO_INDEX }
}

// The array element and both overflow tables are transitively primitive.
struct PackedToken {
    var kind: UInt16 = 0
    var flags: UInt16 = 0
    var delimiterNum: UInt32 = 1
    var beginOff: UInt32 = 0
    var endOffOrStrId: UInt32 = 0
    var origOrdinal: UInt32 = NO_INDEX
    var extSpanIdx: UInt32 = 0
    var packedSpan: UInt64 = 0
    init() {}
}

private struct SpanPoint {
    let file: UInt64
    let line: Int64
    let column: Int64
    let current: Bool
    let ignored: Bool

    init(p: Position) {
        file = p.fileID
        line = p.line
        column = p.column
        current = p.isCurFile
        ignored = match (p.GetStatus()) {
            case PositionStatus.IGNORE => true
            case _ => false
        }
    }

    func position(): Position {
        var p = Position(file, line, column, current)
        if (ignored) { p.Mark(PositionStatus.IGNORE) }
        return p
    }

    func fits(fileID: UInt64): Bool {
        return file == fileID && !current && !ignored && line >= 0 && line <= 0xffff &&
            column >= 0 && column <= 0xffff
    }

    func compact(): UInt64 { (UInt64(line) << 16) | UInt64(column) }

    func sameAs(other: SpanPoint): Bool {
        return file == other.file && line == other.line && column == other.column &&
            current == other.current && ignored == other.ignored
    }
}

private struct ExtTokenSpan {
    let begin: SpanPoint
    let end: SpanPoint
    init(begin: SpanPoint, end: SpanPoint) {
        this.begin = begin
        this.end = end
    }
}

private struct CookedStrSlot {
    let offset: Int64
    let length: Int64
    let next: UInt32
    init(offset: Int64, length: Int64, next: UInt32) {
        this.offset = offset
        this.length = length
        this.next = next
    }
}

private func copySpelling(bytes: Array<UInt8>): String {
    return unsafe { String.withRawData(bytes.clone()) }
}

private func grow<T>(array: Array<T>, needed: Int64, fill: T): Array<T> {
    let doubled = if (array.size == 0) { 8 } else { array.size * 2 }
    let result = Array<T>(if (needed > doubled) { needed } else { doubled }, repeat: fill)
    array.copyTo(result)
    return result
}

// Transient scanner result. sourceOffset identifies the spelling, which may
// exclude delimiters and can differ from the diagnostic span.
struct ScannedToken {
    var kind: TokenKind
    var text: String
    var begin: Position
    var end: Position
    var sourceOffset: Int64
    var delimiterNum: UInt32 = 1
    var isSingleQuote: Bool = false
    var commentForMacroDebug: Bool = false

    init(kind: TokenKind, text: String, begin: Position, end: Position, offset!: Int64 = -1) {
        this.kind = kind
        this.text = text
        this.begin = begin
        this.end = end
        sourceOffset = offset
    }

    init(kind: TokenKind) { this(kind, "", INVALID_POSITION, INVALID_POSITION) }

    init(t: Token) {
        this(t.kind, t.Value(), t.Begin(), t.End())
        delimiterNum = t.delimiterNum
        isSingleQuote = t.isSingleQuote
        commentForMacroDebug = t.commentForMacroDebug
    }
}

public class TokenStream {
    private let source: String
    private let borrowSource: Bool
    private let sourceBytes: Array<UInt8>
    private let fileID: UInt64
    // Token-input rows are immutable across scratch generations. Views bind to
    // the generation which produced their ID and can outlive a lexer reset.
    private let prefix: ?TokenStream
    private let prefixSize: Int64
    private var tokens = Array<PackedToken>()
    private var count: Int64 = 0
    private var cookedPoolBytes = Array<UInt8>()
    private var cookedEntries = Array<CookedStrSlot>()
    private var cookedHeads: ?HashMap<Int64, UInt32> = None
    private var cookedSize: Int64 = 0
    private var byteSize: Int64 = 0
    private var extSpans = Array<ExtTokenSpan>()
    private var spanCount: Int64 = 0

    public init(source: String, fileID: UInt64, borrowSource!: Bool = true) {
        this(source, fileID, borrowSource, None)
    }

    private init(source: String, fileID: UInt64, borrowSource: Bool, prefix: ?TokenStream) {
        this.borrowSource = borrowSource
        this.prefix = prefix
        this.prefixSize = if (let Some(base) <- prefix) { base.size } else { 0 }
        this.source = source
        this.sourceBytes = unsafe { source.rawData() }
        this.fileID = fileID
    }

    func withInputPrefix(): TokenStream { TokenStream(source, fileID, borrowSource, this) }
    func emptyScratch(capacity: Int64): TokenStream {
        let fresh = TokenStream(source, fileID, borrowSource, prefix)
        if (capacity > 0) { fresh.tokens = Array<PackedToken>(capacity, repeat: PackedToken()) }
        return fresh
    }

    public prop size: Int64 { get() { prefixSize + count } }

    // Both generations have the same immutable source and input prefix.
    func copyLive(previous: TokenStream, id: TokenId): TokenId {
        var row = previous.row(id)
        if ((row.flags & EXTENDED_SPAN) != 0) {
            row.extSpanIdx = appendSpan(previous.extSpans[Int64(row.extSpanIdx)])
        }
        if ((row.flags & COOKED_TEXT) != 0) { row.endOffOrStrId = intern(previous.textOf(id)) }
        return appendRow(row)
    }

    private func row(id: TokenId): PackedToken {
        if (Int64(id.raw) < prefixSize) { return prefix.getOrThrow().row(id) }
        return tokens[Int64(id.raw) - prefixSize]
    }

    private func intern(value: String): UInt32 {
        // Most scratch generations contain only literals and source slices.
        let heads = cookedHeads ?? HashMap<Int64, UInt32>()
        if (cookedHeads.isNone()) { cookedHeads = heads }
        let hash = value.hashCode()
        let head = heads.get(hash) ?? NO_INDEX
        var id = head
        while (id != NO_INDEX) {
            let slot = cookedEntries[Int64(id)]
            if (slot.length == value.size) {
                var i: Int64 = 0
                while (i < slot.length && cookedPoolBytes[slot.offset + i] == value[i]) { i++ }
                if (i == slot.length) { return id }
            }
            id = slot.next
        }
        let slot = CookedStrSlot(byteSize, value.size, head)
        if (byteSize + value.size > cookedPoolBytes.size) {
            cookedPoolBytes = grow(cookedPoolBytes, byteSize + value.size, 0u8)
        }
        unsafe { value.rawData().copyTo(cookedPoolBytes, 0, byteSize, value.size) }
        byteSize += value.size
        if (cookedSize == cookedEntries.size) { cookedEntries = grow(cookedEntries, cookedSize + 1, slot) }
        cookedEntries[cookedSize] = slot
        id = UInt32(cookedSize)
        heads[hash] = id
        cookedSize++
        return id
    }

    func append(t: ScannedToken, origin: UInt32): TokenId {
        var row = PackedToken()
        row.kind = UInt16(TokenKindIndex(t.kind))
        row.origOrdinal = origin
        row.delimiterNum = t.delimiterNum
        if (t.isSingleQuote) { row.flags |= SINGLE_QUOTE }
        if (t.commentForMacroDebug) { row.flags |= MACRO_COMMENT }
        if (t.kind == TokenKind.MULTILINE_RAW_STRING || ((t.kind == TokenKind.IDENTIFIER ||
            t.kind == TokenKind.PACKAGE_IDENTIFIER) && t.text.size > 2 && t.text[0] == b'`')) {
            row.flags |= RAW_TEXT
        }
        if (t.text != TOKENS[Int64(row.kind)]) {
            if (t.sourceOffset >= 0 && t.sourceOffset <= Int64(UInt32.Max) - t.text.size) {
                row.flags |= SOURCE_TEXT
                row.beginOff = UInt32(t.sourceOffset)
                row.endOffOrStrId = UInt32(t.sourceOffset + t.text.size)
            } else {
                row.flags |= COOKED_TEXT
                row.endOffOrStrId = intern(t.text)
            }
        }
        let begin = SpanPoint(t.begin)
        let end = SpanPoint(t.end)
        if (begin.fits(fileID) && end.fits(fileID)) {
            row.packedSpan = (begin.compact() << 32) | end.compact()
        } else {
            row.flags |= EXTENDED_SPAN
            row.extSpanIdx = appendSpan(ExtTokenSpan(begin, end))
        }
        return appendRow(row)
    }

    private func appendSpan(span: ExtTokenSpan): UInt32 {
        if (spanCount == extSpans.size) { extSpans = grow(extSpans, spanCount + 1, span) }
        extSpans[spanCount] = span
        spanCount++
        return UInt32(spanCount - 1)
    }

    private func appendRow(row: PackedToken): TokenId {
        if (size >= Int64(NO_INDEX)) { throw IllegalArgumentException("token stream exceeds TokenId range") }
        if (count == tokens.size) { tokens = grow(tokens, count + 1, row) }
        tokens[count] = row
        let id = TokenId(UInt32(size))
        count++
        return id
    }

    // The caller owns the just-appended tail and has not exposed its ID yet.
    func reuseIdenticalTail(recorded: TokenId, tail: TokenId): TokenId {
        let a = row(recorded)
        let b = row(tail)
        // Cooked spellings are interned, so equal string IDs already share all pool bytes.
        if (a.kind != b.kind || a.flags != b.flags || a.delimiterNum != b.delimiterNum ||
            a.origOrdinal != b.origOrdinal || a.beginOff != b.beginOff ||
            a.endOffOrStrId != b.endOffOrStrId || a.packedSpan != b.packedSpan) { return tail }
        if ((b.flags & EXTENDED_SPAN) != 0) {
            let previous = extSpans[Int64(a.extSpanIdx)]
            let added = extSpans[Int64(b.extSpanIdx)]
            if (!previous.begin.sameAs(added.begin) || !previous.end.sameAs(added.end)) { return tail }
            spanCount--
        }
        count--
        return recorded
    }

    public func synthetic(kind: TokenKind, text: String, begin: Position, end: Position): TokenView {
        return view(append(ScannedToken(kind, text, begin, end), NO_INDEX))
    }

    public func store(t: Token): TokenView {
        return view(append(ScannedToken(t), NO_INDEX))
    }

    public func view(id: TokenId): TokenView {
        if (Int64(id.raw) < prefixSize) { return prefix.getOrThrow().view(id) }
        return TokenView(this, id, if (id.raw == NO_INDEX) { TokenKind.SENTINEL } else { kindOf(id) })
    }

    func kindOf(id: TokenId): TokenKind { TokenKindFromIndex(row(id).kind) }
    func origin(id: TokenId): Int64 { Int64(row(id).origOrdinal) }
    func flags(id: TokenId): UInt16 { row(id).flags }
    func delimiter(id: TokenId): UInt32 { row(id).delimiterNum }

    func position(id: TokenId, begin: Bool): Position {
        if (id.raw == NO_INDEX) { return BEGIN_POSITION }
        if (Int64(id.raw) < prefixSize) { return prefix.getOrThrow().position(id, begin) }
        let row = row(id)
        if ((row.flags & EXTENDED_SPAN) != 0) {
            let span = extSpans[Int64(row.extSpanIdx)]
            return if (begin) { span.begin.position() } else { span.end.position() }
        }
        let point = if (begin) { row.packedSpan >> 32 } else { row.packedSpan }
        return Position(fileID, Int64((point >> 16) & 0xffff), Int64(point & 0xffff))
    }

    func textOf(id: TokenId): String {
        if (id.raw == NO_INDEX) { return "" }
        if (Int64(id.raw) < prefixSize) { return prefix.getOrThrow().textOf(id) }
        let row = row(id)
        if ((row.flags & SOURCE_TEXT) != 0) {
            return slice(Int64(row.beginOff), Int64(row.endOffOrStrId))
        }
        if ((row.flags & COOKED_TEXT) != 0) {
            let slot = cookedEntries[Int64(row.endOffOrStrId)]
            return copySpelling(cookedPoolBytes[slot.offset..slot.offset + slot.length])
        }
        return TOKENS[Int64(row.kind)]
    }

    func slice(begin: Int64, end: Int64): String {
        if (!borrowSource) { return copySpelling(sourceBytes[begin..end]) }
        // Error recovery can split an ill-formed UTF-8 sequence. Preserve its
        // bytes even when String's checked range operator rejects the boundary.
        if ((begin < sourceBytes.size && (sourceBytes[begin] & 0xc0) == 0x80) ||
            (end < sourceBytes.size && (sourceBytes[end] & 0xc0) == 0x80)) {
            return unsafe { String.fromUtf8Unchecked(sourceBytes[begin..end]) }
        }
        return source[begin..end]
    }

    // The lexer borrows this immutable backing only for reading.
    func bytes(): Array<UInt8> { sourceBytes }
}

public struct TokenView {
    private let stream: TokenStream
    public let id: TokenId
    public var kind: TokenKind
    init(stream: TokenStream, id: TokenId, kind: TokenKind) {
        this.stream = stream
        this.id = id
        this.kind = kind
    }
    public func Begin(): Position { stream.position(id, true) }
    public func End(): Position { stream.position(id, false) }
    public func Value(): String { stream.textOf(id) }
    public prop commentForMacroDebug: Bool {
        get() { id.raw != NO_INDEX && (stream.flags(id) & MACRO_COMMENT) != 0 }
    }
    public func materialize(): Token {
        var t = Token(kind, Value(), Begin(), End(), cmtForMacDebug: commentForMacroDebug)
        if (id.raw != NO_INDEX) {
            t.delimiterNum = stream.delimiter(id)
            t.isSingleQuote = (stream.flags(id) & SINGLE_QUOTE) != 0
        }
        return t
    }
}

public struct TokenWindow {
    private let stream: TokenStream
    private let ids: Option<ArrayList<TokenId>>
    private let single: TokenId
    init(stream: TokenStream, ids: ArrayList<TokenId>) {
        this.stream = stream
        this.ids = ids
        single = TokenId()
    }
    // A one-token snapshot must survive consumption of the lookahead cache.
    init(stream: TokenStream, id: TokenId) {
        this.stream = stream
        ids = None
        single = id
    }
    public prop size: Int64 { get() { if (let Some(list) <- ids) { list.size } else { 1 } } }
    public func isEmpty(): Bool { size == 0 }
    public operator func [](index: Int64): TokenView {
        if (let Some(list) <- ids) { return stream.view(list[index]) }
        if (index != 0) { throw IndexOutOfBoundsException() }
        return stream.view(single)
    }
    func materialize(): ArrayList<Token> {
        let result = ArrayList<Token>(size)
        for (index in 0..size) { result.add(this[index].materialize()) }
        return result
    }
}
