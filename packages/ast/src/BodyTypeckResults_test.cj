package cjcj::ast

import cjcj::basic.INVALID_POSITION
import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class BodyTypeckResultsStorageTest {
    @TestCase
    public func clearingSubrangeDropsDenseAndSparseEdits(): Unit {
        let pkg = Package("storage")
        let file = File()
        let root = VarDecl()
        let parsed = RefExpr()
        root.initializer = Some(parsed)
        parsed.ref.targets.add(Some(root))
        pkg.files.add(file)
        file.decls.add(root)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let base = Int64(ctx.GetNodeId(root).raw)
        let child = Int64(ctx.GetNodeId(parsed).raw)
        let slots = Array<Int32>(ctx.GetAssignedNodeCount(), repeat: 0)
        let result = BodyTypeckResults(root, base, child - base + 1, 0, slots)
        let mark = parsed.visitedByWalkerID
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        WithParallelBodySema({ =>
            result.Run<Unit>({ =>
                root.EnableAttr(Attribute.IS_CHECK_VISITED)
                parsed.EnableAttr(Attribute.IS_CAPTURE)
                parsed.SetTy(ty)
                parsed.ref.target = Some(root)
                parsed.ref.targets.clear()
                let _ = Walker(parsed).Walk()
                @Expect(parsed.TestAttr(Attribute.IS_CAPTURE) && parsed.ref.target.isSome())
                @Expect(parsed.ref.targets.isEmpty())
                @Expect(parsed.TyKind(), TypeKind.TYPE_INT64)
                result.ClearRange(child, child + 1)
                @Expect(!parsed.TestAttr(Attribute.IS_CAPTURE) && parsed.ref.target.isNone())
                @Expect(parsed.ref.targets.size, 1)
                @Expect(parsed.TyKind(), TypeKind.TYPE_INITIAL)
            })
        })
        @Expect(!root.TestAttr(Attribute.IS_CHECK_VISITED))
        result.ApplyToAST()
        @Expect(root.TestAttr(Attribute.IS_CHECK_VISITED))
        @Expect(!parsed.TestAttr(Attribute.IS_CAPTURE) && parsed.ref.target.isNone())
        @Expect(parsed.ref.targets.size, 1)
        @Expect(parsed.visitedByWalkerID, mark)
    }

    @TestCase
    public func numericLiteralEditsPreserveOverflowState(): Unit {
        let pkg = Package("literal")
        let file = File()
        let decl = VarDecl()
        let literal = LitConstExpr()
        literal.constNumValue.asInt = IntLiteral(300i64, TypeKind.TYPE_INT8, true, max: true)
        decl.initializer = Some(literal)
        file.decls.add(decl)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let id = Int64(ctx.GetNodeId(literal).raw)
        let slots = Array<Int32>(ctx.GetAssignedNodeCount(), repeat: 0)
        let result = BodyTypeckResults(literal, id, 1, 0, slots)

        WithParallelBodySema({ =>
            result.Run<Unit>({ =>
                literal.constNumValue.asInt.SetSaturatingValue()
                @Expect(literal.constNumValue.asInt.`Int64`(), 127)
            })
        })
        @Expect(literal.constNumValue.asInt.`Int64`(), 300)
        result.ApplyToAST()
        @Expect(literal.constNumValue.asInt.`Int64`(), 127)
    }
    @TestCase
    public func clearFuncBodyPreservesCapturedVarsHandleAcrossCommitAndDefer(): Unit {
        let ctx = ASTContext(Package("captured"))
        let body = FuncBody()
        ctx.AssignNodeId(body)
        let capture = RefExpr()
        body.AddCapturedVar(capture)
        let saved = body.capturedVars
        let slots: Array<Int32> = [0]
        let deferred = BodyTypeckResults(body, 0, 1, 0, slots)
        let committed = BodyTypeckResults(body, 0, 1, 0, slots)

        WithParallelBodySema({ =>
            var rejected = false
            try {
                deferred.Run<Unit>({ =>
                    body.Clear()
                    @Expect(body.capturedVars.isEmpty())
                    RequirePrivateBodySyntax(body)
                })
            } catch (_: ForeignBodyWriteException) {
                rejected = true
            }
            @Assert(rejected)
            committed.Run<Unit>({ =>
                body.Clear()
                @Expect(body.capturedVars.isEmpty())
            })
        })
        @Expect(refEq(saved, body.capturedVars))
        @Assert(saved.size, 1)
        @Expect(refEq(saved[0], capture))

        committed.ApplyToAST()
        @Expect(refEq(saved, body.capturedVars))
        @Expect(saved.isEmpty())
    }

    @TestCase
    public func workerRejectsMutableCapturesOfPreexistingUnassignedBody(): Unit {
        let body = FuncBody()
        let captured = RefExpr()
        body.AddCapturedVar(captured)
        let saved = body.capturedVars
        let ctx = ASTContext(Package("captured"))
        let root = RefExpr()
        ctx.AssignNodeId(root)
        let results = BodyTypeckResults(root, 0, 1, 0, [0i32])

        WithParallelBodySema({ =>
            var rejected = false
            try {
                results.Run<Unit>({ => body.capturedVars.clear() })
            } catch (_: ForeignBodyWriteException) { rejected = true }
            @Expect(rejected)
        })
        @Expect(refEq(saved, body.capturedVars))
        @Assert(saved.size, 1)
        @Expect(refEq(saved[0], captured))
    }

    @TestCase
    public func applyingBodyDeltaTwiceRejectsSecondPublication(): Unit {
        let ctx = ASTContext(Package("publication"))
        let expr = RefExpr()
        ctx.AssignNodeId(expr)
        let original = expr.instTys
        original.add(PrimitiveTy(TypeKind.TYPE_INT32))
        let replacement = PrimitiveTy(TypeKind.TYPE_INT64)
        let slots: Array<Int32> = [0]
        let results = BodyTypeckResults(expr, 0, 1, 0, slots)
        WithParallelBodySema({ =>
            results.Run<Unit>({ =>
                expr.ClearInstantiationTypes()
                expr.instTys.add(replacement)
            })
        })
        let delta = results.Seal()
        delta.ApplyToAST()
        let installed = expr.instTys
        @Expect(original.isEmpty())
        @Expect(!refEq(original, installed))

        var rejected = false
        try { delta.ApplyToAST() } catch (_: IllegalStateException) { rejected = true }
        @Expect(rejected)
        @Expect(refEq(installed, expr.instTys))
        @Assert(installed.size, 1)
        @Expect(refEq(installed[0], replacement))
    }

    @TestCase
    public func twoWorkersKeepRetainedListsPrivateUntilCommitOrDefer(): Unit {
        let ctx = ASTContext(Package("retained"))
        let left = RefExpr()
        let right = RefExpr()
        let roots = [left, right]
        let oldTypes = [left.instTys, right.instTys]
        let oldTargets = [left.ref.targets, right.ref.targets]
        let integer = PrimitiveTy(TypeKind.TYPE_INT64)
        let replacement = PrimitiveTy(TypeKind.TYPE_INT32)
        for (i in 0..roots.size) {
            ctx.AssignNodeId(roots[i])
            oldTypes[i].add(integer)
            oldTargets[i].add(None)
        }
        let slots: Array<Int32> = [0, 1]
        let staged = Barrier(3)
        let release = Barrier(3)
        let privateViewsCleared = [false, false]
        let committed: Array<Option<BodyTypeckDelta>> = [None]
        let deferred = [false]
        let observedBacking = [false]
        let rejectedPublication = [false, false]
        let unpublished = BodyTypeckResults(left, 0, 1, 0, slots)
        let sealed = BodyTypeckResults(left, 0, 1, 0, slots).Seal()

        let runWorker = { i: Int64, results: BodyTypeckResults =>
            results.Run<Unit>({ =>
                let node = roots[i]
                try {
                    let types = node.instTys
                    let targets = node.ref.targets
                    types.add(replacement)
                    targets.add(None)
                    node.Clear()
                    privateViewsCleared[i] = types.isEmpty() && targets.isEmpty() &&
                        !node.HasInstantiationTypes() && !node.ref.HasTargets()
                    node.instTys.add(replacement)
                    node.ref.targets.add(Some(VarDecl()))
                } finally {
                    staged.wait()
                    release.wait()
                }
                if (i == 1) { RequirePrivateBodySyntax(left) }
            })
        }

        WithParallelBodySema({ =>
            let first = spawn {
                let results = BodyTypeckResults(left, 0, 1, 0, slots)
                runWorker(0, results)
                results.Seal()
            }
            let second = spawn {
                let results = BodyTypeckResults(right, 1, 1, 1, slots)
                try {
                    runWorker(1, results)
                    false
                } catch (_: ForeignBodyWriteException) {
                    true
                }
            }
            staged.wait()
            try {
                observedBacking[0] = oldTypes[0].size == 1 && oldTypes[1].size == 1 &&
                    refEq(oldTypes[0][0], integer) && refEq(oldTypes[1][0], integer) &&
                    oldTargets[0].size == 1 && oldTargets[1].size == 1 &&
                    refEq(left.instTys, oldTypes[0]) && refEq(right.instTys, oldTypes[1])
                try { unpublished.ApplyToAST() } catch (_: IllegalStateException) { rejectedPublication[0] = true }
                try { sealed.ApplyToAST() } catch (_: IllegalStateException) { rejectedPublication[1] = true }
            } finally {
                release.wait()
                try { committed[0] = Some(first.get()) } finally { deferred[0] = second.get() }
            }
        })

        @Expect(privateViewsCleared[0] && privateViewsCleared[1])
        @Expect(observedBacking[0])
        @Expect(rejectedPublication[0] && rejectedPublication[1])
        @Expect(deferred[0])
        committed[0].getOrThrow().ApplyToAST()
        @Expect(oldTypes[0].isEmpty() && oldTargets[0].isEmpty())
        @Expect(left.instTys.size == 1 && refEq(left.instTys[0], replacement))
        @Expect(left.ref.targets.size == 1 && left.ref.targets[0].isSome())
        @Expect(refEq(right.instTys, oldTypes[1]) && refEq(right.ref.targets, oldTargets[1]))
        @Expect(right.instTys.size == 1 && refEq(right.instTys[0], integer))
        @Expect(right.ref.targets.size == 1 && right.ref.targets[0].isNone())
        right.Clear()
        @Expect(oldTypes[1].isEmpty() && oldTargets[1].isEmpty())
    }

    @TestCase
    public func symbolsSharingAnOwnerHaveIndependentTargets(): Unit {
        let ctx = ASTContext(Package("symbols"))
        let owner = RefExpr()
        ctx.AssignNodeId(owner)
        let first = Symbol("first", node: Some(owner))
        let second = Symbol("second", node: Some(owner))
        let a = VarDecl()
        let b = VarDecl()
        let results = BodyTypeckResults(owner, 0, 1, 0, [0i32])
        WithParallelBodySema({ =>
            results.Run<Unit>({ =>
                first.target = Some(a)
                @Expect(second.target.isNone())
                second.target = Some(b)
                @Expect(first.target == Some(a))
                @Expect(second.target == Some(b))
            })
        })
        @Expect(first.target.isNone() && second.target.isNone())
        results.ApplyToAST()
        @Expect(first.target == Some(a))
        @Expect(second.target == Some(b))
    }

    @TestCase
    public func handlersSharingACommandPatternHaveIndependentResults(): Unit {
        let ctx = ASTContext(Package("handlers"))
        let pattern = WildcardPattern()
        ctx.AssignNodeId(pattern)
        let first = Handler()
        let second = Handler()
        first.commandPattern = Some(pattern)
        second.commandPattern = Some(pattern)
        let a = PrimitiveTy(TypeKind.TYPE_INT64)
        let b = PrimitiveTy(TypeKind.TYPE_FLOAT64)
        let results = BodyTypeckResults(pattern, 0, 1, 0, [0i32])
        WithParallelBodySema({ =>
            results.Run<Unit>({ =>
                first.commandResultTy = Some(a)
                @Expect(second.commandResultTy.isNone())
                second.commandResultTy = Some(b)
                @Expect(refEq(first.commandResultTy.getOrThrow(), a))
                @Expect(refEq(second.commandResultTy.getOrThrow(), b))
            })
        })
        @Expect(first.commandResultTy.isNone() && second.commandResultTy.isNone())
        results.ApplyToAST()
        @Expect(refEq(first.commandResultTy.getOrThrow(), a))
        @Expect(refEq(second.commandResultTy.getOrThrow(), b))
    }

    @TestCase
    public func recoveryDefersBeforeDetachingAnExistingRewrite(): Unit {
        let ctx = ASTContext(Package("recovery"))
        let original = CallExpr()
        let rewrite = CallExpr()
        let member = MemberAccess()
        let receiver = RefExpr()
        member.field = SrcIdentifier("()", INVALID_POSITION, INVALID_POSITION, false)
        member.baseExpr = Some(receiver)
        rewrite.baseFunc = Some(member)
        rewrite.args.add(FuncArg())
        original.desugarExpr = Some(rewrite)
        ctx.AssignNodeId(original)
        ctx.AssignNodeId(rewrite)
        ctx.AssignNodeId(member)
        let results = BodyTypeckResults(original, 0, 3, 0, [0i32, 0i32, 0i32])
        let deferred = [false]
        WithParallelBodySema({ =>
            try {
                results.Run<Unit>({ => RecoverToCallExpr(original) })
            } catch (_: ForeignBodyWriteException) {
                deferred[0] = true
            }
            @Expect(rewrite.args.size, 1)
            @Expect(refEq(member.baseExpr.getOrThrow(), receiver))
        })
        @Expect(deferred[0])
        @Expect(refEq(original.desugarExpr.getOrThrow(), rewrite))
        RecoverToCallExpr(original)
        @Expect(rewrite.args.isEmpty() && member.baseExpr.isNone() && original.desugarExpr.isNone())
    }
}
