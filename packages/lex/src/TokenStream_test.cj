package cjcj::lex

import cjcj::basic.{DiagnosticEngine, SourceManager, Position, PositionStatus}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class TokenStreamTest {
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
