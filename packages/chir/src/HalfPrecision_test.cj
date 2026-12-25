package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*

@Test
class HalfPrecisionTest {
    // Expected values are IEEE 754 binary16 results: 11 significant bits, ties to even.
    @TestCase
    func float16CutOffRoundsToHalf(): Unit {
        for ((value, expected) in [(1.0, 1.0), (2048.0, 2048.0), (2049.0, 2048.0), (2051.0, 2052.0),
            (-2049.0, -2048.0), (0.1, 0.0999755859375), (65519.0, 65504.0), (65520.0, 1.0 / 0.0),
            (-70000.0, -1.0 / 0.0), (0.000000059604644775390625, 0.000000059604644775390625),
            (0.0000000298023223876953125, 0.0), (0.0, 0.0)]) {
            @Expect(CutOffHighBits(value, TypeKind.TYPE_FLOAT16) == expected, true)
        }
        @Expect(CutOffHighBits(-0.0, TypeKind.TYPE_FLOAT16).toBits(), 0x8000_0000_0000_0000u64)
        let nan = CutOffHighBits(0.0 / 0.0, TypeKind.TYPE_FLOAT16)
        @Expect(nan == nan, false)
    }
}
