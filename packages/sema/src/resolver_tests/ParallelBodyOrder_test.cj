package cjcj::sema.resolver_tests

import cjcj::ast.*
import cjcj::basic.DiagCategory
import cjcj::compiler_unittest.*
import cjcj::frontend.CompileStage
import cjcj::option.OutputMode
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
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

            public type Maybe<T> = Option<T>
            public enum Choice {
                | Empty | Chosen(Int64)
                public func selected(): Int64 {
                    match (this) {
                        case Empty => 0
                        case Chosen(x) => x
                    }
                }
            }
            public struct Number {
                public let value: Int64
                public init(value: Int64) { this.value = value }
                public operator func +(other: Number): Number {
                    Number(value + other.value)
                }
                public prop doubled: Int64 {
                    get() { value * 2 }
                }
            }
            extend Number {
                public func unwrap(): Int64 { this.value }
            }
            public interface Reader {
                func read(): Int64 { first() }
            }
            public class A <: Reader {
                public func left(): Bool { first() == second() }
            }
            public class B {
                public func right(): Int64 { Choice.Chosen(second()).selected() }
            }
            public func identity<T>(x: T): T { x }
            public func withDefault(value!: Int64 = 7): Int64 { value }
            public func first(): Int64 { (Number(1) + Number(withDefault())).doubled }
            public func second(): Int64 { identity(Number(3).unwrap()) }
            public func inferred() { identity(first()) }
            public func alias(): Maybe<Int64> {
                let x: Maybe<Int64> = Some(inferred())
                x
            }
            """
        let serial = CompileResolverSource(valid, jobs: 1u64, stage: CompileStage.MANGLING)
        let parallel = CompileResolverSource(valid, jobs: 8u64, stage: CompileStage.MANGLING)
        @Assert(serial.ok && parallel.ok)
        @Assert(!FindResolverDecl(serial, "first").mangledName.isEmpty())
        ExpectSame(Snapshot(parallel), Snapshot(serial))
        ExpectSame(Trash(parallel), Trash(serial))
    }

    @TestCase
    public func diagnosticsFollowSourceOrderAcrossContainers(): Unit {
        let invalid = """

            package bodydiagnostics

            public class First {
                public func badOne(): Int64 { true }
            }
            public func badTwo(): Bool {
                let a: Int64 = 1
                let b: Int64 = a + 1
                b
            }
            public struct Last {
                public func badThree(): Int64 { false }
            }
            """
        let baseline = CompileResolverSource(invalid, jobs: 1u64, stage: CompileStage.SEMA)
        let parallel = CompileResolverSource(invalid, jobs: 8u64, stage: CompileStage.SEMA)
        let expected = Diagnostics(baseline)
        @Assert(expected.size >= 3)
        ExpectSame(Diagnostics(parallel), expected)
    }

    @TestCase
    public func inaccessibleExtensionRechecksAfterPartialBody(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let provider = CompileResolverSource("""
                package rollbackprovider
                public struct Counter {
                    public let value: Int64
                    public init(value: Int64) { this.value = value }
                }
                """, jobs: 1u64, stage: CompileStage.MANGLING, outputMode: OutputMode.CJO)
            @Assert(provider.ok)
            FSFile.writeTo(root + "/rollbackprovider.cjo",
                provider.instance.ExportAST(false, RequireFirstPackage(provider)))
            let extension = CompileResolverSource("""
                package rollbackextension
                import rollbackprovider.Counter
                public interface HiddenRead {
                    func hiddenRead(): Int64
                }
                extend Counter <: HiddenRead {
                    public func hiddenRead(): Int64 { value }
                }
                public func sentinel(): Int64 { 4 }
                """, jobs: 1u64, importPath: root, stage: CompileStage.MANGLING, outputMode: OutputMode.CJO)
            @Assert(extension.ok)
            FSFile.writeTo(root + "/rollbackextension.cjo",
                extension.instance.ExportAST(false, RequireFirstPackage(extension)))

            let client = """
                package rollbackclient
                import rollbackprovider.Counter
                import rollbackextension.sentinel
                public func probe(): Int64 {
                    let counter = Counter(sentinel() + 1)
                    counter.hiddenRead()
                }
                """
            let serial = CompileResolverSource(client, jobs: 1u64, importPath: root, stage: CompileStage.SEMA)
            let parallel = CompileResolverSource(client, jobs: 8u64, importPath: root, stage: CompileStage.SEMA)
            let expected = Diagnostics(serial)
            @Assert(expected.size, 1)
            @Expect(expected[0].contains("must import"))
            ExpectSame(Diagnostics(parallel), expected)
            ExpectSame(Snapshot(parallel), Snapshot(serial))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    private func Trash(result: TestCompileResult): ArrayList<String> {
        let out = ArrayList<String>()
        for (file in RequireFirstPackage(result).files) {
            for (node in file.trashBin) {
                out.add("${node.begin.line}:${node.begin.column}:" + ASTKindName(node.astKind))
            }
        }
        return out
    }

    private func Diagnostics(result: TestCompileResult): ArrayList<String> {
        @Assert(!result.ok)
        let out = ArrayList<String>()
        let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
        for (d in diag.GetCategoryDiagnostic(DiagCategory.SEMA)) {
            let pos = if (d.isRefactor) { d.mainHint.range.begin } else { d.start }
            var row = "${pos.line}:${pos.column}:${d.GetDiagKind()}:${d.errorMessage}:${d.diagMessage}"
            for (note in d.subDiags) { row += ":" + note.subDiagMessage }
            out.add(row)
        }
        return out
    }
}
