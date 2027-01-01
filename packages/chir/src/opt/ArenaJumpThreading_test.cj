package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

// The shape of `for (i in 0..n) { if (hit) { return } }`:
//   entry -> header; header -> test | next; next -> found | latch
//   found: level = 2, goto header; latch: level = 0, goto header
//   test: level > 0 ? done : next
class ExitLevelLoop {
    let t = TypeFactFixture()
    let fn: OptBodyFixture
    let level: ValId
    let header: BlockId
    let next: BlockId
    let found: BlockId
    let latch: BlockId
    let done: BlockId
    let hit: ValId

    init() {
        fn = t.f.Fn("loop", params: [t.f.bool, t.f.int])
        hit = fn.params[0]
        level = Slot(fn, t.f.int)
        header = fn.Block()
        next = fn.Block()
        found = fn.Block()
        latch = fn.Block()
        done = fn.Block()
        Put(fn.entry, 0)
    }

    private static func Slot(fn: OptBodyFixture, ty: ChirTypeId): ValId {
        let types = (fn.body.Types() as ChirTypeArena).getOrThrow()
        let slot = fn.Value(ArenaOptRef(types, ty))
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(ty)])
        return slot
    }

    func Int(block: BlockId, bits: UInt64): ValId {
        let value = fn.Value(t.f.int)
        fn.body.AppendExpr(block, ExprKind.CONSTANT, [ArenaOptLiteral(fn.body, t.f.int, LiteralKind.INT, bits: bits)],
            result: value)
        return value
    }

    func Put(block: BlockId, bits: UInt64): Unit { t.Store(fn, block, Int(block, bits), level) }

    func Load(block: BlockId): ValId {
        let value = fn.Value(t.f.int)
        fn.body.AppendExpr(block, ExprKind.LOAD, [level], result: value)
        return value
    }

    func Positive(block: BlockId, value: ValId): ValId {
        let result = fn.Value(t.f.bool)
        fn.body.AppendExpr(block, ExprKind.GT, [value, Int(block, 0)], result: result, payload: [0u64])
        return result
    }

    // `prepare` adds to the header before its test.
    func Close(prepare!: () -> Unit = { => }, exitOnTrue!: Bool = true): Unit {
        fn.Jump(fn.entry, header)
        prepare()
        let condition = Positive(header, Load(header))
        if (exitOnTrue) { t.Fork(fn, header, condition, done, next) }
        else { t.Fork(fn, header, condition, next, done) }
        t.Fork(fn, next, hit, found, latch)
        fn.Jump(found, header)
        fn.Jump(latch, header)
        fn.Exit(done)
    }

    func Thread(): Int64 {
        fn.Verify()
        fn.body.Unfreeze()
        let count = t.f.types.WithReadOnlyTypes({ => ArenaJumpThreading.Run(fn.body) })
        fn.Verify()
        return count
    }

    func After(block: BlockId): BlockId { ArenaTarget(fn.body, fn.body.ReadBlock(block).lastExpr, 0) }
}

@Test
class ArenaJumpThreadingTest {
    @TestCase
    func followsFalseEdgeOnTwoIndependentExits(): Unit {
        let loop = ExitLevelLoop()
        loop.Put(loop.found, 0)
        loop.Put(loop.latch, 0)
        loop.Close(exitOnTrue: false)
        @Expect(loop.Thread(), 2)
        @Expect(loop.After(loop.found), loop.done)
        @Expect(loop.After(loop.latch), loop.done)
    }

    @TestCase
    func ignoresTypedNull(): Unit {
        let loop = ExitLevelLoop()
        let fn = loop.fn
        let placeholder = fn.Value(loop.t.f.int)
        fn.body.AppendExpr(loop.found, ExprKind.CONSTANT,
            [ArenaOptLiteral(fn.body, loop.t.f.int, LiteralKind.NULL)], result: placeholder)
        loop.t.Store(fn, loop.found, placeholder, loop.level)
        loop.Close(exitOnTrue: false)
        @Expect(loop.Thread(), 0)
    }

    @TestCase
    func keepsPotentiallyOverflowingArithmeticEvenWhenUnused(): Unit {
        let loop = ExitLevelLoop()
        loop.Put(loop.found, 2)
        loop.Close(prepare: { =>
            let x = loop.Int(loop.header, 0x7fffffffffffffff)
            let y = loop.Int(loop.header, 1)
            loop.fn.body.AppendExpr(loop.header, ExprKind.ADD, [x, y], result: loop.fn.Value(loop.t.f.int),
                payload: [1u64])
        })
        @Expect(loop.Thread(), 0)
        @Expect(loop.After(loop.found), loop.header)
    }

    @TestCase
    func exitLeavesTheLoopDirectly(): Unit {
        let loop = ExitLevelLoop()
        loop.Put(loop.found, 2)
        loop.Put(loop.latch, 0)
        loop.Close()
        @Expect(loop.Thread() > 0, true)
        @Expect(loop.After(loop.found), loop.done)
        // Skipping the header on the way round would give the loop a second one.
        @Expect(loop.After(loop.latch), loop.header)
        @Expect(loop.After(loop.fn.entry), loop.header)
    }

    @TestCase
    func replaysStoresOfSkippedBlocks(): Unit {
        let loop = ExitLevelLoop()
        loop.Put(loop.found, 2)
        loop.Put(loop.latch, 0)
        // The exit block reads the level that the header overwrites on the way.
        let after = loop.fn.Block()
        loop.Close()
        let seven = loop.Int(after, 7)
        loop.t.Store(loop.fn, after, seven, loop.level)
        loop.fn.Jump(after, loop.header)
        let fn = loop.fn
        fn.body.ReplaceSuccessor(fn.body.ReadBlock(loop.found).lastExpr, 0, after)
        @Expect(loop.Thread() > 0, true)
        @Expect(loop.After(loop.found), loop.done)
        let store = fn.body.ReadLink(fn.body.ReadBlock(loop.found).lastExpr).prev
        @Expect(ArenaKind(fn.body, store), ExprKind.STORE)
        @Expect(ArenaConstOf(fn.body, fn.body.Operand(store, 0)).getOrThrow().bits, 7u64)
    }

    @TestCase
    func keepsExitOfAnUnknownLevel(): Unit {
        let loop = ExitLevelLoop()
        loop.Put(loop.found, 2)
        loop.t.Store(loop.fn, loop.found, loop.fn.params[1], loop.level)
        loop.Close()
        @Expect(loop.Thread(), 0)
        @Expect(loop.After(loop.found), loop.header)
    }

    @TestCase
    func keepsPathWithAnEffect(): Unit {
        let loop = ExitLevelLoop()
        let callee = loop.t.f.Decl("effect", [], loop.t.f.unit)
        loop.Put(loop.found, 2)
        loop.Close(prepare: { =>
            loop.fn.Apply(loop.header, callee, result: loop.fn.Value(loop.t.f.unit))
        })
        @Expect(loop.Thread(), 0)
        @Expect(loop.After(loop.found), loop.header)
    }

    @TestCase
    func keepsAnEscapingSlot(): Unit {
        let loop = ExitLevelLoop()
        let callee = loop.t.f.Decl("escape", [loop.fn.body.ReadValue(loop.level).typeId], loop.t.f.unit)
        loop.fn.Apply(loop.fn.entry, callee, args: [loop.level], result: loop.fn.Value(loop.t.f.unit))
        loop.Put(loop.found, 2)
        loop.Close()
        @Expect(loop.Thread(), 0)
        @Expect(loop.After(loop.found), loop.header)
    }

    @TestCase
    func keepsPathThatDefinesALaterOperand(): Unit {
        let loop = ExitLevelLoop()
        loop.Put(loop.found, 2)
        let seen = loop.Load(loop.header)
        loop.Close()
        // `done` reads a value of the header, which must keep dominating it.
        let fn = loop.fn
        let exit = fn.body.ReadBlock(loop.done).lastExpr
        fn.body.InsertBefore(exit, ExprKind.STORE, [seen, loop.level])
        @Expect(loop.Thread(), 0)
        @Expect(loop.After(loop.found), loop.header)
    }
}
