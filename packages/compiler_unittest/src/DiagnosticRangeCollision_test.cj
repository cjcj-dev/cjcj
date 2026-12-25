package cjcj::compiler_unittest

import cjcj::basic.{DiagCategory, DiagKindRefactor}
import cjcj::frontend.CompileStage
import std.unittest.*
import std.unittest.testmacro.*

// The handler keeps one diagnostic per range and severity. Independent errors on
// the same node must therefore not share a range, or the later one is lost.
private func CountSemaKind(code: String, kind: DiagKindRefactor): Int64 {
    let result = CompileSource(code, stage: CompileStage.SEMA)
    @Assert(!result.ok)
    let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
    var count = 0
    for (diagnostic in diag.GetCategoryDiagnostic(DiagCategory.SEMA)) {
        if (diagnostic.rKind == kind) { count++ }
    }
    return count
}

@Test
class DiagnosticRangeCollisionTest {
    @TestCase
    func staticExtendReportsBothSuperErrors(): Unit {
        let code = """
            package super_range
            open class Base { public func f(): Unit {} }
            class Derived <: Base {}
            extend Derived { public static func g(): Unit { super.f() } }
            """
        @Expect(CountSemaKind(code, DiagKindRefactor.sema_static_members_cannot_call_members), 1)
        @Expect(CountSemaKind(code, DiagKindRefactor.sema_extend_use_super), 1)
    }

    @TestCase
    func staticSuperOutsideClassReportsOnlyStaticError(): Unit {
        let code = """
            package super_outside_class
            interface I { static func f(): Unit { super.g() } }
            struct S { static func f(): Unit { super.g() } }
            """
        @Expect(CountSemaKind(code, DiagKindRefactor.sema_static_members_cannot_call_members), 2)
        @Expect(CountSemaKind(code, DiagKindRefactor.sema_use_super_in_interface), 0)
        @Expect(CountSemaKind(code, DiagKindRefactor.sema_super_use_error_inside_non_class), 0)
    }

    @TestCase
    func redefPropertyReportsSetterAndMissingBase(): Unit {
        let code = """
            package redef_range
            enum E {
                | A
                public static redef prop value: Int64 {
                    get() { 1 }
                    set(v) {}
                }
            }
            """
        @Expect(CountSemaKind(code, DiagKindRefactor.sema_immutable_property_with_setter), 1)
        @Expect(CountSemaKind(code, DiagKindRefactor.sema_missing_redefined_func), 1)
    }
}
