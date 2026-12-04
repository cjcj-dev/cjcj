package cjcj::chir

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{CreateRefExpr, SrcIdentifier, TokenKind, VarDecl}

@Test
public class ArenaA2CInitSlotsTest {
    private func RunSlots(jobs: Int64): (Array<Option<Int64>>, Array<Option<Exception>>) {
        let count = 257
        let inputs = Array<Option<Int64>>(count, { i => if (i % 5 == 3) { Option<Int64>.None } else { Some(i) } })
        let outputs = Array<Option<Int64>>(count, repeat: None)
        let errors = Array<Option<Exception>>(count, repeat: None)
        ArenaRunPreparedSlots<Int64, Int64>(inputs, outputs, errors, jobs, { v: Int64 =>
            if (v % 7 == 6) { throw IllegalStateException("slot ${v}") }
            if (v % 11 == 10) { Option<Int64>.None } else { Some(v * v) }
        })
        return (outputs, errors)
    }

    @TestCase
    public func preparedSlotsMatchSerialForFourJobs(): Unit {
        let (out1, err1) = RunSlots(1)
        let (out4, err4) = RunSlots(4)
        @Expect(out4.size, out1.size)
        for (i in 0..out1.size) {
            @Expect(out4[i] ?? -1, out1[i] ?? -1)
            @Expect(err4[i].isSome(), err1[i].isSome())
            if (let Some(e) <- err1[i]) { @Expect(err4[i].getOrThrow().message, e.message) }
        }
        // Positive controls: a direct result, a skipped None input, a captured failure, a declined slot.
        @Expect(out1[2] ?? -1, 4)
        @Expect(out1[3].isNone() && err1[3].isNone(), true)
        @Expect(out1[6].isNone() && err1[6].isSome(), true)
        @Expect(out1[10].isNone() && err1[10].isNone(), true)
    }

    private func AddInitializer(f: ArenaASTFixture, index: Int64): VarDecl {
        let global = VarDecl()
        global.identifier = SrcIdentifier("init_slot_${index}")
        global.begin = f.file.begin
        global.end = f.file.end
        global.isVar = true
        global.toBeCompiled = true
        global.SetTy(f.intTy)
        global.initializer = f.Binary(TokenKind.ADD, f.Integer(index * 10), f.Integer(index + 1))
        f.Publish(global, "_CN13arena_payload11init_slot_${index}E")
        return global
    }

    private func MakeFixture(): ArenaASTFixture {
        let f = ArenaASTFixture()
        let first = AddInitializer(f, 0)
        for (i in 1..6) { let _ = AddInitializer(f, i) }
        f.Add("read_init_slot", [CreateRefExpr(first)], f.intTy)
        return f
    }

    @TestCase
    public func globalInitializersMatchSerialForFourWorkers(): Unit {
        let (res1, _, _) = MakeFixture().Build(workers: 1)
        let (res4, _, _) = MakeFixture().Build(workers: 4)
        // Six direct initializer bodies plus read_init_slot must go through the slot path.
        @Assert(res1.directTranslatedCount >= 6)
        @Expect(res4.directTranslatedCount, res1.directTranslatedCount)
        @Expect(res4.fallbackTranslatedCount, res1.fallbackTranslatedCount)
        @Expect(res4.arena.globals.size, res1.arena.globals.size)
        @Expect(res4.arena.globalUses.size, res1.arena.globalUses.size)
        @Expect(res4.arena.funcUses.size, res1.arena.funcUses.size)
        let init1 = res1.arena.GetBody(res1.arena.initFunc).getOrThrow()
        let init4 = res4.arena.GetBody(res4.arena.initFunc).getOrThrow()
        let shape1: ArrayList<ArrayList<Int64>> = ArenaASTShape(init1)
        let shape4: ArrayList<ArrayList<Int64>> = ArenaASTShape(init4)
        @Expect(shape4, shape1)
    }
}
