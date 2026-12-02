package cjcj::sema.resolver_tests

import cjcj::ast.*
import cjcj::ast.Annotation as AstAnnotation
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagCategory
import cjcj::compiler_unittest.*
import cjcj::frontend.CompileStage
import cjcj::option.OutputMode
import cjcj::sema.{FilterCandidates, SynPos, TypeManager}
import cjcj::sema.Desugar.AfterTypeCheck.DesugarTokenCallExpr
import cjcj::sema.TypeCheckExpr.{BodyNodeBudget, CanScheduleBody}
import cjcj::utils.{TaskQueue, TaskResult}
import std.sync.SyncCounter
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ParallelBodyOrderTest {
    @TestCase
    public func inFlightNodeBudgetCapsConcurrentLargeBodiesAndCompletesAllWork(): Unit {
        let sizes = [100, 100, 100, 3, 3, 3, 3, 3, 3]
        let scheduler = BodyNodeBudget(sizes, 100, 3)
        let rounds = [SyncCounter(3), SyncCounter(3)]
        let workers = ArrayList<Future<ArrayList<Int64>>>()
        for (_ in 0..3) {
            workers.add(spawn {
                let claimed = ArrayList<Int64>()
                while (let Some(index) <- scheduler.Claim()) {
                    try {
                        if (claimed.size < rounds.size) {
                            let round = rounds[claimed.size]
                            round.dec()
                            round.waitUntilZero()
                        }
                        claimed.add(index)
                    } finally {
                        scheduler.Release(index)
                    }
                }
                claimed
            })
        }
        let visits = Array<Int64>(sizes.size, repeat: 0)
        let largeByRound = [0, 0]
        for (worker in workers) {
            let claimed = worker.get()
            @Assert(claimed.size >= rounds.size)
            for (i in 0..claimed.size) {
                let index = claimed[i]
                visits[index]++
                if (i < rounds.size && sizes[index] == 100) { largeByRound[i]++ }
            }
        }
        @Expect(visits, Array<Int64>(sizes.size, repeat: 1))
        @Expect(largeByRound[0] <= 1 && largeByRound[1] <= 1)
        @Expect(largeByRound[0] <= 1 || largeByRound[1] <= 1)

        let oversized = BodyNodeBudget([101, 1], 10, 2)
        @Assert(oversized.Claim(), Some(0))
        @Assert(oversized.Claim(), Some(1))
        oversized.Release(1)
        oversized.Release(0)
        @Expect(oversized.Claim().isNone())
    }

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
    public func parallelBodyEligibilityLeavesAnnotationsUnallocated(): Unit {
        let manager = TypeManager()
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let decl = FuncDecl()
        decl.symbol = Symbol("check")
        decl.SetTy(manager.GetFunctionTy([intTy], intTy))
        let body = FuncBody()
        body.body = Block()
        body.retType = RefType()
        let param = FuncParam()
        param.SetTy(intTy)
        let params = FuncParamList()
        params.params.add(param)
        body.paramLists.add(params)
        decl.funcBody = body

        @Assert(CanScheduleBody(decl))
        @Expect(!decl.HasAnnotations())
        @Expect(!param.HasAnnotations())
        let _ = param.annotations
        @Expect(CanScheduleBody(decl))
        param.annotations.add(AstAnnotation("Deprecated", AstAnnotationKind.DEPRECATED, INVALID_POSITION))
        @Expect(!CanScheduleBody(decl))
    }

    @TestCase
    public func tokenCallDesugarHandlesAbsentAndAllocatedEmptyTargets(): Unit {
        let ctx = ASTContext(Package("test"))
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let base = CreateRefExprInAST("Token")
        let call = CreateCallExpr(base, ArrayList<FuncArg>([CreateFuncArg(RefExpr())]))
        call.SetTy(intTy)
        let calls = [0]
        let synthesize = { _: ASTContext, _: SynPos, _: Node =>
            calls[0]++
            intTy
        }

        DesugarTokenCallExpr(ctx, call, synthesize)
        @Expect(!base.ref.HasTargets())
        let _ = base.ref.targets
        DesugarTokenCallExpr(ctx, call, synthesize)
        @Expect(base.ref.HasTargets())
        @Expect(!base.ref.HasNonEmptyTargets())
        @Expect(calls[0], 0)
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
    public func sourceDeclIdsAreValidAcrossWorkerCounts(): Unit {
        let source = """
            package bodydeclids
            public let value: Int64 = 1
            public func first(): Int64 { value }
            public func second(): Int64 { first() }
            """
        for (jobs in [1u64, 8u64]) {
            let result = CompileResolverSource(source, jobs: jobs, stage: CompileStage.SEMA)
            @Assert(result.ok)
            let pkg = RequireFirstPackage(result)
            let ctx = result.instance.GetASTContextByPackage(pkg).getOrThrow()
            let decl = (FindResolverDecl(result, "value") as VarDecl).getOrThrow()
            @Expect(ctx.GetDeclId(decl).raw != DeclId.INVALID.raw)
        }
    }

    @TestCase
    public func concurrentCandidateFilteringDoesNotWriteCalleeParams(): Unit {
        let source = """
            package bodyparamfreeze
            public func f(x: Int64): Int64 { x }
            public func left(): Int64 { f(1) }
            public func right(): Int64 { f(2) }
            """
        let parsed = CompileResolverSource(source, jobs: 1u64, stage: CompileStage.SEMA)
        @Assert(parsed.ok)
        let callee = (FindResolverDecl(parsed, "f") as FuncDecl).getOrThrow()
        let param = callee.funcBody.getOrThrow().paramLists[0].params[0]
        // Use a separate Int64 instance to make even an equal-type write observable.
        let frozen = PrimitiveTy(TypeKind.TYPE_INT64)
        param.SetTy(frozen)
        let parent = TypeManager()
        let queue = TaskQueue(2)
        let ready = SyncCounter(2)
        let results = ArrayList<TaskResult<Int64>>()
        for ((ordinal, name) in [(0u64, "left"), (1u64, "right")]) {
            let call = BodyCall(parsed, name)
            let worker = parent.ForkForBodyLight(ordinal)
            results.add(queue.AddTask<Int64>({ =>
                let candidates = ArrayList<FuncDecl>()
                candidates.add(callee)
                ready.dec()
                ready.waitUntilZero()
                FilterCandidates(worker, None, None, call, candidates).size
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (result in results) { @Expect(result.get(), 1) }
        @Expect(param.GetTy().getOrThrow().objectId, frozen.objectId)
    }

    @TestCase
    public func namedOverloadUsesParameterIndexAcrossWorkerCounts(): Unit {
        let source = """
            package bodynamedoverload
            open class Base {}
            class Derived <: Base {}
            func pick(x!: Base): Int64 { 1 }
            func pick(x!: Derived): Int64 { 2 }
            func caller(value: Derived): Int64 { pick(x: value) }
            """
        let serial = CompileResolverSource(source, jobs: 1u64, stage: CompileStage.SEMA)
        let parallel = CompileResolverSource(source, jobs: 8u64, stage: CompileStage.SEMA)
        @Assert(serial.ok && parallel.ok)
        for (result in [serial, parallel]) {
            let call = BodyCall(result, "caller")
            @Assert(call.resolvedFunction.isSome())
            let selected = call.resolvedFunction.getOrThrow()
            let signature = selected.GetTy().flatMap({ ty => ty as FuncTy })
            @Assert(signature.isSome())
            let params = signature.getOrThrow().paramTys
            @Assert(params.size, 1)
            @Expect(selected.identifier.Val(), "pick")
            @Expect(Ty.GetDeclOfTy(Some(params[0])), Some(FindResolverDecl(result, "Derived")))
            @Expect(call.args[0].name.Val(), "x")
        }
        ExpectSame(Snapshot(parallel), Snapshot(serial))
        ExpectSame(Trash(parallel), Trash(serial))
    }

    @TestCase
    public func wrongArityUsesFrozenCalleeParameterType(): Unit {
        let source = """
            package bodywrongarity
            public func f(x: Int64): Int64 { x }
            public func caller(): Int64 { f() }
            """
        let serial = CompileResolverSource(source, jobs: 1u64, stage: CompileStage.SEMA)
        let parallel = CompileResolverSource(source, jobs: 8u64, stage: CompileStage.SEMA)
        let expected = Diagnostics(serial)
        @Assert(expected.size, 1)
        @Expect(expected[0].contains("missing argument"))
        ExpectSame(Diagnostics(parallel), expected)

        // Give the syntax a different type to detect even a single read of it
        // in the production filter, independently of worker timing.
        let callee = (FindResolverDecl(serial, "f") as FuncDecl).getOrThrow()
        let param = callee.funcBody.getOrThrow().paramLists[0].params[0]
        let syntax = param.typeNode.getOrThrow()
        let savedTy = syntax.GetTy().getOrThrow()
        syntax.SetTy(PrimitiveTy(TypeKind.TYPE_BOOLEAN))
        let candidates = ArrayList<FuncDecl>()
        candidates.add(callee)
        let diag = serial.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow().ForkForBody()
        let worker = TypeManager().ForkForBodyLight(0u64)
        try {
            let _ = FilterCandidates(worker, Some(diag), None, BodyCall(serial, "caller"), candidates)
        } finally {
            syntax.SetTy(savedTy)
        }
        let emissions = diag.TakeBodyEmissions()
        @Assert(emissions.size, 1)
        @Expect(emissions[0].errorMessage.contains("(Int64)"))
    }

    @TestCase
    public func parameterAnnotationKeepsFunctionOnSerialPath(): Unit {
        let source = """
            package bodyparamannotation
            @Annotation
            public class Mark {
                public let value: Int64
                public const init(value: Int64) { this.value = value }
            }
            public func annotated(@Mark[1 + 2] x: Int64): Int64 { x }
            public func plain(x: Int64): Int64 { x }
            """
        let serial = CompileResolverSource(source, jobs: 1u64, stage: CompileStage.SEMA)
        let parallel = CompileResolverSource(source, jobs: 8u64, stage: CompileStage.SEMA)
        @Assert(serial.ok && parallel.ok)
        ExpectSame(Snapshot(parallel), Snapshot(serial))
        for (result in [serial, parallel]) {
            let annotated = (FindResolverDecl(result, "annotated") as FuncDecl).getOrThrow()
            let param = annotated.funcBody.getOrThrow().paramLists[0].params[0]
            @Assert(param.annotations.size, 1)
            let annotation = param.annotations[0]
            @Expect(annotation.baseExpr.isSome())
            @Expect(annotation.args.size, 1)
            @Expect(param.annotationsArray.isSome())

            // Ignore the completion bit so the annotation is the only reason
            // this same, otherwise eligible declaration cannot be dispatched.
            annotated.DisableAttr(Attribute.IS_CHECK_VISITED)
            @Expect(!CanScheduleBody(annotated))
            param.annotations.clear()
            @Expect(CanScheduleBody(annotated))
            param.annotations.add(annotation)
        }
    }

    private func BodyCall(result: TestCompileResult, name: String): CallExpr {
        let decl = (FindResolverDecl(result, name) as FuncDecl).getOrThrow()
        return (decl.funcBody.getOrThrow().body.getOrThrow().body[0] as CallExpr).getOrThrow()
    }

    private func SignatureAttributes(body: FuncBody): ArrayList<String> {
        let out = ArrayList<String>()
        let _ = Walker(body, localVisits: true, visitPre: { node: Node =>
            if (node is Type || node is FuncBody) {
                var row = ASTKindName(node.astKind) + ":"
                for (word in node.GetAttrs().GetRawAttrs()) { row += "${word}:" }
                out.add(row)
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        return out
    }

    private func CheckNamedCalleeBindings(result: TestCompileResult): ArrayList<String> {
        let callee = (FindResolverDecl(result, "callee") as FuncDecl).getOrThrow()
        let body = callee.funcBody.getOrThrow()
        let param = body.paramLists[0].params[0]
        let generic = body.generic.getOrThrow().typeParameters[0]
        @Assert(param.symbol.getOrThrow().node == Some<Node>(param))
        @Assert(generic.symbol.getOrThrow().node == Some<Node>(generic))
        let namedArg = BodyCall(result, "caller").args[0]
        @Assert(namedArg.symbol.getOrThrow().target == Some<Decl>(param))
        return SignatureAttributes(body)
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
        CheckInaccessibleExtensionRollback(genericCallee: false)
    }

    @TestCase
    public func deferredLocalDeclIdsAreValidAcrossWorkerCounts(): Unit {
        CheckInaccessibleExtensionRollback(genericCallee: false, checkCounterIds: true)
    }

    @TestCase
    public func deferredGenericNamedCalleeKeepsIdentityAndAttributes(): Unit {
        CheckInaccessibleExtensionRollback(genericCallee: true)
    }

    @TestCase
    public func deferredBodyRestoresEveryNodeAttribute(): Unit {
        CheckInaccessibleExtensionRollback(genericCallee: true, fullAttrs: true)
    }

    private func FullAttributes(result: TestCompileResult): ArrayList<String> {
        let callee = (FindResolverDecl(result, "callee") as FuncDecl).getOrThrow()
        let block = callee.funcBody.getOrThrow().body.getOrThrow()
        let loop = (block.body[0] as WhileExpr).getOrThrow()
        @Expect(!loop.body.getOrThrow().TestAttr(Attribute.COMPILER_ADD))
        let local = (block.body[1] as VarDecl).getOrThrow()
        let option = (local.typeNode.getOrThrow() as OptionType).getOrThrow()
        let desugared = option.desugarType.getOrThrow()
        @Expect(desugared.TestAttr(Attribute.IN_CORE))
        @Expect(!desugared.TestAttr(Attribute.COMPILER_ADD))
        let out = ArrayList<String>()
        let _ = Walker(callee, localVisits: true, visitPre: { node: Node =>
            var row = ASTKindName(node.astKind) + ":"
            for (word in node.GetAttrs().GetRawAttrs()) { row += "${word}:" }
            out.add(row)
            VisitAction.WALK_CHILDREN
        }).Walk()
        return out
    }

    private func CounterDeclId(result: TestCompileResult): DeclId {
        let pkg = RequireFirstPackage(result)
        let ctx = result.instance.GetASTContextByPackage(pkg).getOrThrow()
        let probe = (FindResolverDecl(result, "probe") as FuncDecl).getOrThrow()
        let block = probe.funcBody.getOrThrow().body.getOrThrow()
        let counter = (block.body[0] as VarDecl).getOrThrow()
        return ctx.GetDeclId(counter)
    }

    private func CheckInaccessibleExtensionRollback(genericCallee!: Bool, fullAttrs!: Bool = false,
        checkCounterIds!: Bool = false): Unit {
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

            let imports = """
                package rollbackclient
                import rollbackprovider.Counter
                import rollbackextension.sentinel

                """
            let extra = if (fullAttrs) { "while (false) { let n = 0 }\nlet maybe: ?Int64 = None\n" } else { "" }
            let client = imports + if (genericCallee) { """
                public func caller(): Int64 { callee<Int64>(value: 1) }
                public func callee<T>(value!: T): Int64 {
                    ${extra}
                    let identity = { n: Int64 => n }
                    let counter: Counter = Counter(identity(sentinel()) + 1)
                    counter.hiddenRead()
                }
                """
            } else { """
                public func probe(): Int64 {
                    let counter = Counter(sentinel() + 1)
                    counter.hiddenRead()
                }
                """
            }
            let serial = CompileResolverSource(client, jobs: 1u64, importPath: root, stage: CompileStage.SEMA)
            let parallel = CompileResolverSource(client, jobs: 8u64, importPath: root, stage: CompileStage.SEMA)
            let expected = Diagnostics(serial)
            @Assert(expected.size, 1)
            @Expect(expected[0].contains("must import"))
            ExpectSame(Diagnostics(parallel), expected)
            ExpectSame(Snapshot(parallel), Snapshot(serial))
            if (checkCounterIds) {
                @Expect(CounterDeclId(serial).raw != DeclId.INVALID.raw)
                @Expect(CounterDeclId(parallel).raw != DeclId.INVALID.raw)
            }
            if (genericCallee) {
                ExpectSame(CheckNamedCalleeBindings(parallel), CheckNamedCalleeBindings(serial))
            }
            if (fullAttrs) { ExpectSame(FullAttributes(parallel), FullAttributes(serial)) }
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
