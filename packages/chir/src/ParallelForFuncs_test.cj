package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ParallelForFuncsTest {
    private func Run(jobs: Int64): Array<String> {
        let ctx = CHIRContext()
        let b = CHIRBuilder(ctx)
        let pkg = b.CreatePackage("parallel")
        let ty = ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy())
        let source = b.CreateFunction(ty, "source")
        let owners = ArrayList<Function>()
        for (i in 0..32) {
            let fn = b.CreateFunction(ty, "f${i}")
            let group = b.CreateBlockGroup(fn)
            fn.InitBody(group)
            let entry = b.CreateBlock(group)
            group.SetEntryBlock(entry)
            let call = b.CreateApply(ctx.GetUnitTy(), source, FuncCallContext(), entry)
            entry.AppendExpression(call)
            owners.add(fn)
        }
        let names = ParallelForFuncs<String>(owners, b, jobs, { fn, local =>
            let entry = fn.GetEntryBlock().getOrThrow()
            entry.GetExpressions()[0].RemoveSelfFromBlock()
            let call = local.CreateApply(ctx.GetUnitTy(), source, FuncCallContext(), entry)
            entry.AppendExpression(call)
            local.CreateFunction(ty, fn.GetIdentifierWithoutPrefix() + ".helper").GetIdentifier()
        }, orderGlobalUsers: true)
        let globals = pkg.GetGlobalFunctionsRef()
        for (i in 0..owners.size) {
            names.add(globals[1 + owners.size + i].GetIdentifier())
            names.add(source.GetUsersRef()[i].GetTopLevelFunc().getOrThrow().GetIdentifier())
        }
        return names.toArray()
    }

    @TestCase
    func publishesFunctionsAndSharedUsersInSourceOrder(): Unit {
        @Expect(Run(8), Run(1))
    }
}
