package cjcj::chir.opt

import cjcj::chir.*
import cjcj::option.OptimizationLevel
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaInlineFuelTest {
    @TestCase
    func invalidationRecomputesCostAfterBodyGrowth(): Unit {
        let f = OptPackageFixture()
        let caller = f.Fn("caller")
        let fuel = ArenaInlineFuelController(10)
        let literal = ArenaOptLiteral(caller.body, f.int, LiteralKind.INT, bits: 1)
        caller.body.AppendExpr(caller.entry, ExprKind.CONSTANT, [literal], result: caller.Value(f.int))
        @Expect(fuel.Cost(caller.body), 1)
        caller.Exit(caller.entry)
        fuel.Invalidate(caller.id)
        @Expect(fuel.Cost(caller.body), 2)
    }

    @TestCase
    func loopPriorityExcludesEntryAndExitAndPreservesSiteOrder(): Unit {
        let f = OptPackageFixture()
        let small = f.Fn("small")
        small.Exit(small.entry)
        small.Verify()
        let caller = f.Fn("caller")
        let loop = caller.Block()
        let done = caller.Block()
        let before = caller.Apply(caller.entry, small.id)
        caller.Jump(caller.entry, loop)
        let first = caller.Apply(loop, small.id)
        let second = caller.Apply(loop, small.id)
        caller.body.AppendExpr(loop, ExprKind.BRANCH,
            [caller.Value(f.bool), caller.Target(loop), caller.Target(done)], payload: [0u64])
        let after = caller.Apply(done, small.id)
        caller.Exit(done)
        caller.Verify()

        let pass = ArenaFunctionInline(f.pkg, policy: ArenaInlinePolicy(fuelBudget: 1))
        @Expect(pass.RunOnPackage(), 1)
        @Expect(!caller.body.IsDeleted(before))
        @Expect(caller.body.IsDeleted(first))
        @Expect(!caller.body.IsDeleted(second))
        @Expect(!caller.body.IsDeleted(after))
        caller.Verify()
    }

    @TestCase
    func tightFuelPrefersLoopAndSmallCallees(): Unit {
        let f = OptPackageFixture()
        let small = f.Fn("small")
        small.Exit(small.entry)
        small.Verify()

        let large = f.Fn("large")
        let literal = ArenaOptLiteral(large.body, f.int, LiteralKind.INT, bits: 1)
        for (_ in 0..8) { large.body.AppendExpr(large.entry, ExprKind.CONSTANT, [literal], result: large.Value(f.int)) }
        large.Exit(large.entry)
        large.Verify()

        let caller = f.Fn("caller")
        let header = caller.Block()
        let body = caller.Block()
        let done = caller.Block()
        caller.body.AppendExpr(caller.entry, ExprKind.BRANCH,
            [caller.Value(f.bool), caller.Target(header), caller.Target(done)], payload: [0u64])
        let outside = caller.Apply(done, small.id)
        let largeCall = caller.Apply(header, large.id)
        let smallCall = caller.Apply(header, small.id)
        caller.Jump(header, body)
        caller.Jump(body, header)
        caller.Exit(done)
        caller.Verify()

        let pass = ArenaFunctionInline(f.pkg, policy: ArenaInlinePolicy(fuelBudget: 1))
        @Expect(pass.RunOnPackage(), 1)
        @Assert(!caller.body.IsDeleted(outside))
        @Assert(caller.body.IsDeleted(smallCall))
        @Assert(!caller.body.IsDeleted(largeCall))
        let reports = pass.GetFallbackDiagnostics()
        @Assert(reports.size >= 1)
        var sawFuel = false
        for (report in reports) {
            if (report.callee == large.id && report.reason == ArenaInlineFallbackReason.FUEL_EXHAUSTED) {
                sawFuel = true
                @Expect(report.functionName, "large")
                @Expect(report.callerName, "caller")
                @Expect(report.pass, "ArenaFunctionInline")
                @Expect(report.stage, "quick-specialize")
            }
        }
        @Assert(sawFuel)
        caller.Verify()
    }

    @TestCase
    func fallbackDiagnosticsDistinguishSizeAndCycle(): Unit {
        let f = OptPackageFixture()
        let large = f.Fn("tooLarge")
        let literal = ArenaOptLiteral(large.body, f.int, LiteralKind.INT, bits: 2)
        for (_ in 0..40) { large.body.AppendExpr(large.entry, ExprKind.CONSTANT, [literal], result: large.Value(f.int)) }
        large.Exit(large.entry)
        large.Verify()

        let recursive = f.Fn("recursive")
        recursive.Apply(recursive.entry, recursive.id)
        recursive.Exit(recursive.entry)
        recursive.Verify()

        let caller = f.Fn("diagnosticCaller")
        caller.Apply(caller.entry, large.id)
        caller.Apply(caller.entry, recursive.id)
        caller.Exit(caller.entry)
        caller.Verify()

        let pass = ArenaFunctionInline(f.pkg, policy: ArenaInlinePolicy(fuelBudget: 4096))
        pass.RunOnPackage()
        let reports = pass.GetFallbacks()
        var sawLarge = false
        var sawCycle = false
        for (report in reports) {
            if (report.callee == large.id && report.reason == ArenaInlineFallbackReason.TOO_LARGE) { sawLarge = true }
            if (report.callee == recursive.id && report.reason == ArenaInlineFallbackReason.CYCLE) { sawCycle = true }
        }
        @Assert(sawLarge)
        @Assert(sawCycle)
        caller.Verify()
        recursive.Verify()
    }

    // Codegen takes the generic TypeInfo of GET_TYPE_BY_MANGLED_NAME from parameter 0 of the enclosing function.
    @TestCase
    func calleeReadingItsOwnTypeInfoParameterIsNeverInlined(): Unit {
        for (kind in [IntrinsicKind.GET_TYPE_BY_MANGLED_NAME, IntrinsicKind.GET_TYPE_FOR_ANY]) {
            let f = OptPackageFixture()
            let callee = f.Fn("typeInfo")
            callee.body.AppendExpr(callee.entry, ExprKind.INTRINSIC, [], result: callee.Value(f.int),
                payload: [callee.body.StoreIds([f.int]).Pack(), UInt64(ArenaIntrinsicOrdinal(kind))])
            callee.Exit(callee.entry)
            let caller = f.Fn("caller")
            let call = caller.Apply(caller.entry, callee.id)
            caller.Exit(caller.entry)

            let pass = ArenaFunctionInline(f.pkg, policy: ArenaInlinePolicy(alwaysInline: [callee.id]))
            pass.RunOnPackage()
            @Expect(caller.body.IsDeleted(call), kind != IntrinsicKind.GET_TYPE_BY_MANGLED_NAME)
        }
    }

    // Inlining a region-owning callee into TRY_APPLY would redirect throws past END_REGION, leaking the local region.
    @TestCase
    func tryApplyDoesNotInlineRegionOwningCallee(): Unit {
        let f = OptPackageFixture()
        let callee = f.Fn("regionCallee")
        callee.body.AppendExpr(callee.entry, ExprKind.START_REGION, [])
        callee.body.AppendExpr(callee.entry, ExprKind.END_REGION, [])
        callee.Exit(callee.entry)
        callee.Verify()

        let caller = f.Fn("caller")
        let normal = caller.Block()
        let handler = caller.Block()
        let fnVal = caller.body.CreateValue(ARENA_FUNCTION, f.types.ReadFunction(callee.id).signature, meta: callee.id)
        let tryCall = caller.body.AppendExpr(caller.entry, ExprKind.TRY_APPLY,
            [fnVal, caller.Target(normal), caller.Target(handler)],
            result: caller.Value(f.unit), payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        caller.Exit(normal)
        caller.Exit(handler)
        caller.Verify()

        let pass = ArenaFunctionInline(f.pkg, policy: ArenaInlinePolicy(alwaysInline: [callee.id]))
        let inlined = pass.RunOnPackage()
        @Expect(inlined, 0)
        @Expect(caller.body.IsDeleted(tryCall), false)
        caller.Verify()
    }

    @TestCase
    func profileHotNumericLoopCalleePreservesBoostedThreshold(): Unit {
        let f = OptPackageFixture()
        let callee = f.Fn("hotNumeric", params: [f.int], ret: f.int)
        var acc = callee.params[0]
        let one = ArenaOptLiteral(callee.body, f.int, LiteralKind.INT, bits: 1)
        let oneVal = callee.Value(f.int)
        callee.body.AppendExpr(callee.entry, ExprKind.CONSTANT, [one], result: oneVal)
        // 42 arithmetic expressions + 1 constant + 1 exit = 44 > 40 (numeric single-caller cap),
        // <= 48 (profile-hot single-caller boost).
        for (_ in 0..42) {
            let next = callee.Value(f.int)
            callee.body.AppendExpr(callee.entry, ExprKind.ADD, [acc, oneVal], result: next, payload: [0u64])
            acc = next
        }
        callee.Exit(callee.entry, args: [acc])
        callee.Verify()

        let caller = f.Fn("loopCaller", params: [f.int], ret: f.int)
        let header = caller.Block()
        let done = caller.Block()
        caller.Jump(caller.entry, header)
        let call = caller.Apply(header, callee.id, args: [caller.params[0]], result: caller.Value(f.int))
        caller.body.AppendExpr(header, ExprKind.BRANCH,
            [caller.Value(f.bool), caller.Target(header), caller.Target(done)], payload: [0u64])
        caller.Exit(done, args: [caller.params[0]])
        caller.Verify()

        let pass = ArenaFunctionInline(f.pkg,
            policy: ArenaInlinePolicy(optimizationLevel: OptimizationLevel.O2, hotFuncs: [callee.id]))
        let inlined = pass.RunOnPackage()
        @Expect(inlined, 1)
        @Expect(caller.body.IsDeleted(call), true)
        caller.Verify()
    }
}
