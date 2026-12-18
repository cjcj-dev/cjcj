package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaInstanceOfFoldTest {
    @TestCase
    func foldsTestAgainstOwnStaticType(): Unit {
        let f = OptPackageFixture()
        let leaf = f.Nominal("Leaf")
        let ref = f.Ty(TypeKind.TYPE_REFTYPE, args: [leaf])
        let fn = f.Fn("own", params: [f.int, ref, ref])
        let scalar = fn.Value(f.bool)
        fn.body.AppendExpr(fn.entry, ExprKind.INSTANCEOF, [fn.params[0]], result: scalar, payload: [UInt64(f.int)])
        let object = fn.Value(f.bool)
        fn.body.AppendExpr(fn.entry, ExprKind.INSTANCEOF, [fn.params[1]], result: object, payload: [UInt64(leaf)])
        let reference = fn.Value(f.bool)
        fn.body.AppendExpr(fn.entry, ExprKind.INSTANCEOF, [fn.params[2]], result: reference, payload: [UInt64(ref)])
        let taken = fn.Block()
        let skipped = fn.Block()
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [scalar, fn.Target(taken), fn.Target(skipped)], payload: [0u64])
        fn.Exit(taken)
        fn.Exit(skipped)
        fn.Verify()
        fn.body.Unfreeze()
        let analysis = ArenaConstAnalysis(fn.body)
        for (value in [scalar, object, reference]) {
            @Expect(analysis.Value(value).tag, ArenaConstCell.BoolValue)
            @Expect(analysis.Value(value).value, 1u64)
        }
        @Expect(analysis.Reached(skipped), false)
        @Expect(analysis.Rewrite(), 4)
        @Expect(fn.Count(ExprKind.INSTANCEOF), 0)
        @Expect(fn.Count(ExprKind.CONSTANT), 3)
        @Expect(fn.Count(ExprKind.BRANCH), 0)
        fn.Verify()
    }

    @TestCase
    func keepsSubtypeNegativeAndLateBoundTests(): Unit {
        let f = OptPackageFixture()
        let base = f.Nominal("Base")
        let leaf = f.Nominal("Leaf", parents: [base])
        let generic = f.Ty(TypeKind.TYPE_GENERIC)
        let fn = f.Fn("other", params: [f.Ty(TypeKind.TYPE_REFTYPE, args: [leaf]), f.int, generic])
        let upcast = fn.Value(f.bool)
        fn.body.AppendExpr(fn.entry, ExprKind.INSTANCEOF, [fn.params[0]], result: upcast, payload: [UInt64(base)])
        let mismatch = fn.Value(f.bool)
        fn.body.AppendExpr(fn.entry, ExprKind.INSTANCEOF, [fn.params[1]], result: mismatch, payload: [UInt64(f.bool)])
        let late = fn.Value(f.bool)
        fn.body.AppendExpr(fn.entry, ExprKind.INSTANCEOF, [fn.params[2]], result: late, payload: [UInt64(generic)])
        fn.Exit(fn.entry)
        fn.Verify()
        fn.body.Unfreeze()
        let analysis = ArenaConstAnalysis(fn.body)
        for (value in [upcast, mismatch, late]) {
            @Expect(analysis.Value(value).tag, ArenaConstCell.Top)
        }
        @Expect(analysis.Rewrite(), 0)
        @Expect(fn.Count(ExprKind.INSTANCEOF), 3)
        fn.Verify()
    }
}
