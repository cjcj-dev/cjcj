package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.OverflowStrategy

private class SymbolicPerfFixture {
    let c = CHIRContext()
    let b: CHIRBuilder
    let pkg: Package
    let fn: Function
    let group: FixtureGroup
    let entry: FixtureBlock

    init(args: (CHIRContext) -> Array<Type>) {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage("symbolic_perf")
        let types = args(c)
        fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(types), c.GetUnitTy()), "subject", packageName: "symbolic_perf")
        for (ty in types) { b.CreateParameter(ty, INVALID_LOCATION, fn) }
        group = FixtureGroup(b, fn)
        entry = group.Block()
        group.SetEntryBlock(entry)
    }

    func Literal(block: FixtureBlock, value: Int64): FixtureOperand {
        let expr = block.Constant(c.GetInt64Ty(), IntLiteral(value))
        return expr
    }

    func Compare(block: FixtureBlock, kind: ExprKind, left: FixtureOperand, right: FixtureOperand): FixtureOperand {
        let expr = block.Binary(kind, c.GetBoolTy(), left, right)
        return expr
    }

    func AllocateSlot(block: FixtureBlock, ty: Type): FixtureInst {
        let expr = block.Allocate(c.GetRefTy(ty), ty)
        return expr
    }

    func LambdaEntry(parent: FixtureBlock, name: String): FixtureBlock {
        let ty = c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy())
        let body = FixtureGroup(b, fn)
        parent.Lambda(body, ty, ty, identifier: name)
        let entry = body.Block()
        body.SetEntryBlock(entry)
        AllocateSlot(entry, c.GetUnitTy()).ReturnSlot()
        return entry
    }

    func Exit(block: FixtureBlock): Unit { block.Exit() }

    func Import(): (ChirArenaPackage, ChirFuncArena) {
        let arena = FixturePackage(pkg)
        return (arena, arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow())
    }
}

@Test
class ArenaRangeSymbolicPerfTest {
    private func CheckComparison(joinBothEdges: Bool): Unit {
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty(), c.GetInt64Ty()] })
        let index = f.fn.GetParam(0)
        let length = f.fn.GetParam(1)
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
        let (arena, body) = f.Import()
        let id = branch.id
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
        let index = f.fn.GetParam(0)
        let length = f.fn.GetParam(1)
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
        let set = access.Intrinsic(f.c.GetUnitTy(), FixtureIntrinsic(kind: IntrinsicKind.VARRAY_SET,
            args: ArrayList<FixtureOperand>([f.fn.GetParam(2), f.Literal(access, 7), index])))
        f.Exit(access)
        f.Exit(done)
        let (arena, body) = f.Import()
        let id = set.id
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
        let def = b.CreateStructDef("std.core", "Array")
        def.SetSrcCodeIdentifier("Array")
        f.pkg.AddStruct(def)
        let array = f.c.GetStructTy(def, ArrayList<Type>())
        def.SetType(array)
        def.AddInstanceVar(MemberVarInfo("len", ty, isReadOnly: true))
        f.fn.SetType(f.c.GetFuncTy(ArrayList<Type>([ty, array, array]), f.c.GetUnitTy()))
        let firstArray = b.CreateParameter(array, INVALID_LOCATION, f.fn)
        let otherArray = b.CreateParameter(array, INVALID_LOCATION, f.fn)
        let index = f.fn.GetParam(0)
        let upper = f.group.Block()
        let check = f.group.Block()
        let failed = f.group.Block()
        let done = f.group.Block()
        let lower = f.Compare(f.entry, ExprKind.GE, index, f.Literal(f.entry, 0))
        f.entry.Branch(lower, upper, done)
        let length = upper.Field(ty, firstArray, ArrayList<UInt64>([0u64]))
        let less = f.Compare(upper, ExprKind.LT, index, length)
        upper.Branch(less, check, done)
        let queried = check.Field(ty, if (sameArray) { firstArray } else { otherArray }, ArrayList<UInt64>([0u64]))
        let unsigned = f.c.GetUInt64Ty()
        let left = check.NumericCast(unsigned, index, overflowStrategy: OverflowStrategy.WRAPPING)
        let right = check.NumericCast(unsigned, queried, overflowStrategy: OverflowStrategy.WRAPPING)
        let outOfBounds = f.Compare(check, ExprKind.GE, left, right)
        let branch = check.Branch(outOfBounds, failed, done)
        f.Exit(failed)
        f.Exit(done)
        let (arena, body) = f.Import()
        let id = branch.id
        let expected = ArenaRangeAnalysis(body).Selected(id)
        let names = ArenaArrayNames(arena.typeArena.strings)
        arena.typeArena.WithReadOnlyTypes({ =>
            @Expect(ArenaRangeAnalysis(body, names, true, 64).Selected(id), expected)
        })
        ArenaRangePropagation.RunOnPackage(arena, 2)
        @Expect(body.IsDeleted(id), sameArray)
        ChirArenaVerifier.Verify(body)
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
        f.Exit(inner)
        f.Exit(outer)
        f.Exit(f.entry)
        let (arena, body) = f.Import()
        let changed = ArenaLocalOptRunner.RunOnPackage(arena, 2, loads: false, getOrThrow: false)
        @Expect(changed, 1)
        @Expect(body.IsDeleted(dead.id), true)
        @Expect(body.IsDeleted(live.id), false)
        ChirArenaVerifier.Verify(body)
    }

    @TestCase func nestedLambdaReusesOnlyGetOrThrowOnSameValue(): Unit {
        let f = SymbolicPerfFixture({ _ => [] })
        let outer = f.LambdaEntry(f.entry, "outer")
        let inner = f.LambdaEntry(outer, "inner")
        let ty = f.c.GetInt64Ty()
        let callee = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([ty]), ty), "optionGetOrThrow",
            srcCodeIdentifier: "getOrThrow", packageName: "std.core")
        let arg = f.Literal(inner, 1)
        let different = f.Literal(inner, 2)
        let first = inner.Apply(ty, callee, args: ArrayList<FixtureOperand>([arg]))
        let control = inner.Apply(ty, callee, args: ArrayList<FixtureOperand>([different]))
        let redundant = inner.Apply(ty, callee, args: ArrayList<FixtureOperand>([arg]))
        for (expr in [first, control, redundant]) {  }
        f.Exit(inner)
        f.Exit(outer)
        f.Exit(f.entry)
        let (arena, body) = f.Import()
        let changed = ArenaLocalOptRunner.RunOnPackage(arena, 2, loads: false, allocates: false)
        @Expect(changed, 1)
        @Expect(body.IsDeleted(first.id), false)
        @Expect(body.IsDeleted(control.id), false)
        @Expect(body.IsDeleted(redundant.id), true)
        ChirArenaVerifier.Verify(body)
    }
}
