package cjcj::sema.LegalityOfUsage

import cjcj::ast.*
import cjcj::basic.DiagnosticEngine
import std.unittest.*
import std.unittest.testmacro.*

@Test
func initializationSnapshotRejectsIndicesOutsideItsDomain(): Unit {
    let state = InitFlowState(true, definite: [true, false])
    @Expect(!state.IsDefinite(-1))
    @Expect(state.IsDefinite(0))
    @Expect(!state.IsDefinite(1))
    @Expect(!state.IsDefinite(2))
}

@Test
func readingAnotherInstanceDoesNotRequireCurrentFieldInitialization(): Unit {
    let ctx = ASTContext(Package())
    let owner = StructDecl()
    let gate = Symbol("S", node: owner)
    gate.scopeName = "a_a"
    ctx.invertedIndex.Index(gate)
    let field = VarDecl()
    field.outerDecl = owner
    field.scopeName = "a0a"
    let other = VarDecl()
    other.EnableAttr(Attribute.INITIALIZED)
    let read = CreateMemberAccess(CreateRefExpr(other), field)
    read.scopeName = field.scopeName
    let diag = DiagnosticEngine()
    CheckInitialization(ctx, diag, read)
    @Expect(diag.GetErrorCount(), 0u64)
    @Expect(!field.TestAttr(Attribute.INITIALIZED))
}
