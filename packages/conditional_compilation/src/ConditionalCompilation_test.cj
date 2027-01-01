package cjcj::conditional_compilation

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import std.unittest.*
import std.unittest.testmacro.*

private func whenAnnotation(expr: Expr): Annotation {
    let anno = Annotation()
    anno.kind = AstAnnotationKind.WHEN
    anno.condExpr = expr
    return anno
}

private func comparison(name: String, value: String): BinaryExpr {
    let expr = BinaryExpr()
    expr.op = TokenKind.EQUAL
    expr.leftExpr = RefExpr(SrcIdentifier(name))
    expr.rightExpr = LitConstExpr(LitConstKind.STRING, value)
    return expr
}

private func disjunction(left: String, right: String): FuncDecl {
    let expr = BinaryExpr()
    expr.op = TokenKind.OR
    expr.leftExpr = comparison("x", left)
    expr.rightExpr = comparison("y", right)
    let decl = FuncDecl()
    decl.annotations.add(whenAnnotation(expr))
    return decl
}

@Test
class ConditionalCompilationTest {
    @TestCase
    func invalidLogicalOperandsAreBothDiagnosed(): Unit {
        let config = ConditionalCompilationConfig()
        config.diag.SetIsEmitter(false)
        let expr = BinaryExpr()
        expr.op = TokenKind.AND
        let left = UnaryExpr()
        let right = BinaryExpr()
        left.begin = Position(1, 1, 1)
        right.begin = Position(1, 2, 1)
        expr.leftExpr = left
        expr.rightExpr = right
        let decl = FuncDecl()
        decl.annotations.add(whenAnnotation(expr))
        let file = File()
        file.decls.add(decl)
        ConditionalCompilation(config).HandleFileConditionalCompilation(file)
        @Expect(config.diag.GetErrorCount(), 2u64)
        @Expect(file.decls.isEmpty())
    }

    @TestCase
    func embeddedNulCannotShiftTheBoundaryBetweenSubexpressions(): Unit {
        let config = ConditionalCompilationConfig()
        config.passedCondition.add("x", "a")
        config.passedCondition.add("y", "d")
        // Reproduce the old separator and the prefix of the right comparison (y == ...).
        let nul = String.fromUtf8([0u8])
        let prefix = nul + ASTKindIndex(ASTKind.BINARY_EXPR).toString() + nul +
            TokenKindIndex(TokenKind.EQUAL).toString() + nul + ASTKindIndex(ASTKind.REF_EXPR).toString() +
            nul + "y" + nul + ASTKindIndex(ASTKind.LIT_CONST_EXPR).toString() + nul +
            LitConstKindIndex(LitConstKind.STRING).toString() + nul + "0" + nul
        let file = File()
        let first = disjunction("a", "b" + prefix + "c")
        file.decls.add(first)
        file.decls.add(disjunction("a" + prefix + "b", "c"))
        ConditionalCompilation(config).HandleFileConditionalCompilation(file)
        @Expect(config.diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 1)
        @Expect(refEq(file.decls[0], first))
    }

    @TestCase
    func judgeKeySeparatesNameAndValueContainingNul(): Unit {
        let nul = String.fromUtf8([0u8])
        let separator = nul + String.fromUtf8([UInt8(TokenKindIndex(TokenKind.EQUAL))]) + nul
        @Expect(MakeJudgeConditionCacheKey("x", TokenKind.EQUAL, "y" + separator + "z") !=
            MakeJudgeConditionCacheKey("x" + separator + "y", TokenKind.EQUAL, "z"))
    }

    @TestCase
    func repeatedWhenIsInvalidForDeclImportAndMacro(): Unit {
        let config = ConditionalCompilationConfig()
        config.diag.SetIsEmitter(false)
        config.test = true
        let file = File()
        let decl = FuncDecl()
        let spec = ImportSpec()
        let expansion = MacroExpandExpr()
        for ((line, annotations) in [decl.annotations, spec.annotations, expansion.annotations].enumerate()) {
            let first = whenAnnotation(RefExpr(SrcIdentifier("debug")))
            first.begin = Position(1, line * 2 + 1, 1)
            let second = whenAnnotation(RefExpr(SrcIdentifier("test")))
            second.begin = Position(1, line * 2 + 2, 1)
            annotations.add(first)
            annotations.add(second)
        }
        file.decls.add(decl)
        file.imports.add(spec)
        let block = Block()
        block.body.add(expansion)
        let body = FuncBody()
        body.body = block
        let host = FuncDecl()
        host.funcBody = body
        host.annotations.add(whenAnnotation(RefExpr(SrcIdentifier("test"))))
        let other = Annotation()
        host.annotations.add(other)
        file.decls.add(host)
        ConditionalCompilation(config).HandleFileConditionalCompilation(file)
        @Expect(config.diag.GetErrorCount(), 3u64)
        @Expect(file.decls.size, 1)
        @Expect(file.imports.isEmpty())
        @Expect(block.body.isEmpty())
        @Assert(host.annotations.size, 1)
        @Expect(refEq(host.annotations[0], other))
    }

    @TestCase
    func alreadyDiagnosedDuplicateIsRejectedWithoutAnotherError(): Unit {
        let config = ConditionalCompilationConfig()
        config.test = true
        let file = File()
        let decl = FuncDecl()
        decl.annotations.add(whenAnnotation(RefExpr(SrcIdentifier("test"))))
        let duplicate = whenAnnotation(RefExpr(SrcIdentifier("test")))
        duplicate.isBroken = true
        decl.annotations.add(duplicate)
        file.decls.add(decl)
        ConditionalCompilation(config).HandleFileConditionalCompilation(file)
        @Expect(file.decls.isEmpty())
        @Expect(decl.annotations.isEmpty())
        @Expect(config.diag.GetErrorCount(), 0u64)
    }
}
