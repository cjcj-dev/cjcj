package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.ser.{CHIRDeserializer, ChirArenaSerializer}
import std.collection.*
import std.core.Box as CoreBox
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.{DiagCategory, Diagnostic, DiagnosticEngine, DiagKindRefactor, DiagSeverityIndex, Linkage as BasicLinkage, SourceManager}
import cjcj::utils.OverflowStrategy
import cjcj::flatbuffers.DetachedBuffer

private class Phase5Fixture {
    let c = CHIRContext()
    let b: CHIRBuilder
    let pkg: Package
    let sm = SourceManager()
    let file: UInt32

    init() {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage("phase5")
        file = UInt32(sm.AddSource("phase5.cj", "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\nn\no\np\n"))
    }
    func Location(line: UInt32): DebugLocation { DebugLocation("phase5.cj", file, Position(line, 1), Position(line, 2)) }
    func Func(name: String, args!: Array<Type> = []): (Function, BlockGroup, Block) {
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(args), c.GetUnitTy()), name, packageName: pkg.GetName())
        for (ty in args) { b.CreateParameter(ty, INVALID_LOCATION, fn) }
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let entry = b.CreateBlock(group)
        group.SetEntryBlock(entry)
        return (fn, group, entry)
    }
    func Lit(block: Block, ty: Type, value: UInt64): Value {
        let expr = b.CreateConstant(ty, IntLiteral(value), block)
        block.AppendExpression(expr)
        return expr.GetResult().getOrThrow()
    }
    func Binary(block: Block, ty: Type, kind: ExprKind, x: Value, y: Value,
        strategy!: OverflowStrategy = OverflowStrategy.NA, line!: UInt32 = 1): Value {
        let e = b.CreateBinaryExpression(kind, ty, x, y, block, overflowStrategy: strategy)
        e.SetDebugLocation(Location(line))
        block.AppendExpression(e)
        return e.GetResult().getOrThrow()
    }
    func Exit(block: Block): Unit { block.AppendExpression(b.CreateExit(None, block)) }
    func Diag(): DiagnosticEngine {
        let diag = DiagnosticEngine()
        diag.SetSourceManager(sm)
        diag.SetIsEmitter(false)
        return diag
    }
    func Import(): ChirArenaPackage { BuildArenaPhase5BPackage(pkg, jobs: 2) }
    func Decode(buffer: DetachedBuffer): ChirArenaPackage {
        try {
            let bytes = Array<UInt8>(buffer.size, { i => unsafe { buffer.GetBufferPointer().read(i) } })
            return ChirArenaPackage.BuildFromWirePackage(CHIRDeserializer.DeserializeArena(bytes))
        } finally { buffer.close() }
    }
    func Arena(jobs: Int64, unused!: Bool = false): Array<Diagnostic> {
        let arena = Import()
        let diag = Diag()
        ArenaRulesChecking(diag).RunOnPackage(arena, jobs, reportUnused: unused)
        for (i in 0..arena.typeArena.FunctionCount()) {
            if (let Some(body) <- arena.GetBody(i)) { body.Freeze(verify: true) }
        }
        return diag.GetCategoryDiagnostic(DiagCategory.CHIR)
    }
}

@Test
class ArenaPhase5CTest {
    private func Parity(f: Phase5Fixture, expected: Int64): Unit {
        let serial = f.Arena(1)
        let diagnostics = f.Arena(4)
        @Assert(serial.size, expected)
        @Assert(diagnostics.size, expected)
        for (i in 0..expected) {
            @Expect(diagnostics[i].rKind == serial[i].rKind)
            @Expect(diagnostics[i].mainHint.range == serial[i].mainHint.range)
            @Expect(DiagSeverityIndex(diagnostics[i].diagSeverity), DiagSeverityIndex(serial[i].diagSeverity))
            @Expect(diagnostics[i].mainHint.str, serial[i].mainHint.str)
            @Expect(diagnostics[i].errorMessage, serial[i].errorMessage)
        }
    }

    @TestCase func divisorsReplayInFunctionOrder(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        for (i in 0..8) {
            let (fn, _, block) = f.Func("div${i}", args: [ty])
            f.Binary(block, ty, if (i % 2 == 0) { ExprKind.DIV } else { ExprKind.MOD }, fn.GetParam(0),
                f.Lit(block, ty, 0), line: UInt32(8 - i))
            f.Exit(block)
        }
        Parity(f, 8)
        let reports = f.Arena(3)
        @Assert(reports.size, 8)
        for (i in 0..8) {
            // CompilerDiagnosticHandler prepends each report to the category.
            @Expect(reports[i].mainHint.range == ToRange(f.Location(UInt32(i + 1))))
        }
    }

    @TestCase func throwingOverflowIsReportedAcrossWorkers(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt8Ty()
        let (_, _, block) = f.Func("overflow")
        f.Binary(block, ty, ExprKind.ADD, f.Lit(block, ty, 127), f.Lit(block, ty, 1),
            strategy: OverflowStrategy.THROWING)
        f.Exit(block)
        Parity(f, 1)
    }

    @TestCase func shiftsDiagnoseNegativeAndWidth(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt16Ty()
        let (fn, _, block) = f.Func("shift", args: [ty])
        f.Binary(block, ty, ExprKind.LSHIFT, fn.GetParam(0), f.Lit(block, ty, UInt64.Max), line: 1)
        f.Binary(block, ty, ExprKind.RSHIFT, fn.GetParam(0), f.Lit(block, ty, 16), line: 2)
        f.Exit(block)
        Parity(f, 2)
    }

    @TestCase func unreachableTryShiftAndFloatComparisonSkipDivisorDiagnostic(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt16Ty()
        let arr = f.c.GetVArrayTy(ty, 2)
        let dead = { block: Block =>
            f.Binary(block, ty, ExprKind.DIV, f.Lit(block, ty, 1), f.Lit(block, ty, 0), line: 6)
            f.Exit(block)
        }
        for (kind in [ExprKind.LSHIFT, ExprKind.RSHIFT]) {
            let (_, group, entry) = f.Func("shift${ExprKindIndex(kind)}")
            let ok = f.b.CreateBlock(group)
            let error = f.b.CreateBlock(group)
            let one = f.Lit(entry, ty, 1)
            entry.AppendExpression(f.b.CreateTryBinaryExpression(ty, kind, one, one, ok, error, entry))
            dead(error)
            f.Exit(ok)
        }
        for (floatTy in [f.c.GetFloat16Ty(), f.c.GetFloat32Ty(), f.c.GetFloat64Ty()]) {
            let (_, group, entry) = f.Func("float${TypeKindIndex(floatTy.GetTypeKind())}")
            let ok = f.b.CreateBlock(group)
            let positive = f.b.CreateBlock(group)
            let one = f.b.CreateConstant(floatTy, FloatLiteral(1.0), entry)
            let zero = f.b.CreateConstant(floatTy, FloatLiteral(0.0), entry)
            entry.AppendExpression(one)
            entry.AppendExpression(zero)
            let cond = f.Binary(entry, f.c.GetBoolTy(), ExprKind.LT, one.GetResult().getOrThrow(), zero.GetResult().getOrThrow())
            entry.AppendExpression(f.b.CreateBranch(cond, positive, ok, entry))
            dead(positive)
            f.Exit(ok)
        }
        let (fn, group, entry) = f.Func("castAndGet", args: [f.c.GetInt8Ty(), arr])
        let get = f.b.CreateBlock(group)
        let ok = f.b.CreateBlock(group)
        let error = f.b.CreateBlock(group)
        let cast = f.b.CreateTryNumericCast(ty, fn.GetParam(0), get, error, entry)
        entry.AppendExpression(cast)
        let args = ArrayList<Value>([fn.GetParam(1), f.Lit(get, f.c.GetInt64Ty(), 1)])
        get.AppendExpression(f.b.CreateTryIntrinsic(ty, IntrisicCallContext(kind: IntrinsicKind.VARRAY_GET, args: args), ok, error, get))
        dead(error)
        // A reachable division ensures that the diagnostic still runs.
        f.Binary(ok, ty, ExprKind.DIV, f.Lit(ok, ty, 1), f.Lit(ok, ty, 0), line: 9)
        f.Exit(ok)
        let reports = f.Arena(4)
        @Assert(reports.size, 1)
        @Expect(reports[0].rKind == DiagKindRefactor.chir_divisor_is_zero)
        @Expect(reports[0].mainHint.range == ToRange(f.Location(9)))
    }

    @TestCase func constantFloatArithmeticComparisonPrunesDeadDivisor(): Unit {
        let f = Phase5Fixture()
        for (ty in [f.c.GetFloat16Ty(), f.c.GetFloat32Ty(), f.c.GetFloat64Ty()]) {
            let (_, group, entry) = f.Func("sum${TypeKindIndex(ty.GetTypeKind())}")
            let dead = f.b.CreateBlock(group)
            let live = f.b.CreateBlock(group)
            let one = f.b.CreateConstant(ty, FloatLiteral(1.0), entry)
            let zero = f.b.CreateConstant(ty, FloatLiteral(0.0), entry)
            entry.AppendExpression(one)
            entry.AppendExpression(zero)
            let x = one.GetResult().getOrThrow()
            let sum = f.Binary(entry, ty, ExprKind.ADD, x, x)
            let cond = f.Binary(entry, f.c.GetBoolTy(), ExprKind.LT, sum, zero.GetResult().getOrThrow())
            entry.AppendExpression(f.b.CreateBranch(cond, dead, live, entry))
            let intTy = f.c.GetInt64Ty()
            f.Binary(dead, intTy, ExprKind.DIV, f.Lit(dead, intTy, 1), f.Lit(dead, intTy, 0), line: 6)
            f.Exit(dead)
            f.Exit(live)
        }
        let pkg = f.Import()
        for (id in 0..pkg.typeArena.FunctionCount()) {
            let body = pkg.GetBody(id).getOrThrow()
            let flow = ArenaRangeAnalysis(body, refine: false)
            let branch = body.ReadBlock(body.ReadGroup(body.RootGroup()).entry).lastExpr
            @Expect(!flow.IsReachable(body.ReadValue(body.Operand(branch, 1)).meta))
            @Expect(flow.IsReachable(body.ReadValue(body.Operand(branch, 2)).meta))
        }
        for (report in f.Arena(2)) { @Expect(report.rKind != DiagKindRefactor.chir_divisor_is_zero) }
    }

    @TestCase func signedAndUnsignedWrappingStayInType(): Unit {
        let f = Phase5Fixture()
        let (_, _, block) = f.Func("wrap")
        for ((ty, limit) in [(f.c.GetUInt8Ty(), 255u64), (f.c.GetInt8Ty(), 127u64),
            (f.c.GetUInt64Ty(), UInt64.Max), (f.c.GetInt64Ty(), UInt64(Int64.Max))]) {
            f.Binary(block, ty, ExprKind.ADD, f.Lit(block, ty, limit), f.Lit(block, ty, 1),
                strategy: OverflowStrategy.WRAPPING)
        }
        f.Exit(block)
        Parity(f, 0)
        let body = f.Import().GetBody(0).getOrThrow()
        let flow = ArenaRangeAnalysis(body)
        let visited = CoreBox<Int64>(0)
        flow.Visit({ e =>
            if (ArenaKind(body, e) == ExprKind.ADD) {
                let v = body.ReadExpr(e).result
                let r = flow.Range(v)
                @Expect(r.Single())
                // Zero is the lowest unsigned rank. Signed minima also have rank zero.
                @Expect(r.lo, 0u64)
                visited.value++
            }
        })
        @Expect(visited.value, 4)
        body.Freeze(verify: true)
    }

    private func AddBranch(f: Phase5Fixture, skip: Bool): BlockGroup {
        let (fn, group, entry) = f.Func("branch")
        if (skip) { fn.SetSkipCheck(SkipKind.SKIP_DCE_WARNING) }
        let yes = f.b.CreateBlock(group)
        let no = f.b.CreateBlock(group)
        let cond = f.b.CreateConstant(f.c.GetBoolTy(), BoolLiteral(false), entry)
        entry.AppendExpression(cond)
        let br = f.b.CreateBranch(cond.GetResult().getOrThrow(), yes, no, entry)
        br.SetSourceExpr(SourceExpr.IF_EXPR)
        yes.SetDebugLocation(f.Location(3))
        no.SetDebugLocation(f.Location(4))
        entry.AppendExpression(br)
        f.Exit(yes)
        f.Exit(no)
        return group
    }

    @TestCase func unreachableBranchLocationIsStableAcrossWorkers(): Unit {
        let f = Phase5Fixture()
        AddBranch(f, false)
        Parity(f, 1)
    }

    @TestCase func structuralReachabilityKeepsUntakenArmsOutOfDisconnectedDiagnostics(): Unit {
        let f = Phase5Fixture()
        let group = AddBranch(f, false)
        let orphan = f.b.CreateBlock(group)
        orphan.SetDebugLocation(f.Location(9))
        let expr = f.b.CreateConstant(f.c.GetInt64Ty(), IntLiteral(9), orphan)
        expr.SetDebugLocation(f.Location(10))
        orphan.AppendExpression(expr)
        f.Exit(orphan)
        Parity(f, 2)
    }

    @TestCase func functionSkipSuppressesBranchWarning(): Unit {
        let f = Phase5Fixture()
        AddBranch(f, true)
        Parity(f, 0)
    }

    @TestCase func disconnectedCodeUsesTerminalHint(): Unit {
        let f = Phase5Fixture()
        let (_, group, entry) = f.Func("disconnected")
        let orphan = f.b.CreateBlock(group)
        orphan.SetDebugLocation(f.Location(2))
        let expr = f.b.CreateConstant(f.c.GetInt64Ty(), IntLiteral(9), orphan)
        expr.SetDebugLocation(f.Location(5))
        orphan.AppendExpression(expr)
        f.Exit(orphan)
        f.Exit(entry)
        Parity(f, 1)
        let report = f.Arena(2)[0]
        @Assert(report.otherHints.size, 1)
        @Expect(report.otherHints[0].range == ToRange(f.Location(2)))
    }

    @TestCase func disconnectedCodeWithIncompleteTerminalHintIsSilent(): Unit {
        let f = Phase5Fixture()
        let (_, group, entry) = f.Func("incompleteHint")
        let orphan = f.b.CreateBlock(group)
        orphan.SetDebugLocation(DebugLocation("phase5.cj", f.file, Position(5, 1), Position()))
        let expr = f.b.CreateConstant(f.c.GetInt64Ty(), IntLiteral(9), orphan)
        expr.SetDebugLocation(DebugLocation("phase5.cj", f.file, Position(5, 2), Position(5, 3)))
        orphan.AppendExpression(expr)
        f.Exit(orphan)
        f.Exit(entry)
        Parity(f, 0)
    }

    @TestCase func knownComparisonAndBranchFoldTogether(): Unit {
        let f = Phase5Fixture()
        let (_, group, entry) = f.Func("fold")
        let ty = f.c.GetInt64Ty()
        let cond = f.Binary(entry, f.c.GetBoolTy(), ExprKind.LT, f.Lit(entry, ty, 2), f.Lit(entry, ty, 7))
        let left = f.b.CreateBlock(group)
        let right = f.b.CreateBlock(group)
        entry.AppendExpression(f.b.CreateBranch(cond, left, right, entry))
        f.Exit(left)
        f.Exit(right)
        let pkg = f.Import()
        let body = pkg.GetBody(0).getOrThrow()
        let comparison = body.ReadBlock(0).lastExpr - 1
        let value = body.ReadExpr(comparison).result
        let target = body.Operand(body.ReadBlock(0).lastExpr, 1)
        ArenaRangePropagation.RunOnPackage(pkg, 2)
        let verified = body.Freeze(verify: true)
        let term = verified.ReadBlock(0).lastExpr
        @Assert(ArenaKind(body, term) == ExprKind.GOTO)
        @Expect(verified.Operand(term, 0), target)
        let folded = verified.ReadValue(value).defExpr
        @Assert(ArenaKind(body, folded) == ExprKind.CONSTANT)
        @Expect(body.Types().ReadConstant(body.ReadValue(body.Operand(folded, 0)).meta).bits, 1u64)
    }

    @TestCase func signedRightShiftWithUnsignedCount(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        let (_, _, entry) = f.Func("signedShift")
        f.Binary(entry, ty, ExprKind.RSHIFT, f.Lit(entry, ty, UInt64.Max - 7), f.Lit(entry, f.c.GetUInt64Ty(), 2))
        f.Exit(entry)
        let pkg = f.Import()
        let body = pkg.GetBody(0).getOrThrow()
        let result = body.ReadExpr(body.ReadBlock(0).lastExpr - 1).result
        @Expect(ArenaConstAnalysis(body).Value(result).value, UInt64.Max - 1)
        @Assert(ArenaRangePropagation.RunOnPackage(pkg, 1), 1)
        let folded = body.ReadValue(result).defExpr
        @Assert(ArenaKind(body, folded) == ExprKind.CONSTANT)
        @Expect(body.Types().ReadConstant(body.ReadValue(body.Operand(folded, 0)).meta).bits, UInt64.Max - 1)
    }

    @TestCase func unknownExponentDistinguishesZeroAndOne(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        let (fn, _, entry) = f.Func("powers", args: [f.c.GetUInt64Ty()])
        let zero = f.Lit(entry, ty, 0)
        let one = f.Lit(entry, ty, 1)
        let exponent = f.Lit(entry, f.c.GetUInt64Ty(), 0)
        f.Binary(entry, ty, ExprKind.EXP, zero, exponent)
        f.Binary(entry, ty, ExprKind.EXP, zero, fn.GetParam(0))
        f.Binary(entry, ty, ExprKind.EXP, one, fn.GetParam(0))
        f.Exit(entry)
        let pkg = f.Import()
        let body = pkg.GetBody(0).getOrThrow()
        let exitId = body.ReadBlock(0).lastExpr
        let facts = ArenaConstAnalysis(body)
        let zeroToZero = body.ReadExpr(exitId - 3).result
        let zeroToUnknown = body.ReadExpr(exitId - 2).result
        let oneToUnknown = body.ReadExpr(exitId - 1).result
        @Expect(facts.Value(zeroToZero).value, 1u64)
        @Expect(facts.Value(zeroToUnknown).tag, ArenaConstCell.Top)
        @Expect(facts.Value(oneToUnknown).tag, ArenaConstCell.Int)
        @Expect(facts.Value(oneToUnknown).value, 1u64)
        @Expect(ArenaRangePropagation.RunOnPackage(pkg, 1), 2)
        @Expect(ArenaKind(body, body.ReadValue(zeroToUnknown).defExpr) == ExprKind.EXP)
        for (id in [zeroToZero, oneToUnknown]) {
            let def = body.ReadValue(id).defExpr
            @Assert(ArenaKind(body, def) == ExprKind.CONSTANT)
            @Expect(body.Types().ReadConstant(body.ReadValue(body.Operand(def, 0)).meta).bits, 1u64)
        }
    }

    @TestCase func nativeShiftComparisonFoldsAtTargetWidth(): Unit {
        for (width in [32u64, 64u64]) {
            let f = Phase5Fixture()
            let (_, _, entry) = f.Func("nativeShift")
            let ty = f.c.GetUIntNativeTy()
            let value = f.Lit(entry, ty, 0x80000000)
            let amount = f.Lit(entry, f.c.GetInt64Ty(), 1)
            let shifted = f.Binary(entry, ty, ExprKind.LSHIFT, value, amount)
            f.Binary(entry, f.c.GetBoolTy(), ExprKind.EQUAL, shifted, f.Lit(entry, ty, 0))
            f.Exit(entry)
            let pkg = f.Import()
            let body = pkg.GetBody(0).getOrThrow()
            let result = body.ReadExpr(body.ReadBlock(0).lastExpr - 1).result
            @Expect(ArenaRangePropagation.RunOnPackage(pkg, 2, targetPtrBits: width), 2)
            let folded = body.Freeze(verify: true).ReadValue(result).defExpr
            @Assert(ArenaKind(body, folded) == ExprKind.CONSTANT)
            @Expect(body.Types().ReadConstant(body.ReadValue(body.Operand(folded, 0)).meta).bits,
                if (width == 32) { 1u64 } else { 0u64 })
        }
    }

    @TestCase func marksThrowingAdditionOnlyWhereRangeProvesNoOverflow(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        let (fn, group, entry) = f.Func("boundedAdd", args: [ty])
        let value = fn.GetParam(0)
        let one = f.Lit(entry, ty, 1)
        let limit = f.Lit(entry, ty, 10)
        f.Binary(entry, ty, ExprKind.ADD, value, one, strategy: OverflowStrategy.THROWING)
        let cond = f.Binary(entry, f.c.GetBoolTy(), ExprKind.LT, value, limit)
        let bounded = f.b.CreateBlock(group)
        let other = f.b.CreateBlock(group)
        entry.AppendExpression(f.b.CreateBranch(cond, bounded, other, entry))
        f.Binary(bounded, ty, ExprKind.ADD, value, one, strategy: OverflowStrategy.THROWING)
        f.Exit(bounded)
        f.Exit(other)

        let pkg = f.Import()
        let body = pkg.GetBody(0).getOrThrow()
        let unproven = body.ReadBlock(0).lastExpr - 2
        let proven = body.ReadBlock(1).firstExpr
        @Expect(ArenaRangePropagation.RunOnPackage(pkg, 1), 1)
        body.Freeze(verify: true)
        @Assert(ArenaKind(body, unproven) == ExprKind.ADD && ArenaKind(body, proven) == ExprKind.ADD)
        let tag = CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO
        @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(unproven), tag, 0), 0u64)
        @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(proven), tag, 0), 1u64)
    }

    @TestCase func boundedShiftsAndProductsProveChainedArithmetic(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        let (fn, _, entry) = f.Func("boundedArithmetic", args: [ty, ty])
        let x = fn.GetParam(0)
        let y = fn.GetParam(1)
        let mask = f.Lit(entry, ty, 0x3fff)
        let amount = f.Lit(entry, f.c.GetUInt64Ty(), 14)
        let lowX = f.Binary(entry, ty, ExprKind.BITAND, x, mask)
        let lowY = f.Binary(entry, ty, ExprKind.BITAND, y, mask)
        let highX = f.Binary(entry, ty, ExprKind.RSHIFT, x, amount)
        let shifted = f.Binary(entry, ty, ExprKind.LSHIFT, lowX, amount)
        let product = f.Binary(entry, ty, ExprKind.MUL, lowX, lowY, strategy: OverflowStrategy.THROWING)
        f.Binary(entry, ty, ExprKind.MUL, highX, lowY, strategy: OverflowStrategy.THROWING)
        f.Binary(entry, ty, ExprKind.ADD, product, shifted, strategy: OverflowStrategy.THROWING)
        f.Binary(entry, ty, ExprKind.ADD, product, x, strategy: OverflowStrategy.THROWING)
        f.Exit(entry)

        let pkg = f.Import()
        let body = pkg.GetBody(0).getOrThrow()
        let exit = body.ReadBlock(0).lastExpr
        ArenaRangePropagation.RunOnPackage(pkg, 1)
        body.Freeze(verify: true)
        for ((distance, proven) in [(4u32, 1u64), (3u32, 1u64), (2u32, 1u64), (1u32, 0u64)]) {
            let e = exit - distance
            @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(e), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0), proven)
        }
    }

    @TestCase func productBoundsAccountForSignsAndWrapping(): Unit {
        for ((kind, signed) in [(TypeKind.TYPE_INT8, true), (TypeKind.TYPE_UINT8, false)]) {
            let f = OptPackageFixture()
            let ty = f.Ty(kind)
            let fn = f.Fn("product", params: [ty])
            let num = ArenaNumberFor(fn.body, fn.params[0])
            let mask = ArenaOptLiteral(fn.body, ty, LiteralKind.INT, bits: 7)
            let factor = ArenaOptLiteral(fn.body, ty, LiteralKind.INT, bits: if (signed) { 0xfd } else { 3u64 })
            let tooLarge = ArenaOptLiteral(fn.body, ty, LiteralKind.INT, bits: 64)
            let masked = fn.Value(ty)
            let exact = fn.Value(ty)
            let wrapping = fn.Value(ty)
            fn.body.AppendExpr(fn.entry, ExprKind.BITAND, [fn.params[0], mask], result: masked, payload: [0u64])
            fn.body.AppendExpr(fn.entry, ExprKind.MUL, [masked, factor], result: exact, payload: [2u64])
            fn.body.AppendExpr(fn.entry, ExprKind.MUL, [masked, tooLarge], result: wrapping, payload: [2u64])
            fn.Exit(fn.entry)
            fn.Verify()

            let flow = ArenaRangeAnalysis(fn.body)
            flow.Visit({ e =>
                if (ArenaKind(fn.body, e) == ExprKind.EXIT) {
                    let expected = if (signed) { ArenaInterval(num.Rank(0xeb), num.Rank(0)) }
                        else { ArenaInterval(0, 21) }
                    @Expect(flow.Range(exact).Same(expected))
                    @Expect(flow.Range(wrapping).Same(num.Top()))
                }
            })
        }
    }

    @TestCase func divisionProofRequiresNonzeroAndExcludesSignedMinOverMinusOne(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        let (fn, group, entry) = f.Func("boundedDivide", args: [ty, ty])
        let dividend = fn.GetParam(0)
        let divisor = fn.GetParam(1)
        let minusOne = f.Lit(entry, ty, UInt64.Max)
        let zero = f.Lit(entry, ty, 0)
        f.Binary(entry, ty, ExprKind.MOD, dividend, minusOne, strategy: OverflowStrategy.THROWING)
        f.Binary(entry, ty, ExprKind.DIV, dividend, divisor, strategy: OverflowStrategy.THROWING)
        let cond = f.Binary(entry, f.c.GetBoolTy(), ExprKind.GT, divisor, zero)
        let positive = f.b.CreateBlock(group)
        let other = f.b.CreateBlock(group)
        entry.AppendExpression(f.b.CreateBranch(cond, positive, other, entry))
        f.Binary(positive, ty, ExprKind.MOD, dividend, divisor, strategy: OverflowStrategy.WRAPPING)
        f.Exit(positive)
        f.Exit(other)
        let pkg = f.Import()
        let body = pkg.GetBody(0).getOrThrow()
        let unguarded = body.ReadBlock(0).lastExpr - 3
        let guarded = body.ReadBlock(1).firstExpr
        ArenaRangePropagation.RunOnPackage(pkg, 1)
        body.Freeze(verify: true)
        let tag = CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO
        @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(unguarded), tag, 0), 0u64)
        @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(unguarded + 1), tag, 0), 0u64)
        @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(guarded), tag, 0), 1u64)
    }

    @TestCase func branchFactsDoNotLeakThroughJoin(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetUInt64Ty()
        let (fn, group, entry) = f.Func("refine", args: [ty])
        let x = fn.GetParam(0)
        let c = f.Binary(entry, f.c.GetBoolTy(), ExprKind.LT, x, f.Lit(entry, ty, 8))
        let left = f.b.CreateBlock(group)
        let right = f.b.CreateBlock(group)
        let join = f.b.CreateBlock(group)
        entry.AppendExpression(f.b.CreateBranch(c, left, right, entry))
        left.AppendExpression(f.b.CreateGoTo(join, left))
        right.AppendExpression(f.b.CreateGoTo(join, right))
        f.Exit(join)
        let body = f.Import().GetBody(0).getOrThrow()
        let flow = ArenaRangeAnalysis(body)
        let arg = body.Operand(body.ReadBlock(0).lastExpr - 1, 0)
        let checked = CoreBox<Int64>(0)
        flow.Visit({ e =>
            let block = body.ReadLink(e).parent
            if (block > 0) {
                let range = flow.Range(arg)
                @Expect(range.lo, if (block == 2) { 8u64 } else { 0u64 })
                @Expect(range.hi, if (block == 1) { 7u64 } else { UInt64.Max })
                checked.value++
            }
        })
        @Expect(checked.value, 3)
        body.Freeze(verify: true)
    }

    private func ArrayFixture(f: Phase5Fixture, index: Int64): ChirArenaPackage {
        let ty = f.c.GetInt64Ty()
        let array = f.c.GetVArrayTy(ty, 4)
        let (fn, _, entry) = f.Func("varray", args: [array])
        let arg = f.Lit(entry, ty, BCHIRUInt64FromCell(index))
        let get = f.b.CreateIntrinsic(ty, IntrisicCallContext(kind: IntrinsicKind.VARRAY_GET,
            args: ArrayList<Value>([fn.GetParam(0), arg])), entry)
        get.SetDebugLocation(f.Location(1))
        entry.AppendExpression(get)
        f.Exit(entry)
        return f.Import()
    }

    @TestCase func boundsProofRetainsOtherAnnotations(): Unit {
        let pkg = ArrayFixture(Phase5Fixture(), 3)
        let body = pkg.GetBody(0).getOrThrow()
        body.SetExprAnnotations(1, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, 1)])
        @Expect(ArenaRangePropagation.RunOnPackage(pkg, 2), 1)
        let rows = body.ExprAnnotations(1)
        @Expect(ArenaAnnotationBits(body, rows, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 1), 0u64)
        @Expect(ArenaAnnotationBits(body, rows, CHIRFB_ANNOTATION_SKIP_CHECK, 0), 1u64)
        @Expect(ArenaRangePropagation.RunOnPackage(pkg, 2), 0)
        body.Freeze(verify: true)
    }

    @TestCase func setExprAnnotationReplacesKindAndKeepsOtherRowsInOrder(): Unit {
        let pkg = ArrayFixture(Phase5Fixture(), 3)
        let body = pkg.GetBody(0).getOrThrow()
        body.SetExprAnnotations(1, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 1),
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, 1)])
        ArenaSetExprAnnotation(body, 1, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 0)
        let rows = body.ExprAnnotations(1)
        @Expect(Int64(rows.len), 2)
        @Expect(body.ReadAnnotation(rows, 0).kind, CHIRFB_ANNOTATION_SKIP_CHECK)
        @Expect(body.ReadAnnotation(rows, 0).bits, 1u64)
        @Expect(body.ReadAnnotation(rows, 1).kind, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND)
        @Expect(body.ReadAnnotation(rows, 1).bits, 0u64)
        @Expect(body.ReadAnnotation(rows, 1).present, true)
        ArenaSetExprAnnotation(body, 1, CHIRFB_ANNOTATION_SKIP_CHECK, 0)
        let again = body.ExprAnnotations(1)
        @Expect(Int64(again.len), 2)
        @Expect(body.ReadAnnotation(again, 0).kind, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND)
        @Expect(body.ReadAnnotation(again, 1).kind, CHIRFB_ANNOTATION_SKIP_CHECK)
        @Expect(body.ReadAnnotation(again, 1).bits, 0u64)
        body.Freeze(verify: true)
    }

    @TestCase func setExprAnnotationOnBareExprAddsSingleRow(): Unit {
        let pkg = ArrayFixture(Phase5Fixture(), 3)
        let body = pkg.GetBody(0).getOrThrow()
        body.SetExprAnnotations(1, [])
        ArenaSetExprAnnotation(body, 1, CHIRFB_ANNOTATION_SKIP_CHECK, 1)
        let rows = body.ExprAnnotations(1)
        @Expect(Int64(rows.len), 1)
        @Expect(ArenaAnnotationBits(body, rows, CHIRFB_ANNOTATION_SKIP_CHECK, 0), 1u64)
        body.Freeze(verify: true)
    }

    @TestCase func outOfBoundsKeepsCheckAndMatchesDiagnostic(): Unit {
        for (index in [-1, 4]) {
            let f = Phase5Fixture()
            let pkg = ArrayFixture(f, index)
            let body = pkg.GetBody(0).getOrThrow()
            Parity(f, 1)
            ArenaRangePropagation.RunOnPackage(pkg, 2)
            @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(1), CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 1), 1u64)
            body.Freeze(verify: true)
        }
    }

    @TestCase func nonSingletonOutOfBoundsIntervalEmitsIndexDiagnostic(): Unit {
        for ((lo, hi) in [(3, 4), (-3, -1), (1, 3), (-1, 1)]) {
            let f = Phase5Fixture()
            let ty = f.c.GetInt64Ty()
            let array = f.c.GetVArrayTy(ty, 2)
            let (fn, group, entry) = f.Func("index", args: [array, f.c.GetBoolTy()])
            let left = f.b.CreateBlock(group)
            let right = f.b.CreateBlock(group)
            let join = f.b.CreateBlock(group)
            let alloc = f.b.CreateAllocate(f.c.GetRefTy(ty), ty, entry)
            entry.AppendExpression(alloc)
            let cell = alloc.GetResult().getOrThrow()
            entry.AppendExpression(f.b.CreateBranch(fn.GetParam(1), left, right, entry))
            for ((b, n) in [(left, lo), (right, hi)]) {
                b.AppendExpression(f.b.CreateStore(f.Lit(b, ty, BCHIRUInt64FromCell(n)), cell, b))
                b.AppendExpression(f.b.CreateGoTo(join, b))
            }
            let load = f.b.CreateLoad(ty, cell, join)
            join.AppendExpression(load)
            let args = ArrayList<Value>([fn.GetParam(0), load.GetResult().getOrThrow()])
            let get = f.b.CreateIntrinsic(ty, IntrisicCallContext(kind: IntrinsicKind.VARRAY_GET, args: args), join)
            get.SetDebugLocation(f.Location(7))
            join.AppendExpression(get)
            f.Exit(join)
            let reports = f.Arena(2)
            if (hi < 0 || lo >= 2) {
                @Assert(reports.size, 1)
                @Expect(reports[0].rKind == DiagKindRefactor.chir_idx_out_of_bounds)
                @Expect(reports[0].mainHint.range == ToRange(f.Location(7)))
                @Expect(reports[0].mainHint.str.contains("[${lo}, ${hi}]"))
            } else { @Expect(reports.size, 0) }
        }
    }

    @TestCase func arrayMethodIndexUsesInitializedLength(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        let def = f.b.CreateStructDef("std.core", "Array")
        def.SetSrcCodeIdentifier("Array")
        f.pkg.AddStruct(def)
        let array = f.c.GetStructTy(def, ArrayList<Type>())
        def.SetType(array)
        for (name in ["data", "start", "length"]) { def.AddInstanceVar(MemberVarInfo(name, ty)) }
        let addr = f.c.GetRefTy(array)
        let unit = f.c.GetUnitTy()
        let ctor = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([addr]), unit),
            "arrayInit", srcCodeIdentifier: "init", packageName: "std.core")
        let get = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([addr, ty]), ty),
            "arrayGet", srcCodeIdentifier: "get", packageName: "std.core")
        ctor.SetOuterDeclaredOrExtendedDef(def)
        get.SetOuterDeclaredOrExtendedDef(def)
        let (_, _, block) = f.Func("emptyArray")
        let alloc = f.b.CreateAllocate(addr, array, block)
        block.AppendExpression(alloc)
        let cell = alloc.GetResult().getOrThrow()
        block.AppendExpression(f.b.CreateApply(unit, ctor, FuncCallContext(args: ArrayList<Value>([cell])), block))
        let access = f.b.CreateApply(ty, get, FuncCallContext(args: ArrayList<Value>([cell, f.Lit(block, ty, 0)])), block)
        access.SetDebugLocation(f.Location(3))
        block.AppendExpression(access)
        f.Exit(block)
        Parity(f, 1)
    }

    @TestCase func safeIntervalMarksCheckedArithmetic(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetUInt8Ty()
        let (fn, group, entry) = f.Func("safeAdd", args: [ty])
        let small = f.b.CreateBlock(group)
        let wide = f.b.CreateBlock(group)
        let flag = f.Binary(entry, f.c.GetBoolTy(), ExprKind.LT, fn.GetParam(0), f.Lit(entry, ty, 100))
        entry.AppendExpression(f.b.CreateBranch(flag, small, wide, entry))
        for (block in [small, wide]) {
            f.Binary(block, ty, ExprKind.ADD, fn.GetParam(0), f.Lit(block, ty, 2), strategy: OverflowStrategy.THROWING)
            f.Exit(block)
        }
        let pkg = f.Import()
        let body = pkg.GetBody(0).getOrThrow()
        ArenaRangePropagation.RunOnPackage(pkg, 2)
        for (block in 1u32..3u32) {
            let e = body.ReadLink(body.ReadBlock(block).lastExpr).prev
            @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(e), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0),
                if (block == 1) { 1u64 } else { 0u64 })
        }
        body.Freeze(verify: true)
    }

    @TestCase func integerCastPreservesBoundsForCheckedArithmetic(): Unit {
        for (fits in [true, false]) {
            let f = Phase5Fixture()
            let input = if (fits) { f.c.GetUInt8Ty() } else { f.c.GetInt16Ty() }
            let target = f.c.GetInt64Ty()
            let (fn, _, entry) = f.Func("extend", args: [input])
            let cast = f.b.CreateNumericCast(target, fn.GetParam(0), entry, overflowStrategy: OverflowStrategy.NA)
            entry.AppendExpression(cast)
            f.Binary(entry, target, ExprKind.ADD, cast.GetResult().getOrThrow(),
                f.Lit(entry, target, UInt64(Int64.Max) - 255), strategy: OverflowStrategy.THROWING)
            f.Exit(entry)

            let pkg = f.Import()
            ArenaRangePropagation.RunOnPackage(pkg, 1)
            let body = pkg.GetBody(0).getOrThrow()
            let sum = body.ReadLink(body.ReadBlock(0).lastExpr).prev
            @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(sum), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0),
                if (fits) { 1u64 } else { 0u64 })
            ChirArenaVerifier.Verify(body)
        }
    }

    @TestCase func readOnlyAssignmentMatchesVariableInitialization(): Unit {
        let f = Phase5Fixture()
        let (_, _, entry) = f.Func("assign")
        DuplicateAssignment(f, entry)
        Parity(f, 1)
    }

    private func DuplicateAssignment(f: Phase5Fixture, entry: Block, firstLine!: UInt32 = 1): Unit {
        let ty = f.c.GetInt64Ty()
        let alloc = f.b.CreateAllocate(f.c.GetRefTy(ty), ty, entry)
        entry.AppendExpression(alloc)
        let value = alloc.GetResult().getOrThrow()
        value.EnableAttr(Attribute.READONLY)
        let debug = f.b.CreateDebug(f.c.GetUnitTy(), value, "x", entry)
        entry.AppendExpression(debug)
        let number = f.Lit(entry, ty, 1)
        for (i in 0u32..2u32) {
            let store = f.b.CreateStore(number, value, entry)
            store.SetDebugLocation(f.Location(firstLine + i))
            entry.AppendExpression(store)
        }
        f.Exit(entry)
    }

    @TestCase func nothingParamFunctionSkipsDuplicateLetAssignmentDiagnostic(): Unit {
        let f = Phase5Fixture()
        let (_, _, entry) = f.Func("never", args: [f.c.GetNothingType()])
        DuplicateAssignment(f, entry)
        let (skipped, _, other) = f.Func("skipVic")
        skipped.SetSkipCheck(SkipKind.SKIP_VIC)
        DuplicateAssignment(f, other)
        @Expect(f.Arena(2).size, 0)
    }

    @TestCase func lambdaInsideConstantFalseBranchStillReportsDuplicateLetAssignment(): Unit {
        let f = Phase5Fixture()
        let (fn, group, entry) = f.Func("host")
        let dead = f.b.CreateBlock(group)
        let live = f.b.CreateBlock(group)
        let cond = f.b.CreateConstant(f.c.GetBoolTy(), BoolLiteral(false), entry)
        entry.AppendExpression(cond)
        entry.AppendExpression(f.b.CreateBranch(cond.GetResult().getOrThrow(), dead, live, entry))
        for (never in [false, true]) {
            let args = ArrayList<Type>()
            if (never) { args.add(f.c.GetNothingType()) }
            let sig = f.c.GetFuncTy(args, f.c.GetUnitTy())
            let lambda = f.b.CreateLambda(sig, sig, dead, identifier: "inner${never}")
            dead.AppendExpression(lambda)
            if (never) { f.b.CreateParameter(f.c.GetNothingType(), INVALID_LOCATION, lambda) }
            let nested = f.b.CreateBlockGroup(fn)
            lambda.InitBody(nested)
            let block = f.b.CreateBlock(nested)
            nested.SetEntryBlock(block)
            DuplicateAssignment(f, block, firstLine: if (never) { 5u32 } else { 1u32 })
        }
        f.Exit(dead)
        f.Exit(live)
        let reports = f.Arena(2)
        @Assert(reports.size, 1)
        @Expect(reports[0].rKind == DiagKindRefactor.chir_cannot_assign_initialized_let_variable)
        @Expect(reports[0].mainHint.range.begin == ToPosition(f.Location(2)))
    }

    @TestCase func lambdaAfterNothingReturningCallSkipsDuplicateLetAssignment(): Unit {
        let f = Phase5Fixture()
        let (fn, _, entry) = f.Func("host")
        let nothing = f.c.GetNothingType()
        let callee = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>(), nothing), "never", packageName: "phase5")
        entry.AppendExpression(f.b.CreateApply(nothing, callee, FuncCallContext(), entry))
        let sig = f.c.GetFuncTy(ArrayList<Type>(), f.c.GetUnitTy())
        let lambda = f.b.CreateLambda(sig, sig, entry, identifier: "inner")
        entry.AppendExpression(lambda)
        let nested = f.b.CreateBlockGroup(fn)
        lambda.InitBody(nested)
        let block = f.b.CreateBlock(nested)
        nested.SetEntryBlock(block)
        DuplicateAssignment(f, block)
        f.Exit(entry)

        let diag = f.Diag()
        let ok = ArenaRulesChecking(diag).RunOnPackage(f.Import(), 2, reportUnused: false)
        for (report in diag.GetCategoryDiagnostic(DiagCategory.CHIR)) {
            @Expect(report.rKind != DiagKindRefactor.chir_cannot_assign_initialized_let_variable)
        }
        @Expect(ok)
    }

    @TestCase func nothingParameterSuppressesBodyAnalysis(): Unit {
        let f = Phase5Fixture()
        let (fn, _, entry) = f.Func("never", args: [f.c.GetNothingType()])
        let debug = f.b.CreateDebug(f.c.GetUnitTy(), fn.GetParam(0), "impossible", entry)
        debug.SetDebugLocation(f.Location(3))
        entry.AppendExpression(debug)
        let ty = f.c.GetInt8Ty()
        f.Binary(entry, ty, ExprKind.ADD, f.Lit(entry, ty, 127), f.Lit(entry, ty, 1),
            strategy: OverflowStrategy.THROWING)
        f.Exit(entry)
        let reports = f.Arena(2, unused: true)
        @Assert(reports.size, 1)
        @Expect(reports[0].rKind == DiagKindRefactor.chir_dce_unreachable_function)
        @Expect(reports[0].mainHint.range == ToRange(f.Location(3)))
    }

    @TestCase func nothingParamConstructorSkipsReadOnlyFieldAndUninitializedDiagnostics(): Unit {
        let f = Phase5Fixture()
        let def = f.b.CreateStructDef("phase5", "Record")
        f.pkg.AddStruct(def)
        let ty = f.c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        let intTy = f.c.GetInt64Ty()
        for (name in ["writtenTwice", "neverWritten"]) {
            let member = MemberVarInfo(name, intTy, isReadOnly: true)
            member.loc = f.Location(2)
            def.AddInstanceVar(member)
        }
        let (fn, _, entry) = f.Func("init", args: [f.c.GetRefTy(ty), f.c.GetNothingType()])
        fn.SetOuterDeclaredOrExtendedDef(def)
        fn.SetFuncKind(FuncKind.STRUCT_CONSTRUCTOR)
        fn.SetDebugLocation(f.Location(3))
        let value = f.Lit(entry, intTy, 7)
        for (line in [4u32, 5u32]) {
            let store = f.b.CreateStoreElementRef(value, fn.GetParam(0), ArrayList<UInt64>([0]), entry)
            store.SetDebugLocation(f.Location(line))
            entry.AppendExpression(store)
        }
        f.Exit(entry)
        @Expect(f.Arena(2).size, 0)
    }

    @TestCase func constructorIgnoresUnreachableMatchFallback(): Unit {
        let f = Phase5Fixture()
        let def = f.b.CreateClassDef("phase5", "MutexPair")
        f.pkg.AddClass(def)
        let ty = f.c.GetClassTy(def, ArrayList<Type>())
        def.SetType(ty)
        let intTy = f.c.GetInt64Ty()
        for (name in ["reader", "writer"]) {
            def.AddInstanceVar(MemberVarInfo(name, intTy, isReadOnly: true))
        }
        let (fn, group, entry) = f.Func("init", args: [f.c.GetRefTy(ty), f.c.GetUInt32Ty()])
        fn.SetOuterDeclaredOrExtendedDef(def)
        fn.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        fn.SetDebugLocation(f.Location(3))
        let unfair = f.b.CreateBlock(group)
        let fair = f.b.CreateBlock(group)
        let fallback = f.b.CreateBlock(group)
        let join = f.b.CreateBlock(group)
        fallback.EnableAttr(Attribute.UNREACHABLE)
        entry.AppendTerminator(f.b.CreateMultiBranch(fn.GetParam(1), fallback, ArrayList<UInt64>([0, 1]),
            ArrayList<Block>([unfair, fair]), entry))
        for (branch in [unfair, fair]) { branch.AppendTerminator(f.b.CreateGoTo(join, branch)) }
        f.Exit(fallback)
        let value = f.Lit(join, intTy, 7)
        for (index in [0u64, 1u64]) {
            join.AppendExpression(f.b.CreateStoreElementRef(value, fn.GetParam(0), ArrayList<UInt64>([index]), join))
        }
        f.Exit(join)
        Parity(f, 0)
    }

    @TestCase func constructorFieldJoinReportsDeclarationAndAssignmentLines(): Unit {
        let f = Phase5Fixture()
        let def = f.b.CreateStructDef("phase5", "Record")
        f.pkg.AddStruct(def)
        let ty = f.c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        let member = MemberVarInfo("field", f.c.GetInt64Ty())
        member.loc = f.Location(2)
        def.AddInstanceVar(member)
        let (fn, group, entry) = f.Func("init", args: [f.c.GetRefTy(ty), f.c.GetBoolTy()])
        fn.SetOuterDeclaredOrExtendedDef(def)
        fn.SetFuncKind(FuncKind.STRUCT_CONSTRUCTOR)
        fn.SetDebugLocation(f.Location(3))
        let assign = f.b.CreateBlock(group)
        let join = f.b.CreateBlock(group)
        entry.AppendExpression(f.b.CreateBranch(fn.GetParam(1), assign, join, entry))
        let store = f.b.CreateStoreElementRef(f.Lit(assign, f.c.GetInt64Ty(), 7), fn.GetParam(0),
            ArrayList<UInt64>([0]), assign)
        store.SetDebugLocation(f.Location(4))
        assign.AppendExpression(store)
        assign.AppendExpression(f.b.CreateGoTo(join, assign))
        f.Exit(join)
        Parity(f, 1)
        let report = f.Arena(3)[0]
        let reference = f.Arena(1)[0]
        @Expect(report.rKind == DiagKindRefactor.chir_class_uninitialized_field)
        @Assert(report.subDiags.size, reference.subDiags.size)
        for (i in 0..reference.subDiags.size) { @Expect(report.subDiags[i].subDiagMessage, reference.subDiags[i].subDiagMessage) }
    }

    @TestCase func unusedWarningUsesExpressionAnnotationAndSuppression(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        let (fn, _, entry) = f.Func("unused", args: [ty])
        f.Binary(entry, ty, ExprKind.SUB, fn.GetParam(0), f.Lit(entry, ty, 1), line: 3)
        let ignored = f.Binary(entry, ty, ExprKind.ADD, fn.GetParam(0), f.Lit(entry, ty, 1), line: 4)
        ignored.SetSkipCheck(SkipKind.SKIP_DCE_WARNING)
        f.Exit(entry)
        let reports = f.Arena(2, unused: true)
        @Assert(reports.size, 1)
        @Expect(reports[0].mainHint.range == ToRange(f.Location(3)))
    }

    @TestCase func unusedShiftConsultsStableConstantFacts(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        let (fn, _, block) = f.Func("safeShift", args: [ty])
        let x = f.Lit(block, ty, 7)
        let one = f.Lit(block, ty, 1)
        f.Binary(block, ty, ExprKind.LSHIFT, x, one, line: 4)
        f.Binary(block, ty, ExprKind.LSHIFT, x, fn.GetParam(0), line: 5)
        f.Exit(block)
        let reports = f.Arena(3, unused: true)
        @Assert(reports.size, 1)
        @Expect(reports[0].mainHint.range == ToRange(f.Location(4)))
    }

    @TestCase func cr01RoundTripAfterRangeFoldAndRedundantGetOrThrowElimination(): Unit {
        for (fold in [true, false]) {
            let f = Phase5Fixture()
            let ty = f.c.GetInt64Ty()
            let (fn, group, entry) = f.Func("edit", args: [ty, f.c.GetBoolTy()])
            let a = f.b.CreateBlock(group)
            let b = f.b.CreateBlock(group)
            let join = f.b.CreateBlock(group)
            let ok = f.b.CreateBlock(group)
            entry.AppendExpression(f.b.CreateBranch(fn.GetParam(1), a, b, entry))
            if (fold) {
                let yes = f.b.CreateConstant(f.c.GetBoolTy(), BoolLiteral(true), b)
                b.AppendExpression(yes)
                b.AppendExpression(f.b.CreateBranch(yes.GetResult().getOrThrow(), ok, join, b))
            } else {
                let helper = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([ty]), ty), "getOrThrow",
                    srcCodeIdentifier: "getOrThrow", packageName: "std.core")
                let args = FuncCallContext(args: ArrayList<Value>([fn.GetParam(0)]))
                b.AppendExpression(f.b.CreateApply(ty, helper, args, b))
                b.AppendExpression(f.b.CreateTryApply(ty, helper, args, ok, join, b))
            }
            a.AppendExpression(f.b.CreateGoTo(join, a))
            f.Exit(join)
            f.Exit(ok)
            // Encode B,A explicitly. Decoding visits blocks in A,B order and
            // retains B,A in the CR01 metadata until an edit invalidates it.
            let wire = ArenaPhase5BWirePackage(BuildArenaPhase5BPackage(f.pkg))
            let key = (UInt64(wire.functions[0].FunctionId()) << 32) | 3u64
            wire.metadata.predecessorOrder[key] = [2u32, 1u32]
            let pkg = f.Decode(ChirArenaSerializer.Serialize(wire))
            @Assert(pkg.wireMetadata.predecessorOrder.size, 1)
            let body = pkg.GetBody(0).getOrThrow()
            body.Unfreeze()
            let changes = if (fold) { ArenaRangePropagation.RunOnPackage(pkg, 2) }
                else { ArenaLocalOptRunner.RunOnPackage(pkg, 2) }
            @Expect(changes, 1)
            @Expect(pkg.wireMetadata.predecessorOrder.size, 0)
            let copy = f.Decode(ChirArenaSerializer.Serialize(pkg.ToWirePackage())).GetBody(0).getOrThrow()
            @Assert(copy.ReadBlock(3).predLen, 1u32)
            @Expect(copy.Predecessor(3, 0), 1u32)
        }
    }

    @TestCase func cr01DefaultRunRespectsSkipDceWarningAndConstructorDebugLocation(): Unit {
        for (skip in [true, false]) {
            let f = Phase5Fixture()
            AddBranch(f, skip)
            let pkg = f.Decode(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
            let diag = f.Diag()
            ArenaRulesChecking(diag).RunOnPackage(pkg, 2)
            let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
            @Expect(reports.size, if (skip) { 0 } else { 1 })
        }
        let f = Phase5Fixture()
        let def = f.b.CreateStructDef("phase5", "Record")
        f.pkg.AddStruct(def)
        let ty = f.c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        let member = MemberVarInfo("field", f.c.GetInt64Ty())
        member.loc = f.Location(2)
        def.AddInstanceVar(member)
        let (ctor, _, entry) = f.Func("init", args: [f.c.GetRefTy(ty)])
        ctor.SetOuterDeclaredOrExtendedDef(def)
        ctor.SetFuncKind(FuncKind.STRUCT_CONSTRUCTOR)
        ctor.SetDebugLocation(f.Location(4))
        ctor.SetDebugLocationInfoForWarning(f.Location(8))
        f.Exit(entry)
        let native = f.Decode(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
        let diag = f.Diag()
        ArenaRulesChecking(diag).RunOnPackage(native, 2)
        let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
        let legacy = f.Arena(1)
        @Assert(legacy.size, 1)
        for (rs in [reports, f.Arena(2)]) {
            @Assert(rs.size, 1)
            @Expect(rs[0].rKind == DiagKindRefactor.chir_class_uninitialized_field)
            @Expect(rs[0].mainHint.range == legacy[0].mainHint.range)
            @Expect(rs[0].mainHint.range.begin.line, 4)
            @Assert(rs[0].subDiags.size, legacy[0].subDiags.size)
            @Expect(rs[0].subDiags[0].subDiagMessage, legacy[0].subDiags[0].subDiagMessage)
        }
        // Header creation uses the arena declaration directory.
        let empty = ChirArenaPackage(ChirTypeArena())
        def.AddMethod(ctor)
        ArenaRuleHeaders(empty)
        @Expect(empty.typeArena.DefinitionCount(), 0u32)
        @Expect(empty.typeArena.FunctionCount(), 0u32)
    }

    @TestCase func localRunnerUsesPublishedBodiesAndAllThreePasses(): Unit {
        let f = Phase5Fixture()
        let ty = f.c.GetInt64Ty()
        let helper = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([ty]), ty), "getOrThrow",
            srcCodeIdentifier: "getOrThrow", packageName: "std.core")
        let owners = ArrayList<Function>()
        for (i in 0..3) {
            let (fn, _, block) = f.Func("local${i}")
            owners.add(fn)
            let alloc = f.b.CreateAllocate(f.c.GetRefTy(ty), ty, block)
            block.AppendExpression(alloc)
            let addr = alloc.GetResult().getOrThrow()
            block.AppendExpression(f.b.CreateStore(f.Lit(block, ty, 7), addr, block))
            let load = f.b.CreateLoad(ty, addr, block)
            block.AppendExpression(load)
            for (_ in 0..2) {
                let apply = f.b.CreateApply(ty, helper,
                    FuncCallContext(args: ArrayList<Value>([load.GetResult().getOrThrow()])), block)
                block.AppendExpression(apply)
            }
            f.Exit(block)
        }
        let pkg = f.Import()
        let bodies = Array<ChirFuncArena>(owners.size, { i => pkg.GetBody(pkg.FindFunctionId(owners[i]).getOrThrow()).getOrThrow() })
        @Expect(ArenaLocalOptRunner.RunOnPackage(pkg, 4), 9)
        for (i in 0..owners.size) {
            let body = bodies[i]
            @Expect(refEq(body, pkg.GetBody(body.FunctionId()).getOrThrow()))
            let verified = body.Freeze(verify: true)
            @Expect(verified.ReadBlock(0).exprCount, 3u32)
            let e = verified.ReadBlock(0).firstExpr
            @Expect(ArenaKind(body, e), ExprKind.CONSTANT)
            @Expect(ArenaKind(body, verified.ReadLink(e).next), ExprKind.APPLY)
            @Expect(ArenaKind(body, verified.ReadBlock(0).lastExpr), ExprKind.EXIT)
        }
    }

    @TestCase func replaySkipsZeroRangeLocationWithNonZeroFileIdAndEmitsValidRange(): Unit {
        let fZero = Phase5Fixture()
        @Assert(fZero.file != 0u32)
        let (fnZero, _, entryZero) = fZero.Func("unusedZeroRange")
        fnZero.EnableAttr(Attribute.PRIVATE)
        fnZero.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        fnZero.SetDebugLocation(DebugLocation("phase5.cj", fZero.file, Position(0, 0), Position(0, 0)))
        fZero.Exit(entryZero)
        let zeroArena = fZero.Import()
        let zeroId = zeroArena.FindFunctionId(fnZero).getOrThrow()
        let zeroHeaders = ArenaRuleHeaders(zeroArena)
        @Assert(zeroHeaders.functionLocations[Int64(zeroId)] != 0u64)
        let zeroDiag = fZero.Diag()
        @Assert(ArenaRulesChecking(zeroDiag).RunOnPackage(zeroArena, 1, headers: Some(zeroHeaders), reportUnused: true))
        @Expect(zeroDiag.GetCategoryDiagnostic(DiagCategory.CHIR).size, 0)

        let fValid = Phase5Fixture()
        let (fnValid, _, entryValid) = fValid.Func("unusedValidRange")
        fnValid.EnableAttr(Attribute.PRIVATE)
        fnValid.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        fnValid.SetDebugLocation(fValid.Location(5))
        fValid.Exit(entryValid)
        let validReports = fValid.Arena(1, unused: true)
        @Assert(validReports.size, 1)
        @Expect(validReports[0].rKind == DiagKindRefactor.chir_dce_unused_function)
        @Expect(validReports[0].mainHint.range.begin.line, 5)
    }
}
