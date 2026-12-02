package cjcj::sema.resolver_tests

import cjcj::ast.*
import cjcj::compiler_unittest.TestCompileResult
import cjcj::frontend.CompileStage
import cjcj::sema.TypeCheckExpr.{BodySemaObserver, WithBodySemaObserver}
import std.collection.ArrayList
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
    public func parallelBodySemaZeroAstCloneAndReadOnlyParsedNodes(): Unit {
        let code = """
            package bodyoverlay

            public func accept(value!: Int64): Int64 { value }
            public func probe(input: Int64): Int64 {
                let identity = { n: Int64 => n }
                accept(value: identity(input))
            }
            """
        let parsed: Array<Option<FuncDecl>> = [None]
        let frozen: Array<Array<String>> = [[]]
        let clones = [-1]
        let checkedBeforeApply = [false]
        let observer = BodySemaObserver({ pkg, ctx, slots =>
            let decl = FindBody(pkg, "probe")
            parsed[0] = Some(decl)
            frozen[0] = FrozenBody(decl)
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
            @Expect(FrozenBody(parsed[0].getOrThrow()), frozen[0])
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
        let observer = BodySemaObserver({ pkg, _, _ =>
            let decl = FindBody(pkg, "probe")
            parsed[0] = Some(decl)
            frozen[0] = FrozenBody(decl)
        }, { checked, deferred =>
            @Assert(checked, 0)
            @Assert(deferred, 1)
            @Expect(FrozenBody(parsed[0].getOrThrow()), frozen[0])
            checkedBeforeApply[0] = true
        })
        let parallel = WithBodySemaObserver<TestCompileResult>(observer, { =>
            CompileResolverSource(code, jobs: 8u64, stage: CompileStage.SEMA)
        })
        let serial = CompileResolverSource(code, jobs: 1u64, stage: CompileStage.SEMA)
        @Assert(checkedBeforeApply[0] && parallel.ok && serial.ok)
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
        let results = BodyTypeckResults(own, base, 2, 0, slots)
        let rejected = [false]
        WithParallelBodySema({ =>
            results.Run<Unit>({ =>
                own.EnableAttr(Attribute.IS_CAPTURE)
                try {
                    foreignNode.EnableAttr(Attribute.IS_CAPTURE)
                } catch (_: ForeignBodyWriteException) {
                    rejected[0] = true
                }
            })
        })
        @Expect(rejected[0] && !foreignNode.TestAttr(Attribute.IS_CAPTURE))
    }
}
