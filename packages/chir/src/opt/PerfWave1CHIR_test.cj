package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class PerfWave1CHIRTest {
    @TestCase
    func firstSuccessorIdxAndRawArrayLiteralInitElements(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let pkg = builder.CreatePackage("perf_wave1_operands")
        let fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy()), "array_lit")
        let group = FixtureGroup(builder, fn)
        let entry = group.Block()
        let yes = group.Block()
        let no = group.Block()
        let alt = group.Block()
        let ty = ctx.GetInt64Ty()
        let array = builder.CreateGlobalVar(ctx.GetRefTy(ctx.GetRawArrayTy(ty)), "arr_storage")
        let elems = ArrayList<FixtureOperand>(1024)
        for (i in 0..1024) { elems.add(entry.Constant(ty, IntLiteral(i))) }
        let literal = entry.RawArrayLiteralInit(ctx.GetUnitTy(), array, elems)
        let cond = entry.Constant(ctx.GetBoolTy(), BoolLiteral(ctx.GetBoolTy(), true))
        let branch = entry.Branch(cond, yes, no)
        for (block in [yes, no, alt]) { block.Exit() }
        let arena = FixturePackage(pkg)
        let body = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
        @Expect(body.OperandCount(literal.id), 1025u32)
        @Expect(body.Operand(literal.id, 1), body.ReadExpr(0).result)
        @Expect(body.Operand(literal.id, 1024), body.ReadExpr(1023).result)
        @Expect(body.FirstSuccessor(branch.id), 1u32)
        @Expect(body.OperandCount(branch.id), 3u32)
        @Expect(body.Operand(branch.id, 1), body.ReadBlock(yes.id).value)
        body.ReplaceOperand(branch.id, 1, body.ReadBlock(alt.id).value)
        @Expect(body.Operand(branch.id, 1), body.ReadBlock(alt.id).value)
        @Expect(body.Operand(branch.id, 2), body.ReadBlock(no.id).value)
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
