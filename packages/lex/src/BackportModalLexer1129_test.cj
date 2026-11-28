package cjcj::lex

import cjcj::basic.{DiagnosticEngine, SourceManager}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BackportModalLexer1129Test {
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
