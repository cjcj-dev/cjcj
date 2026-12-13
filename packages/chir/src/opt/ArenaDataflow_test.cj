package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Locate the imported instructions by source group layout.
private class FlowFixture {
    let c = CHIRContext()
    let b: CHIRBuilder
    let pkg: Package
    let fn: Function
    let group: FixtureGroup
    let entry: FixtureBlock
    init(returnsInt!: Bool = false) {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage("flow")
        let result: Type = if (returnsInt) { c.GetInt64Ty() } else { c.GetUnitTy() }
        fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([c.GetBoolTy()]), result), "dataflow")
        b.CreateParameter(c.GetBoolTy(), DebugLocation(), fn)
        group = FixtureGroup(b, fn)
        entry = group.Block()
        group.SetEntryBlock(entry)
    }
    func Condition(): Parameter { fn.GetParam(0) }
    func Allocate(ty: Type): FixtureInst {
        let alloc = entry.Allocate(c.GetRefTy(ty), ty)
        let result = alloc
        entry.Debug(c.GetUnitTy(), result, "slot")
        return result
    }
    func Constant(block: FixtureBlock, ty: Type, literal: LiteralValue): FixtureInst {
        let expr = block.Constant(ty, literal)
        return expr
    }
    func Store(block: FixtureBlock, slot: FixtureInst, number: Int64): Unit {
        let value = Constant(block, c.GetInt64Ty(), IntLiteral(number))
        block.Store(value, slot)
    }
    func LoadAt(block: FixtureBlock, slot: FixtureInst): FixtureInst {
        let load = block.Load(c.GetInt64Ty(), slot)
        return load
    }
    func Exit(block: FixtureBlock): Unit { block.Exit() }
    func Import(): ChirFuncArena {
        let arena = FixturePackage(pkg).GetBody(0).getOrThrow()
        ChirArenaVerifier.Verify(arena)
        return arena
    }
    func Diamond(leftInit: Bool, rightInit: Bool, rightValue!: Int64 = 7): (FixtureInst, FixtureInst) {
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

    private func CheckInit(f: FlowFixture, slot: FixtureInst, use: FixtureInst, uninit: Bool,
        entryFacts!: (Bool, Bool) = (false, true)): Unit {
        let arena = f.Import()
        let id = use.id
        let check = ArenaVarInitCheck(arena)
        let named = arena.ReadExpr(slot.id).result
        @Expect(check.UninitializedUse(id), uninit)
        let block = arena.ReadLink(use.id).parent
        @Expect(check.MaybeInitialized(block, named), entryFacts[0])
        @Expect(check.MaybeUninitialized(block, named), entryFacts[1])
    }
    @TestCase
    func StraightLineInitialized(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        f.Store(f.entry, slot, 7)
        let load = f.LoadAt(f.entry, slot)
        f.Exit(f.entry)
        CheckInit(f, slot, load, false)
    }
    @TestCase
    func StraightLineUninitialized(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        let load = f.LoadAt(f.entry, slot)
        f.Exit(f.entry)
        CheckInit(f, slot, load, true)
    }
    @TestCase
    func InitDiamondOneArm(): Unit {
        let f = FlowFixture()
        let (slot, load) = f.Diamond(true, false)
        CheckInit(f, slot, load, true, entryFacts: (true, true))
    }
    @TestCase
    func InitDiamondBothArms(): Unit {
        let f = FlowFixture()
        let (slot, load) = f.Diamond(true, true)
        CheckInit(f, slot, load, false, entryFacts: (true, false))
    }
    @TestCase
    func TryApplyExceptionPathUninitialized(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        let success = f.group.Block()
        let error = f.group.Block()
        let fn = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>(), f.c.GetUnitTy()), "callee")
        f.entry.TryApply(f.c.GetUnitTy(), fn, FixtureCall(), success, error)
        f.Store(success, slot, 7)
        let normal = f.LoadAt(success, slot)
        f.Exit(success)
        let failed = f.LoadAt(error, slot)
        f.Exit(error)
        CheckInit(f, slot, normal, false)
        CheckInit(f, slot, failed, true)
    }
    @TestCase
    func InitLoopBackEdge(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        let header = f.group.Block()
        let latch = f.group.Block()
        let exit = f.group.Block()
        f.entry.Jump(header)
        let load = f.LoadAt(header, slot)
        header.Branch(f.Condition(), latch, exit)
        f.Store(latch, slot, 1)
        latch.Jump(header)
        f.Exit(exit)
        CheckInit(f, slot, load, true, entryFacts: (true, true))
        let flow = ArenaDataflowFramework(f.Import())
        @Expect(flow.Rank(f.entry.id), 0u32)
        @Expect(flow.Rank(header.id) < flow.Rank(latch.id))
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
        CheckInit(f, slot, load, false)
    }
    @TestCase
    func ReadOnlyStoreAfterInitialization(): Unit {
        let f = FlowFixture()
        let slot = f.Allocate(f.c.GetInt64Ty())
        slot.MarkResult(Attribute.READONLY)
        let first = f.entry.Store(f.Constant(f.entry, f.c.GetInt64Ty(), IntLiteral(3)), slot)
        let second = f.entry.Store(f.Constant(f.entry, f.c.GetInt64Ty(), IntLiteral(4)), slot)
        f.Exit(f.entry)
        let body = f.Import()
        let check = ArenaVarInitCheck(body)
        @Expect(check.ReassignedReadOnly(first.id), false)
        @Expect(check.ReassignedReadOnly(second.id), true)
    }

    @TestCase
    func UninitializedStructElementRef(): Unit {
        let f = FlowFixture()
        let def = f.b.CreateStructDef("fixture", "Pair")
        let ty = f.c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        f.pkg.AddStruct(def)
        let slot = f.Allocate(ty)
        let field = f.entry.GetElementRef(f.c.GetRefTy(f.c.GetInt64Ty()), slot, ArrayList<UInt64>([0]))
        f.Exit(f.entry)
        CheckInit(f, slot, field, true)
    }

    private func CheckIntFact(f: FlowFixture, expr: FixtureInst, expected: Option<Int64>): Unit {
        let arena = f.Import()
        let analysis = ArenaConstAnalysis(arena)
        let id = expr.id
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
    private func Binary(f: FlowFixture, ty: Type, x: LiteralValue, y: LiteralValue, op: ExprKind,
        strategy: OverflowStrategy): FixtureInst {
        let left = f.Constant(f.entry, ty, x)
        let right = f.Constant(f.entry, ty, y)
        let expr = f.entry.Binary(op, ty, left, right, overflowStrategy: strategy)
        f.entry.Debug(f.c.GetUnitTy(), expr, "result")
        f.Exit(f.entry)
        return expr
    }
    @TestCase
    func ScalarArithmeticFold(): Unit {
        let f = FlowFixture()
        let add = Binary(f, f.c.GetInt64Ty(), IntLiteral(27), IntLiteral(15), ExprKind.ADD, OverflowStrategy.THROWING)
        CheckIntFact(f, add, Some(42))
        let arena = f.Import()
        let id = add.id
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
        let expr = Binary(f, f.c.GetInt8Ty(), IntLiteral(127), IntLiteral(1), ExprKind.ADD, OverflowStrategy.WRAPPING)
        CheckIntFact(f, expr, Some(-128))
    }
    @TestCase
    func CheckedOverflowRemainsExecutable(): Unit {
        let f = FlowFixture()
        let expr = Binary(f, f.c.GetInt8Ty(), IntLiteral(127), IntLiteral(1), ExprKind.ADD, OverflowStrategy.CHECKED)
        let body = f.Import()
        let id = expr.id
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
        let value = ArenaConstAnalysis(body).Value(body.ReadExpr(expr.id).result)
        @Expect(value.tag, ArenaConstCell.Float)
        @Expect(Float64.fromBits(value.value), 16777216.0)
    }
    @TestCase
    func RuneComparison(): Unit {
        let f = FlowFixture()
        let a = f.Constant(f.entry, f.c.GetRuneTy(), RuneLiteral(r'a'))
        let z = f.Constant(f.entry, f.c.GetRuneTy(), RuneLiteral(r'z'))
        let expr = f.entry.Binary(ExprKind.LT, f.c.GetBoolTy(), a, z)
        f.Exit(f.entry)
        let body = f.Import()
        let cell = ArenaConstAnalysis(body).Value(body.ReadExpr(expr.id).result)
        @Expect(cell.tag, ArenaConstCell.BoolValue)
        @Expect(cell.value, 1u64)
    }
    private func CheckBranch(switch: Bool, takeFirst: Bool): Unit {
        let f = FlowFixture()
        let first = f.group.Block()
        let second = f.group.Block()
        if (switch) {
            let cond = f.Constant(f.entry, f.c.GetUInt64Ty(), IntLiteral(if (takeFirst) { 6u64 } else { 9u64 }))
            f.entry.MultiBranch(cond, first, ArrayList<UInt64>([9]), ArrayList<FixtureBlock>([second]))
        } else {
            let cond = f.Constant(f.entry, f.c.GetBoolTy(), BoolLiteral(takeFirst))
            f.entry.Branch(cond, first, second)
        }
        f.Exit(first)
        f.Exit(second)
        let arena = f.Import()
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
        let address = f.entry.Intrinsic(pointerTy, FixtureIntrinsic(kind: IntrinsicKind.INOUT_PARAM,
            args: ArrayList<FixtureOperand>([slot])))
        f.Store(f.entry, slot, 7)
        let success = f.group.Block()
        let error = f.group.Block()
        let callee = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([pointerTy]), f.c.GetInt64Ty()), "write")
        let term = f.entry.TryApply(f.c.GetInt64Ty(), callee, FixtureCall(args: ArrayList<FixtureOperand>([address])), success, error)
        let loads = [success, error].map({ block => f.LoadAt(block, slot) })
        for (block in [success, error]) { f.Exit(block) }
        let arena = f.Import()
        let analysis = ArenaConstAnalysis(arena)
        @Expect(analysis.Value(arena.ReadExpr(term.id).result).tag, ArenaConstCell.Top)
        for (load in loads) { CheckIntFact(f, load, None) }
        @Expect(analysis.Rewrite(), 0)
    }

    @TestCase
    func TryDivisionKeepsTerminatorAndSelectsEdge(): Unit {
        for (divisor in [0, 3]) {
            let f = FlowFixture()
            let normal = f.group.Block()
            let error = f.group.Block()
            let x = f.Constant(f.entry, f.c.GetInt64Ty(), IntLiteral(12))
            let y = f.Constant(f.entry, f.c.GetInt64Ty(), IntLiteral(divisor))
            let term = f.entry.TryBinary(f.c.GetInt64Ty(), ExprKind.DIV, x, y, normal, error)
            term.SetOverflowStrategy(OverflowStrategy.THROWING)
            f.Exit(normal)
            f.Exit(error)
            let arena = f.Import()
            let analysis = ArenaConstAnalysis(arena)
            @Expect(analysis.Reached(normal.id), divisor != 0)
            @Expect(analysis.Reached(error.id), divisor == 0)
            let id = term.id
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
            let selector = f.Constant(f.entry, f.c.GetInt8Ty(), IntLiteral(-1))
            f.entry.MultiBranch(selector, fallback, ArrayList<UInt64>([word]), ArrayList<FixtureBlock>([hit]))
            f.Exit(fallback)
            f.Exit(hit)
            let body = f.Import()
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
        let a = f.Constant(f.entry, ty, FloatLiteral(16777217.0))
        let b = f.Constant(f.entry, ty, FloatLiteral(16777216.0))
        let eq = f.entry.Binary(ExprKind.EQUAL, f.c.GetBoolTy(), a, b)
        f.Exit(f.entry)
        let body = f.Import()
        let result = body.ReadExpr(eq.id).result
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
        let eq = f.entry.Binary(ExprKind.EQUAL, f.c.GetBoolTy(), a, b)
        f.Exit(f.entry)
        let body = f.Import()
        let id = eq.id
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
            let x = f.Constant(left, ty, IntLiteral(Int64.Min))
            let y = f.Constant(left, ty, IntLiteral(-1))
            let term = left.TryBinary(ty, op, x, y, merge, error)
            f.Store(right, slot, 2)
            right.Jump(merge)
            let load = f.LoadAt(merge, slot)
            f.Exit(merge)
            f.Exit(error)
            let body = f.Import()
            let analysis = ArenaConstAnalysis(body)
            let id = load.id
            let fact = analysis.Value(body.ReadExpr(term.id).result)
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
                let x = f.Constant(f.entry, ty, IntLiteral(Int64.Min))
                let y = f.Constant(f.entry, ty, IntLiteral(divisor))
                let plain = f.entry.Binary(op, ty, x, y)
                let normal = f.group.Block()
                let error = f.group.Block()
                let term = f.entry.TryBinary(ty, op, x, y, normal, error)
                f.Exit(normal)
                f.Exit(error)
                let body = f.Import()
                let analysis = ArenaConstAnalysis(body)
                let id = plain.id
                let tid = term.id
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
        let queue = f.b.CreateClassDef("std.core", "ReferenceQueue", "ReferenceQueue")
        let queueTy = f.c.GetClassTy(queue, ArrayList<Type>())
        queue.SetType(queueTy)
        let reference = f.b.CreateClassDef("std.core", "Reference", "Reference")
        let refTy = f.c.GetClassTy(reference, ArrayList<Type>())
        reference.SetType(refTy)
        f.pkg.AddClass(queue)
        f.pkg.AddClass(reference)
        let queueRef = f.c.GetRefTy(queueTy)
        reference.AddInstanceVar(MemberVarInfo("_queue", queueRef))
        let base = f.Allocate(refTy)
        let field = f.entry.GetElementRef(f.c.GetRefTy(queueRef), base, ArrayList<UInt64>([0]))
        let load = f.entry.Load(queueRef, field)
        let local = f.LoadAt(f.entry, f.Allocate(f.c.GetInt64Ty()))
        f.Exit(f.entry)
        let body = f.Import()
        let fieldID = field.id
        let loadID = load.id
        let localID = local.id
        ArenaCFGSimplify.RunDCE(body)
        @Expect(body.IsDeleted(loadID), false)
        @Expect(body.IsDeleted(fieldID), false)
        @Expect(body.IsDeleted(localID), true)
    }

    @TestCase
    func TryAllocateLoopResetsReadOnlySlotOnNormalEdge(): Unit {
        let f = FlowFixture()
        let header = f.group.Block()
        let success = f.group.Block()
        let error = f.group.Block()
        f.entry.Jump(header)
        let ty = f.c.GetInt64Ty()
        let alloc = header.TryAllocate(f.c.GetRefTy(ty), ty, success, error)
        let slot = alloc
        slot.MarkResult(Attribute.READONLY)
        f.Store(success, slot, 1)
        success.Jump(header)
        f.Exit(error)
        let body = f.Import()
        let check = ArenaVarInitCheck(body)
        let id = body.ReadExpr(alloc.id).result
        @Expect(check.MaybeInitialized(success.id, id), false)
        @Expect(check.MaybeUninitialized(success.id, id), true)
        @Expect(check.MaybeInitialized(error.id, id), true)
        for (expr in 0u32..body.ExprCount()) { @Expect(check.ReassignedReadOnly(expr), false) }
    }

    @TestCase
    func UninitializedTupleElementRefDetected(): Unit {
        let f = FlowFixture()
        let ty = f.c.GetInt64Ty()
        let slot = f.Allocate(f.c.GetTupleTy(ArrayList<Type>([ty, ty])))
        let refTy = f.c.GetRefTy(ty)
        let first = f.entry.GetElementRef(refTy, slot, ArrayList<UInt64>([0]))
        let address = first
        let uninitialized = f.LoadAt(f.entry, address)
        let value = f.Constant(f.entry, ty, IntLiteral(1))
        f.entry.StoreElementRef(value, slot, ArrayList<UInt64>([0]))
        let initialized = f.LoadAt(f.entry, address)
        let second = f.entry.GetElementRef(refTy, slot, ArrayList<UInt64>([1]))
        let sibling = f.LoadAt(f.entry, second)
        f.Exit(f.entry)
        let body = f.Import()
        let check = ArenaVarInitCheck(body)
        @Expect(check.UninitializedUse(first.id), true)
        @Expect(check.UninitializedUse(uninitialized.id), true)
        @Expect(check.UninitializedUse(initialized.id), false)
        @Expect(check.UninitializedUse(sibling.id), true)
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
        let value = f.entry.Apply(ty, makeS)
        f.entry.StoreElementRef(value, slot, ArrayList<UInt64>([0]))
        let field = f.entry.GetElementRef(f.c.GetRefTy(intTy), slot, ArrayList<UInt64>([0, 0]))
        let load = f.LoadAt(f.entry, field)

        let partial = f.Allocate(tupleTy)
        let path = ArrayList<UInt64>([0, 0])
        f.entry.StoreElementRef(load, partial, path)
        let next = f.group.Block()
        f.entry.Jump(next)
        next.StoreElementRef(value, partial, ArrayList<UInt64>([0]))
        let leaf = next.GetElementRef(f.c.GetRefTy(ty), partial, ArrayList<UInt64>([0]))
        f.Exit(next)
        let body = f.Import()
        let check = ArenaVarInitCheck(body)
        @Expect(check.UninitializedUse(field.id), false)
        @Expect(check.UninitializedUse(load.id), false)
        let leafID = body.ReadExpr(leaf.id).result
        @Expect(check.MaybeInitialized(next.id, leafID), true)
        @Expect(check.MaybeUninitialized(next.id, leafID), true)
    }

    @TestCase
    func UnreachableCycleRemoved(): Unit {
        let f = FlowFixture()
        f.Exit(f.entry)
        let a = f.group.Block()
        let b = f.group.Block()
        a.Jump(b)
        b.Jump(a)
        let arena = f.Import()
        ArenaCFGSimplify.RunDCE(arena)
        @Expect(arena.ReadGroup(arena.RootGroup()).blockLen, 1u32)
        ChirArenaVerifier.Verify(arena)
    }
    @TestCase
    func DeadPureChainKeepsCall(): Unit {
        let f = FlowFixture()
        let x = f.Constant(f.entry, f.c.GetInt64Ty(), IntLiteral(5))
        f.entry.Binary(ExprKind.MUL, f.c.GetInt64Ty(), x, x, overflowStrategy: OverflowStrategy.WRAPPING)
        let fn = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>(), f.c.GetUnitTy()), "effect")
        f.entry.Apply(f.c.GetUnitTy(), fn)
        f.Exit(f.entry)
        let arena = f.Import()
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
        let x = f.Constant(mid, f.c.GetInt64Ty(), IntLiteral(9))
        mid.Jump(end)
        end.Exit(Some<FixtureOperand>(x))
        let arena = f.Import()
        @Expect(ArenaCFGSimplify.RunMergeBlocks(arena), 2)
        @Expect(arena.ReadGroup(arena.RootGroup()).blockLen, 1u32)
        @Expect(arena.ReadBlock(0).exprCount, 2u32)
        ChirArenaVerifier.Verify(arena)
    }
    @TestCase
    func PreserveEntrySelfLoop(): Unit {
        let f = FlowFixture()
        f.entry.Jump(f.entry)
        let arena = f.Import()
        @Expect(ArenaCFGSimplify.RunMergeBlocks(arena), 0)
        @Expect(ArenaCFGSimplify.RunDCE(arena), 0)
        ChirArenaVerifier.Verify(arena)
    }
}
