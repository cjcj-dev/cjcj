package cjcj::utils

import std.unittest.*
import std.unittest.testmacro.*

@Test
class FloatAndSipHashTest {
    @TestCase
    func out64UsesShortestSpellingAndOptionalDelimiters(): Unit {
        @Expect(Out64().toString(), "")
        @Expect(Out64(v: 62u64).toString(), "&+&")
        @Expect(Out64(v: 63u64, start: false).toString(), "-&")
        @Expect(Out64(v: 64u64, finish: false).toString(), "&10")
        @Expect(Out64(v: UInt64.Max).toString(), "&f----------&")
        @Expect(Out64(v: 64u64, start: false, finish: false).append(10u64).toString(), "1a")
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:711 TEST(UtilsTest, Float32ToFloat16)
    @TestCase
    func float32ToFloat16(): Unit {
        @Expect(FloatFormat.Float32ToFloat16(6.5536e4), 0b0111110000000000u16)
        @Expect(FloatFormat.Float32ToFloat16(6.5504e4), 0b0111101111111111u16)
        @Expect(FloatFormat.Float32ToFloat16(0.15625), 0b0011000100000000u16)
        @Expect(FloatFormat.Float32ToFloat16(6.104e-5), 0b0000010000000000u16)
        @Expect(FloatFormat.Float32ToFloat16(6.102e-5), 0b0000010000000000u16)
        @Expect(FloatFormat.Float32ToFloat16(5.9605e-8), 0b0000000000000001u16)
        @Expect(FloatFormat.Float32ToFloat16(5.9604e-8), 0b0000000000000001u16)
    }

    @TestCase
    func float16RoundsToNearestEven(): Unit {
        @Expect(FloatFormat.Float32ToFloat16(65520.0), 0x7c00u16)
        @Expect(FloatFormat.Float32ToFloat16(-65520.0), 0xfc00u16)
        @Expect(FloatFormat.Float32ToFloat16(1.0009), 0x3c01u16)
        @Expect(FloatFormat.Float32ToFloat16(1.00048828125), 0x3c00u16)
        @Expect(FloatFormat.Float32ToFloat16(1.00146484375), 0x3c02u16)
        @Expect(FloatFormat.Float32ToFloat16(0.00000004), 1u16)
        // Halfway between zero and the first subnormal, and between the first two subnormals.
        @Expect(FloatFormat.Float32ToFloat16(0.0000000298023223876953125), 0u16)
        @Expect(FloatFormat.Float32ToFloat16(0.0000000894069671630859375), 2u16)
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:842 TEST(UtilsTest, SipHash)
    @TestCase
    func sipHash(): Unit {
        @Expect(SipHash.GetHashValue("123abc"), 0x4F03C64A98DDE71Eu64)
        @Expect(SipHash.GetHashValue(12u8), 0x0D854D2BDE319255u64)
        @Expect(SipHash.GetHashValue(Int8(-23)), 0xAEC08D713104780Du64)
        @Expect(SipHash.GetHashValue(120u16), 0xBF50EFAA5E3EC47Fu64)
        @Expect(SipHash.GetHashValue(Int16(-230)), 0xF59AAFE3408C3246u64)
        @Expect(SipHash.GetHashValue(4500u32), 0xDE95412C896457D8u64)
        @Expect(SipHash.GetHashValue(Int32(-5600)), 0x92071CC5CB5A1C0Bu64)
        @Expect(SipHash.GetHashValue(7800000u64), 0xDA9374B66FE40DAFu64)
        @Expect(SipHash.GetHashValue(Int64(-89456113)), 0x456D9FCA9BDD4D37u64)
        @Expect(SipHash.GetHashValue(Float64(-89456113.123789)), 0xB72124ADB2EABF59u64)
        @Expect(SipHash.GetHashValue(Float32(789456.222666)), 0xC413B71DA4335E1Bu64)
        // PORT-DEFERRED: std::bitset overloads at cangjie_compiler/include/cangjie/Utils/SipHash.h:18 have no selfhost SipHash equivalent.
        @Expect(SipHash.GetHashValue(Float64(-89456113.123789)), 0xB72124ADB2EABF59u64)
        @Expect(SipHash.GetHashValue("123abc"), 0x4F03C64A98DDE71Eu64)
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:882 TEST(UtilsTest, SipHash2)
    @TestCase
    func sipHash2(): Unit {
        let pairs: Array<(String, String)> = [
            ("define_40020", "Vefine_40020"), ("define_macro", "Define_macro"),
            ("Define_30031", "define_30031"), ("define_20033", "lefine_20033"),
            ("define_20056a", "tefine_20056a"), ("define_4002", "Vefine_4002"),
            ("define_macr", "Define_macr"), ("Define_3003", "define_3003"),
            ("define_2003", "lefine_2003"), ("define20056a", "tefine20056a"),
            ("define_400", "Vefine_400"), ("define_mac", "Define_mac"),
            ("Define_300", "define_300"), ("define_200", "lefine_200"),
            ("define_200", "tefine_200"), ("define_40", "Vefine_40"),
            ("define_ma", "Define_ma"), ("Define_30", "define_30"),
            ("define_20", "lefine_20"), ("define_20", "tefine_20"),
            ("define_20", "degine_20"), ("define_20", "dEfine_20"),
            ("define_20", "definE_20"), ("define_20", "define_21"),
            ("define_20", "define'20"), ("abcdefghi", "dbcdefghi"),
            ("pleasecom", "jleasecom"), ("tutututut", "dutututut"),
            ("dontcome!", "Vontcome!"), ("deception", "teception"),
            ("1abcdefghi", "1dbcdefghi"), ("dpleasecom", "djleasecom"),
            ("ktutututut", "kdutututut"), ("kdontcome!", "kVontcome!"),
            ("kdeception", "kteception"), ("define_4", "Vefine_4"),
            ("define_m", "Define_m"), ("Define_3", "define_3"),
            ("define_2", "lefine_2"), ("define_2", "tefine_2"),
            ("a", "d"), ("t", "d"), ("D", "d"),
            ("amamamam", "dmamamam"), ("amamamam", "amdmamam"),
            ("amamamam", "amamdmam"), ("amamamam", "amamamdm"),
            ("amamamama", "amamamamd"), ("bambambomba", "nambambomba"),
            ("bambambombak", "nambambombak"), ("bambambombalm", "nambambombalm"),
            ("bambambombaese", "nambambombaese"), ("bambambombadodo", "nambambombadodo")
        ]
        for ((left, right) in pairs) {
            @Expect(SipHash.GetHashValue(left) != SipHash.GetHashValue(right), true)
        }
    }

    @OverflowWrapping
    private static func refSipRound(v0: Box<UInt64>, v1: Box<UInt64>, v2: Box<UInt64>, v3: Box<UInt64>): Unit {
        v0.value += v1.value
        v1.value = (v1.value << 13u64) | (v1.value >> 51u64)
        v1.value ^= v0.value
        v0.value = (v0.value << 32u64) | (v0.value >> 32u64)
        v2.value += v3.value
        v3.value = (v3.value << 16u64) | (v3.value >> 48u64)
        v3.value ^= v2.value
        v0.value += v3.value
        v3.value = (v3.value << 21u64) | (v3.value >> 43u64)
        v3.value ^= v0.value
        v2.value += v1.value
        v1.value = (v1.value << 17u64) | (v1.value >> 47u64)
        v1.value ^= v2.value
        v2.value = (v2.value << 32u64) | (v2.value >> 32u64)
    }

    private static func refSipHashBytes(bytes: Array<UInt8>): UInt64 {
        let v0 = Box<UInt64>(0xdeadbeefu64 ^ 0x736f6d6570736575u64)
        let v1 = Box<UInt64>(0x12345678u64 ^ 0x646f72616e646f6du64)
        let v2 = Box<UInt64>(0xdeadbeefu64 ^ 0x6c7967656e657261u64)
        let v3 = Box<UInt64>(0x12345678u64 ^ 0x7465646279746573u64)
        var i: Int64 = 0
        while (i + 8 <= bytes.size) {
            var m = 0u64
            for (b in 0..8) {
                m |= UInt64(bytes[i + b]) << UInt64(b * 8)
            }
            v3.value ^= m
            refSipRound(v0, v1, v2, v3)
            refSipRound(v0, v1, v2, v3)
            v0.value ^= m
            i += 8
        }
        if (i < bytes.size) {
            var tail = 0u64
            var shift: UInt64 = 0u64
            while (i < bytes.size) {
                tail |= UInt64(bytes[i]) << shift
                shift += 8u64
                i++
            }
            v3.value ^= tail
            refSipRound(v0, v1, v2, v3)
            refSipRound(v0, v1, v2, v3)
            v0.value ^= tail
        }
        v2.value ^= 0xffu64
        refSipRound(v0, v1, v2, v3)
        refSipRound(v0, v1, v2, v3)
        refSipRound(v0, v1, v2, v3)
        refSipRound(v0, v1, v2, v3)
        return v0.value ^ v1.value ^ v2.value ^ v3.value
    }

    @OverflowWrapping
    private static func leBytes(value: UInt64, width: Int64): Array<UInt8> {
        return Array<UInt8>(width, { idx: Int64 => UInt8((value >> UInt64(idx * 8)) & 0xffu64) })
    }

    @OverflowWrapping
    @TestCase
    func sipHashBitParityEdgeLengthsAndPrimitives(): Unit {
        // Exact bit-parity for every byte length 0..64 across Array<UInt8>, String, and CString.
        for (len in 0..=64) {
            let arr = Array<UInt8>(len, { idx: Int64 => UInt8(65 + (idx * 7 + len) % 26) })
            let expected = refSipHashBytes(arr)
            @Expect(SipHash.GetHashValue(arr), expected)
            let str = String.fromUtf8(arr)
            @Expect(SipHash.GetHashValue(str), expected)
            try (cstr = unsafe { LibC.mallocCString(str) }.asResource()) {
                @Expect(SipHash.GetHashValue(cstr.value), expected)
            }
        }
        // UTF-8 multi-byte strings spanning block boundaries.
        let utf8Samples: Array<String> = ["", "a", "仓颉", "仓颉编译器-SipHash-2-4-🚀", "01234567", "012345678"]
        for (sample in utf8Samples) {
            let raw = sample.toArray()
            @Expect(SipHash.GetHashValue(sample), refSipHashBytes(raw))
        }
        // Primitive overloads: Bool, signed/unsigned ints, native ints, floats.
        @Expect(SipHash.GetHashValue(false), refSipHashBytes([0u8]))
        @Expect(SipHash.GetHashValue(true), refSipHashBytes([1u8]))
        for (v in [0u8, 1u8, 127u8, 255u8]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes([v]))
        }
        for (v in [Int8(-128), Int8(-23), Int8(-1), Int8(0), Int8(127)]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes([UInt8(v)]))
        }
        for (v in [0u16, 120u16, 0x1234u16, 0xffffu16]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(UInt64(v), 2)))
        }
        for (v in [Int16(-32768), Int16(-230), Int16(-1), Int16(0), Int16(32767)]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(UInt64(UInt16(v)), 2)))
        }
        for (v in [0u32, 4500u32, 0x89abcdefu32, 0xffffffffu32]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(UInt64(v), 4)))
        }
        for (v in [Int32(-2147483648), Int32(-5600), Int32(-1), Int32(0), Int32(2147483647)]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(UInt64(UInt32(v)), 4)))
        }
        for (v in [0u64, 7800000u64, 0x0123456789abcdefu64, 0xffffffffffffffffu64]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(v, 8)))
        }
        for (v in [Int64.Min, Int64(-89456113), Int64(-1), Int64(0), Int64.Max]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(UInt64(v), 8)))
        }
        let nativeWidth = Int64(sizeOf<UIntNative>())
        for (v in [UIntNative(0), UIntNative(42), UIntNative(0x12345678)]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(UInt64(v), nativeWidth)))
        }
        for (v in [IntNative(-1), IntNative(0), IntNative(123456)]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(UInt64(UIntNative(v)), nativeWidth)))
        }
        for (v in [Float32(-0.0), Float32(0.0), Float32(789456.222666), Float32(-1.5), Float32.Inf]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(UInt64(v.toBits()), 4)))
        }
        for (v in [Float64(-0.0), Float64(0.0), Float64(-89456113.123789), Float64(1.25), Float64.Inf]) {
            @Expect(SipHash.GetHashValue(v), refSipHashBytes(leBytes(v.toBits(), 8)))
        }
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:949 TEST(UtilsTest, IsUnderFlowFloat)
    @TestCase
    func isUnderFlowFloat(): Unit {
        let underUse = { value: String => FloatFormat.IsUnderFlowFloat(value.replace("_", "")) }
        @Expect(underUse("1_e10000000000000000000000000000000"), false)
        @Expect(underUse("1e10000000000000000000000000000000"), false)
        @Expect(underUse("-1_e10000000000000000000000000000000"), false)
        @Expect(underUse("-1E10000"), false)
        @Expect(underUse("1E10000"), false)
        @Expect(underUse("-1E-10000"), true)
        @Expect(underUse("1E-10000"), true)
        @Expect(underUse("0_." +
            "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
            "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
            "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
            "0000000000000000000000000000000000000000000001"), true)
        @Expect(underUse("." +
            "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
            "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
            "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
            "0000000000000000000000000000000000000000000001"), true)
        @Expect(underUse(".123e-10000"), true)
        @Expect(underUse("0x1p-100000000000000000000000000000000000000000"), true)
        @Expect(underUse("1.0"), false)
    }
}
