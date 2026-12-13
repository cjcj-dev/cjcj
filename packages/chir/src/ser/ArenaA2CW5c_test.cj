package cjcj::chir.ser

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
@Test
class ArenaA2CW5cTest {
    @TestCase
    func skipSharedUserTrackingSkipsGlobalsAndLiteralsWhileKeepingLocals(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let _ = builder.CreatePackage("w5c_skip_shared")
        let intTy = ctx.GetInt64Ty()
        let unitTy = ctx.GetUnitTy()
        let fnTy = ctx.GetFuncTy(ArrayList<Type>([intTy]), unitTy)

        let sharedGlobal = builder.CreateGlobalVar(ctx.GetRefTy(intTy), "shared_g")
        let sharedCallee = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), unitTy), "shared_fn")
        let sharedLit = builder.CreateLiteralValue(IntLiteral(intTy, 42u64), intTy)

        let host = builder.CreateFunction(fnTy, "host")
        let param = builder.CreateParameter(intTy, INVALID_LOCATION, host)
        let bg = builder.CreateBlockGroup(host)
        host.InitBody(bg)
        let entry = builder.CreateBlock(bg)
        let target = builder.CreateBlock(bg)
        bg.SetEntryBlock(entry)

        @Assert(IsSkippingSharedUserTracking(), false)
        @Assert(sharedGlobal.IsSharedUserList(), true)
        @Assert(sharedCallee.IsSharedUserList(), true)
        @Assert(sharedLit.IsSharedUserList(), true)
        @Assert(param.IsSharedUserList(), false)
        @Assert(target.IsSharedUserList(), false)

        WithSkipSharedUserTracking({ =>
            @Expect(IsSkippingSharedUserTracking(), true)
            let c = builder.CreateConstant(intTy, sharedLit, entry)
            entry.AppendNonTerminatorExpression(c)
            let localVal = c.GetResult().getOrThrow()
            @Assert(localVal.IsSharedUserList(), false)

            let dbgG = builder.CreateDebug(unitTy, sharedGlobal, "g", entry)
            let dbgF = builder.CreateDebug(unitTy, sharedCallee, "f", entry)
            let dbgP = builder.CreateDebug(unitTy, param, "p", entry)
            let dbgL = builder.CreateDebug(unitTy, localVal, "l", entry)
            entry.AppendNonTerminatorExpression(dbgG)
            entry.AppendNonTerminatorExpression(dbgF)
            entry.AppendNonTerminatorExpression(dbgP)
            entry.AppendNonTerminatorExpression(dbgL)
            let gotoExpr = builder.CreateGoTo(target, entry)
            entry.AppendTerminator(gotoExpr)

            // Shared values must NOT accumulate users while skipSharedUserTracking is active.
            @Expect(sharedGlobal.GetUsersCount(), 0)
            @Expect(sharedCallee.GetUsersCount(), 0)
            @Expect(sharedLit.GetUsersCount(), 0)

            // Local/param/block values MUST STILL track users accurately.
            @Expect(localVal.GetUsersCount(), 1)
            @Expect(param.GetUsersCount(), 1)
            @Expect(target.GetUsersCount() >= 1, true)

            // Removal inside scope still updates locals cleanly and leaves shared values at 0.
            dbgL.RemoveSelfFromBlock()
            @Expect(localVal.GetUsersCount(), 0)
            dbgG.RemoveSelfFromBlock()
            @Expect(sharedGlobal.GetUsersCount(), 0)
        })

        // Scope restored after normal exit.
        @Expect(IsSkippingSharedUserTracking(), false)

        // Exception unwinding must also restore scope.
        let threw = ArenaThrows<IllegalStateException>({ =>
            WithSkipSharedUserTracking<Unit>({ =>
                @Expect(IsSkippingSharedUserTracking(), true)
                throw IllegalStateException("unwind probe")
            })
        })
        @Assert(threw, true)
        @Expect(IsSkippingSharedUserTracking(), false)

        // Positive control: outside scope, shared values resume normal user tracking.
        let outsideDbgG = builder.CreateDebug(unitTy, sharedGlobal, "g_out", target)
        let outsideDbgF = builder.CreateDebug(unitTy, sharedCallee, "f_out", target)
        let outsideConst = builder.CreateConstant(intTy, sharedLit, target)
        target.AppendNonTerminatorExpression(outsideDbgG)
        target.AppendNonTerminatorExpression(outsideDbgF)
        target.AppendNonTerminatorExpression(outsideConst)
        @Expect(sharedGlobal.GetUsersCount(), 1)
        @Expect(sharedCallee.GetUsersCount(), 1)
        @Expect(sharedLit.GetUsersCount(), 1)
    }
}
