package cjcj::basic

import std.collection.HashSet
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CompactPositionTest {
    @TestCase
    func coordinateArithmeticChecksBoundsAndPreservesCurrentFile(): Unit {
        let p = Position(1, 1, 2, true)
        @Expect((p - Position(0, 0, 1)).isCurFile)
        @ExpectThrows[IllegalArgumentException](p - Position(2, 0, 0))
        @ExpectThrows[IllegalArgumentException](p + Position(UInt64.Max, 0, 0))
        @ExpectThrows[IllegalArgumentException](Position(1, Int64.Max) + 1)
        @ExpectThrows[IllegalArgumentException](Position(1, Int64.Min) - 1)
        var copy = p
        @ExpectThrows[IllegalArgumentException](copy.AddAssign(Position(1, Int64.Max, 0)))
        @Expect(copy.CompareFileLineCol(p), 0)
        @ExpectThrows[IllegalArgumentException](copy.SubAssign(Position(1, 0, Int64.Min)))
        @Expect(copy.CompareFileLineCol(p), 0)
    }

    @TestCase
    func crossFileRangeAtLastColumnStaysRepresentable(): Unit {
        let p = Position(1, 1, Int64.Max)
        @Expect(MakeRange(p, Position(2, 1, 1)).end.CompareFileLineCol(p), 0)
    }

    @TestCase
    func rangeHashIncludesTheEnd(): Unit {
        let p = Position(1, 1, 1)
        @Expect(MakeRange(p, p + 1).Hash() != MakeRange(p, p + 2).Hash())
        let wide = Position(1, 1, 17592186044415)
        @Expect(MakeRange(p, wide).Hash() != MakeRange(p, p).Hash())
    }

    @TestCase
    func coordinatesAndFlagsRoundTrip(): Unit {
        // The compiler ELF TypeInfo check measures Position including the optional reference.
        var p = Position(UInt64(UInt32.Max), Int64(Int32.Min), Int64(Int32.Max), true)
        p.Mark(PositionStatus.IGNORE)
        @Expect(p.fileID, 4294967295u64)
        @Expect(p.line, -2147483648)
        @Expect(p.column, 2147483647)
        @Expect(p.isCurFile, true)
        @Expect(match (p.GetStatus()) { case PositionStatus.IGNORE => true; case _ => false }, true)

        var end = p
        end.column = Int64.Max
        @Expect(end.column, Int64.Max)
        @Expect(p < end, true)
        end.column = p.column
        end.fileID = 0
        @Expect(end == p, true)
        @Expect(end.hashCode(), p.hashCode())
        @Expect(Position(7, 3, 9).Hash64(), 0x700030009u64)
        @Expect(Position(-1, -1).Hash32(), 65535u32)
        @Expect(Position(0, -1).Hash64(), UInt64.Max)
    }

    @TestCase
    func wideCoordinatesKeepValueSemantics(): Unit {
        var p = Position(UInt64.Max, Int64.Min, Int64.Max, true)
        p.Mark(PositionStatus.IGNORE)
        var copy = p
        copy.fileID = 3
        copy.line = 2
        copy.column = 1
        @Expect(p.fileID, UInt64.Max)
        @Expect(p.line, Int64.Min)
        @Expect(p.column, Int64.Max)
        @Expect(copy.fileID, 3u64)
        @Expect(copy.line, 2)
        @Expect(copy.column, 1)
        @Expect(copy.isCurFile, true)
        @Expect(match (copy.GetStatus()) { case PositionStatus.IGNORE => true; case _ => false }, true)
    }

    @TestCase
    func packedAndWideCompareFileLineColIgnoreUpperFlagBits(): Unit {
        var a = Position(5, 100, 20, true)
        a.Mark(PositionStatus.IGNORE)
        let b = Position(5, 100, 20, false)
        @Expect(a == b, true)
        @Expect(a < b, false)
        @Expect(b < a, false)
        @Expect(a.CompareFileLineCol(b), 0)

        let diffFile = Position(6, 1, 1, false)
        @Expect(a.CompareFileLineCol(diffFile) < 0, true)
        @Expect(diffFile.CompareFileLineCol(a) > 0, true)

        let diffLine = Position(5, 101, 0, false)
        @Expect(a < diffLine, true)
        @Expect(a.CompareFileLineCol(diffLine) < 0, true)

        let wideNeg = DEFAULT_POSITION
        @Expect(wideNeg < a, true)
        @Expect(wideNeg.CompareFileLineCol(a) < 0, true)
        @Expect(a.CompareFileLineCol(wideNeg) > 0, true)

        let wideBigFile = Position(0x200000, 1, 1)
        @Expect(a.CompareFileLineCol(wideBigFile) < 0, true)
        @Expect(wideBigFile.CompareFileLineCol(a) > 0, true)
    }

    @TestCase
    func rangeEqualityMatchesFileIdAndHashCodeContract(): Unit {
        let r1 = MakeRange(Position(1u64, 1, 1), Position(1u64, 1, 2))
        let r1Copy = MakeRange(Position(1u64, 1, 1), Position(1u64, 1, 2))
        let r2 = MakeRange(Position(2u64, 1, 1), Position(2u64, 1, 2))
        var rMixedEnd = MakeRange(Position(1u64, 1, 1), Position(1u64, 1, 2))
        rMixedEnd.end = Position(2u64, 1, 2)

        @Expect(r1 == r1Copy, true)
        @Expect(r1.hashCode(), r1Copy.hashCode())
        @Expect(r1.EqualForHash(r1Copy), true)

        @Expect(r1 == r2, false)
        @Expect(r1.EqualForHash(r2), false)
        @Expect(r1 == rMixedEnd, false)

        let set = HashSet([r1])
        @Expect(set.contains(r1Copy), true)
        @Expect(set.contains(r2), false)
        set.add(r2)
        @Expect(set.size, 2)
    }
}
