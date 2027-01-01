package cjcj::lex

import cjcj::basic.*
import cjcj::utils.IsDigit as isDigit
import cjcj::utils.CJC_ASSERT
import std.collection.*

private enum LexerContext {
    | NORMAL
    | QUOTE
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
    let text = StringBuilder(tokens.size)
    for (token in tokens) {
        let value = token.Value()
        if (value != TokenKindLiteral(token.kind)) {
            if (text.size + value.size > Int64(UInt32.Max)) { return "" }
            text.append(value)
        }
    }
    return text.toString()
}

private func isMacroEscape(value: UInt8): Bool {
    return value == b'$' || value == b'@' || value == b'(' || value == b')' || value == b'[' || value == b']'
}

private const SCRATCH_ROW_LIMIT: Int64 = 32

public class Lexer {
    internal let diag: DiagnosticEngine
    private let source: Source
    internal let input: String
    internal let bytes: Array<Byte>
    private let fileID: UInt64
    internal var pNext: Int64 = 0
    internal var pCurrent: Int64 = 0
    private var pResetNext: Int64 = 0
    private var pResetCurrent: Int64 = 0
    internal var currentChar: Int64 = -1
    internal var ehEnabled: Bool = false
    private var resetLineCount: Int64 = 1
    internal var tokenKind: TokenKind = TokenKind.ILLEGAL
    internal var pos: Position = BEGIN_POSITION
    internal let posBase: Position
    internal let splitAmbiguousToken: Bool
    internal let lineOffsetsFromBase: ArrayList<Int64> = ArrayList<Int64>()
    // Monotonic cursor for GetPos: the line index returned by the previous lookup.
    // Only a hint; lineIndexForOffset validates it, so Reset() needs no fix-up.
    internal var lastLineIdx: Int64 = 0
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
    internal let stringPartsMap: HashMap<Position, ArrayList<StringPart>> = HashMap<Position, ArrayList<StringPart>>()
    private let comments = ArrayList<TokenId>()
    private var resetCommentsSize: Int64 = 0
    internal var success: Bool = true
    internal let stringStarts: ArrayList<(Int64, Bool)> = ArrayList<(Int64, Bool)>()
    internal let interpolations: ArrayList<Int64> = ArrayList<Int64>()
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
        let scanner = this
        inputTokenCount = inputTokens.size
        for (index in 0..inputTokens.size) {
            let token = inputTokens[index]
            if (token.kind == TokenKind.IDENTIFIER && scanner.LookupKeyword(token.Value()) != TokenKind.IDENTIFIER) {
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
        if (num == 1) {
            let (index, _) = nextNonNewline(0)
            return TokenWindow(stream, lookAheadCache[index])
        }
        let result = ArrayList<TokenId>()
        var i: Int64 = 0
        while (result.size < num) {
            let (index, scannedEnd) = nextNonNewline(i)
            result.add(lookAheadCache[index])
            if (scannedEnd) { break }
            i = index + 1
        }
        return TokenWindow(stream, result)
    }

    private func nextNonNewline(start: Int64): (Int64, Bool) {
        for (i in start..lookAheadCache.size) {
            let kind = stream.kindOf(lookAheadCache[i])
            if (kind != TokenKind.COMMENT && kind != TokenKind.NL) { return (i, false) }
        }
        var kind = TokenKind.SENTINEL
        do {
            let id = Scan()
            kind = stream.kindOf(id)
            if (kind != TokenKind.COMMENT) { lookAheadCache.add(id) }
        } while (kind == TokenKind.COMMENT || kind == TokenKind.NL)
        return (lookAheadCache.size - 1, kind == TokenKind.END)
    }

    public func GetComments(): Array<Token> {
        let ret = Array<Token>(comments.size, { i => stream.view(comments[i]).materialize() })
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
        CJC_ASSERT(IsQuoteContext())
        ctx.remove(at: ctx.size - 1)
    }

    public func EnterNormalMod(): Unit {
        ctx.add(LexerContext.NORMAL)
    }

    public func ExitNormalMod(): Unit {
        CJC_ASSERT(!IsQuoteContext())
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
        if (enableCollectTokenStream) { return }
        let rows = stream.size - inputEnd
        if (rows == 0 || (!force && rows <= SCRATCH_ROW_LIMIT)) { return }
        let live = lookAheadCache.size + resetLookAheadCache.size + comments.size + collectTokens.size
        if (!force && rows <= SCRATCH_ROW_LIMIT + 2 * live) { return }
        let previous = stream
        // Reclamation runs before the next scan, so a full generation holds
        // one row beyond the limit. Avoid growing a 32-row array for that row.
        let fresh = previous.emptyScratch(if (force) { 0 } else { SCRATCH_ROW_LIMIT + 1 })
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
    internal func stringPartKey(p: Position): Position { Position(p.line, p.column) }

    public func ClearStringParts(t: Token): Unit {
        stringPartsMap.remove(stringPartKey(t.Begin()))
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

    internal func IsQuoteContext(): Bool {
        CJC_ASSERT(!ctx.isEmpty())
        return match (ctx[ctx.size - 1]) {
            case LexerContext.QUOTE => true
            case LexerContext.NORMAL => false
        }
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
            let scanner = this
            let token = scanner.ScanSource()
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

extend Lexer {
    internal func ScanSource(): ScannedToken {
        if (bytes.isEmpty()) {
            return ScannedToken(TokenKind.END, "", posBase, posBase)
        }
        if (pNext >= bytes.size) {
            let end = GetPos(pNext)
            return ScannedToken(TokenKind.END, "", end, end)
        }
        while (pNext < bytes.size) {
            let ch = bytes[pNext]
            if (ch != b' ' && ch != b'\t' && ch != b'\f') { break }
            pNext++
        }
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
        if (currentChar == Int64(b'\r') && pNext - pCurrent == 2) {
            return ScannedToken(TokenKind.NL, "\r\n", pos, pos + 1, offset: pStart)
        }
        if (IsCharOrString()) {
            return ScanCharOrString(pStart)
        }
        if (currentChar == Int64(b'J') && getNextChar(0) == b'"') {
            return ScanStringOrJString(pStart, needStringParts: false, isJString: true)[0]
        }
        if (isCJXIDStart(currentChar)) {
            return ScanIdentifierOrKeyword(pStart, pos)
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
}
