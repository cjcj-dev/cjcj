package cjcj::parse

import cjcj::ast.ASTMode
import std.unittest.*
import std.unittest.testmacro.*

@When[env != "ohos"]
@Test
class BackportLocalParse1129Test {
    @TestCase
    func acceptsCommentAndLineBreakBeforeAnAdjacentModePair(): Unit {
        let options = GlobalOptions()
        options.enableLocalMode = true
        let parser = Parser("Int64 @/* trivia */\nlocal!=", DiagnosticEngine(), SourceManager())
        parser.SetCompileOptions(options)
        @Expect(parser.ParseType().modal.getOrThrow().local, ASTMode.FULL)
    }

    @TestCase
    func parsesNestedFuncModeSpecifiersAndRejectsInvalidPlacements(): Unit {
        let options = GlobalOptions()
        options.enableLocalMode = true
        options.experimentalMode = true

        let okDiag = DiagnosticEngine()
        let okParser = Parser("func outer() {\n    @ local? func inner(): Unit {}\n    @ ~local func plain(): Unit {}\n}\n", okDiag, SourceManager())
        okParser.SetCompileOptions(options)
        let outer = (okParser.ParseDecl(ScopeKind.TOPLEVEL) as FuncDecl).getOrThrow()
        @Expect(okDiag.GetErrorCount(), 0u64)
        let stmts = outer.funcBody.getOrThrow().body.getOrThrow().body
        let inner = (stmts[0] as FuncDecl).getOrThrow()
        let plain = (stmts[1] as FuncDecl).getOrThrow()
        @Expect(inner.modal.getOrThrow().local, ASTMode.HALF)
        @Expect(plain.modal.getOrThrow().local, ASTMode.NOT)

        let badFullDiag = DiagnosticEngine()
        let badFullParser = Parser("func outer() { @ local! func bad(): Unit {} }", badFullDiag, SourceManager())
        badFullParser.SetCompileOptions(options)
        let _ = badFullParser.ParseDecl(ScopeKind.TOPLEVEL)
        @Expect(badFullDiag.GetErrorCount() > 0u64, true)

        let badTopDiag = DiagnosticEngine()
        let badTopParser = Parser("@ local? func badTop(): Unit {}", badTopDiag, SourceManager())
        badTopParser.SetCompileOptions(options)
        let _ = badTopParser.ParseDecl(ScopeKind.TOPLEVEL)
        @Expect(badTopDiag.GetErrorCount() > 0u64, true)
    }
}
