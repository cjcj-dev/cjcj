package cjcj::macro_pkg

import cjcj::basic.GetLineTerminator
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@When[env != "ohos"]
@Test
class BackportModalMacro1129Test {
    @TestCase
    func generatedModalPairRetainsAdjacency(): Unit {
        let tokens = ArrayList<Token>([Token(TokenKind.AT, "@"), Token(TokenKind.NL, "\n"),
            Token(TokenKind.BITNOT, "~"), Token(TokenKind.IDENTIFIER, "local")])
        @Expect(LineToString(tokens).contains("~local"), true)
    }

    @TestCase
    func formatterAndTokenPairSpacingKeepModalAdjacency(): Unit {
        let at = Token(TokenKind.AT, "@")
        let nl = Token(TokenKind.NL, "\n")
        let bitNot = Token(TokenKind.BITNOT, "~")
        let local = Token(TokenKind.IDENTIFIER, "local")
        let notEq = Token(TokenKind.NOTEQ, "!=")
        let lineBreak = GetLineTerminator()

        let maybe = ArrayList<Token>([at, nl, bitNot, local])
        let mustWithAssign = ArrayList<Token>([at, nl, local, notEq])
        @Expect(MacroFormatter(maybe).Produce(), "@" + lineBreak + "~local")
        @Expect(MacroFormatter(mustWithAssign).Produce(), "@" + lineBreak + "local!=")
        @Expect(CheckAddSpace(bitNot, local), false)
        @Expect(CheckAddSpace(local, notEq), false)
        @Expect(CheckAddSpace(Token(TokenKind.IDENTIFIER, "value"), notEq), true)
    }

    @TestCase
    func sourceAndGeneratedPositionsHaveDifferentTrust(): Unit {
        let pos = Position(1, 4, 5)
        let gap = ArrayList<Token>([Token(TokenKind.AT, "@"), Token(TokenKind.NL, "\n"),
            Token(TokenKind.IDENTIFIER, "local", pos, pos + 5), Token(TokenKind.NOT, "!", pos + 6, pos + 7)])
        @Expect(isModalAfterAt(gap, 0, true), false)
        @Expect(isModalAfterAt(gap, 0, false), true)
    }

    @TestCase
    func macroNamedLocalRemainsAMacroCall(): Unit {
        let tokens = ArrayList<Token>([Token(TokenKind.AT, "@"), Token(TokenKind.IDENTIFIER, "local"),
            Token(TokenKind.LPAREN, "("), Token(TokenKind.RPAREN, ")")])
        @Expect(isModalAfterAt(tokens, 0, false), false)
        @Expect(LineToString(tokens), "@local()")
    }
}
