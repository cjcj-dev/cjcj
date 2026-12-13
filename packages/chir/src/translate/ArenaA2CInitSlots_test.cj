package cjcj::chir.translate

import cjcj::chir.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{CreateRefExpr, SrcIdentifier, TokenKind, VarDecl}

@Test
public class ArenaA2CInitSlotsTest {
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
        // Six globals, the file init, both package and imports inits, and read_init_slot.
        @Expect(res1.directTranslatedCount, 12)
        @Expect(res1.fallbackTranslatedCount, 0)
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
