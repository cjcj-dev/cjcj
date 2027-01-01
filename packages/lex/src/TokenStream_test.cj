package cjcj::lex

import cjcj::basic.{DiagnosticEngine, SourceManager, Position, PositionStatus}
import std.unittest.*
import std.unittest.testmacro.*

private func sameByteAddress(left: Array<UInt8>, right: Array<UInt8>): Bool {
    unsafe {
        let a = acquireArrayRawData(left)
        let b = acquireArrayRawData(right)
        let same = a.pointer.toUIntNative() == b.pointer.toUIntNative()
        releaseArrayRawData(b)
        releaseArrayRawData(a)
        return same
    }
}

@Test
class TokenStreamTest {
    @TestCase
    func cookedLookaheadSurvivesScratchReplacement(): Unit {
        let input = StringBuilder()
        for (_ in 0..100) { input.append("cafe\u{301} ") }
        let lexer = Lexer(input.toString(), DiagnosticEngine(), SourceManager())
        let ahead = lexer.LookAheadViews(2)
        let first = ahead[0]
        let second = ahead[1]
        lexer.SetResetPoint()
        for (_ in 0..100) { @Expect(lexer.NextView().Value(), "café") }
        lexer.Reset()
        @Expect(lexer.NextView().Value(), "café")
        @Expect(lexer.NextView().Begin().column, 8)
        @Expect(first.Value(), "café")
        @Expect(second.Begin().column, 8)
    }

    @TestCase
    func spellingWithUnrepresentableExclusiveEndIsInterned(): Unit {
        let stream = TokenStream("", 1)
        let p = Position(1, 1, 1)
        for (offset in [Int64(UInt32.Max), Int64(UInt32.Max) + 1, Int64.Max]) {
            let id = stream.append(ScannedToken(TokenKind.IDENTIFIER, "x", p, p + 1, offset: offset), 0)
            @Expect(stream.flags(id), 2u16)
            @Expect(stream.view(id).Value(), "x")
        }
    }

    @TestCase
    func rawDelimiterLengthMustFitTheTokenField(): Unit {
        let max = Int64(UInt32.Max)
        @Expect(rawDelimiterCount(max).getOrThrow(), UInt32.Max)
        @Expect(rawDelimiterCount(max + 1).isNone())
        let lexer = Lexer("###\"a\"###", DiagnosticEngine(), SourceManager())
        @Expect(lexer.Next().delimiterNum, 3u32)
    }

    @TestCase
    func unrepresentableCustomBaseReturnsInvalidPosition(): Unit {
        let sm = SourceManager()
        let diag = DiagnosticEngine()
        let end = Lexer("x", diag, sm, Position(1, 1, Int64.Max)).Next().End()
        @Expect(end.IsZero())
        let line = Lexer("\nx", diag, sm, Position(1, Int64.Max, 1))
        let _ = line.Next()
        @Expect(line.Next().Begin().IsZero())
        let last = Lexer("x", diag, sm, Position(1, 1, Int64.Max - 1)).Next()
        @Expect(last.End().column, Int64.Max)
    }

    @TestCase
    func fixedSourceAndCookedSpellingsSurviveGrowth(): Unit {
        let stream = TokenStream("let alpha", 17)
        let begin = Position(17, 2, 1)
        let keyword = stream.append(ScannedToken(TokenKind.LET, "let", begin, begin + 3), 0)
        let name = stream.append(ScannedToken(TokenKind.IDENTIFIER, "alpha", begin + 4, begin + 9, offset: 4), 1)
        let cooked = stream.append(ScannedToken(TokenKind.STRING_LITERAL, "A\nB", begin, begin + 9), 2)
        for (index in 0..100) {
            stream.append(ScannedToken(TokenKind.IDENTIFIER, "synthetic" + index.toString(), begin, begin), 3)
        }
        @Expect(TokenId().raw, UInt32.Max)
        @Expect(keyword.raw, 0u32)
        @Expect(stream.flags(keyword), 0u16)
        @Expect(stream.flags(name), 1u16)
        @Expect(stream.flags(cooked), 2u16)
        @Expect(stream.view(keyword).Value(), "let")
        @Expect(stream.view(name).Value(), "alpha")
        @Expect(stream.view(cooked).Value(), "A\nB")
        @Expect(stream.view(name).End().column, 10)
        @Expect(stream.origin(name), 1)
        @Expect(stream.size, 103)
        for (index in 0..TOKENS.size) {
            @Expect(TokenKindIndex(TokenKindFromIndex(UInt16(index))), index)
        }
    }

    @TestCase
    func lexerUsesBorrowedTextThroughLookaheadAndTokenInput(): Unit {
        let text = ##"let `name` = #"hello"#"##
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        let tokens = Lexer(text, diag, sm).GetTokens()
        for (lexer in [Lexer(text, diag, sm), Lexer(tokens, diag, sm)]) {
            let ahead = lexer.LookAheadViews(4)
            @Expect(lexer.stream.flags(ahead[0].id), 0u16)
            @Expect(lexer.stream.flags(ahead[1].id), 33u16)
            @Expect(lexer.stream.flags(ahead[2].id), 0u16)
            @Expect(lexer.stream.flags(ahead[3].id), 33u16)
            lexer.SetResetPoint()
            let _ = lexer.NextView()
            let rawName = lexer.NextView()
            let _ = lexer.NextView()
            let rawString = lexer.NextView()
            lexer.Reset()
            @Expect(lexer.NextView().kind == TokenKind.LET, true)
            @Expect(rawName.Value(), "`name`")
            @Expect(rawString.Value(), "hello")
            @Expect(rawString.materialize().delimiterNum, 1u32)
        }
        @Expect(diag.GetErrorCount(), 0u64)
    }

    @TestCase
    func escapedSpellingOwnsItsBytes(): Unit {
        let p = Position(7, 1, 1)
        let large = String.fromUtf8(Array<UInt8>(1024 * 1024, repeat: b'c'))
        let lexer = Lexer([Token(TokenKind.IDENTIFIER, "x", p, p + 1),
            Token(TokenKind.END, "", p + 1, p + 1),
            Token(TokenKind.COMMENT, large, p + 2, p + 2 + large.size)],
            DiagnosticEngine(), SourceManager())
        let escaped = lexer.Next().Value()
        @Expect(escaped, "x")
        @Expect(lexer.stream.bytes().size >= large.size, true)
        @Expect(sameByteAddress(unsafe { escaped.rawData() }, lexer.stream.bytes()), false)

        let cooked = TokenStream("", 7).synthetic(TokenKind.IDENTIFIER, "x", p, p + 1)
        let first = cooked.Value()
        let second = cooked.Value()
        @Expect(sameByteAddress(unsafe { first.rawData() }, unsafe { second.rawData() }), false)
    }

    @TestCase
    func repeatedImplicitEndReusesOneRow(): Unit {
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        let p = Position(7, 2, 3)
        for (cts in [false, true]) {
            let input = Lexer([Token(TokenKind.IDENTIFIER, "x", p, p + 1)], diag, sm, cts: cts)
            let _ = input.Next()
            for (lexer in [Lexer("", diag, sm, cts: cts), input]) {
                let end = lexer.NextView()
                let size = lexer.stream.size
                for (_ in 0..128) {
                    @Expect(lexer.Next().kind == TokenKind.END, true)
                }
                @Expect(lexer.NextView().id.raw, end.id.raw)
                @Expect(lexer.stream.size, size)
            }
        }
    }

    @TestCase
    func orderedResetReusesRecordedRow(): Unit {
        let lexer = Lexer("x", DiagnosticEngine(), SourceManager(), cts: true)
        lexer.SetResetPoint()
        for (_ in 0..64) {
            let token = lexer.Next()
            @Assert(token.kind == TokenKind.IDENTIFIER && token.Value() == "x")
            lexer.Reset()
        }
        @Expect(lexer.OrderedTokens().size, 1)
        @Expect(lexer.stream.size, 1)
    }

    @TestCase
    func uncollectedRowsStayBoundedAcrossLookaheadAndRollback(): Unit {
        let code = String.fromUtf8(Array<UInt8>(1024, { i => if (i % 2 == 0) { b'x' } else { b' ' } }))
        let lexer = Lexer(code, DiagnosticEngine(), SourceManager(), Position(7, 3, 70000), cts: false)
        let saved = lexer.LookAheadViewsSkipNL(2)
        lexer.SetResetPoint()
        for (_ in 0..3) {
            for (_ in 0..400) {
                let _ = lexer.LookAheadViews(2)
                let _ = lexer.Next()
                @Assert(lexer.stream.size < 64)
            }
            lexer.Reset()
            @Expect(lexer.stream.size, 2)
            @Expect(lexer.LookAheadViews(1)[0].Begin().column, 70000)
        }
        @Expect(saved[1].Value(), "x")
        @Expect(saved[1].Begin().column, 70002)
    }

    @TestCase
    func extendedEndpointsKeepIndependentCoordinatesAndFlags(): Unit {
        let begin = Position(UInt64.Max, -19, Int64.Max, false)
        var end = Position(UInt64.Max - 7, Int64.Min, -21, true)
        end.Mark(PositionStatus.IGNORE)
        var token = Token(TokenKind.MULTILINE_RAW_STRING, "content", begin, end, cmtForMacDebug: true)
        token.delimiterNum = UInt32.Max
        token.isSingleQuote = true
        let actual = TokenStream("", 0).store(token).materialize()
        @Expect(actual.Begin().fileID, begin.fileID)
        @Expect(actual.Begin().line, begin.line)
        @Expect(actual.Begin().column, begin.column)
        @Expect(actual.Begin().isCurFile, false)
        @Expect(actual.End().fileID, end.fileID)
        @Expect(actual.End().line, end.line)
        @Expect(actual.End().column, end.column)
        @Expect(actual.End().isCurFile, true)
        let ignored = match (actual.End().GetStatus()) {
            case PositionStatus.IGNORE => true
            case _ => false
        }
        @Expect(ignored, true)
        @Expect(actual.commentForMacroDebug, true)
        @Expect(actual.isSingleQuote, true)
        @Expect(actual.delimiterNum, UInt32.Max)
        @Expect(actual.Value(), "content")
    }
}
