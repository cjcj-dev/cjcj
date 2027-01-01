package cjcj::macro_pkg

import cjcj::parse.Parser
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class MacroContextTest {
    @TestCase
    func missingWorkerFieldsDoNotReuseEarlierItems(): Unit {
        let items = ArrayList<ItemInfo>([ItemInfo("old", 1i64)])
        MacroEvalMsgSerializer.DeSerializeItemsFromResult(items, ArrayList<UInt8>())
        @Expect(items.isEmpty())
        let bytes = ArrayList<UInt8>("ITEMS|absent;none,0,x;missing,2,;ok,2,7\n".toArray())
        MacroEvalMsgSerializer.DeSerializeItemsFromResult(items, bytes)
        @Assert(items.size, 1)
        @Expect(items[0].key, "ok")
        @Expect(items[0].iValue, 7)
    }

    private func candidate(arity: Int64, marked!: Bool = true): FuncDecl {
        let fd = FuncDecl()
        fd.identifier = SrcIdentifier("Expand")
        if (marked) { fd.EnableAttr(Attribute.MACRO_FUNC) }
        let pkg = Package("macros")
        pkg.isMacroPackage = true
        let file = File()
        file.curPackage = pkg
        fd.curFile = file
        let body = FuncBody()
        let params = FuncParamList()
        for (_ in 0..arity) { params.params.add(FuncParam()) }
        body.paramLists.add(params)
        fd.funcBody = body
        return fd
    }

    @TestCase
    func lengthDelimitedSpellingsPreserveEmbeddedZeroBytes(): Unit {
        let value = String.fromUtf8([b'a', 0u8, b'b'])
        let p = Position(1, 1, 1)
        let tokens = ArrayList<Token>([Token(TokenKind.STRING_LITERAL, value, p, p + 5)])
        let bytes = TokenSerialization.GetTokensBytes(tokens)
        let decoded = TokenSerialization.GetTokensFromBytes(bytes)[0]
        @Expect(decoded.Value(), value)
        @Expect(decoded.End(), p + 5)
        let ptr = TokenSerialization.GetTokensBytesWithHead(tokens)
        @Assert(!ptr.isNull())
        try {
            let native = TokenSerialization.GetTokensFromNativeBuffer(unsafe { ptr + 4 })[0]
            @Expect(native.Value(), value)
            @Expect(native.End(), p + 5)
        } finally {
            FreeCrtBytes(CPointer<Unit>(ptr))
        }
    }

    @TestCase
    func textWorkerPreservesMultilineAndIndependentTokenEnds(): Unit {
        let call = WorkerTestHost().Call("")
        let tokens = call.RequireInvocation().newTokens
        tokens.add(Token(TokenKind.MULTILINE_RAW_STRING, "a\nb", Position(1, 4, 5), Position(1, 5, 4)))
        tokens.add(Token(TokenKind.IDENTIFIER, "x", Position(1, 6, 3), Position(2, 7, 8)))
        let bytes = ArrayList<UInt8>()
        @Assert(MacroEvalMsgSerializer().SerializeMacroCallResultMsg(call, bytes))
        let truncated = TokenSerialization.GetMessageTokenBytes(tokens)
        truncated.remove(at: truncated.size - 1)
        @ExpectThrows[IllegalArgumentException](TokenSerialization.GetTokensFromBytes(truncated))
        let decoded = ArrayList<Token>()
        MacroEvalMsgSerializer.DeSerializeTksFromResult(decoded, bytes)
        @Assert(decoded.size, tokens.size)
        for (i in 0..tokens.size) {
            @Expect(decoded[i].Begin().CompareFileLineCol(tokens[i].Begin()), 0)
            @Expect(decoded[i].End().CompareFileLineCol(tokens[i].End()), 0)
        }
    }

    @TestCase
    func unfinishedQuoteRejectsExpansion(): Unit {
        let host = WorkerTestHost()
        let call = host.Call("")
        let tokens = call.RequireInvocation().newTokens
        tokens.add(Token(TokenKind.QUOTE, "quote", host.pos, host.pos + 5))
        tokens.add(Token(TokenKind.LPAREN, "(", host.pos + 5, host.pos + 6))
        MacroEvaluation(host, MacroCollector(), true).CreateMacroCallTree(call, reEval: true)
        @Expect(call.status == MacroEvalStatus.REEVALFAILED)
    }

    @TestCase
    func plainCallSkipsOrdinaryFunctionsInMacroPackages(): Unit {
        let call = WorkerTestHost().Call("")
        call.RequireInvocation().hasParenthesis = false
        let helper = candidate(1, marked: false)
        @Expect(!GetValidFuncDecl(call, ArrayList<Decl>([helper])))
        @Expect(call.GetDefinition().isNone())
        let valid = candidate(1)
        @Expect(GetValidFuncDecl(call, ArrayList<Decl>([helper, valid])))
        @Expect(refEq(call.GetDefinition().getOrThrow(), valid))
    }

    @TestCase
    func incompleteMacroSignaturesFailResolution(): Unit {
        let missing = candidate(1)
        missing.funcBody = None
        let empty = candidate(1)
        empty.funcBody.getOrThrow().paramLists.clear()
        for (decls in [ArrayList<Decl>([missing]), ArrayList<Decl>([candidate(2), missing]),
            ArrayList<Decl>([empty])]) {
            let call = WorkerTestHost().Call("")
            @Expect(!GetValidFuncDecl(call, decls))
            @Expect(call.GetDefinition().isNone())
        }
    }

    @TestCase
    func macroResolutionRequiresOneMatchingArity(): Unit {
        for (attr in [true, false]) {
            let wrong = candidate(if (attr) { 1 } else { 2 })
            let valid = candidate(if (attr) { 2 } else { 1 })
            for (decls in [ArrayList<Decl>([wrong, candidate(3)]), ArrayList<Decl>([candidate(3), wrong]),
                ArrayList<Decl>([valid, valid])]) {
                let call = WorkerTestHost().Call("")
                call.RequireInvocation().hasAttr = attr
                @Expect(!GetValidFuncDecl(call, decls))
                @Expect(call.GetDefinition().isNone())
            }
            for (decls in [ArrayList<Decl>([wrong, valid]), ArrayList<Decl>([valid, wrong])]) {
                let call = WorkerTestHost().Call("")
                call.RequireInvocation().hasAttr = attr
                @Expect(GetValidFuncDecl(call, decls))
                @Expect(refEq(call.GetDefinition().getOrThrow(), valid))
            }
        }
    }

    @TestCase
    func rebasingUsesOnlyRelativeOffsets(): Unit {
        let p = Position(1, Int64.Max, Int64.Max, true)
        let start = Position(2, 3, 4)
        let shifted = shiftedPosition(p, start, p)
        @Expect(shifted.CompareFileLineCol(start), 0)
        @Expect(shifted.isCurFile)
    }

    @TestCase
    func rejectTruncatedTokenRecords(): Unit {
        let token = Token(TokenKind.MULTILINE_RAW_STRING, "abc", Position(1, 1, 1), Position(1, 1, 4))
        let bytes = TokenSerialization.GetTokensBytes(ArrayList<Token>([token]))
        @Expect(TokenSerialization.GetTokensFromBytes(bytes).size, 1)
        while (bytes.size > 1) {
            bytes.remove(at: bytes.size - 1)
            @ExpectThrows[IllegalArgumentException](TokenSerialization.GetTokensFromBytes(bytes))
        }
    }

    @TestCase
    func argumentOriginsSurviveExpansionAcrossWideLines(): Unit {
        let host = WorkerTestHost()
        // The two argument tokens start in column 4, exactly 2^16 lines apart.
        let source = "@M(a/*" + String.fromUtf8(Array<UInt8>(65536, repeat: b'\n')) + "*/ b)"
        let parser = Parser(source, host.diag, host.sm)
        let node = (parser.ParseExpr() as MacroExpandExpr).getOrThrow()
        let args = node.invocation.args
        @Assert(args.size, 2)
        @Assert(args[1].Begin().line - args[0].Begin().line, 65536)
        let tokens = node.invocation.newTokens
        tokens.add(args[0])
        tokens.add(args[1])
        RefreshNewTokensPos(node, host.sm, host)
        for (i in 0..2) {
            @Expect(node.GetMacroCallNewPos(args[i].Begin()).column, tokens[i].Begin().column)
        }
    }

    @TestCase
    func expandedOriginsRemainDistinctAcrossWideColumns(): Unit {
        let host = WorkerTestHost()
        let node = MacroExpandExpr()
        node.begin = host.pos
        let first = Position(2, 2, 1)
        let second = Position(2, 3, 65537)
        let tokens = node.invocation.newTokens
        tokens.add(Token(TokenKind.IDENTIFIER, "x", first, first + 1))
        tokens.add(Token(TokenKind.IDENTIFIER, "y", second, second + 1))
        RefreshNewTokensPos(node, host.sm, host)
        @Expect(node.invocation.origin2newPosMap.size, 3)
    }

    @TestCase
    func debugPositionsDistinguishAdjacentTokensFromDifferentFiles(): Unit {
        let host = WorkerTestHost()
        host.options.displayLineInfo = true
        let node = MacroExpandExpr()
        node.begin = host.pos
        let first = Position(2, 7, 3)
        let second = Position(3, 7, 4)
        let tokens = node.invocation.newTokens
        tokens.add(Token(TokenKind.IDENTIFIER, "x", first, first + 1))
        tokens.add(Token(TokenKind.IDENTIFIER, "y", second, second + 1))
        RefreshNewTokensPos(node, host.sm, host)
        @Expect(node.GetDebugPos(tokens[1].Begin()).CompareFileLineCol(second), 0)
    }

    @TestCase
    func currentFileMacroPositionsPreserveWideLines(): Unit {
        let host = WorkerTestHost()
        let source = "a" + String.fromUtf8(Array<UInt8>(65536, repeat: b'\n')) + "b"
        let fileID = host.sm.AddSource("long.cj", source)
        let node = MacroExpandExpr()
        node.begin = Position(fileID, 1, 1)
        let file = File()
        file.macroCallPosBase = Position(42, 5, 1)
        node.curFile = file
        let info = node.invocation.macroCallDiagInfo
        info.macroCallBegin = node.begin
        let last = Position(fileID, 65537, 1)
        node.invocation.newTokensStr = "a b"
        node.invocation.newTokens.add(Token(TokenKind.IDENTIFIER, "a", node.begin, node.begin + 1))
        node.invocation.newTokens.add(Token(TokenKind.IDENTIFIER, "b", last, last + 1))
        RefreshTokensPosMap(node, host.sm, host)
        @Assert(info.isCurFile)
        @Expect(info.MapPos(node.begin).column, 1)
        @Expect(info.MapPos(last).column, 3)
        @Expect(info.MapPos(last + 1, isLowerBound: true).column, 4)
    }

    @TestCase
    func escapesAreLocalToTheirSourceFile(): Unit {
        let at = Position(2, 7, 4)
        let tokens = ArrayList<Token>([Token(TokenKind.AT, "@", at, at + 1), Token(TokenKind.IDENTIFIER, "M")])
        let escapes = ArrayList<Position>([Position(1, 7, 4)])
        @Expect(hasMacroCallToEval("app", tokens, 0, escapes, false, false, false))
        escapes.add(at)
        @Expect(!hasMacroCallToEval("app", tokens, 0, escapes, false, false, false))
    }

    @TestCase
    func syntheticArgumentsAdvanceAfterEachToken(): Unit {
        let tokens = ArrayList<Token>([Token(TokenKind.IDENTIFIER, "xx"), Token(TokenKind.IDENTIFIER, "yy")])
        let copy = refreshTokensPosForMacroArgCheck(tokens, Position(1, 1, 10), SourceManager())
        @Expect(copy[1].Begin().column, copy[0].End().column + 1)
    }

    @TestCase
    func argumentAfterMultilineCommentStartsOnItsEndLine(): Unit {
        let end = Position(1, 2, 3)
        let tokens = ArrayList<Token>([Token(TokenKind.COMMENT, "/*\n*/", Position(1, 1, 1), end),
            Token(TokenKind.IDENTIFIER, "next")])
        let copy = refreshTokensPosForMacroArgCheck(tokens, Position(1, 1, 1), SourceManager())
        @Expect(copy[1].Begin().line, end.line)
        @Expect(copy[1].Begin().column, end.column + 1)
    }

    @TestCase
    func rawStringDelimiterMustFitWireField(): Unit {
        var token = Token(TokenKind.MULTILINE_RAW_STRING, "x")
        token.delimiterNum = 65536u32
        @ExpectThrows[IllegalArgumentException](TokenSerialization.GetTokensBytes(ArrayList<Token>([token])))
    }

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
