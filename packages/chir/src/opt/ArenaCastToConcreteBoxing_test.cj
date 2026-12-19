package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaCastToConcreteBoxingTest {
    @TestCase
    func instantiatedValueToReferenceNeedsBoxing(): Unit {
        let types = ChirTypeArena()
        let t = types.InternGenericType("T", "T")
        let structDef = types.ReserveDefinition(DefSlot())
        let classDef = types.ReserveDefinition(DefSlot())
        let st = types.GetStructTy(structDef, [t])
        let classRef = types.GetRefTy(types.GetClassTy(classDef, []))
        let boxRef = types.GetRefTy(types.GetBoxTy(st))
        // S<T> is already a value type even while T is generic: converting it to a class or Box
        // reference must box it instead of retaining CastToConcrete.
        @Expect(ArenaCastToConcreteNeedsBoxing(types, st, classRef), true)
        @Expect(ArenaCastToConcreteNeedsBoxing(types, st, boxRef), true)
        // The instantiated cast is rewritten to a Box in both cases.
        @Expect(ArenaCastKind(types, st, classRef)[0] == ExprKind.BOX, true)
        @Expect(ArenaCastKind(types, st, boxRef)[0] == ExprKind.BOX, true)
        // A bare generic source is not a value type, and a value target needs no box.
        @Expect(ArenaCastToConcreteNeedsBoxing(types, t, classRef), false)
        @Expect(ArenaCastToConcreteNeedsBoxing(types, st, types.GetStructTy(structDef, [types.GetBoolTy()])), false)
        @Expect(ArenaCastToConcreteNeedsBoxing(types, st, ARENA_INVALID_ID), false)
    }

    @TestCase
    func nonLocalTargetsDoNotReserveARegion(): Unit {
        let types = ChirTypeArena()
        let t = types.InternGenericType("T", "T")
        let structDef = types.ReserveDefinition(DefSlot())
        let classDef = types.ReserveDefinition(DefSlot())
        let st = types.GetStructTy(structDef, [t])
        let classRef = types.GetRefTy(types.GetClassTy(classDef, []))
        // Without a local modal target the conversion always boxes on the heap.
        @Expect(ArenaCastMayBoxInLocalRegion(types, st, classRef), false)
        @Expect(ArenaCastMayBoxInLocalRegion(types, st, types.GetClassTy(classDef, [])), false)
        @Expect(ArenaCastMayBoxInLocalRegion(types, types.GetBoolTy(), types.GetBoolTy()), false)
    }
}
