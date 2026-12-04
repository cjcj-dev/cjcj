package cjcj::flatbuffers

import std.collection.ArrayList
import std.fs.*
import std.runtime.{blackBox, gc}
import std.sync.AtomicBool
import std.unittest.*
import std.unittest.testmacro.*

private class LifetimeProbeTable <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    public func payload(): Vector<UInt8> { return Vector<UInt8>(data, GetPointer(4u16).getOrThrow()) }
    public func tag(): Int64 { return GetField(6u16, 0) }
}

private class GuardedNativeOwner {
    private var storage: CPointer<UInt8>
    private var length: Int64
    private let finalizedFlag: AtomicBool

    public init(len: Int64, flag: AtomicBool) {
        storage = Allocate(len)
        length = len
        finalizedFlag = flag
        var idx: Int64 = 0
        while (idx < len) {
            unsafe { storage.write(idx, UInt8((idx * 31 + 7) & 0xff)) }
            idx++
        }
    }

    ~init() {
        finalizedFlag.store(true)
        unsafe { LibC.free(storage) }
    }

    public func copyWithKeepAlive(duringBorrowedWindow: () -> Unit): (Bool, Array<UInt8>) {
        let len = length
        let flag = finalizedFlag
        let result = Array<UInt8>(len, repeat: 0u8)
        var freedBeforeCopy = false
        if (len > 0) {
            let ptr = storage
            duringBorrowedWindow()
            freedBeforeCopy = flag.load()
            if (!freedBeforeCopy) {
                let handle = unsafe { acquireArrayRawData(result) }
                try {
                    unsafe { memcpy(handle.pointer, ptr, UIntNative(len)) }
                } finally {
                    unsafe { releaseArrayRawData(handle) }
                    let _ = blackBox(this)
                }
            }
        }
        return (freedBeforeCopy, result)
    }
}

private func drainFinalizers(flag: AtomicBool): Unit {
    for (_ in 0..25) {
        gc(heavy: true)
        sleep(Duration.millisecond * 4)
        if (flag.load()) {
            return
        }
    }
}

private func buildOneShotArray(payloadLen: Int64, tagValue: Int64): Array<UInt8> {
    let builder = FlatBufferBuilder()
    let raw = ArrayList<UInt8>()
    for (idx in 0..payloadLen) {
        raw.add(UInt8((idx * 17 + tagValue) & 0xff))
    }
    let vec = builder.CreateVectorU8(raw)
    builder.StartTable(2)
    builder.AddI64(1, tagValue)
    builder.AddOffset(0, vec)
    let root = builder.EndTable()
    builder.Finish(root)
    return builder.GetBufferArray()
}

private func buildOneShotDetachedArray(payloadLen: Int64, tagValue: Int64): Array<UInt8> {
    let detached = { =>
        let builder = FlatBufferBuilder()
        let raw = ArrayList<UInt8>()
        for (idx in 0..payloadLen) {
            raw.add(UInt8((idx * 29 + tagValue) & 0xff))
        }
        let vec = builder.CreateVectorU8(raw)
        builder.StartTable(2)
        builder.AddI64(1, tagValue)
        builder.AddOffset(0, vec)
        let root = builder.EndTable()
        builder.Finish(root)
        return builder.Release()
    }()
    return detached.GetBufferArray()
}

private func buildOneShotLargeOffsetTable(count: Int64): Array<UInt8> {
    let builder = FlatBufferBuilder()
    let offsets = ArrayList<FlatBufferOffset>()
    let shared = builder.CreateSharedString("lifetime-probe")
    builder.StartTable(1)
    builder.AddOffset(0, shared)
    let entry = builder.EndTable()
    for (_ in 0..count) {
        offsets.add(entry)
    }
    let vec = builder.CreateVectorOffsets(offsets)
    builder.StartTable(1)
    builder.AddOffset(0, vec)
    let root = builder.EndTable()
    builder.Finish(root)
    return builder.GetBufferArray()
}

private func runProtectedOwnerCopy(len: Int64, flag: AtomicBool): (Bool, Array<UInt8>) {
    let owner = GuardedNativeOwner(len, flag)
    return owner.copyWithKeepAlive({ => drainFinalizers(flag) })
}

@Test
class FlatBufferLifetimeTest {
    @TestCase
    func getBufferArrayMatchesExactBytesForSmallAndLargeBuffers(): Unit {
        let sizes: Array<Int64> = [0, 1, 13, 4097, 262144]
        for (sizeIdx in 0..sizes.size) {
            let payloadLen = sizes[sizeIdx]
            let tagValue = 100 + sizeIdx
            let bytes = buildOneShotArray(payloadLen, tagValue)
            let rootPos = Int64(ReadScalar(bytes, 0, 0u32))
            let table = LifetimeProbeTable(bytes, rootPos)
            @Expect(table.tag(), tagValue)
            let vec = table.payload()
            @Expect(Int64(vec.size()), payloadLen)
            for (idx in 0..payloadLen) {
                let expectedByte = UInt8((idx * 17 + tagValue) & 0xff)
                if (vec.GetUInt8(UInt32(idx)) != expectedByte) {
                    @Assert(vec.GetUInt8(UInt32(idx)), expectedByte)
                }
            }
        }

        // Mirrors Event 2 scale (~8 MiB offset vector) through one-shot GetBufferArray().
        let largeCount: Int64 = 2000001
        let largeBytes = buildOneShotLargeOffsetTable(largeCount)
        @Expect(largeBytes.size >= largeCount * 4)
        let rootPos = Int64(ReadScalar(largeBytes, 0, 0u32))
        let root = LifetimeProbeTable(largeBytes, rootPos)
        let vec = Vector<UInt32>(largeBytes, root.GetPointer(4u16).getOrThrow())
        @Expect(Int64(vec.size()), largeCount)
        let firstEntryPos = vec.GetOffset(0u32)
        let lastEntryPos = vec.GetOffset(UInt32(largeCount - 1))
        let firstStr = FlatBufferString(largeBytes, LifetimeProbeTable(largeBytes, firstEntryPos).GetPointer(4u16).getOrThrow()).str()
        let lastStr = FlatBufferString(largeBytes, LifetimeProbeTable(largeBytes, lastEntryPos).GetPointer(4u16).getOrThrow()).str()
        @Expect(firstStr, "lifetime-probe")
        @Expect(lastStr, "lifetime-probe")
    }

    @TestCase
    func getBufferArraySurvivesRepeatedAllocationAndGcPressure(): Unit {
        let stopGc = AtomicBool(false)
        let gcWorker = spawn {
            while (!stopGc.load()) {
                gc(heavy: true)
                sleep(Duration.millisecond * 1)
            }
        }
        try {
            for (iter in 0..16) {
                let payloadLen = if (iter % 4 == 0) { 1048576 } else { 65537 }
                let bytes = buildOneShotArray(payloadLen, iter + 1)
                let rootPos = Int64(ReadScalar(bytes, 0, 0u32))
                let table = LifetimeProbeTable(bytes, rootPos)
                @Expect(table.tag(), iter + 1)
                let vec = table.payload()
                @Expect(Int64(vec.size()), payloadLen)
                @Expect(vec.GetUInt8(0u32), UInt8((iter + 1) & 0xff))
                @Expect(vec.GetUInt8(UInt32(payloadLen - 1)), UInt8(((payloadLen - 1) * 17 + iter + 1) & 0xff))
                gc(heavy: true)
            }
        } finally {
            stopGc.store(true)
            gcWorker.get()
        }
    }

    @TestCase
    func detachedBufferGetBufferArrayAndOwnerFileWritesMatchExactBytes(): Unit {
        let empty = DetachedBuffer()
        @Expect(empty.GetBufferArray().size, 0)

        let bytes = buildOneShotDetachedArray(131072, 77)
        let rootPos = Int64(ReadScalar(bytes, 0, 0u32))
        let table = LifetimeProbeTable(bytes, rootPos)
        @Expect(table.tag(), 77)
        let vec = table.payload()
        @Expect(Int64(vec.size()), 131072)
        for (idx in 0..131072) {
            let expectedByte = UInt8((idx * 29 + 77) & 0xff)
            if (vec.GetUInt8(UInt32(idx)) != expectedByte) {
                @Assert(vec.GetUInt8(UInt32(idx)), expectedByte)
            }
        }

        let builderPath = "flatbuffers-owner-builder-write-test.bin"
        let detachedPath = "flatbuffers-owner-detached-write-test.bin"
        try {
            let expected = { =>
                let builder = FlatBufferBuilder()
                let s = builder.CreateString("owner-kept-file-payload")
                builder.Finish(s)
                let arr = builder.GetBufferArray()
                WriteFlatBufferToFile(builderPath, builder)
                return arr
            }()
            @Expect(File.readFrom(builderPath) == expected)

            let detached = { =>
                let builder = FlatBufferBuilder()
                let s = builder.CreateString("owner-kept-file-payload")
                builder.Finish(s)
                return builder.Release()
            }()
            WriteFlatBufferToFile(detachedPath, detached)
            @Expect(File.readFrom(detachedPath) == expected)
        } finally {
            let _ = removeIfExists(builderPath)
            let _ = removeIfExists(detachedPath)
        }
    }

    @TestCase
    func blackBoxKeepAliveBlocksPrematureFinalizationUntilCopyCompletes(): Unit {
        let flag = AtomicBool(false)
        let (freedBeforeCopy, copied) = runProtectedOwnerCopy(65536, flag)
        @Expect(freedBeforeCopy, false)
        @Expect(copied.size, 65536)
        for (idx in 0..copied.size) {
            let expectedByte = UInt8((idx * 31 + 7) & 0xff)
            if (copied[idx] != expectedByte) {
                @Assert(copied[idx], expectedByte)
            }
        }
        drainFinalizers(flag)
        @Expect(flag.load(), true)
    }
}
