package cjcj::sema.resolver_tests

import cjcj::ast.*
import cjcj::basic.Position
import cjcj::compiler_unittest.{RequireFirstPackage, TestCompileResult}
import cjcj::driver.HostTripleInfo
import cjcj::frontend.{CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine}
import cjcj::option.{OptimizationLevel, OutputMode}
import cjcj::sema.TypeManager
import cjcj::sema.TypeCheckExpr.{BodySemaObserver, WithBodySemaObserver}
import cjcj::utils.{FileUtil, GenerateRandomHexString}
import std.collection.ArrayList
import std.env.getVariable
import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

private func FindBody(pkg: Package, name: String): FuncDecl {
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (decl.identifier.Val() == name) { return (decl as FuncDecl).getOrThrow() }
        }
    }
    throw IllegalStateException("missing body fixture: " + name)
}

private func FrozenBody(decl: FuncDecl): Array<String> {
    let facts = ArrayList<String>()
    WalkBodySyntax(decl, { node: Node =>
        let ty = node.GetTy().map({ value => value.objectId }) ?? -1
        let symbol = node.symbol.map({ value => Int64(value.symbolId.raw) }) ?? -1
        let binding = node.symbol.flatMap({ value => value.target }).map({ target => target.objectId }) ?? -1
        let target = node.GetTarget().map({ value => value.objectId }) ?? -1
        let attrs = node.GetAttrs().GetRawAttrs()
        var row = "${node.objectId}:${ty}:${attrs[0]}:${attrs[1]}:${target}:${symbol}:${binding}:${node.visitedByWalkerID}"
        if (let Some(expr) <- (node as Expr)) {
            let rewrite = expr.desugarExpr.map({ value => value.objectId }) ?? -1
            let mapped = expr.mapExpr.map({ value => value.objectId }) ?? -1
            row += ":${rewrite}:${mapped}"
        }
        if (let Some(call) <- (node as CallExpr)) {
            let resolved = call.resolvedFunction.map({ value => value.objectId }) ?? -1
            row += ":${resolved}:${call.desugarArgs.isSome()}"
        }
        if (let Some(body) <- (node as FuncBody)) {
            row += ":${body.retType.map({ ret => ret.objectId }) ?? -1}:${body.capturedVars.size}"
        }
        facts.add(row)
        VisitAction.WALK_CHILDREN
    })
    return facts.toArray()
}

@Test
public class BodyTypeckResultsTest {
    @TestCase
    public func parallelBodySemaPublishesPersistentFactsBeforeReplay(): Unit {
        let code = """
            package bodyoverlay

            public func accept(value!: Int64): Int64 { value }
            public func probe(input: Int64): Int64 {
                let identity = { n: Int64 => n }
                accept(value: identity(input))
            }
            """
        let parsed: Array<Option<FuncDecl>> = [None]
        let packageUnderTest: Array<Option<Package>> = [None]
        let clones = [-1]
        let checkedBeforeApply = [false]
        let observer = BodySemaObserver({ pkg, ctx, slots =>
            let decl = FindBody(pkg, "probe")
            parsed[0] = Some(decl)
            @Assert(pkg.semaTable.isNone())
            packageUnderTest[0] = Some(pkg)
            clones[0] = ASTCloner.GetCloneCount()
            let base = Int64(ctx.GetNodeId(decl).raw)
            let slot = slots[base]
            @Assert(slot >= 0)
            let next = [base]
            let args = [0]
            let lambdas = [0]
            WalkBodySyntax(decl, { node: Node =>
                @Assert(Int64(ctx.GetNodeId(node).raw), next[0])
                @Assert(slots[next[0]], slot)
                if (node is FuncArg) { args[0]++ }
                if (node is LambdaExpr) { lambdas[0]++ }
                next[0]++
                VisitAction.WALK_CHILDREN
            })
            @Expect(args[0], 2)
            @Expect(lambdas[0], 1)
        }, { checked, deferred =>
            @Assert(checked, 2)
            @Assert(deferred, 0)
            @Expect(ASTCloner.GetCloneCount() - clones[0], 0)
            let root = parsed[0].getOrThrow()
            let storage = packageUnderTest[0].getOrThrow().semaTable.getOrThrow()
            let call = (root.funcBody.getOrThrow().body.getOrThrow().body[1] as CallExpr).getOrThrow()
            let info = storage.GetCallInfo(call).getOrThrow()
            @Expect(call.TyKind(), TypeKind.TYPE_INT64)
            @Expect(refEq(call.GetTy().getOrThrow(), storage.GetTy(call).getOrThrow()))
            @Expect(refEq(call.resolvedFunction.getOrThrow(), info.resolvedFunction.getOrThrow()))
            @Expect(call.callKind == info.callKind)
            let argument = call.args[0]
            @Expect(refEq(argument.symbol.flatMap { value => value.target }.getOrThrow(),
                storage.GetSymbolTarget(argument).getOrThrow()))
            checkedBeforeApply[0] = true
        })
        let result = WithBodySemaObserver<TestCompileResult>(observer, { =>
            CompileResolverSource(code, jobs: 8u64, stage: CompileStage.SEMA)
        })
        @Assert(checkedBeforeApply[0])
        let root = parsed[0].getOrThrow()
        let block = root.funcBody.getOrThrow().body.getOrThrow()
        let call = (block.body[1] as CallExpr).getOrThrow()
        let closure = ((block.body[0] as VarDecl).getOrThrow().initializer.getOrThrow() as LambdaExpr).getOrThrow()
        let fieldsWerePublished = result.ok && root == FindResolverDecl(result, "probe") &&
            root.TestAttr(Attribute.IS_CHECK_VISITED) && call.TyKind() == TypeKind.TYPE_INT64 &&
            call.resolvedFunction.isSome() && call.args[0].symbol.flatMap({ symbol => symbol.target }).isSome() &&
            Ty.IsTyCorrect(closure.funcBody.getOrThrow().retType.getOrThrow().GetTy())
        @Expect(fieldsWerePublished)
    }

    @TestCase
    public func parallelBodySemaDeferDiscardsSideTableCleanly(): Unit {
        let code = """
            package bodydefer

            public func probe(input: Int64): Int64 {
                let first = input + 1
                const (left, right) = (2, 3)
                first + left + right
            }
            """
        let frozen: Array<Array<String>> = [[]]
        let parsed: Array<Option<FuncDecl>> = [None]
        let checkedBeforeApply = [false]
        let forcedDiscard = [false]
        let observer = BodySemaObserver({ pkg, _, _ =>
            let decl = FindBody(pkg, "probe")
            parsed[0] = Some(decl)
            frozen[0] = FrozenBody(decl)
        }, { checked, deferred =>
            @Assert(checked, 0)
            @Assert(deferred, 1)
            @Expect(FrozenBody(parsed[0].getOrThrow()), frozen[0])
            checkedBeforeApply[0] = true
        }, deferAfterCheck: { decl =>
            let discard = decl.identifier.Val() == "probe"
            if (discard) { forcedDiscard[0] = true }
            discard
        })
        let parallel = WithBodySemaObserver<TestCompileResult>(observer, { =>
            CompileResolverSource(code, jobs: 8u64, stage: CompileStage.SEMA)
        })
        let serial = CompileResolverSource(code, jobs: 1u64, stage: CompileStage.SEMA)
        @Assert(forcedDiscard[0] && checkedBeforeApply[0] && parallel.ok && serial.ok)
        let actual = parsed[0].getOrThrow()
        let expected = (FindResolverDecl(serial, "probe") as FuncDecl).getOrThrow()
        @Expect(actual == FindResolverDecl(parallel, "probe"))
        @Expect(actual.ToString(), expected.ToString())
        let block = actual.funcBody.getOrThrow().body.getOrThrow()
        @Expect(actual.TestAttr(Attribute.IS_CHECK_VISITED) && block.TyKind() == TypeKind.TYPE_INT64)
    }

    @TestCase
    public func parallelBodySemaFlatOwnerTableRejectsForeignWrite(): Unit {
        let pkg = Package("ownership")
        let file = File()
        let own = VarDecl()
        let foreignNode = VarDecl()
        file.decls.add(own)
        file.decls.add(foreignNode)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let base = Int64(ctx.GetNodeId(own).raw)
        let slots = Array<Int32>(ctx.GetAssignedNodeCount(), repeat: -1)
        slots[base] = 0
        slots[Int64(ctx.GetNodeId(foreignNode).raw)] = 1
        // Include the foreign node in the numeric range deliberately. The
        // slot entry still makes it ineligible for this worker's writes.
        let nodes = ctx.GetPackageSemaNodes(pkg)
        let table = ctx.AttachPackageSemaTable(nodes, slots, 2)
        let results = BodyTypeckResults(own, base, 2, 0, slots)
        let rejected = [false]
        table.RunBodyWorkers({ =>
            try (guard = table.BeginSlotWrite(0)) {
                results.Run<Unit>({ =>
                    own.EnableAttr(Attribute.IS_CAPTURE)
                    try {
                        foreignNode.EnableAttr(Attribute.IS_CAPTURE)
                    } catch (_: ForeignBodyWriteException) {
                        rejected[0] = true
                    }
                })
            }
        })
        @Expect(rejected[0] && !foreignNode.TestAttr(Attribute.IS_CAPTURE))
    }
    @TestCase
    public func lambdaRetryPreservesMultiIndexCommaThroughWorkerDefer(): Unit {
        let code = """
            package lambdaretry

            public class Grid {
                public operator func [](i: Int64, j: Int64): Int64 { i + j }
            }

            public func probe(a: Grid, i: Int64, j: Int64): Int64 {
                let read: () -> Int64 = { => a[i, j] }
                const (left, right) = (2, 3)
                read() + left + right
            }
            """
        let parsed: Array<Option<SubscriptExpr>> = [None]
        let comma = [Position()]
        let observedDefer = [false]
        let observer = BodySemaObserver({ pkg, _, _ =>
            let decl = FindBody(pkg, "probe")
            WalkBodySyntax(decl, { node: Node =>
                if (let Some(subscript) <- (node as SubscriptExpr)) {
                    @Assert(subscript.indexExprs.size, 2)
                    @Assert(subscript.commaPos.size, 1)
                    parsed[0] = Some(subscript)
                    comma[0] = subscript.commaPos[0]
                }
                VisitAction.WALK_CHILDREN
            })
            @Assert(parsed[0].isSome())
        }, { _, deferred =>
            @Expect(deferred, 1)
            let subscript = parsed[0].getOrThrow()
            @Assert(subscript.commaPos.size, 1)
            @Expect(subscript.commaPos[0], comma[0])
            observedDefer[0] = true
        }, deferAfterCheck: { decl => decl.identifier.Val() == "probe" })
        let result = WithBodySemaObserver<TestCompileResult>(observer, { =>
            CompileResolverSource(code, jobs: 8u64, stage: CompileStage.SEMA)
        })
        @Assert(result.ok && observedDefer[0])
        let subscript = parsed[0].getOrThrow()
        @Assert(subscript.commaPos.size, 1)
        @Expect(subscript.commaPos[0], comma[0])
        @Expect(subscript.commaPos[0].fileID, comma[0].fileID)
        @Expect(subscript.TyKind(), TypeKind.TYPE_INT64)
    }

    @TestCase
    public func twoWorkersReplaceIdealTypesInTheSameNonInternedComposite(): Unit {
        let tm = TypeManager()
        let ideal = TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_INT)
        let inner = ArrayTy(ideal, 1u64)
        let nested = ArrayTy(inner, 2u64)
        let shared = TupleTy([nested, ideal], isClosureTy: true)
        @Assert(shared.tyId == TyId.INVALID && nested.tyId == TyId.INVALID)
        let pkg = Package("ideal")
        let file = File()
        let left = VarDecl()
        let right = VarDecl()
        for (decl in [left, right]) {
            decl.SetTy(shared)
            file.decls.add(decl)
        }
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let firstId = Int64(ctx.GetNodeId(left).raw)
        let secondId = Int64(ctx.GetNodeId(right).raw)
        let slots = Array<Int32>(ctx.GetAssignedNodeCount(), repeat: -1)
        slots[firstId] = 0
        slots[secondId] = 1
        let start = Barrier(2)
        let staged = Barrier(3)
        let release = Barrier(3)
        let unchanged = [false]
        let replacements: Array<Option<Ty>> = [None, None]

        let replace = { node: VarDecl, id: Int64, slot: Int32 =>
            let worker = tm.ForkForBodyLight(UInt64(slot))
            let results = BodyTypeckResults(node, id, 1, slot, slots)
            results.Run<Ty>({ =>
                start.wait()
                try {
                    worker.ReplaceIdealTy(node.GetTy().getOrThrow())
                } finally {
                    staged.wait()
                    release.wait()
                }
            })
        }
        WithParallelBodySema({ =>
            let first = spawn { replace(left, firstId, 0) }
            let second = spawn { replace(right, secondId, 1) }
            staged.wait()
            try {
                unchanged[0] = refEq(shared.typeArgs[0], nested) && refEq(shared.typeArgs[1], ideal) &&
                    refEq(nested.typeArgs[0], inner) && refEq(inner.typeArgs[0], ideal)
            } finally {
                release.wait()
                try { replacements[0] = Some(first.get()) } finally { replacements[1] = Some(second.get()) }
            }
        })
        @Expect(unchanged[0])
        @Expect(refEq(shared.typeArgs[0], nested) && refEq(shared.typeArgs[1], ideal))
        @Expect(refEq(nested.typeArgs[0], inner) && refEq(inner.typeArgs[0], ideal))
        for (replacement in replacements) {
            let tuple = (replacement.getOrThrow() as TupleTy).getOrThrow()
            @Expect(!refEq(tuple, shared) && tuple.isClosureTy)
            let array = (tuple.typeArgs[0] as ArrayTy).getOrThrow()
            @Expect(!refEq(array, nested) && array.dims == 2u64)
            let element = (array.typeArgs[0] as ArrayTy).getOrThrow()
            @Expect(!refEq(element, inner) && element.dims == 1u64)
            @Expect(element.typeArgs[0].kind, TypeKind.TYPE_INT64)
            @Expect(tuple.typeArgs[1].kind, TypeKind.TYPE_INT64)
        }
    }

    @TestCase
    public func checkInstDupSuperInterfacesMemoParityAcrossRepeatedInstantiations(): Unit {
        let code = """
            package dupmemo

            public interface I<T> {}
            public class Good<T> <: I<T> {
                public init() {}
            }
            public class Bad<A, B> <: I<A> & I<B> {
                public init() {}
            }
            public func probe(): Unit {
                let g1: Good<Int64> = Good<Int64>()
                let g2: Good<Int64> = Good<Int64>()
                let g3: Good<Int64> = Good<Int64>()
                let b1: Bad<Int64, Int64> = Bad<Int64, Int64>()
                let b2: Bad<Int64, Int64> = Bad<Int64, Int64>()
                let b3: Bad<Int64, Int64> = Bad<Int64, Int64>()
                let _ = (g1, g2, g3, b1, b2, b3)
            }
            """
        let serial = CompileResolverSource(code, jobs: 1u64, stage: CompileStage.SEMA)
        let parallel = CompileResolverSource(code, jobs: 8u64, stage: CompileStage.SEMA)
        @Assert(!serial.ok && !parallel.ok)
        let serialCount = serial.diag.GetErrorCount()
        let parallelCount = parallel.diag.GetErrorCount()
        // Every repeated Bad<Int64, Int64> type & expr site must still be diagnosed despite memoization.
        @Expect(serialCount >= 6u64)
        @Expect(parallelCount, serialCount)
        // PackageSemaTable must be detached after CheckPackageBodies completes.
        @Expect(RequireFirstPackage(parallel).semaTable.isNone())
    }

    @TestCase
    public func parallelPostTypeCheckAndDetachDeterministicAcrossFiles(): Unit {
        let dir = ResolverTestTempDir() + "/posttc-" + GenerateRandomHexString()
        let _ = FileUtil.CreateDirs(dir + "/")
        let sources: Array<(String, String)> = [
            ("f0.cj", """
                package posttc
                @Deprecated["use newApi"]
                public func oldApi(): Int64 { 1 }
                public func f0(): Int64 {
                    var x = 1
                    func cap(): Int64 { x }
                    func trans(): Int64 { cap() }
                    let _ = trans
                    oldApi()
                }
                """),
            ("f1.cj", """
                package posttc
                public func f1(): Int64 {
                    let a: Int8 = 200
                    a
                }
                """),
            ("f2.cj", """
                package posttc
                public class C2 {
                    public let v: Int64
                    public init() { this(1) }
                    public init(x: Int64) { v = x }
                }
                public func f2(): Int64 { C2().v + oldApi() }
                """),
            ("f3.cj", """
                package posttc
                public func f3(): Int64 {
                    var y = 2
                    let lam = { => y }
                    let _ = lam
                    let b: UInt8 = 300
                    Int64(b)
                }
                """),
            ("f4.cj", """
                package posttc
                public func f4(): Int64 { 42 }
                """),
            ("f5.cj", """
                package posttc
                public func f5(): Int64 { f4() + oldApi() }
                """)
        ]
        let paths = ArrayList<String>()
        for ((name, src) in sources) {
            let p = dir + "/" + name
            let _ = FileUtil.WriteToFile(p, src)
            paths.add(p)
        }
        let runWithJobs = { jobs: UInt64 =>
            let invocation = CompilerInvocation()
            let opts = invocation.globalOptions
            let home = getVariable("CANGJIE_HOME").getOrThrow()
            opts.cangjieHome = home
            opts.executablePath = home + "/bin/cjc"
            opts.host = HostTripleInfo()
            opts.target = HostTripleInfo()
            opts.jobs.hasValue = true
            opts.jobs.value = jobs
            for (p in paths) { opts.srcFiles.add(p) }
            opts.outputMode = OutputMode.STATIC_LIB
            opts.output = dir + "/out_${jobs}.a"
            opts.disableCodeGen = true
            opts.optimizationLevel = OptimizationLevel.O2
            opts.SetCompilationCachedPath()
            opts.UpdateCachedDirName("posttc_${jobs}")
            let diag = DiagnosticEngine()
            let instance = CompilerInstance(invocation, diag)
            instance.buildTrie = false
            let ok = instance.Compile(stage: CompileStage.SEMA)
            (ok, diag, instance)
        }
        let (_, serialDiag, serialInst) = runWithJobs(1u64)
        let (_, parallelDiag, parallelInst) = runWithJobs(8u64)
        @Expect(parallelDiag.GetErrorCount(), serialDiag.GetErrorCount())
        @Expect(parallelDiag.GetWarningCount(), serialDiag.GetWarningCount())
        @Expect(serialDiag.GetErrorCount() > 0u64)
        @Expect(parallelInst.GetSourcePackages()[0].semaTable.isNone())
        @Expect(serialInst.GetSourcePackages()[0].semaTable.isNone())
    }
}
