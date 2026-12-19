package cjcj::codegen

import cjcj::chir.ChirTypeId
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ExtensionPredicateArityTest {
    @TestCase
    func repeatedGenericTypeArgsNeedWhereCondition(): Unit {
        let distinct = ArrayList<ChirTypeId>()
        distinct.add(ChirTypeId(3u32))
        distinct.add(ChirTypeId(4u32))
        @Expect(HasRepeatedTypeArgIds(distinct), false)
        let repeated = ArrayList<ChirTypeId>()
        repeated.add(ChirTypeId(3u32))
        repeated.add(ChirTypeId(3u32))
        @Expect(HasRepeatedTypeArgIds(repeated), true)
        @Expect(HasRepeatedTypeArgIds(ArrayList<ChirTypeId>()), false)
    }

    @TestCase
    func functionTypeArgsMapToRuntimeSignatureSlots(): Unit {
        // CHIR stores (P0, P1) -> R as [P0, P1, R]; the runtime TypeInfo stores [R, P0, P1].
        @Expect(GetRuntimeFuncTypeArgIndex(0, 3), 1)
        @Expect(GetRuntimeFuncTypeArgIndex(1, 3), 2)
        @Expect(GetRuntimeFuncTypeArgIndex(2, 3), 0)
        // () -> R has only the return slot.
        @Expect(GetRuntimeFuncTypeArgIndex(0, 1), 0)
    }
}
