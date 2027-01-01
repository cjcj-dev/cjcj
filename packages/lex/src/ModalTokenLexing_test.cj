package cjcj::lex

import cjcj::basic.{DiagnosticEngine, SourceManager}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ModalTokenLexingTest {
    @TestCase
    func singleLookaheadKeepsItsTokenAfterConsumption(): Unit {
        let lexer = Lexer("/* comment */\nlocal!", DiagnosticEngine(), SourceManager())
        @Assert(lexer.Seeing([TokenKind.COMMENT], skipComments: false))
        let first = lexer.LookAheadViewsSkipNL(1)
        @Assert(first.size, 1)
        @Expect(lexer.Next().kind, TokenKind.COMMENT)
        @Expect(lexer.Next().kind, TokenKind.NL)
        @Expect(lexer.Next().Value(), "local")
        @Expect(lexer.LookAheadViewsSkipNL(1)[0].kind, TokenKind.NOT)
        @Expect(first[0].Value(), "local")
        @ExpectThrows[IndexOutOfBoundsException](first[1])
    }

    @TestCase
    func skipNLLookaheadAlsoSkipsCachedComments(): Unit {
        let diagnostics = DiagnosticEngine()
        let lexer = Lexer("/* comment */ local!", diagnostics, SourceManager())
        @Assert(lexer.Seeing([TokenKind.COMMENT], skipComments: false))
        let ahead = lexer.LookAheadSkipNL(2)
        @Assert(ahead.size, 2)
        @Expect(ahead[0].Value(), "local")
        @Expect(ahead[1].kind, TokenKind.NOT)
    }
}
