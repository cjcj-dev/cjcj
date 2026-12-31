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

    // String byte-length guard: while (i < Int64(s.length)) folds both signed
    // String.[] (`i >= Int64(s.length)`) and unsigned String.get (`UInt64(i) >= UInt64(s.length)`).
    private func CheckStringLoop(sameString: Bool, unsignedCheck: Bool): (Bool, UInt64) {
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty()] })
        let i64Ty = f.c.GetInt64Ty()
        let u32Ty = f.c.GetUInt32Ty()
        let u64Ty = f.c.GetUInt64Ty()
        let def = f.b.Nominal(CustomDefKind.TYPE_STRUCT, "std.core", "String", source: "String")
        let strTy = f.c.GetStructTy(def, [])
        f.b.SetNominalType(def, strTy)
        f.b.Field(def, "myData", i64Ty, isReadOnly: true)
        f.b.Field(def, "start", u32Ty, isReadOnly: true)
        f.b.Field(def, "length", u32Ty, isReadOnly: true)
        var row = f.c.ReadFunction(f.fn.id)
        row.signature = f.c.GetFuncTy([i64Ty, strTy, strTy], f.c.GetUnitTy())
        f.c.SetFunction(f.fn.id, row)
        let s1 = f.fn.AddParam(strTy)
        let s2 = f.fn.AddParam(strTy)
        let targetStr = if (sameString) { s1 } else { s2 }
        let header = f.group.Block()
        let chk = f.group.Block()
        let failed = f.group.Block()
        let latch = f.group.Block()
        let done = f.group.Block()
        let cell = f.AllocateSlot(f.entry, i64Ty)
        f.entry.Store(f.Literal(f.entry, 0), cell)
        f.entry.Jump(header)
        let cur = header.Load(i64Ty, cell)
        let len1 = header.emit.CreateField(u32Ty, s1, [2u64], header.id)
        let sz1 = header.emit.CreateNumericCast(i64Ty, len1, header.id, overflowStrategy: OverflowStrategy.WRAPPING)
        header.Branch(f.Compare(header, ExprKind.LT, cur, sz1), chk, done)
        let idx = chk.Load(i64Ty, cell)
        let len2 = chk.emit.CreateField(u32Ty, targetStr, [2u64], chk.id)
        let branch = if (unsignedCheck) {
            let uIdx = chk.emit.CreateNumericCast(u64Ty, idx, chk.id, overflowStrategy: OverflowStrategy.WRAPPING)
            let uLen = chk.emit.CreateNumericCast(u64Ty, len2, chk.id, overflowStrategy: OverflowStrategy.WRAPPING)
            chk.Branch(f.Compare(chk, ExprKind.GE, uIdx, uLen), failed, latch)
        } else {
            let sz2 = chk.emit.CreateNumericCast(i64Ty, len2, chk.id, overflowStrategy: OverflowStrategy.WRAPPING)
            chk.Branch(f.Compare(chk, ExprKind.GE, idx, sz2), failed, latch)
        }
        f.Exit(failed)
        let next = latch.Binary(ExprKind.ADD, i64Ty, idx, f.Literal(latch, 1), overflowStrategy: OverflowStrategy.THROWING)
        latch.Store(next, cell)
        latch.Jump(header)
        f.Exit(done)
        let (arena, body) = f.Finish()
        let addExpr = f.fn.emit.DefExpr(next)
        ArenaRangePropagation.RunOnPackage(arena, 2)
        ChirArenaVerifier.Verify(body)
        return (body.IsDeleted(branch),
            ArenaAnnotationBits(body, body.ExprAnnotations(addExpr), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0))
    }

    @TestCase func stringByteLengthGuardFoldsSignedAndUnsignedBoundsChecks(): Unit {
        let (signedFolded, noOv1) = CheckStringLoop(true, false)
        let (unsignedFolded, noOv2) = CheckStringLoop(true, true)
        @Expect(signedFolded, true)
        @Expect(unsignedFolded, true)
        @Expect(noOv1, 1u64)
        @Expect(noOv2, 1u64)
    }

    @TestCase func stringByteLengthGuardDoesNotFoldDifferentString(): Unit {
        let (signedFolded, _) = CheckStringLoop(false, false)
        let (unsignedFolded, _) = CheckStringLoop(false, true)
        @Expect(signedFolded, false)
        @Expect(unsignedFolded, false)
    }

    // ArrayList.mySize guard: folds checkRange when unmutated, fails closed when
    // any mutating call or STORE_ELEMENT_REF runs between guard and check.
    private func CheckArrayListLoop(mutateKind: Int64): Bool {
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty()] })
        let i64Ty = f.c.GetInt64Ty()
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, "std.collection", "ArrayList", source: "ArrayList")
        let clsTy = f.c.GetClassTy(def, [])
        let listRefTy = f.c.GetRefTy(clsTy)
        f.b.SetNominalType(def, clsTy)
        f.b.Field(def, "myData", i64Ty, isReadOnly: false)
        f.b.Field(def, "mySize", i64Ty, isReadOnly: false)
        var row = f.c.ReadFunction(f.fn.id)
        row.signature = f.c.GetFuncTy([i64Ty, listRefTy], f.c.GetUnitTy())
        f.c.SetFunction(f.fn.id, row)
        let list = f.fn.AddParam(listRefTy)
        let mutFn = f.b.Declare(f.c.GetFuncTy([listRefTy], f.c.GetUnitTy()), "listMutate",
            srcCodeIdentifier: "clear", packageName: "std.collection")
        let header = f.group.Block()
        let bodyBlk = f.group.Block()
        let failed = f.group.Block()
        let latch = f.group.Block()
        let done = f.group.Block()
        let cell = f.AllocateSlot(f.entry, i64Ty)
        f.entry.Store(f.Literal(f.entry, 0), cell)
        let capture = if (mutateKind == 4) { f.entry } else { header }
        let szPtr1 = capture.emit.CreateGetElementRef(f.c.GetRefTy(i64Ty), list, [1u64], capture.id)
        let sz1 = capture.Load(i64Ty, szPtr1)
        if (mutateKind == 3 || mutateKind == 4) {
            let _ = capture.Apply(f.c.GetUnitTy(), mutFn, args: [list])
        }
        f.entry.Jump(header)
        let cur = header.Load(i64Ty, cell)
        header.Branch(f.Compare(header, ExprKind.LT, cur, sz1), bodyBlk, done)
        if (mutateKind == 1) {
            let _ = bodyBlk.Apply(f.c.GetUnitTy(), mutFn, args: [list])
        } else if (mutateKind == 2) {
            bodyBlk.emit.CreateStoreElementRef(f.Literal(bodyBlk, 0), list, [1u64], bodyBlk.id)
        }
        let idx = bodyBlk.Load(i64Ty, cell)
        let szPtr2 = bodyBlk.emit.CreateGetElementRef(f.c.GetRefTy(i64Ty), list, [1u64], bodyBlk.id)
        let sz2 = bodyBlk.Load(i64Ty, szPtr2)
        let branch = bodyBlk.Branch(f.Compare(bodyBlk, ExprKind.GE, idx, sz2), failed, latch)
        f.Exit(failed)
        let next = latch.Binary(ExprKind.ADD, i64Ty, idx, f.Literal(latch, 1), overflowStrategy: OverflowStrategy.THROWING)
        latch.Store(next, cell)
        latch.Jump(header)
        f.Exit(done)
        let (arena, body) = f.Finish()
        ArenaRangePropagation.RunOnPackage(arena, 2)
        ChirArenaVerifier.Verify(body)
        return body.IsDeleted(branch)
    }

    @TestCase func arrayListUnmutatedLoopFoldsMySizeCheck(): Unit {
        @Expect(CheckArrayListLoop(0), true)
    }

    @TestCase func arrayListMutatingCallKeepsMySizeCheck(): Unit {
        @Expect(CheckArrayListLoop(1), false)
    }

    @TestCase func arrayListStoreElementRefKeepsMySizeCheck(): Unit {
        @Expect(CheckArrayListLoop(2), false)
    }

    @TestCase func arrayListStaleSnapshotKeepsMySizeCheck(): Unit {
        @Expect(CheckArrayListLoop(3), false)
        @Expect(CheckArrayListLoop(4), false)
    }

    // Affine i + k and n - k guards:
    // mode 0: while (i + 3 < len) { check i+2, i+3, i+4 }
    // mode 1: while (i < len - 2) { check i+1, i+2, i+3 }
    // mode 2: while (i + 4 <= len) { check i+3, i+4 }
    // mode 3: while (i + 3 < len) with WRAPPING add (must fail closed)
    private func CheckAffineGapLoop(mode: Int64): (Bool, Bool) {
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty()] })
        let i64Ty = f.c.GetInt64Ty()
        let u64Ty = f.c.GetUInt64Ty()
        let def = f.b.Nominal(CustomDefKind.TYPE_STRUCT, "std.core", "Array", source: "Array")
        let array = f.c.GetStructTy(def, [])
        f.b.SetNominalType(def, array)
        f.b.Field(def, "len", i64Ty, isReadOnly: true)
        var row = f.c.ReadFunction(f.fn.id)
        row.signature = f.c.GetFuncTy([i64Ty, array], f.c.GetUnitTy())
        f.c.SetFunction(f.fn.id, row)
        let arr = f.fn.AddParam(array)
        let header = f.group.Block()
        let chkA = f.group.Block()
        let chkB = f.group.Block()
        let failed = f.group.Block()
        let latch = f.group.Block()
        let done = f.group.Block()
        let cell = f.AllocateSlot(f.entry, i64Ty)
        f.entry.Store(f.Literal(f.entry, 0), cell)
        f.entry.Jump(header)
        let cur = header.Load(i64Ty, cell)
        let lenH = header.emit.CreateField(i64Ty, arr, [0u64], header.id)
        let guardStrat = if (mode == 3) { OverflowStrategy.WRAPPING } else { OverflowStrategy.THROWING }
        let cond = if (mode == 1) {
            let lim = header.Binary(ExprKind.SUB, i64Ty, lenH, f.Literal(header, 2), overflowStrategy: guardStrat)
            f.Compare(header, ExprKind.LT, cur, lim)
        } else if (mode == 2) {
            let ahead = header.Binary(ExprKind.ADD, i64Ty, cur, f.Literal(header, 4), overflowStrategy: guardStrat)
            f.Compare(header, ExprKind.LE, ahead, lenH)
        } else if (mode == 4) {
            let ahead = header.Binary(ExprKind.ADD, i64Ty, f.Literal(header, 3), cur, overflowStrategy: guardStrat)
            f.Compare(header, ExprKind.LT, ahead, lenH)
        } else {
            let ahead = header.Binary(ExprKind.ADD, i64Ty, cur, f.Literal(header, 3), overflowStrategy: guardStrat)
            f.Compare(header, ExprKind.LT, ahead, lenH)
        }
        header.Branch(cond, chkA, done)
        let (offA, offB) = if (mode == 1) { (2i64, 3i64) } else { (3i64, 4i64) }
        let emitCheck = { blk: OptBlock, off: Int64, nextBlk: OptBlock =>
            let v = blk.Load(i64Ty, cell)
            let idx = blk.Binary(ExprKind.ADD, i64Ty, v, f.Literal(blk, off), overflowStrategy: OverflowStrategy.THROWING)
            let lenB = blk.emit.CreateField(i64Ty, arr, [0u64], blk.id)
            let uL = blk.emit.CreateNumericCast(u64Ty, idx, blk.id, overflowStrategy: OverflowStrategy.WRAPPING)
            let uR = blk.emit.CreateNumericCast(u64Ty, lenB, blk.id, overflowStrategy: OverflowStrategy.WRAPPING)
            blk.Branch(f.Compare(blk, ExprKind.GE, uL, uR), failed, nextBlk)
        }
        let brA = emitCheck(chkA, offA, chkB)
        let brB = emitCheck(chkB, offB, latch)
        f.Exit(failed)
        let curL = latch.Load(i64Ty, cell)
        latch.Store(latch.Binary(ExprKind.ADD, i64Ty, curL, f.Literal(latch, 1), overflowStrategy: OverflowStrategy.THROWING), cell)
        latch.Jump(header)
        f.Exit(done)
        let (arena, body) = f.Finish()
        ArenaRangePropagation.RunOnPackage(arena, 2)
        ChirArenaVerifier.Verify(body)
        return (body.IsDeleted(brA), body.IsDeleted(brB))
    }

    @TestCase func affinePlusKGuardFoldsUpToKAndKeepsKPlusOne(): Unit {
        let (folded3, folded4) = CheckAffineGapLoop(0)
        @Expect(folded3, true)
        @Expect(folded4, false)
    }

    @TestCase func affineLenMinusKGuardFoldsUpToKAndKeepsKPlusOne(): Unit {
        let (folded2, folded3) = CheckAffineGapLoop(1)
        @Expect(folded2, true)
        @Expect(folded3, false)
    }

    @TestCase func affinePlusKLessEqualGuardFoldsBelowKAndKeepsK(): Unit {
        let (folded3, folded4) = CheckAffineGapLoop(2)
        @Expect(folded3, true)
        @Expect(folded4, false)
    }

    @TestCase func affineWrappingAddGuardFailsClosed(): Unit {
        let (folded3, folded4) = CheckAffineGapLoop(3)
        @Expect(folded3, false)
        @Expect(folded4, false)
    }

    @TestCase func affineCommutativeConstPlusIndexGuardHandlesSignedRange(): Unit {
        let (folded3, folded4) = CheckAffineGapLoop(4)
        @Expect(folded3, true)
        @Expect(folded4, false)
        // Also test RefineEdge on unconstrained signed `k + x < limit` where x can be negative.
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty(), c.GetInt64Ty()] })
        let i64Ty = f.c.GetInt64Ty()
        let x = f.fn.Param(0)
        let lim = f.fn.Param(1)
        let thenBlk = f.group.Block()
        let elseBlk = f.group.Block()
        let sum = f.entry.Binary(ExprKind.ADD, i64Ty, f.Literal(f.entry, 3), x, overflowStrategy: OverflowStrategy.THROWING)
        f.entry.Branch(f.Compare(f.entry, ExprKind.LT, sum, lim), thenBlk, elseBlk)
        f.Exit(thenBlk)
        f.Exit(elseBlk)
        let (arena, body) = f.Finish()
        ArenaRangePropagation.RunOnPackage(arena, 2)
        ChirArenaVerifier.Verify(body)
    }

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
        let optDef = f.b.Nominal(CustomDefKind.TYPE_ENUM, "std.core", "Option", source: "Option")
        let callee = f.b.Declare(f.c.GetFuncTy([ty], ty), "optionGetOrThrow",
            srcCodeIdentifier: "getOrThrow", packageName: "std.core")
        callee.SetOwner(optDef)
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
