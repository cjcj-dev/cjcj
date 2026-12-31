package cjcj::lex

import cjcj::basic.*
import cjcj::utils.IsAlnum as UtilsIsAlnum
import cjcj::utils.IsASCIIIdContinue as UtilsIsASCIIIdContinue
import cjcj::utils.IsASCIIIdStart as UtilsIsASCIIIdStart
import cjcj::utils.IsCJXIDStart as UtilsIsCJXIDStart
import cjcj::utils.IsDigit as UtilsIsDigit
import cjcj::utils.IsLegalUnicode
import cjcj::utils.IsXDigit as UtilsIsXDigit
import cjcj::utils.IsXIDContinue as UtilsIsXIDContinue
import cjcj::utils.NFC as UtilsNFC
import cjcj::utils.CJC_ABORT
import cjcj::utils.CJC_ASSERT
import std.collection.*
import std.convert.*

func rawDelimiterCount(length: Int64): Option<UInt32> {
    if (length < 0 || length > Int64(UInt32.Max)) { return None }
    return UInt32(length)
}

public let BYTE_X_FLAG: UInt8 = 0x80u8
public let BYTE_2_FLAG: UInt8 = 0xc0u8
public let BYTE_3_FLAG: UInt8 = 0xe0u8
public let BYTE_4_FLAG: UInt8 = 0xf0u8
public let BYTE_5_FLAG: UInt8 = 0xf8u8
public let BYTE_6_FLAG: UInt8 = 0xfcu8
public let LOW_6_BIT_MASK: UInt32 = 0x3fu32
public let LOW_5_BIT_MASK: UInt32 = 0x1fu32
public let LOW_4_BIT_MASK: UInt32 = 0x0fu32
public let LOW_3_BIT_MASK: UInt32 = 0x07u32
public let LOW_2_BIT_MASK: UInt32 = 0x03u32
public let LOW_1_BIT_MASK: UInt32 = 0x01u32
public let UTF8_1_MAX: UInt32 = 0x7fu32
public let UTF8_2_MAX: UInt32 = 0x07ffu32
public let UTF8_3_MAX: UInt32 = 0xffffu32
public let UTF8_4_MAX: UInt32 = 0x10ffffu32
public let UTF8_5_MAX: UInt32 = 0x3ffffffu32
public let UTF8_6_MAX: UInt32 = 0x7fffffffu32
public let LEFT_SHIFT_30: UInt8 = 30u8
public let LEFT_SHIFT_24: UInt8 = 24u8
public let LEFT_SHIFT_18: UInt8 = 18u8
public let LEFT_SHIFT_12: UInt8 = 12u8
public let LEFT_SHIFT_6: UInt8 = 6u8
public let BYTE_4_BASE: UInt32 = 65536u32
public let BYTE_3_BASE: UInt32 = 2048u32
public let BYTE_2_BASE: UInt32 = 128u32
public let BYTE_1_STEP: UInt8 = 1u8
public let BYTE_2_STEP: UInt8 = 2u8
public let BYTE_3_STEP: UInt8 = 3u8
public let BYTE_4_STEP: UInt8 = 4u8
public let BYTE_5_STEP: UInt8 = 5u8
public let BYTE_6_STEP: UInt8 = 6u8
public let ERROR_UTF8: Int64 = -2
public let BYTE_3_INDEX: UInt8 = 2u8
public let BYTE_4_INDEX: UInt8 = 3u8
public let BYTE_5_INDEX: UInt8 = 4u8
public let BYTE_6_INDEX: UInt8 = 5u8
public let UNICODE_MAX_NUM: Int64 = 8
public let BIN_BASE: Int64 = 2
public let OCT_BASE: Int64 = 8
public let DEC_BASE: Int64 = 10
public let HEX_BASE: Int64 = 16

private enum LexerContext {
    | NORMAL
    | QUOTE
}

private func LexerContextIndex(ctx: LexerContext): Int64 {
    return match (ctx) {
        case LexerContext.NORMAL => 0
        case LexerContext.QUOTE => 1
    }
}

extend LexerContext <: Equatable<LexerContext> {
    public operator func ==(right: LexerContext): Bool {
        return LexerContextIndex(this) == LexerContextIndex(right)
    }

    public operator func !=(right: LexerContext): Bool {
        return !(this == right)
    }
}

public struct LexerConfig {
    public var fileID: UInt64 = 0u64
    public var posBase: Position = BEGIN_POSITION
    public var collectTokenStream: Bool = false
    public var splitAmbiguousToken: Bool = true

    public init() {}

    public init(
        fileID!: UInt64 = 0u64,
        posBase!: Position = BEGIN_POSITION,
        collectTokenStream!: Bool = false,
        splitAmbiguousToken!: Bool = true
    ) {
        this.fileID = fileID
        this.posBase = posBase
        this.collectTokenStream = collectTokenStream
        this.splitAmbiguousToken = splitAmbiguousToken
    }
}

// Offsets into this lexer-owned buffer are copied out when a spelling escapes.
private func inputSpellings(tokens: Array<Token>): String {
    let text = StringBuilder()
    for (token in tokens) {
        if (token.Value() != TokenKindLiteral(token.kind)) {
            if (text.size + token.Value().size > Int64(UInt32.Max)) { return "" }
            text.append(token.Value())
        }
    }
    return text.toString()
}

private func byteString(value: UInt8): String {
    return String.fromUtf8([value])
}

private func isDigit(value: Int64): Bool {
    return UtilsIsDigit(value)
}

private func isHexDigit(value: Int64): Bool {
    return UtilsIsXDigit(value)
}

private func isAlnum(value: Int64): Bool {
    return UtilsIsAlnum(value)
}

private func lowerByte(value: UInt8): UInt8 {
    if (value >= b'A' && value <= b'Z') {
        return value + 32u8
    }
    return value
}

private func isAsciiIdentifierStart(value: Int64): Bool {
    if (value < 0 || value > 127) {
        return false
    }
    return UtilsIsASCIIIdStart(UInt32(value))
}

private func isAsciiIdentifierContinue(value: Int64): Bool {
    if (value < 0 || value > 127) {
        return false
    }
    return UtilsIsASCIIIdContinue(UInt32(value))
}

private func isCJXIDStart(value: Int64): Bool {
    if (value < 0 || value > 0x10ffff) {
        return false
    }
    return UtilsIsCJXIDStart(UInt32(value))
}

private func isXIDContinue(value: Int64): Bool {
    if (value < 0 || value > 0x10ffff) {
        return false
    }
    return UtilsIsXIDContinue(UInt32(value))
}

private func NormalizeIdentifierNFC(value: String): String {
    return UtilsNFC(value)
}

private func isLegalEscape(value: Int64): Bool {
    return value == Int64(b't') || value == Int64(b'b') || value == Int64(b'r') || value == Int64(b'n') ||
        value == Int64(b'f') || value == Int64(b'v') || value == Int64(b'0') || value == Int64(b'\'') ||
        value == Int64(b'"') || value == Int64(b'\\')
}

private func isMacroEscape(value: UInt8): Bool {
    return value == b'$' || value == b'@' || value == b'(' || value == b')' || value == b'[' || value == b']'
}

private func isQuote(value: Int64): Bool {
    return value == Int64(b'\'') || value == Int64(b'"')
}

/**
 * Returns the line index that contains `offset`, i.e. the largest `idx` such that
 * every `lineOffsets[1..idx]` is `<= offset` (0 when `lineOffsets[1] > offset`).
 * This is exactly what the former linear scan from index 0 computed, given that
 * `lineOffsets` is non-decreasing (TryRegisterLineOffset only appends strictly
 * larger offsets; Reset restores a saved copy). `hint` is a previous result used as
 * a monotonic cursor (O(1) for in-order queries); any hint value is accepted and
 * a miss falls back to an O(log N) binary search.
 */
func lineIndexForOffset(lineOffsets: ArrayList<Int64>, offset: Int64, hint: Int64): Int64 {
    let size = lineOffsets.size
    // Bounds are compared against `size - 1` / `size - 2` (cannot overflow: size >= 0)
    // instead of computing `hint + 1` first, so any Int64 hint (e.g. Int64.Max) is safe.
    // Inside the branch 0 <= hint <= size - 2, hence `hint + 1` and `hint + 2` are <= size.
    if (hint >= 0 && hint < size - 1 && lineOffsets[hint] <= offset) {
        if (lineOffsets[hint + 1] > offset) {
            return hint
        }
        if (hint >= size - 2 || lineOffsets[hint + 2] > offset) {
            return hint + 1
        }
    }
    // First index in [1, size) whose line offset is > offset; the answer is one before it.
    var lo: Int64 = 1
    var hi: Int64 = size
    while (lo < hi) {
        // 1 <= lo < hi <= size: overflow-safe midpoint (no `lo + hi` intermediate)
        let mid = lo + (hi - lo) / 2
        if (lineOffsets[mid] <= offset) {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return lo - 1
}

public class Lexer {
    private let diag: DiagnosticEngine
    private let source: Source
    private let input: String
    private let bytes: Array<Byte>
    private let fileID: UInt64
    private var pNext: Int64 = 0
    private var pCurrent: Int64 = 0
    private var pResetNext: Int64 = 0
    private var pResetCurrent: Int64 = 0
    private var currentChar: Int64 = -1
    private var ehEnabled: Bool = false
    private var resetLineCount: Int64 = 1
    private var tokenKind: TokenKind = TokenKind.ILLEGAL
    private var pos: Position = BEGIN_POSITION
    private let posBase: Position
    private let splitAmbiguousToken: Bool
    private let lineOffsetsFromBase: ArrayList<Int64> = ArrayList<Int64>()
    // Monotonic cursor for GetPos: the line index returned by the previous lookup.
    // Only a hint; lineIndexForOffset validates it, so Reset() needs no fix-up.
    private var lastLineIdx: Int64 = 0
    private var activeStream: TokenStream
    public prop stream: TokenStream { get() { activeStream } }
    private var eofId = TokenId()
    private var lookAheadCache = ArrayList<TokenId>()
    private var resetLookAheadCache = ArrayList<TokenId>()
    private var enableScan: Bool = true
    private var inputEnd: Int64 = 0
    private var inputTokenCount: Int64 = 0
    private var curToken = TokenId(0)
    private var resetToken = TokenId(0)
    private var splitTokenOffset: Int64 = 0
    private var resetSplitTokenOffset: Int64 = 0
    private var lastTokenStart: Int64 = 0
    private var resetLastTokenStart: Int64 = 0
    private var enableCollect: Bool = false
    private var enableCollectTokenStream: Bool = false
    private let collectTokensFindCache: HashSet<Position> = HashSet<Position>()
    private let collectTokens = ArrayList<TokenId>()
    private let orderedTokens = ArrayList<TokenId>()
    private let stringPartsMap: HashMap<Position, ArrayList<StringPart>> = HashMap<Position, ArrayList<StringPart>>()
    private let comments = ArrayList<TokenId>()
    private var resetCommentsSize: Int64 = 0
    private var success: Bool = true
    private let stringStarts: ArrayList<(Int64, Bool)> = ArrayList<(Int64, Bool)>()
    private let interpolations: ArrayList<Int64> = ArrayList<Int64>()
    private let ctx: ArrayList<LexerContext> = ArrayList<LexerContext>()

    public init(fileID: UInt64, input: String, diag: DiagnosticEngine, sm: SourceManager, cts!: Bool = false) {
        this(input, diag, sm, LexerConfig(fileID: fileID, posBase: Position(fileID, 1, 1), collectTokenStream: cts))
    }

    public init(fileID: UInt64, input: String, diag: DiagnosticEngine, sm: SourceManager, pos: Position) {
        this(input, diag, sm, LexerConfig(fileID: fileID, posBase: pos))
    }

    public init(input: String, diag: DiagnosticEngine, sm: SourceManager, cts!: Bool = false, splitAmbi!: Bool = true) {
        this(input, diag, sm, LexerConfig(collectTokenStream: cts, splitAmbiguousToken: splitAmbi))
    }

    public init(input: String, diag: DiagnosticEngine, sm: SourceManager, pos: Position, cts!: Bool = false) {
        this(input, diag, sm, LexerConfig(posBase: pos, collectTokenStream: cts))
    }

    public init(input: String, diag: DiagnosticEngine, source: Source, pos: Position, cts!: Bool = false) {
        this(input, diag, source, LexerConfig(posBase: pos, collectTokenStream: cts))
    }

    public init(inputTokens: Array<Token>, diag: DiagnosticEngine, sm: SourceManager, cts!: Bool = false) {
        this(inputTokens, diag, sm, LexerConfig(collectTokenStream: cts))
    }

    private init(input: String, diag: DiagnosticEngine, sm: SourceManager, args: LexerConfig) {
        this(input, diag, sm.GetSource(args.fileID), args)
    }

    private init(input: String, diag: DiagnosticEngine, source: Source, args: LexerConfig) {
        this.diag = diag
        this.source = source
        this.input = input
        this.activeStream = TokenStream(input, args.posBase.fileID)
        this.bytes = activeStream.bytes()
        this.fileID = args.fileID
        this.posBase = args.posBase
        this.splitAmbiguousToken = args.splitAmbiguousToken
        this.enableCollectTokenStream = args.collectTokenStream
        lineOffsetsFromBase.add(0)
        EnterNormalMod()
    }

    private init(inputTokens: Array<Token>, diag: DiagnosticEngine, sm: SourceManager, args: LexerConfig) {
        this.diag = diag
        this.source = sm.GetSource(args.fileID)
        this.input = ""
        let spellings = inputSpellings(inputTokens)
        let inputFile = if (inputTokens.isEmpty()) { args.fileID } else { inputTokens[0].Begin().fileID }
        this.activeStream = TokenStream(spellings, inputFile, borrowSource: false)
        this.bytes = activeStream.bytes()
        this.fileID = args.fileID
        this.posBase = args.posBase
        this.splitAmbiguousToken = args.splitAmbiguousToken
        this.enableCollectTokenStream = args.collectTokenStream
        this.enableScan = false
        lineOffsetsFromBase.add(0)
        EnterNormalMod()
        var spellingOffset: Int64 = 0
        inputTokenCount = inputTokens.size
        for (index in 0..inputTokens.size) {
            let token = inputTokens[index]
            if (token.kind == TokenKind.IDENTIFIER && LookupKeyword(token.Value()) != TokenKind.IDENTIFIER) {
                let tempLexer = Lexer(token.Value(), diag, sm, LexerConfig(posBase: token.Begin()))
                var expanded = tempLexer.NextView()
                while (expanded.kind != TokenKind.END) {
                    stream.append(ScannedToken(expanded.kind, expanded.Value(), expanded.Begin(), expanded.End()), UInt32(index))
                    expanded = tempLexer.NextView()
                }
            } else {
                var scanned = ScannedToken(token)
                if (!spellings.isEmpty()) { scanned.sourceOffset = spellingOffset }
                stream.append(scanned, UInt32(index))
            }
            if (token.Value() != TokenKindLiteral(token.kind)) { spellingOffset += token.Value().size }
        }
        inputEnd = stream.size
        if (!enableCollectTokenStream) { activeStream = stream.withInputPrefix() }
        if (!inputTokens.isEmpty()) {
            pos = inputTokens[inputTokens.size - 1].End()
        } else {
            pos = Position(0u64, 0, 0)
        }
    }

    public func Next(): Token { NextView().materialize() }

    public func NextView(): TokenView {
        reclaimScratch()
        let id = if (lookAheadCache.isEmpty()) { Scan() } else { lookAheadCache.remove(at: 0) }
        lastTokenStart = stream.origin(id)
        if (enableCollect) {
            let begin = stream.position(id, true)
            if (collectTokensFindCache.add(begin)) { collectTokens.add(id) }
        }
        return stream.view(id)
    }

    public func LookAhead(num: Int64): ArrayList<Token> { LookAheadViews(num).materialize() }

    public func LookAheadViews(num: Int64): TokenWindow {
        reclaimScratch()
        while (lookAheadCache.size < num) {
            let id = Scan()
            let kind = stream.kindOf(id)
            if (kind != TokenKind.COMMENT) { lookAheadCache.add(id) }
            if (kind == TokenKind.END) { break }
        }
        return TokenWindow(stream, lookAheadCache)
    }

    public func Seeing(kinds: Array<TokenKind>, skipNewline!: Bool = false, skipComments!: Bool = true): Bool {
        reclaimScratch()
        ReserveToken(kinds.size + 1, skipNewline, skipComments)
        var kindIndex: Int64 = 0
        var cacheIndex: Int64 = 0
        while (kindIndex < kinds.size && cacheIndex < lookAheadCache.size) {
            let kind = stream.kindOf(lookAheadCache[cacheIndex])
            cacheIndex++
            if (skipNewline && kind == TokenKind.NL) {
                continue
            }
            if (kinds[kindIndex] != kind) {
                return false
            }
            kindIndex++
        }
        return kindIndex == kinds.size
    }

    public func LookAheadSkipNL(num: Int64): ArrayList<Token> { LookAheadViewsSkipNL(num).materialize() }

    public func LookAheadViewsSkipNL(num: Int64): TokenWindow {
        reclaimScratch()
        let result = ArrayList<TokenId>()
        var i: Int64 = 0
        while (result.size < num) {
            let cached = i < lookAheadCache.size
            let id = if (cached) { lookAheadCache[i] } else { Scan() }
            let kind = stream.kindOf(id)
            if (kind != TokenKind.COMMENT) {
                if (!cached) { lookAheadCache.add(id) }
                if (kind != TokenKind.NL) { result.add(id) }
            }
            if (!cached && kind == TokenKind.END) { break }
            if (cached || kind != TokenKind.COMMENT) { i++ }
        }
        return TokenWindow(stream, result)
    }

    public func GetComments(): Array<Token> {
        let ret = TokenWindow(stream, comments).materialize().toArray()
        comments.clear()
        reclaimScratch()
        return ret
    }

    public func OrderedTokens(): TokenWindow { TokenWindow(stream, orderedTokens) }

    public func GetTokenStream(): TreeSet<Token> {
        let result = TreeSet<Token>()
        for (id in orderedTokens) { result.add(stream.view(id).materialize()) }
        return result
    }

    public func EnterQuoteMod(): Unit {
        ctx.add(LexerContext.QUOTE)
    }

    public func ExitQuoteMod(): Unit {
        CJC_ASSERT(!ctx.isEmpty() && ctx[ctx.size - 1] == LexerContext.QUOTE)
        ctx.remove(at: ctx.size - 1)
    }

    public func EnterNormalMod(): Unit {
        ctx.add(LexerContext.NORMAL)
    }

    public func ExitNormalMod(): Unit {
        CJC_ASSERT(!ctx.isEmpty() && ctx[ctx.size - 1] == LexerContext.NORMAL)
        ctx.remove(at: ctx.size - 1)
    }

    public func SetResetPoint(): Unit {
        pResetCurrent = pCurrent
        pResetNext = pNext
        resetLookAheadCache = ArrayList<TokenId>(lookAheadCache)
        resetLineCount = lineOffsetsFromBase.size
        resetToken = curToken
        resetSplitTokenOffset = splitTokenOffset
        resetLastTokenStart = lastTokenStart
        resetCommentsSize = comments.size
    }

    public func Reset(): Unit {
        pCurrent = pResetCurrent
        pNext = pResetNext
        lookAheadCache = ArrayList<TokenId>(resetLookAheadCache)
        // Line starts are append-only between checkpoints.
        lineOffsetsFromBase.remove(resetLineCount..lineOffsetsFromBase.size)
        curToken = resetToken
        splitTokenOffset = resetSplitTokenOffset
        lastTokenStart = resetLastTokenStart
        while (comments.size > resetCommentsSize) {
            comments.remove(at: comments.size - 1)
        }
        reclaimScratch(force: true)
    }

    // A returned TokenView (including parser locals and saved ParserScopes)
    // keeps its old owner. Only lexer-owned IDs move into the new generation.
    private func reclaimScratch(force!: Bool = false): Unit {
        if (enableCollectTokenStream || stream.size == inputEnd) { return }
        let live = lookAheadCache.size + resetLookAheadCache.size + comments.size + collectTokens.size
        if (!force && stream.size - inputEnd <= 32 + 2 * live) { return }
        let previous = stream
        let fresh = previous.emptyScratch()
        if (live == 0 && eofId.raw == UInt32.Max) {
            activeStream = fresh
            return
        }
        let moved = HashMap<UInt32, TokenId>()
        let move = { id: TokenId =>
            if (Int64(id.raw) < inputEnd) { return id }
            if (let Some(copy) <- moved.get(id.raw)) { return copy }
            let copy = fresh.copyLive(previous, id)
            moved[id.raw] = copy
            return copy
        }
        // A published lookahead window still resolves IDs in its original owner.
        let ahead = ArrayList<TokenId>(lookAheadCache.size)
        for (id in lookAheadCache) { ahead.add(move(id)) }
        lookAheadCache = ahead
        for (ids in [resetLookAheadCache, comments, collectTokens]) {
            for (i in 0..ids.size) { ids[i] = move(ids[i]) }
        }
        if (eofId.raw != UInt32.Max) { eofId = move(eofId) }
        activeStream = fresh
    }

    public func GetPosBase(): Position {
        return posBase
    }

    public func GetFileID(): UInt64 {
        return fileID
    }

    // Token equality for interpolation parts compares line and column only.
    private func stringPartKey(p: Position): Position { Position(p.line, p.column) }

    public func ClearStringParts(t: Token): Unit {
        if (stringPartsMap.contains(stringPartKey(t.Begin()))) {
            stringPartsMap.remove(stringPartKey(t.Begin()))
        }
    }

    public func SetEHEnabled(enabled: Bool): Unit {
        ehEnabled = enabled
    }

    public func GetStrParts(t: Token): ArrayList<StringPart> {
        CJC_ASSERT(t.kind == TokenKind.STRING_LITERAL || t.kind == TokenKind.MULTILINE_STRING)
        if (!enableScan) {
            let multiLine = t.kind == TokenKind.MULTILINE_STRING
            let contentBegin = if (multiLine) {
                Position(t.Begin().fileID, t.Begin().line + 1, 1)
            } else {
                t.Begin() + 1
            }
            let tempLexer = Lexer(t.Value(), diag, source, LexerConfig(posBase: contentBegin))
            tempLexer.SetEHEnabled(ehEnabled)
            return tempLexer.ScanTokenStringParts(multiLine)
        }
        if (let Some(parts) <- stringPartsMap.get(stringPartKey(t.Begin()))) {
            return parts
        }
        CJC_ASSERT(false)
        return ArrayList<StringPart>()
    }

    private func ScanTokenStringParts(multiLine: Bool): ArrayList<StringPart> {
        let parts = ArrayList<StringPart>()
        var begin: Int64 = 0
        var beginPos = GetPos(begin)
        stringStarts.add((0, multiLine))
        while (pNext < bytes.size) {
            ReadUTF8Char()
            if (currentChar == Int64(b'\\')) {
                ProcessEscape(0, true, false)
            } else if (currentChar == Int64(b'$') && getNextChar(0) == b'{') {
                let processed = ProcessStringInterpolation(begin, beginPos, parts, multiLine)
                begin = processed[0]
                beginPos = GetPos(begin)
                if (processed[1] == 0) {
                    break
                }
            }
        }
        parts.add(StringPart(StringPartKind.STR, input[begin..bytes.size], beginPos, GetPos(bytes.size)))
        stringStarts.remove(at: stringStarts.size - 1)
        return parts
    }

    public func GetTokens(): Array<Token> {
        let ret = ArrayList<Token>()
        var token = Next()
        while (token.kind != TokenKind.END) {
            ret.add(token)
            token = Next()
        }
        return ret.toArray()
    }

    public func GetCollectTokens(): Array<Token> {
        return Array<Token>(collectTokens.size, { i => stream.view(collectTokens[i]).materialize() })
    }

    public func GetCollectTokenCount(): Int64 {
        return collectTokens.size
    }

    public func GetCollectToken(index: Int64): Token {
        return stream.view(collectTokens[index]).materialize()
    }

    public func StartCollectTokens(): Bool {
        if (enableCollect) {
            return false
        }
        enableCollect = true
        collectTokens.clear()
        collectTokensFindCache.clear()
        return true
    }

    public func StopCollectTokens(bStart: Bool): Unit {
        if (bStart) {
            enableCollect = false
        }
    }

    private func CurrentInputToken(): Int64 {
        return if (Int64(curToken.raw) < inputEnd) { stream.origin(curToken) } else { inputTokenCount }
    }

    public func GetCurrentToken(): Int64 {
        return if (lookAheadCache.isEmpty()) { CurrentInputToken() } else { stream.origin(lookAheadCache[0]) }
    }

    public func HasTokenInput(): Bool {
        return !enableScan
    }

    // The parser may have obtained a lookahead fragment without consuming it.
    // Its original index cannot be recovered by subtracting one from curToken.
    public func GetLastTokenStart(): Int64 {
        return lastTokenStart
    }

    private func IsQuoteContext(): Bool {
        CJC_ASSERT(!ctx.isEmpty())
        return ctx[ctx.size - 1] == LexerContext.QUOTE
    }

    private func ReserveToken(num: Int64, skipNewline: Bool, skipComments: Bool): Unit {
        var index: Int64 = 0
        if (skipNewline) {
            var cacheIndex: Int64 = 0
            while (cacheIndex < lookAheadCache.size && index < num) {
                if (stream.kindOf(lookAheadCache[cacheIndex]) != TokenKind.NL) {
                    index++
                }
                cacheIndex++
            }
        } else {
            index = lookAheadCache.size
        }
        while (index < num) {
            let id = Scan()
            let kind = stream.kindOf(id)
            if (kind == TokenKind.COMMENT && skipComments) {
                continue
            }
            lookAheadCache.add(id)
            if (!skipNewline || kind != TokenKind.NL) {
                index++
            }
        }
    }

    internal func LookupKeyword(word: String): TokenKind {
        return match (word.size) {
            case 1 =>
                match (word[0]) {
                    case b'!' => TokenKind.NOT
                    case b'#' => TokenKind.HASH
                    case b'$' => TokenKind.DOLLAR
                    case b'%' => TokenKind.MOD
                    case b'&' => TokenKind.BITAND
                    case b'(' => TokenKind.LPAREN
                    case b')' => TokenKind.RPAREN
                    case b'*' => TokenKind.MUL
                    case b'+' => TokenKind.ADD
                    case b',' => TokenKind.COMMA
                    case b'-' => TokenKind.SUB
                    case b'.' => TokenKind.DOT
                    case b'/' => TokenKind.DIV
                    case b':' => TokenKind.COLON
                    case b';' => TokenKind.SEMI
                    case b'<' => TokenKind.LT
                    case b'=' => TokenKind.ASSIGN
                    case b'>' => TokenKind.GT
                    case b'?' => TokenKind.QUEST
                    case b'@' => TokenKind.AT
                    case b'[' => TokenKind.LSQUARE
                    case b']' => TokenKind.RSQUARE
                    case b'^' => TokenKind.BITXOR
                    case b'_' => TokenKind.WILDCARD
                    case b'{' => TokenKind.LCURL
                    case b'|' => TokenKind.BITOR
                    case b'}' => TokenKind.RCURL
                    case b'~' => TokenKind.BITNOT
                    case _ => TokenKind.IDENTIFIER
                }
            case 2 =>
                match (word[0]) {
                    case b'!' where word == "!=" => TokenKind.NOTEQ
                    case b'%' where word == "%=" => TokenKind.MOD_ASSIGN
                    case b'&' =>
                        match (word) {
                            case "&&" => TokenKind.AND
                            case "&=" => TokenKind.BITAND_ASSIGN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'*' =>
                        match (word) {
                            case "**" => TokenKind.EXP
                            case "*=" => TokenKind.MUL_ASSIGN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'+' =>
                        match (word) {
                            case "++" => TokenKind.INCR
                            case "+=" => TokenKind.ADD_ASSIGN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'-' =>
                        match (word) {
                            case "--" => TokenKind.DECR
                            case "-=" => TokenKind.SUB_ASSIGN
                            case "->" => TokenKind.ARROW
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'.' where word == ".." => TokenKind.RANGEOP
                    case b'/' where word == "/=" => TokenKind.DIV_ASSIGN
                    case b':' where word == "::" => TokenKind.DOUBLE_COLON
                    case b'<' =>
                        match (word) {
                            case "<-" => TokenKind.BACKARROW
                            case "<:" => TokenKind.UPPERBOUND
                            case "<<" => TokenKind.LSHIFT
                            case "<=" => TokenKind.LE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'=' =>
                        match (word) {
                            case "==" => TokenKind.EQUAL
                            case "=>" => TokenKind.DOUBLE_ARROW
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'>' =>
                        match (word) {
                            case ">=" => TokenKind.GE
                            case ">>" => TokenKind.RSHIFT
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'?' where word == "??" => TokenKind.COALESCING
                    case b'@' where word == "@!" => TokenKind.AT_EXCL
                    case b'^' where word == "^=" => TokenKind.BITXOR_ASSIGN
                    case b'a' where word == "as" => TokenKind.AS
                    case b'd' where word == "do" => TokenKind.DO
                    case b'i' =>
                        match (word) {
                            case "if" => TokenKind.IF
                            case "in" => TokenKind.IN
                            case "is" => TokenKind.IS
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'|' =>
                        match (word) {
                            case "|=" => TokenKind.BITOR_ASSIGN
                            case "|>" => TokenKind.PIPELINE
                            case "||" => TokenKind.OR
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'~' where word == "~>" => TokenKind.COMPOSITION
                    case _ => TokenKind.IDENTIFIER
                }
            case 3 =>
                match (word[0]) {
                    case b'!' where word == "!in" => TokenKind.NOT_IN
                    case b'&' where word == "&&=" => TokenKind.AND_ASSIGN
                    case b'*' where word == "**=" => TokenKind.EXP_ASSIGN
                    case b'.' =>
                        match (word) {
                            case "..." => TokenKind.ELLIPSIS
                            case "..=" => TokenKind.CLOSEDRANGEOP
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'<' where word == "<<=" => TokenKind.LSHIFT_ASSIGN
                    case b'>' where word == ">>=" => TokenKind.RSHIFT_ASSIGN
                    case b'f' where word == "for" => TokenKind.FOR
                    case b'l' where word == "let" => TokenKind.LET
                    case b'm' where word == "mut" => TokenKind.MUT
                    case b't' where word == "try" => TokenKind.TRY
                    case b'v' where word == "var" => TokenKind.VAR
                    case b'|' where word == "||=" => TokenKind.OR_ASSIGN
                    case _ => TokenKind.IDENTIFIER
                }
            case 4 =>
                match (word[0]) {
                    case b'B' where word == "Bool" => TokenKind.BOOLEAN
                    case b'I' where word == "Int8" => TokenKind.INT8
                    case b'R' where word == "Rune" => TokenKind.RUNE
                    case b'T' where word == "This" => TokenKind.THISTYPE
                    case b'U' where word == "Unit" => TokenKind.UNIT
                    case b'c' where word == "case" => TokenKind.CASE
                    case b'e' =>
                        match (word) {
                            case "else" => TokenKind.ELSE
                            case "enum" => TokenKind.ENUM
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'f' where word == "func" => TokenKind.FUNC
                    case b'i' where word == "init" => TokenKind.INIT
                    case b'm' where word == "main" => TokenKind.MAIN
                    case b'o' where word == "open" => TokenKind.OPEN
                    case b'p' where word == "prop" => TokenKind.PROP
                    case b't' =>
                        match (word) {
                            case "this" => TokenKind.THIS
                            case "true" => TokenKind.BOOL_LITERAL
                            case "type" => TokenKind.TYPE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'w' where word == "with" => TokenKind.WITH
                    case _ => TokenKind.IDENTIFIER
                }
            case 5 =>
                match (word[0]) {
                    case b'I' =>
                        match (word) {
                            case "Int16" => TokenKind.INT16
                            case "Int32" => TokenKind.INT32
                            case "Int64" => TokenKind.INT64
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'U' where word == "UInt8" => TokenKind.UINT8
                    case b'b' where word == "break" => TokenKind.BREAK
                    case b'c' =>
                        match (word) {
                            case "catch" => TokenKind.CATCH
                            case "class" => TokenKind.CLASS
                            case "const" => TokenKind.CONST
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'f' where word == "false" => TokenKind.BOOL_LITERAL
                    case b'i' where word == "inout" => TokenKind.INOUT
                    case b'm' =>
                        match (word) {
                            case "macro" => TokenKind.MACRO
                            case "match" => TokenKind.MATCH
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'q' where word == "quote" => TokenKind.QUOTE
                    case b'r' where word == "redef" => TokenKind.REDEF
                    case b's' =>
                        match (word) {
                            case "spawn" => TokenKind.SPAWN
                            case "super" => TokenKind.SUPER
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b't' where word == "throw" => TokenKind.THROW
                    case b'w' =>
                        match (word) {
                            case "where" => TokenKind.WHERE
                            case "while" => TokenKind.WHILE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case _ => TokenKind.IDENTIFIER
                }
            case 6 =>
                match (word[0]) {
                    case b'U' =>
                        match (word) {
                            case "UInt16" => TokenKind.UINT16
                            case "UInt32" => TokenKind.UINT32
                            case "UInt64" => TokenKind.UINT64
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'V' where word == "VArray" => TokenKind.VARRAY
                    case b'c' where word == "common" => TokenKind.COMMON
                    case b'e' where word == "extend" => TokenKind.EXTEND
                    case b'h' where word == "handle" =>
                        if (ehEnabled) { TokenKind.HANDLE } else { TokenKind.IDENTIFIER }
                    case b'i' where word == "import" => TokenKind.IMPORT
                    case b'p' where word == "public" => TokenKind.PUBLIC
                    case b'r' =>
                        match (word) {
                            case "resume" => if (ehEnabled) { TokenKind.RESUME } else { TokenKind.IDENTIFIER }
                            case "return" => TokenKind.RETURN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b's' =>
                        match (word) {
                            case "sealed" => TokenKind.SEALED
                            case "static" => TokenKind.STATIC
                            case "struct" => TokenKind.STRUCT
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'u' where word == "unsafe" => TokenKind.UNSAFE
                    case _ => TokenKind.IDENTIFIER
                }
            case 7 =>
                match (word[0]) {
                    case b'F' =>
                        match (word) {
                            case "Float16" => TokenKind.FLOAT16
                            case "Float32" => TokenKind.FLOAT32
                            case "Float64" => TokenKind.FLOAT64
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'N' where word == "Nothing" => TokenKind.NOTHING
                    case b'f' =>
                        match (word) {
                            case "finally" => TokenKind.FINALLY
                            case "foreign" => TokenKind.FOREIGN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'p' =>
                        match (word) {
                            case "package" => TokenKind.PACKAGE
                            case "perform" => if (ehEnabled) { TokenKind.PERFORM } else { TokenKind.IDENTIFIER }
                            case "private" => TokenKind.PRIVATE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case _ => TokenKind.IDENTIFIER
                }
            case 8 =>
                match (word[0]) {
                    case b'a' where word == "abstract" => TokenKind.ABSTRACT
                    case b'c' where word == "continue" => TokenKind.CONTINUE
                    case b'f' where word == "features" => TokenKind.FEATURES
                    case b'i' where word == "internal" => TokenKind.INTERNAL
                    case b'o' =>
                        match (word) {
                            case "operator" => TokenKind.OPERATOR
                            case "override" => TokenKind.OVERRIDE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b's' where word == "specific" => TokenKind.SPECIFIC
                    case b't' where word == "throwing" =>
                        if (ehEnabled) { TokenKind.THROWING } else { TokenKind.IDENTIFIER }
                    case _ => TokenKind.IDENTIFIER
                }
            case 9 =>
                match (word[0]) {
                    case b'I' where word == "IntNative" => TokenKind.INTNATIVE
                    case b'i' where word == "interface" => TokenKind.INTERFACE
                    case b'p' where word == "protected" => TokenKind.PROTECTED
                    case _ => TokenKind.IDENTIFIER
                }
            case 10 =>
                match (word[0]) {
                    case b'U' where word == "UIntNative" => TokenKind.UINTNATIVE
                    case _ => TokenKind.IDENTIFIER
                }
            case 12 =>
                match (word[0]) {
                    case b's' where word == "synchronized" => TokenKind.SYNCHRONIZED
                    case _ => TokenKind.IDENTIFIER
                }
            case _ => TokenKind.IDENTIFIER
        }
    }

    private func currentByte(): UInt8 {
        if (pCurrent < 0 || pCurrent >= bytes.size) {
            return 0u8
        }
        return bytes[pCurrent]
    }

    private func getNextChar(index: Int64): UInt8 {
        let target = pNext + index
        if (target < 0 || target >= bytes.size) {
            return 0u8
        }
        return bytes[target]
    }

    private func getByte(index: Int64): UInt8 {
        if (index < 0 || index >= bytes.size) {
            return 0u8
        }
        return bytes[index]
    }

    private func IsCurrentCharLineTerminator(): Bool {
        return GetLineTerminatorLength(bytes, pCurrent) > 0u8
    }

    private func TryRegisterLineOffset(): Unit {
        var terminateOffset: Int64 = 0
        if (IsCurrentCharLineTerminator()) {
            terminateOffset = pNext
        }
        if (terminateOffset > lineOffsetsFromBase[lineOffsetsFromBase.size - 1]) {
            lineOffsetsFromBase.add(terminateOffset)
        }
    }

    private func CheckIllegalUTF8InStringLiteral(byte: UInt32): Bool {
        if (byte >= UInt32(BYTE_2_FLAG) || byte < UInt32(BYTE_X_FLAG)) {
            if (success) {
                lexDiagnose(
                    diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent),
                    ToBinaryString(UInt8(byte))
                )
                success = false
            }
            return true
        }
        return false
    }

    private func CheckUnicodeSecurity(ch: Int64): Bool {
        let isControlPictures = ch >= 0x2400 && ch <= 0x243f
        let isPrivateUseAreas = (ch >= 0xe000 && ch <= 0xf8ff) || (ch >= 0xf0000 && ch <= 0xffffd) ||
            (ch >= 0x100000 && ch <= 0x10fffd)
        let isSpecials = ch >= 0xfff0 && ch <= 0xfffb
        let isTags = ch >= 0xe0000 && ch <= 0xe007f
        let isBidirectionalNeutralFormatting = ch == 0x061c || ch == 0x200e || ch == 0x200f
        let isBidirectionalGeneralFormatting = (ch >= 0x202a && ch <= 0x202e) || (ch >= 0x2066 && ch <= 0x2069)
        let isInterlinearAnnotationChar = ch == 0xfff9 || ch == 0xfffa || ch == 0xfffb
        let isPrefixedFormatControl = (ch >= 0x0600 && ch <= 0x0605) || ch == 0x06dd || ch == 0x070f ||
            ch == 0x0890 || ch == 0x0891 || ch == 0x110bd || ch == 0x110cd
        let isEgyptianHieroglyphs = ch >= 0x13430 && ch <= 0x13438
        let isBrahmi = ch == 0x1107f || ch == 0x094d || ch == 0x09cd || ch == 0x0a4d || ch == 0x0acd ||
            ch == 0x0b4d || ch == 0x0bcd || ch == 0x0c4d || ch == 0x0ccd || ch == 0x0d3b || ch == 0x0d3c ||
            ch == 0x0d4d || ch == 0x0dca || ch == 0x0e3a || ch == 0x0e4e || ch == 0x0eba || ch == 0x1039 ||
            ch == 0x1714 || ch == 0x1715 || ch == 0x1734 || ch == 0x17d1 || ch == 0x17d2 || ch == 0x1a60 ||
            ch == 0x1a7a || ch == 0x1b44 || ch == 0x1baa || ch == 0x1bab || ch == 0x1bf2 || ch == 0x1bf3 ||
            ch == 0xa806 || ch == 0xa82c || ch == 0xa8c4 || ch == 0xa953 || ch == 0xa9c0 || ch == 0xaaf6 ||
            ch == 0x10a3f || ch == 0x11046 || ch == 0x11070 || ch == 0x110b9 || ch == 0x11133 || ch == 0x111c0 ||
            ch == 0x11235 || ch == 0x112ea || ch == 0x1134d || ch == 0x11442 || ch == 0x114c2 || ch == 0x115bf ||
            ch == 0x1163f || ch == 0x116b6 || ch == 0x1172b || ch == 0x11839 || ch == 0x1193d || ch == 0x1193e ||
            ch == 0x119e0 || ch == 0x11a34 || ch == 0x11a47 || ch == 0x11a99 || ch == 0x11c3f || ch == 0x11d44 ||
            ch == 0x11d45 || ch == 0x11d97
        let isHistoricalViramas = ch == 0x0f84 || ch == 0x103a || ch == 0x193b || ch == 0xabed || ch == 0x11134
        let isMongolianVariation = ch >= 0x180b && ch <= 0x180e
        let isGenericVariation = (ch >= 0xfe00 && ch <= 0xfe0f) || (ch >= 0xe0100 && ch <= 0xe01ef)
        let isTagCharacters = (ch >= 0xe0020 && ch <= 0xe007f) || ch == 0xe0001 || ch == 0x2d7f || ch == 0x1680
        let isIdeographic = (ch >= 0x2ff0 && ch <= 0x2ffb) || ch == 0x303e
        let isMusicalFormatControl = ch >= 0x1d173 && ch <= 0x1d17a
        let isShorthandFormat = ch >= 0x1bca0 && ch <= 0x1bca3
        let isDeprecatedAlternate = ch >= 0x206a && ch <= 0x206f
        let isOther = ch == 0xfffc || ch == 0xfffd
        let isSpecialPurposeCharacters = isBidirectionalNeutralFormatting || isBidirectionalGeneralFormatting ||
            isInterlinearAnnotationChar || isPrefixedFormatControl || isEgyptianHieroglyphs || isBrahmi ||
            isHistoricalViramas || isMongolianVariation || isGenericVariation || isTagCharacters || isIdeographic ||
            isMusicalFormatControl || isShorthandFormat || isDeprecatedAlternate || isOther
        let isSecurity = isControlPictures || isPrivateUseAreas || isSpecials || isTags || isSpecialPurposeCharacters
        return !isSecurity
    }

    private func CheckUnsecureUnicodeValue(ch: Int64): Unit {
        if (!CheckUnicodeSecurity(ch)) {
            let args = ConvertUnicode(ch)
            let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_unsecure_unicode, GetPos(pCurrent), arguments: [args])
            builder.AddMainHintArguments([args])
            builder.Emit()
            success = false
        }
    }

    private func ReadUTF8CharFromMultiBytes(first: UInt8): Int64 {
        if (first >= BYTE_5_FLAG) {
            if (success) {
                lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                success = false
            }
            pNext += 1
            return ERROR_UTF8
        }
        if (pNext + 1 >= bytes.size) {
            if (success) {
                lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pNext), ToBinaryString(first))
                success = false
            }
            pNext += 1
            return ERROR_UTF8
        }
        let byte1 = UInt32(first)
        let byte2 = UInt32(getByte(pNext + 1))
        if (CheckIllegalUTF8InStringLiteral(byte2)) {
            pNext += 1
            return ERROR_UTF8
        } else if (first >= BYTE_4_FLAG) {
            if (pNext + 2 >= bytes.size) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pNext), ToBinaryString(first))
                    success = false
                }
                pNext += 2
                return ERROR_UTF8
            }
            let byte3 = UInt32(getByte(pNext + 2))
            if (CheckIllegalUTF8InStringLiteral(byte3)) {
                pNext += 2
                return ERROR_UTF8
            }
            if (pNext + 3 >= bytes.size) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pNext), ToBinaryString(first))
                    success = false
                }
                pNext += 3
                return ERROR_UTF8
            }
            let byte4 = UInt32(getByte(pNext + 3))
            if (CheckIllegalUTF8InStringLiteral(byte4)) {
                pNext += 3
                return ERROR_UTF8
            }
            let ch = ((byte1 & LOW_3_BIT_MASK) << 18) | ((byte2 & LOW_6_BIT_MASK) << 12) |
                ((byte3 & LOW_6_BIT_MASK) << 6) | (byte4 & LOW_6_BIT_MASK)
            pNext += 4
            if (ch < BYTE_4_BASE || ch > UTF8_4_MAX) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                    success = false
                }
                return ERROR_UTF8
            }
            CheckUnsecureUnicodeValue(Int64(ch))
            return Int64(ch)
        } else if (first >= BYTE_3_FLAG) {
            if (pNext + 2 >= bytes.size) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pNext), ToBinaryString(first))
                    success = false
                }
                pNext += 2
                return ERROR_UTF8
            }
            let byte3 = UInt32(getByte(pNext + 2))
            if (CheckIllegalUTF8InStringLiteral(byte3)) {
                pNext += 2
                return ERROR_UTF8
            }
            let ch = ((byte1 & LOW_4_BIT_MASK) << 12) | ((byte2 & LOW_6_BIT_MASK) << 6) |
                (byte3 & LOW_6_BIT_MASK)
            pNext += 3
            if (ch < BYTE_3_BASE || (ch >= 0xd800u32 && ch <= 0xdfffu32)) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                    success = false
                }
                return ERROR_UTF8
            }
            CheckUnsecureUnicodeValue(Int64(ch))
            return Int64(ch)
        } else {
            let ch = ((byte1 & LOW_5_BIT_MASK) << 6) | (byte2 & LOW_6_BIT_MASK)
            pNext += 2
            if (ch < BYTE_2_BASE) {
                if (success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                    success = false
                }
                return ERROR_UTF8
            }
            CheckUnsecureUnicodeValue(Int64(ch))
            return Int64(ch)
        }
    }

    private func DecodeUTF8At(index: Int64): (Int64, Int64, Bool) {
        if (index < 0 || index >= bytes.size) {
            return (-1, index, false)
        }
        let first = bytes[index]
        if (first < BYTE_X_FLAG) {
            return (Int64(first), index + 1, true)
        }
        if (first < BYTE_2_FLAG) {
            return (Int64(first), index, false)
        }
        if (first >= BYTE_5_FLAG) {
            return (Int64(first), index, false)
        }
        if (index + 1 >= bytes.size) {
            return (Int64(first), index, false)
        }
        let byte1 = UInt32(first)
        let byte2 = UInt32(getByte(index + 1))
        if (byte2 >= UInt32(BYTE_2_FLAG) || byte2 < UInt32(BYTE_X_FLAG)) {
            return (Int64(byte1), index, false)
        }
        if (first >= BYTE_4_FLAG) {
            if (index + 3 >= bytes.size) {
                return (Int64(byte1), index, false)
            }
            let byte3 = UInt32(getByte(index + 2))
            let byte4 = UInt32(getByte(index + 3))
            if (byte3 >= UInt32(BYTE_2_FLAG) || byte3 < UInt32(BYTE_X_FLAG) ||
                byte4 >= UInt32(BYTE_2_FLAG) || byte4 < UInt32(BYTE_X_FLAG)) {
                return (Int64(byte1), index, false)
            }
            let ch = ((byte1 & LOW_3_BIT_MASK) << 18) | ((byte2 & LOW_6_BIT_MASK) << 12) |
                ((byte3 & LOW_6_BIT_MASK) << 6) | (byte4 & LOW_6_BIT_MASK)
            return (Int64(ch), index + 4, ch >= BYTE_4_BASE && ch <= UTF8_4_MAX)
        }
        if (first >= BYTE_3_FLAG) {
            if (index + 2 >= bytes.size) {
                return (Int64(byte1), index, false)
            }
            let byte3 = UInt32(getByte(index + 2))
            if (byte3 >= UInt32(BYTE_2_FLAG) || byte3 < UInt32(BYTE_X_FLAG)) {
                return (Int64(byte1), index, false)
            }
            let ch = ((byte1 & LOW_4_BIT_MASK) << 12) | ((byte2 & LOW_6_BIT_MASK) << 6) |
                (byte3 & LOW_6_BIT_MASK)
            let legalScalar = ch <= 0xd7ffu32 || (ch >= 0xe000u32 && ch <= UTF8_4_MAX)
            return (Int64(ch), index + 3, ch >= BYTE_3_BASE && legalScalar)
        }
        let ch = ((byte1 & LOW_5_BIT_MASK) << 6) | (byte2 & LOW_6_BIT_MASK)
        return (Int64(ch), index + 2, ch >= BYTE_2_BASE)
    }

    private func ReadUTF8Char(): Unit {
        pCurrent = pNext
        if (pNext >= bytes.size) {
            currentChar = -1
            return
        }
        let first = bytes[pNext]
        if (first < BYTE_2_FLAG) {
            currentChar = Int64(first)
            if (first == b'\r' && getNextChar(1) == b'\n') {
                pNext += 2
            } else {
                pNext++
            }
            TryRegisterLineOffset()
            if (first >= BYTE_X_FLAG && success) {
                lexDiagnose(diag, DiagKindRefactor.lex_illegal_UTF8_encoding_byte, GetPos(pCurrent), ToBinaryString(first))
                success = false
            }
            return
        }
        currentChar = ReadUTF8CharFromMultiBytes(first)
    }

    private func Back(): Unit {
        pNext = pCurrent
    }

    private func IsAdjacent(first: Int64, second: Int64): Bool {
        if (getByte(first) == b'\r' && first + 1 < bytes.size && getByte(first + 1) == b'\n') {
            return second - first == 2
        }
        return second - first == 1
    }

    private func MoveCurrentToNextByte(): Unit {
        if (pNext < bytes.size) {
            pCurrent = pNext
            currentChar = Int64(bytes[pCurrent])
            pNext++
            return
        }
        pCurrent = pNext
        currentChar = 0
    }

    private func GetPos(current: Int64): Position {
        var offset = if (current > bytes.size) { bytes.size } else { current }
        if (offset < 0) {
            offset = 0
        }
        var loc = lineOffsetsFromBase.size - 1
        if (offset < lineOffsetsFromBase[lineOffsetsFromBase.size - 1]) {
            loc = lineIndexForOffset(lineOffsetsFromBase, offset, lastLineIdx)
            lastLineIdx = loc
        }
        if (bytes.size > 0 && current == bytes.size && loc != 0) {
            if (bytes[current - 1] == b'\n') {
                loc--
            }
            if (current - 2 >= 0 && bytes[current - 2] == b'\r' && bytes[current - 1] == b'\n') {
                offset--
            }
        }
        let columnBase = if (loc == 0) { posBase.column } else { 1 }
        let displacement = offset - lineOffsetsFromBase[loc]
        if (columnBase > Int64.Max - displacement || posBase.line > Int64.Max - loc) {
            return INVALID_POSITION
        }
        return Position(posBase.fileID, posBase.line + loc, columnBase + displacement)
    }

    private func ConvertCurrentChar(): String {
        if (IsCurrentCharLineTerminator()) {
            return "new line character"
        }
        return ConvertChar(currentChar)
    }

    private func PrefixName(prefix: UInt8): String {
        return match (prefix) {
            case b'x' => "hexadecimal"
            case b'o' => "octal"
            case b'b' => "binary"
            case _ => "decimal"
        }
    }

    private func DigitRangeText(prefix: UInt8): String {
        return match (prefix) {
            case b'b' => "0~1"
            case b'o' => "0~7"
            case b'x' => "0~9 or a~f"
            case _ => "0~9"
        }
    }

    private func DiagUnexpectedDecimalPoint(reasonPoint: Int64): Unit {
        let baseChar = lowerByte(getByte(reasonPoint))
        let prefix = PrefixName(baseChar)
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unexpected_decimal_point, GetPos(pCurrent), arguments: [prefix]
        )
        let reasonRange = MakeRange(GetPos(reasonPoint - 1), GetPos(reasonPoint) + 1)
        builder.AddHint(reasonRange, arguments: [prefix])
        builder.AddNote("only decimal or hexadecimal number can support fractional part")
        let decimalHelp = DiagHelp("if you expect a decimal fraction, could remove the prefix")
        decimalHelp.AddSubstitution(reasonRange, " ")
        builder.AddHelp(decimalHelp)
        let hexadecimalHelp = DiagHelp("if you expect a hexadecimal fraction, could use hexadecimal prefix")
        hexadecimalHelp.AddSubstitution(reasonRange, "0x")
        builder.AddHelp(hexadecimalHelp)
        builder.Emit()
    }

    private func DiagExpectedDigit(base: UInt8): Unit {
        let name = PrefixName(base)
        let begin = GetPos(pCurrent)
        let range = MakeRange(begin, begin + Position(0, 0, pNext - pCurrent))
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_digit, range,
            arguments: [name, ConvertCurrentChar()]
        )
        builder.AddMainHintArguments([name])
        builder.Emit()
    }

    private func DiagUnexpectedDigit(base: Int64, reasonPoint: Int64): Unit {
        let baseChar = lowerByte(getByte(reasonPoint))
        let name = PrefixName(baseChar)
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unexpected_digit, GetPos(pCurrent),
            arguments: [ConvertCurrentChar(), name]
        )
        var rangePrefix = b'd'
        if (base != DEC_BASE) {
            builder.AddHint(
                MakeRange(GetPos(reasonPoint - 1), GetPos(reasonPoint) + 1),
                arguments: ["of this " + name + " prefix"]
            )
            rangePrefix = baseChar
        } else if (baseChar == b'e' || baseChar == b'p') {
            builder.AddHint(GetPos(reasonPoint), arguments: ["the exponent part base is decimal"])
        } else {
            builder.AddHint(MakeRange(GetPos(reasonPoint), GetPos(pCurrent)), arguments: ["the default base is decimal"])
        }
        builder.AddNote(name + " may only contain digit within " + DigitRangeText(rangePrefix))
        builder.Emit()
    }

    private func DiagUnexpectedExponentPart(exp: UInt8, prefix: UInt8, reasonPoint: Int64): Unit {
        let prefixName = PrefixName(prefix)
        if (prefix != b'd' && prefix != b'x') {
            let reasonRange = MakeRange(GetPos(reasonPoint - 1), GetPos(reasonPoint) + 1)
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unexpected_exponent_part, GetPos(pCurrent),
                arguments: [byteString(UInt8(currentChar)), prefixName]
            )
            builder.AddHint(reasonRange, arguments: ["of this " + prefixName + " prefix"])
            builder.AddNote("only decimal or hexadecimal number can support exponent part")
            builder.Emit()
            return
        }
        if (exp == b'e' && prefix == b'x') {
            let reasonRange = MakeRange(GetPos(reasonPoint - 1), GetPos(reasonPoint) + 1)
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unexpected_exponent_part, GetPos(pCurrent),
                arguments: [byteString(UInt8(currentChar)), prefixName]
            )
            builder.AddHint(reasonRange, arguments: ["of this " + prefixName + " prefix"])
            let help = DiagHelp("could try to modify it to hexadecimal exponent type")
            help.AddSubstitution(GetPos(pCurrent), "p")
            builder.AddHelp(help)
            builder.Emit()
            return
        }
        if (exp == b'p' && prefix == b'd') {
            let reasonRange = MakeRange(GetPos(reasonPoint), GetPos(pCurrent))
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unexpected_exponent_part, GetPos(pCurrent),
                arguments: [byteString(UInt8(currentChar)), prefixName]
            )
            builder.AddHint(reasonRange, arguments: ["the default base is decimal"])
            let help = DiagHelp("could try to modify it to " + prefixName + " exponent type")
            help.AddSubstitution(GetPos(pCurrent), "e")
            builder.AddHelp(help)
            builder.Emit()
        }
    }

    private func DiagExpectedExponentPart(reasonPoint: Int64): Unit {
        let start = reasonPoint - 1
        let reasonRange = MakeRange(GetPos(start), GetPos(pCurrent))
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_exponent_part, GetPos(pCurrent), arguments: [input[start..pCurrent]]
        )
        builder.AddHint(reasonRange)
        builder.Emit()
    }

    private func DiagIllegalUnicode(): Unit {
        let args = ConvertUnicode(currentChar)
        let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_illegal_unicode, GetPos(pCurrent), arguments: [args])
        builder.AddMainHintArguments([args])
        builder.Emit()
    }

    private func TryConsumeIdentifierUTF8Char(): Bool {
        CJC_ASSERT(pNext != pCurrent)
        pCurrent = pNext
        let decoded = DecodeUTF8At(pNext)
        if (!decoded[2]) {
            currentChar = Int64(bytes[pCurrent])
            pNext = pCurrent + 1
            DiagIllegalUnicode()
            success = false
            return false
        }
        currentChar = decoded[0]
        pNext = decoded[1]
        if (!isXIDContinue(currentChar)) {
            DiagIllegalUnicode()
            success = false
            return false
        }
        return true
    }

    private func DiagSmallExpectedDigit(hasDigit: Bool, base: UInt8): Unit {
        if (!hasDigit && success) {
            DiagExpectedDigit(base)
            success = false
        }
    }

    private func DiagExpectedRightBracket(pStart: Int64): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_right_bracket, GetPos(pCurrent), arguments: [ConvertCurrentChar()]
        )
        builder.AddHint(GetPos(pStart + 2))
        builder.AddNote("unicode escape may contain 8 hexadecimal digits at most")
        builder.Emit()
    }

    private func DiagExpectedRightBracketOrHexadecimal(pStart: Int64): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_right_bracket_or_hexadecimal, GetPos(pCurrent),
            arguments: [ConvertCurrentChar()]
        )
        builder.AddHint(MakeRange(GetPos(pStart), GetPos(pStart + 2)))
        builder.AddNote("unicode escape may only contain hexadecimal digits")
        builder.Emit()
    }

    private func ProcessUnicodeEscape(): Unit {
        var hexNum: Int64 = 0
        var hexVal: UInt32 = 0u32
        let escapeStart = pCurrent - 1
        ReadUTF8Char()
        if (currentChar != Int64(b'{')) {
            if (success) {
                let builder = diag.DiagnoseRefactor(
                    DiagKindRefactor.lex_expected_left_bracket, GetPos(pCurrent), arguments: [ConvertCurrentChar()]
                )
                builder.AddHint(MakeRange(GetPos(pCurrent - 2), GetPos(pCurrent)))
                builder.Emit()
                success = false
            }
            return
        }
        while (true) {
            ReadUTF8Char()
            if (hexNum == UNICODE_MAX_NUM || !isHexDigit(currentChar)) {
                Back()
                break
            }
            hexNum++
            if (currentChar <= Int64(b'9')) {
                hexVal = (hexVal << 4) | UInt32(currentChar - Int64(b'0'))
            } else if (currentChar >= Int64(b'a')) {
                hexVal = (hexVal << 4) | (UInt32(currentChar - Int64(b'a')) + 10u32)
            } else {
                hexVal = (hexVal << 4) | (UInt32(currentChar - Int64(b'A')) + 10u32)
            }
        }
        if (hexNum == 0 && success) {
            DiagExpectedDigit(b'x')
            success = false
        }
        if (hexNum == UNICODE_MAX_NUM && isHexDigit(currentChar) && success) {
            DiagExpectedRightBracket(escapeStart)
            Back()
            success = false
        }
        ReadUTF8Char()
        if (currentChar != Int64(b'}') && success) {
            if (hexNum == UNICODE_MAX_NUM) {
                DiagExpectedRightBracket(escapeStart)
            } else {
                DiagExpectedRightBracketOrHexadecimal(escapeStart)
            }
            Back()
            success = false
        }
        if (!IsLegalUnicode(hexVal) && success) {
            lexDiagnose(
                diag, DiagKindRefactor.lex_illegal_uni_character_literal,
                MakeRange(GetPos(escapeStart), GetPos(pNext)), UInt64(hexVal).toString(radix: 16).toAsciiLower()
            )
        }
    }

    private func DiagUnrecognizedEscape(pStart: Int64, isInString: Bool, isByteLiteral: Bool): Unit {
        var target = if (isInString) { "string" } else { "rune" }
        if (isByteLiteral) {
            target += " byte"
        }
        if (isInString && isByteLiteral) {
            target = "byte array"
        }
        let current = ConvertCurrentChar()
        let escaped = "\\" + current
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unrecognized_escape,
            MakeRange(GetPos(pCurrent - 1), GetPos(pCurrent) + current.size),
            arguments: [escaped, target]
        )
        if (getByte(pStart) == b'"' && getByte(pStart + 1) == b'"') {
            builder.AddHint(MakeRange(GetPos(pStart), GetPos(pStart + 3)), arguments: [target])
        } else {
            builder.AddHint(GetPos(pStart), arguments: [target])
        }
        var note = "found " + if (isByteLiteral) { "11" } else { "12" } + " possible escapes: "
        note += "'\\r', '\\f', '\\v', '\\n', '\\t', '\\b', "
        note += "'\\0', '\\\\', '\\'', '\\\"', '\\u{__}'"
        if (!isByteLiteral) {
            note += ", '\\$'"
        }
        note += " in " + target + " literal"
        builder.AddNote(note)
        builder.Emit()
    }

    private func ProcessEscape(pStart: Int64, isInString: Bool, isByteLiteral: Bool): Unit {
        ReadUTF8Char()
        if (isLegalEscape(currentChar) || (!isByteLiteral && currentChar == Int64(b'$'))) {
            return
        }
        if (currentChar == Int64(b'u')) {
            ProcessUnicodeEscape()
            return
        }
        if (success) {
            DiagUnrecognizedEscape(pStart, isInString, isByteLiteral)
            success = false
        }
        Back()
    }

    private func ProcessDigits(base: Int64, hasDigitRef: Bool, reasonPoint: Int64, isFloatRef: Bool): (Bool, Bool, Bool) {
        var hasDigit = hasDigitRef
        var isFloat = false
        var hasTypeSuffix = false
        var digitIndex: Int64 = 0
        while (true) {
            if (digitIndex == 0 && isFloatRef && isDigit(currentChar)) {
                isFloat = true
                tokenKind = TokenKind.FLOAT_LITERAL
            }
            if (currentChar > Int64(ASCII_BASE)) {
                if (success) {
                    DiagExpectedDigit(lowerByte(getByte(reasonPoint)))
                    success = false
                }
            } else if (isDigit(currentChar)) {
                hasDigit = true
                if (base <= DEC_BASE && currentChar >= Int64(b'0') + base && success) {
                    DiagUnexpectedDigit(base, reasonPoint)
                    success = false
                }
            } else if (isHexDigit(currentChar)) {
                let xdigitResult = ProcessXdigit(base, hasDigit, reasonPoint)
                hasDigit = xdigitResult[0]
                if (!xdigitResult[1]) {
                    break
                }
            } else if (tokenKind != TokenKind.FLOAT_LITERAL && hasDigit &&
                (currentChar == Int64(b'i') || currentChar == Int64(b'u'))) {
                hasTypeSuffix = true
                ProcessIntegerSuffix()
                return (hasDigit, isFloat, hasTypeSuffix)
            } else if (currentChar == Int64(b'_')) {
            } else {
                break
            }
            ReadUTF8Char()
            digitIndex++
        }
        return (hasDigit, isFloat, hasTypeSuffix)
    }

    private func ProcessXdigit(base: Int64, hasDigitRef: Bool, reasonPoint: Int64): (Bool, Bool) {
        var hasDigit = hasDigitRef
        if (base != HEX_BASE && (currentChar == Int64(b'e') || currentChar == Int64(b'E'))) {
            return (hasDigit, false)
        }
        if (base != HEX_BASE && currentChar == Int64(b'f')) {
            return (hasDigit, false)
        }
        hasDigit = true
        if (base != HEX_BASE && success) {
            DiagUnexpectedDigit(base, reasonPoint)
            success = false
        }
        return (hasDigit, true)
    }

    private func GetSuffix(pSuffixStart: Int64): String {
        while (isAlnum(currentChar)) {
            ReadUTF8Char()
        }
        if (pSuffixStart + 1 < pCurrent) {
            return input[pSuffixStart + 1..pCurrent]
        }
        return ""
    }

    private func ProcessIntegerSuffix(): Unit {
        let suffixType = byteString(UInt8(currentChar))
        let pSuffixStart = pCurrent
        let suffix = GetSuffix(pSuffixStart)
        if (!(suffix == "64" || suffix == "32" || suffix == "8" || suffix == "16")) {
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_illegal_integer_suffix, MakeRange(GetPos(pSuffixStart), GetPos(pCurrent)),
                arguments: [suffixType + suffix]
            )
            builder.AddNote(
                "integer literal type suffix can only be 'u8', 'u16', 'u32', 'u64', 'i8', 'i16', 'i32', 'i64'"
            )
            builder.Emit()
            success = false
            tokenKind = TokenKind.ILLEGAL
        }
        Back()
    }

    private func ProcessFloatSuffix(prefix: UInt8): Unit {
        tokenKind = TokenKind.FLOAT_LITERAL
        let pSuffixStart = pCurrent
        if (prefix != b'd') {
            lexDiagnose(diag, DiagKindRefactor.lex_illegal_non_decimal_float, GetPos(pSuffixStart))
            success = false
            tokenKind = TokenKind.ILLEGAL
        }
        let suffix = GetSuffix(pSuffixStart)
        if (!(suffix == "64" || suffix == "32" || suffix == "16")) {
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_illegal_float_suffix, MakeRange(GetPos(pSuffixStart), GetPos(pCurrent)),
                arguments: ["f" + suffix]
            )
            builder.AddNote("float literal type suffix can only be 'f16', 'f32', 'f64'")
            builder.Emit()
            success = false
            tokenKind = TokenKind.ILLEGAL
        }
    }

    private func ScanNumberIntegerPart(
        pStart: Int64,
        baseRef: Int64,
        prefixRef: UInt8,
        hasDigitRef: Bool,
        reasonPointRef: Int64
    ): (Int64, UInt8, Bool, Int64, Bool) {
        tokenKind = TokenKind.INTEGER_LITERAL
        var base = baseRef
        var prefix = prefixRef
        var hasDigit = hasDigitRef
        var reasonPoint = reasonPointRef
        let nextChar = getNextChar(0)
        if (currentChar == Int64(b'0')) {
            if (nextChar == b'i' || nextChar == b'u' || nextChar == b'f') {
                base = DEC_BASE
                prefix = b'd'
                hasDigit = true
                let digits = ProcessDigits(base, hasDigit, reasonPoint, false)
                return (base, prefix, digits[0], reasonPoint, digits[2])
            }
            ReadUTF8Char()
            if (currentChar == Int64(b'x') || currentChar == Int64(b'X')) {
                reasonPoint = pCurrent
                ReadUTF8Char()
                base = HEX_BASE
                prefix = b'x'
            } else if (currentChar == Int64(b'o') || currentChar == Int64(b'O')) {
                reasonPoint = pCurrent
                ReadUTF8Char()
                base = OCT_BASE
                prefix = b'o'
            } else if (currentChar == Int64(b'b') || currentChar == Int64(b'B')) {
                reasonPoint = pCurrent
                ReadUTF8Char()
                base = BIN_BASE
                prefix = b'b'
            } else {
                reasonPoint = pStart
                base = DEC_BASE
                prefix = b'd'
                hasDigit = true
            }
        }
        if (prefix != b'd' && currentChar == Int64(b'_') && success) {
            DiagExpectedDigit(prefix)
            success = false
        }
        let digitsResult = ProcessDigits(base, hasDigit, reasonPoint, false)
        return (base, prefix, digitsResult[0], reasonPoint, digitsResult[2])
    }

    private func ScanNumberDecimalPart(
        base: Int64,
        prefix: UInt8,
        hasDigitRef: Bool,
        isFloatRef: Bool,
        reasonPoint: Int64
    ): (Bool, Bool) {
        var hasDigit = hasDigitRef
        var isFloat = isFloatRef
        if ((prefix == b'o' || prefix == b'b') && success) {
            DiagUnexpectedDecimalPoint(reasonPoint)
            success = false
        }
        ReadUTF8Char()
        let digits = ProcessDigits(base, hasDigit, reasonPoint, true)
        hasDigit = digits[0]
        isFloat = digits[1]
        return (hasDigit, isFloat)
    }

    private func IsIllegalStartDecimalPart(pStart: Int64, pEnd: Int64): Bool {
        if (pStart > pEnd || getByte(pStart) != b'0') {
            return false
        }
        var start = pStart + 1
        if (start > pEnd) {
            return false
        }
        if (getByte(start) >= b'0' && getByte(start) <= b'9') {
            return true
        }
        if (getByte(start) != b'_') {
            return false
        }
        start++
        while (start <= pEnd && getByte(start) == b'_') {
            start++
        }
        return start <= pEnd && getByte(start) >= b'0' && getByte(start) <= b'9'
    }

    private func ScanNumber(pStart: Int64): ScannedToken {
        var base: Int64 = DEC_BASE
        var prefix: UInt8 = b'd'
        var reasonPoint = pStart
        var hasDigit = false
        var dotPos: Int64 = -1
        if (currentChar != Int64(b'.')) {
            let integerPart = ScanNumberIntegerPart(pStart, base, prefix, hasDigit, reasonPoint)
            base = integerPart[0]
            prefix = integerPart[1]
            hasDigit = integerPart[2]
            reasonPoint = integerPart[3]
            if (integerPart[4]) {
                if (IsIllegalStartDecimalPart(pStart, pCurrent)) {
                    lexDiagnose2(diag, DiagKindRefactor.lex_cannot_start_with_digit, GetPos(pStart), "integer", "0")
                }
                Back()
                return ScannedToken(tokenKind, input[pStart..pNext], pos, GetPos(pNext), offset: pStart)
            }
            dotPos = pCurrent
        }
        let hadIntDigit = hasDigit
        var isFloat = false
        var hasDot = false
        if (currentChar == Int64(b'.')) {
            if (prefix == b'x') {
                if (!isHexDigit(Int64(getNextChar(0)))) {
                    DiagSmallExpectedDigit(hasDigit, prefix)
                    Back()
                    return ScannedToken(tokenKind, input[pStart..pNext], pos, GetPos(pNext), offset: pStart)
                }
            } else if (!isDigit(Int64(getNextChar(0)))) {
                DiagSmallExpectedDigit(hasDigit, prefix)
                Back()
                return ScannedToken(tokenKind, input[pStart..pNext], pos, GetPos(pNext), offset: pStart)
            }
            if (IsIllegalStartDecimalPart(pStart, pCurrent)) {
                lexDiagnose2(diag, DiagKindRefactor.lex_cannot_start_with_digit, GetPos(pStart), "float", "0")
            }
            hasDigit = false
            let decimalPart = ScanNumberDecimalPart(base, prefix, hasDigit, isFloat, reasonPoint)
            hasDigit = decimalPart[0]
            isFloat = decimalPart[1]
            hasDot = true
        } else if (IsIllegalStartDecimalPart(pStart, pCurrent)) {
            lexDiagnose2(diag, DiagKindRefactor.lex_cannot_start_with_digit, GetPos(pStart), "integer", "0")
        }
        DiagSmallExpectedDigit(hasDigit, prefix)
        isFloat = ProcessNumberExponentPart(prefix, reasonPoint, isFloat)
        ProcessNumberFloatSuffix(prefix, isFloat, hasDot)
        if (!isFloat && hasDot && success && dotPos > 0) {
            if (!hadIntDigit) {
                DiagExpectedDigit(prefix)
                success = false
            } else {
                pNext = dotPos
                pCurrent = dotPos - 1
            }
        }
        return ScannedToken(tokenKind, input[pStart..pNext], pos, GetPos(pNext), offset: pStart)
    }

    private func ProcessNumberExponentPart(prefix: UInt8, reasonPoint: Int64, isFloatRef: Bool): Bool {
        var isFloat = isFloatRef
        let exp = lowerByte(UInt8(currentChar & 0xff))
        if (exp == b'e' || exp == b'p') {
            if (success && ((prefix != b'd' && prefix != b'x') || (exp == b'e' && prefix == b'x') ||
                (exp == b'p' && prefix == b'd'))) {
                DiagUnexpectedExponentPart(exp, prefix, reasonPoint)
                success = false
            }
            isFloat = true
            tokenKind = TokenKind.FLOAT_LITERAL
            ScanNumberExponentPart(reasonPoint)
        } else if (success && prefix == b'x' && tokenKind == TokenKind.FLOAT_LITERAL && isFloat) {
            DiagExpectedExponentPart(reasonPoint)
            success = false
        }
        return isFloat
    }

    private func ScanNumberExponentPart(reasonPoint: Int64): Unit {
        let expReasonPoint = if (reasonPoint == pCurrent) { reasonPoint } else { pCurrent }
        ReadUTF8Char()
        tokenKind = TokenKind.FLOAT_LITERAL
        if (currentChar == Int64(b'-')) {
            ReadUTF8Char()
        }
        if (currentChar == Int64(b'_') && success) {
            DiagExpectedDigit(b'd')
            success = false
        }
        var expHasDigit = false
        let digits = ProcessDigits(DEC_BASE, expHasDigit, expReasonPoint, false)
        expHasDigit = digits[0]
        if (!expHasDigit && success) {
            DiagExpectedDigit(b'd')
            success = false
        }
    }

    private func ProcessNumberFloatSuffix(prefix: UInt8, isFloat: Bool, hasDot: Bool): Unit {
        let nonDigitStart = pCurrent
        var hasSuffix = false
        if (currentChar == Int64(b'f')) {
            ProcessFloatSuffix(prefix)
            hasSuffix = true
        }
        let suffixBegin = pCurrent
        while (isAlnum(currentChar) || currentChar == Int64(b'.') || currentChar == Int64(b'_')) {
            if (currentChar == Int64(b'.') && getNextChar(0) == b'.' && getNextChar(1) != b'.') {
                Back()
                break
            }
            if (pNext >= bytes.size) {
                ReadUTF8Char()
                break
            }
            if (currentChar == Int64(b'.')) {
                let decoded = DecodeUTF8At(pNext)
                if (decoded[2]) {
                    if (isCJXIDStart(decoded[0])) {
                        break
                    }
                    currentChar = decoded[0]
                    pNext = decoded[1]
                    continue
                }
                currentChar = decoded[0]
                break
            }
            ReadUTF8Char()
        }
        if (((!isFloat && hasSuffix) || (pCurrent > suffixBegin && (isFloat || !hasDot))) && success) {
            let errPoint = if (isFloat) { suffixBegin } else { nonDigitStart }
            var args = input[errPoint..pCurrent]
            if (args.isEmpty()) {
                args = "."
            }
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unknown_suffix, MakeRange(GetPos(errPoint), GetPos(pCurrent)),
                arguments: [args]
            )
            builder.AddMainHintArguments([args])
            builder.Emit()
        }
        Back()
    }

    private func ScanDotPrefixSymbol(): ScannedToken {
        if (getNextChar(0) == b'.') {
            ReadUTF8Char()
            if (getNextChar(0) == b'.') {
                ReadUTF8Char()
                return ScannedToken(TokenKind.ELLIPSIS, "...", pos, GetPos(pNext))
            } else if (getNextChar(0) == b'=') {
                ReadUTF8Char()
                return ScannedToken(TokenKind.CLOSEDRANGEOP, "..=", pos, GetPos(pNext))
            }
            return ScannedToken(TokenKind.RANGEOP, "..", pos, GetPos(pNext))
        }
        return ScannedToken(TokenKind.DOT, ".", pos, GetPos(pNext))
    }

    private func ScanNumberOrDotPrefixSymbol(pStart: Int64): ScannedToken {
        if (currentChar == Int64(b'.') && !isDigit(Int64(getNextChar(0)))) {
            return ScanDotPrefixSymbol()
        }
        return ScanNumber(pStart)
    }

    private func ScanIdentifierContinue(resRef: ScannedToken, pStart: Int64): ScannedToken {
        var res = resRef
        CJC_ASSERT(pCurrent == pStart)
        res.kind = TokenKind.IDENTIFIER
        var nonAscii = bytes[pStart] >= 128
        while (pNext < bytes.size) {
            let nextValue = Int64(getNextChar(0))
            if (isAsciiIdentifierContinue(nextValue)) {
                pCurrent = pNext
                pNext++
                continue
            }
            if (nextValue <= 127) {
                break
            }
            nonAscii = true
            if (!TryConsumeIdentifierUTF8Char()) {
                res.kind = TokenKind.ILLEGAL
                break
            }
        }
        var value = stream.slice(pStart, pNext)
        let original = value
        if (nonAscii && res.kind == TokenKind.IDENTIFIER) {
            value = NormalizeIdentifierNFC(value)
        }
        res.text = value
        res.begin = GetPos(pStart)
        res.end = GetPos(pNext)
        res.sourceOffset = if (!nonAscii || value == original) { pStart } else { -1 }
        return res
    }

    private func ScanUnicodeIdentifierStart(resRef: ScannedToken, codePoint: Int64, pStart: Int64): ScannedToken {
        var res = resRef
        if (isCJXIDStart(codePoint)) {
            return ScanIdentifierContinue(res, pStart)
        }
        if (codePoint > 127) {
            let s = input[pStart..pCurrent]
            currentChar = codePoint
            if (isXIDContinue(codePoint)) {
                diag.DiagnoseRefactor(
                    DiagKindRefactor.lex_unrecognized_symbol,
                    MakeRange(GetPos(pStart), GetPos(pCurrent)),
                    arguments: [s]
                ).Emit()
            } else {
                DiagIllegalUnicode()
            }
            success = false
            pNext = pCurrent
            res.kind = TokenKind.ILLEGAL
            res = ScannedToken(res.kind, s, GetPos(pStart), GetPos(pNext), offset: pStart)
            return res
        }
        CJC_ABORT()
        return res
    }

    private func ScanIdentifierOrKeyword(resRef: ScannedToken, pStart: Int64): ScannedToken {
        var res = resRef
        if (isAsciiIdentifierStart(currentChar)) {
            res = ScanIdentifierContinue(res, pStart)
            if (res.kind == TokenKind.IDENTIFIER) {
                res.kind = LookupKeyword(res.text)
            }
            return res
        }
        res = ScanUnicodeIdentifierStart(res, currentChar, pStart)
        return res
    }

    private func ScanBackquotedIdentifierPart(resRef: ScannedToken): (ScannedToken, Bool) {
        var res = resRef
        ReadUTF8Char()
        if (isCJXIDStart(currentChar)) {
            res = ScanIdentifierContinue(res, pCurrent)
            if (res.text == "_") {
                res.kind = TokenKind.WILDCARD
                lexDiagnose(diag, DiagKindRefactor.lex_expected_letter_after_underscore, MakeRange(GetPos(pCurrent), GetPos(pCurrent + 1)))
            }
            MoveCurrentToNextByte()
            return (res, true)
        }
        return (res, false)
    }

    private func ScanBackquotedIdentifier(pStart: Int64): ScannedToken {
        var res = ScannedToken(TokenKind.ILLEGAL)
        var isPackageIdent = false
        var scanned = ScanBackquotedIdentifierPart(res)
        res = scanned[0]
        if (scanned[1]) {
            while (currentChar == Int64(b'.') || currentChar == Int64(b'-') || currentChar == Int64(b' ')) {
                isPackageIdent = true
                let pLast = pCurrent
                let prefix = res
                let separator = UInt8(currentChar)
                scanned = ScanBackquotedIdentifierPart(res)
                res = scanned[0]
                if (scanned[1]) {
                    if (prefix.sourceOffset >= 0 && res.sourceOffset >= 0) {
                        res.sourceOffset = prefix.sourceOffset
                        res.text = input[res.sourceOffset..pCurrent]
                    } else {
                        res.text = prefix.text + byteString(separator) + res.text
                        res.sourceOffset = -1
                    }
                    continue
                }
                if (IsAdjacent(pLast, pCurrent) && success) {
                    lexDiagnose(diag, DiagKindRefactor.lex_expected_identifier, GetPos(pCurrent), ConvertCurrentChar())
                    success = false
                }
                break
            }
        }

        res.begin = GetPos(pStart)
        res.end = GetPos(pNext)
        if (res.sourceOffset == pStart + 1) {
            res.sourceOffset = pStart
            res.text = input[pStart..pStart + 1 + res.text.size]
        } else {
            res.sourceOffset = -1
            res.text = "`" + res.text
        }
        res.kind = if (isPackageIdent) { TokenKind.PACKAGE_IDENTIFIER } else { TokenKind.IDENTIFIER }

        if (currentChar == Int64(b'`')) {
            if (IsAdjacent(pStart, pCurrent) && success) {
                lexDiagnose(diag, DiagKindRefactor.lex_expected_identifier, GetPos(pCurrent), ConvertCurrentChar())
                success = false
            }
            if (res.sourceOffset == pStart && pStart + res.text.size == pCurrent) {
                res.text = input[pStart..pNext]
            } else {
                res.sourceOffset = -1
                res.text += "`"
            }
        } else {
            Back()
            if (!IsAdjacent(pStart, pCurrent) && success) {
                let builder = diag.DiagnoseRefactor(
                    DiagKindRefactor.lex_expected_back_quote, GetPos(pCurrent), arguments: [ConvertCurrentChar()]
                )
                builder.AddHint(GetPos(pStart))
                builder.Emit()
                success = false
            } else if (success) {
                lexDiagnose(diag, DiagKindRefactor.lex_expected_identifier, GetPos(pCurrent), ConvertCurrentChar())
                success = false
            }
            while (currentChar != Int64(b'`') && currentChar != Int64(b' ') && !IsCurrentCharLineTerminator() &&
                currentChar != -1) {
                ReadUTF8Char()
            }
        }
        return res
    }

    private func DiagUnterminatedSingleLineString(pStart: Int64, isMatchEnd: Bool, isJString: Bool): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unterminated_single_line_string,
            MakeRange(GetPos(pStart), GetPos(pCurrent) + 1)
        )
        if (!interpolations.isEmpty() && !stringStarts.isEmpty()) {
            let interpolation = interpolations[interpolations.size - 1]
            let stringStart = stringStarts[stringStarts.size - 1]
            if (interpolation < pStart && !stringStart[1]) {
                builder.AddHint(MakeRange(GetPos(interpolation), GetPos(interpolation + 2)))
            }
        }
        if (!isMatchEnd && !isJString) {
            builder.AddNote("consider using multi-line string if you intended to include '\\n' in string")
        }
        builder.Emit()
    }

    private func DiagUnterminatedMultiLineString(pStart: Int64): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unterminated_multi_line_string,
            MakeRange(GetPos(pStart), GetPos(pCurrent))
        )
        if (!interpolations.isEmpty() && !stringStarts.isEmpty()) {
            let interpolation = interpolations[interpolations.size - 1]
            let stringStart = stringStarts[stringStarts.size - 1]
            if (interpolation < pStart && stringStart[1]) {
                builder.AddHint(MakeRange(GetPos(interpolation), GetPos(interpolation + 2)))
            }
        }
        builder.Emit()
    }

    private func DiagUnterminatedRawString(pStart: Int64): Unit {
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unterminated_raw_string,
            MakeRange(GetPos(pStart), GetPos(pCurrent))
        )
        if (!interpolations.isEmpty() && !stringStarts.isEmpty()) {
            let interpolation = interpolations[interpolations.size - 1]
            let stringStart = stringStarts[stringStarts.size - 1]
            if (interpolation < pStart && !stringStart[1]) {
                builder.AddHint(MakeRange(GetPos(interpolation), GetPos(interpolation + 2)))
            }
        }
        builder.Emit()
    }

    private func DiagUnterminatedInterpolation(): Unit {
        let interpolation = interpolations[interpolations.size - 1]
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unterminated_interpolation,
            MakeRange(GetPos(interpolation), GetPos(pCurrent) + 1)
        )
        builder.AddHint(GetPos(stringStarts[stringStarts.size - 1][0]))
        builder.Emit()
    }

    private func ProcessIllegalToken(needStringParts: Bool, multiLine: Bool, pStart: Int64, isJString!: Bool = false): ScannedToken {
        let isMatchEnd = currentChar == -1
        if (success) {
            if (multiLine) {
                DiagUnterminatedMultiLineString(pStart)
            } else {
                DiagUnterminatedSingleLineString(pStart, isMatchEnd, isJString)
            }
            success = false
        }
        let tokKind = if (multiLine) {
            TokenKind.MULTILINE_STRING
        } else if (isJString) {
            TokenKind.JSTRING_LITERAL
        } else {
            TokenKind.STRING_LITERAL
        }
        let token = ScannedToken(tokKind, input[pStart..pCurrent], pos, GetPos(pCurrent), offset: pStart)
        if (needStringParts) {
            let parts = ArrayList<StringPart>()
            parts.add(StringPart(StringPartKind.STR, token.text, token.begin, token.end))
            stringPartsMap.add(stringPartKey(token.begin), parts)
        }
        return token
    }

    private func ScanStringOrJString(pStart: Int64, needStringParts!: Bool = true, isJString!: Bool = false): (ScannedToken, Bool) {
        var res = true
        let stringParts = ArrayList<StringPart>()
        var begin = pStart + 1
        stringStarts.add((pStart, false))
        let stringTokenKind = if (isJString) { TokenKind.JSTRING_LITERAL } else { TokenKind.STRING_LITERAL }
        var offset: Int64 = 1
        var beginPos = GetPos(begin)
        if (isJString) {
            ReadUTF8Char()
            offset++
            begin = pStart + offset
            beginPos = GetPos(begin)
        }
        let quoteChar = currentChar
        while (true) {
            ReadUTF8Char()
            if (currentChar == quoteChar) {
                stringParts.add(StringPart(StringPartKind.STR, input[begin..pCurrent], beginPos, GetPos(pCurrent)))
                break
            } else if (IsCurrentCharLineTerminator() || currentChar == -1) {
                stringStarts.remove(at: stringStarts.size - 1)
                return (ProcessIllegalToken(needStringParts, false, if (isJString) { pStart + 1 } else { pStart }, isJString: isJString), false)
            } else if (currentChar == Int64(b'\\')) {
                ProcessEscape(pStart, true, false)
            } else if (currentChar == Int64(b'$') && getNextChar(0) == b'{' && !isJString) {
                let processed = ProcessStringInterpolation(begin, beginPos, stringParts, false)
                begin = processed[0]
                beginPos = GetPos(begin)
                res = processed[1] == 1
                if (!res) {
                    break
                }
            }
        }
        var ret = ScannedToken(stringTokenKind, input[pStart + offset..pCurrent], pos, GetPos(pNext), offset: pStart + offset)
        ret.isSingleQuote = quoteChar == Int64(b'\'')
        if (needStringParts) {
            stringPartsMap.add(stringPartKey(ret.begin), stringParts)
        }
        stringStarts.remove(at: stringStarts.size - 1)
        return (ret, res)
    }

    private func ScanInterpolationString(allowNewLine: Bool): Bool {
        interpolations.add(pCurrent)
        ReadUTF8Char()
        let balanced = ScanInterpolationStringLiteralHoleBalancedText(b'}', allowNewLine)
        interpolations.remove(at: interpolations.size - 1)
        return balanced && currentChar == Int64(b'}')
    }

    private func ScanInterpolationStringLiteralHoleComment(allowNewline: Bool): Bool {
        if (getNextChar(0) == b'/' && !allowNewline) {
            while (true) {
                ReadUTF8Char()
                if (IsCurrentCharLineTerminator() || currentChar == -1) {
                    break
                }
            }
            if (success) {
                DiagUnterminatedInterpolation()
                success = false
            }
            Back()
            return false
        }
        if (getNextChar(0) == b'*' || getNextChar(0) == b'/') {
            return ScanComment(pCurrent, allowNewLine: allowNewline)[1]
        }
        return true
    }

    private func ProcessInterpolationStringLiteralLineBreak(allowNewline: Bool): Bool {
        if (IsCurrentCharLineTerminator()) {
            if (allowNewline) {
                return true
            }
        }
        if (success) {
            let interpolation = interpolations[interpolations.size - 1]
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.lex_unterminated_interpolation,
                MakeRange(GetPos(interpolation), GetPos(pCurrent) + 1)
            )
            if (!allowNewline && currentChar != -1) {
                builder.AddHint(GetPos(stringStarts[stringStarts.size - 1][0]))
            }
            builder.Emit()
            success = false
        }
        return false
    }

    private func ScanInterpolationStringLiteralHoleBalancedTextString(allowNewline: Bool): Bool {
        CJC_ASSERT(currentChar == Int64(b'\'') || currentChar == Int64(b'"'))
        if (getNextChar(0) == UInt8(currentChar) && getNextChar(1) == UInt8(currentChar)) {
            return ScanMultiLineString(pCurrent, needStringParts: false, allowNewline: allowNewline)[1]
        }
        return ScanStringOrJString(pCurrent, needStringParts: false)[1]
    }

    private func ScanInterpolationStringLiteralHoleBalancedText(endingChar: UInt8, allowNewline: Bool): Bool {
        while (true) {
            ReadUTF8Char()
            if (currentChar == Int64(b'J') && isQuote(Int64(getNextChar(0)))) {
                if (!ScanStringOrJString(pCurrent, needStringParts: false, isJString: true)[1]) {
                    return false
                }
            } else if (isQuote(currentChar)) {
                if (!ScanInterpolationStringLiteralHoleBalancedTextString(allowNewline)) {
                    return false
                }
            } else if (currentChar == Int64(b'#') &&
                (getNextChar(0) == b'#' || getNextChar(0) == b'"' || getNextChar(0) == b'\'')) {
                if (!ScanMultiLineRawString(pCurrent, allowNewline: allowNewline)[1]) {
                    return false
                }
            } else if (currentChar == Int64(b'{')) {
                if (!ScanInterpolationStringLiteralHoleBalancedText(b'}', allowNewline)) {
                    return false
                }
            } else if (currentChar == Int64(endingChar)) {
                return true
            } else if (currentChar == -1 || IsCurrentCharLineTerminator()) {
                if (!ProcessInterpolationStringLiteralLineBreak(allowNewline)) {
                    return false
                }
            } else if (currentChar == Int64(b'/')) {
                if (!ScanInterpolationStringLiteralHoleComment(allowNewline)) {
                    return false
                }
            }
        }
        return true
    }

    private func ProcessStringInterpolation(
        pStart: Int64,
        beginPos: Position,
        stringParts: ArrayList<StringPart>,
        allowNewLine: Bool
    ): (Int64, Int64) {
        var begin = pStart
        var localBeginPos = beginPos
        let interpolationAtBegin = allowNewLine && GetPos(pCurrent).column == 1
        if (begin != pCurrent || interpolationAtBegin) {
            stringParts.add(StringPart(StringPartKind.STR, input[begin..pCurrent], localBeginPos, GetPos(pCurrent)))
            begin = pCurrent
            localBeginPos = GetPos(begin)
        }
        let closeBrace = ScanInterpolationString(allowNewLine)
        if (closeBrace) {
            stringParts.add(StringPart(StringPartKind.EXPR, input[begin..pCurrent + 1], localBeginPos, GetPos(pCurrent + 1)))
            begin = pCurrent + 1
        }
        return (begin, if (closeBrace) { 1 } else { 0 })
    }

    private func ScanMultiLineString(pStart: Int64, needStringParts!: Bool = true,
        allowNewline!: Bool = true): (ScannedToken, Bool) {
        var res = true
        let stringParts = ArrayList<StringPart>()
        stringStarts.add((pCurrent, true))
        let quoteChar = currentChar
        ReadUTF8Char()
        ReadUTF8Char()
        var beginOffset: Int64 = 3
        let terminatorLength = Int64(GetLineTerminatorLength(bytes, pNext))
        if (terminatorLength > 0) {
            // Consume the nested literal for recovery so its closer is not parsed as a new opener.
            if (!allowNewline && success) {
                DiagUnterminatedSingleLineString(pStart, false, false)
                success = false
            }
            beginOffset += terminatorLength
        } else if (success) {
            let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_multiline_string_start_from_newline, GetPos(pNext))
            builder.AddHint(MakeRange(GetPos(pStart), GetPos(pNext)))
            builder.Emit()
            success = false
        }
        var begin = pStart + beginOffset
        var beginPos = GetPos(begin)
        while (true) {
            ReadUTF8Char()
            if (currentChar == Int64(b'\\')) {
                ProcessEscape(pStart, true, false)
            } else if (currentChar == quoteChar && getNextChar(0) == UInt8(quoteChar) && getNextChar(1) == UInt8(quoteChar)) {
                stringParts.add(StringPart(StringPartKind.STR, input[begin..pCurrent], beginPos, GetPos(pCurrent)))
                ReadUTF8Char()
                ReadUTF8Char()
                break
            } else if (currentChar == -1) {
                stringStarts.remove(at: stringStarts.size - 1)
                return (ProcessIllegalToken(needStringParts, true, pStart), false)
            } else if (currentChar == Int64(b'$') && getNextChar(0) == b'{') {
                let processed = ProcessStringInterpolation(begin, beginPos, stringParts, true)
                begin = processed[0]
                beginPos = GetPos(begin)
                res = res && (processed[1] == 1)
            }
        }
        var ret = ScannedToken(TokenKind.MULTILINE_STRING, input[pStart + beginOffset..pCurrent - 2], pos, GetPos(pNext), offset: pStart + beginOffset)
        ret.isSingleQuote = quoteChar == Int64(b'\'')
        if (needStringParts) {
            stringPartsMap.add(stringPartKey(ret.begin), stringParts)
        }
        stringStarts.remove(at: stringStarts.size - 1)
        return (ret, res)
    }

    private func ConsumeNChar(n: UInt32): Unit {
        var count: UInt32 = 0u32
        while (count < n) {
            ReadUTF8Char()
            count++
        }
    }

    private func ScanMultiLineRawString(pStart: Int64, allowNewline!: Bool = true): (ScannedToken, Bool) {
        while (currentChar == Int64(b'#')) {
            ReadUTF8Char()
        }
        // Each opening hash occupies exactly one byte.
        let length = rawDelimiterCount(pCurrent - pStart)
        if (length.isNone()) {
            if (success) {
                let builder = diag.DiagnoseRefactor(DiagKindRefactor.parse_diag_error, GetPos(pStart),
                    arguments: ["raw string delimiter exceeds the 32-bit token limit"])
                builder.diagnostic.diagCategory = DiagCategory.LEX
                builder.AddMainHintArguments("delimiter too long")
                builder.Emit()
                success = false
            }
            return (ScannedToken(TokenKind.MULTILINE_RAW_STRING, "", pos, GetPos(pNext)), false)
        }
        let delimiterNum = length.getOrThrow()
        if (currentChar != Int64(b'"') && currentChar != Int64(b'\'')) {
            if (IsQuoteContext()) {
                pCurrent = pStart
                pNext = pStart + 1
                return (ScannedToken(TokenKind.HASH, "#", GetPos(pStart), GetPos(pNext)), false)
            }
            if (success) {
                let builder = diag.DiagnoseRefactor(
                    DiagKindRefactor.lex_expected_quote_in_raw_string, GetPos(pCurrent),
                    arguments: [ConvertCurrentChar()]
                )
                builder.AddHint(MakeRange(GetPos(pStart), GetPos(pCurrent)))
                builder.Emit()
                success = false
            }
            if (currentChar != -1) {
                Back()
            }
            return (ScannedToken(TokenKind.MULTILINE_RAW_STRING, "", pos, GetPos(pNext)), false)
        }
        let quoteChar = currentChar
        while (true) {
            ReadUTF8Char()
            if (currentChar == quoteChar && getNextChar(0) == b'#') {
                var tmp = pNext
                var count = delimiterNum
                while (tmp < bytes.size && bytes[tmp] == b'#' && count > 0u32) {
                    count--
                    tmp++
                }
                if (count == 0u32) {
                    ConsumeNChar(delimiterNum)
                    break
                }
            } else if (currentChar == -1) {
                if (success) {
                    if (IsQuoteContext()) {
                        pCurrent = pStart
                        pNext = pStart + 1
                        return (ScannedToken(TokenKind.HASH, "#", GetPos(pStart), GetPos(pNext)), false)
                    }
                    DiagUnterminatedRawString(pStart)
                    success = false
                }
                return (ScannedToken(TokenKind.MULTILINE_RAW_STRING, "", pos, GetPos(pNext)), false)
            } else if (!allowNewline && IsCurrentCharLineTerminator()) {
                // The enclosing single-line string ends at the newline, whatever literal is nested in its hole.
                if (success) {
                    DiagUnterminatedSingleLineString(pStart, false, false)
                    success = false
                }
                return (ScannedToken(TokenKind.MULTILINE_RAW_STRING, "", pos, GetPos(pNext)), false)
            }
        }
        var tok = ScannedToken(
            TokenKind.MULTILINE_RAW_STRING,
            input[pStart + Int64(delimiterNum) + 1..pCurrent - Int64(delimiterNum)],
            pos,
            GetPos(pNext), offset: pStart + Int64(delimiterNum) + 1
        )
        tok.delimiterNum = delimiterNum
        tok.isSingleQuote = quoteChar == Int64(b'\'')
        return (tok, true)
    }

    private func ScanMultiLineComment(pStart: Int64, allowNewLine: Bool): (ScannedToken, Bool) {
        var level: Int64 = 1
        while (currentChar != -1 && level > 0) {
            ReadUTF8Char()
            if (IsCurrentCharLineTerminator() && success && !allowNewLine) {
                DiagUnterminatedInterpolation()
                success = false
                break
            }
            if (currentChar == Int64(b'*') && getNextChar(0) == b'/') {
                level--
                ReadUTF8Char()
            } else if (currentChar == Int64(b'/') && getNextChar(0) == b'*') {
                level++
                ReadUTF8Char()
            }
        }
        if (level > 0) {
            if (success) {
                lexDiagnose(diag, DiagKindRefactor.lex_unterminated_block_comment, MakeRange(GetPos(pStart), GetPos(pCurrent)))
                success = false
            }
            return (ScannedToken(TokenKind.COMMENT, input[pStart..pNext], pos, GetPos(pNext), offset: pStart), false)
        }
        return (ScannedToken(TokenKind.COMMENT, input[pStart..pNext], pos, GetPos(pNext), offset: pStart), true)
    }

    private func ScanComment(pStart: Int64, allowNewLine!: Bool = true): (ScannedToken, Bool) {
        ReadUTF8Char()
        if (currentChar == Int64(b'*')) {
            return ScanMultiLineComment(pStart, allowNewLine)
        }
        while (currentChar != -1 && !IsCurrentCharLineTerminator()) {
            ReadUTF8Char()
        }
        if (IsCurrentCharLineTerminator()) {
            Back()
        }
        return (ScannedToken(TokenKind.COMMENT, input[pStart..pNext], pos, GetPos(pNext), offset: pStart), true)
    }

    private func ScanCharDiagUnterminated(pStart: Int64): Unit {
        if (success) {
            lexDiagnose(diag, DiagKindRefactor.lex_unterminated_char_literal, MakeRange(GetPos(pStart), GetPos(pCurrent) + 1))
            success = false
        }
    }

    private func DiagCharactersOverflow(pStart: Int64): Unit {
        let range = MakeRange(GetPos(pStart), GetPos(pCurrent + 1))
        let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_characters_overflow, range)
        let innerBegin = pStart + 2
        let inner = if (innerBegin <= pCurrent) { input[innerBegin..pCurrent] } else { "" }
        let help = DiagHelp("if you intended to write a string literal, use '\"'")
        help.AddSubstitution(range, "\"" + inner + "\"")
        builder.AddHelp(help)
        builder.Emit()
    }

    private func ProcessIllegalCharValue(pStart: Int64, beginOffset: Int64): (ScannedToken, Bool) {
        if (currentChar == Int64(b'\'')) {
            if (success) {
                lexDiagnose(diag, DiagKindRefactor.lex_expected_character_in_char_literal, MakeRange(GetPos(pStart), GetPos(pCurrent + 1)))
                success = false
            }
            return (ScannedToken(TokenKind.RUNE_LITERAL, input[pStart + beginOffset..pCurrent], pos, GetPos(pCurrent), offset: pStart + beginOffset), true)
        }
        ScanCharDiagUnterminated(pStart)
        return (ScannedToken(TokenKind.RUNE_LITERAL, input[pStart + beginOffset..pCurrent], pos, GetPos(pCurrent), offset: pStart + beginOffset), false)
    }

    private func ProcessIllegalRightQuotation(pStart: Int64, quoteChar: Int64): Bool {
        while (currentChar != quoteChar && !IsCurrentCharLineTerminator() && currentChar != -1) {
            ReadUTF8Char()
        }
        if (currentChar != quoteChar) {
            ScanCharDiagUnterminated(pStart)
            return false
        }
        if (success) {
            DiagCharactersOverflow(pStart)
            success = false
        }
        return true
    }

    private func ScanChar(pStart: Int64, isByteLiteral!: Bool = false): (ScannedToken, Bool) {
        ReadUTF8Char()
        let quoteChar = currentChar
        let beginOffset: Int64 = 2
        ReadUTF8Char()
        if (currentChar == quoteChar || IsCurrentCharLineTerminator()) {
            return ProcessIllegalCharValue(pStart, beginOffset)
        }
        if (currentChar == Int64(b'\\')) {
            ProcessEscape(pStart, false, isByteLiteral)
        }
        ReadUTF8Char()
        var ok = true
        if (currentChar != quoteChar) {
            ok = ProcessIllegalRightQuotation(pStart, quoteChar)
        }
        var tok = ScannedToken(TokenKind.RUNE_LITERAL, input[pStart + beginOffset..pCurrent], pos, GetPos(pNext), offset: pStart + beginOffset)
        tok.isSingleQuote = quoteChar == Int64(b'\'')
        return (tok, ok)
    }

    private func DiagUnrecognizedCharInByte(c: Int64, str: String, pStart: Int64, range: (Position, Position)): Unit {
        CJC_ASSERT(c > Int64(ASCII_BASE))
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_unrecognized_char_in_binary_string,
            MakeRange(range[0], range[1]), arguments: [ConvertChar(c), str]
        )
        let hintPos = GetPos(pStart)
        builder.AddHint(MakeRange(hintPos, hintPos + 2), arguments: [str])
        builder.AddNote("character in " + str + " must be ASCII")
        builder.Emit()
    }

    private func ScanByteUInt8(pStart: Int64): ScannedToken {
        let intByteGapLen: Int64 = 3
        var token = ScanChar(pStart, isByteLiteral: true)[0]
        if (let Some(position) <- token.text.indexOf("\\u") &&
            let Some(lCurl) <- token.text.indexOf("{", position) &&
            let Some(rCurl) <- token.text.indexOf("}", position) &&
            rCurl - lCurl > intByteGapLen && success) {
            lexDiagnose(diag, DiagKindRefactor.lex_too_many_digits, GetPos(pStart + intByteGapLen), token.text)
            success = false
        }
        let codepoints = UTF8ToChar32(token.text)
        if (!codepoints.isEmpty() && codepoints[0] > UInt32(ASCII_BASE) && success) {
            DiagUnrecognizedCharInByte(
                Int64(codepoints[0]), "character byte literal", pStart, (GetPos(pStart + 2), GetPos(pCurrent))
            )
            success = false
        }
        if (token.sourceOffset == pStart + 2 && pNext == pStart + token.text.size + 3 && bytes[pNext - 1] == b'\'') {
            token.sourceOffset = pStart
            token.text = input[pStart..pNext]
        } else {
            token.sourceOffset = -1
            token.text = "b'" + token.text + "'"
        }
        token.kind = TokenKind.RUNE_BYTE_LITERAL
        return token
    }

    private func ScanSingleOrMultiLineString(pStart: Int64): ScannedToken {
        success = true
        CJC_ASSERT(currentChar == Int64(b'\'') || currentChar == Int64(b'"'))
        if (getNextChar(0) == UInt8(currentChar) && getNextChar(1) == UInt8(currentChar)) {
            return ScanMultiLineString(pStart)[0]
        }
        return ScanStringOrJString(pStart)[0]
    }

    private func IsCharOrString(): Bool {
        return (currentChar == Int64(b'b') && getNextChar(0) == b'\'') ||
            (currentChar == Int64(b'r') && (getNextChar(0) == b'\'' || getNextChar(0) == b'"')) ||
            currentChar == Int64(b'#') || currentChar == Int64(b'\'') || currentChar == Int64(b'"')
    }

    private func ScanCharOrString(pStart: Int64): ScannedToken {
        if (currentChar == Int64(b'b') && getNextChar(0) == b'\'') {
            return ScanByteUInt8(pStart)
        }
        if (currentChar == Int64(b'r') && (getNextChar(0) == b'\'' || getNextChar(0) == b'"')) {
            return ScanChar(pStart)[0]
        }
        if (currentChar == Int64(b'#')) {
            return ScanMultiLineRawString(pStart)[0]
        }
        if (currentChar == Int64(b'\'') || currentChar == Int64(b'"')) {
            return ScanSingleOrMultiLineString(pStart)
        }
        return ScanSymbol(pStart)
    }

    private func ScanSymbolPlus(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'+')) {
            return
        }
        if (currentChar == Int64(b'&')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolHyphen(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'-')) {
            return
        }
        if (currentChar == Int64(b'=')) {
            return
        }
        if (currentChar == Int64(b'&')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'>')) {
            return
        }
        Back()
    }

    private func ScanSymbolAsterisk(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'*')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'&')) {
                ReadUTF8Char()
                if (currentChar == Int64(b'=')) {
                    return
                }
            } else if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        } else if (currentChar == Int64(b'&')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        }
        Back()
    }

    private func ScanSymbolAmpersand(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'&')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolExclamation(): Unit {
        if (getNextChar(0) == b'i' && getNextChar(1) == b'n' &&
            (getNextChar(2) == b' ' || getNextChar(2) == b'\r' || getNextChar(2) == b'\n')) {
            ReadUTF8Char()
            ReadUTF8Char()
            return
        }
        ReadUTF8Char()
        if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolLessThan(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'<')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        } else if (currentChar == Int64(b':')) {
            return
        } else if (currentChar == Int64(b'-')) {
            return
        }
        Back()
    }

    private func ScanSymbolGreaterThan(): Unit {
        if (splitAmbiguousToken) {
            return
        }
        ReadUTF8Char()
        if (currentChar == Int64(b'>')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolAt(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'!')) {
            return
        }
        Back()
    }

    private func ScanSymbolEqual(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'=')) {
            return
        }
        if (currentChar == Int64(b'>')) {
            return
        }
        Back()
    }

    private func ScanSymbolPercentSign(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'=')) {
            return
        }
        Back()
    }

    private func ScanSymbolVerticalBar(): Unit {
        ReadUTF8Char()
        if (currentChar == Int64(b'|')) {
            ReadUTF8Char()
            if (currentChar == Int64(b'=')) {
                return
            }
        } else if (currentChar == Int64(b'=')) {
            return
        } else if (currentChar == Int64(b'>')) {
            return
        }
        Back()
    }

    private func ScanSymbolTilde(): Unit {
        ReadUTF8Char()
        if (currentChar != Int64(b'>')) {
            Back()
        }
    }

    private func ScanSymbolCaret(): Unit {
        if (getNextChar(0) == b'=') {
            ReadUTF8Char()
        }
    }

    private func ScanSymbolQuest(): Unit {
        if (splitAmbiguousToken) {
            return
        }
        if (getNextChar(0) == b'?') {
            ReadUTF8Char()
        }
    }

    private func ScanSymbolColon(): Unit {
        ReadUTF8Char()
        if (currentChar != Int64(b':')) {
            Back()
        }
    }

    private func scanSimpleSymbol(): Unit {
        let first = currentByte()
        if (first == b'~') {
            ScanSymbolTilde()
        } else if (first == b'+') {
            ScanSymbolPlus()
        } else if (first == b'-') {
            ScanSymbolHyphen()
        } else if (first == b'*') {
            ScanSymbolAsterisk()
        } else if (first == b'&') {
            ScanSymbolAmpersand()
        } else if (first == b'^') {
            ScanSymbolCaret()
        } else if (first == b'!') {
            ScanSymbolExclamation()
        } else if (first == b'<') {
            ScanSymbolLessThan()
        } else if (first == b'>') {
            ScanSymbolGreaterThan()
        } else if (first == b'=') {
            ScanSymbolEqual()
        } else if (first == b'%') {
            ScanSymbolPercentSign()
        } else if (first == b'|') {
            ScanSymbolVerticalBar()
        } else if (first == b'?') {
            ScanSymbolQuest()
        } else if (first == b'@') {
            ScanSymbolAt()
        } else if (first == b':') {
            ScanSymbolColon()
        }
    }

    private func GetSymbolToken(pStart: Int64): ScannedToken {
        let literal = stream.slice(pStart, pNext)
        let kind = LookupKeyword(literal)
        if (kind == TokenKind.IDENTIFIER) {
            if (success) {
                DiagUnknownStartOfToken(GetPos(pStart))
                success = false
            }
            return ScannedToken(TokenKind.ILLEGAL, literal, pos, GetPos(pNext), offset: pStart)
        }
        return ScannedToken(kind, literal, pos, GetPos(pNext), offset: pStart)
    }

    private func DiagUnknownStartOfToken(curPos: Position): Unit {
        let arg = ConvertCurrentChar()
        let builder = diag.DiagnoseRefactor(DiagKindRefactor.lex_unknown_start_of_token, curPos, arguments: [arg])
        builder.AddMainHintArguments([arg])
        builder.Emit()
    }

    private func DiagUnexpectedDollarIdentifier(t: ScannedToken): Unit {
        let foundWildcard = t.kind == TokenKind.WILDCARD
        let foundMsg = (if (foundWildcard) { "symbol '" } else { "keyword '" }) + t.text + "'"
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.lex_expected_identifier_after_dollar, MakeRange(t.begin, t.end),
            arguments: [foundMsg]
        )
        if (foundWildcard) {
            builder.diagnostic.mainHint.str = "expected a Unicode XID_Continue after underscore"
            builder.Emit()
            return
        }
        let help = DiagHelp("you could escape keyword as identifier using '`'")
        help.AddSubstitution(MakeRange(t.begin, t.end), "`" + t.text + "`")
        builder.AddHelp(help)
        builder.Emit()
    }

    private func ScanSymbol(pStart: Int64): ScannedToken {
        if (currentChar == Int64(b'$')) {
            ReadUTF8Char()
            if (isCJXIDStart(currentChar)) {
                let tok = ScanIdentifierOrKeyword(ScannedToken(TokenKind.IDENTIFIER), pStart + 1)
                if (tok.kind != TokenKind.IDENTIFIER) {
                    DiagUnexpectedDollarIdentifier(tok)
                }
                if (tok.sourceOffset == pStart + 1) {
                    return ScannedToken(TokenKind.DOLLAR_IDENTIFIER, input[pStart..tok.sourceOffset + tok.text.size],
                        pos, GetPos(pNext), offset: pStart)
                }
                return ScannedToken(TokenKind.DOLLAR_IDENTIFIER, "$" + tok.text, pos, GetPos(pNext))
            }
            if (currentChar == Int64(b'`')) {
                let tok = ScanBackquotedIdentifier(pStart + 1)
                if (tok.sourceOffset == pStart + 1) {
                    return ScannedToken(TokenKind.DOLLAR_IDENTIFIER, input[pStart..tok.sourceOffset + tok.text.size],
                        pos, GetPos(pNext), offset: pStart)
                }
                return ScannedToken(TokenKind.DOLLAR_IDENTIFIER, "$" + tok.text, pos, GetPos(pNext))
            }
            Back()
        } else {
            scanSimpleSymbol()
        }
        return GetSymbolToken(pStart)
    }

    private func ScanDivOrComment(pStart: Int64): ScannedToken {
        if (getNextChar(0) != b'/' && getNextChar(0) != b'*') {
            if (getNextChar(0) == b'=') {
                ReadUTF8Char()
                return ScannedToken(TokenKind.DIV_ASSIGN, "/=", pos, pos + 2)
            }
            return ScannedToken(TokenKind.DIV, "/", pos, pos + 1)
        }
        let token = ScanComment(pStart)[0]
        return token
    }

    private func ScanBase(): ScannedToken {
        let pStart = pNext
        success = true
        ReadUTF8Char()
        pos = GetPos(pStart)
        if (currentChar == -1) {
            return ScannedToken(TokenKind.END, "", pos, pos)
        }
        if (currentChar == Int64(b'\n')) {
            return ScannedToken(TokenKind.NL, "\n", pos, pos + 1, offset: pStart)
        }
        if (GetLineTerminatorLength(bytes, pCurrent) == WINDOWS_LINE_TERMINATOR_LENGTH) {
            return ScannedToken(TokenKind.NL, "\r\n", pos, pos + 1, offset: pStart)
        }
        if (IsCharOrString()) {
            return ScanCharOrString(pStart)
        }
        if (currentChar == Int64(b'J') && getNextChar(0) == b'"') {
            return ScanStringOrJString(pStart, needStringParts: false, isJString: true)[0]
        }
        if (isCJXIDStart(currentChar)) {
            return ScanIdentifierOrKeyword(ScannedToken(TokenKind.IDENTIFIER), pStart)
        }
        if (currentChar == Int64(b'`')) {
            return ScanBackquotedIdentifier(pStart)
        }
        if (isDigit(currentChar) || currentChar == Int64(b'.')) {
            return ScanNumberOrDotPrefixSymbol(pStart)
        }
        if (currentChar == Int64(b'/')) {
            return ScanDivOrComment(pStart)
        }
        if (currentChar == Int64(b'\\') && isMacroEscape(getNextChar(0))) {
            return ScannedToken(TokenKind.ILLEGAL, "\\", pos, pos + 1)
        }
        return ScanSymbol(pStart)
    }

    private func ScanFromTokens(): TokenId {
        if (Int64(curToken.raw) >= inputEnd) {
            return implicitEnd(ScannedToken(TokenKind.END, "", pos, pos), UInt32(inputTokenCount))
        }
        let id = curToken
        let token = stream.view(id)
        if (token.kind == TokenKind.END) {
            return id
        }
        if (splitAmbiguousToken && (token.kind == TokenKind.COALESCING ||
            token.kind == TokenKind.RSHIFT_ASSIGN || token.kind == TokenKind.RSHIFT || token.kind == TokenKind.GE)) {
            let fragmentCount: Int64 = if (token.kind == TokenKind.RSHIFT_ASSIGN) { 3 } else { 2 }
            let isAssign = (token.kind == TokenKind.GE || token.kind == TokenKind.RSHIFT_ASSIGN) &&
                splitTokenOffset == fragmentCount - 1
            let kind = if (token.kind == TokenKind.COALESCING) { TokenKind.QUEST } else if (isAssign) {
                TokenKind.ASSIGN
            } else {
                TokenKind.GT
            }
            let begin = token.Begin() + splitTokenOffset
            let fragment = ScannedToken(kind, TokenKindLiteral(kind), begin, begin + 1)
            splitTokenOffset++
            if (splitTokenOffset == fragmentCount) {
                splitTokenOffset = 0
                curToken = TokenId(curToken.raw + 1)
            }
            return stream.append(fragment, UInt32(stream.origin(id)))
        }
        curToken = TokenId(curToken.raw + 1)
        return id
    }

    private func implicitEnd(token: ScannedToken, origin: UInt32): TokenId {
        // Each lexer has one source/file and an implicit END is zero-width.
        if (eofId.raw == UInt32.Max || stream.position(eofId, true) != token.begin) {
            eofId = stream.append(token, origin)
        }
        return eofId
    }

    private func Scan(): TokenId {
        let firstNewRow = stream.size
        let id: TokenId
        var isComment = false
        if (enableScan) {
            let token: ScannedToken
            if (bytes.isEmpty()) {
                token = ScannedToken(TokenKind.END, "", posBase, posBase)
            } else if (pNext >= bytes.size) {
                token = ScannedToken(TokenKind.END, "", GetPos(pNext), GetPos(pNext))
            } else {
                while (getNextChar(0) == b' ' || getNextChar(0) == b'\t' || getNextChar(0) == b'\f') { pNext++ }
                token = ScanBase()
            }
            id = if (token.kind == TokenKind.END) { implicitEnd(token, 0) } else { stream.append(token, 0) }
            isComment = token.kind == TokenKind.COMMENT
        } else {
            id = ScanFromTokens()
        }
        let result = if (enableCollectTokenStream) { recordOrdered(id, firstNewRow) } else { id }
        if (id.raw == eofId.raw) { eofId = result }
        if (isComment) { comments.add(result) }
        return result
    }

    // Source order is the common case. Token input and speculative rescans can
    // arrive out of order; preserve the position ordering of TreeSet<Token>.
    private func recordOrdered(id: TokenId, firstNewRow: Int64): TokenId {
        let begin = stream.position(id, true)
        if (orderedTokens.isEmpty() || stream.position(orderedTokens[orderedTokens.size - 1], true) < begin) {
            orderedTokens.add(id)
            return id
        }
        var lo: Int64 = 0
        var hi = orderedTokens.size
        while (lo < hi) {
            let mid = lo + (hi - lo) / 2
            if (stream.position(orderedTokens[mid], true) < begin) { lo = mid + 1 } else { hi = mid }
        }
        let recorded = orderedTokens[lo]
        if (stream.position(recorded, true) != begin) {
            orderedTokens.add(id, at: lo)
        } else if (Int64(id.raw) == firstNewRow) {
            return stream.reuseIdenticalTail(recorded, id)
        }
        return id
    }
}

public func ProcessQuotaMarks(value: String, processSingle!: Bool = false): String {
    var inDollar = false
    var leftCurl: Int64 = 0
    var quoteNum: Int64 = 0
    let out = ArrayList<Byte>()
    let bytes = value.toArray()
    var index: Int64 = 0
    while (index < bytes.size) {
        let ch = bytes[index]
        if (!out.isEmpty() && out[out.size - 1] == b'$' && ch == b'{') {
            inDollar = true
        }
        if (inDollar && ch == b'{') {
            leftCurl++
        }
        if (inDollar && ch == b'}') {
            if (leftCurl > 0) {
                leftCurl--
            }
            if (leftCurl == 0) {
                inDollar = false
            }
        }
        if (inDollar) {
            out.add(ch)
            index++
            continue
        }
        if (ch == b'"' && (out.isEmpty() || out[out.size - 1] != b'\\')) {
            quoteNum++
            if (quoteNum == 3) {
                quoteNum = 0
                appendBytes(out, "\\\"\\\"\\\"")
            }
            index++
            continue
        }
        while (quoteNum > 0) {
            appendBytes(out, if (processSingle) { "\\\"" } else { "\"" })
            quoteNum--
        }
        out.add(ch)
        index++
    }
    while (quoteNum > 0) {
        appendBytes(out, if (processSingle) { "\\\"" } else { "\"" })
        quoteNum--
    }
    return String.fromUtf8(out.toArray())
}

private func appendBytes(out: ArrayList<Byte>, value: String): Unit {
    for (byte in value.toArray()) {
        out.add(byte)
    }
}
