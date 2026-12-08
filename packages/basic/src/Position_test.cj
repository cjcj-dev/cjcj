package cjcj::basic

import std.unittest.*
import std.unittest.testmacro.*

@Test
class CompactPositionTest {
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
}
