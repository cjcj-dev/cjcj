package cjcj::parse

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{AnnotationKind as AstAnnotationKind, EnumDecl}
import cjcj::basic.{CompilerDiagnosticHandler, DiagCategory, DiagKindRefactor, DiagnosticEngine, SourceManager}

@Test
public class EnumConstructorAnnotationTest {
    private func parseEnum(code: String): (EnumDecl, DiagnosticEngine) {
        let sm = SourceManager()
        let diag = DiagnosticEngine()
        diag.SetSourceManager(sm)
        let handler = CompilerDiagnosticHandler(diag, noColor: true)
        handler.SetOutToStringStream()
        diag.RegisterHandler(handler)
        let parser = Parser(code, diag, sm)
        parser.enableCustomAnno = true
        let file = parser.ParseTopLevel()
        @Assert(file.decls.size, 1)
        return ((file.decls[0] as EnumDecl).getOrThrow(), diag)
    }

    @TestCase
    public func customAnnotationAllowedOnEnumConstructors(): Unit {
        let source = """
public enum B {
    | @!Hide
    AA
    | @!Hide[isChecked: true]
    BB(Int64)
}
"""
        let (enumDecl, diag) = parseEnum(source)
        @Expect(diag.GetErrorCount(), 0u64)
        @Assert(enumDecl.constructors.size, 2)
        @Assert(enumDecl.constructors[0].annotations.size, 1)
        @Expect(enumDecl.constructors[0].annotations[0].kind == AstAnnotationKind.CUSTOM, true)
        @Assert(enumDecl.constructors[1].annotations.size, 1)
        @Expect(enumDecl.constructors[1].annotations[0].kind == AstAnnotationKind.CUSTOM, true)
    }

    @TestCase
    public func invalidBuiltinAnnotationRejectedOnEnumConstructor(): Unit {
        let source = """
public enum B {
    | @C
    AA
}
"""
        let (_, diag) = parseEnum(source)
        let parseDiags = diag.GetCategoryDiagnostic(DiagCategory.PARSE)
        var sawUnexpected = false
        for (d in parseDiags) {
            if (d.rKind == DiagKindRefactor.parse_unexpected_anno_on) {
                sawUnexpected = true
            }
        }
        @Expect(sawUnexpected, true)
    }
}
