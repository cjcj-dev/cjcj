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

    @TestCase
    func cjAstLexCombinesConsecutiveDoubleArrows(): Unit {
        let code = "a >=> >=> b"
        try (rawCode = unsafe { LibC.mallocCString(code) }.asResource()) {
            let resPtr = unsafe { CJ_AST_Lex(CPointer<Unit>(), rawCode.value, code.size) }
            @Assert(!resPtr.isNull())
            let res = unsafe { resPtr.read() }
            @Assert(!res.node.isNull())
            let tokens = TokenSerialization.GetTokensFromNativeBuffer(unsafe { res.node + 4 })
            let kinds = ArrayList<TokenKind>()
            for (t in tokens where t.kind != TokenKind.END) {
                kinds.add(t.kind)
            }
            @Expect(kinds.toArray(), [TokenKind.IDENTIFIER, TokenKind.GT, TokenKind.DOUBLE_ARROW,
                TokenKind.GT, TokenKind.DOUBLE_ARROW, TokenKind.IDENTIFIER])
            FreeCrtBytes(CPointer<Unit>(res.node))
            FreeCrtBytes(CPointer<Unit>(res.eMsg.getChars()))
            FreeCrtBytes(CPointer<Unit>(resPtr))
        }
    }
}
