package cjcj::sema.resolver_tests

import cjcj::ast.*
import cjcj::basic.DiagCategory
import cjcj::compiler_unittest.*
import cjcj::frontend.CompileStage
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ParallelBodyOrderTest {
    private func Snapshot(result: TestCompileResult): ArrayList<String> {
        let out = ArrayList<String>()
        let _ = Walker(RequireFirstPackage(result), localVisits: true, visitPre: { node: Node =>
            let ty = node.GetTy().map({ t => t.String() }) ?? "<none>"
            let name = (node as Decl).map({ d => d.mangledName }) ?? ""
            out.add(ASTKindName(node.astKind) + ":" + ty + ":" + name)
            VisitAction.WALK_CHILDREN
        }).Walk()
        return out
    }

    private func ExpectSame(actual: ArrayList<String>, expected: ArrayList<String>): Unit {
        @Assert(actual.size, expected.size)
        for (i in 0..expected.size) { @Expect(actual[i], expected[i]) }
    }

    @TestCase
    public func sourceOrderAndTypesMatchAcrossWorkerCounts(): Unit {
        let valid = """
            package bodyorder
            public func first(): Int64 { 1 }
            public func second(): Bool { false }
            public class A {
                public func left(): Bool { true }
                public func right(): Int64 { 4 }
            }
            public class B {
                public func left(): Int64 { 5 }
                public func right(): Bool { false }
            }
            public func identity<T>(x: T): T { x }
            public func inferred() { identity(first()) }
            """
        let serial = CompileResolverSource(valid, jobs: 1u64, stage: CompileStage.MANGLING)
        let parallel = CompileResolverSource(valid, jobs: 8u64, stage: CompileStage.MANGLING)
        @Assert(serial.ok && parallel.ok)
        @Assert(!FindResolverDecl(serial, "first").mangledName.isEmpty())
        ExpectSame(Snapshot(parallel), Snapshot(serial))

        let invalid = valid + """

            public func badOne(): Int64 { true }
            public func badTwo(): Bool { 2 }
            public func badThree(): Int64 { false }
            """
        let baseline = Diagnostics(invalid, 1u64)
        @Assert(baseline.size >= 3)
        ExpectSame(Diagnostics(invalid, 8u64), baseline)
    }

    private func Diagnostics(source: String, jobs: UInt64): ArrayList<String> {
        let result = CompileResolverSource(source, jobs: jobs, stage: CompileStage.SEMA)
        @Assert(!result.ok)
        let out = ArrayList<String>()
        let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
        for (d in diag.GetCategoryDiagnostic(DiagCategory.SEMA)) {
            let pos = if (d.isRefactor) { d.mainHint.range.begin } else { d.start }
            out.add("${pos.line}:${pos.column}:${d.GetDiagKind()}:${d.errorMessage}:${d.diagMessage}")
        }
        return out
    }
}
