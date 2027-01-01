package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

// entry -> header; header -> body | exit; body -> header. The body may run zero times.
class TypeInfoLoop {
    let t = TypeFactFixture()
    let fn: OptBodyFixture
    let header: BlockId
    let inner: BlockId
    let exit: BlockId
    let again: ValId

    // params[0] is the receiver, params[1] a class argument, params[2] a slot of one.
    init() {
        let object = t.Ref(t.base)
        fn = t.f.Fn("loop", params: [object, object, t.Ref(object), t.f.bool], owner: t.f.types.ReadType(t.base).defId)
        header = fn.Block()
        inner = fn.Block()
        exit = fn.Block()
        again = fn.params[3]
    }

    func Close(): Unit {
        fn.Jump(fn.entry, header)
        t.Fork(fn, header, again, inner, exit)
        fn.Jump(inner, header)
        fn.Exit(exit)
    }

    func Hoist(): Int64 {
        fn.Verify()
        fn.body.Unfreeze()
        let count = t.f.types.WithReadOnlyTypes({ => ArenaTypeInfoHoist.Run(fn.body) })
        fn.Verify()
        return count
    }

    func Where(value: ValId): BlockId { fn.body.ReadLink(fn.body.ReadValue(value).defExpr).parent }

    func In(block: BlockId): Int64 {
        var count = 0
        var expr = fn.body.ReadBlock(block).firstExpr
        while (expr != ARENA_INVALID_ID) {
            match (ArenaKind(fn.body, expr)) {
                case ExprKind.GET_RTTI | ExprKind.GET_RTTI_STATIC | ExprKind.INSTANCEOF => count++
                case _ => ()
            }
            expr = fn.body.ReadLink(expr).next
        }
        return count
    }
}

@Test
class ArenaTypeInfoHoistTest {
    @TestCase
    func hoistsOnlyStaticStringViews(): Unit {
        let l = TypeInfoLoop()
        let f = l.t.f
        let ty = f.Nominal("String", pkgName: "std.core", kind: TypeKind.TYPE_STRUCT)
        let localTy = ArenaOptWithModal(f.types, ty, 2)
        let bits = UInt64(f.types.strings.Intern("abc"))
        let view = l.fn.Value(ty)
        let local = l.fn.Value(localTy)
        for ((value, id) in [(view, ty), (local, localTy)]) {
            let literal = ArenaOptLiteral(l.fn.body, id, LiteralKind.STRING, bits: bits)
            l.fn.body.AppendExpr(l.inner, ExprKind.CONSTANT, [literal], result: value)
        }
        l.Close()
        @Expect(l.Hoist(), 1)
        @Expect(l.Where(view), l.fn.entry)
        @Expect(l.Where(local), l.inner)
    }

    @TestCase
    func hoistsReceiverAndClassTypeInfo(): Unit {
        let l = TypeInfoLoop()
        let view = l.t.Cast(l.fn, l.inner, l.fn.params[0], l.t.sub)
        let info = l.t.Info(l.fn, l.inner, view)
        let named = l.t.StaticInfo(l.fn, l.inner, l.t.leaf)
        let tested = l.t.Is(l.fn, l.inner, l.fn.params[0], l.t.leaf)
        // Neither a store nor a call can change an object's class.
        l.t.Store(l.fn, l.inner, l.fn.params[1], l.fn.params[2])
        l.fn.Apply(l.inner, l.t.f.Decl("opaque", [], l.t.f.unit), result: l.fn.Value(l.t.f.unit))
        l.Close()
        @Expect((l.In(l.fn.entry), l.In(l.inner)) == (0, 3))
        @Expect(l.Hoist(), 3)
        @Expect((l.In(l.fn.entry), l.In(l.inner)) == (3, 0))
        for (value in [info, named, tested]) { @Expect(l.Where(value), l.fn.entry) }
        // The cast stayed behind, so the read now names the receiver itself.
        @Expect(l.fn.body.Operand(l.fn.body.ReadValue(info).defExpr, 0), l.fn.params[0])
        @Expect(l.Where(view), l.inner)
        @Expect(ArenaKind(l.fn.body, l.fn.body.ReadBlock(l.fn.entry).lastExpr), ExprKind.GOTO)
    }

    @TestCase
    func zeroTripLoopKeepsPossiblyFaultingReads(): Unit {
        let l = TypeInfoLoop()
        let info = l.t.Info(l.fn, l.inner, l.fn.params[1])
        let tested = l.t.Is(l.fn, l.inner, l.fn.params[1], l.t.leaf)
        l.Close()
        @Expect(l.Hoist(), 0)
        @Expect(l.Where(info), l.inner)
        @Expect(l.Where(tested), l.inner)
    }

    @TestCase
    func earlierReadProvesTheObject(): Unit {
        let l = TypeInfoLoop()
        l.t.Info(l.fn, l.fn.entry, l.fn.params[1])
        let tested = l.t.Is(l.fn, l.inner, l.fn.params[1], l.t.leaf)
        l.Close()
        @Expect(l.Hoist(), 1)
        @Expect(l.Where(tested), l.fn.entry)
    }

    // The header runs at least once, so its leading read is not speculative.
    @TestCase
    func hoistsUnprovenReadsOnlyFromTheTopOfTheHeader(): Unit {
        let top = TypeInfoLoop()
        let info = top.t.Info(top.fn, top.header, top.fn.params[1])
        top.Close()
        @Expect(top.Hoist(), 1)
        @Expect(top.Where(info), top.fn.entry)

        let after = TypeInfoLoop()
        after.fn.Apply(after.header, after.t.f.Decl("opaque", [], after.t.f.unit), result: after.fn.Value(after.t.f.unit))
        let late = after.t.Info(after.fn, after.header, after.fn.params[1])
        after.Close()
        @Expect(after.Hoist(), 0)
        @Expect(after.Where(late), after.header)
    }

    @TestCase
    func reloadedObjectsStayInTheLoop(): Unit {
        let l = TypeInfoLoop()
        let object = l.t.Ref(l.t.base)
        let load = l.t.Load(l.fn, l.header, l.fn.params[2], object)
        let info = l.t.Info(l.fn, l.header, load)
        l.t.Store(l.fn, l.inner, l.fn.params[0], l.fn.params[2])
        l.fn.Apply(l.inner, l.t.f.Decl("opaque", [], l.t.f.unit), result: l.fn.Value(l.t.f.unit))
        let second = l.t.Is(l.fn, l.inner, l.t.Load(l.fn, l.inner, l.fn.params[2], object), l.t.leaf)
        l.Close()
        @Expect(l.Hoist(), 0)
        @Expect(l.Where(load), l.header)
        @Expect(l.Where(info), l.header)
        @Expect(l.Where(second), l.inner)
    }

    @TestCase
    func conditionalReadStays(): Unit {
        let l = TypeInfoLoop()
        let (rare, latch) = (l.fn.Block(), l.fn.Block())
        l.fn.Jump(l.fn.entry, l.header)
        l.t.Fork(l.fn, l.header, l.again, l.inner, l.exit)
        l.t.Fork(l.fn, l.inner, l.again, rare, latch)
        let info = l.t.Info(l.fn, rare, l.fn.params[0])
        l.fn.Jump(rare, latch)
        l.fn.Jump(latch, l.header)
        l.fn.Exit(l.exit)
        @Expect(l.Hoist(), 0)
        @Expect(l.Where(info), rare)
    }

    @TestCase
    func loopWithTwoEntriesIsLeftAlone(): Unit {
        let l = TypeInfoLoop()
        let side = l.fn.Block()
        l.t.Fork(l.fn, l.fn.entry, l.again, l.header, side)
        l.fn.Jump(side, l.header)
        let info = l.t.Info(l.fn, l.inner, l.fn.params[0])
        l.t.Fork(l.fn, l.header, l.again, l.inner, l.exit)
        l.fn.Jump(l.inner, l.header)
        l.fn.Exit(l.exit)
        @Expect(l.Hoist(), 0)
        @Expect(l.Where(info), l.inner)
    }

    @TestCase
    func climbsOutOfNestedLoops(): Unit {
        let l = TypeInfoLoop()
        let (nested, latch) = (l.fn.Block(), l.fn.Block())
        let info = l.t.Info(l.fn, nested, l.fn.params[0])
        l.fn.Jump(l.fn.entry, l.header)
        l.t.Fork(l.fn, l.header, l.again, l.inner, l.exit)
        l.fn.Jump(l.inner, nested)
        l.t.Fork(l.fn, nested, l.again, nested, latch)
        l.fn.Jump(latch, l.header)
        l.fn.Exit(l.exit)
        @Expect(l.Hoist(), 2)
        @Expect(l.Where(info), l.fn.entry)
    }

    @TestCase
    func packageRunnerAppliesBothWhenAsked(): Unit {
        let t = TypeFactFixture()
        let bodies = ["a", "b", "c", "d"].map({ name =>
            let fn = t.f.Fn(name, params: [t.Ref(t.sub), t.f.bool], owner: t.f.types.ReadType(t.sub).defId)
            let (header, exit) = (fn.Block(), fn.Block())
            fn.Jump(fn.entry, header)
            t.Info(fn, header, fn.params[0])
            t.Info(fn, header, fn.params[0])
            t.Is(fn, header, fn.params[0], t.base)
            t.Fork(fn, header, fn.params[1], header, exit)
            fn.Exit(exit)
            fn.Verify()
            fn.body.Unfreeze()
            fn
        })
        @Expect(ArenaLocalOptRunner.RunOnPackage(t.f.pkg, 2), 0)
        @Expect(ArenaLocalOptRunner.RunOnPackage(t.f.pkg, 2, typeFacts: true, hoistTypeInfo: true), 12)
        for (fn in bodies) {
            @Expect((fn.Count(ExprKind.GET_RTTI), fn.Count(ExprKind.INSTANCEOF), fn.Count(ExprKind.CONSTANT)) == (1, 0, 1))
            @Expect(fn.body.ReadLink(fn.First(ExprKind.GET_RTTI)).parent, fn.entry)
            fn.Verify()
        }
    }
}
