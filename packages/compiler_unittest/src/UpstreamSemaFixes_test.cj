package cjcj::compiler_unittest

import cjcj::basic.{DiagCategory, DiagKindRefactor, GetDiagnoseCategory}
import cjcj::frontend.CompileStage
import std.unittest.*
import std.unittest.testmacro.*

private func CompileSema(source: String): TestCompileResult {
    return CompileSource("package upstream_sema_fixes\n" + source, stage: CompileStage.SEMA)
}

private func CountKind(result: TestCompileResult, kind: DiagKindRefactor): Int64 {
    let engine = result.instance.importManager.getOrThrow().GetDiagnosticEngine()
    return engine.GetCategoryDiagnostic(GetDiagnoseCategory(kind)).filter({ d => d.rKind == kind }).size
}

private func CountMessage(result: TestCompileResult, text: String): Int64 {
    let engine = result.instance.importManager.getOrThrow().GetDiagnosticEngine()
    return engine.GetCategoryDiagnostic(DiagCategory.SEMA).filter({ d => d.errorMessage.contains(text) }).size
}

// Regression tests for upstream cangjie_compiler semantic fixes. Each test names the upstream commit.
@Test
class UpstreamSemaFixesTest {
    // 40ca4903
    @TestCase
    func compositionRejectsUnsafeOperand(): Unit {
        let result = CompileSema("""
            unsafe func u(x: Int64): Int64 { x }
            func id(x: Int64): Int64 { x }
            func compose(): Int64 { let f = unsafe { id ~> u }; f(1) }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_func_can_only_be_called), 1)
    }

    @TestCase
    func pipelineStillCallsUnsafeFunction(): Unit {
        let result = CompileSema("""
            unsafe func u(x: Int64): Int64 { x }
            func pipe(): Int64 { unsafe { 1 |> u } }
            """)
        @Expect(result.ok, true)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    // d27ccc57
    @TestCase
    func subInterfaceKeepsMutModifier(): Unit {
        let result = CompileSema("""
            interface I { func f(): Unit }
            interface J <: I { mut func f(): Unit }
            """)
        @Expect(result.ok, false)
        @Expect(result.diag.GetErrorCount(), 1u64)
    }

    // dbb1f264
    @TestCase
    func mutMethodDefaultReadsReceiver(): Unit {
        let result = CompileSema("""
            struct S {
                var a = 3
                func g(): Int64 { a }
                mut func f(x!: Int64 = a, y!: Int64 = this.a, z!: Int64 = g()): Int64 { x + y + z }
            }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_capture_this_or_instance_field_in_func), 0)
        @Expect(result.ok, true)
    }

    // a6455df8
    @TestCase
    func mutMethodClosureRejectsImplicitReceiver(): Unit {
        let result = CompileSema("""
            struct S {
                var a = 1
                func h(): Int64 { a }
                static func s(): Int64 { 1 }
                prop q: Int64 { get() { a } }
                mut func f(): Int64 { let l = { => h() }; l() }
                mut func g(): Int64 { func n(): Int64 { q }; n() }
                mut func ok(): Int64 { let l = { => s() }; l() }
            }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_capture_this_or_instance_field_in_func), 2)
        @Expect(result.diag.GetErrorCount(), 2u64)
    }

    // 79645b85
    @TestCase
    func trailingClosureFollowsNamedVariadicArgument(): Unit {
        let result = CompileSema("""
            func f(xs: Array<Int64>, a!: Int64, g!: () -> Int64): Int64 { xs.size + a + g() }
            func use(): Int64 { f(1, 2, a: 1) { => 3 } }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_unordered_arguments), 0)
        @Expect(result.ok, true)
    }

    // f4b0977b
    @TestCase
    func expandedAliasChecksNestedBounds(): Unit {
        let result = CompileSema("""
            class Box<T> where T <: ToString {}
            class N {}
            type A<T> = Option<Box<T>>
            type F<T> = (Box<T>) -> Unit
            func bad1(x: A<N>): Unit {}
            func bad2(x: F<N>): Unit {}
            func good(x: A<Int64>, y: F<Int64>): Unit {}
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_generic_type_argument_not_match_constraint), 2)
    }

    // dfd7df1f
    @TestCase
    func defaultInterfaceSetterCallsMutFunction(): Unit {
        let result = CompileSema("""
            interface I {
                mut func g(v: Int64): Unit
                mut prop p: Int64 { get() { 1 } set(v) { g(v) } }
            }
            """)
        @Expect(result.ok, true)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    // dbbdd9f9
    @TestCase
    func extensionOfAliasInheritsBounds(): Unit {
        let result = CompileSema("""
            class G<T> where T <: ToString { var t: T; init(t: T) { this.t = t } }
            type AG<T> = G<T>
            extend<T> AG<T> { func h(): String { t.toString() } }
            """)
        @Expect(result.ok, true)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    // a10f7f79
    @TestCase
    func enumRejectsMutableInterfaceProperty(): Unit {
        let result = CompileSema("""
            interface I { mut prop p: Int64 { get() { 1 } set(v) {} } }
            interface R { prop p: Int64 { get() { 1 } } }
            enum E <: I { | A }
            enum Ok <: R { | B }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_interface_is_not_extendable), 1)
        @Expect(result.diag.GetErrorCount(), 1u64)
    }

    // f3c2f9d6
    @TestCase
    func immutableExtensionLooksThroughInterfaceAlias(): Unit {
        let result = CompileSema("""
            interface I { mut prop p: Int64 { get() { 1 } set(v) {} } }
            type AI = I
            extend Int64 <: AI {}
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_interface_is_not_extendable), 1)
    }

    // 2c8c4c48
    @TestCase
    func functionValueRejectsInoutArgument(): Unit {
        let result = CompileSema("""
            func f(p: CPointer<Int64>): Unit {}
            func use(): Unit { let fn = f; var x = 1; unsafe { fn(inout x) } }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_inout_can_only_used_in_cfunc_calling), 1)
    }

    // c31bd9f4
    @TestCase
    func implicitOverrideMayOmitAccessor(): Unit {
        let result = CompileSema("""
            open class A { public open mut prop p: Int64 { get() { 1 } set(v) {} } }
            class B <: A { public mut prop p: Int64 { get() { 9 } } }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_property_must_have_accessors), 0)
        @Expect(result.ok, true)
    }

    @TestCase
    func unrelatedPropertyStillNeedsBothAccessors(): Unit {
        let result = CompileSema("""
            open class A { mut prop q: Int64 { get() { 1 } set(v) {} } }
            class B <: A { public mut prop p: Int64 { get() { 9 } } }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_property_must_have_accessors), 1)
    }

    // 6288d077
    @TestCase
    func cfuncLambdaRejectsExternalGenerics(): Unit {
        let result = CompileSema("""
            func k<T>(): Int64 { 2 }
            func g<T>(): Unit { let f: CFunc<() -> Int64> = { => k<T>() } }
            class Box<T> {
                static func s(): Int64 { 1 }
                func a(): Unit { let f: CFunc<() -> Int64> = { => Box<T>.s() } }
                func b(): Unit { let f: CFunc<() -> Int64> = { => s() } }
            }
            """)
        @Expect(result.ok, false)
        @Expect(CountMessage(result, "cannot capture generic parameter"), 3)
    }

    @TestCase
    func cfuncLambdaAllowsStaticVariableAndConcreteTypes(): Unit {
        let result = CompileSema("""
            class Box<T> {
                static let c: Int64 = 4
                static func s(): Int64 { 1 }
                func a(): Unit { let f: CFunc<() -> Int64> = { => Box<T>.c } }
                func b(): Unit { let f: CFunc<() -> Int64> = { => Box<Int64>.s() } }
            }
            """)
        @Expect(result.ok, true)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    // 25616c32
    @TestCase
    func structConstructorRejectsCapturedInterfaceMember(): Unit {
        let result = CompileSema("""
            interface I { func f(): Int64 { 1 } }
            struct S <: I {
                let a: Int64
                init() { a = 1; let l = { => f() }; l() }
            }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_illegal_capture_this), 1)
    }

    // f2175d09
    @TestCase
    func openClassConstructorRejectsCapturedInheritedField(): Unit {
        let result = CompileSema("""
            open class P { var x = 1 }
            open class Q <: P { init() { let l = { => x }; l() } }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_illegal_capture_this), 1)
    }

    @TestCase
    func constructorRejectsInheritedFieldCapturedBeforeInitialization(): Unit {
        let result = CompileSema("""
            open class P { var x = 1 }
            class R <: P { let y: Int64; init() { let l = { => x }; y = l() } }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_illegal_usage_of_member), 1)
    }

    @TestCase
    func finalizerRejectsCapturedField(): Unit {
        let result = CompileSema("""
            class C {
                var a = 1
                ~init() { let b = a; let l = { => a }; l() }
            }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_capture_this_or_instance_field_in_func), 1)
    }

    // 41d227e1
    @TestCase
    func pointerExpressionDoesNotAdoptUnrelatedGenericTarget(): Unit {
        let result = CompileSema("""
            func bad(): Unit { let a: Array<Int64> = CPointer() }
            func good(): Unit { let p: CPointer<Int64> = CPointer() }
            """)
        @Expect(result.ok, false)
        @Expect(result.diag.GetErrorCount(), 1u64)
    }
}
