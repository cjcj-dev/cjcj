package cjcj::flatbuffers

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class IndexedTable <: Table {
    public init(bytes: Array<UInt8>, pos: Int64) { super(bytes, pos) }
}

@Test
class FlatBufferVTableIndexTest {
    @TestCase
    func closeInvalidatesOffsetsBeforeTableReuse(): Unit {
        let builder = FlatBufferBuilder()
        builder.StartTable(1)
        builder.AddI32(0, 11)
        let _ = builder.EndTable()
        let tableSize = builder.GetSize()
        let value = "reused"
        let _ = builder.CreateSharedString(value)
        builder.close()
        @Expect(builder.isClosed())

        builder.StartTable(1)
        builder.AddI32(0, 22)
        let table = builder.EndTable()
        @Assert(builder.GetSize(), tableSize)
        let shared = builder.CreateSharedString(value)
        @Assert(builder.GetSize() > tableSize)
        builder.StartTable(2)
        builder.AddOffset(0, table)
        builder.AddOffset(1, shared)
        builder.Finish(builder.EndTable())

        let bytes = builder.GetBufferArray()
        let root = IndexedTable(bytes, Int64(ReadScalar<UInt32>(bytes, 0)))
        let child = IndexedTable(bytes, root.GetPointer(4u16).getOrThrow())
        @Expect(child.GetField(4u16, 0i32), 22i32)
        @Expect(FlatBufferString(bytes, root.GetPointer(6u16).getOrThrow()).str(), value)
    }

    @TestCase
    func collidingLayoutsRemainDistinctAndEachDeduplicates(): Unit {
        let builder = FlatBufferBuilder(0u64)
        let offsets = ArrayList<FlatBufferOffset>()
        for (i in 0..4) {
            builder.StartTable(2)
            if (i % 2 == 0) {
                builder.AddI32(0, 11)
                builder.AddI32(1, 22)
            } else {
                builder.AddI32(1, 22)
                builder.AddI32(0, 11)
            }
            offsets.add(builder.EndTable())
        }
        let vector = builder.CreateVectorOffsets(offsets)
        builder.StartTable(1)
        builder.AddOffset(0, vector)
        let rootOffset = builder.EndTable()
        builder.Finish(rootOffset)

        let bytes = builder.GetBufferArray()
        let root = IndexedTable(bytes, Int64(ReadScalar<UInt32>(bytes, 0)))
        let tables = Vector<Offset<IndexedTable>>(bytes, root.GetPointer(4u16).getOrThrow())
        let vtables = Array<Int64>(4, repeat: 0)
        for (i in 0..4) {
            let table = IndexedTable(bytes, tables.GetOffset(UInt32(i)))
            @Expect(table.GetField(4u16, 0i32), 11i32)
            @Expect(table.GetField(6u16, 0i32), 22i32)
            vtables[i] = table.GetVTable()
        }
        @Expect(vtables[0] != vtables[1])
        @Expect(vtables[0], vtables[2])
        @Expect(vtables[1], vtables[3])
    }

    @TestCase
    func sharedUtf8OffsetSurvivesGrowthAndTableScratchReuse(): Unit {
        let builder = FlatBufferBuilder()
        let value = "包名.é"
        let first = builder.CreateSharedString(value)
        builder.StartTable(64)
        builder.AddI32(63, 42)
        let _ = builder.EndTable()
        let _ = builder.CreateString(String.fromUtf8(Array<UInt8>(4096, repeat: b'x')))
        let size = builder.GetSize()
        let second = builder.CreateSharedString(value)
        @Expect(second, first)
        @Expect(builder.GetSize(), size)
        builder.StartTable(64)
        builder.AddOffset(0, second)
        let rootOffset = builder.EndTable()
        builder.Finish(rootOffset)

        let bytes = builder.GetBufferArray()
        let root = IndexedTable(bytes, Int64(ReadScalar<UInt32>(bytes, 0)))
        @Expect(root.GetOptionalFieldOffset(130u16), 0u16)
        @Expect(FlatBufferString(bytes, root.GetPointer(4u16).getOrThrow()).str(), value)
    }
}
