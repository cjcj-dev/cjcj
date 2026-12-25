package cjcj::parse

import cjcj::ast.AnnotationKind as AstAnnotationKind
import std.unittest.*
import std.unittest.testmacro.*

@Test
class RuntimeFnAnnotationTest {
    @TestCase
    func annotationNameRoundTrips(): Unit {
        @Expect(NameToAnnotationKind("RuntimeFn") == AstAnnotationKind.RUNTIME_FN, true)
        @Expect(AnnotationKindToString(AstAnnotationKind.RUNTIME_FN), "RuntimeFn")
    }

    @TestCase
    func runtimeFunctionKeepsAllThreeAnnotations(): Unit {
        let diag = DiagnosticEngine()
        let source = "@RuntimeFn @NoHeapAlloc @NoStackGrow func leaf(x: Int64): Int64 { x }"
        let file = Parser(source, diag, SourceManager()).ParseTopLevel()
        @Assert(diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 1)
        let decl = file.decls[0]
        @Expect(decl.HasAnno(AstAnnotationKind.RUNTIME_FN), true)
        @Expect(decl.HasAnno(AstAnnotationKind.NO_HEAP_ALLOC), true)
        @Expect(decl.HasAnno(AstAnnotationKind.NO_STACK_GROW), true)
        @Expect(decl.TestAttr(Attribute.FOREIGN), false)
    }
}
