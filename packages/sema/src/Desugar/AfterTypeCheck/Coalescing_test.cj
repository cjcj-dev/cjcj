package cjcj::sema.Desugar.AfterTypeCheck

import cjcj::ast.*
import cjcj::sema.TypeManager
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CoalescingTest {
    @TestCase
    func matchKeepsOperandModesSeparateFromJoinedMode(): Unit {
        let tm = TypeManager()
        let payload = tm.GetClassTy(ClassDecl(), [])
        let decl = EnumDecl()
        decl.identifier = SrcIdentifier("Option")
        decl.fullPackageName = "std.core"
        let some = FuncDecl()
        some.identifier = SrcIdentifier("Some")
        decl.constructors.add(some)
        let left = RefExpr()
        left.SetTy(tm.GetEnumTy(decl, typeArgs: [payload]))
        left.resolvedMode = ASTMode.FULL
        let right = RefExpr()
        right.SetTy(payload)
        right.resolvedMode = ASTMode.HALF
        let expr = BinaryExpr()
        expr.op = TokenKind.COALESCING
        expr.leftExpr = left
        expr.rightExpr = right
        expr.SetTy(payload)
        expr.resolvedMode = ASTMode.HALF

        DesugarForCoalescing(tm, expr)

        let result = (expr.desugarExpr.getOrThrow() as MatchExpr).getOrThrow()
        let valueCase = result.matchCases[0]
        let pattern = (valueCase.patterns[0] as EnumPattern).getOrThrow()
        let binding = (pattern.patterns[0] as VarPattern).getOrThrow()
        let body = valueCase.exprOrDecls.getOrThrow()
        let ctor = (pattern.constructor.getOrThrow().GetTy().getOrThrow() as FuncTy).getOrThrow()
        @Expect(ctor.ParamMode(0) == ASTMode.FULL && ctor.retMode == ASTMode.FULL)
        @Expect(pattern.resolvedMode == ASTMode.FULL)
        @Expect(binding.resolvedMode == ASTMode.FULL)
        @Expect(binding.varDecl.getOrThrow().resolvedMode == ASTMode.FULL)
        @Expect(body.body[0].resolvedMode == ASTMode.FULL)
        @Expect(body.resolvedMode == ASTMode.FULL && valueCase.resolvedMode == ASTMode.FULL)
        @Expect(result.matchCases[1].exprOrDecls.getOrThrow().resolvedMode == ASTMode.HALF)
        @Expect(result.matchCases[1].resolvedMode == ASTMode.HALF)
        @Expect(result.resolvedMode == ASTMode.HALF)
    }
}
