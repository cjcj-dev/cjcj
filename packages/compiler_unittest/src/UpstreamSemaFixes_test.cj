package cjcj::compiler_unittest

import cjcj::basic.{DiagCategory, DiagKindRefactor, GetDiagnoseCategory}
import cjcj::chir.{ArenaExprKind, ExprKind}
import cjcj::frontend.CompileStage
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private func CompileSema(source: String): TestCompileResult {
    return CompileSource("package upstream_sema_fixes\n" + source, stage: CompileStage.SEMA)
}

private func CountKind(result: TestCompileResult, kind: DiagKindRefactor): Int64 {
    return result.diag.AsBasicDiagnosticEngine().GetCategoryDiagnostic(GetDiagnoseCategory(kind)).filter({ d => d.rKind == kind }).size
}

private func CountMessage(result: TestCompileResult, text: String): Int64 {
    let engine = result.instance.importManager.getOrThrow().GetDiagnosticEngine()
    return engine.GetCategoryDiagnostic(DiagCategory.SEMA).filter({ d => d.errorMessage.contains(text) }).size
}

// Regression tests for upstream cangjie_compiler semantic fixes. Each test names the upstream commit.
@Test
class UpstreamSemaFixesTest {
    @TestCase
    func missingCFuncMemberIsDiagnosedOnce(): Unit {
        let result = CompileSema("func f<T>(): Unit { let v = CFunc<(Int64) -> Int64>.foo }")
        @Expect(CountMessage(result, "undeclared identifier 'foo'"), 1)
        @Expect(result.diag.GetErrorCount(), 1u64)
    }

    @TestCase
    func aliasAndParenthesesInCFuncSignatures(): Unit {
        let result = CompileSema("""
            type Identity<T> = T
            type Signature = ((Int64) -> Int64)
            func use(a: CFunc<Identity<Identity<Signature>>>, b: CFunc<((Int64) -> Int64)>): Unit {}
            """)
        @Expect(result.ok)
    }

    @TestCase
    func cFuncAliasChecksInstantiatedParameters(): Unit {
        let result = CompileSema("""
            type Signature<T> = (T) -> Int64
            func use(a: CFunc<Signature<Unit>>): Unit {}
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_cfunc_cannot_have_unit_args), 1)
    }

    @TestCase
    func memberAndConstructorCannotRedeclareTypeParameter(): Unit {
        let result = CompileSema("""
            class Clash<T> { func T(): Unit {} }
            enum Choice<U> { U | Other }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_redefinition), 2)
    }

    @TestCase
    func recursiveValueThroughGenericAndTuple(): Unit {
        let result = CompileSema("""
            struct Box<T> { let value: T; init(x: T) { value = x } }
            struct Bad { let f: Box<(Int64, Bad)>; init(x: Box<(Int64, Bad)>) { f = x } }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_value_type_recursive), 1)
    }

    @TestCase
    func finiteNestedValueAndPhantomParameter(): Unit {
        let result = CompileSema("""
            struct Box<T> { let value: T; init(x: T) { value = x } }
            struct Phantom<T> {}
            struct Good {
                let value = Box(Box(1))
                let unused = Phantom<Good>()
            }
            """)
        @Expect(result.ok)
    }

    @TestCase
    func bothImplicitResourceCallsReportDeprecation(): Unit {
        let result = CompileSema("""
            class Handle <: Resource {
                @Deprecated["old close"]
                public func close(): Unit {}
                @Deprecated["old query"]
                public func isClosed(): Bool { false }
            }
            func use(h: Handle): Unit { try (r = h) {} }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_deprecated_warning), 2)
    }

    @TestCase
    func inaccessibleCleanupEvenInUnsafeContext(): Unit {
        let result = CompileSema("""
            class Handle <: Resource {
                private func close(): Unit {}
                public func isClosed(): Bool { false }
            }
            func use(h: Handle): Unit { unsafe { try (r = h) {} } }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_inaccessible_resource_member), 1)
    }

    @TestCase
    func inheritedDefaultConflictSurvivesAbstractSibling(): Unit {
        let result = CompileSema("""
            interface A { func f(): Int64 { 1 } }
            interface B { func f(): Int64 { 2 } }
            interface C { func f(): Int64 }
            class D <: A & B & C {}
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_interface_member_must_be_implemented), 1)
    }

    @TestCase
    func inheritedPropertyMutabilityConflict(): Unit {
        let result = CompileSema("""
            interface A { prop p: Int64 { get() { 0 } } }
            interface B { mut prop p: Int64 { get() { 1 } set(v) {} } }
            class D <: A & B {}
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_property_have_same_declaration_in_inherit_mut) +
            CountKind(result, DiagKindRefactor.sema_property_have_same_declaration_in_inherit_immut), 1)
    }

    @TestCase
    func genericVariadicKeepsBoundConstructors(): Unit {
        let result = CompileSema("""
            enum E<T> { Empty | Value(T) }
            func pack<T>(args: Array<E<T>>): Unit {}
            func use<T>(v: T): Unit { pack<T>(Empty, Value(v)) }
            """)
        @Expect(result.ok)
    }

    @TestCase
    func anyLambdaFinalizesConditionalLiterals(): Unit {
        let result = CompileSema("""
            func consume(x: Any): Unit {}
            func use(flag: Bool): Unit { consume(({ => if (flag) { 1 } else { 2 } })) }
            """)
        @Expect(result.ok)
    }

    @TestCase
    func inheritedFieldCannotInitializeSiblingThroughThis(): Unit {
        let result = CompileSema("""
            open class Base { public let n = 1 }
            class Child <: Base { let copy = ((this)).n }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_illegal_usage_of_super_member), 1)
    }


    @TestCase
    func localGenericFunctionAsValue(): Unit {
        let result = CompileSource("""
            package local_function_value
            public func invoke(n: Int64): Int64 {
                func identity<T>(value: T): T { value }
                let fn: (Int64) -> Int64 = identity<Int64>
                fn(n)
            }
            """, stage: CompileStage.CHIR)
        @Expect(result.ok)
    }

    @TestCase
    func explicitMemberResolvesDefaultConflict(): Unit {
        let result = CompileSema("""
            interface A { func f(): Int64 { 1 } }
            interface B { func f(): Int64 { 2 } }
            class C <: A & B { public func f(): Int64 { 3 } }
            """)
        @Expect(result.ok)
    }

    @TestCase
    func cyclicAliasInSuperclassIsDiagnosed(): Unit {
        let result = CompileSema("""
            type A = B
            type B = A
            class Derived <: A {}
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_typealias_cycle) > 0)
    }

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

    // 7d504534
    @TestCase
    func varrayFieldWriteNeedsMutMethod(): Unit {
        let result = CompileSema("""
            struct S {
                var a: VArray<Int64, $3> = VArray<Int64, $3>(repeat: 0)
                func f(): Unit { a[0] = 1 }
                func g(): Unit { this.a[1] = 1 }
                mut func h(): Unit { a[0] = 1 }
            }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_cannot_modify_var), 2)
        @Expect(result.diag.GetErrorCount(), 2u64)
    }

    // c7e2e3f8
    @TestCase
    func nestedTypeArgumentsNeedStaticImplementations(): Unit {
        let result = CompileSema("""
            interface I { static func s(): Int64 }
            class Impl <: I { public static func s(): Int64 { 1 } }
            class Box<T> where T <: I {}
            open class Holder<T> {}
            class Bad <: Holder<Box<I>> {}
            class Good <: Holder<Box<Impl>> {}
            func bad(): Unit { let h = Holder<Box<I>>() }
            func good(): Unit { let h = Holder<Box<Impl>>() }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_cannot_instantiated_by_incomplete_type), 2)
    }

    // 1155ddc4
    @TestCase
    func explicitTypeArgumentsSelectSpecificOverload(): Unit {
        let result = CompileSema("""
            open class Base {}
            class Sub <: Base {}
            func f<T>(x: T): Int64 where T <: Base { 1 }
            func f<T>(x: Base): String { "" }
            func use(): Int64 { let r = f<Sub>(Sub()); r }
            """)
        @Expect(result.ok, true)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    // 1155ddc4
    @TestCase
    func explicitTypeArgumentsKeepConcreteOverload(): Unit {
        let result = CompileSema("""
            func f<T>(x: T): String { "" }
            func f<T>(x: Int64): Int64 { x }
            func use(): Int64 { let r = f<Int64>(1); r }
            """)
        @Expect(result.ok, true)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    // 8328f4ef
    @TestCase
    func constructorDefaultRejectsParenthesizedThis(): Unit {
        let result = CompileSema("""
            class C {
                var y: Int64 = 0
                init(a!: Int64 = (this).y) { y = a }
            }
            class D {
                var o: C = C()
                init(a!: Int64 = ((this)).o.y) {}
            }
            class E {
                var o: C = C()
                init(b!: Int64 = this.o.y) {}
            }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super), 3)
        @Expect(result.diag.GetErrorCount(), 3u64)
    }

    // 8328f4ef
    @TestCase
    func parenthesizedReceiverAccessChecks(): Unit {
        let result = CompileSema("""
            abstract class Base {
                public var x: Int64 = 1
                public init(n: Int64) { x = n }
                public func f(): Int64
            }
            class D <: Base {
                public init(a!: Int64 = ((super)).x) { super(a) }
                public init(a: Int64, b: Int64) { super((super).x) }
                public init() { this((this).x, 0) }
                public override func f(): Int64 { (super).f() }
            }
            struct S {
                var v: Int64 = 0
                mut func update() { v = 1 }
                func bad() { (this).update() }
            }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super), 3)
        @Expect(CountKind(result, DiagKindRefactor.sema_abstract_method_cannot_be_accessed_directly), 1)
        @Expect(CountKind(result, DiagKindRefactor.sema_immutable_function_cannot_access_mutable_function), 1)
        @Expect(result.diag.GetErrorCount(), 5u64)
    }

    // 8328f4ef
    @TestCase
    func constructorDelegationAllowsGenericTypeParamInLambda(): Unit {
        let result = CompileSema("""
            interface PlatformSocket<NS> { static func create(): NS }
            class SocketCommon<NS> where NS <: PlatformSocket<NS> {
                init(create: () -> NS, kind: Int64) {}
                init(net: Int64) { this({ => NS.create() }, 1) }
            }
            """)
        @Expect(result.ok, true)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    // b153f8c7
    @TestCase
    func sealedInheritanceLooksThroughAlias(): Unit {
        let result = CompileSema("""
            import std.net.IPAddress
            type Address = IPAddress
            abstract class Mine <: Address {}
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_cannot_inherit_sealed), 1)
    }

    // a2ae7554
    @TestCase
    func implicitMutMethodReferenceIsRejected(): Unit {
        let result = CompileSema("""
            struct S {
                var v = 0
                mut func update(): Unit { v = 1 }
                func read(): Int64 { v }
                mut func bad(): Unit { let f = update; f() }
                mut func good(): Int64 { update(); let g = read; g() }
            }
            """)
        @Expect(CountKind(result, DiagKindRefactor.sema_use_mutable_func_alone), 1)
        @Expect(result.diag.GetErrorCount(), 1u64)
    }

    // 7d504534, 8328f4ef
    @TestCase
    func parenthesizedMutationNeedsMutMethod(): Unit {
        let immutable = CompileSema("""
            struct Inner {
                var n = 0
                mut func bump(): Unit { n = 1 }
            }
            struct S {
                var a = Inner()
                var arr: VArray<Int64, $3> = VArray<Int64, $3>(repeat: 0)
                var v = 0
                func f0(): Unit { (a).bump() }
                func f1(): Unit { (this.a).bump() }
                func f2(): Unit { (this).a.bump() }
                func f3(): Unit { ((this).a).bump() }
                func f4(): Unit { (this).v++ }
                func f5(): Unit { (this).arr[0]++ }
                func f6(): Unit { ((this).arr)[0]++ }
                func f7(): Unit { (this).a.n++ }
                func f8(): Unit { (a).n++ }
                func f9(): Unit { (this.a).n++ }
            }
            """)
        // #2550 rejects ++/-- on parenthesized receivers before mutation checks.
        // The four calls still reach the non-mut receiver check from !2637.
        @Expect(CountKind(immutable, DiagKindRefactor.sema_cannot_modify_var), 4)
        @Expect(CountMessage(immutable, "cannot increment a non-assignable expression"), 6)
        @Expect(immutable.diag.GetErrorCount(), 10u64)
        let mutable = CompileSema("""
            struct Inner {
                var n = 0
                mut func bump(): Unit { n = 1 }
            }
            struct S {
                var a = Inner()
                var arr: VArray<Int64, $3> = VArray<Int64, $3>(repeat: 0)
                var v = 0
                mut func f0(): Unit { (a).bump() }
                mut func f1(): Unit { (this.a).bump() }
                mut func f2(): Unit { (this).a.bump() }
                mut func f3(): Unit { ((this).a).bump() }
                mut func f4(): Unit { (this).v++ }
                mut func f5(): Unit { (this).arr[0]++ }
                mut func f6(): Unit { ((this).arr)[0]++ }
                mut func f7(): Unit { (this).a.n++ }
                mut func f8(): Unit { (a).n++ }
                mut func f9(): Unit { (this.a).n++ }
            }
            """)
        @Expect(CountMessage(mutable, "cannot increment a non-assignable expression"), 6)
        @Expect(mutable.diag.GetErrorCount(), 6u64)
        let valid = CompileSema("""
            struct Inner { var n = 0; mut func bump(): Unit { n = 1 } }
            struct S {
                var a = Inner()
                mut func update(): Unit { ((this).a).bump(); this.a.n++ }
            }
            """)
        @Expect(valid.ok)
        // The parser already rejects a parenthesized receiver on the left of an assignment.
        let assignment = CompileSema("""
            struct S {
                var arr: VArray<Int64, $3> = VArray<Int64, $3>(repeat: 0)
                var v = 0
                func f(): Unit { (this).arr[0] = 1 }
                func g(): Unit { (this).v = 1 }
            }
            """)
        @Expect(assignment.ok, false)
        @Expect(assignment.diag.GetErrorCount() > 0u64, true)
    }

    // 8328f4ef
    @TestCase
    func closureRejectsParenthesizedReceiver(): Unit {
        // Struct captures are reported at both `this` and the member access. The two constructor diagnostics are
        // identical, so they collapse into one when they also start at the same position, as in `this.x`.
        for ((receiver, constructorErrors) in [("this", 1), ("(this)", 2), ("((this))", 2)]) {
            let mutMethod = CompileSema("""
                struct S {
                    var x = 1
                    mut func f(): Int64 { let l = { => ${receiver}.x }; l() }
                }
                """)
            @Expect(CountKind(mutMethod, DiagKindRefactor.sema_capture_this_or_instance_field_in_func), 2)
            @Expect(mutMethod.diag.GetErrorCount(), 2u64)
            let constructor = CompileSema("""
                struct S {
                    let x: Int64
                    init() { x = 1; let l = { => ${receiver}.x }; l() }
                }
                """)
            @Expect(CountKind(constructor, DiagKindRefactor.sema_illegal_capture_this), constructorErrors)
            @Expect(constructor.diag.GetErrorCount(), UInt64(constructorErrors))
            let finalizer = CompileSema("""
                class C {
                    var x = 1
                    ~init() { let l = { => ${receiver}.x }; l() }
                }
                """)
            @Expect(CountKind(finalizer, DiagKindRefactor.sema_capture_this_or_instance_field_in_func), 1)
            @Expect(finalizer.diag.GetErrorCount(), 1u64)
        }
    }

    // 8328f4ef
    @TestCase
    func parenthesizedReceiverCallReturnsThis(): Unit {
        let declared = CompileSema("""
            open class C {
                public func returnsThis(): This { this }
                public func plain(): This { this.returnsThis() }
                public func wrapped(): This { (this).returnsThis() }
                public func nested(): This { return ((this)).returnsThis() }
            }
            """)
        @Expect(declared.ok, true)
        @Expect(declared.diag.GetErrorCount(), 0u64)
        let inferred = CompileSema("""
            open class C {
                public func returnsThis(): This { this }
                public func wrapped() { (this).returnsThis() }
            }
            class D <: C {}
            func use(d: D): D { d.wrapped() }
            """)
        @Expect(inferred.ok, true)
        @Expect(inferred.diag.GetErrorCount(), 0u64)
        // Another instance is still not the receiver.
        let other = CompileSema("""
            open class C {
                public func returnsThis(): This { this }
                public func bad(c: C): This { (c).returnsThis() }
            }
            """)
        @Expect(other.ok, false)
    }

    // 8328f4ef
    @TestCase
    func parenthesizedSuperCallIsNotVirtual(): Unit {
        let result = CompileSource("""
            package paren_super
            public open class Base {
                public open func plain(): Int64 { 1 }
                public open func wrapped(): Int64 { 1 }
                public open func hook(): Int64 { 1 }
            }
            public open class Derived <: Base {
                public override func plain(): Int64 { super.plain() }
                public override func wrapped(): Int64 { (super).wrapped() }
                public func control(): Int64 { (this).hook() }
            }
            """, stage: CompileStage.CHIR)
        @Assert(result.ok)
        let arena = result.instance.chirData.getOrThrow().GetCurrentArenaPackage().getOrThrow()
        let types = arena.typeArena
        let virtualCallers = ArrayList<String>()
        for (id in 0..arena.FunctionCount()) {
            if (let Some(body) <- arena.GetBody(id)) {
                for (e in 0..body.ExprCount() where !body.IsDeleted(e)) {
                    match (ArenaExprKind(body.ReadExpr(e).kind)) {
                        case ExprKind.INVOKE | ExprKind.TRY_INVOKE =>
                            virtualCallers.add(types.ReadString(types.ReadFunction(id).sourceName))
                        case _ => ()
                    }
                }
            }
        }
        @Expect(virtualCallers.toArray(), ["control"])
    }

    // 4a0efc9c, 63e5f727
    @TestCase
    func parenthesizedTypeStaticAccessAndSuperRules(): Unit {
        let valid = CompileSema("""
            open class Base {
                public static let value: Int64 = 7
                public static func make(): Int64 { value }
                public operator func [](index: Int64): Int64 { index }
            }
            class Derived <: Base {
                public func read(): Int64 {
                    let a = (Base).value
                    let b = ((Base)).make()
                    let c = (super)[1]
                    a + b + c
                }
            }
            """)
        @Expect(valid.ok, true)
        @Expect(valid.diag.GetErrorCount(), 0u64)

        let standaloneSuper = CompileSema("""
            open class Base {}
            class Derived <: Base {
                public func bad(): Unit { let _ = (super) }
            }
            """)
        @Expect(standaloneSuper.ok, false)
        @Expect(CountKind(standaloneSuper, DiagKindRefactor.sema_illegal_super_alone), 1)
    }

    @TestCase
    func genericCallWithGenericEnumCtorReportsBothDiags(): Unit {
        let result = CompileSema("""
            enum A<T> { EA | EB(T) }
            enum TimeUnit<T> { Month | Year(A<T>) }
            let c = Year(EA)
            """)
        @Expect(result.ok, false)
        @Expect(CountKind(result, DiagKindRefactor.sema_generic_type_without_type_argument), 1)
        @Expect(CountKind(result, DiagKindRefactor.sema_unable_to_infer_generic_func), 1)
    }

    @TestCase
    func chirRulesCheckingTracksGlobalsTuplesAndLambdaCaptures(): Unit {
        let globalOverflow = CompileSource("""
            package chir_global_ovf
            let a: Int8 = 10
            let b: Int8 = 127 + a
            """, stage: CompileStage.CHIR)
        @Expect(globalOverflow.ok, false)
        @Expect(globalOverflow.diag.GetErrorCount(), 1u64)

        let globalTupleOverflow = CompileSource("""
            package chir_global_tuple_ovf
            let a: (Int8, Int8) = (10, 10)
            let b: Int8 = 120 + a[0]
            """, stage: CompileStage.CHIR)
        @Expect(globalTupleOverflow.ok, false)
        @Expect(globalTupleOverflow.diag.GetErrorCount(), 1u64)

        let localTupleDivZero = CompileSource("""
            package chir_local_tuple_div0
            func test() {
                var t = (1, 2)
                var a = t[1] / (t[0] - 1)
                let _ = a
            }
            """, stage: CompileStage.CHIR)
        @Expect(localTupleDivZero.ok, false)
        @Expect(localTupleDivZero.diag.GetErrorCount(), 1u64)

        let optionDivZero = CompileSource("""
            package chir_option_div0
            func test(): Int64 {
                let x = 2 / (Option<Int64>.None ?? 0)
                return x
            }
            """, stage: CompileStage.CHIR)
        @Expect(optionDivZero.ok, false)
        @Expect(optionDivZero.diag.GetErrorCount(), 1u64)

        let lambdaCaptureOverflow = CompileSource("""
            package chir_lambda_cap_ovf
            public func outer() {
                let a: Int8 = 10
                func inner() {
                    var b: Int8 = 127 + a
                    let _ = b
                }
                inner()
            }
            """, stage: CompileStage.CHIR)
        @Expect(lambdaCaptureOverflow.ok, false)
        @Expect(lambdaCaptureOverflow.diag.GetErrorCount(), 1u64)

        let floatCastNotFoldedInRulesChecking = CompileSource("""
            package chir_float_cast_div
            func test(): Int64 {
                let temp: Int64 = 2
                return temp / Int64(0.2)
            }
            """, stage: CompileStage.CHIR)
        @Expect(floatCastNotFoldedInRulesChecking.ok, true)
        @Expect(floatCastNotFoldedInRulesChecking.diag.GetErrorCount(), 0u64)

        let arrayIntervalNotRejectedAtCompileTime = CompileSource("""
            package chir_array_interval
            func cond() { var t = true; return t }
            func test(): Int64 {
                var a = [1, 2, 3]
                var x = 1
                if (cond()) { x = 4 } else { x = 5 }
                return a[x]
            }
            """, stage: CompileStage.CHIR)
        @Expect(arrayIntervalNotRejectedAtCompileTime.ok, true)
        @Expect(arrayIntervalNotRejectedAtCompileTime.diag.GetErrorCount(), 0u64)

        let arrayTupleSingletonOutOfBounds = CompileSource("""
            package chir_array_tuple_oob
            func test(): Int64 {
                let a = [1, 2]
                let t = (1, 2)
                return a[1 + t[1]]
            }
            """, stage: CompileStage.CHIR)
        @Expect(arrayTupleSingletonOutOfBounds.ok, false)
        @Expect(arrayTupleSingletonOutOfBounds.diag.GetErrorCount(), 1u64)

        let globalUnreachablePattern = CompileSource("""
            package chir_global_match_unreachable
            let score: Int64 = 100
            var res: String = match (score) {
                case 0 => "zero"
                case 90 | 100 => "ok"
                case 100 => "dup"
                case _ => "other"
            }
            """, stage: CompileStage.CHIR)
        @Expect(globalUnreachablePattern.ok, true)
        @Expect(globalUnreachablePattern.diag.GetWarningCount() >= 3u64, true)

        let nestedTupleNotFolded = CompileSource("""
            package chir_nested_tuple_runtime
            let a: ((Int8, Int8), Int8) = ((10, 10), 10)
            let b: Int8 = 120 + a[0][0]
            """, stage: CompileStage.CHIR)
        @Expect(nestedTupleNotFolded.ok, true)
        @Expect(nestedTupleNotFolded.diag.GetErrorCount(), 0u64)
    }
}
