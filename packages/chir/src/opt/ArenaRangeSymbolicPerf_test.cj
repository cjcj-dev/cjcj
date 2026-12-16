package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.OverflowStrategy

private class SymbolicPerfFixture {
    let b: OptIR
    let c: ChirTypeArena
    let fn: OptFn
    let group: OptGroup
    let entry: OptBlock

    init(args: (ChirTypeArena) -> Array<ChirTypeId>) {
        b = OptIR("symbolic_perf")
        c = b.types
        let types = args(c)
        fn = b.Declare(c.GetFuncTy(types, c.GetUnitTy()), "subject", packageName: "symbolic_perf")
        group = fn.Group()
        entry = group.Block()
    }

    func Literal(block: OptBlock, value: Int64): IrVal {
        return block.Int(c.GetInt64Ty(), value)
    }

    func Compare(block: OptBlock, kind: ExprKind, left: IrVal, right: IrVal): IrVal {
        return block.Binary(kind, c.GetBoolTy(), left, right)
    }

    func AllocateSlot(block: OptBlock, ty: ChirTypeId): IrVal {
        return block.Allocate(c.GetRefTy(ty), ty)
    }

    func LambdaEntry(parent: OptBlock, name: String): OptBlock {
        let ty = c.GetFuncTy([], c.GetUnitTy())
        let body = fn.Group()
        parent.emit.CreateLambda(ty, ty, body.id, parent.id, identifier: name)
        let entry = body.Block()
        body.ReturnSlot(AllocateSlot(entry, c.GetUnitTy()))
        return entry
    }

    func Exit(block: OptBlock): Unit { block.Exit() }

    func Finish(): (ChirArenaPackage, ChirFuncArena) {
        let arena = b.Finish()
        return (arena, arena.GetBody(fn.id).getOrThrow())
    }
}

@Test
class ArenaRangeSymbolicPerfTest {
    private func CheckComparison(joinBothEdges: Bool): Unit {
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty(), c.GetInt64Ty()] })
        let index = f.fn.Param(0)
        let length = f.fn.Param(1)
        let reached = f.group.Block()
        let other = f.group.Block()
        let yes = f.group.Block()
        let no = f.group.Block()
        let guard = f.Compare(f.entry, ExprKind.LT, index, length)
        f.entry.Branch(guard, reached, other)
        if (joinBothEdges) { other.Jump(reached) }
        else { f.Exit(other) }
        let recheck = f.Compare(reached, ExprKind.GT, length, index)
        let branch = reached.Branch(recheck, yes, no)
        f.Exit(yes)
        f.Exit(no)
        let (arena, body) = f.Finish()
        let id = branch
        ArenaRangePropagation.RunOnPackage(arena, 2)
        @Expect(body.IsDeleted(id), !joinBothEdges)
        ChirArenaVerifier.Verify(body)
    }

    @TestCase func strictSymbolicBoundFoldsReversedComparison(): Unit { CheckComparison(false) }
    @TestCase func joinDropsStrictSymbolicBound(): Unit { CheckComparison(true) }

    private func CheckBounds(nonnegative: Bool): Unit {
        let f = SymbolicPerfFixture({ c =>
            [c.GetInt64Ty(), c.GetInt64Ty(), c.GetRefTy(c.GetVArrayTy(c.GetInt64Ty(), 4))]
        })
        let index = f.fn.Param(0)
        let length = f.fn.Param(1)
        let upper = f.group.Block()
        let limit = f.group.Block()
        let access = f.group.Block()
        let done = f.group.Block()
        if (nonnegative) {
            let lower = f.Compare(f.entry, ExprKind.GE, index, f.Literal(f.entry, 0))
            f.entry.Branch(lower, upper, done)
        } else { f.entry.Jump(upper) }
        let less = f.Compare(upper, ExprKind.LT, index, length)
        upper.Branch(less, limit, done)
        let lengthBound = f.Compare(limit, ExprKind.LE, length, f.Literal(limit, 4))
        limit.Branch(lengthBound, access, done)
        let set = access.emit.CreateIntrinsic(f.c.GetUnitTy(), IntrinsicKind.VARRAY_SET,
            [f.fn.Param(2), f.Literal(access, 7), index], [], access.id)
        f.Exit(access)
        f.Exit(done)
        let (arena, body) = f.Finish()
        let id = f.fn.emit.DefExpr(set)
        ArenaRangePropagation.RunOnPackage(arena, 2)
        @Expect(ArenaAnnotationBits(body, body.ExprAnnotations(id), CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 1),
            if (nonnegative) { 0u64 } else { 1u64 })
        ChirArenaVerifier.Verify(body)
    }

    @TestCase func symbolicUpperBoundRemovesVArraySetCheck(): Unit { CheckBounds(true) }
    @TestCase func symbolicUpperBoundKeepsCheckWithoutLowerBound(): Unit { CheckBounds(false) }

    private func CheckInlinedArrayGuard(sameArray: Bool): Unit {
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty()] })
        let b = f.b
        let ty = f.c.GetInt64Ty()
        let def = b.Nominal(CustomDefKind.TYPE_STRUCT, "std.core", "Array", source: "Array")
        let array = f.c.GetStructTy(def, [])
        f.b.SetNominalType(def, array)
        f.b.Field(def, "len", ty, isReadOnly: true)
        var row = f.c.ReadFunction(f.fn.id)
        row.signature = f.c.GetFuncTy([ty, array, array], f.c.GetUnitTy())
        f.c.SetFunction(f.fn.id, row)
        let firstArray = f.fn.AddParam(array)
        let otherArray = f.fn.AddParam(array)
        let index = f.fn.Param(0)
        let upper = f.group.Block()
        let check = f.group.Block()
        let failed = f.group.Block()
        let done = f.group.Block()
        let lower = f.Compare(f.entry, ExprKind.GE, index, f.Literal(f.entry, 0))
        f.entry.Branch(lower, upper, done)
        let length = upper.emit.CreateField(ty, firstArray, [0u64], upper.id)
        let less = f.Compare(upper, ExprKind.LT, index, length)
        upper.Branch(less, check, done)
        let queried = check.emit.CreateField(ty, if (sameArray) { firstArray } else { otherArray }, [0u64], check.id)
        let unsigned = f.c.GetUInt64Ty()
        let left = check.emit.CreateNumericCast(unsigned, index, check.id, overflowStrategy: OverflowStrategy.WRAPPING)
        let right = check.emit.CreateNumericCast(unsigned, queried, check.id, overflowStrategy: OverflowStrategy.WRAPPING)
        let outOfBounds = f.Compare(check, ExprKind.GE, left, right)
        let branch = check.Branch(outOfBounds, failed, done)
        f.Exit(failed)
        f.Exit(done)
        let (arena, body) = f.Finish()
        let id = branch
        let expected = ArenaRangeAnalysis(body).Selected(id)
        let names = ArenaArrayNames(arena.typeArena.strings)
        arena.typeArena.WithReadOnlyTypes({ =>
            @Expect(ArenaRangeAnalysis(body, names, true, 64).Selected(id), expected)
        })
        ArenaRangePropagation.RunOnPackage(arena, 2)
        @Expect(body.IsDeleted(id), sameArray)
        ChirArenaVerifier.Verify(body)
    }

    // i = start; while (i <guard> arr.size) { check UInt64(i) >= UInt64(arr.size); i = i + step }
    // with i in a private cell. Returns (check folded, step proven).
    private func CheckLoopCell(guardKind: ExprKind, unknownStart: Bool, step: Int64,
        reuseGuardLoad!: Bool = false): (Bool, UInt64) {
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty()] })
        let ty = f.c.GetInt64Ty()
        let def = f.b.Nominal(CustomDefKind.TYPE_STRUCT, "std.core", "Array", source: "Array")
        let array = f.c.GetStructTy(def, [])
        f.b.SetNominalType(def, array)
        f.b.Field(def, "len", ty, isReadOnly: true)
        var row = f.c.ReadFunction(f.fn.id)
        row.signature = f.c.GetFuncTy([ty, array], f.c.GetUnitTy())
        f.c.SetFunction(f.fn.id, row)
        let arr = f.fn.AddParam(array)
        let header = f.group.Block()
        let check = f.group.Block()
        let failed = f.group.Block()
        let latch = f.group.Block()
        let done = f.group.Block()
        let cell = f.AllocateSlot(f.entry, ty)
        f.entry.Store(if (unknownStart) { f.fn.Param(0) } else { f.Literal(f.entry, 0) }, cell)
        f.entry.Jump(header)
        let current = header.Load(ty, cell)
        let size = header.emit.CreateField(ty, arr, [0u64], header.id)
        header.Branch(f.Compare(header, guardKind, current, size), check, done)
        let index = if (reuseGuardLoad) { current } else { check.Load(ty, cell) }
        let queried = check.emit.CreateField(ty, arr, [0u64], check.id)
        let unsigned = f.c.GetUInt64Ty()
        let left = check.emit.CreateNumericCast(unsigned, index, check.id, overflowStrategy: OverflowStrategy.WRAPPING)
        let right = check.emit.CreateNumericCast(unsigned, queried, check.id, overflowStrategy: OverflowStrategy.WRAPPING)
        let branch = check.Branch(f.Compare(check, ExprKind.GE, left, right), failed, latch)
        f.Exit(failed)
        let next = latch.Binary(ExprKind.ADD, ty, index, f.Literal(latch, step), overflowStrategy: OverflowStrategy.THROWING)
        latch.Store(next, cell)
        latch.Jump(header)
        f.Exit(done)
        let (arena, body) = f.Finish()
        let add = f.fn.emit.DefExpr(next)
        ArenaRangePropagation.RunOnPackage(arena, 2)
        ChirArenaVerifier.Verify(body)
        return (body.IsDeleted(branch),
            ArenaAnnotationBits(body, body.ExprAnnotations(add), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0))
    }

    @TestCase func loopGuardOnInductionCellRemovesBodyBoundsCheckAndStepOverflow(): Unit {
        let (folded, proven) = CheckLoopCell(ExprKind.LT, false, 1)
        @Expect(folded, true)
        @Expect(proven, 1u64)
    }

    @TestCase func loopGuardRemovesBoundsCheckOnOriginalLoadInSuccessor(): Unit {
        let (folded, _) = CheckLoopCell(ExprKind.LT, false, 1, reuseGuardLoad: true)
        @Expect(folded, true)
    }

    @TestCase func loopGuardLessEqualKeepsBoundsCheckAndStepOverflow(): Unit {
        let (folded, proven) = CheckLoopCell(ExprKind.LE, false, 1)
        @Expect(folded, false)
        @Expect(proven, 0u64)
    }

    @TestCase func loopGuardUnknownStartKeepsBoundsCheck(): Unit {
        let (folded, _) = CheckLoopCell(ExprKind.LT, true, 1)
        @Expect(folded, false)
    }

    @TestCase func loopGuardStepTwoKeepsOverflowCheck(): Unit {
        let (_, proven) = CheckLoopCell(ExprKind.LT, false, 2)
        @Expect(proven, 0u64)
    }

    // i = 0; while (i + 1 < size) { check UInt64(i) >= UInt64(size); check UInt64(i + 1) >= UInt64(size); i = i + 1 }
    // with i reloaded from a private cell. If mutating, size is an ArrayList-style call reloaded after a
    // mutating call, so it is a fresh value. Returns (first check folded, second check folded).
    private func CheckStepLoop(mutating: Bool): (Bool, Bool) {
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty()] })
        let ty = f.c.GetInt64Ty()
        let def = f.b.Nominal(CustomDefKind.TYPE_STRUCT, "std.core", "Array", source: "Array")
        let array = f.c.GetStructTy(def, [])
        f.b.SetNominalType(def, array)
        f.b.Field(def, "len", ty, isReadOnly: true)
        var row = f.c.ReadFunction(f.fn.id)
        row.signature = f.c.GetFuncTy([ty, array], f.c.GetUnitTy())
        f.c.SetFunction(f.fn.id, row)
        let arr = f.fn.AddParam(array)
        let list = f.fn.Param(0)
        let sizeFn = f.b.Declare(f.c.GetFuncTy([ty], ty), "listSize", srcCodeIdentifier: "size", packageName: "std.collection")
        let removeFn = f.b.Declare(f.c.GetFuncTy([ty], ty), "listRemove", srcCodeIdentifier: "remove", packageName: "std.collection")
        let sizeIn = { block: OptBlock =>
            if (mutating) { block.Apply(ty, sizeFn, args: [list]) } else { block.emit.CreateField(ty, arr, [0u64], block.id) }
        }
        let header = f.group.Block()
        let first = f.group.Block()
        let second = f.group.Block()
        let failed = f.group.Block()
        let latch = f.group.Block()
        let done = f.group.Block()
        let cell = f.AllocateSlot(f.entry, ty)
        f.entry.Store(f.Literal(f.entry, 0), cell)
        f.entry.Jump(header)
        let current = header.Load(ty, cell)
        let ahead = header.Binary(ExprKind.ADD, ty, current, f.Literal(header, 1), overflowStrategy: OverflowStrategy.THROWING)
        header.Branch(f.Compare(header, ExprKind.LT, ahead, sizeIn(header)), first, done)
        let unsigned = f.c.GetUInt64Ty()
        let check = { block: OptBlock, index: IrVal, next: OptBlock =>
            if (mutating) { let _ = block.Apply(ty, removeFn, args: [list]) }
            let size = sizeIn(block)
            let left = block.emit.CreateNumericCast(unsigned, index, block.id, overflowStrategy: OverflowStrategy.WRAPPING)
            let right = block.emit.CreateNumericCast(unsigned, size, block.id, overflowStrategy: OverflowStrategy.WRAPPING)
            block.Branch(f.Compare(block, ExprKind.GE, left, right), failed, next)
        }
        let at = check(first, first.Load(ty, cell), second)
        let reloaded = second.Load(ty, cell)
        let plus = second.Binary(ExprKind.ADD, ty, reloaded, f.Literal(second, 1), overflowStrategy: OverflowStrategy.THROWING)
        let after = check(second, plus, latch)
        f.Exit(failed)
        latch.Store(latch.Binary(ExprKind.ADD, ty, reloaded, f.Literal(latch, 1), overflowStrategy: OverflowStrategy.THROWING), cell)
        latch.Jump(header)
        f.Exit(done)
        let (arena, body) = f.Finish()
        ArenaRangePropagation.RunOnPackage(arena, 2)
        ChirArenaVerifier.Verify(body)
        return (body.IsDeleted(at), body.IsDeleted(after))
    }

    @TestCase func stepGuardFoldsBackToBackBoundsChecks(): Unit {
        let (first, second) = CheckStepLoop(false)
        @Expect(first, true)
        @Expect(second, true)
    }

    @TestCase func mutatedListSizeKeepsStepGuardedBoundsChecks(): Unit {
        let (first, second) = CheckStepLoop(true)
        @Expect(first, false)
        @Expect(second, false)
    }

    @TestCase func signedGuardFoldsInlinedUnsignedArrayCheck(): Unit { CheckInlinedArrayGuard(true) }
    @TestCase func guardDoesNotProveLengthOfDifferentArray(): Unit { CheckInlinedArrayGuard(false) }

    @TestCase func nestedLambdaRemovesOnlyWriteOnlyAllocation(): Unit {
        let f = SymbolicPerfFixture({ _ => [] })
        let outer = f.LambdaEntry(f.entry, "outer")
        let inner = f.LambdaEntry(outer, "inner")
        let ty = f.c.GetInt64Ty()
        let dead = f.AllocateSlot(inner, ty)
        let live = f.AllocateSlot(inner, ty)
        let value = f.Literal(inner, 5)
        inner.Store(value, dead)
        inner.Load(ty, live)
        let deadId = f.fn.emit.DefExpr(dead)
        let liveId = f.fn.emit.DefExpr(live)
        f.Exit(inner)
        f.Exit(outer)
        f.Exit(f.entry)
        let (arena, body) = f.Finish()
        let changed = ArenaLocalOptRunner.RunOnPackage(arena, 2, loads: false, getOrThrow: false)
        @Expect(changed, 1)
        @Expect(body.IsDeleted(deadId), true)
        @Expect(body.IsDeleted(liveId), false)
        ChirArenaVerifier.Verify(body)
    }

    @TestCase func nestedLambdaReusesOnlyGetOrThrowOnSameValue(): Unit {
        let f = SymbolicPerfFixture({ _ => [] })
        let outer = f.LambdaEntry(f.entry, "outer")
        let inner = f.LambdaEntry(outer, "inner")
        let ty = f.c.GetInt64Ty()
        let callee = f.b.Declare(f.c.GetFuncTy([ty], ty), "optionGetOrThrow",
            srcCodeIdentifier: "getOrThrow", packageName: "std.core")
        let arg = f.Literal(inner, 1)
        let different = f.Literal(inner, 2)
        let first = f.fn.emit.DefExpr(inner.Apply(ty, callee, args: [arg]))
        let control = f.fn.emit.DefExpr(inner.Apply(ty, callee, args: [different]))
        let redundant = f.fn.emit.DefExpr(inner.Apply(ty, callee, args: [arg]))
        f.Exit(inner)
        f.Exit(outer)
        f.Exit(f.entry)
        let (arena, body) = f.Finish()
        let changed = ArenaLocalOptRunner.RunOnPackage(arena, 2, loads: false, allocates: false)
        @Expect(changed, 1)
        @Expect(body.IsDeleted(first), false)
        @Expect(body.IsDeleted(control), false)
        @Expect(body.IsDeleted(redundant), true)
        ChirArenaVerifier.Verify(body)
    }
}
