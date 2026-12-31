package cjcj::incremental_compilation

import std.collection.*
import std.fs.{Directory, File, exists, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::option.GlobalOptions

@Test
class CGUObjectCacheTest {
    @TestCase
    func failedManifestRemovalPreservesCachedObject(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let opts = GlobalOptions()
            opts.compilationCachedPath = root
            let hash = CGUContentHash(1u64, 2u64)
            let path = CGUObjectCachePath(opts, "demo", 0, hash)
            let src = root + "/input.o"
            File.writeTo(src, [1u8])
            @Assert(AtomicCopyFileToCache(src, path))
            let manifest = CGUObjectManifestPath(opts, "demo")
            Directory.create(manifest)
            File.writeTo(manifest + "/block", [1u8])
            let entries = ArrayList<CGUPendingEntry>([CGUPendingEntry("", "demo", 0, 1, None, oldHash: Some(hash))])
            @Expect(!CommitPendingCGUEntries(opts, entries))
            @Expect(exists(path))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func revertingPendingUpdateKeepsFinalObject(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let opts = GlobalOptions()
            opts.compilationCachedPath = root
            let a = CGUContentHash(1u64, 2u64)
            let b = CGUContentHash(3u64, 4u64)
            let path = CGUObjectCachePath(opts, "demo", 0, a)
            let src = root + "/input.o"
            File.writeTo(src, [1u8])
            @Assert(AtomicCopyFileToCache(src, path))
            @Assert(CommitPendingCGUEntries(opts, ArrayList<CGUPendingEntry>([
                CGUPendingEntry("", "demo", 0, 1, Some(b), oldHash: Some(a)),
                CGUPendingEntry("", "demo", 0, 1, Some(a), oldHash: Some(b))
            ])))
            @Expect(CGUObjectManifest.Read(CGUObjectManifestPath(opts, "demo")).getOrThrow().Get(0), Some(a))
            @Expect(exists(path))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func inconsistentSplitCountsCannotPublishAManifest(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let opts = GlobalOptions()
            opts.compilationCachedPath = root
            let hash = CGUContentHash(1u64, 2u64)
            @Expect(!CommitPendingCGUEntries(opts, ArrayList<CGUPendingEntry>([
                CGUPendingEntry("", "demo", 0, 2, Some(hash)),
                CGUPendingEntry("", "demo", 1, 3, Some(hash))
            ])))
            @Expect(!exists(CGUObjectManifestPath(opts, "demo")))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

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
    func commitPendingEntriesUpdatesManifestEvictsNoneAndIsolatesPackages(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let opts = GlobalOptions()
            opts.compilationCachedPath = root
            let h0 = CGUContentHash(10u64, 20u64)
            let h1 = CGUContentHash(30u64, 40u64)
            let h1New = CGUContentHash(50u64, 60u64)
            let hPkgB = CGUContentHash(70u64, 80u64)

            // Seed initial manifest for pkgA with CGUs 0 and 1, plus cached .cgu.o for CGU 1.
            let oldPath1 = CGUObjectCachePath(opts, "pkgA", 1, h1)
            let srcObj = root + "/dummy.o"
            File.writeTo(srcObj, [0x7fu8, 0x45u8, 0x4cu8, 0x46u8, 9u8])
            @Assert(AtomicCopyFileToCache(srcObj, oldPath1))
            let initial = ArrayList<CGUPendingEntry>([
                CGUPendingEntry("/tmp/a/0-pkg.bc", "pkgA", 0, 2, Some(h0)),
                CGUPendingEntry("/tmp/a/1-pkg.bc", "pkgA", 1, 2, Some(h1)),
                CGUPendingEntry("/tmp/b/0-pkg.bc", "pkgB", 0, 1, Some(hPkgB))
            ])
            @Assert(CommitPendingCGUEntries(opts, initial))

            let mA1 = CGUObjectManifest.Read(CGUObjectManifestPath(opts, "pkgA")).getOrThrow()
            @Expect(mA1.Get(0), Some(h0))
            @Expect(mA1.Get(1), Some(h1))
            let mB1 = CGUObjectManifest.Read(CGUObjectManifestPath(opts, "pkgB")).getOrThrow()
            @Expect(mB1.Get(0), Some(hPkgB))

            // Dirty CGU 1 has hash == None: MUST evict CGU 1 from manifest (never inherit stale h1)
            // and delete superseded oldPath1, while preserving untouched CGU 0 and pkgB.
            let evictOne = ArrayList<CGUPendingEntry>([
                CGUPendingEntry("/tmp/a/1-pkg.bc", "pkgA", 1, 2, None, oldHash: Some(h1))
            ])
            @Assert(CommitPendingCGUEntries(opts, evictOne))
            let mA2 = CGUObjectManifest.Read(CGUObjectManifestPath(opts, "pkgA")).getOrThrow()
            @Expect(mA2.Get(0), Some(h0))
            @Expect(mA2.Get(1).isNone(), true)
            @Expect(exists(oldPath1), false)

            // Re-populate CGU 1 with h1New, then evict ALL CGUs -> manifest file removed.
            @Assert(CommitPendingCGUEntries(opts, ArrayList<CGUPendingEntry>([
                CGUPendingEntry("/tmp/a/1-pkg.bc", "pkgA", 1, 2, Some(h1New))
            ])))
            @Expect(CGUObjectManifest.Read(CGUObjectManifestPath(opts, "pkgA")).getOrThrow().Get(1), Some(h1New))

            @Assert(CommitPendingCGUEntries(opts, ArrayList<CGUPendingEntry>([
                CGUPendingEntry("/tmp/a/0-pkg.bc", "pkgA", 0, 2, None, oldHash: Some(h0)),
                CGUPendingEntry("/tmp/a/1-pkg.bc", "pkgA", 1, 2, None, oldHash: Some(h1New))
            ])))
            @Expect(exists(CGUObjectManifestPath(opts, "pkgA")), false)
            // pkgB manifest remains completely untouched.
            @Expect(CGUObjectManifest.Read(CGUObjectManifestPath(opts, "pkgB")).getOrThrow().Get(0), Some(hPkgB))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func stagedCacheFilesAreUniqueAndPublishAtomically(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let target = root + "/pkg.cachedast"
            File.writeTo(target, "old".toArray())
            let first = CreateCacheStagingFile(target).getOrThrow()
            let second = CreateCacheStagingFile(target).getOrThrow()
            @Expect(first != second, true)
            File.writeTo(first, "first".toArray())
            File.writeTo(second, "second".toArray())
            // Staging does not change the published file, and each writer publishes its own bytes.
            @Expect(String.fromUtf8(File.readFrom(target)), "old")
            @Expect(AtomicPublishStagedFile(first, target), true)
            @Expect(String.fromUtf8(File.readFrom(target)), "first")
            @Expect(String.fromUtf8(File.readFrom(second)), "second")
            @Expect(exists(first), false)
            // A failed publish removes the staged file and keeps the target.
            @Expect(AtomicPublishStagedFile(second, root + "/missing/pkg.cachedast"), false)
            @Expect(exists(second), false)
            @Expect(String.fromUtf8(File.readFrom(target)), "first")
            @Expect(CreateCacheStagingFile(root + "/missing/pkg.cachedast").isNone(), true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
