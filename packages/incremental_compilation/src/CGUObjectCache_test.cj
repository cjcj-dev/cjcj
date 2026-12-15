package cjcj::incremental_compilation

import std.collection.*
import std.fs.{Directory, File, exists, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::option.GlobalOptions

@Test
class CGUObjectCacheTest {
    @TestCase
    func hasherIsDeterministicAndFramingDistinguishesBoundaries(): Unit {
        let h1 = CGUHasher()
        h1.UpdateString("ab")
        h1.UpdateString("c")
        h1.UpdateInt64(42)
        h1.UpdateBool(true)
        let d1 = h1.Finish()

        let h2 = CGUHasher()
        h2.UpdateString("ab")
        h2.UpdateString("c")
        h2.UpdateInt64(42)
        h2.UpdateBool(true)
        let d2 = h2.Finish()
        @Expect(d1 == d2, true)
        @Expect(d1.ToHex().size, 32)
        @Expect(CGUContentHash.FromHex(d1.ToHex()), Some(d1))

        // Different string boundaries must hash differently.
        let h3 = CGUHasher()
        h3.UpdateString("a")
        h3.UpdateString("bc")
        h3.UpdateInt64(42)
        h3.UpdateBool(true)
        let d3 = h3.Finish()
        @Expect(d1 != d3, true)

        // Single-bit change in raw bytes must change hash.
        let bytesA: Array<UInt8> = [1u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]
        let bytesB: Array<UInt8> = [1u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12]
        let ha = CGUHasher()
        ha.UpdateRawBytes(bytesA)
        let hb = CGUHasher()
        hb.UpdateRawBytes(bytesB)
        @Expect(ha.Finish() != hb.Finish(), true)

        // Chunked vs contiguous raw byte ingestion must produce identical digests.
        let hc = CGUHasher()
        hc.UpdateRawBytes(bytesA[0..3])
        hc.UpdateRawBytes(bytesA[3..7])
        hc.UpdateRawBytes(bytesA[7..11])
        @Expect(ha.Finish() == hc.Finish(), true)
    }

    @TestCase
    func manifestRoundTripAndFailClosedCorruption(): Unit {
        let entries = HashMap<Int64, CGUContentHash>()
        entries[0] = CGUContentHash(0x0123456789abcdefu64, 0xfedcba9876543210u64)
        entries[2] = CGUContentHash(0x1111222233334444u64, 0x5555666677778888u64)
        let manifest = CGUObjectManifest(4, entries: entries)
        let bytes = manifest.Encode()
        @Expect(bytes[0..4], "CGUO".toArray())

        let decoded = CGUObjectManifest.Decode(bytes).getOrThrow()
        @Expect(decoded.splitNum, 4)
        @Expect(decoded.entries.size, 2)
        @Expect(decoded.Get(0), Some(entries[0]))
        @Expect(decoded.Get(1).isNone(), true)
        @Expect(decoded.Get(2), Some(entries[2]))
        @Expect(decoded.Encode(), bytes)

        // Every truncation must be rejected fail-closed.
        for (end in 0..bytes.size) {
            @Assert(CGUObjectManifest.Decode(bytes[0..end]).isNone())
        }
        // Trailing garbage must be rejected fail-closed.
        @Expect(CGUObjectManifest.Decode(bytes.concat([0u8])).isNone(), true)
        // Corrupt header/version must be rejected.
        for (idx in [0, 4, 5, 6, 7]) {
            let bad = bytes.clone()
            bad[idx] = 255u8
            @Expect(CGUObjectManifest.Decode(bad).isNone(), true)
        }
    }

    @TestCase
    func atomicCopyAndSupersededCleanup(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let opts = GlobalOptions()
            opts.compilationCachedPath = root
            let hOld = CGUContentHash(1u64, 2u64)
            let hNew = CGUContentHash(3u64, 4u64)
            let srcOld = root + "/old.o"
            let srcNew = root + "/new.o"
            let outObj = root + "/out.o"
            File.writeTo(srcOld, [0x7fu8, 0x45u8, 0x4cu8, 0x46u8, 1u8])
            File.writeTo(srcNew, [0x7fu8, 0x45u8, 0x4cu8, 0x46u8, 2u8])

            let oldCachePath = CGUObjectCachePath(opts, "demo", 0, hOld)
            let newCachePath = CGUObjectCachePath(opts, "demo", 0, hNew)
            @Assert(AtomicCopyFileToCache(srcOld, oldCachePath))
            @Assert(CopyCachedObjectToOutput(oldCachePath, outObj))
            @Expect(File.readFrom(outObj), File.readFrom(srcOld))

            @Assert(AtomicCopyFileToCache(srcNew, newCachePath))
            RemoveSupersededCachedObject(opts, "demo", 0, hOld, hNew)
            @Expect(exists(oldCachePath), false)
            @Expect(exists(newCachePath), true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func pendingBatchRoundTrip(): Unit {
        let h1 = CGUContentHash(10u64, 20u64)
        let h2 = CGUContentHash(30u64, 40u64)
        let batch = CGUPendingBatch(entries: ArrayList<CGUPendingEntry>([
            CGUPendingEntry("0-demo", "demo", 0, 2, h1),
            CGUPendingEntry("1-demo", "demo", 1, 2, h2, oldHash: Some(h1))
        ]))
        let encoded = batch.Encode()
        let decoded = CGUPendingBatch.Decode(encoded).getOrThrow()
        @Assert(decoded.entries.size, 2)
        @Expect(decoded.entries[0].stem, "0-demo")
        @Expect(decoded.entries[0].oldHash.isNone(), true)
        @Expect(decoded.entries[1].stem, "1-demo")
        @Expect(decoded.entries[1].hash, h2)
        @Expect(decoded.entries[1].oldHash, Some(h1))
        @Expect(CGUPendingBatch.Decode(encoded[0..encoded.size - 1]).isNone(), true)
    }
}
