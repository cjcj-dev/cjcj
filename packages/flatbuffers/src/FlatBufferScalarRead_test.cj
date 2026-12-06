package cjcj::flatbuffers

import std.unittest.*
import std.unittest.testmacro.*

@Test
class FlatBufferScalarReadTest {
    @TestCase
    func readsLittleEndianScalarsWithinAnArraySlice(): Unit {
        let backing: Array<UInt8> = [0xaa, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xbb]
        let data = backing[1..10]
        @Expect(ReadScalar(data, 0, 0u16), 0x2211u16)
        @Expect(ReadScalar<UInt16>(data, 7), 0x9988u16)
        @Expect(ReadScalar(data, 0, 0u32), 0x44332211u32)
        @Expect(ReadScalar<UInt32>(data, 5), 0x99887766u32)
        @Expect(ReadScalar(data, 0, 0u64), 0x8877665544332211u64)
        @Expect(ReadScalar(data, 1, 0u64), 0x9988776655443322u64)
        @Expect(ReadScalar<UInt64>(data, 1), 0x9988776655443322u64)
        @Expect(ReadScalar(data, 5, 0i32), -0x6677889ai32)
        @Expect(ReadScalar<Int64>(data, 1), -0x66778899aabbccde)
    }

    @TestCase
    func throwsWhenTheScalarDoesNotFit(): Unit {
        let backing: Array<UInt8> = [0xaa, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xbb]
        let data = backing[1..10]
        @ExpectThrows[IndexOutOfBoundsException](ReadScalar(data, 8, 0u16))
        @ExpectThrows[IndexOutOfBoundsException](ReadScalar<UInt32>(data, 6))
        @ExpectThrows[IndexOutOfBoundsException](ReadScalar(data, 2, 0u64))
        @ExpectThrows[IndexOutOfBoundsException](ReadScalar(data, -1, 0u16))
        @ExpectThrows[IndexOutOfBoundsException](ReadScalar(data, -1, 0u32))
        @ExpectThrows[IndexOutOfBoundsException](ReadScalar<UInt64>(data, -1))
        @ExpectThrows[IndexOutOfBoundsException](ReadScalar(data, Int64.Max, 0u64))
        @ExpectThrows[IndexOutOfBoundsException](ReadScalar(Array<UInt8>(), 0, 0u16))
    }
}
