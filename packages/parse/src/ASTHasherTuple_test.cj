package cjcj::parse

import cjcj::ast.{ASTModalInfo, ASTMode}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ASTHasherTupleTest {
    @TestCase
    func exportedBodyIgnoresMemberPositionsButTracksMemberNames(): Unit {
        let hash = { source: String =>
            let diag = DiagnosticEngine()
            let file = Parser("package demo\n" + source, diag, SourceManager()).ParseTopLevel()
            @Assert(diag.GetErrorCount(), 0u64)
            ASTHasher.BodyHash(file.decls[0])
        }
        let source = "public func f<T>(x: T) { x.method() }"
        @Expect(hash(source), hash("\n\n" + source))
        @Expect(hash(source) != hash(source.replace("method", "other")))
    }

    @TestCase
    func hashesQuoteTokenContents(): Unit {
        func quoteHash(name: String): UInt64 {
            let quoted = QuoteExpr()
            quoted.exprs.add(TokenPart([Token(TokenKind.IDENTIFIER, name)]))
            let decl = VarDecl()
            decl.initializer = quoted
            ASTHasher.BodyHash(decl)
        }
        @Expect(quoteHash("a") != quoteHash("b"))
    }

    @TestCase
    func hashesBothCommandPatternAndHandlerBody(): Unit {
        let decl = VarDecl()
        let attempt = TryExpr()
        decl.initializer = attempt
        let handler = Handler()
        let command = CommandTypePattern()
        command.pattern = WildcardPattern()
        command.types.add(RefType("Read"))
        handler.commandPattern = command
        let block = Block()
        handler.block = block
        attempt.handlers.add(handler)
        let before = ASTHasher.BodyHash(decl)
        command.types[0] = RefType("Send")
        let changed = ASTHasher.BodyHash(decl)
        @Expect(before != changed)
        block.body.add(WildcardExpr())
        @Expect(changed != ASTHasher.BodyHash(decl))
    }

    @TestCase
    func hashesReceiverModeInNestedAndExportedFunctions(): Unit {
        let params = FuncParamList()
        let body = FuncBody()
        body.paramLists.add(params)
        let fn = FuncDecl()
        fn.funcBody = body
        let nested = LambdaExpr()
        nested.funcBody = body
        let decl = VarDecl()
        decl.initializer = nested
        let pos = Position(1, 1, 1)
        params.receiverModal = ASTModalInfo(ASTMode.NOT, pos, pos, pos)
        let signature = ASTHasher.ExportedSignatureHash(fn, 0u64)
        let before = ASTHasher.BodyHash(decl)
        params.receiverModal = ASTModalInfo(ASTMode.FULL, pos, pos, pos)
        @Expect(signature != ASTHasher.ExportedSignatureHash(fn, 0u64))
        @Expect(before != ASTHasher.BodyHash(decl))
    }

    @TestCase
    func nestedTuplesWithSameLeavesHaveDistinctBodyHashes(): Unit {
        let diag1 = DiagnosticEngine()
        let sm1 = SourceManager()
        let file1 = Parser(
            "package demo\npublic func f(): Int64 { pick(((1, 2), 3 )) }\n",
            diag1, sm1
        ).ParseTopLevel()
        @Assert(diag1.GetErrorCount(), 0u64)

        let diag2 = DiagnosticEngine()
        let sm2 = SourceManager()
        let file2 = Parser(
            "package demo\npublic func f(): Int64 { pick(( 1,(2 , 3))) }\n",
            diag2, sm2
        ).ParseTopLevel()
        @Assert(diag2.GetErrorCount(), 0u64)

        let fn1 = file1.decls[0]
        let fn2 = file2.decls[0]
        @Expect(ASTHasher.BodyHash(fn1) != ASTHasher.BodyHash(fn2), true)
    }
}
