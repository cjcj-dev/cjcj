package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ExpressionCompactionTest {
    @TestCase
    public func InlineOperandsSpillAndShrink(): Unit {
        let first = IntLiteral(1)
        let second = IntLiteral(2)
        let third = IntLiteral(3)
        let fourth = IntLiteral(4)
        let empty = Expression(ExprKind.GET_EXCEPTION, None)
        let unary = Load(first, None)
        let expr = Store(first, second, None)
        @Expect(empty.GetNumOfOperands(), 0)
        @Expect(empty.HasOperandSpill(), false)
        @Expect(unary.HasOperandSpill(), false)
        @Expect(expr.HasOperandSpill(), false)
        expr.ConnectOperandsAndGroups()
        @Expect(expr.GetNumOfOperands(), 2)
        @Expect(expr.GetOperand(0).nodeId, first.nodeId)
        @Expect(expr.GetOperand(1).nodeId, second.nodeId)
        expr.AppendOperand(third)
        @Expect(expr.HasOperandSpill(), true)
        expr.AppendOperand(fourth)
        @Expect(expr.GetNumOfOperands(), 4)
        @Expect(expr.GetOperand(2).nodeId, third.nodeId)
        @Expect(expr.GetOperand(3).nodeId, fourth.nodeId)
        expr.ReplaceOperand(2, first)
        @Expect(expr.GetOperand(2).nodeId, first.nodeId)
        @Expect(first.GetUsersCount(), 2)
        @Expect(third.GetUsersCount(), 0)
        let snapshot = expr.GetOperands()
        expr.RemoveOperand(1)
        @Expect(second.GetUsersCount(), 0)
        @Expect(expr.GetNumOfOperands(), 3)
        @Expect(expr.GetOperand(1).nodeId, first.nodeId)
        @Expect(expr.GetOperand(2).nodeId, fourth.nodeId)
        expr.RemoveOperand(0)
        @Expect(expr.HasOperandSpill(), false)
        @Expect(first.GetUsersCount(), 1)
        @Expect(fourth.GetUsersCount(), 1)
        @Expect(snapshot.size, 4)
        expr.EraseOperands()
        @Expect(first.GetUsersCount(), 0)
        @Expect(fourth.GetUsersCount(), 0)
    }

    @TestCase
    public func TerminatorSuccessorsRemainIndexed(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(0), context.GetUnitTy()), "compact")
        let body = builder.CreateBlockGroup(fn)
        fn.InitBody(body)
        let source = builder.CreateBlock(body)
        let first = builder.CreateBlock(body)
        let second = builder.CreateBlock(body)
        let third = builder.CreateBlock(body)
        let cond = builder.CreateConstant(context.GetBoolTy(), BoolLiteral(true), source).GetResult().getOrThrow()
        let branch = builder.CreateBranch(cond, first, second, source)
        @Expect(branch.GetNumOfSuccessor(), 2)
        @Expect(branch.GetSuccessor(0).nodeId, first.nodeId)
        @Expect(branch.GetSuccessor(1).nodeId, second.nodeId)
        @Expect(branch.GetSuccessorIndex(0), 1)
        source.AppendExpression(branch)
        branch.ReplaceSuccessor(1, third)
        @Expect(branch.GetSuccessors()[1].nodeId, third.nodeId)
        @Expect(second.GetPredecessors().size, 0)
        @Expect(third.GetPredecessors().size, 1)
        let exit = Exit(Some(cond), first)
        @Expect(exit.GetSuccessorIndex(0), 1)
        @Expect(exit.GetSuccessors().size, 0)
        let jump = GoTo(second, first)
        first.AppendExpression(jump)
        @Expect(jump.GetSuccessorIndex(0), 0)
        jump.ReplaceSuccessor(0, third)
        @Expect(jump.GetSuccessors()[0].nodeId, third.nodeId)
        let multi = MultiBranch(cond, source, ArrayList<UInt64>([1, 2]),
            ArrayList<Block>([first, first]), second)
        second.AppendExpression(multi)
        @Expect(multi.GetSuccessorIndex(2), 3)
        @Expect(multi.GetSuccessors().size, 3)
        multi.ReplaceSuccessor(first, third)
        @Expect(multi.GetSuccessor(0).nodeId, source.nodeId)
        @Expect(multi.GetSuccessor(1).nodeId, third.nodeId)
        @Expect(multi.GetSuccessor(2).nodeId, third.nodeId)
    }

    @TestCase
    public func TerminatorsRejectRemoveOperand(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(0), context.GetUnitTy()), "guard")
        let body = builder.CreateBlockGroup(fn)
        fn.InitBody(body)
        let source = builder.CreateBlock(body)
        let d = builder.CreateBlock("D", body)
        let a = builder.CreateBlock("A", body)
        let b = builder.CreateBlock("B", body)
        let selector = builder.CreateConstant(context.GetInt64Ty(), IntLiteral(10), source)
        let multi = builder.CreateMultiBranch(selector.GetResult().getOrThrow(), d,
            ArrayList<UInt64>([10, 20]), ArrayList<Block>([a, b]), source)
        source.AppendExpression(selector)
        source.AppendExpression(multi)
        let cond = builder.CreateConstant(context.GetBoolTy(), BoolLiteral(true), d)
        let branch = builder.CreateBranch(cond.GetResult().getOrThrow(), a, b, d)
        d.AppendExpression(cond)
        d.AppendExpression(branch)

        let terms: Array<Terminator> = [multi, branch]
        for (term in terms) {
            let successors = term.GetSuccessors()
            let operands = term.OperandsToString()
            var rejected = false
            try {
                term.RemoveOperand(term.GetSuccessorIndex(1))
            } catch (_: IllegalArgumentException) {
                rejected = true
            }
            @Assert(rejected)
            @Expect(term.GetNumOfSuccessor(), successors.size)
            let after = term.GetSuccessors()
            @Assert(after.size, successors.size)
            for (i in 0..successors.size) {
                @Expect(after[i].nodeId, successors[i].nodeId)
            }
            @Expect(term.OperandsToString(), operands)
        }
    }

    @TestCase
    public func TerminatorWithStoreKindRejectsRemoveOperand(): Unit {
        let target = Block("target", None)
        let term = Terminator(ExprKind.STORE, None)
        term.AppendOperand(target)
        var rejected = false
        try {
            term.RemoveOperand(0)
        } catch (_: IllegalArgumentException) {
            rejected = true
        }
        @Assert(rejected)
        @Assert(term.GetNumOfSuccessor(), 1)
        @Expect(term.GetSuccessor(0).nodeId, target.nodeId)
        @Assert(target.GetUsersCount(), 1)
        @Expect(target.GetUsers()[0].nodeId, term.nodeId)
    }
}
