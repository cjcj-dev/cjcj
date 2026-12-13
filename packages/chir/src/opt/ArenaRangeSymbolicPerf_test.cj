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
    let group: BlockGroup
    let entry: Block

    init(args: (CHIRContext) -> Array<Type>) {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage("symbolic_perf")
        let types = args(c)
        fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(types), c.GetUnitTy()), "subject", packageName: "symbolic_perf")
        for (ty in types) { b.CreateParameter(ty, INVALID_LOCATION, fn) }
        group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        entry = b.CreateBlock(group)
        group.SetEntryBlock(entry)
    }

    func Literal(block: Block, value: Int64): Value {
        let expr = b.CreateConstant(c.GetInt64Ty(), IntLiteral(value), block)
        block.AppendExpression(expr)
        return expr.GetResult().getOrThrow()
    }

    func Compare(block: Block, kind: ExprKind, left: Value, right: Value): Value {
        let expr = b.CreateBinaryExpression(kind, c.GetBoolTy(), left, right, block)
        block.AppendExpression(expr)
        return expr.GetResult().getOrThrow()
    }

    func AllocateSlot(block: Block, ty: Type): Allocate {
        let expr = b.CreateAllocate(c.GetRefTy(ty), ty, block)
        block.AppendExpression(expr)
        return expr
    }

    func LambdaEntry(parent: Block, name: String): Block {
        let ty = c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy())
        let lambda = b.CreateLambda(ty, ty, parent, identifier: name)
        parent.AppendExpression(lambda)
        let body = b.CreateBlockGroup(fn)
        lambda.InitBody(body)
        let entry = b.CreateBlock(body)
        body.SetEntryBlock(entry)
        lambda.SetReturnValue(AllocateSlot(entry, c.GetUnitTy()).GetResult().getOrThrow())
        return entry
    }

    func Exit(block: Block): Unit { block.AppendExpression(b.CreateExit(None, block)) }

    func Import(): (ChirArenaPackage, ChirFuncArena, Array<Expression>) {
        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 1)
        let (body, _, expressions) = ChirArenaImporter.ImportForMaterialization(fn, arena.typeArena, pkg: Some(arena))
        arena.SetBody(body.FunctionId(), body)
        return (arena, body, expressions)
    }
}

private func SymbolicPerfExprId(expressions: Array<Expression>, expr: Expression): ExprId {
    for (i in 0..expressions.size) {
        if (refEq(expressions[i], expr)) { return UInt32(i) }
    }
    throw IllegalArgumentException("missing test expression")
}

@Test
class ArenaRangeSymbolicPerfTest {
    private func CheckComparison(joinBothEdges: Bool): Unit {
        let f = SymbolicPerfFixture({ c => [c.GetInt64Ty(), c.GetInt64Ty()] })
        let b = f.b
        let index = f.fn.GetParam(0)
        let length = f.fn.GetParam(1)
        let reached = b.CreateBlock(f.group)
        let other = b.CreateBlock(f.group)
        let yes = b.CreateBlock(f.group)
        let no = b.CreateBlock(f.group)
        let guard = f.Compare(f.entry, ExprKind.LT, index, length)
        f.entry.AppendExpression(b.CreateBranch(guard, reached, other, f.entry))
        if (joinBothEdges) { other.AppendExpression(b.CreateGoTo(reached, other)) }
        else { f.Exit(other) }
        let recheck = f.Compare(reached, ExprKind.GT, length, index)
        let branch = b.CreateBranch(recheck, yes, no, reached)
        reached.AppendExpression(branch)
        f.Exit(yes)
        f.Exit(no)
        let (arena, body, expressions) = f.Import()
        let id = SymbolicPerfExprId(expressions, branch)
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
        let b = f.b
        let index = f.fn.GetParam(0)
        let length = f.fn.GetParam(1)
        let upper = b.CreateBlock(f.group)
        let limit = b.CreateBlock(f.group)
        let access = b.CreateBlock(f.group)
        let done = b.CreateBlock(f.group)
        if (nonnegative) {
            let lower = f.Compare(f.entry, ExprKind.GE, index, f.Literal(f.entry, 0))
            f.entry.AppendExpression(b.CreateBranch(lower, upper, done, f.entry))
        } else { f.entry.AppendExpression(b.CreateGoTo(upper, f.entry)) }
        let less = f.Compare(upper, ExprKind.LT, index, length)
        upper.AppendExpression(b.CreateBranch(less, limit, done, upper))
        let lengthBound = f.Compare(limit, ExprKind.LE, length, f.Literal(limit, 4))
        limit.AppendExpression(b.CreateBranch(lengthBound, access, done, limit))
        let set = b.CreateIntrinsic(f.c.GetUnitTy(), IntrisicCallContext(kind: IntrinsicKind.VARRAY_SET,
            args: ArrayList<Value>([f.fn.GetParam(2), f.Literal(access, 7), index])), access)
        access.AppendExpression(set)
        f.Exit(access)
        f.Exit(done)
        let (arena, body, expressions) = f.Import()
        let id = SymbolicPerfExprId(expressions, set)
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
        let upper = b.CreateBlock(f.group)
        let check = b.CreateBlock(f.group)
        let failed = b.CreateBlock(f.group)
        let done = b.CreateBlock(f.group)
        let lower = f.Compare(f.entry, ExprKind.GE, index, f.Literal(f.entry, 0))
        f.entry.AppendExpression(b.CreateBranch(lower, upper, done, f.entry))
        let length = b.CreateField(ty, firstArray, ArrayList<UInt64>([0u64]), upper)
        upper.AppendExpression(length)
        let less = f.Compare(upper, ExprKind.LT, index, length.GetResult().getOrThrow())
        upper.AppendExpression(b.CreateBranch(less, check, done, upper))
        let queried = b.CreateField(ty, if (sameArray) { firstArray } else { otherArray },
            ArrayList<UInt64>([0u64]), check)
        check.AppendExpression(queried)
        let unsigned = f.c.GetUInt64Ty()
        let left = b.CreateNumericCast(unsigned, index, check, overflowStrategy: OverflowStrategy.WRAPPING)
        let right = b.CreateNumericCast(unsigned, queried.GetResult().getOrThrow(), check,
            overflowStrategy: OverflowStrategy.WRAPPING)
        check.AppendExpression(left)
        check.AppendExpression(right)
        let outOfBounds = f.Compare(check, ExprKind.GE, left.GetResult().getOrThrow(), right.GetResult().getOrThrow())
        let branch = b.CreateBranch(outOfBounds, failed, done, check)
        check.AppendExpression(branch)
        f.Exit(failed)
        f.Exit(done)
        let (arena, body, expressions) = f.Import()
        let id = SymbolicPerfExprId(expressions, branch)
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
        inner.AppendExpression(f.b.CreateStore(value, dead.GetResult().getOrThrow(), inner))
        inner.AppendExpression(f.b.CreateLoad(ty, live.GetResult().getOrThrow(), inner))
        f.Exit(inner)
        f.Exit(outer)
        f.Exit(f.entry)
        let (arena, body, expressions) = f.Import()
        let changed = ArenaLocalOptRunner.RunOnPackage(arena, 2, loads: false, getOrThrow: false)
        @Expect(changed, 1)
        @Expect(body.IsDeleted(SymbolicPerfExprId(expressions, dead)), true)
        @Expect(body.IsDeleted(SymbolicPerfExprId(expressions, live)), false)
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
        let first = f.b.CreateApply(ty, callee, FuncCallContext(args: ArrayList<Value>([arg])), inner)
        let control = f.b.CreateApply(ty, callee, FuncCallContext(args: ArrayList<Value>([different])), inner)
        let redundant = f.b.CreateApply(ty, callee, FuncCallContext(args: ArrayList<Value>([arg])), inner)
        for (expr in [first, control, redundant]) { inner.AppendExpression(expr) }
        f.Exit(inner)
        f.Exit(outer)
        f.Exit(f.entry)
        let (arena, body, expressions) = f.Import()
        let changed = ArenaLocalOptRunner.RunOnPackage(arena, 2, loads: false, allocates: false)
        @Expect(changed, 1)
        @Expect(body.IsDeleted(SymbolicPerfExprId(expressions, first)), false)
        @Expect(body.IsDeleted(SymbolicPerfExprId(expressions, control)), false)
        @Expect(body.IsDeleted(SymbolicPerfExprId(expressions, redundant)), true)
        ChirArenaVerifier.Verify(body)
    }
}
