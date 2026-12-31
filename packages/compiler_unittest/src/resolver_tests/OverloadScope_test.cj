package cjcj::compiler_unittest.resolver_tests

import cjcj::basic.*
import cjcj::frontend.CompileStage
import std.unittest.*
import std.unittest.testmacro.*

// The selected overload is observed through its result type: the call itself has no target type,
// and the following annotated binding only accepts the expected overload.
@Test
class OverloadScopeTest {
    private func accepts(source: String): Unit {
        let result = CompileResolverSource(source, stage: CompileStage.SEMA)
        @Expect(result.ok)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    private func rejects(source: String, kind: DiagKindRefactor): Unit {
        let result = CompileResolverSource(source, stage: CompileStage.SEMA)
        @Expect(!result.ok)
        var matches = 0
        let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
        for (d in diag.GetCategoryDiagnostic(DiagCategory.SEMA)) {
            if (d.isRefactor && d.rKind == kind) { matches++ }
        }
        @Expect(matches, 1)
    }

    private static let AMBIGUOUS_GROUP = """
        interface I1 {}
        interface I2 {}
        class Both <: I1 & I2 {}
        class One <: I1 {}
        func f(a: I1, rest: Array<Int64>): Bool { true }
        func f(a: I2, rest: Array<Int64>): Bool { true }
        """

    // CH05-04
    @TestCase
    func ambiguousVariadicGroupIsNotDropped(): Unit {
        rejects(AMBIGUOUS_GROUP + """
            func f(rest: Array<Any>): Int64 { 0 }
            func probe(): Unit { let _ = f(Both(), 1, 2) }
            """, DiagKindRefactor.sema_ambiguous_match)
    }

    @TestCase
    func soleAmbiguousVariadicGroupIsRejected(): Unit {
        rejects(AMBIGUOUS_GROUP + "\nfunc probe(): Unit { let _ = f(Both(), 1, 2) }\n",
            DiagKindRefactor.sema_ambiguous_match)
    }

    @TestCase
    func unambiguousVariadicGroupsStillResolve(): Unit {
        accepts(AMBIGUOUS_GROUP + """
            func g(a: I1, rest: Array<Int64>): Bool { true }
            func g(a: String, rest: Array<Int64>): Int64 { 0 }
            func g(rest: Array<Bool>): String { "" }
            func f(rest: Array<Any>): Int64 { 0 }
            func probe(): Unit {
                let a = g(One(), 1, 2)
                let _: Bool = a
                let b = g("x", 1, 2)
                let _: Int64 = b
                let c = g(true, false, true)
                let _: String = c
                let d = f("x", true)
                let _: Int64 = d
            }
            """)
    }

    // CH05-05
    @TestCase
    func innerVariadicWinsOverOuterGroup(): Unit {
        accepts("""
            func f(rest: Array<Int64>): Int64 { 0 }
            func h(a: Int64, rest: Array<Int64>): Int64 { 0 }
            func probe(): Unit {
                func f(a: Int64, rest: Array<Int64>): Bool { true }
                func h(rest: Array<Int64>): Bool { true }
                let r = f(1, 2, 3)
                let _: Bool = r
                let s = h(1, 2, 3)
                let _: Bool = s
            }
            """)
    }

    @TestCase
    func innerVariadicWinsOverAmbiguousOuterGroup(): Unit {
        accepts(AMBIGUOUS_GROUP + """
            func probe(): Unit {
                func f(rest: Array<Any>): Int64 { 0 }
                let r = f(Both(), 1, 2)
                let _: Int64 = r
            }
            """)
    }

    @TestCase
    func outerVariadicIsUsedWhenInnerDoesNotMatch(): Unit {
        accepts("""
            func f(rest: Array<Int64>): Int64 { 0 }
            func probe(): Unit {
                func f(a: String, rest: Array<Int64>): Bool { true }
                let r = f(1, 2, 3)
                let _: Int64 = r
            }
            """)
    }

    @TestCase
    func sameScopeVariadicGroupsStayAmbiguous(): Unit {
        rejects("""
            func f(rest: Array<Int64>): Int64 { 0 }
            func f(a: Int64, rest: Array<Int64>): Bool { true }
            func probe(): Unit { let _ = f(1, 2, 3) }
            """, DiagKindRefactor.sema_ambiguous_match)
    }

    // CH05-07: the target type rules the inner function out, so an outer one that is not hidden is called.
    @TestCase
    func innerGenericHidesRenamedOuterGeneric(): Unit {
        for ((outer, inner) in [
            ("<T>(x: T): Int64", "<U>(x: U): String"),
            ("<T>(x: T): Int64 where T <: Comparable<T>", "<U>(x: U): String where U <: Comparable<U>"),
            ("<T, R>(x: T, y!: ?R = None<R>): Int64", "<U, V>(x: U, y!: ?V = None<V>): String")
        ]) {
            let result = CompileResolverSource("""
                func f${outer} { 1 }
                func probe(): Unit {
                    func f${inner} { "" }
                    let _: Int64 = f${if (outer.startsWith("<T, R>")) { "<Int64, Bool>" } else { "" }}(1)
                }
                """, stage: CompileStage.SEMA)
            @Expect(!result.ok)
        }
    }

    @TestCase
    func innerGenericIsCalled(): Unit {
        accepts("""
            func f<T>(x: T): Int64 { 1 }
            func probe(): Unit {
                func f<U>(x: U): String { "" }
                let r = f(1)
                let _: String = r
            }
            """)
    }

    @TestCase
    func differentGenericSignaturesDoNotHide(): Unit {
        accepts("""
            class Plain {}
            func bound<T>(x: T): Int64 { 1 }
            func narrow<T>(x: T): Int64 where T <: Comparable<T> { 1 }
            func arity<T>(x: T, y: T): Int64 { 1 }
            func order<A, B>(x: A, y: B): Int64 { 1 }
            func probe(): Unit {
                func bound<U>(x: U): String where U <: ToString { "" }
                func narrow<U>(x: U): String where U <: Hashable { "" }
                func arity<U, V>(x: U, y: V): String { "" }
                func order<A, B>(x: B, y: A): String { "" }
                let a = bound(Plain())
                let _: Int64 = a
                let _: Int64 = bound(1)
                let _: Int64 = narrow(1)
                let _: Int64 = arity(1, 2)
                let _: Int64 = order(1, true)
            }
            """)
    }
}
