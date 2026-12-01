package cjcj::chir

import std.collection.*
import std.sync.SyncCounter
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
            let helper = globals[1 + owners.size + i]
            @Assert(pkg.TryGetGlobalFunc(helper.GetIdentifier()).getOrThrow().nodeId, helper.nodeId)
            names.add(helper.GetIdentifier())
        }
        return names.toArray()
    }

    @TestCase
    func publishesFunctionsInSourceOrder(): Unit {
        @Expect(Run(8), Run(1))
    }

    private func Body(b: CHIRBuilder, ty: FuncType, name: String): Function {
        let fn = b.CreateFunction(ty, name)
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        group.SetEntryBlock(b.CreateBlock(group))
        return fn
    }

    @TestCase
    func rejectsPublicationBeforeJoin(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage("gate")
        let ty = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy())
        let owners = ArrayList<Function>([Body(b, ty, "first"), Body(b, ty, "second")])
        // Only one callback creates a helper, so even the guard mutation is race-free.
        let results = ParallelForFuncs<Option<(() -> Unit, String, String)>>(owners, b, 2, { fn, local =>
            if (fn.nodeId != owners[0].nodeId) { return None }
            let _ = local.CreateFunction(ty, "helper")
            let publish = local.FinishFunction().getOrThrow()
            let reason = try { publish(); "" } catch (e: IllegalStateException) { e.message }
            let access = try { local.context.GetCurPackage(); "" } catch (e: IllegalStateException) { e.message }
            Some((publish, reason, access))
        })
        let (publish, reason, access) = results[0].getOrThrow()
        @Assert(access, "function worker cannot access mutable Package")
        @Assert(pkg.GetGlobalFunctionsRef().size, owners.size)
        @Assert(b.context.GetAllocatedValues().isEmpty())
        @Assert(reason, "worker builder cannot publish to Package before parallel join")
        publish()
        @Assert(pkg.GetGlobalFunctionsRef().size, owners.size + 1)
        let helper = pkg.GetGlobalFunctionsRef()[owners.size]
        @Expect(helper.GetIdentifierWithoutPrefix(), "helper")
        @Expect(pkg.TryGetGlobalFunc(helper.GetIdentifier()).getOrThrow().nodeId, helper.nodeId)
        @Expect(b.context.GetAllocatedValues()[0].nodeId, helper.nodeId)
    }

    @TestCase
    func ordersNewUsersWithoutPublishingFunctions(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage("order")
        let ty = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy())
        let calleeTy = b.context.GetFuncTy(ArrayList<Type>([b.context.GetInt64Ty()]), b.context.GetUnitTy())
        let callee = b.CreateFunction(calleeTy, "callee")
        let lit = b.CreateLiteralValue(IntLiteral(1u64), b.context.GetInt64Ty())
        let owners = ArrayList<Function>()
        for (i in 0..24) { owners.add(Body(b, ty, "caller${i}")) }
        let _ = ParallelForFuncs<Unit>(owners, b, 8, { fn, local =>
            let entry = fn.GetEntryBlock().getOrThrow()
            let args = ArrayList<Value>()
            args.add(lit)
            entry.AppendExpression(local.CreateApply(b.context.GetUnitTy(), callee, FuncCallContext(args: args), entry))
        }, orderGlobalUsers: true)
        @Assert(pkg.GetGlobalFunctionsRef().size, owners.size + 1)
        @Assert(callee.GetUsersCount(), owners.size)
        for (i in 0..owners.size) {
            @Expect(callee.GetUsersRef()[i].GetTopLevelFunc().getOrThrow().nodeId, owners[i].nodeId)
            @Expect(lit.GetUsersRef()[i].GetTopLevelFunc().getOrThrow().nodeId, owners[i].nodeId)
        }
    }

    @TestCase
    func sharedLiteralKeepsEveryOperandOccurrence(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let _ = b.CreatePackage("literal")
        let ty = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy())
        let intTy = b.context.GetInt64Ty()
        let lit = b.CreateLiteralValue(IntLiteral(1u64), intTy)
        let owners = ArrayList<Function>()
        for (i in 0..64) {
            let fn = Body(b, ty, "caller${i}")
            let entry = fn.GetEntryBlock().getOrThrow()
            entry.AppendExpression(b.CreateBinaryExpression(ExprKind.ADD, intTy, lit, lit, entry))
            owners.add(fn)
        }
        // Preserve the first caller's two old uses while the others remove and append.
        let gate = SyncCounter(2)
        let workerIds = ParallelForFuncs<Int64>(owners, b, 8, { fn, local =>
            gate.dec()
            gate.waitUntilZero(timeout: 5 * Duration.second)
            if (fn.nodeId != owners[0].nodeId) {
                let entry = fn.GetEntryBlock().getOrThrow()
                entry.GetExpressions()[0].RemoveSelfFromBlock()
                for (_ in 0..4) {
                    entry.AppendExpression(local.CreateBinaryExpression(ExprKind.ADD, intTy, lit, lit, entry))
                }
            }
            Thread.currentThread.id
        }, orderGlobalUsers: true)
        @Assert(HashSet<Int64>(workerIds).size >= 2)
        let users = lit.GetUsers()
        @Assert(users.size, 2 + 8 * (owners.size - 1))
        let counts = HashMap<Int64, Int64>()
        for (user in users) { counts[user.nodeId] = (counts.get(user.nodeId) ?? 0) + 1 }
        for (owner in owners) {
            for (expr in owner.GetEntryBlock().getOrThrow().GetExpressions()) {
                for (op in expr.GetOperandsRef()) {
                    @Assert(op.nodeId, lit.nodeId)
                }
                @Assert(counts.get(expr.nodeId) ?? 0, expr.GetOperandsRef().size)
            }
        }
    }

    @TestCase
    func isolatesCallersOfSharedFieldInitializerOutsideInput(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let _ = b.CreatePackage("field")
        let ty = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy())
        let initFn = Body(b, ty, "fieldInit")
        initFn.SetFuncKind(FuncKind.INSTANCEVAR_INIT)
        let owners = ArrayList<Function>()
        for (i in 0..4) {
            let fn = Body(b, ty, "ctor${i}")
            let block = fn.GetEntryBlock().getOrThrow()
            block.AppendExpression(b.CreateApply(b.context.GetUnitTy(), initFn, FuncCallContext(), block))
            owners.add(fn)
        }
        let threads = ParallelForPropagation<Int64>(owners, b, 4, { _, _ => Thread.currentThread.id })
        for (id in threads) { @Expect(id, Thread.currentThread.id) }
        @Expect(initFn.GetUsersCount(), owners.size)
    }
}
