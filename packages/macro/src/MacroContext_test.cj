package cjcj::macro_pkg

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class MacroContextTest {
    @TestCase
    func qualifiedAnnotationSkipsArgumentsAndNewline(): Unit {
        let tokens = ArrayList<Token>([Token(TokenKind.AT, "@"), Token(TokenKind.IDENTIFIER, "a"),
            Token(TokenKind.DOT, "."), Token(TokenKind.IDENTIFIER, "b"), Token(TokenKind.DOT, "."),
            Token(TokenKind.IDENTIFIER, "Meta"), Token(TokenKind.LSQUARE, "["),
            Token(TokenKind.RSQUARE, "]"), Token(TokenKind.NL, "\n"), Token(TokenKind.AT, "@")])
        @Expect(skipAnnotationTokens(tokens), 9)
    }

    @TestCase
    func interpolationKeepsTheEnclosingMacro(): Unit {
        let outer = MacroCall(MacroExpandExpr())
        let fragment = MacroCall(MacroExpandExpr())
        fragment.isForInterpolation = true
        fragment.parentMacroCall = macroContextParent(outer)
        let nested = MacroCall(MacroExpandExpr())
        nested.isForInterpolation = true
        nested.parentMacroCall = macroContextParent(fragment)
        @Expect(refEq(macroContextParent(nested).getOrThrow(), outer))
    }
}
