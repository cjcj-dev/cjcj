package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaSameSuccessorFoldTest {
    @TestCase
    func foldsBranchWhoseSuccessorsCoincide(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("same", params: [f.bool])
        let join = fn.Block()
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [fn.params[0], fn.Target(join), fn.Target(join)], payload: [0u64])
        fn.Exit(join)
        fn.Verify()
        let pass = ArenaSmallOpts(f.pkg, jobs: 2)
        @Expect(pass.RunRemoveUnreachableBlocks(), 1)
        @Expect(fn.Count(ExprKind.BRANCH), 0)
        @Expect(fn.Count(ExprKind.GOTO), 1)
        @Expect(fn.body.Operand(fn.First(ExprKind.GOTO), 0), fn.Target(join))
        @Expect(fn.body.ReadBlock(join).predLen, 1u32)
        @Expect(pass.RunRemoveUnreachableBlocks(), 0)
        fn.Verify()
    }

    @TestCase
    func foldsMultiBranchWhoseCasesAllReachDefault(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("cases", params: [f.int])
        let join = fn.Block()
        let target = fn.Target(join)
        fn.body.AppendExpr(fn.entry, ExprKind.MULTIBRANCH, [fn.params[0], target, target, target], payload: [0u64, 3, 5])
        fn.Exit(join)
        fn.Verify()
        let pass = ArenaSmallOpts(f.pkg, jobs: 2)
        @Expect(pass.RunRemoveUnreachableBlocks(), 1)
        @Expect(fn.Count(ExprKind.MULTIBRANCH), 0)
        @Expect(fn.Count(ExprKind.GOTO), 1)
        @Expect(fn.body.ReadBlock(join).predLen, 1u32)
        fn.Verify()
    }

    @TestCase
    func keepsBranchWithDistinctSuccessors(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("distinct", params: [f.bool])
        let left = fn.Block()
        let right = fn.Block()
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [fn.params[0], fn.Target(left), fn.Target(right)], payload: [0u64])
        fn.Exit(left)
        fn.Exit(right)
        fn.Verify()
        @Expect(ArenaSmallOpts(f.pkg, jobs: 2).RunRemoveUnreachableBlocks(), 0)
        @Expect(fn.Count(ExprKind.BRANCH), 1)
        @Expect(fn.Count(ExprKind.GOTO), 0)
        fn.Verify()
    }

    @TestCase
    func keepsMultiBranchWhenOneCaseOrDefaultDiffers(): Unit {
        let f = OptPackageFixture()
        let caseFn = f.Fn("caseDiffers", params: [f.int])
        let join = caseFn.Block()
        let other = caseFn.Block()
        caseFn.body.AppendExpr(caseFn.entry, ExprKind.MULTIBRANCH,
            [caseFn.params[0], caseFn.Target(join), caseFn.Target(join), caseFn.Target(other)], payload: [0u64, 3, 5])
        caseFn.Exit(join)
        caseFn.Exit(other)
        caseFn.Verify()
        let defaultFn = f.Fn("defaultDiffers", params: [f.int])
        let fallback = defaultFn.Block()
        let hit = defaultFn.Block()
        defaultFn.body.AppendExpr(defaultFn.entry, ExprKind.MULTIBRANCH,
            [defaultFn.params[0], defaultFn.Target(fallback), defaultFn.Target(hit), defaultFn.Target(hit)],
            payload: [0u64, 3, 5])
        defaultFn.Exit(fallback)
        defaultFn.Exit(hit)
        defaultFn.Verify()
        @Expect(ArenaSmallOpts(f.pkg, jobs: 2).RunRemoveUnreachableBlocks(), 0)
        @Expect(caseFn.Count(ExprKind.MULTIBRANCH), 1)
        @Expect(defaultFn.Count(ExprKind.MULTIBRANCH), 1)
        caseFn.Verify()
        defaultFn.Verify()
    }

    @TestCase
    func emptyDiamondCollapsesThroughMergeAndUnreachablePasses(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("diamond", params: [f.bool])
        let left = fn.Block()
        let right = fn.Block()
        let join = fn.Block()
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [fn.params[0], fn.Target(left), fn.Target(right)], payload: [0u64])
        fn.Jump(left, join)
        fn.Jump(right, join)
        fn.Exit(join)
        fn.Verify()
        let pass = ArenaSmallOpts(f.pkg, jobs: 2)
        @Expect(pass.RunMergeBlocks() > 0)
        @Expect(fn.Count(ExprKind.BRANCH), 1)
        let branch = fn.First(ExprKind.BRANCH)
        @Expect(fn.body.Operand(branch, 1), fn.body.Operand(branch, 2))
        @Expect(pass.RunRemoveUnreachableBlocks(), 1)
        @Expect(fn.Count(ExprKind.BRANCH), 0)
        @Expect(pass.RunMergeBlocks() > 0)
        @Expect(fn.Count(ExprKind.GOTO), 0)
        @Expect(fn.Count(ExprKind.EXIT), 1)
        @Expect(fn.body.ReadLink(fn.First(ExprKind.EXIT)).parent, fn.entry)
        fn.Verify()
    }
}
