package cjcj::ast

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::lex.TokenKind

private class CustomKindExpr <: Expr {
    public init() {
        super(ASTKind.NODE)
    }
}

private class CustomKindDecl <: Decl {
    public init() {
        super(ASTKind.NODE)
    }
}

@Test
public class WalkerFastPathTest {
    @TestCase
    public func nodeFamilyTracksOpenExprAndDeclSubclassesRegardlessOfAstKind(): Unit {
        let plain = Node()
        let customExpr = CustomKindExpr()
        let desugared = LitConstExpr()
        customExpr.desugarExpr = Some(desugared)

        let customDecl = CustomKindDecl()
        let anno = Annotation("TestAnno", CUSTOM, INVALID_POSITION)
        customDecl.annotations.add(anno)

        @Expect(plain.nodeFamily, 0u8)
        @Expect(customExpr.nodeFamily, 1u8)
        @Expect(customDecl.nodeFamily, 2u8)

        let visitedExpr = ArrayList<Int64>()
        let _ = Walker(customExpr, visitPre: { n: Node =>
            visitedExpr.add(n.objectId)
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(visitedExpr.size, 2)
        @Expect(visitedExpr[0], customExpr.objectId)
        @Expect(visitedExpr[1], desugared.objectId)

        let visitedDecl = ArrayList<Int64>()
        let _ = Walker(customDecl, visitPre: { n: Node =>
            visitedDecl.add(n.objectId)
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(visitedDecl.size, 2)
        @Expect(visitedDecl[0], customDecl.objectId)
        @Expect(visitedDecl[1], anno.objectId)
    }

    @TestCase
    public func ordinalDispatchWalksModifiersAnnotationsTypeArgsAndDesugarOrder(): Unit {
        let fn = FuncDecl()
        let anno = Annotation("Fast", CUSTOM, INVALID_POSITION)
        let modPub = Modifier(TokenKind.PUBLIC, INVALID_POSITION)
        let modOpen = Modifier(TokenKind.OPEN, INVALID_POSITION)
        fn.annotations.add(anno)
        fn.modifiers.add(modPub)
        fn.modifiers.add(modOpen)

        let body = FuncBody()
        let block = Block()
        let call = CallExpr()
        let callee = MemberAccess()
        let baseRef = RefExpr()
        let tyArg1 = RefType()
        let tyArg2 = PrimitiveType()
        baseRef.typeArguments.add(tyArg1)
        callee.baseExpr = Some(baseRef)
        callee.typeArguments.add(tyArg2)
        call.baseFunc = Some(callee)
        let arg = FuncArg()
        let lit = LitConstExpr()
        arg.expr = Some(lit)
        call.args.add(arg)

        let desugaredBin = BinaryExpr()
        let desugarReplacement = LitConstExpr()
        desugaredBin.leftExpr = Some(LitConstExpr())
        desugaredBin.rightExpr = Some(LitConstExpr())
        desugaredBin.desugarExpr = Some(desugarReplacement)

        block.body.add(call)
        block.body.add(desugaredBin)
        body.body = Some(block)
        fn.funcBody = Some(body)

        // Duplicate modifier visits are deliberately allowed (`curNode.astKindIndex == 1u8`).
        let sharedMod = Modifier(TokenKind.STATIC, INVALID_POSITION)
        fn.modifiers.add(sharedMod)
        fn.modifiers.add(sharedMod)

        let seen = ArrayList<Int64>()
        let _ = Walker(fn, visitPre: { n: Node =>
            seen.add(n.objectId)
            VisitAction.WALK_CHILDREN
        }).Walk()

        // Both occurrences of sharedMod must be visited, while desugaredBin walks desugarReplacement
        // and skips its raw left/right children when walkExprDesugar is true.
        var sharedModCount: Int64 = 0
        var sawReplacement = false
        var sawRawLeft = false
        for (id in seen) {
            if (id == sharedMod.objectId) { sharedModCount++ }
            if (id == desugarReplacement.objectId) { sawReplacement = true }
            if (id == desugaredBin.leftExpr.getOrThrow().objectId) { sawRawLeft = true }
        }
        @Expect(sharedModCount, 2)
        @Expect(sawReplacement, true)
        @Expect(sawRawLeft, false)
        @Expect(seen[0], fn.objectId)
        @Expect(seen[1], anno.objectId)
        @Expect(seen[2], modPub.objectId)
    }

    @TestCase
    public func walkerReusedInsideBodyResultsAndColdFieldReadsRespectScratchIsolation(): Unit {
        let pkg = Package("fastpath_body")
        let file = File()
        let decl = VarDecl()
        let call = CallExpr()
        let callee = MemberAccess()
        let baseRef = RefExpr()
        callee.baseExpr = Some(baseRef)
        call.baseFunc = Some(callee)
        decl.initializer = Some(call)
        file.decls.add(decl)
        pkg.files.add(file)

        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let nodes = ctx.GetPackageSemaNodes(pkg)
        let declId = Int64(decl.nodeId.raw)
        let count = nodes.size - declId
        let slots = Array<Int32>(nodes.size, { i => if (i < declId) { PackageSemaTable.SERIAL_SLOT } else { 0i32 } })
        let table = ctx.AttachPackageSemaTable(nodes, slots, 1)

        // Construct walker BEFORE entering WithParallelBodySema / BodyTypeckResults.Run:
        // Walk() must snapshot CurrentBodyResults() at Walk entry, not stale init time.
        let prebuiltWalker = Walker(decl)
        let initialCallMark = call.visitedByWalkerID
        let results = BodyTypeckResults(decl, declId, count, 0i32, slots)

        table.RunBodyWorkers({ =>
            let worker = spawn {
                try (guard = table.BeginSlotWrite(0i32)) {
                    results.Run<Unit>({ =>
                        // Unedited cold fields return None via MayHaveColdEdit fast path.
                        @Expect(baseRef.GetTypeArgumentsOrNone().isNone())
                        @Expect(call.GetDefaultArgsOrNone().isNone())
                        @Expect(callee.GetTargetsOrNone().isNone())
                        @Expect(callee.GetFoundUpperBoundMapOrNone().isNone())

                        // Mutating cold fields marks coldDuringWorkers and becomes visible to this worker.
                        baseRef.typeArguments.add(PrimitiveType())
                        let defArg = FuncArg()
                        call.defaultArgs.add(defArg)
                        callee.targets.add(None)
                        baseRef.ref.targets.add(Some(decl))

                        @Expect(baseRef.GetTypeArgumentsOrNone().getOrThrow().size, 1)
                        @Expect(call.GetDefaultArgsOrNone().getOrThrow().size, 1)
                        @Expect(callee.GetTargetsOrNone().getOrThrow().size, 1)
                        @Expect(baseRef.ref.GetTargetsOrNone().getOrThrow().size, 1)

                        let _ = prebuiltWalker.Walk()
                    })
                }
            }
            worker.get()
        })

        // BodyTypeckResults walk must NOT mutate shared visitedByWalkerID, and uncommitted
        // cold edits must remain invisible outside results.Run.
        @Expect(call.visitedByWalkerID, initialCallMark)
        @Expect(baseRef.GetTypeArgumentsOrNone().isNone())
        @Expect(call.GetDefaultArgsOrNone().isNone())
        @Expect(callee.GetTargetsOrNone().isNone())
        @Expect(baseRef.ref.GetTargetsOrNone().isNone())

        // After join with zero active slot guards, coordinator serial writes succeed directly,
        // while holding slot 0 blocks coordinator SERIAL_SLOT synthetic ID allocation.
        table.SetFlag(call, SemaFlag.isConst, true)
        @Expect(table.GetFlag(call, SemaFlag.isConst), true)
        var nestedSerialRejected = false
        try (guard = table.BeginSlotWrite(0i32)) {
            let _ = guard
            try {
                let _ = table.AllocSyntheticId(RefExpr())
            } catch (_: IllegalStateException) {
                nestedSerialRejected = true
            }
        }
        @Expect(nestedSerialRejected, true)
    }

    @TestCase
    public func unboxedChildStopNowSkipChildrenAndKeepDecisionPreserveExactControlFlow(): Unit {
        let block = Block()
        let first = CallExpr()
        let firstCallee = RefExpr()
        let firstArg = FuncArg()
        let firstLit = LitConstExpr()
        firstArg.expr = Some(firstLit)
        first.baseFunc = Some(firstCallee)
        first.args.add(firstArg)

        let second = BinaryExpr()
        let secondLeft = LitConstExpr()
        let secondRight = LitConstExpr()
        second.leftExpr = Some(secondLeft)
        second.rightExpr = Some(secondRight)

        let third = ReturnExpr()
        third.expr = Some(LitConstExpr())

        block.body.add(first)
        block.body.add(second)
        block.body.add(third)

        // 1. SKIP_CHILDREN on `first` + KEEP_DECISION overridden in visitPost, then STOP_NOW on `secondLeft`
        // inside visitPost: must visit `second` pre, `secondLeft` pre+post, and abort before `secondRight`,
        // `second` post, `third`, or `block` post.
        let preSeen = ArrayList<Int64>()
        let postSeen = ArrayList<Int64>()
        let rootRes = Walker(block, visitPre: { n: Node =>
            preSeen.add(n.objectId)
            if (n.objectId == first.objectId) {
                return VisitAction.SKIP_CHILDREN
            }
            if (n.objectId == second.objectId) {
                return VisitAction.WALK_CHILDREN
            }
            if (n.objectId == firstCallee.objectId) {
                return VisitAction.KEEP_DECISION
            }
            return VisitAction.WALK_CHILDREN
        }, visitPost: { n: Node =>
            postSeen.add(n.objectId)
            if (n.objectId == secondLeft.objectId) {
                return VisitAction.STOP_NOW
            }
            return VisitAction.KEEP_DECISION
        }).Walk()

        @Expect(rootRes == VisitAction.STOP_NOW)
        // `first`'s children (`firstCallee`, `firstArg`, `firstLit`) were skipped; `first` itself ran post.
        // `secondLeft` stopped in visitPost before `secondRight`, `second` post, `third`, or `block` post.
        @Expect(preSeen.size, 4)
        @Expect(preSeen[0], block.objectId)
        @Expect(preSeen[1], first.objectId)
        @Expect(preSeen[2], second.objectId)
        @Expect(preSeen[3], secondLeft.objectId)
        @Expect(postSeen.size, 2)
        @Expect(postSeen[0], first.objectId)
        @Expect(postSeen[1], secondLeft.objectId)

        // 2. KEEP_DECISION in child visitPre resolved by non-KEEP_DECISION in child visitPost.
        let wrapper = ParenExpr()
        let inner = LitConstExpr()
        wrapper.expr = Some(inner)
        let keepRes = Walker(wrapper, visitPre: { n: Node =>
            if (n.objectId == inner.objectId) { return VisitAction.KEEP_DECISION }
            return VisitAction.WALK_CHILDREN
        }, visitPost: { n: Node =>
            if (n.objectId == inner.objectId) { return VisitAction.SKIP_CHILDREN }
            return VisitAction.KEEP_DECISION
        }).Walk()
        @Expect(keepRes == VisitAction.WALK_CHILDREN)
    }
}
