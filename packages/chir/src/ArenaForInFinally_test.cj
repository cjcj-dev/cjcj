package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{
    ClassBody, ClassDecl, ClassTy, CreateAssignExpr, CreateRefExpr, CreateReturnExpr, Expr, ForInExpr,
    JumpExpr, Node, NothingTy, RangeExpr, SrcIdentifier, ThrowExpr, TokenKind, TryExpr, VarDecl,
    VarPattern, WhileExpr, WildcardPattern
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
