package cjcj::modules

import std.unittest.*
import std.unittest.testmacro.*

@Test
class CjoFlatBufferTest {
    @TestCase
    func forwardVtableInMutableSlice(): Unit {
        let bytes: Array<UInt8> = [0, 0xf8, 0xff, 0xff, 0xff, 42, 0, 0, 0, 6, 0, 8, 0, 4, 0]
        let reader = CjoFlatBuffer(bytes[1..])
        @Expect(reader.U8Field(0, 4, 7u8), 42u8)
        @Expect(reader.U8Field(0, 6, 7u8), 7u8)
        bytes[13] = 0
        @Expect(reader.U8Field(0, 4, 7u8), 7u8)
        @Expect(CjoFlatBuffer(bytes[1..12]).TableField(0, 4), -1)
    }

    @TestCase
    func readsLittleEndianScalarsWithinAnArraySlice(): Unit {
        let backing: Array<UInt8> = [0xaa, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xbb]
        let reader = CjoFlatBuffer(backing[1..10])
        @Expect(reader.U16At(0), 0x2211u16)
        @Expect(reader.U16At(7), 0x9988u16)
        @Expect(reader.U32At(0), 0x44332211u32)
        @Expect(reader.U32At(5), 0x99887766u32)
        @Expect(reader.U64At(0), 0x8877665544332211u64)
        @Expect(reader.U64At(1), 0x9988776655443322u64)
        @Expect(reader.I32At(5), -0x6677889a)
    }

    @TestCase
    func returnsZeroWhenTheScalarDoesNotFit(): Unit {
        let backing: Array<UInt8> = [0xaa, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xbb]
        let reader = CjoFlatBuffer(backing[1..10])
        @Expect(reader.U16At(8), 0u16)
        @Expect(reader.U32At(6), 0u32)
        @Expect(reader.U64At(2), 0u64)
        @Expect(reader.U16At(-1), 0u16)
        @Expect(reader.U32At(-1), 0u32)
        @Expect(reader.U64At(-1), 0u64)
        @Expect(reader.U64At(Int64.Max), 0u64)
        @Expect(CjoFlatBuffer(Array<UInt8>()).U16At(0), 0u16)
    }

    @TestCase
    func readsOwnedUtf8AndHandlesEmptyOrTruncatedStrings(): Unit {
        let bytes: Array<UInt8> = [0xff, 6, 0, 0, 0, 0xe4, 0xbb, 0x93, 0, 0xc3, 0xa9]
        let reader = CjoFlatBuffer(bytes)
        let text = reader.StringAt(1)
        @Expect(text, "仓\u{0}é")
        @Expect(CjoFlatBuffer(bytes[0..10]).StringAt(1), "")
        @Expect(reader.StringAt(bytes.size - 3), "")
        @Expect(reader.StringAt(-1), "")
        @Expect(reader.StringAt(Int64.Max), "")
        @Expect(CjoFlatBuffer([0u8, 0u8, 0u8, 0u8]).StringAt(0), "")
        bytes[8] = b'x'
        @Expect(text, "仓\u{0}é")
    }

    @TestCase
    func rejectsMalformedUtf8(): Unit {
        let reader = CjoFlatBuffer([1u8, 0u8, 0u8, 0u8, 0xc3u8])
        let _ = @ExpectThrows[IllegalArgumentException](reader.StringAt(0))
    }
}
