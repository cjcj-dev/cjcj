package cjcj::flatbuffers

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class CopyProbe <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    public func text(): String { return FlatBufferString(data, GetPointer(4u16).getOrThrow()).str() }
    public func textPos(): Int64 { return GetPointer(4u16).getOrThrow() }
    public func block(): Int64 { return GetStruct(6u16).getOrThrow() }
    public func raw(): Vector<UInt8> { return Vector<UInt8>(data, GetPointer(8u16).getOrThrow()) }
    public func structs(): Vector<UInt8> { return Vector<UInt8>(data, GetPointer(10u16).getOrThrow()) }
}

private func SequenceBytes(count: Int64, seed: Int64): ArrayList<UInt8> {
    let bytes = ArrayList<UInt8>()
    for (i in 0..count) {
        bytes.add(UInt8((i + seed) % 251))
    }
    return bytes
}

// Builds one table exercising every copy-free path: CreateString (pushString),
// AddStruct (pushList), CreateVectorU8 (pushList) and CreateVectorOfStructs (writeListAt).
private func BuildProbe(text: String, rawCount: Int64): Array<UInt8> {
    let builder = FlatBufferBuilder()
    let textOffset = builder.CreateString(text)
    let rawOffset = builder.CreateVectorU8(SequenceBytes(rawCount, 3))
    let elements = ArrayList<ArrayList<UInt8>>()
    elements.add(SequenceBytes(4, 10))
    elements.add(SequenceBytes(4, 20))
    elements.add(SequenceBytes(4, 30))
    let structsOffset = builder.CreateVectorOfStructs(elements, elementSize: 4, alignment: 4)
    builder.StartTable(4)
    builder.AddOffset(3, structsOffset)
    builder.AddOffset(2, rawOffset)
    builder.AddStruct(1, SequenceBytes(8, 1), 4)
    builder.AddOffset(0, textOffset)
    let root = builder.EndTable()
    builder.Finish(root)
    let data = builder.GetBufferArray()
    builder.close()
    return data
}

private func ProbeOf(data: Array<UInt8>): CopyProbe {
    return CopyProbe(data, Int64(ReadScalar(data, 0, 0u32)))
}

@Test
class FlatBufferBuilderCopyTest {
    @TestCase
    func vectorCopiesOnlyLiveBytesAfterListShrinks(): Unit {
        let bytes = ArrayList<UInt8>(64)
        bytes.add(all: [1u8, 2u8, 3u8, 99u8])
        bytes.remove(at: 3)
        let builder = FlatBufferBuilder()
        builder.Finish(builder.CreateVectorU8(bytes))
        let data = builder.GetBufferArray()
        let expected: Array<UInt8> = [4, 0, 0, 0, 3, 0, 0, 0, 1, 2, 3, 0]
        @Expect(data == expected)
    }

    @TestCase
    func createStringRoundTripsEmptyAsciiAndMultiByte(): Unit {
        for (text in ["", "ab", "\u{4F60}\u{597D}-\u{1F600}"]) {
            let data = BuildProbe(text, 3)
            let probe = ProbeOf(data)
            @Expect(probe.text(), text)
            // FlatBuffers strings carry a trailing NUL after the UTF-8 payload.
            @Expect(data[probe.textPos() + 4 + text.size], 0u8)
            @Expect(Int64(ReadScalar(data, probe.textPos(), 0u32)), text.size)
        }
    }

    @TestCase
    func addStructAndVectorsKeepByteOrder(): Unit {
        let data = BuildProbe("x", 5)
        let probe = ProbeOf(data)
        let block = probe.block()
        for (i in 0..8) {
            @Expect(data[block + i], UInt8(i + 1))
        }
        let raw = probe.raw()
        @Expect(raw.size(), 5u32)
        for (i in 0..5) {
            @Expect(raw.GetUInt8(UInt32(i)), UInt8(i + 3))
        }
        // Struct elements are laid out in insertion order; the vector header counts elements.
        let structs = probe.structs()
        @Expect(structs.size(), 3u32)
        let base = structs.Data()
        for (element in 0..3) {
            for (i in 0..4) {
                @Expect(data[base + element * 4 + i], UInt8(i + (element + 1) * 10))
            }
        }
    }

    @TestCase
    func copiesSurviveBufferGrowthPastInitialReservation(): Unit {
        let builder = StringBuilder()
        for (i in 0..1500) {
            builder.append(if (i % 7 == 0) { "\u{00E9}" } else { "z" })
        }
        let text = builder.toString()
        let data = BuildProbe(text, 3000)
        let probe = ProbeOf(data)
        @Expect(probe.text(), text)
        let raw = probe.raw()
        @Expect(raw.size(), 3000u32)
        for (i in 0..3000) {
            @Expect(raw.GetUInt8(UInt32(i)), UInt8((i + 3) % 251))
        }
        for (i in 0..8) {
            @Expect(data[probe.block() + i], UInt8(i + 1))
        }
    }

    @TestCase
    func sharedStringDedupStillReturnsFirstOffset(): Unit {
        let builder = FlatBufferBuilder()
        let first = builder.CreateSharedString("dup")
        let second = builder.CreateSharedString("dup")
        @Expect(first, second)
        let other = builder.CreateSharedString("other")
        @Expect(other != first, true)
        builder.close()
    }
}
