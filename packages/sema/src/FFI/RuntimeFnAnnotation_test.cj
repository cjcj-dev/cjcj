package cjcj::sema.FFI

import cjcj::ast.*
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, SourceManager}
import cjcj::parse.Parser
import std.unittest.*
import std.unittest.testmacro.*

private func CheckRuntimeFn(source: String): DiagnosticEngine {
    let diag = DiagnosticEngine()
    let sources = SourceManager()
    diag.SetSourceManager(sources)
    let file = Parser(source, diag, sources).ParseTopLevel()
    @Assert(diag.GetErrorCount(), 0u64)
    for (decl in file.decls) { PreCheckAnnoForCFFI(decl, diag) }
    return diag
}

private func ExpectRejected(source: String, kind: DiagKindRefactor, text: String): Unit {
    let diag = CheckRuntimeFn(source)
    @Expect(diag.GetErrorCount(), 1u64)
    let reports = diag.GetCategoryDiagnostic(DiagCategory.SEMA)
    @Assert(reports.size, 1)
    @Expect(reports[0].rKind == kind, true)
    @Expect(reports[0].errorMessage.contains(text))
}

@Test
class RuntimeFnAnnotationTest {
    @TestCase
    func managedFunctionIsAccepted(): Unit {
        let diag = CheckRuntimeFn("@RuntimeFn @NoHeapAlloc @NoStackGrow func leaf(x: Int64): Int64 { x }")
        @Expect(diag.GetErrorCount(), 0u64)
    }

    // These forms need a native stub, so they cannot use the Cangjie convention.
    @TestCase
    func nativeFunctionsAreRejected(): Unit {
        ExpectRejected("@RuntimeFn foreign func native(): Int32",
            DiagKindRefactor.sema_illegal_use_of_annotation, "foreign function")
        ExpectRejected("@RuntimeFn @C func native(): Int32 { 1 }",
            DiagKindRefactor.sema_illegal_use_of_annotation, "@C function")
    }

    @TestCase
    func otherDeclarationsAndArgumentsAreRejected(): Unit {
        ExpectRejected("@RuntimeFn class Holder {}", DiagKindRefactor.sema_illegal_use_of_annotation, "class")
        ExpectRejected("@RuntimeFn[1] func leaf(): Unit {}", DiagKindRefactor.sema_annotation_error_arg_num, "@RuntimeFn")
    }
}
