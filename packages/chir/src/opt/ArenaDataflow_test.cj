package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy
import std.unittest.*
import std.unittest.testmacro.*

private class FlowFixture {
    let b: OptIR
    let c: ChirTypeArena
    let fn: OptFn
    let group: OptGroup
    let entry: OptBlock
    init(returnsInt!: Bool = false) {
        b = OptIR("flow")
        c = b.types
        let result: ChirTypeId = if (returnsInt) { c.GetInt64Ty() } else { c.GetUnitTy() }
        fn = b.Declare(c.GetFuncTy([c.GetBoolTy()], result), "dataflow")
        group = fn.Group()
        entry = group.Block()
    }
    func Condition(): IrVal { fn.Param(0) }
    func Allocate(ty: ChirTypeId): IrVal {
        let alloc = entry.Allocate(c.GetRefTy(ty), ty)
        let result = alloc
        entry.Debug(c.GetUnitTy(), result, "slot")
        return result
    }
    func Store(block: OptBlock, slot: IrVal, number: Int64): Unit {
        let value = block.Int(c.GetInt64Ty(), number)
        block.Store(value, slot)
    }
    func LoadAt(block: OptBlock, slot: IrVal): IrVal {
        return block.Load(c.GetInt64Ty(), slot)
    }
    func Exit(block: OptBlock): Unit { block.Exit() }
    func Finish(): ChirFuncArena {
        let arena = b.Finish().GetBody(fn.id).getOrThrow()
        ChirArenaVerifier.Verify(arena)
        return arena
    }
    func Diamond(leftInit: Bool, rightInit: Bool, rightValue!: Int64 = 7): (IrVal, IrVal) {
        let slot = Allocate(c.GetInt64Ty())
        let left = group.Block()
        let right = group.Block()
        let join = group.Block()
        entry.Branch(Condition(), left, right)
        if (leftInit) { Store(left, slot, 7) }
        if (rightInit) { Store(right, slot, rightValue) }
        left.Jump(join)
        right.Jump(join)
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
        // The runtime converts the final dot in a qualified name to the type separator.
        @Expect(Bitmap("cjcj/chir.opt.ArenaConstCell"), empty)
        @Expect(Bitmap("cjcj/chir.opt.ArenaBlockWorkItem"), empty)
        @Expect(Bitmap("cjcj/chir:ArenaReferenceControl") != empty)
    }

    private func CheckIntFact(f: FlowFixture, expr: IrVal, expected: Option<Int64>): Unit {
        let arena = f.Finish()
        let analysis = ArenaConstAnalysis(arena)
        let id = f.fn.emit.DefExpr(expr)
        let fact = analysis.Value(arena.ReadExpr(id).result)
        @Expect(fact.IsConstant(), expected.isSome())
        if (let Some(n) <- expected) {
            @Expect(SignExtend64(fact.value), n)
        } else {
            @Expect(fact.tag, ArenaConstCell.Top)
        }
        analysis.Rewrite()
        @Expect(arena.IsDeleted(id), expected.isSome())
    }
    @TestCase
    func MatchingConstantDiamond(): Unit {
        let f = FlowFixture()
        let (_, load) = f.Diamond(true, true)
        CheckIntFact(f, load, Some(7))
    }
    @TestCase
    func ConflictingConstantDiamond(): Unit {
        let f = FlowFixture()
        let (_, load) = f.Diamond(true, true, rightValue: 9)
        CheckIntFact(f, load, None)
    }
    private func Binary(f: FlowFixture, ty: ChirTypeId, x: Int64, y: Int64, op: ExprKind,
        strategy: OverflowStrategy): IrVal {
        let left = f.entry.Int(ty, x)
        let right = f.entry.Int(ty, y)
        let expr = f.entry.Binary(op, ty, left, right, overflowStrategy: strategy)
        f.entry.Debug(f.c.GetUnitTy(), expr, "result")
        f.Exit(f.entry)
        return expr
    }
    @TestCase
    func ScalarArithmeticFold(): Unit {
        let f = FlowFixture()
        let add = Binary(f, f.c.GetInt64Ty(), 27, 15, ExprKind.ADD, OverflowStrategy.THROWING)
        let facts = FlowFixture()
        let sum = Binary(facts, facts.c.GetInt64Ty(), 27, 15, ExprKind.ADD, OverflowStrategy.THROWING)
        CheckIntFact(facts, sum, Some(42))
        let arena = f.Finish()
        let id = f.fn.emit.DefExpr(add)
        let result = arena.ReadExpr(id).result
        ArenaConstAnalysis(arena).Rewrite()
        let replacement = arena.ReadValue(result).defExpr
        @Expect(ArenaExprKind(arena.ReadExpr(replacement).kind), ExprKind.CONSTANT)
        @Expect(arena.Types().ReadConstant(arena.ReadValue(arena.Operand(replacement, 0)).meta).bits, 42u64)
        @Expect(arena.ReadValue(result).userLen, 1u32)
        ChirArenaVerifier.Verify(arena)
    }
    @TestCase
    func WrappingNarrowInteger(): Unit {
        let f = FlowFixture()
        let expr = Binary(f, f.c.GetInt8Ty(), 127, 1, ExprKind.ADD, OverflowStrategy.WRAPPING)
        CheckIntFact(f, expr, Some(-128))
    }
    @TestCase
    func CheckedOverflowRemainsExecutable(): Unit {
        let f = FlowFixture()
        let expr = Binary(f, f.c.GetInt8Ty(), 127, 1, ExprKind.ADD, OverflowStrategy.CHECKED)
        let body = f.Finish()
        let id = f.fn.emit.DefExpr(expr)
        let analysis = ArenaConstAnalysis(body)
        @Expect(analysis.Value(body.ReadExpr(id).result).tag, ArenaConstCell.Top)
        @Expect(analysis.Rewrite(), 0)
        @Expect(body.IsDeleted(id), false)
    }
    @TestCase
    func FloatPrecision(): Unit {
        let f = FlowFixture()
        let ty = f.c.GetFloat32Ty()
        let left = f.fn.emit.CreateFloatConstant(ty, 16777216.0, f.entry.id)
        let right = f.fn.emit.CreateFloatConstant(ty, 1.0, f.entry.id)
        let expr = f.entry.Binary(ExprKind.ADD, ty, left, right)
        f.entry.Debug(f.c.GetUnitTy(), expr, "result")
        f.Exit(f.entry)
        let body = f.Finish()
        let value = ArenaConstAnalysis(body).Value(body.ReadExpr(f.fn.emit.DefExpr(expr)).result)
        @Expect(value.tag, ArenaConstCell.Float)
        @Expect(Float64.fromBits(value.value), 16777216.0)
    }
    @TestCase
    func RuneComparison(): Unit {
        let f = FlowFixture()
        let a = f.entry.emit.CreateRuneConstant(f.c.GetRuneTy(), r'a', f.entry.id)
        let z = f.entry.emit.CreateRuneConstant(f.c.GetRuneTy(), r'z', f.entry.id)
        let expr = f.entry.Binary(ExprKind.LT, f.c.GetBoolTy(), a, z)
        f.Exit(f.entry)
        let body = f.Finish()
        let cell = ArenaConstAnalysis(body).Value(body.ReadExpr(f.fn.emit.DefExpr(expr)).result)
        @Expect(cell.tag, ArenaConstCell.BoolValue)
        @Expect(cell.value, 1u64)
    }
    private func CheckBranch(switch: Bool, takeFirst: Bool): Unit {
        let f = FlowFixture()
        let first = f.group.Block()
        let second = f.group.Block()
        if (switch) {
            let cond = f.entry.emit.CreateUIntConstant(f.c.GetUInt64Ty(), if (takeFirst) { 6u64 } else { 9u64 }, f.entry.id)
            f.entry.emit.CreateMultiBranch(cond, first.id, [9], [second.id], f.entry.id)
        } else {
            let cond = f.entry.emit.CreateBoolConstant(f.c.GetBoolTy(), takeFirst, f.entry.id)
            f.entry.Branch(cond, first, second)
        }
        f.Exit(first)
        f.Exit(second)
        let arena = f.Finish()
        let analysis = ArenaConstAnalysis(arena)
        let expected = if (takeFirst) { first.id } else { second.id }
        @Expect(analysis.ResolvedTarget(0), expected)
        analysis.Rewrite()
        let term = arena.ReadBlock(0).lastExpr
        @Expect(ArenaExprKind(arena.ReadExpr(term).kind), ExprKind.GOTO)
        @Expect(ArenaTarget(arena, term, 0), expected)
        @Expect(arena.ReadBlock(if (takeFirst) { 2u32 } else { 1u32 }).predLen, 0u32)
        ChirArenaVerifier.Verify(arena)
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
        let address = f.entry.emit.CreateIntrinsic(pointerTy, IntrinsicKind.INOUT_PARAM, [slot], [], f.entry.id)
        f.Store(f.entry, slot, 7)
        let success = f.group.Block()
        let error = f.group.Block()
        let callee = f.b.Declare(f.c.GetFuncTy([pointerTy], f.c.GetInt64Ty()), "write")
        let term = f.entry.TryApply(f.c.GetInt64Ty(), callee, ArenaCallContext(args: [address]), success, error)
        let loads = [success, error].map({ block => f.LoadAt(block, slot) })
        for (block in [success, error]) { f.Exit(block) }
        let arena = f.Finish()
        let analysis = ArenaConstAnalysis(arena)
        @Expect(analysis.Value(arena.ReadExpr(f.fn.emit.DefExpr(term)).result).tag, ArenaConstCell.Top)
        for (load in loads) { CheckIntFact(f, load, None) }
        @Expect(analysis.Rewrite(), 0)
    }

    @TestCase
    func TryDivisionKeepsTerminatorAndSelectsEdge(): Unit {
        for (divisor in [0, 3]) {
            let f = FlowFixture()
            let normal = f.group.Block()
            let error = f.group.Block()
            let x = f.entry.emit.CreateIntConstant(f.c.GetInt64Ty(), 12, f.entry.id)
            let y = f.entry.emit.CreateIntConstant(f.c.GetInt64Ty(), divisor, f.entry.id)
            let term = f.entry.emit.CreateTryBinaryExpression(f.c.GetInt64Ty(), ExprKind.DIV, x, y,
                normal.id, error.id, f.entry.id, overflowStrategy: OverflowStrategy.THROWING)
            f.Exit(normal)
            f.Exit(error)
            let arena = f.Finish()
            let analysis = ArenaConstAnalysis(arena)
            @Expect(analysis.Reached(normal.id), divisor != 0)
            @Expect(analysis.Reached(error.id), divisor == 0)
            let id = f.fn.emit.DefExpr(term)
            let result = arena.ReadExpr(id).result
            if (divisor != 0) { @Expect(analysis.Value(result).value, 4u64) }
            analysis.Rewrite()
            if (divisor == 0) {
                @Expect(arena.ReadBlock(0).lastExpr, id)
                @Expect(arena.OperandCount(id) - arena.FirstSuccessor(id), 2u32)
            } else {
                let folded = arena.ReadValue(result).defExpr
                @Assert(ArenaExprKind(arena.ReadExpr(folded).kind) == ExprKind.CONSTANT)
                let literal = arena.Operand(folded, 0)
                @Expect(arena.Types().ReadConstant(arena.ReadValue(literal).meta).bits, 4u64)
                let last = arena.ReadBlock(0).lastExpr
                @Assert(ArenaExprKind(arena.ReadExpr(last).kind) == ExprKind.GOTO)
                @Expect(arena.OperandCount(last) - arena.FirstSuccessor(last), 1u32)
                @Expect(ArenaTarget(arena, last, 0), normal.id)
            }
        }
    }

    @TestCase
    func NarrowIntMultiBranchMatchesMaskedCase(): Unit {
        for (word in [0xffu64, 0x1ffu64]) {
            let f = FlowFixture()
            let fallback = f.group.Block()
            let hit = f.group.Block()
            let selector = f.entry.emit.CreateIntConstant(f.c.GetInt8Ty(), -1, f.entry.id)
            f.entry.emit.CreateMultiBranch(selector, fallback.id, [word], [hit.id], f.entry.id)
            f.Exit(fallback)
            f.Exit(hit)
            let body = f.Finish()
            let analysis = ArenaConstAnalysis(body)
            @Expect(analysis.ResolvedTarget(f.entry.id), hit.id)
            analysis.Rewrite()
            let term = body.ReadBlock(f.entry.id).lastExpr
            @Expect(ArenaExprKind(body.ReadExpr(term).kind), ExprKind.GOTO)
            @Expect(ArenaTarget(body, term, 0), hit.id)
        }
    }

    @TestCase
    func Float32ComparisonRoundsBeforeFolding(): Unit {
        let f = FlowFixture()
        let ty = f.c.GetFloat32Ty()
        let a = f.entry.emit.CreateFloatConstant(ty, 16777217.0, f.entry.id)
        let b = f.entry.emit.CreateFloatConstant(ty, 16777216.0, f.entry.id)
        let eq = f.entry.Binary(ExprKind.EQUAL, f.c.GetBoolTy(), a, b)
        f.Exit(f.entry)
        let body = f.Finish()
        let result = body.ReadExpr(f.fn.emit.DefExpr(eq)).result
        ArenaConstAnalysis(body).Rewrite()
        let folded = body.ReadValue(result).defExpr
        @Assert(ArenaExprKind(body.ReadExpr(folded).kind), ExprKind.CONSTANT)
        @Expect(body.Types().ReadConstant(body.ReadValue(body.Operand(folded, 0)).meta).bits, 1u64)
    }

    @TestCase
    func Float16ComparisonPreservedWithoutFolding(): Unit {
        let f = FlowFixture()
        let ty = f.c.GetFloat16Ty()
        let a = f.entry.emit.CreateFloatConstant(ty, 2049.0, f.entry.id)
        let b = f.entry.emit.CreateFloatConstant(ty, 2048.0, f.entry.id)
        let eq = f.entry.Binary(ExprKind.EQUAL, f.c.GetBoolTy(), a, b)
        f.Exit(f.entry)
        let body = f.Finish()
        let id = f.fn.emit.DefExpr(eq)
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
            let left = f.group.Block()
            let right = f.group.Block()
            let merge = f.group.Block()
            let error = f.group.Block()
            f.entry.Branch(f.Condition(), left, right)
            f.Store(left, slot, 1)
            let x = left.emit.CreateIntConstant(ty, Int64.Min, left.id)
            let y = left.emit.CreateIntConstant(ty, -1, left.id)
            let term = left.emit.CreateTryBinaryExpression(ty, op, x, y, merge.id, error.id, left.id)
            f.Store(right, slot, 2)
            right.Jump(merge)
            let load = f.LoadAt(merge, slot)
            f.Exit(merge)
            f.Exit(error)
            let body = f.Finish()
            let analysis = ArenaConstAnalysis(body)
            let id = f.fn.emit.DefExpr(load)
            let fact = analysis.Value(body.ReadExpr(f.fn.emit.DefExpr(term)).result)
            @Expect(fact.tag, ArenaConstCell.Top)
            @Expect(analysis.ResolvedTarget(left.id), ARENA_INVALID_ID)
            @Expect(analysis.Reached(error.id), true)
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
                let x = f.entry.emit.CreateIntConstant(ty, Int64.Min, f.entry.id)
                let y = f.entry.emit.CreateIntConstant(ty, divisor, f.entry.id)
                let plain = f.entry.Binary(op, ty, x, y)
                let normal = f.group.Block()
                let error = f.group.Block()
                let term = f.entry.emit.CreateTryBinaryExpression(ty, op, x, y, normal.id, error.id, f.entry.id)
                f.Exit(normal)
                f.Exit(error)
                let body = f.Finish()
                let analysis = ArenaConstAnalysis(body)
                let id = f.fn.emit.DefExpr(plain)
                let tid = f.fn.emit.DefExpr(term)
                for (expr in [id, tid]) { @Expect(analysis.Value(body.ReadExpr(expr).result).tag, ArenaConstCell.Top) }
                @Expect(analysis.Reached(normal.id), divisor == -1)
                @Expect(analysis.Reached(error.id), true)
                analysis.Rewrite()
                @Expect(body.IsDeleted(id), false)
                @Expect(ArenaExprKind(body.ReadExpr(id).kind), op)
                @Expect(body.ReadBlock(f.entry.id).lastExpr, tid)
                @Expect(ArenaTarget(body, tid, body.FirstSuccessor(tid)), normal.id)
                @Expect(ArenaTarget(body, tid, body.FirstSuccessor(tid) + 1), error.id)
            }
        }
    }

    @TestCase
    func VolatileReferenceFieldLoadSurvivesDCE(): Unit {
        let f = FlowFixture()
        let queue = f.b.Nominal(CustomDefKind.TYPE_CLASS, "std.core", "ReferenceQueue", source: "ReferenceQueue")
        let queueTy = f.c.GetClassTy(queue, [])
        f.b.SetNominalType(queue, queueTy)
        let reference = f.b.Nominal(CustomDefKind.TYPE_CLASS, "std.core", "Reference", source: "Reference")
        let refTy = f.c.GetClassTy(reference, [])
        f.b.SetNominalType(reference, refTy)
        let queueRef = f.c.GetRefTy(queueTy)
        f.b.Field(reference, "_queue", queueRef)
        let base = f.Allocate(refTy)
        let field = f.entry.emit.CreateGetElementRef(f.c.GetRefTy(queueRef), base, [0], f.entry.id)
        let load = f.entry.Load(queueRef, field)
        let local = f.LoadAt(f.entry, f.Allocate(f.c.GetInt64Ty()))
        f.Exit(f.entry)
        let body = f.Finish()
        let fieldID = f.fn.emit.DefExpr(field)
        let loadID = f.fn.emit.DefExpr(load)
        let localID = f.fn.emit.DefExpr(local)
        ArenaCFGSimplify.RunDCE(body)
        @Expect(body.IsDeleted(loadID), false)
        @Expect(body.IsDeleted(fieldID), false)
        @Expect(body.IsDeleted(localID), true)
    }

    @TestCase
    func UnreachableCycleRemoved(): Unit {
        let f = FlowFixture()
        f.Exit(f.entry)
        let a = f.group.Block()
        let b = f.group.Block()
        a.Jump(b)
        b.Jump(a)
        let arena = f.Finish()
        ArenaCFGSimplify.RunDCE(arena)
        @Expect(arena.ReadGroup(arena.RootGroup()).blockLen, 1u32)
        ChirArenaVerifier.Verify(arena)
    }
    @TestCase
    func DeadPureChainKeepsCall(): Unit {
        let f = FlowFixture()
        let x = f.entry.emit.CreateIntConstant(f.c.GetInt64Ty(), 5, f.entry.id)
        f.entry.Binary(ExprKind.MUL, f.c.GetInt64Ty(), x, x, overflowStrategy: OverflowStrategy.WRAPPING)
        let fn = f.b.Declare(f.c.GetFuncTy([], f.c.GetUnitTy()), "effect")
        f.entry.Apply(f.c.GetUnitTy(), fn)
        f.Exit(f.entry)
        let arena = f.Finish()
        @Expect(ArenaCFGSimplify.RunDCE(arena), 2)
        @Expect(ArenaKind(arena, arena.ReadBlock(0).firstExpr), ExprKind.APPLY)
        @Expect(arena.ReadBlock(0).exprCount, 2u32)
        ChirArenaVerifier.Verify(arena)
    }
    @TestCase
    func LinearGotoChainMerges(): Unit {
        let f = FlowFixture(returnsInt: true)
        let mid = f.group.Block()
        let end = f.group.Block()
        f.entry.Jump(mid)
        let x = mid.emit.CreateIntConstant(f.c.GetInt64Ty(), 9, mid.id)
        mid.Jump(end)
        end.Exit(value: Some(x))
        let arena = f.Finish()
        @Expect(ArenaCFGSimplify.RunMergeBlocks(arena), 2)
        @Expect(arena.ReadGroup(arena.RootGroup()).blockLen, 1u32)
        @Expect(arena.ReadBlock(0).exprCount, 2u32)
        ChirArenaVerifier.Verify(arena)
    }
    @TestCase
    func PreserveEntrySelfLoop(): Unit {
        let f = FlowFixture()
        f.entry.Jump(f.entry)
        let arena = f.Finish()
        @Expect(ArenaCFGSimplify.RunMergeBlocks(arena), 0)
        @Expect(ArenaCFGSimplify.RunDCE(arena), 0)
        ChirArenaVerifier.Verify(arena)
    }
}
