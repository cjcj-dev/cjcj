package cjcj::codegen

import std.collection.*
import std.fs.{Directory, File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CHIRSplitterCacheTest {
    private func Fixture(): SplitCacheFile {
        let sections = Array<HashMap<String, Int64>>(8, { i =>
            let table = HashMap<String, Int64>()
            table["名" + i.toString()] = i
            table["a"] = 7 - i
            table
        })
        return SplitCacheFile(8, Some(512u64), sections: sections)
    }

    @TestCase
    func allEightTablesRoundTripInWireOrder(): Unit {
        let bytes = Fixture().Encode()
        @Expect(bytes[0..4], "CGCA".toArray())
        @Expect(bytes[16..24], [0u8, 2, 0, 0, 0, 0, 0, 0])
        let decoded = SplitCacheFile.Decode(bytes).getOrThrow()
        @Expect(decoded.splitNum, 8)
        @Expect(decoded.apc.getOrThrow(), 512u64)
        for (i in 0..8) {
            @Expect(decoded.sections[i].size, 2)
            @Expect(decoded.sections[i]["名" + i.toString()], i)
            @Expect(decoded.sections[i]["a"], 7 - i)
        }
        @Expect(decoded.Encode(), bytes)
    }

    @TestCase
    func preflightRejectsInvalidLastTableAndDuplicateNames(): Unit {
        let dir = Directory.createTemp(".").toString()
        let path = dir + "/package.cgCache"
        try {
            let bytes = Fixture().Encode()
            File.writeTo(path, bytes)
            let (splits, apc) = ReadCodeGenSplitCounts(path)
            @Expect(splits.getOrThrow(), 8u64)
            @Expect(apc.getOrThrow(), 512u64)
            File.writeTo(path, bytes[0..bytes.size - 1])
            @Expect(ReadCodeGenSplitCounts(path)[0].isNone())
            let tables = Array<HashMap<String, Int64>>(8, { _ => HashMap<String, Int64>() })
            tables[0]["a"] = 0
            tables[0]["b"] = 0
            let duplicate = SplitCacheFile(1, None, sections: tables).Encode()
            duplicate[45] = b'a'
            @Expect(SplitCacheFile.Decode(duplicate).isNone())
        } finally {
            removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func rejectsTruncationAndInvalidFields(): Unit {
        let bytes = Fixture().Encode()
        for (end in 0..bytes.size) { @Assert(SplitCacheFile.Decode(bytes[0..end]).isNone()) }
        for (at in [0, 4, 5, 6, 9, 15, 27, 31, 32, 33, 40]) {
            let bad = bytes.clone()
            bad[at] = 255
            @Expect(SplitCacheFile.Decode(bad).isNone())
        }
        @Expect(SplitCacheFile.Decode(bytes.concat([0u8])).isNone())
        let empty = Array<HashMap<String, Int64>>(8, { _ => HashMap<String, Int64>() })
        let cache = SplitCacheFile.Decode(SplitCacheFile(1, None, sections: empty).Encode()).getOrThrow()
        @Expect(cache.apc.isNone())
        @Expect(cache.sections[7].isEmpty())
    }
}
