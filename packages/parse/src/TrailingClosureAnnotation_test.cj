package cjcj::parse

import cjcj::ast.{Attribute, TrailingClosureExpr}
import cjcj::basic.{DiagCategory, DiagKindRefactor}
import std.unittest.*
import std.unittest.testmacro.*

// Upstream !2615.
@Test
class TrailingClosureAnnotationTest {
    private func ParseClosure(source: String, diag: DiagnosticEngine): TrailingClosureExpr {
        let parser = Parser(source, diag, SourceManager())
        return (parser.ParseExpr() as TrailingClosureExpr).getOrThrow()
    }

    @TestCase
    func supportedAnnotationIsApplied(): Unit {
        for ((annotation, attribute) in [("OverflowWrapping", Attribute.NUMERIC_OVERFLOW),
            ("EnsurePreparedToMock", Attribute.MOCK_SUPPORTED)]) {
            let diag = DiagnosticEngine()
            let lambda = ParseClosure("f() @${annotation} { => 1 }", diag).lambda.getOrThrow()
            @Expect(diag.GetErrorCount(), 0u64)
            @Expect(lambda.TestAttr(attribute))
        }
    }

    @TestCase
    func unsupportedAnnotationIsRejected(): Unit {
        let diag = DiagnosticEngine()
        let _ = ParseClosure("f() @Deprecated { => 1 }", diag)
        @Expect(diag.GetErrorCount(), 1u64)
        for (diagnostic in diag.GetCategoryDiagnostic(DiagCategory.PARSE)) {
            @Expect(diagnostic.rKind == DiagKindRefactor.parse_expected_decl)
        }
    }
}
