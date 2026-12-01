package cjcj::chir

import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, Range as BasicRange, SourceManager}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class UnreachableBranchCheckTest {
    @TestCase
    func elseIfWithDifferentScopeReportsBothArms(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("else_if")
        let boolTy = context.GetBoolTy()
        let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([boolTy]), context.GetUnitTy()), "probe")
        let flag = builder.CreateParameter(boolTy, DebugLocation(), fn)
        let body = builder.CreateBlockGroup(fn)
        fn.InitBody(body)
        let entry = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let taken = builder.CreateBlock(body)
        let elseIf = builder.CreateBlock(body)
        let yes = builder.CreateBlock(body)
        let no = builder.CreateBlock(body)
        let always = builder.CreateConstant(boolTy, BoolLiteral(true), entry)
        let outer = builder.CreateBranch(always.GetResult().getOrThrow(), taken, elseIf, entry)
        outer.SetSourceExpr(SourceExpr.IF_EXPR)
        entry.AppendExpressions(ArrayList<Expression>([always, outer]))
        let inner = builder.CreateBranch(flag, yes, no, elseIf)
        inner.SetSourceExpr(SourceExpr.IF_EXPR)
        elseIf.AppendExpression(inner)
        for (arm in [taken, yes, no]) { arm.AppendExpression(builder.CreateExit(None, arm)) }

        let sources = SourceManager()
        let path = "else_if.cj"
        let file = UInt32(sources.AddSource(path, "if (true) {} else if (flag) {\n    yes()\n} else {\n    no()\n}"))
        var span = DebugLocation(path, file, Position(1, 19), Position(5, 2), scopeInfo: ArrayList<Int64>([0]))
        elseIf.SetDebugLocation(span)
        span.SetScopeInfo(ArrayList<Int64>([0, 7]))
        inner.SetDebugLocation(span)
        yes.SetDebugLocation(DebugLocation(path, file, Position(2, 5), Position(2, 10)))
        no.SetDebugLocation(DebugLocation(path, file, Position(4, 5), Position(4, 9)))

        let diag = DiagnosticEngine()
        diag.SetSourceManager(sources)
        let analysis = ConstAnalysisWrapper(builder)
        analysis.RunOnPackage(pkg, diag, 1)
        UnreachableBranchCheck(analysis, diag, "else_if").RunOnFunc(fn)

        let warnings = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
        @Assert(warnings.size, 2)
        let ranges = HashSet<BasicRange>()
        for (warning in warnings) {
            @Expect(warning.rKind == DiagKindRefactor.chir_dce_unreachable_block_in_expression)
            ranges.add(warning.mainHint.range)
        }
        @Expect(ranges.contains(ToRange(yes.GetDebugLocation())))
        @Expect(ranges.contains(ToRange(no.GetDebugLocation())))
    }
}
