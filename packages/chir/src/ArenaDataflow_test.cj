package cjcj::chir

import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::utils.OverflowStrategy
import cjcj::option.{GlobalOptions, OptimizationFlag}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Compare both analyses on the same function, locating imported rows by the
// source group's layout rather than by legacy node IDs.
private class FlowFixture {
    let c = CHIRContext()
    let b: CHIRBuilder
    let pkg: Package
    let fn: Function
    let group: BlockGroup
    let entry: Block
    init(returnsInt!: Bool = false) {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage("flow")
        let result: Type = if (returnsInt) { c.GetInt64Ty() } else { c.GetUnitTy() }
        fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([c.GetBoolTy()]), result), "dataflow")
        b.CreateParameter(c.GetBoolTy(), DebugLocation(), fn)
        group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        entry = b.CreateBlock(group)
        group.SetEntryBlock(entry)
    }
    func Condition(): Parameter { fn.GetParam(0) }
    func RewriteLegacy(): Unit {
        let opts = GlobalOptions()
        opts.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION)
        let wrapper = ConstAnalysisWrapper(b)
        wrapper.RunOnPackage(pkg, BasicDiagnosticEngine(), 1)
        ConstPropagation(builder: Some(b), wrapper: wrapper, opts: opts).RunOnFunc(fn)
    }
    func Allocate(ty: Type): LocalVar {
        let alloc = b.CreateAllocate(c.GetRefTy(ty), ty, entry)
        entry.AppendExpression(alloc)
        let result = alloc.GetResult().getOrThrow()
        entry.AppendExpression(b.CreateDebug(c.GetUnitTy(), result, "slot", entry))
        return result
    }
    func Constant(block: Block, ty: Type, literal: LiteralValue): LocalVar {
        let expr = b.CreateConstant(ty, literal, block)
        block.AppendExpression(expr)
        return expr.GetResult().getOrThrow()
    }
    func Store(block: Block, slot: LocalVar, number: Int64): Unit {
        let value = Constant(block, c.GetInt64Ty(), IntLiteral(number))
        block.AppendExpression(b.CreateStore(value, slot, block))
    }
    func LoadAt(block: Block, slot: LocalVar): Load {
        let load = b.CreateLoad(c.GetInt64Ty(), slot, block)
        block.AppendExpression(load)
        return load
    }
    func Exit(block: Block): Unit { block.AppendExpression(b.CreateExit(None, block)) }
    func Import(): ChirFuncArena {
        let arena = ChirArenaImporter.ImportFunction(fn, ChirTypeArena())
        ChirArenaVerifier.Verify(arena)
        return arena
    }
    func BlockID(block: Block): BlockId {
        for (i in 0..group.GetBlocksRef().size) {
            if (refEq(group.GetBlocksRef()[i], block)) { return UInt32(i) }
        }
        throw IllegalArgumentException("block missing from fixture")
    }
    func ID(arena: ChirFuncArena, expr: Expression): ExprId {
        let block = expr.GetParentBlock().getOrThrow()
        var row = arena.ReadBlock(BlockID(block)).firstExpr
        for (legacy in block.GetExpressionsRef()) {
            if (refEq(legacy, expr)) { return row }
            row = arena.ReadLink(row).next
        }
        throw IllegalArgumentException("expression missing from fixture")
    }
    func Diamond(leftInit: Bool, rightInit: Bool, rightValue!: Int64 = 7): (LocalVar, Load) {
        let slot = Allocate(c.GetInt64Ty())
        let left = b.CreateBlock(group)
        let right = b.CreateBlock(group)
        let join = b.CreateBlock(group)
        entry.AppendExpression(b.CreateBranch(Condition(), left, right, entry))
        if (leftInit) { Store(left, slot, 7) }
        if (rightInit) { Store(right, slot, rightValue) }
        left.AppendExpression(b.CreateGoTo(join, left))
        right.AppendExpression(b.CreateGoTo(join, right))
        let load = LoadAt(join, slot)
        Exit(join)
        return (slot, load)
    }
}

@C
private struct FlowTypeInfoPrefix {
    var name: CPointer<UInt8> = CPointer<UInt8>()
    var kind: UInt8 = 0
    var flags: UInt8 = 0
    var fields: UInt16 = 0
    var stride: UInt32 = 0
    var bitmap: UIntNative = 0
}

@Test
class ArenaDataflowTest {
    private func Bitmap(name: String): UIntNative {
        var bitmap: UIntNative = 0
        try (qualified = unsafe { LibC.mallocCString(name) }.asResource()) {
            let ptr = unsafe { CJ_MCC_getTypeByQualifiedName(qualified.value) }
            if (ptr.isNull()) { throw IllegalStateException("missing runtime TypeInfo for " + name) }
            bitmap = unsafe { CPointer<FlowTypeInfoPrefix>(ptr).read() }.bitmap
        }
        return bitmap
    }
    @TestCase
    func DataflowRowReferenceBitmap(): Unit {
        let empty = UIntNative(1) << (sizeOf<UIntNative>() * 8 - 1)
        @Expect(Bitmap("cjcj/chir:ArenaConstCell"), empty)
        @Expect(Bitmap("cjcj/chir:ArenaBlockWorkItem"), empty)
        @Expect(Bitmap("cjcj/chir$test:ArenaReferenceControl") != empty)
    }

    private func CompareInit(f: FlowFixture, slot: LocalVar, use: Expression, uninit: Bool): Unit {
        let arena = f.Import()
        let id = f.ID(arena, use)
        let check = ArenaVarInitCheck(arena)
        let named = arena.ReadExpr(f.ID(arena, slot.GetExpr().getOrThrow())).result
        let block = use.GetParentBlock().getOrThrow()
        let initResults = Engine<MaybeInitDomain>(f.fn, MaybeInitAnalysis(f.fn, ConstructorInitInfo())).IterateToFixpoint().getOrThrow()
        let uninitResults = Engine<MaybeUninitDomain>(f.fn, MaybeUninitAnalysis(f.fn, ConstructorInitInfo())).IterateToFixpoint().getOrThrow()
        @Expect(check.MaybeInitialized(f.BlockID(block), named), initResults.GetEntryState(block).IsMaybeInitedAllocation(slot).getOrThrow())
        @Expect(check.MaybeUninitialized(f.BlockID(block), named), uninitResults.GetEntryState(block).IsMaybeUninitedAllocation(slot).getOrThrow())
        let visited = [false]
        uninitResults.VisitWith({ state: MaybeUninitDomain, expr: Expression, _: Int64 =>
            if (refEq(expr, use)) {
                visited[0] = true
                @Expect(state.IsMaybeUninitedAllocation(slot).getOrThrow(), uninit)
                @Expect(check.UninitializedUse(id), uninit)
            }
        }, { _: MaybeUninitDomain, _: Expression, _: Int64 => () }, { _: MaybeUninitDomain, _: Expression, _: Option<Block> => () })
        @Expect(visited[0])
        var detected: Int64 = 0
        for (expr in 0u32..arena.ExprCount()) {
            if (check.UninitializedUse(expr)) { detected++ }
        }
        let legacy = VarInitCheck(BasicDiagnosticEngine()).RunOnFunc(f.fn)
        @Expect(detected, legacy.errors.size)
    }
    @TestCase
    func StraightLineInitialized(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        f.Store(f.entry, slot, 7)
        let load = f.LoadAt(f.entry, slot)
        f.Exit(f.entry)
        CompareInit(f, slot, load, false)
    }
    @TestCase
    func StraightLineUninitialized(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        let load = f.LoadAt(f.entry, slot)
        f.Exit(f.entry)
        CompareInit(f, slot, load, true)
    }
    @TestCase
    func InitDiamondOneArm(): Unit {
        let f = FlowFixture()
        let (slot, load) = f.Diamond(true, false)
        CompareInit(f, slot, load, true)
    }
    @TestCase
    func InitDiamondBothArms(): Unit {
        let f = FlowFixture()
        let (slot, load) = f.Diamond(true, true)
        CompareInit(f, slot, load, false)
    }
    @TestCase
    func TryApplyExceptionPathUninitialized(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        let success = f.b.CreateBlock(f.group)
        let error = f.b.CreateBlock(f.group)
        let fn = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>(), f.c.GetUnitTy()), "callee")
        f.entry.AppendExpression(f.b.CreateTryApply(f.c.GetUnitTy(), fn, FuncCallContext(), success, error, f.entry))
        f.Store(success, slot, 7)
        let normal = f.LoadAt(success, slot)
        f.Exit(success)
        let failed = f.LoadAt(error, slot)
        f.Exit(error)
        CompareInit(f, slot, normal, false)
        CompareInit(f, slot, failed, true)
    }
    @TestCase
    func InitLoopBackEdge(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        let header = f.b.CreateBlock(f.group)
        let latch = f.b.CreateBlock(f.group)
        let exit = f.b.CreateBlock(f.group)
        f.entry.AppendExpression(f.b.CreateGoTo(header, f.entry))
        let load = f.LoadAt(header, slot)
        header.AppendExpression(f.b.CreateBranch(f.Condition(), latch, exit, header))
        f.Store(latch, slot, 1)
        latch.AppendExpression(f.b.CreateGoTo(header, latch))
        f.Exit(exit)
        CompareInit(f, slot, load, true)
        let flow = ArenaDataflowFramework(f.Import())
        @Expect(flow.Rank(f.BlockID(f.entry)), 0u32)
        @Expect(flow.Rank(f.BlockID(header)) < flow.Rank(f.BlockID(latch)))
        for (i in 0..flow.OrderCount()) { @Expect(flow.Rank(flow.BlockAt(i)), UInt32(i)) }
    }
    @TestCase
    func InitCrossesWordBoundary(): Unit {
        let f = FlowFixture()
        for (_ in 0..64) { f.Allocate(f.c.GetInt64Ty()) }
        let slot = f.Allocate(f.c.GetInt64Ty())
        f.Store(f.entry, slot, 1)
        let load = f.LoadAt(f.entry, slot)
        f.Exit(f.entry)
        CompareInit(f, slot, load, false)
    }
    @TestCase
    func ReadOnlyStoreAfterInitialization(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        slot.EnableAttr(Attribute.READONLY)
        f.Store(f.entry, slot, 3)
        let first = f.entry.GetExpressionsRef()[f.entry.GetExpressionsRef().size - 1]
        f.Store(f.entry, slot, 4)
        let second = f.entry.GetExpressionsRef()[f.entry.GetExpressionsRef().size - 1]
        f.Exit(f.entry)
        let body = f.Import()
        let check = ArenaVarInitCheck(body)
        @Expect(check.ReassignedReadOnly(f.ID(body, first)), false)
        @Expect(check.ReassignedReadOnly(f.ID(body, second)), true)
    }

    @TestCase
    func UninitializedStructElementRef(): Unit {
        let f = FlowFixture()
        let def = f.b.CreateStructDef("fixture", "Pair")
        let ty = f.c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        let slot = f.Allocate(ty)
        let field = f.b.CreateGetElementRef(f.c.GetRefTy(f.c.GetInt64Ty()), slot, ArrayList<UInt64>([0]), f.entry)
        f.entry.AppendExpression(field)
        f.Exit(f.entry)
        CompareInit(f, slot, field, true)
    }

    private func CompareIntFact(f: FlowFixture, expr: Expression, expected: Option<Int64>): Unit {
        let arena = f.Import()
        let analysis = ArenaConstAnalysis(arena)
        let id = f.ID(arena, expr)
        let fact = analysis.Value(arena.ReadExpr(id).result)
        let legacy = ConstAnalysisWrapper(f.b).RunOnFunc(f.fn, BasicDiagnosticEngine()).getOrThrow()
        let visited = [false]
        legacy.VisitWith({ _: ConstDomain, _: Expression, _: Int64 => () }, { state: ConstDomain, current: Expression, _: Int64 =>
            if (refEq(current, expr)) {
                visited[0] = true
                let value = state.CheckAbstractValue(expr.GetResult().getOrThrow())
                @Expect(value.isSome(), expected.isSome())
                @Expect(fact.IsConstant(), value.isSome())
                if (let Some(n) <- expected) {
                    @Expect((value.getOrThrow() as ConstIntVal).getOrThrow().GetVal(), n)
                    @Expect(SignExtend64(fact.value), n)
                } else { @Expect(fact.tag, ArenaConstCell.Top) }
            }
        }, { _: ConstDomain, _: Expression, _: Option<Block> => () })
        @Expect(visited[0])
        analysis.Rewrite()
        @Expect(arena.IsDeleted(id), expected.isSome())
    }
    @TestCase
    func MatchingConstantDiamond(): Unit {
        let f = FlowFixture()
        let (_, load) = f.Diamond(true, true)
        CompareIntFact(f, load, Some(7))
    }
    @TestCase
    func ConflictingConstantDiamond(): Unit {
        let f = FlowFixture()
        let (_, load) = f.Diamond(true, true, rightValue: 9)
        CompareIntFact(f, load, None)
    }
    private func Binary(f: FlowFixture, ty: Type, x: LiteralValue, y: LiteralValue, op: ExprKind,
        strategy: OverflowStrategy): Expression {
        let left = f.Constant(f.entry, ty, x)
        let right = f.Constant(f.entry, ty, y)
        let expr = f.b.CreateBinaryExpression(op, ty, left, right, f.entry, overflowStrategy: strategy)
        f.entry.AppendExpression(expr)
        f.entry.AppendExpression(f.b.CreateDebug(f.c.GetUnitTy(), expr.GetResult().getOrThrow(), "result", f.entry))
        f.Exit(f.entry)
        return expr
    }
    @TestCase
    func ScalarArithmeticFold(): Unit {
        let f = FlowFixture()
        let add = Binary(f, f.c.GetInt64Ty(), IntLiteral(27), IntLiteral(15), ExprKind.ADD, OverflowStrategy.THROWING)
        CompareIntFact(f, add, Some(42))
        let arena = f.Import()
        let id = f.ID(arena, add)
        let result = arena.ReadExpr(id).result
        ArenaConstAnalysis(arena).Rewrite()
        let replacement = arena.ReadValue(result).defExpr
        @Expect(ArenaExprKind(arena.ReadExpr(replacement).kind), ExprKind.CONSTANT)
        @Expect(arena.Types().ReadConstant(arena.ReadValue(arena.Operand(replacement, 0)).meta).bits, 42u64)
        @Expect(arena.ReadValue(result).userLen, 1u32)
        f.RewriteLegacy()
        CompareLayout(f, arena)
    }
    @TestCase
    func WrappingNarrowInteger(): Unit {
        let f = FlowFixture()
        let expr = Binary(f, f.c.GetInt8Ty(), IntLiteral(127), IntLiteral(1), ExprKind.ADD, OverflowStrategy.WRAPPING)
        CompareIntFact(f, expr, Some(-128))
    }
    @TestCase
    func CheckedOverflowRemainsExecutable(): Unit {
        let f = FlowFixture()
        let expr = Binary(f, f.c.GetInt8Ty(), IntLiteral(127), IntLiteral(1), ExprKind.ADD, OverflowStrategy.CHECKED)
        let body = f.Import()
        let id = f.ID(body, expr)
        let analysis = ArenaConstAnalysis(body)
        @Expect(analysis.Value(body.ReadExpr(id).result).tag, ArenaConstCell.Top)
        @Expect(analysis.Rewrite(), 0)
        @Expect(body.IsDeleted(id), false)
    }
    @TestCase
    func FloatPrecision(): Unit {
        let f = FlowFixture()
        let expr = Binary(f, f.c.GetFloat32Ty(), FloatLiteral(16777216.0), FloatLiteral(1.0), ExprKind.ADD, OverflowStrategy.NA)
        let body = f.Import()
        let value = ArenaConstAnalysis(body).Value(body.ReadExpr(f.ID(body, expr)).result)
        @Expect(value.tag, ArenaConstCell.Float)
        @Expect(Float64.fromBits(value.value), 16777216.0)
    }
    @TestCase
    func RuneComparison(): Unit {
        let f = FlowFixture()
        let a = f.Constant(f.entry, f.c.GetRuneTy(), RuneLiteral(r'a'))
        let z = f.Constant(f.entry, f.c.GetRuneTy(), RuneLiteral(r'z'))
        let expr = f.b.CreateBinaryExpression(ExprKind.LT, f.c.GetBoolTy(), a, z, f.entry)
        f.entry.AppendExpression(expr)
        f.Exit(f.entry)
        let body = f.Import()
        let cell = ArenaConstAnalysis(body).Value(body.ReadExpr(f.ID(body, expr)).result)
        @Expect(cell.tag, ArenaConstCell.BoolValue)
        @Expect(cell.value, 1u64)
    }
    private func CheckBranch(switch: Bool, takeFirst: Bool): Unit {
        let f = FlowFixture()
        let first = f.b.CreateBlock(f.group)
        let second = f.b.CreateBlock(f.group)
        if (switch) {
            let cond = f.Constant(f.entry, f.c.GetUInt64Ty(), IntLiteral(if (takeFirst) { 6u64 } else { 9u64 }))
            f.entry.AppendExpression(f.b.CreateMultiBranch(cond, first, ArrayList<UInt64>([9]), ArrayList<Block>([second]), f.entry))
        } else {
            let cond = f.Constant(f.entry, f.c.GetBoolTy(), BoolLiteral(takeFirst))
            f.entry.AppendExpression(f.b.CreateBranch(cond, first, second, f.entry))
        }
        f.Exit(first)
        f.Exit(second)
        let arena = f.Import()
        let analysis = ArenaConstAnalysis(arena)
        let expected = f.BlockID(if (takeFirst) { first } else { second })
        let selected = [ARENA_INVALID_ID]
        ConstAnalysisWrapper(f.b).RunOnFunc(f.fn, BasicDiagnosticEngine()).getOrThrow().VisitWith(
            { _: ConstDomain, _: Expression, _: Int64 => () }, { _: ConstDomain, _: Expression, _: Int64 => () },
            { _: ConstDomain, term: Expression, target: Option<Block> =>
                if (refEq(term, f.entry.GetTerminator().getOrThrow())) { selected[0] = f.BlockID(target.getOrThrow()) }
            })
        @Expect(selected[0], expected)
        @Expect(analysis.ResolvedTarget(0), selected[0])
        analysis.Rewrite()
        let term = arena.ReadBlock(0).lastExpr
        @Expect(ArenaExprKind(arena.ReadExpr(term).kind), ExprKind.GOTO)
        @Expect(ArenaTarget(arena, term, 0), expected)
        @Expect(arena.ReadBlock(if (takeFirst) { 2u32 } else { 1u32 }).predLen, 0u32)
        f.RewriteLegacy()
        CompareLayout(f, arena)
    }
    @TestCase
    func ConstantBooleanBranch(): Unit {
        CheckBranch(false, true)
        CheckBranch(false, false)
    }
    @TestCase
    func ConstantSwitchCaseAndDefault(): Unit {
        CheckBranch(true, false)
        CheckBranch(true, true)
    }
    @TestCase
    func EscapingCallClobbersBothContinuations(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        let pointerTy = f.c.GetCPointerTy(f.c.GetInt64Ty())
        let address = f.b.CreateIntrinsic(pointerTy, IntrisicCallContext(kind: IntrinsicKind.INOUT_PARAM,
            args: ArrayList<Value>([slot])), f.entry)
        f.entry.AppendExpression(address)
        f.Store(f.entry, slot, 7)
        let success = f.b.CreateBlock(f.group)
        let error = f.b.CreateBlock(f.group)
        let callee = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([pointerTy]), f.c.GetInt64Ty()), "write")
        let term = f.b.CreateTryApply(f.c.GetInt64Ty(), callee, FuncCallContext(args: ArrayList<Value>([address.GetResult().getOrThrow()])), success, error, f.entry)
        f.entry.AppendExpression(term)
        for (block in [success, error]) { f.LoadAt(block, slot); f.Exit(block) }
        let arena = f.Import()
        let analysis = ArenaConstAnalysis(arena)
        @Expect(analysis.Value(arena.ReadExpr(f.ID(arena, term)).result).tag, ArenaConstCell.Top)
        for (block in [success, error]) { CompareIntFact(f, block.GetExpressionsRef()[0], None) }
        @Expect(analysis.Rewrite(), 0)
    }

    @TestCase
    func TryDivisionKeepsTerminatorAndSelectsEdge(): Unit {
        for (divisor in [0, 3]) {
            let f = FlowFixture()
            let normal = f.b.CreateBlock(f.group)
            let error = f.b.CreateBlock(f.group)
            let x = f.Constant(f.entry, f.c.GetInt64Ty(), IntLiteral(12))
            let y = f.Constant(f.entry, f.c.GetInt64Ty(), IntLiteral(divisor))
            let term = f.b.CreateTryBinaryExpression(f.c.GetInt64Ty(), ExprKind.DIV, x, y, normal, error, f.entry)
            term.SetOverflowStrategy(OverflowStrategy.THROWING)
            f.entry.AppendExpression(term)
            f.Exit(normal)
            f.Exit(error)
            let arena = f.Import()
            let analysis = ArenaConstAnalysis(arena)
            @Expect(analysis.Reached(f.BlockID(normal)), divisor != 0)
            @Expect(analysis.Reached(f.BlockID(error)), divisor == 0)
            let id = f.ID(arena, term)
            if (divisor != 0) { @Expect(analysis.Value(arena.ReadExpr(id).result).value, 4u64) }
            analysis.Rewrite()
            @Expect(arena.ReadBlock(0).lastExpr, id)
            @Expect(arena.OperandCount(id) - arena.FirstSuccessor(id), 2u32)
        }
    }

    @TestCase
    func NarrowIntMultiBranchMatchesMaskedCase(): Unit {
        for (word in [0xffu64, 0x1ffu64]) {
            let f = FlowFixture()
            let fallback = f.b.CreateBlock(f.group)
            let hit = f.b.CreateBlock(f.group)
            let selector = f.Constant(f.entry, f.c.GetInt8Ty(), IntLiteral(-1))
            f.entry.AppendExpression(f.b.CreateMultiBranch(selector, fallback, ArrayList<UInt64>([word]),
                ArrayList<Block>([hit]), f.entry))
            f.Exit(fallback)
            f.Exit(hit)
            let body = f.Import()
            let analysis = ArenaConstAnalysis(body)
            @Expect(analysis.ResolvedTarget(f.BlockID(f.entry)), f.BlockID(hit))
            analysis.Rewrite()
            let term = body.ReadBlock(f.BlockID(f.entry)).lastExpr
            @Expect(ArenaExprKind(body.ReadExpr(term).kind), ExprKind.GOTO)
            @Expect(ArenaTarget(body, term, 0), f.BlockID(hit))
        }
    }

    @TestCase
    func Float32ComparisonRoundsBeforeFolding(): Unit {
        let f = FlowFixture()
        let ty = f.c.GetFloat32Ty()
        let a = f.Constant(f.entry, ty, FloatLiteral(16777217.0))
        let b = f.Constant(f.entry, ty, FloatLiteral(16777216.0))
        let eq = f.b.CreateBinaryExpression(ExprKind.EQUAL, f.c.GetBoolTy(), a, b, f.entry)
        f.entry.AppendExpression(eq)
        f.Exit(f.entry)
        let body = f.Import()
        let result = body.ReadExpr(f.ID(body, eq)).result
        ArenaConstAnalysis(body).Rewrite()
        let folded = body.ReadValue(result).defExpr
        @Assert(ArenaExprKind(body.ReadExpr(folded).kind), ExprKind.CONSTANT)
        @Expect(body.Types().ReadConstant(body.ReadValue(body.Operand(folded, 0)).meta).bits, 1u64)
    }

    @TestCase
    func Float16ComparisonPreservedWithoutFolding(): Unit {
        let f = FlowFixture()
        let ty = f.c.GetFloat16Ty()
        let a = f.Constant(f.entry, ty, FloatLiteral(2049.0))
        let b = f.Constant(f.entry, ty, FloatLiteral(2048.0))
        let eq = f.b.CreateBinaryExpression(ExprKind.EQUAL, f.c.GetBoolTy(), a, b, f.entry)
        f.entry.AppendExpression(eq)
        f.Exit(f.entry)
        let body = f.Import()
        let id = f.ID(body, eq)
        let analysis = ArenaConstAnalysis(body)
        for (value in [body.Operand(id, 0), body.Operand(id, 1), body.ReadExpr(id).result]) {
            @Expect(analysis.Value(value).tag, ArenaConstCell.Top)
        }
        analysis.Rewrite()
        @Expect(body.IsDeleted(id), false)
        @Expect(ArenaExprKind(body.ReadExpr(id).kind), ExprKind.EQUAL)
    }

    @TestCase
    func DefaultStrategyTryDivMinNegOneKeepsNormalEdge(): Unit {
        for (op in [ExprKind.DIV, ExprKind.MOD]) {
            let f = FlowFixture()
            let ty = f.c.GetInt64Ty()
            let slot = f.Allocate(ty)
            let left = f.b.CreateBlock(f.group)
            let right = f.b.CreateBlock(f.group)
            let merge = f.b.CreateBlock(f.group)
            let error = f.b.CreateBlock(f.group)
            f.entry.AppendExpression(f.b.CreateBranch(f.Condition(), left, right, f.entry))
            f.Store(left, slot, 1)
            let x = f.Constant(left, ty, IntLiteral(Int64.Min))
            let y = f.Constant(left, ty, IntLiteral(-1))
            let term = f.b.CreateTryBinaryExpression(ty, op, x, y, merge, error, left)
            left.AppendExpression(term)
            f.Store(right, slot, 2)
            right.AppendExpression(f.b.CreateGoTo(merge, right))
            let load = f.LoadAt(merge, slot)
            f.Exit(merge)
            f.Exit(error)
            let body = f.Import()
            let analysis = ArenaConstAnalysis(body)
            let id = f.ID(body, load)
            let fact = analysis.Value(body.ReadExpr(f.ID(body, term)).result)
            @Expect(fact.tag, ArenaConstCell.Top)
            @Expect(analysis.ResolvedTarget(f.BlockID(left)), ARENA_INVALID_ID)
            @Expect(analysis.Reached(f.BlockID(error)), true)
            @Expect(analysis.Value(body.ReadExpr(id).result).tag, ArenaConstCell.Top)
            analysis.Rewrite()
            @Expect(body.IsDeleted(id), false)
            @Expect(ArenaExprKind(body.ReadExpr(id).kind), ExprKind.LOAD)
        }
    }

    @TestCase
    func DefaultStrategyDivMinNegOneStaysUnfoldedAndTryDivKeepsBothEdges(): Unit {
        for (op in [ExprKind.DIV, ExprKind.MOD]) {
            for (divisor in [-1, 0]) {
                let f = FlowFixture()
                let ty = f.c.GetInt64Ty()
                let x = f.Constant(f.entry, ty, IntLiteral(Int64.Min))
                let y = f.Constant(f.entry, ty, IntLiteral(divisor))
                let plain = f.b.CreateBinaryExpression(op, ty, x, y, f.entry)
                f.entry.AppendExpression(plain)
                let normal = f.b.CreateBlock(f.group)
                let error = f.b.CreateBlock(f.group)
                let term = f.b.CreateTryBinaryExpression(ty, op, x, y, normal, error, f.entry)
                f.entry.AppendExpression(term)
                f.Exit(normal)
                f.Exit(error)
                let body = f.Import()
                let analysis = ArenaConstAnalysis(body)
                let id = f.ID(body, plain)
                let tid = f.ID(body, term)
                for (expr in [id, tid]) { @Expect(analysis.Value(body.ReadExpr(expr).result).tag, ArenaConstCell.Top) }
                @Expect(analysis.Reached(f.BlockID(normal)), divisor == -1)
                @Expect(analysis.Reached(f.BlockID(error)), true)
                analysis.Rewrite()
                @Expect(body.IsDeleted(id), false)
                @Expect(ArenaExprKind(body.ReadExpr(id).kind), op)
                @Expect(body.ReadBlock(f.BlockID(f.entry)).lastExpr, tid)
                @Expect(ArenaTarget(body, tid, body.FirstSuccessor(tid)), f.BlockID(normal))
                @Expect(ArenaTarget(body, tid, body.FirstSuccessor(tid) + 1), f.BlockID(error))
            }
        }
    }

    @TestCase
    func VolatileReferenceFieldLoadSurvivesDCE(): Unit {
        let f = FlowFixture()
        let queue = f.b.CreateClassDef("std.core", "ReferenceQueue", "ReferenceQueue")
        let queueTy = f.c.GetClassTy(queue, ArrayList<Type>())
        queue.SetType(queueTy)
        let reference = f.b.CreateClassDef("std.core", "Reference", "Reference")
        let refTy = f.c.GetClassTy(reference, ArrayList<Type>())
        reference.SetType(refTy)
        let queueRef = f.c.GetRefTy(queueTy)
        reference.AddInstanceVar(MemberVarInfo("_queue", queueRef))
        let base = f.Allocate(refTy)
        let field = f.b.CreateGetElementRef(f.c.GetRefTy(queueRef), base, ArrayList<UInt64>([0]), f.entry)
        f.entry.AppendExpression(field)
        let load = f.b.CreateLoad(queueRef, field.GetResult().getOrThrow(), f.entry)
        f.entry.AppendExpression(load)
        let local = f.LoadAt(f.entry, f.Allocate(f.c.GetInt64Ty()))
        f.Exit(f.entry)
        let body = f.Import()
        let fieldID = f.ID(body, field)
        let loadID = f.ID(body, load)
        let localID = f.ID(body, local)
        ArenaCFGSimplify.RunDCE(body)
        @Expect(body.IsDeleted(loadID), false)
        @Expect(body.IsDeleted(fieldID), false)
        @Expect(body.IsDeleted(localID), true)
    }

    @TestCase
    func TryAllocateLoopResetsReadOnlySlotOnNormalEdge(): Unit {
        let f = FlowFixture()
        let header = f.b.CreateBlock(f.group)
        let success = f.b.CreateBlock(f.group)
        let error = f.b.CreateBlock(f.group)
        f.entry.AppendExpression(f.b.CreateGoTo(header, f.entry))
        let ty = f.c.GetInt64Ty()
        let alloc = f.b.CreateTryAllocate(f.c.GetRefTy(ty), ty, success, error, header)
        header.AppendExpression(alloc)
        let slot = alloc.GetResult().getOrThrow()
        slot.EnableAttr(Attribute.READONLY)
        f.Store(success, slot, 1)
        success.AppendExpression(f.b.CreateGoTo(header, success))
        f.Exit(error)
        let body = f.Import()
        let check = ArenaVarInitCheck(body)
        let id = body.ReadExpr(f.ID(body, alloc)).result
        @Expect(check.MaybeInitialized(f.BlockID(success), id), false)
        @Expect(check.MaybeUninitialized(f.BlockID(success), id), true)
        @Expect(check.MaybeInitialized(f.BlockID(error), id), true)
        for (expr in 0u32..body.ExprCount()) { @Expect(check.ReassignedReadOnly(expr), false) }
    }

    @TestCase
    func UninitializedTupleElementRefDetected(): Unit {
        let f = FlowFixture()
        let ty = f.c.GetInt64Ty()
        let slot = f.Allocate(f.c.GetTupleTy(ArrayList<Type>([ty, ty])))
        let refTy = f.c.GetRefTy(ty)
        let first = f.b.CreateGetElementRef(refTy, slot, ArrayList<UInt64>([0]), f.entry)
        f.entry.AppendExpression(first)
        let address = first.GetResult().getOrThrow()
        let uninitialized = f.LoadAt(f.entry, address)
        let value = f.Constant(f.entry, ty, IntLiteral(1))
        f.entry.AppendExpression(f.b.CreateStoreElementRef(value, slot, ArrayList<UInt64>([0]), f.entry))
        let initialized = f.LoadAt(f.entry, address)
        let second = f.b.CreateGetElementRef(refTy, slot, ArrayList<UInt64>([1]), f.entry)
        f.entry.AppendExpression(second)
        let sibling = f.LoadAt(f.entry, second.GetResult().getOrThrow())
        f.Exit(f.entry)
        let body = f.Import()
        let check = ArenaVarInitCheck(body)
        @Expect(check.UninitializedUse(f.ID(body, first)), true)
        @Expect(check.UninitializedUse(f.ID(body, uninitialized)), true)
        @Expect(check.UninitializedUse(f.ID(body, initialized)), false)
        @Expect(check.UninitializedUse(f.ID(body, sibling)), true)
    }

    @TestCase
    func TupleToStructProjectionUsesElementPrefixWithoutSiblingFalsePositive(): Unit {
        let f = FlowFixture()
        let intTy = f.c.GetInt64Ty()
        let def = f.b.CreateStructDef("flow", "S")
        let ty = f.c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        def.AddInstanceVar(MemberVarInfo("value", intTy))
        let tupleTy = f.c.GetTupleTy(ArrayList<Type>([ty, intTy]))
        let slot = f.Allocate(tupleTy)
        let makeS = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>(), ty), "makeS")
        let value = f.b.CreateApply(ty, makeS, FuncCallContext(), f.entry)
        f.entry.AppendExpression(value)
        f.entry.AppendExpression(f.b.CreateStoreElementRef(value.GetResult().getOrThrow(), slot, ArrayList<UInt64>([0]), f.entry))
        let field = f.b.CreateGetElementRef(f.c.GetRefTy(intTy), slot, ArrayList<UInt64>([0, 0]), f.entry)
        f.entry.AppendExpression(field)
        let load = f.LoadAt(f.entry, field.GetResult().getOrThrow())

        let partial = f.Allocate(tupleTy)
        let path = ArrayList<UInt64>([0, 0])
        f.entry.AppendExpression(f.b.CreateStoreElementRef(load.GetResult().getOrThrow(), partial, path, f.entry))
        let next = f.b.CreateBlock(f.group)
        f.entry.AppendExpression(f.b.CreateGoTo(next, f.entry))
        next.AppendExpression(f.b.CreateStoreElementRef(value.GetResult().getOrThrow(), partial, ArrayList<UInt64>([0]), next))
        let leaf = f.b.CreateGetElementRef(f.c.GetRefTy(ty), partial, ArrayList<UInt64>([0]), next)
        next.AppendExpression(leaf)
        f.Exit(next)
        let body = f.Import()
        let check = ArenaVarInitCheck(body)
        @Expect(check.UninitializedUse(f.ID(body, field)), false)
        @Expect(check.UninitializedUse(f.ID(body, load)), false)
        let leafID = body.ReadExpr(f.ID(body, leaf)).result
        @Expect(check.MaybeInitialized(f.BlockID(next), leafID), true)
        @Expect(check.MaybeUninitialized(f.BlockID(next), leafID), true)
    }

    private func OperandKey(body: ChirFuncArena, value: ValId): String {
        let row = body.ReadValue(value)
        let tag = ArenaValueTag(value)
        if (tag == ARENA_LITERAL) {
            let literal = body.Types().ReadConstant(row.meta)
            return "literal(${literal.kind},${literal.bits})"
        }
        if (tag == ARENA_FUNCTION) { return body.Types().ReadString(body.Types().ReadFunction(row.meta).name) }
        if (tag == ARENA_PARAMETER) { return "parameter(${row.meta})" }
        let block = if (tag == ARENA_BLOCK) { row.meta } else { body.ReadLink(row.defExpr).parent }
        let group = body.ReadGroup(body.RootGroup())
        let blocks = ArenaSpan(start: group.blockStart, len: group.blockLen)
        for (i in 0u32..blocks.len) {
            if (body.IdAt(blocks, i) == block) {
                if (tag == ARENA_BLOCK) { return "block(${i})" }
                var at = body.ReadBlock(block).firstExpr
                var pos = 0
                while (at != row.defExpr) { at = body.ReadLink(at).next; pos++ }
                return "result(${i},${pos})"
            }
        }
        throw IllegalStateException("missing operand in normalized fixture")
    }

    private func CompareLayout(f: FlowFixture, arena: ChirFuncArena): Unit {
        let expected = f.Import()
        let group = arena.ReadGroup(arena.RootGroup())
        @Expect(Int64(group.blockLen), f.group.GetBlocksRef().size)
        let span = ArenaSpan(start: group.blockStart, len: group.blockLen)
        for (i in 0u32..group.blockLen) {
            let row = arena.ReadBlock(arena.IdAt(span, i))
            let legacy = f.group.GetBlocksRef()[Int64(i)]
            @Expect(Int64(row.exprCount), legacy.GetExpressionsRef().size)
            var id = row.firstExpr
            var reference = expected.ReadBlock(i).firstExpr
            @Expect(row.predLen, expected.ReadBlock(i).predLen)
            for (expr in legacy.GetExpressionsRef()) {
                @Expect(ArenaExprKind(arena.ReadExpr(id).kind), expr.GetExprKind())
                @Assert(arena.OperandCount(id), expected.OperandCount(reference))
                for (j in 0u32..arena.OperandCount(id)) {
                    @Expect(OperandKey(arena, arena.Operand(id, j)), OperandKey(expected, expected.Operand(reference, j)))
                }
                id = arena.ReadLink(id).next
                reference = expected.ReadLink(reference).next
            }
        }
        ChirArenaVerifier.Verify(arena)
    }
    @TestCase
    func UnreachableCycleRemoved(): Unit {
        let f = FlowFixture()
        f.Exit(f.entry)
        let a = f.b.CreateBlock(f.group)
        let b = f.b.CreateBlock(f.group)
        a.AppendExpression(f.b.CreateGoTo(b, a))
        b.AppendExpression(f.b.CreateGoTo(a, b))
        let arena = f.Import()
        DeadCodeElimination(f.b).UnreachableBlockEliminationForFunc(f.group)
        ArenaCFGSimplify.RunDCE(arena)
        CompareLayout(f, arena)
    }
    @TestCase
    func DeadPureChainKeepsCall(): Unit {
        let f = FlowFixture()
        let x = f.Constant(f.entry, f.c.GetInt64Ty(), IntLiteral(5))
        f.entry.AppendExpression(f.b.CreateBinaryExpression(ExprKind.MUL, f.c.GetInt64Ty(), x, x, f.entry,
            overflowStrategy: OverflowStrategy.WRAPPING))
        let fn = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>(), f.c.GetUnitTy()), "effect")
        f.entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), fn, FuncCallContext(), f.entry))
        f.Exit(f.entry)
        let arena = f.Import()
        @Expect(DeadCodeElimination(f.b).RunOnFunction(f.fn), ArenaCFGSimplify.RunDCE(arena))
        CompareLayout(f, arena)
    }
    @TestCase
    func LinearGotoChainMerges(): Unit {
        let f = FlowFixture(returnsInt: true)
        let mid = f.b.CreateBlock(f.group)
        let end = f.b.CreateBlock(f.group)
        f.entry.AppendExpression(f.b.CreateGoTo(mid, f.entry))
        let x = f.Constant(mid, f.c.GetInt64Ty(), IntLiteral(9))
        mid.AppendExpression(f.b.CreateGoTo(end, mid))
        end.AppendExpression(f.b.CreateExit(Some<Value>(x), end))
        let arena = f.Import()
        let count = MergeBlocks().RunOnFunction(f.fn, f.b)
        @Expect(count, 2)
        @Expect(ArenaCFGSimplify.RunMergeBlocks(arena), count)
        CompareLayout(f, arena)
    }
    @TestCase
    func PreserveEntrySelfLoop(): Unit {
        let f = FlowFixture()
        f.entry.AppendExpression(f.b.CreateGoTo(f.entry, f.entry))
        let arena = f.Import()
        @Expect(ArenaCFGSimplify.RunMergeBlocks(arena), 0)
        @Expect(ArenaCFGSimplify.RunDCE(arena), 0)
        CompareLayout(f, arena)
    }
}
