package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.{DiagCategory, Diagnostic, DiagnosticEngine, DiagKindRefactor, DiagSeverityIndex, SourceManager}
import cjcj::utils.OverflowStrategy

// Rule findings and range reports live in per-function slots that stay empty
// until a worker has something to keep. A package that mixes silent and
// reporting functions must replay the same diagnostics, in the same order,
// for every job count.
private class LazySlotFixture {
    let c = CHIRContext()
    let b: CHIRBuilder
    let pkg: Package
    let sm = SourceManager()
    let file: UInt32

    init() {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage("lazy_slots")
        file = UInt32(sm.AddSource("lazy_slots.cj",
            "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\nn\no\np\nq\nr\ns\nt\nu\nv\nw\nx\n"))
    }

    func Location(line: UInt32): DebugLocation {
        DebugLocation("lazy_slots.cj", file, Position(line, 1), Position(line, 2))
    }

    func Diag(): DiagnosticEngine {
        let diag = DiagnosticEngine()
        diag.SetSourceManager(sm)
        diag.SetIsEmitter(false)
        return diag
    }

    func Entry(name: String, args: Array<Type>): (Function, BlockGroup, Block) {
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(args), c.GetUnitTy()), name, packageName: pkg.GetName())
        for (ty in args) { b.CreateParameter(ty, INVALID_LOCATION, fn) }
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let entry = b.CreateBlock(group)
        group.SetEntryBlock(entry)
        return (fn, group, entry)
    }

    // Function `i` divides its parameter on line `i + 1`; only the odd ones divide by zero.
    func AddDivisors(count: Int64): Unit {
        let ty = c.GetInt64Ty()
        for (i in 0..count) {
            let (fn, _, block) = Entry("div${i}", [ty])
            let divisor = b.CreateConstant(ty, IntLiteral(if (i % 2 == 1) { 0 } else { 3 }), block)
            block.AppendExpression(divisor)
            let quotient = b.CreateBinaryExpression(ExprKind.DIV, ty, fn.GetParam(0), divisor.GetResult().getOrThrow(),
                block, overflowStrategy: OverflowStrategy.NA)
            quotient.SetDebugLocation(Location(UInt32(i + 1)))
            block.AppendExpression(quotient)
            block.AppendExpression(b.CreateExit(None, block))
        }
    }

    // Function `i` reads a four-element VArray on line `i + 1`; only the odd ones read past the end.
    func AddVArrayReads(count: Int64): Unit {
        let element = c.GetInt64Ty()
        let array = c.GetVArrayTy(element, 4u64)
        for (i in 0..count) {
            let (fn, _, entry) = Entry("read${i}", [array])
            let index = b.CreateConstant(element, IntLiteral(if (i % 2 == 1) { 4 } else { 3 }), entry)
            entry.AppendExpression(index)
            let call = IntrisicCallContext(kind: IntrinsicKind.VARRAY_GET,
                args: ArrayList<Value>([fn.GetParam(0), index.GetResult().getOrThrow()]))
            // The pass checks plain and try intrinsics on one path; the plain form keeps each body to one block.
            let probe = b.CreateIntrinsic(element, call, entry)
            probe.SetDebugLocation(Location(UInt32(i + 1)))
            entry.AppendExpression(probe)
            entry.AppendExpression(b.CreateExit(None, entry))
        }
    }

    func Rules(jobs: Int64): Array<Diagnostic> {
        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 2)
        let diag = Diag()
        ArenaRulesChecking(diag).RunOnPackage(arena, jobs,
            headers: Some(ArenaRuleHeaders.FromDeclarations(arena, pkg)), reportUnused: false)
        return diag.GetCategoryDiagnostic(DiagCategory.CHIR)
    }

    func Ranges(jobs: Int64): Array<Diagnostic> {
        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 2)
        let diag = Diag()
        ArenaRangePropagation.RunOnPackage(arena, jobs, diag: Some(diag))
        let reports = ArrayList<Diagnostic>()
        for (diagnostic in diag.GetCategoryDiagnostic(DiagCategory.CHIR)) {
            if (diagnostic.rKind == DiagKindRefactor.chir_idx_out_of_bounds) { reports.add(diagnostic) }
        }
        return reports.toArray()
    }
}

@Test
class ArenaLazyReportSlotsTest {
    private func SameReports(serial: Array<Diagnostic>, parallel: Array<Diagnostic>, expected: Int64): Unit {
        @Assert(serial.size, expected)
        @Assert(parallel.size, expected)
        for (i in 0..expected) {
            @Expect(parallel[i].rKind == serial[i].rKind)
            @Expect(parallel[i].mainHint.range == serial[i].mainHint.range)
            @Expect(DiagSeverityIndex(parallel[i].diagSeverity), DiagSeverityIndex(serial[i].diagSeverity))
            @Expect(parallel[i].mainHint.str, serial[i].mainHint.str)
            @Expect(parallel[i].errorMessage, serial[i].errorMessage)
        }
    }

    @TestCase
    func sparseRuleFindingsReplayInFunctionOrder(): Unit {
        let f = LazySlotFixture()
        f.AddDivisors(12)
        let serial = f.Rules(1)
        SameReports(serial, f.Rules(4), 6)
        SameReports(serial, f.Rules(3), 6)
        for (k in 0..6) {
            // CompilerDiagnosticHandler prepends each report, so the last reporting function comes first.
            @Expect(serial[k].mainHint.range == ToRange(f.Location(UInt32(12 - 2 * k))))
        }
    }

    @TestCase
    func silentFunctionsLeaveNoRuleFindings(): Unit {
        let f = LazySlotFixture()
        let ty = f.c.GetInt64Ty()
        for (i in 0..6) {
            let (_, _, block) = f.Entry("quiet${i}", [ty])
            block.AppendExpression(f.b.CreateExit(None, block))
        }
        SameReports(f.Rules(1), f.Rules(4), 0)
    }

    @TestCase
    func sparseRangeReportsMatchAcrossJobs(): Unit {
        let f = LazySlotFixture()
        f.AddVArrayReads(10)
        let serial = f.Ranges(1)
        SameReports(serial, f.Ranges(4), 5)
        SameReports(serial, f.Ranges(3), 5)
        let lines = HashSet<Int64>()
        for (report in serial) {
            for (i in 0..10) {
                if (report.mainHint.range == ToRange(f.Location(UInt32(i + 1)))) { lines.add(i + 1) }
            }
        }
        @Expect(lines.size, 5)
        for (line in [2, 4, 6, 8, 10]) { @Expect(lines.contains(line)) }
    }

    @TestCase
    func inBoundsReadsLeaveNoRangeReports(): Unit {
        let f = LazySlotFixture()
        f.AddVArrayReads(1)
        SameReports(f.Ranges(1), f.Ranges(4), 0)
    }
}
