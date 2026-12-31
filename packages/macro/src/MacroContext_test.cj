package cjcj::macro_pkg

import cjcj::parse.Parser
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class MacroContextTest {
    @TestCase
    func macroPositionsCheckWireBoundsBeforeNarrowing(): Unit {
        let writer = NodeWriter(MacroExpandExpr())
        let low = Int64(Int32.Min)
        let high = Int64(Int32.Max)
        let file = UInt64(UInt32.Max)
        let bytes = writer.FlatPosCreateHelper(Position(file, low, high))
        @Assert(bytes.size, 12)
        let value = MacroMsgFormat_Position(bytes.toArray(), 0)
        @Expect(value.file_id(), UInt32.Max)
        @Expect(value.line(), Int32.Min)
        @Expect(value.column(), Int32.Max)
        for (pos in [Position(file + 1, 0, 0), Position(1, low - 1, 0), Position(1, high + 1, 0),
            Position(1, 0, low - 1), Position(1, 0, high + 1)]) {
            @ExpectThrows[IllegalArgumentException](writer.FlatPosCreateHelper(pos))
            @ExpectThrows[IllegalArgumentException](positionBytes(pos))
            let tokens = ArrayList<Token>([Token(TokenKind.IDENTIFIER, "x", pos, pos)])
            @ExpectThrows[IllegalArgumentException](TokenSerialization.GetTokensBytes(tokens))
        }
    }

    @TestCase
    func collectAndReplaceMacroAtOptionalBase(): Unit {
        let host = WorkerTestHost()
        let parser = Parser("func f() { let y = @M()?.x }", host.GetDiag(), host.GetSourceManager())
        let file = parser.ParseTopLevel()
        @Assert(host.GetDiag().GetErrorCount(), 0u64)
        let collector = MacroCollector()
        MacroExpansion(host).CollectMacroCallsInDecls(file.decls, collector)
        @Assert(collector.macCalls.size, 1)
        let target = collector.macCalls[0].replaceLoc
        let parent = (target.exprParent.getOrThrow() as OptionalExpr).getOrThrow()
        let replacement = RefExpr()
        @Assert(AssignExprReplacement(target, replacement))
        @Expect(refEq(parent.baseExpr.getOrThrow(), replacement))
    }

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

    @TestCase
    func multiRawStringPicksSafeDelimiterCount(): Unit {
        var zeroDelim = Token(TokenKind.MULTILINE_RAW_STRING, "hello")
        zeroDelim.delimiterNum = 0u32
        @Expect(LineToString(ArrayList<Token>([zeroDelim])).trimAscii(), "#\"hello\"#")

        var embedsClose = Token(TokenKind.MULTILINE_RAW_STRING, "a\"#b")
        embedsClose.delimiterNum = 1u32
        @Expect(LineToString(ArrayList<Token>([embedsClose])).trimAscii(), "##\"a\"#b\"##")

        var singleQuote = Token(TokenKind.MULTILINE_RAW_STRING, "a'#b")
        singleQuote.delimiterNum = 1u32
        singleQuote.isSingleQuote = true
        @Expect(LineToString(ArrayList<Token>([singleQuote])).trimAscii(), "##\'a\'#b\'##")
    }

    @TestCase
    func quoteInterpolationClearsStateOnCloseBeforeFollowingMacroCall(): Unit {
        let host = WorkerTestHost()
        let eval = MacroEvaluation(host, MacroCollector(), true)
        let tokens = GetTokensFromString("($(x) @M())", host.GetDiag())
        let macExpr = MacroExpandExpr()
        let file = File()
        macExpr.curFile = Some(file)
        let macCall = MacroCall(macExpr)
        let startIdx = Box<Int64>(0)
        let curIdx = Box<Int64>(0)
        eval.ProcessTokensInQuoteExpr(tokens, startIdx, curIdx, macCall)
        // @M() appears AFTER $(x) closed, so it must remain quoted tokens with zero child macro calls.
        @Expect(macCall.children.size, 0)
    }
}
