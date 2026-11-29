package cjcj::flatbuffers

import std.collection.ArrayList
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*

private class Payload <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    public func value(): Int64 { return GetField(4u16, 0) }
}

private class Item <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    public func name(): String { return FlatBufferString(data, GetPointer(4u16).getOrThrow()).str() }
    public func values(): Vector<UInt32> { return Vector<UInt32>(data, GetPointer(6u16).getOrThrow()) }
    public func payload_type(): UInt8 { return GetField(8u16, 0u8) }
    public func payload(): Payload { return Payload(data, GetPointer(10u16).getOrThrow()) }
}

private class Root <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    public func title(): String { return FlatBufferString(data, GetPointer(4u16).getOrThrow()).str() }
    public func items(): Vector<Offset<Item>> { return Vector<Offset<Item>>(data, GetPointer(6u16).getOrThrow()) }
}

@Test
class FlatBufferBuilderTest {
    @TestCase
    func typedVectorUsesEachOffsetSlotAsItsBase(): Unit {
        let bytes: Array<UInt8> = [2u8, 0u8, 0u8, 0u8, 20u8, 0u8, 0u8, 0u8, 32u8, 0u8, 0u8, 0u8]
        let offsets = Vector<Offset<Item>>(bytes, 0)
        println("FLATBUFFER_TYPED_OFFSET_ASSERT second_slot")
        @Expect(offsets.GetOffset(0u32), 24)
        @Expect(offsets.GetOffset(1u32), 40)
    }

    @TestCase
    func typedVectorPreservesSignednessAndWidth(): Unit {
        let bytes: Array<UInt8> = [1u8, 0u8, 0u8, 0u8, 255u8, 255u8, 255u8, 255u8, 1u8, 0u8, 0u8, 0u8]
        @Expect(Vector<UInt8>(bytes, 0).GetUInt8(0u32), 255u8)
        @Expect(Vector<Int32>(bytes, 0).GetInt32(0u32), -1i32)
        @Expect(Vector<UInt32>(bytes, 0).GetUInt32(0u32), 4294967295u32)
        @Expect(Vector<UInt64>(bytes, 0).GetUInt64(0u32), 8589934591u64)
    }

    @TestCase
    func roundTripStringVectorUnionAndMatchOfficialBytes(): Unit {
        let builder = FlatBufferBuilder()
        let title = builder.CreateSharedString("same")
        let name = builder.CreateSharedString("same")

        let firstValues = ArrayList<UInt32>()
        firstValues.add(1u32)
        firstValues.add(2u32)
        firstValues.add(3u32)
        let secondValues = ArrayList<UInt32>()
        secondValues.add(4u32)
        secondValues.add(5u32)
        let firstVector = builder.CreateVectorU32(firstValues)
        let secondVector = builder.CreateVectorU32(secondValues)

        builder.StartTable(1)
        builder.AddI64(0, 42)
        let firstPayload = builder.EndTable()
        builder.StartTable(1)
        builder.AddI64(0, -7)
        let secondPayload = builder.EndTable()

        builder.StartTable(4)
        builder.AddOffset(3, firstPayload)
        builder.AddU8(2, 1u8)
        builder.AddOffset(1, firstVector)
        builder.AddOffset(0, name)
        let firstItem = builder.EndTable()
        builder.StartTable(4)
        builder.AddOffset(3, secondPayload)
        builder.AddU8(2, 1u8)
        builder.AddOffset(1, secondVector)
        builder.AddOffset(0, name)
        let secondItem = builder.EndTable()

        let itemOffsets = ArrayList<FlatBufferOffset>()
        itemOffsets.add(firstItem)
        itemOffsets.add(secondItem)
        let items = builder.CreateVectorOffsets(itemOffsets)
        builder.StartTable(2)
        builder.AddOffset(1, items)
        builder.AddOffset(0, title)
        let rootOffset = builder.EndTable()
        builder.Finish(rootOffset, "FBWT")
        let bytes = builder.GetBufferArray()

        let expected: Array<UInt8> = [
            20u8, 0u8, 0u8, 0u8, 70u8, 66u8, 87u8, 84u8, 0u8, 0u8, 0u8, 0u8,
            8u8, 0u8, 12u8, 0u8, 4u8, 0u8, 8u8, 0u8, 8u8, 0u8, 0u8, 0u8,
            156u8, 0u8, 0u8, 0u8, 4u8, 0u8, 0u8, 0u8, 2u8, 0u8, 0u8, 0u8,
            52u8, 0u8, 0u8, 0u8, 16u8, 0u8, 0u8, 0u8, 12u8, 0u8, 20u8, 0u8,
            4u8, 0u8, 8u8, 0u8, 15u8, 0u8, 16u8, 0u8, 12u8, 0u8, 0u8, 0u8,
            120u8, 0u8, 0u8, 0u8, 88u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 1u8,
            44u8, 0u8, 0u8, 0u8, 12u8, 0u8, 22u8, 0u8, 4u8, 0u8, 8u8, 0u8,
            15u8, 0u8, 16u8, 0u8, 12u8, 0u8, 0u8, 0u8, 88u8, 0u8, 0u8, 0u8,
            68u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 1u8, 36u8, 0u8, 0u8, 0u8,
            0u8, 0u8, 6u8, 0u8, 18u8, 0u8, 4u8, 0u8, 6u8, 0u8, 0u8, 0u8,
            249u8, 255u8, 255u8, 255u8, 255u8, 255u8, 255u8, 255u8, 0u8, 0u8, 0u8, 0u8,
            0u8, 0u8, 6u8, 0u8, 12u8, 0u8, 4u8, 0u8, 6u8, 0u8, 0u8, 0u8,
            42u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 2u8, 0u8, 0u8, 0u8,
            4u8, 0u8, 0u8, 0u8, 5u8, 0u8, 0u8, 0u8, 3u8, 0u8, 0u8, 0u8,
            1u8, 0u8, 0u8, 0u8, 2u8, 0u8, 0u8, 0u8, 3u8, 0u8, 0u8, 0u8,
            4u8, 0u8, 0u8, 0u8, 115u8, 97u8, 109u8, 101u8, 0u8, 0u8, 0u8, 0u8
        ]
        @Expect(bytes == expected)
        @Expect(builder.GetSize(), 192)
        @Expect(builder.GetBufferArray() == expected)

        let root = Root(bytes, Int64(ReadScalar<UInt32>(bytes, 0)))
        @Expect(root.title(), "same")
        let readItems = root.items()
        @Expect(readItems.size(), 2u32)
        let first = Item(bytes, (readItems.Get(0u32) as Int64).getOrThrow())
        let second = Item(bytes, (readItems.Get(1u32) as Int64).getOrThrow())
        @Expect(first.name(), "same")
        @Expect(first.values().size(), 3u32)
        @Expect((first.values().Get(0u32) as UInt32).getOrThrow(), 1u32)
        @Expect((first.values().Get(1u32) as UInt32).getOrThrow(), 2u32)
        @Expect((first.values().Get(2u32) as UInt32).getOrThrow(), 3u32)
        @Expect(first.payload_type(), 1u8)
        @Expect(first.payload().value(), 42)
        @Expect(second.name(), "same")
        @Expect(second.values().size(), 2u32)
        @Expect((second.values().Get(0u32) as UInt32).getOrThrow(), 4u32)
        @Expect((second.values().Get(1u32) as UInt32).getOrThrow(), 5u32)
        @Expect(second.payload_type(), 1u8)
        @Expect(second.payload().value(), -7)

        let dedupBuilder = FlatBufferBuilder()
        dedupBuilder.StartTable(0)
        let firstEmpty = dedupBuilder.EndTable()
        dedupBuilder.StartTable(0)
        let secondEmpty = dedupBuilder.EndTable()
        let emptyOffsets = ArrayList<FlatBufferOffset>()
        emptyOffsets.add(firstEmpty)
        emptyOffsets.add(secondEmpty)
        let emptyItems = dedupBuilder.CreateVectorOffsets(emptyOffsets)
        dedupBuilder.StartTable(2)
        dedupBuilder.AddOffset(1, emptyItems)
        let dedupRootOffset = dedupBuilder.EndTable()
        dedupBuilder.Finish(dedupRootOffset)
        let dedupBytes = dedupBuilder.GetBufferArray()
        let dedupRoot = Root(dedupBytes, Int64(ReadScalar<UInt32>(dedupBytes, 0)))
        let dedupItems = dedupRoot.items()
        let firstDedup = Item(dedupBytes, (dedupItems.Get(0u32) as Int64).getOrThrow())
        let secondDedup = Item(dedupBytes, (dedupItems.Get(1u32) as Int64).getOrThrow())
        @Expect(firstDedup.GetVTable(), secondDedup.GetVTable())
    }

    // Covers vector_downward growth, bulk string push, shared-string pop and
    // the tail-relative vtable backpatch with a wire fixture larger than 1 KiB.
    @TestCase
    func largeSharedStringMatchesExactWireAfterGrowth(): Unit {
        let payloadBytes = Array<UInt8>(4097, { idx: Int64 => UInt8(65 + idx % 26) })
        let payload = String.fromUtf8(payloadBytes)
        let builder = FlatBufferBuilder()
        let first = builder.CreateSharedString(payload)
        let sizeAfterFirst = builder.GetSize()
        let second = builder.CreateSharedString(payload)
        @Expect(second, first)
        @Expect(builder.GetSize(), sizeAfterFirst)
        @Expect(sizeAfterFirst, 4104)

        builder.StartTable(1)
        builder.AddOffset(0, second)
        let rootOffset = builder.EndTable()
        builder.Finish(rootOffset)
        let bytes = builder.GetBufferArray()

        let expected = Array<UInt8>(4124, repeat: 0u8)
        expected[0] = 12u8
        expected[6] = 6u8
        expected[8] = 8u8
        expected[10] = 4u8
        expected[12] = 6u8
        expected[16] = 4u8
        expected[20] = 1u8
        expected[21] = 16u8
        payloadBytes.copyTo(expected, 0, 24, payloadBytes.size)
        @Expect(bytes == expected)
        @Expect(builder.GetBufferArray() == expected)

        let root = Root(bytes, Int64(ReadScalar<UInt32>(bytes, 0)))
        @Expect(root.title(), payload)
    }

    // flatbuffer_builder.h:900-918 uses one PushBytes for a struct vector.
    // This exact fixture crosses the initial reserve several times and then
    // verifies Clear reuses the carrier without retaining the finished view.
    @TestCase
    func largeStructVectorBulkPushMatchesExactWireAndClear(): Unit {
        let values = ArrayList<ArrayList<UInt8>>()
        let flat = Array<UInt8>(513 * 8, { idx: Int64 => UInt8(idx % 251) })
        for (idx in 0..513) {
            let element = ArrayList<UInt8>()
            for (byteIdx in 0..8) {
                element.add(flat[idx * 8 + byteIdx])
            }
            values.add(element)
        }

        let builder = FlatBufferBuilder()
        let vector = builder.CreateVectorOfStructs(values, elementSize: 8, alignment: 8)
        builder.Finish(vector)
        let bytes = builder.GetBufferArray()
        let expected = Array<UInt8>(4112, repeat: 0u8)
        expected[0] = 4u8
        expected[4] = 1u8
        expected[5] = 2u8
        flat.copyTo(expected, 0, 8, flat.size)
        @Expect(bytes == expected)
        @Expect(builder.GetSize(), 4112)

        builder.Clear()
        let smallValues = ArrayList<UInt8>()
        smallValues.add(7u8)
        smallValues.add(8u8)
        smallValues.add(9u8)
        let smallVector = builder.CreateVectorU8(smallValues)
        builder.Finish(smallVector)
        let afterClear = builder.GetBufferArray()
        let expectedAfterClear: Array<UInt8> = [
            4u8, 0u8, 0u8, 0u8, 3u8, 0u8, 0u8, 0u8, 7u8, 8u8, 9u8, 0u8
        ]
        @Expect(afterClear == expectedAfterClear)
        @Expect(builder.GetBufferArray() == expectedAfterClear)
    }

    @TestCase
    func releasedNativeBufferSurvivesBuilderClearAndClose(): Unit {
        let builder = FlatBufferBuilder()
        let root = builder.CreateString("owned bytes")
        builder.Finish(root)
        let expected = builder.GetBufferArray()
        let ptr = builder.GetBufferPointer()
        try (detached = builder.Release()) {
            @Expect(detached.GetBufferPointer().toUIntNative() == ptr.toUIntNative())
            @Expect(builder.GetSize(), 0)
            let replacement = builder.CreateString("replacement")
            builder.Finish(replacement)
            builder.close()
            let actual = Array<UInt8>(detached.size,
                { i => unsafe { detached.GetBufferPointer().read(i) } })
            println("ASSERT detached ownership bytes")
            @Expect(actual == expected)
        }
        builder.close()
    }

    @TestCase
    func nativeFileWriteMatchesFinishedWire(): Unit {
        let path = "flatbuffers-native-write-test.bin"
        try (builder = FlatBufferBuilder()) {
            let root = builder.CreateString("native file payload")
            builder.Finish(root)
            let expected = builder.GetBufferArray()
            try {
                WriteFlatBufferToFile(path, builder.GetBufferPointer(), builder.GetSize())
                let actual = File.readFrom(path)
                println("ASSERT native file exact bytes")
                @Expect(actual == expected)
            } finally {
                let _ = removeIfExists(path)
            }
        }
    }

    // flatbuffer_builder.h:225-231: Release() transfers ownership and then
    // runs Clear(), so the builder is immediately reusable. Without the Clear
    // a stale string pool entry makes the reused CreateSharedString pop the
    // bytes it just wrote, and the following Finish() underflows (upstream
    // serializes the reused value with exactly the fresh-builder bytes).
    @TestCase
    func reuseAfterReleaseMatchesFreshBuilderBytes(): Unit {
        let builder = FlatBufferBuilder()
        let firstTitle = builder.CreateSharedString("same")
        let firstName = builder.CreateSharedString("same")
        @Expect(firstName, firstTitle)
        let firstValues = ArrayList<UInt32>()
        firstValues.add(1u32)
        firstValues.add(2u32)
        let firstVector = builder.CreateVectorU32(firstValues)
        builder.StartTable(1)
        builder.AddI64(0, 42)
        let firstPayload = builder.EndTable()
        builder.StartTable(3)
        builder.AddOffset(2, firstPayload)
        builder.AddOffset(1, firstVector)
        builder.AddOffset(0, firstName)
        let firstItem = builder.EndTable()
        builder.StartTable(2)
        builder.AddOffset(1, firstItem)
        builder.AddOffset(0, firstTitle)
        let firstRoot = builder.EndTable()
        builder.Finish(firstRoot, "FBWT")
        let expected = builder.GetBufferArray()
        println("ASSERT release reuse target reached")

        var released: DetachedBuffer = DetachedBuffer()
        try {
            released = builder.Release()
            println("ASSERT release returned detached buffer")
        } finally {
            released.close()
        }

        var reusedBytes: Array<UInt8> = []
        var reusedFailed = false
        try {
            let title = builder.CreateSharedString("same")
            let name = builder.CreateSharedString("same")
            let values = ArrayList<UInt32>()
            values.add(1u32)
            values.add(2u32)
            let vector = builder.CreateVectorU32(values)
            builder.StartTable(1)
            builder.AddI64(0, 42)
            let payload = builder.EndTable()
            builder.StartTable(3)
            builder.AddOffset(2, payload)
            builder.AddOffset(1, vector)
            builder.AddOffset(0, name)
            let item = builder.EndTable()
            builder.StartTable(2)
            builder.AddOffset(1, item)
            builder.AddOffset(0, title)
            let root = builder.EndTable()
            builder.Finish(root, "FBWT")
            reusedBytes = builder.GetBufferArray()
        } catch (_: Exception) {
            reusedFailed = true
        }
        println("ASSERT release reuse target reached")
        @Expect(!reusedFailed)
        @Expect(reusedBytes == expected)
        @Expect(builder.GetSize(), expected.size)

        let fresh = FlatBufferBuilder()
        let freshTitle = fresh.CreateSharedString("same")
        let freshName = fresh.CreateSharedString("same")
        let freshValues = ArrayList<UInt32>()
        freshValues.add(1u32)
        freshValues.add(2u32)
        let freshVector = fresh.CreateVectorU32(freshValues)
        fresh.StartTable(1)
        fresh.AddI64(0, 42)
        let freshPayload = fresh.EndTable()
        fresh.StartTable(3)
        fresh.AddOffset(2, freshPayload)
        fresh.AddOffset(1, freshVector)
        fresh.AddOffset(0, freshName)
        let freshItem = fresh.EndTable()
        fresh.StartTable(2)
        fresh.AddOffset(1, freshItem)
        fresh.AddOffset(0, freshTitle)
        let freshRoot = fresh.EndTable()
        fresh.Finish(freshRoot, "FBWT")
        @Expect(fresh.GetBufferArray() == expected)
        builder.close()
        fresh.close()
    }

    @TestCase
    func exceptionalScopeClosesNativeAllocation(): Unit {
        let builder = FlatBufferBuilder()
        try {
            try (resource = builder) {
                let _ = resource.CreateString("exception scope")
                throw Exception("leave builder scope")
            }
        } catch (_: Exception) {
            ()
        }
        println("ASSERT exceptional builder closed")
        @Expect(builder.isClosed())
        @Expect(builder.GetSize(), 0)
    }

}
