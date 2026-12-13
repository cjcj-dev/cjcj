package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::utils.OverflowStrategy
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class SignedMinRemainderTest {
    private func Cases(context: CHIRContext): Array<(IntType, Int64)> {
        return [(context.GetInt8Ty(), Int64(Int8.Min)),
            (context.GetInt16Ty(), Int64(Int16.Min)),
            (context.GetInt32Ty(), Int64(Int32.Min)),
            (context.GetInt64Ty(), Int64.Min),
            (context.GetIntNativeTy(), Int64(IntNative.Min))]
    }

    @TestCase
    func minimumRemainderAndDivisionHaveDifferentOverflowRules(): Unit {
        for ((ty, minimum) in Cases(CHIRContext())) {
            for (strategy in [OverflowStrategy.NA, OverflowStrategy.CHECKED,
                OverflowStrategy.WRAPPING, OverflowStrategy.THROWING, OverflowStrategy.SATURATING]) {
                let remainder = OverflowChecker.IsIntOverflow(ty.GetTypeKind(), ExprKind.MOD, minimum, -1, strategy)
                @Expect(remainder.isOverflow, false)
                @Expect(remainder.value, 0)
                let division = OverflowChecker.IsIntOverflow(ty.GetTypeKind(), ExprKind.DIV, minimum, -1, strategy)
                @Expect(division.isOverflow, true)
                let control = OverflowChecker.IsIntOverflow(ty.GetTypeKind(), ExprKind.MOD, -7, 3, strategy)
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
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("deferredErrors")
        let ty = context.GetInt64Ty()
        let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), ty), "divideByZero")
        let body = FixtureGroup(builder, fn)
        let block = body.Block()
        body.SetEntryBlock(block)
        let lhs = block.Constant(ty, IntLiteral(7))
        let rhs = block.Constant(ty, IntLiteral(0))
        let division = block.Binary(ExprKind.DIV, ty, lhs, rhs, overflowStrategy: OverflowStrategy.THROWING)
        let sourceManager = BasicSourceManager()
        let fileId = sourceManager.AddSource("deferred_errors.cj", "7 / 0")
        division.SetDebugLocation(DebugLocation("deferred_errors.cj", UInt32(fileId),
            Position(1u32, 1u32), Position(1u32, 6u32)))
        block.Exit(Some<FixtureOperand>(division))
        let diagnostics = BasicDiagnosticEngine()
        diagnostics.SetSourceManager(sourceManager)
        let arena = FixturePackage(pkg, metadata: false)
        let imported = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
        let analysis = ArenaConstAnalysis(imported)
        let expr = imported.ReadLink(imported.ReadBlock(0).lastExpr).prev
        @Expect(analysis.Value(imported.ReadExpr(expr).result).tag, ArenaConstCell.Top)
        @Expect(diagnostics.GetErrorCount(), 0u64)
        ArenaRulesChecking(diagnostics).RunOnPackage(arena, 2, reportUnused: false)
        @Expect(diagnostics.GetErrorCount(), 1u64)
    }

    @TestCase
    func constantAnalysisConsumesZeroWithoutOverflowDiagnostic(): Unit {
        let context = CHIRContext()
        for ((ty, minimum) in Cases(context)) {
            for (strategy in [OverflowStrategy.WRAPPING, OverflowStrategy.THROWING, OverflowStrategy.SATURATING]) {
                let builder = CHIRBuilder(context)
                let pkg = builder.CreatePackage("minimum_remainder")
                let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), ty), "minimumRemainder")
                let body = FixtureGroup(builder, fn)
                let block = body.Block()
                body.SetEntryBlock(block)
                let lhs = block.Constant(ty, IntLiteral(minimum))
                let rhs = block.Constant(ty, IntLiteral(-1))
                let remainder = block.Binary(ExprKind.MOD, ty, lhs, rhs, overflowStrategy: strategy)
                let sourceManager = BasicSourceManager()
                let sourceText = "${minimum} % -1"
                let sourcePath = "minimum_remainder.cj"
                let fileId = sourceManager.AddSource(sourcePath, sourceText)
                remainder.SetDebugLocation(DebugLocation(sourcePath, UInt32(fileId),
                    Position(1u32, 1u32), Position(1u32, UInt32(sourceText.size + 1))))
                block.Exit(Some<FixtureOperand>(remainder))
                let diagnostics = BasicDiagnosticEngine()
                diagnostics.SetSourceManager(sourceManager)
                let imported = FixturePackage(pkg).GetBody(0).getOrThrow()
                let analysis = ArenaConstAnalysis(imported)
                let expr = imported.ReadLink(imported.ReadBlock(0).lastExpr).prev
                let fact = analysis.Value(imported.ReadExpr(expr).result)
                @Expect(fact.IsConstant())
                @Expect(fact.value, 0u64)
                @Expect(diagnostics.GetErrorCount(), 0u64)
            }
        }
    }
}
