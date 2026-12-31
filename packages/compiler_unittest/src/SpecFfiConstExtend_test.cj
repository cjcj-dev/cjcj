package cjcj::compiler_unittest

import std.unittest.*
import std.unittest.testmacro.*

@Test
class SpecFfiConstExtendTest {
    private func Accepts(source: String): Bool {
        let result = CompileSource(source)
        return result.ok && result.diag.GetErrorCount() == 0u64
    }

    // A rejection must come from a diagnostic; a compiler crash is not a rejection.
    private func Rejects(source: String): Bool {
        let result = CompileSource(source)
        return !result.ok && result.diag.GetErrorCount() > 0u64
    }

    @TestCase
    func inoutToByValueCParameterIsRejected(): Unit {
        @Expect(Rejects("""
            foreign func abs(x: Int32): Int32
            func t() { unsafe { var x = 5i32; abs(inout x) } }
"""))
        @Expect(Rejects("""
            @C func c(x: Int32): Unit {}
            func t() { unsafe { var x = 5i32; c(inout x) } }
"""))
        @Expect(Rejects("""
            func t(h: CFunc<(Int32) -> Unit>) { unsafe { var x = 5i32; h(inout x) } }
"""))
        @Expect(Rejects("""
            @C struct P { var n: Int32 = 7 }
            @C func c(x: P): Unit {}
            func t() { unsafe { var x = P(); c(inout x) } }
"""))
    }

    @TestCase
    func inoutToAddressParametersIsAccepted(): Unit {
        @Expect(Accepts("""
            @C struct P { var n: Int32 = 7 }
            @C func c(x: CPointer<Int32>): Unit {}
            @C func s(x: CPointer<P>): Unit {}
            func t() { unsafe { var x = 5i32; c(inout x); var p = P(); s(inout p) } }
"""))
        @Expect(Accepts("""
            @C func c(x: CPointer<Int32>): Unit {}
            foreign func v(x: VArray<Int32, \$2>): Unit
            func t() { unsafe { var a: VArray<Int32, \$2> = [1i32, 2i32]; c(inout a); v(inout a) } }
"""))
        @Expect(Accepts("""
            foreign func scanf(f: CString, ...): Int32
            func t(f: CString) { unsafe { var x = 5i32; scanf(f, inout x) } }
"""))
    }

    @TestCase
    func ctypeTypedVariadicArgumentIsRejected(): Unit {
        @Expect(Rejects("""
            foreign func printf(f: CString, ...): Int32
            func t(f: CString, x: CType) { unsafe { printf(f, x) } }
"""))
    }

    @TestCase
    func concreteVariadicArgumentsAreAccepted(): Unit {
        @Expect(Accepts("""
            foreign func printf(f: CString, ...): Int32
            func t(f: CString, p: CPointer<Int32>) { unsafe { var x = 1i32; printf(f, 1i32, 2.5, p, f, inout x) } }
"""))
        @Expect(Accepts("""
            foreign func printf(f: CString, ...): Int32
            func t(f: CString, b: Bool) { unsafe { printf(f, if (b) { 1i32 } else { 2i32 }) } }
"""))
        @Expect(Accepts("""
            func a(x: CType) {}
            func t(x: CType) { a(x) }
"""))
    }

    @TestCase
    func nestedLambdaCapturingOuterParameterInCFuncIsRejected(): Unit {
        @Expect(Rejects("""
            func t(x: Int32) { let f: CFunc<() -> Int32> = { => let g = { => x }; g() } }
"""))
    }

    @TestCase
    func nestedLambdaUsingCFuncParameterIsAccepted(): Unit {
        @Expect(Accepts("""
            func t() { let f: CFunc<(Int32) -> Int32> = { x => let g = { y: Int32 => x + y }; g(1i32) } }
"""))
        @Expect(Accepts("""
            @C func t(x: Int32): Int32 { let g = { => x }; g() }
"""))
        @Expect(Accepts("""
            func t(x: Int32) { let g = { => { => x }() }; g() }
"""))
    }

    @TestCase
    func constInitWithInstanceVarIsRejected(): Unit {
        @Expect(Rejects("""
            class C { var x: Int64 = 1
             const init() {} }
"""))
    }

    @TestCase
    func constInitWithStaticVarIsAccepted(): Unit {
        @Expect(Accepts("""
            class C { static var x: Int64 = 1
             const init() {} }
"""))
    }

    @TestCase
    func extensionConstFuncReadingMutableGlobalIsRejected(): Unit {
        @Expect(Rejects("""
            var g = 1
            struct S { let x = 1
             const init() {} }
            extend S { const func f(): Int64 { x + g } }
"""))
    }

    @TestCase
    func extensionConstFuncReadsBareInstanceField(): Unit {
        @Expect(Accepts("""
            struct S { let x = 1
             const init() {} }
            extend S { const func f(): Int64 { x }
             const func h(): Int64 { this.x } }
            const V = S().f() + S().h()
"""))
        @Expect(Accepts("""
            class S { let x = 1
             const init() {} }
            extend S { const func f(): Int64 { x } }
"""))
    }

    @TestCase
    func nonConstAnnotationOnConstParameterIsRejected(): Unit {
        @Expect(Rejects("""
            @Annotation
            public class Tag { public const init(x: Int64) {} }
            func bad(): Int64 { 1 }
            const func good(): Int64 { 1 }
            const func t(@Tag[bad()] x: Int64): Int64 { x }
"""))
        @Expect(Rejects("""
            @Annotation
            public class Tag { public const init(x: Int64) {} }
            func bad(): Int64 { 1 }
            const func good(): Int64 { 1 }
            class C { const init(@Tag[bad()] x: Int64) {} }
"""))
    }

    @TestCase
    func constAnnotationOnConstParameterIsAccepted(): Unit {
        @Expect(Accepts("""
            @Annotation
            public class Tag { public const init(x: Int64) {} }
            func bad(): Int64 { 1 }
            const func good(): Int64 { 1 }
            const func t(@Tag[good()] x: Int64, @Tag[2] y: Int64): Int64 { x + y }
"""))
        @Expect(Accepts("""
            @Annotation
            public class Tag { public const init(x: Int64) {} }
            func bad(): Int64 { 1 }
            const func good(): Int64 { 1 }
            class C { const init(@Tag[3] x: Int64) {} }
"""))
    }

    @TestCase
    func directDuplicateSpecializedExtendIsRejected(): Unit {
        @Expect(Rejects("""
            interface A<T> {}
            interface B<T> <: A<T> {}
            class Box<T> <: B<T> {}
            extend Box<Int64> <: A<Int64> {}
"""))
        @Expect(Rejects("""
            interface A<T> {}
            class X<T> {}
            extend<T> X<T> <: A<X<T>> {}
            extend X<Int64> <: A<X<Int64>> {}
"""))
    }

    @TestCase
    func specializedExtendOfParentInterfaceIsAccepted(): Unit {
        @Expect(Accepts("""
            interface A<T> {}
            interface B<T> <: A<T> {}
            class X<T> {}
            extend<T> X<T> <: B<X<T>> {}
            extend X<Int64> <: A<X<Int64>> {}
"""))
    }

    @TestCase
    func exportedExtendMemberUsingLessAccessibleTypeIsRejected(): Unit {
        @Expect(Rejects("""
            public class A {}
            class B {}
            extend A { public func f(): B { B() } }
"""))
        @Expect(Rejects("""
            public interface I { }
            public class A {}
            protected class B {}
            extend A <: I { public func f(): B { B() } }
"""))
    }

    @TestCase
    func extendMemberLimitedByInterfaceOrPackageIsAccepted(): Unit {
        @Expect(Accepts("""
            protected open class M {}
            protected interface S { func s(): M }
            public class A {}
            extend A <: S { public func s(): M { M() } }
"""))
        @Expect(Accepts("""
            private enum N { | X }
            class A {}
            extend A { func n(): N { X } }
"""))
    }
}
