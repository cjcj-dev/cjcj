package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.translate.{ArenaASTBody, ArenaASTFixture}
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{
    Attribute as AstAttribute, ClassBody, ClassDecl, ClassTy, CreateAssignExpr, CreateIfExpr, CreateRefExpr,
    CreateReturnExpr, Expr, ForInExpr, FuncParam, JumpExpr, Node, NothingTy, RangeExpr, SrcIdentifier,
    ThrowExpr, TokenKind, TryExpr, VarDecl, VarPattern, WhileExpr, WildcardPattern
}
import cjcj::sema.Desugar.AfterTypeCheck.DesugarForInRangeExpr

private class ForInFinallyFixture {
    let f = ArenaASTFixture()
    let object = ClassDecl()
    let counter = VarDecl()

    init() {
        object.identifier = SrcIdentifier("Object")
        object.body = ClassBody()
        object.SetTy(ClassTy("Object", object, []))
        f.Publish(object, "Object")
        counter.identifier = SrcIdentifier("counter")
        counter.isVar = true
        counter.initializer = f.Integer(0)
        counter.SetTy(f.intTy)
    }

    func Loop(nodes: Array<Node>): ForInExpr {
        let range = RangeExpr()
        range.startExpr = f.Integer(0)
        range.stopExpr = f.Integer(3)
        range.isClosed = false
        let binding = VarPattern(SrcIdentifier("i"), false)
        binding.SetTy(f.intTy)
        binding.varDecl.getOrThrow().SetTy(f.intTy)
        let loop = ForInExpr()
        loop.pattern = binding
        loop.inExpression = range
        loop.body = f.Block(nodes, f.unitTy)
        loop.SetTy(f.unitTy)
        DesugarForInRangeExpr(loop)
        return loop
    }

    func Guard(nodes: Array<Node>, caught!: Bool = false, cleanup!: Option<Array<Node>> = None): TryExpr {
        let guard = TryExpr()
        guard.SetTy(f.unitTy)
        guard.tryBlock = f.Block(nodes, f.unitTy)
        if (caught) {
            let pattern = WildcardPattern()
            pattern.SetTy(object.GetTy().getOrThrow())
            guard.catchPatterns.add(pattern)
            guard.catchBlocks.add(f.Block([], f.unitTy))
        }
        if (let Some(actions) <- cleanup) { guard.finallyBlock = f.Block(actions, f.unitTy) }
        return guard
    }

    func Return(n: Int64): Expr {
        let ret = CreateReturnExpr(f.Integer(n))
        ret.SetTy(NothingTy())
        return ret
    }

    func Bump(n: Int64): Expr {
        return CreateAssignExpr(CreateRefExpr(counter), f.Binary(TokenKind.ADD, CreateRefExpr(counter),
            f.Integer(n)), Some(f.unitTy))
    }

    func Verify(nodes: Array<Node>): ChirArenaPackage {
        let locals: Array<Node> = [counter]
        f.Add("test", locals.concat(nodes).concat([CreateRefExpr(counter)]), f.intTy)
        let (result, _, _) = f.Build()
        @Expect(result.fallbackTranslatedCount, 0)
        return result.arena
    }
}

@Test
class ArenaForInFinallyTest {
    @TestCase
    func throwInForInTargetsCatch(): Unit {
        let t = ForInFinallyFixture()
        let failure = t.f.Parameter("failure", t.object.GetTy().getOrThrow())
        let raised = ThrowExpr()
        raised.expr = CreateRefExpr(failure)
        raised.SetTy(NothingTy())
        t.f.Add("test", [t.Guard([t.Loop([raised])], caught: true)], t.f.unitTy, params: [failure])
        let (result, _, _) = t.f.Build()
        CheckHandler(result.arena, ExprKind.RAISE_EXCEPTION)
    }

    private func CheckHandler(pkg: ChirArenaPackage, kind: ExprKind): Unit {
        let body = ArenaASTBody(pkg, "test")
        var count = 0
        for (e in 0..body.ExprCount()) {
            if (ArenaKind(body, e) != kind || body.OperandCount(e) <= body.FirstSuccessor(e)) { continue }
            let target = body.ReadValue(body.Operand(e, body.OperandCount(e) - 1)).meta
            @Expect(body.ReadBlock(target).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
            count++
        }
        @Expect(count > 0, true)
    }

    @TestCase
    func nestedForInRoutesImplicitException(): Unit {
        let t = ForInFinallyFixture()
        let div = t.f.Binary(TokenKind.DIV, t.f.Integer(4), CreateRefExpr(t.counter))
        CheckHandler(t.Verify([t.Guard([t.Loop([t.Loop([div])])], caught: true)]), ExprKind.TRY_DIV)
    }

    @TestCase
    func unmatchedCatchInForInTargetsOuterCatch(): Unit {
        let t = ForInFinallyFixture()
        let inner = t.Guard([t.Bump(1)], caught: true)
        CheckHandler(t.Verify([t.Guard([t.Loop([inner])], caught: true)]), ExprKind.RAISE_EXCEPTION)
    }

    @TestCase
    func finallyInForInRethrowsToOuterCatch(): Unit {
        let t = ForInFinallyFixture()
        let inner = t.Guard([t.Bump(1)], cleanup: [t.Bump(2)])
        CheckHandler(t.Verify([t.Guard([t.Loop([inner])], caught: true)]), ExprKind.RAISE_EXCEPTION)
    }

    @TestCase
    func returnFromForInRunsEnclosingFinally(): Unit {
        let t = ForInFinallyFixture()
        let guard = t.Guard([t.Loop([t.Return(7)])], cleanup: [t.Return(42)])
        let pkg = t.Verify([guard])
        @Expect(ArenaASTExecute(t.f, pkg, "test"), 42)
    }

    @TestCase
    func nestedForInReturnRunsFinally(): Unit {
        let t = ForInFinallyFixture()
        let guard = t.Guard([t.Loop([t.Loop([t.Return(41)])])], cleanup: [t.Bump(1)])
        let pkg = t.Verify([guard])
        @Expect(ArenaASTExecute(t.f, pkg, "test"), 41)
    }

    @TestCase
    func forInReturnInFinallyOverridesReturn(): Unit {
        let t = ForInFinallyFixture()
        let guard = t.Guard([t.Return(7)], cleanup: [t.Loop([t.Return(43)])])
        let pkg = t.Verify([guard])
        @Expect(ArenaASTExecute(t.f, pkg, "test"), 43)
    }

    private func OuterJump(isBreak: Bool): Int64 {
        let t = ForInFinallyFixture()
        let outer = WhileExpr()
        outer.SetTy(t.f.unitTy)
        outer.condExpr = t.f.Binary(TokenKind.LT, CreateRefExpr(t.counter), t.f.Integer(2), ty: t.f.boolTy)
        let jump = JumpExpr()
        jump.isBreak = isBreak
        jump.refLoop = outer
        jump.SetTy(NothingTy())
        outer.body = t.f.Block([t.Guard([t.Loop([jump])], cleanup: [t.Bump(1)]), t.Bump(10)], t.f.unitTy)
        let pkg = t.Verify([outer])
        return ArenaASTExecute(t.f, pkg, "test")
    }

    @TestCase
    func breakFromForInAcrossFinally(): Unit { @Expect(OuterJump(true), 1) }

    @TestCase
    func continueFromForInAcrossFinally(): Unit { @Expect(OuterJump(false), 2) }
}

@Test
class ArenaFinallyRethrowTest {
    private func Throw(failure: FuncParam): ThrowExpr {
        let raised = ThrowExpr()
        raised.expr = CreateRefExpr(failure)
        raised.SetTy(NothingTy())
        return raised
    }

    private func Jump(loop: Expr, isBreak: Bool): JumpExpr {
        let jump = JumpExpr()
        jump.isBreak = isBreak
        jump.refLoop = loop
        jump.SetTy(NothingTy())
        return jump
    }

    private func Lower(t: ForInFinallyFixture, nodes: Array<Node>, params: Array<FuncParam>): ChirFuncArena {
        let locals: Array<Node> = [t.counter]
        t.f.Add("test", locals.concat(nodes).concat([t.f.Integer(0)]), t.f.intTy, params: params)
        let (result, _, _) = t.f.Build()
        @Assert(result.fallbackTranslatedCount, 0)
        return ArenaASTBody(result.arena, "test")
    }

    private func Target(body: ChirFuncArena, term: ExprId, successor!: UInt32 = 0): BlockId {
        return body.ReadValue(body.Operand(term, body.FirstSuccessor(term) + successor)).meta
    }

    private func FollowGotos(body: ChirFuncArena, start: BlockId, required!: Option<ExprKind> = None): BlockId {
        var block = start
        var found = required.isNone()
        for (_ in 0..body.BlockCount()) {
            if (!found) {
                var expr = body.ReadBlock(block).firstExpr
                while (expr != ARENA_INVALID_ID) {
                    if (ArenaKind(body, expr) == required.getOrThrow()) {
                        found = true
                        break
                    }
                    expr = body.ReadLink(expr).next
                }
            }
            let term = body.ReadBlock(block).lastExpr
            if (ArenaKind(body, term) != ExprKind.GOTO) {
                @Expect(found, true)
                return block
            }
            block = Target(body, term)
        }
        throw IllegalStateException("cycle of unconditional jumps in finally test")
    }

    private func Param(body: ChirFuncArena, index: UInt32): ValId {
        let group = body.ReadGroup(body.RootGroup())
        return body.IdAt(ArenaSpan(start: group.paramStart, len: group.paramLen), index)
    }

    private func Handler(body: ChirFuncArena): BlockId {
        let failure = Param(body, 0)
        for (block in 0..body.BlockCount()) {
            let term = body.ReadBlock(block).lastExpr
            if (term != ARENA_INVALID_ID && ArenaKind(body, term) == ExprKind.RAISE_EXCEPTION &&
                body.Operand(term, 0) == failure) {
                return Target(body, term)
            }
        }
        throw IllegalStateException("missing handler for the original throw")
    }

    private func CheckRethrow(body: ChirFuncArena, handler: BlockId, end: BlockId): Unit {
        let term = body.ReadBlock(end).lastExpr
        @Assert(ArenaKind(body, term), ExprKind.RAISE_EXCEPTION)
        let getException = body.ReadBlock(handler).firstExpr
        @Assert(ArenaKind(body, getException), ExprKind.GET_EXCEPTION)
        let beginCatch = body.ReadLink(getException).next
        @Assert(ArenaKind(body, beginCatch), ExprKind.INTRINSIC)
        @Expect(body.Operand(term, 0), body.ReadExpr(beginCatch).result)
    }

    private func CheckReturn(nested!: Bool = false): Unit {
        let t = ForInFinallyFixture()
        let failure = t.f.Parameter("failure", t.object.GetTy().getOrThrow())
        let shouldThrow = t.f.Parameter("shouldThrow", t.f.boolTy)
        let branch = CreateIfExpr(CreateRefExpr(shouldThrow), t.f.Block([Throw(failure)], t.f.unitTy),
            None, Some(t.f.unitTy))
        // The operand has a side effect before yielding the value of the return.
        let operand = t.f.Block([t.Bump(1), t.f.Integer(42)], t.f.intTy)
        operand.EnableAttr(AstAttribute.UNSAFE)
        let ret = CreateReturnExpr(operand)
        ret.SetTy(NothingTy())
        let cleanup: Array<Node> = if (nested) { [t.Guard([ret], cleanup: [t.Bump(2)])] } else { [ret] }
        let body = Lower(t, [t.Guard([branch], cleanup: cleanup)], [failure, shouldThrow])
        let handler = Handler(body)
        let tryBranch = body.ReadBlock(FollowGotos(body, body.ReadGroup(body.RootGroup()).entry)).lastExpr
        @Assert(ArenaKind(body, tryBranch), ExprKind.BRANCH)
        let normalEnd = FollowGotos(body, Target(body, tryBranch, successor: 1), required: Some(ExprKind.ADD))
        @Expect(ArenaKind(body, body.ReadBlock(normalEnd).lastExpr), ExprKind.EXIT)
        let exceptionalEnd = FollowGotos(body, handler, required: Some(ExprKind.ADD))
        CheckRethrow(body, handler, exceptionalEnd)
    }

    @TestCase
    func returnEvaluatesOperandBeforeRethrow(): Unit { CheckReturn() }

    private func CheckOuterJump(isBreak: Bool, nested!: Bool = false): Unit {
        let t = ForInFinallyFixture()
        let failure = t.f.Parameter("failure", t.object.GetTy().getOrThrow())
        let loop = t.Loop([])
        let jump = Jump(loop, isBreak)
        let cleanup: Array<Node> = if (nested) { [t.Guard([jump], cleanup: [t.Bump(2)])] } else { [jump] }
        loop.body = t.f.Block([t.Guard([Throw(failure)], cleanup: cleanup)], t.f.unitTy)
        let body = Lower(t, [loop], [failure])
        let handler = Handler(body)
        let required: Option<ExprKind> = if (nested) { Some(ExprKind.ADD) } else { None }
        CheckRethrow(body, handler, FollowGotos(body, handler, required: required))
    }

    @TestCase
    func breakInExceptionalFinallyRethrows(): Unit { CheckOuterJump(true) }

    @TestCase
    func continueInExceptionalFinallyRethrows(): Unit { CheckOuterJump(false) }

    @TestCase
    func nestedFinallyPropagatesAbruptExitToRethrow(): Unit {
        CheckReturn(nested: true)
        CheckOuterJump(true, nested: true)
        CheckOuterJump(false, nested: true)
    }

    private func CheckInnerJump(isBreak: Bool): Unit {
        let t = ForInFinallyFixture()
        let failure = t.f.Parameter("failure", t.object.GetTy().getOrThrow())
        let loop = WhileExpr()
        loop.SetTy(t.f.unitTy)
        loop.condExpr = t.f.Binary(TokenKind.LT, CreateRefExpr(t.counter), t.f.Integer(2), ty: t.f.boolTy)
        loop.body = t.f.Block([t.Bump(1), Jump(loop, isBreak)], t.f.unitTy)
        let body = Lower(t, [t.Guard([Throw(failure)], cleanup: [loop])], [failure])
        let handler = Handler(body)
        let condition = FollowGotos(body, handler)
        let branch = body.ReadBlock(condition).lastExpr
        @Assert(ArenaKind(body, branch), ExprKind.BRANCH)
        let end = FollowGotos(body, Target(body, branch, successor: 1))
        CheckRethrow(body, handler, end)
        @Expect(FollowGotos(body, Target(body, branch)), if (isBreak) { end } else { condition })
    }

    @TestCase
    func innerLoopJumpsInExceptionalFinallyStayLocal(): Unit {
        CheckInnerJump(true)
        CheckInnerJump(false)
    }

    @TestCase
    func throwInExceptionalFinallyRaisesReplacement(): Unit {
        let t = ForInFinallyFixture()
        let failure = t.f.Parameter("failure", t.object.GetTy().getOrThrow())
        let replacement = t.f.Parameter("replacement", t.object.GetTy().getOrThrow())
        let inner = t.Guard([Throw(failure)], cleanup: [Throw(replacement)])
        let body = Lower(t, [t.Guard([inner], caught: true)], [failure, replacement])
        let handler = Handler(body)
        let term = body.ReadBlock(FollowGotos(body, handler)).lastExpr
        @Assert(ArenaKind(body, term), ExprKind.RAISE_EXCEPTION)
        @Expect(body.Operand(term, 0), Param(body, 1))
        let outer = Target(body, term)
        @Expect(outer != handler, true)
        @Expect(body.ReadBlock(outer).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
    }
}
