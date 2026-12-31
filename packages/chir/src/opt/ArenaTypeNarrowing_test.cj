package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

// Object <- Base <- Sub <- Leaf, and Object <- Other. Shape is an interface.
class TypeFactFixture {
    let f = OptPackageFixture()
    let object: ChirTypeId
    let base: ChirTypeId
    let sub: ChirTypeId
    let leaf: ChirTypeId
    let other: ChirTypeId
    let shape: ChirTypeId
    let truth: ArenaTruthConstants

    init() {
        object = f.Nominal("Object", pkgName: "std.core")
        base = f.Nominal("Base")
        sub = f.Nominal("Sub")
        leaf = f.Nominal("Leaf")
        other = f.Nominal("Other")
        shape = f.Nominal("Shape", interfaceDef: true)
        for ((child, parent) in [(base, object), (sub, base), (leaf, sub), (other, object)]) {
            let id = f.types.ReadType(child).defId
            var row = f.types.ReadDefinition(id)
            row.superClass = parent
            f.types.SetDefinition(id, row)
        }
        truth = ArenaTruthConstants(f.types)
    }

    func Ref(ty: ChirTypeId): ChirTypeId { f.Ty(TypeKind.TYPE_REFTYPE, args: [ty]) }

    func Is(fn: OptBodyFixture, block: BlockId, value: ValId, ty: ChirTypeId): ValId {
        let result = fn.Value(f.bool)
        fn.body.AppendExpr(block, ExprKind.INSTANCEOF, [value], result: result, payload: [UInt64(ty)])
        return result
    }

    func Cast(fn: OptBodyFixture, block: BlockId, value: ValId, ty: ChirTypeId): ValId {
        let result = fn.Value(Ref(ty))
        fn.body.AppendExpr(block, ExprKind.CLASS_STATIC_CAST, [value], result: result)
        return result
    }

    func Info(fn: OptBodyFixture, block: BlockId, value: ValId): ValId {
        let result = fn.Value(f.unit)
        fn.body.AppendExpr(block, ExprKind.GET_RTTI, [value], result: result)
        return result
    }

    func StaticInfo(fn: OptBodyFixture, block: BlockId, ty: ChirTypeId): ValId {
        let result = fn.Value(f.unit)
        fn.body.AppendExpr(block, ExprKind.GET_RTTI_STATIC, [], result: result, payload: [UInt64(ty)])
        return result
    }

    func Load(fn: OptBodyFixture, block: BlockId, slot: ValId, ty: ChirTypeId): ValId {
        let result = fn.Value(ty)
        fn.body.AppendExpr(block, ExprKind.LOAD, [slot], result: result)
        return result
    }

    func Store(fn: OptBodyFixture, block: BlockId, value: ValId, slot: ValId): Unit {
        fn.body.AppendExpr(block, ExprKind.STORE, [value, slot])
    }

    func Fork(fn: OptBodyFixture, block: BlockId, condition: ValId, yes: BlockId, no: BlockId): Unit {
        fn.body.AppendExpr(block, ExprKind.BRANCH, [condition, fn.Target(yes), fn.Target(no)], payload: [0u64])
    }

    func Narrow(fn: OptBodyFixture, hierarchy!: Bool = true): Int64 {
        fn.Verify()
        fn.body.Unfreeze()
        let count = f.types.WithReadOnlyTypes({ => ArenaTypeNarrowing.Run(fn.body, truth, hierarchy: hierarchy) })
        fn.Verify()
        return count
    }

    // "yes", "no", or "?" while the test is still evaluated at run time.
    func Answer(fn: OptBodyFixture, value: ValId): String {
        let def = fn.body.ReadValue(value).defExpr
        if (def == ARENA_INVALID_ID || ArenaKind(fn.body, def) != ExprKind.CONSTANT) { return "?" }
        let literal = f.types.ReadConstant(fn.body.ReadValue(fn.body.Operand(def, 0)).meta)
        return if (literal.bits == 1) { "yes" } else { "no" }
    }
}

@Test
class ArenaTypeNarrowingTest {
    @TestCase
    func disconnectedEdgeDoesNotDominate(): Unit {
        let fn = OptPackageFixture().Fn("disconnected")
        let dead = fn.Block()
        let deadExit = fn.Block()
        let liveExit = fn.Block()
        fn.Jump(fn.entry, liveExit)
        fn.Exit(liveExit)
        fn.Jump(dead, deadExit)
        fn.Exit(deadExit)
        fn.Verify()
        let dom = ArenaDominators(fn.body)
        @Expect(dom.EdgeDominates(fn.entry, liveExit))
        @Expect(!dom.EdgeDominates(dead, deadExit))
    }

    @TestCase
    func foldsTestsBelowEachEdge(): Unit {
        let t = TypeFactFixture()
        let fn = t.f.Fn("edges", params: [t.Ref(t.object)])
        let x = fn.params[0]
        let (yes, no, join) = (fn.Block(), fn.Block(), fn.Block())
        t.Fork(fn, fn.entry, t.Is(fn, fn.entry, x, t.sub), yes, no)
        let same = t.Is(fn, yes, x, t.sub)
        let wider = t.Is(fn, yes, x, t.base)
        let unrelated = t.Is(fn, yes, x, t.other)
        let refused = t.Is(fn, no, x, t.sub)
        let below = t.Is(fn, no, x, t.leaf)
        fn.Jump(yes, join)
        fn.Jump(no, join)
        fn.Exit(join)
        @Expect(fn.Count(ExprKind.INSTANCEOF), 6)
        @Expect(t.Narrow(fn), 5)
        @Expect(fn.Count(ExprKind.INSTANCEOF), 1)
        @Expect(fn.Count(ExprKind.CONSTANT), 5)
        @Expect([same, wider, unrelated, refused, below].map({ v => t.Answer(fn, v) }) == ["yes", "yes", "no", "no", "no"])
    }

    @TestCase
    func negationSwapsTheEdges(): Unit {
        let t = TypeFactFixture()
        let fn = t.f.Fn("not", params: [t.Ref(t.object)])
        let x = fn.params[0]
        let (yes, no) = (fn.Block(), fn.Block())
        let inverted = fn.Value(t.f.bool)
        fn.body.AppendExpr(fn.entry, ExprKind.NOT, [t.Is(fn, fn.entry, x, t.sub)], result: inverted, payload: [0u64])
        t.Fork(fn, fn.entry, inverted, yes, no)
        let refused = t.Is(fn, yes, x, t.leaf)
        let taken = t.Is(fn, no, x, t.base)
        fn.Exit(yes)
        fn.Exit(no)
        @Expect(t.Narrow(fn), 2)
        @Expect(t.Answer(fn, refused), "no")
        @Expect(t.Answer(fn, taken), "yes")
    }

    @TestCase
    func keepsTestsTheEdgeDoesNotDecide(): Unit {
        let t = TypeFactFixture()
        let fn = t.f.Fn("open", params: [t.Ref(t.object), t.Ref(t.object)])
        let x = fn.params[0]
        let (yes, no, join) = (fn.Block(), fn.Block(), fn.Block())
        t.Fork(fn, fn.entry, t.Is(fn, fn.entry, x, t.sub), yes, no)
        let open = [t.Is(fn, yes, x, t.leaf), t.Is(fn, yes, x, t.shape), t.Is(fn, yes, fn.params[1], t.sub),
            t.Is(fn, no, x, t.base), t.Is(fn, no, x, t.other), t.Is(fn, join, x, t.base)]
        fn.Jump(yes, join)
        fn.Jump(no, join)
        fn.Exit(join)
        @Expect(t.Narrow(fn), 0)
        for (value in open) { @Expect(t.Answer(fn, value), "?") }
        @Expect(fn.Count(ExprKind.INSTANCEOF), 7)
    }

    // entry -> target is critical: `other` also reaches target without the test.
    @TestCase
    func criticalEdgeProvesNothing(): Unit {
        let t = TypeFactFixture()
        let fn = t.f.Fn("critical", params: [t.Ref(t.object)])
        let x = fn.params[0]
        let (target, side) = (fn.Block(), fn.Block())
        t.Fork(fn, fn.entry, t.Is(fn, fn.entry, x, t.sub), target, side)
        fn.Jump(side, target)
        let merged = t.Is(fn, target, x, t.base)
        fn.Exit(target)
        @Expect(t.Narrow(fn), 0)
        @Expect(t.Answer(fn, merged), "?")

        // Both edges of one branch into the same block decide nothing either.
        let both = t.f.Fn("both", params: [t.Ref(t.object)])
        let next = both.Block()
        t.Fork(both, both.entry, t.Is(both, both.entry, both.params[0], t.sub), next, next)
        let after = t.Is(both, next, both.params[0], t.base)
        both.Exit(next)
        @Expect(t.Narrow(both), 0)
        @Expect(t.Answer(both, after), "?")
    }

    // A loop header entered through the edge keeps the fact across its own latch.
    @TestCase
    func edgeIntoLoopHeaderHoldsInTheLoop(): Unit {
        let t = TypeFactFixture()
        let fn = t.f.Fn("loop", params: [t.Ref(t.object), t.f.bool])
        let x = fn.params[0]
        let (header, no) = (fn.Block(), fn.Block())
        t.Fork(fn, fn.entry, t.Is(fn, fn.entry, x, t.sub), header, no)
        let inside = t.Is(fn, header, x, t.base)
        t.Fork(fn, header, fn.params[1], header, no)
        let after = t.Is(fn, no, x, t.base)
        fn.Exit(no)
        @Expect(t.Narrow(fn), 1)
        @Expect(t.Answer(fn, inside), "yes")
        @Expect(t.Answer(fn, after), "?")
    }

    @TestCase
    func reusesDominatingResultsOnly(): Unit {
        let t = TypeFactFixture()
        let fn = t.f.Fn("reuse", params: [t.Ref(t.object), t.f.bool])
        let x = fn.params[0]
        let (left, right, join) = (fn.Block(), fn.Block(), fn.Block())
        let first = t.Cast(fn, fn.entry, x, t.base)
        let info = t.Info(fn, fn.entry, x)
        let named = t.StaticInfo(fn, fn.entry, t.leaf)
        t.Fork(fn, fn.entry, fn.params[1], left, right)
        // Repeats of entry, through another view of the same object.
        let again = t.Cast(fn, left, x, t.base)
        t.Info(fn, left, again)
        t.StaticInfo(fn, left, t.leaf)
        let up = t.Cast(fn, left, again, t.object)
        let tested = t.Is(fn, left, up, t.base)
        // Known on one side only.
        t.Cast(fn, left, x, t.sub)
        t.StaticInfo(fn, left, t.sub)
        t.Cast(fn, right, x, t.sub)
        t.StaticInfo(fn, right, t.sub)
        let late = t.Is(fn, join, x, t.sub)
        fn.Jump(left, join)
        fn.Jump(right, join)
        fn.Exit(join)
        @Expect((fn.Count(ExprKind.CLASS_STATIC_CAST), fn.Count(ExprKind.GET_RTTI), fn.Count(ExprKind.GET_RTTI_STATIC)) == (5, 2, 4))
        @Expect(t.Narrow(fn), 5)
        @Expect((fn.Count(ExprKind.CLASS_STATIC_CAST), fn.Count(ExprKind.GET_RTTI), fn.Count(ExprKind.GET_RTTI_STATIC)) == (3, 1, 3))
        @Expect(t.Answer(fn, tested), "yes")
        @Expect(t.Answer(fn, late), "?")
        for (value in [first, info, named]) {
            @Expect(fn.body.ReadLink(fn.body.ReadValue(value).defExpr).parent, fn.entry)
        }
    }

    @TestCase
    func reloadedSlotIsAnotherObject(): Unit {
        let t = TypeFactFixture()
        let object = t.Ref(t.object)
        let fn = t.f.Fn("reload", params: [t.Ref(object), object])
        let (yes, no) = (fn.Block(), fn.Block())
        t.Fork(fn, fn.entry, t.Is(fn, fn.entry, t.Load(fn, fn.entry, fn.params[0], object), t.sub), yes, no)
        t.Store(fn, yes, fn.params[1], fn.params[0])
        let reloaded = t.Is(fn, yes, t.Load(fn, yes, fn.params[0], object), t.sub)
        fn.Exit(yes)
        fn.Exit(no)
        @Expect(t.Narrow(fn), 0)
        @Expect(t.Answer(fn, reloaded), "?")
    }

    @TestCase
    func staticTypesDecideThroughTheHierarchyOnlyWhenAllowed(): Unit {
        let t = TypeFactFixture()
        for ((hierarchy, answers) in [(true, ["yes", "no", "?", "?"]), (false, ["?", "?", "?", "?"])]) {
            let fn = t.f.Fn("static${hierarchy}", params: [t.Ref(t.sub)])
            let x = fn.params[0]
            let tests = [t.base, t.other, t.leaf, t.shape].map({ ty => t.Is(fn, fn.entry, x, ty) })
            fn.Exit(fn.entry)
            t.Narrow(fn, hierarchy: hierarchy)
            @Expect(tests.map({ v => t.Answer(fn, v) }) == answers)
        }
    }

    // An import that lost its superclass must not look unrelated to everything.
    @TestCase
    func brokenSuperclassChainStaysUnknown(): Unit {
        let t = TypeFactFixture()
        let orphan = t.f.Nominal("Orphan")
        let fn = t.f.Fn("orphan", params: [t.Ref(orphan)])
        let first = t.Is(fn, fn.entry, fn.params[0], t.base)
        let second = t.Is(fn, fn.entry, fn.params[0], t.other)
        fn.Exit(fn.entry)
        @Expect(t.Narrow(fn), 0)
        @Expect(t.Answer(fn, first), "?")
        @Expect(t.Answer(fn, second), "?")
    }
}
