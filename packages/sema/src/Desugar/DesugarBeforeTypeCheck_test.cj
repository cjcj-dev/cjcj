package cjcj::sema.Desugar

import cjcj::ast.{TryExpr, VisitAction, Walker}
import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::parse.Parser
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DesugarBeforeTypeCheckTest {
    // Bridge code gives every node it creates one position. The value of the try block is the
    // value of the function, so only what the finally block ends with may be discarded.
    @TestCase
    func tryBlockSharingThePositionOfItsFinallyBlockKeepsItsValue(): Unit {
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        let file = Parser("func f(): Int64 { try { try { g() } finally { h() } } finally { try { h() } finally { h() } } }",
            diag, sm).ParseTopLevel()
        @Assert(diag.GetErrorCount(), 0u64)
        let tries = ArrayList<TryExpr>()
        Walker(file, visitPre: { n =>
            if (let Some(t) <- (n as TryExpr)) { tries.add(t) }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Assert(tries.size, 3)
        let body = tries[0].tryBlock.getOrThrow()
        let cleanup = tries[0].finallyBlock.getOrThrow()
        cleanup.begin = body.begin
        cleanup.end = body.end
        DesugarBeforeTypeCheck(file)
        @Expect(tries[1].tryBlock.getOrThrow().body.size, 1)
        @Expect(tries[2].tryBlock.getOrThrow().body.size, 2)
    }
}
