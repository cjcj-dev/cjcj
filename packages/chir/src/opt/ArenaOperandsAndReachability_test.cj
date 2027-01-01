package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaOperandsAndReachabilityTest {
    @TestCase
    func firstSuccessorIdxAndRawArrayLiteralInitElements(): Unit {
        let builder = OptIR("arena_operands")
        let ctx = builder.types
        let fn = builder.Declare(ctx.GetFuncTy([], ctx.GetUnitTy()), "array_lit")
        let group = fn.Group()
        let entry = group.Block()
        let yes = group.Block()
        let no = group.Block()
        let alt = group.Block()
        let ty = ctx.GetInt64Ty()
        let array = builder.Global(ctx.GetRefTy(ctx.GetRawArrayTy(ty, 1)), "arr_storage")
        let elems = ArrayList<IrVal>(1024)
        for (i in 0..1024) { elems.add(entry.Int(ty, i)) }
        let literal = entry.emit.CreateRawArrayLiteralInit(ctx.GetUnitTy(), fn.Global(array), elems.toArray(), entry.id)
        let cond = entry.BoolConst(true)
        let branch = entry.Branch(cond, yes, no)
        for (block in [yes, no, alt]) { block.Exit() }
        let arena = builder.Finish()
        let body = arena.GetBody(fn.id).getOrThrow()
        @Expect(body.OperandCount(entry.emit.DefExpr(literal)), 1025u32)
        @Expect(body.Operand(entry.emit.DefExpr(literal), 1), body.ReadExpr(0).result)
        @Expect(body.Operand(entry.emit.DefExpr(literal), 1024), body.ReadExpr(1023).result)
        @Expect(body.FirstSuccessor(branch), 1u32)
        @Expect(body.OperandCount(branch), 3u32)
        @Expect(body.Operand(branch, 1), body.ReadBlock(yes.id).value)
        body.ReplaceOperand(branch, 1, body.ReadBlock(alt.id).value)
        @Expect(body.Operand(branch, 1), body.ReadBlock(alt.id).value)
        @Expect(body.Operand(branch, 2), body.ReadBlock(no.id).value)
        ChirArenaVerifier.Verify(body)
    }

    @TestCase
    func unreachableBlockEliminationPreservesChain(): Unit {
        let f = OptPackageFixture().Fn("chain")
        var prev = f.entry
        for (_ in 1..128) {
            let next = f.Block()
            f.Jump(prev, next)
            prev = next
        }
        f.Exit(prev)
        for (_ in 0..32) { f.Exit(f.Block()) }
        @Expect(f.body.ReadGroup(f.group).blockLen, 160u32)
        ArenaCFGSimplify.RunDCE(f.body)
        @Expect(f.body.ReadGroup(f.group).blockLen, 128u32)
        ChirArenaVerifier.Verify(f.body)
    }
}
