package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*

@Test
public class MangleTypeTest {
    @TestCase
    public func builtinTypes(): Unit {
        let types = ChirTypeArena()
        @Expect(ArenaMangleType(types, types.GetInt8Ty()), "a")
        @Expect(ArenaMangleType(types, types.GetInt16Ty()), "s")
        @Expect(ArenaMangleType(types, types.GetInt32Ty()), "i")
        @Expect(ArenaMangleType(types, types.GetInt64Ty()), "l")
        @Expect(ArenaMangleType(types, types.GetUInt8Ty()), "h")
        @Expect(ArenaMangleType(types, types.GetFloat64Ty()), "d")
        @Expect(ArenaMangleType(types, types.GetBoolTy()), "b")
        @Expect(ArenaMangleType(types, types.GetUnitTy()), "u")
        @Expect(ArenaMangleType(types, types.GetCStringTy()), "k")
    }

    @TestCase
    public func funcTypes(): Unit {
        let types = ChirTypeArena()
        let intTy = types.GetInt64Ty()
        let funcTy = types.GetFuncTy([intTy, intTy], intTy)
        @Expect(ArenaMangleType(types, funcTy), "F0lllE")
    }

    @TestCase
    public func tupleAndRefTypes(): Unit {
        let types = ChirTypeArena()
        let tupleTy = types.GetTupleTy([types.GetInt8Ty(), types.GetInt16Ty(), types.GetInt32Ty()])
        @Expect(ArenaMangleType(types, tupleTy), "T2_asiE")

        let refTy = types.GetRefTy(types.GetInt8Ty())
        @Expect(ArenaMangleType(types, refTy), "a")
    }
}
