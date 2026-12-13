package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::utils.OverflowStrategy
import std.unittest.*
import std.unittest.testmacro.*

@Test
class SignedMinRemainderTest {
    private func Cases(): Array<(TypeKind, Int64)> {
        return [(TypeKind.TYPE_INT8, Int64(Int8.Min)),
            (TypeKind.TYPE_INT16, Int64(Int16.Min)),
            (TypeKind.TYPE_INT32, Int64(Int32.Min)),
            (TypeKind.TYPE_INT64, Int64.Min),
            (TypeKind.TYPE_INT_NATIVE, Int64(IntNative.Min))]
    }

    @TestCase
    func minimumRemainderAndDivisionHaveDifferentOverflowRules(): Unit {
        for ((ty, minimum) in Cases()) {
            for (strategy in [OverflowStrategy.NA, OverflowStrategy.CHECKED,
                OverflowStrategy.WRAPPING, OverflowStrategy.THROWING, OverflowStrategy.SATURATING]) {
                let remainder = OverflowChecker.IsIntOverflow(ty, ExprKind.MOD, minimum, -1, strategy)
                @Expect(remainder.isOverflow, false)
                @Expect(remainder.value, 0)
                let division = OverflowChecker.IsIntOverflow(ty, ExprKind.DIV, minimum, -1, strategy)
                @Expect(division.isOverflow, true)
                let control = OverflowChecker.IsIntOverflow(ty, ExprKind.MOD, -7, 3, strategy)
                @Expect(control.isOverflow, false)
                @Expect(control.value, -1)
            }
        }
    }

    @TestCase
    func zeroDivisorRemainsRejected(): Unit {
        for (kind in [ExprKind.MOD, ExprKind.DIV]) {
            var rejected = false
            try {
                let _ = OverflowChecker.IsIntOverflow(TypeKind.TYPE_INT64, kind, Int64.Min, 0,
                    OverflowStrategy.THROWING)
            } catch (_: IllegalArgumentException) {
                rejected = true
            }
            @Expect(rejected, true)
        }
    }

    @TestCase
    func deferredErrorsSurviveStableResultConsumers(): Unit {
        let builder = OptIR("deferredErrors")
        let context = builder.types
        let ty = context.GetInt64Ty()
        let fn = builder.Declare(context.GetFuncTy([], ty), "divideByZero")
        let block = fn.Group().Block()
        let lhs = block.Int(ty, 7)
        let rhs = block.Int(ty, 0)
        let division = block.Binary(ExprKind.DIV, ty, lhs, rhs, overflowStrategy: OverflowStrategy.THROWING)
        let sourceManager = BasicSourceManager()
        let fileId = sourceManager.AddSource("deferred_errors.cj", "7 / 0")
        block.Locate(division, DebugLocation("deferred_errors.cj", UInt32(fileId),
            Position(1u32, 1u32), Position(1u32, 6u32)))
        block.Exit(value: Some(division))
        let diagnostics = BasicDiagnosticEngine()
        diagnostics.SetSourceManager(sourceManager)
        let arena = builder.Finish()
        let arenaBody = arena.GetBody(fn.id).getOrThrow()
        let analysis = ArenaConstAnalysis(arenaBody)
        let expr = arenaBody.ReadLink(arenaBody.ReadBlock(0).lastExpr).prev
        @Expect(analysis.Value(arenaBody.ReadExpr(expr).result).tag, ArenaConstCell.Top)
        @Expect(diagnostics.GetErrorCount(), 0u64)
        ArenaRulesChecking(diagnostics).RunOnPackage(arena, 2, reportUnused: false)
        @Expect(diagnostics.GetErrorCount(), 1u64)
    }

    @TestCase
    func constantAnalysisConsumesZeroWithoutOverflowDiagnostic(): Unit {
        for ((kind, minimum) in Cases()) {
            for (strategy in [OverflowStrategy.WRAPPING, OverflowStrategy.THROWING, OverflowStrategy.SATURATING]) {
                let builder = OptIR("minimum_remainder")
                let context = builder.types
                let ty = context.GetBuiltinTy(kind)
                let fn = builder.Declare(context.GetFuncTy([], ty), "minimumRemainder")
                let block = fn.Group().Block()
                let lhs = block.Int(ty, minimum)
                let rhs = block.Int(ty, -1)
                let remainder = block.Binary(ExprKind.MOD, ty, lhs, rhs, overflowStrategy: strategy)
                let sourceManager = BasicSourceManager()
                let sourceText = "${minimum} % -1"
                let sourcePath = "minimum_remainder.cj"
                let fileId = sourceManager.AddSource(sourcePath, sourceText)
                block.Locate(remainder, DebugLocation(sourcePath, UInt32(fileId),
                    Position(1u32, 1u32), Position(1u32, UInt32(sourceText.size + 1))))
                block.Exit(value: Some(remainder))
                let diagnostics = BasicDiagnosticEngine()
                diagnostics.SetSourceManager(sourceManager)
                let arenaBody = builder.Finish().GetBody(fn.id).getOrThrow()
                let analysis = ArenaConstAnalysis(arenaBody)
                let expr = arenaBody.ReadLink(arenaBody.ReadBlock(0).lastExpr).prev
                let fact = analysis.Value(arenaBody.ReadExpr(expr).result)
                @Expect(fact.IsConstant())
                @Expect(fact.value, 0u64)
                @Expect(diagnostics.GetErrorCount(), 0u64)
            }
        }
    }
}
