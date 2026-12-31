package cjcj::basic

import std.unittest.*
import std.unittest.testmacro.*

private func makeMacroCallInfo(): MacroCallDiagInfo {
    let info = MacroCallDiagInfo()
    info.macroCallBegin = Position(1, 5, 1)
    info.macroCallEnd = Position(1, 5, 9)
    info.new2macroCallPosMap.put(Position(0, 40), Position(331, 9, 3))
    info.new2macroCallPosMap.put(Position(0, 60), Position(331, 9, 10))
    return info
}

private func expectMacroPosition(actual: Position, expected: Position): Unit {
    @Expect(actual.fileID, expected.fileID)
    @Expect(actual.line, expected.line)
    @Expect(actual.column, expected.column)
}

@Test
class MacroCallDiagInfoTest {
    @TestCase
    func diagnosticLookupOrdersWideColumnsByLine(): Unit {
        let diag = DiagnosticEngine()
        let info = MacroCallDiagInfo()
        info.macroCallBegin = Position(1, 1, 196609)
        info.macroCallEnd = Position(1, 2, 1)
        diag.RegisterMacroCallDiagInfo(info)
        @Expect(diag.FindMacroCallInfo(info.macroCallBegin).isSome())
        @Expect(diag.FindMacroCallInfo(info.macroCallEnd).isNone())
    }

    @TestCase
    func originalSourceRangeRemainsOrdered(): Unit {
        let info = makeMacroCallInfo()
        let begin = info.MapPos(Position(1, 103, 20))
        let end = info.MapPos(Position(1, 105, 14), isLowerBound: true)
        expectMacroPosition(begin, Position(1, 103, 20))
        expectMacroPosition(end, Position(1, 105, 14))
        @Expect(begin <= end, true)
        expectMacroPosition(info.MapPos(Position(7, 5, 40)), Position(7, 5, 40))
    }

    @TestCase
    func repackedTokensStillMap(): Unit {
        let info = makeMacroCallInfo()
        expectMacroPosition(info.MapPos(Position(1, 5, 40)), Position(331, 9, 3))
        expectMacroPosition(info.MapPos(Position(1, 5, 45)), Position(1, 5, 45))
        expectMacroPosition(info.MapPos(Position(1, 5, 50), isLowerBound: true), Position(331, 9, 13))
    }

    @TestCase
    func currentFileLowerBoundDoesNotCrossLines(): Unit {
        let info = MacroCallDiagInfo()
        info.macroCallBegin = Position(1, 5, 1)
        info.isCurFile = true
        info.new2macroCallPosMap.put(Position(1, 5, 40), Position(331, 9, 3))
        info.new2macroCallPosMap.put(Position(1, 5, 60), Position(331, 9, 10))
        expectMacroPosition(info.MapPos(Position(1, 5, 50), isLowerBound: true), Position(331, 9, 13))
        expectMacroPosition(info.MapPos(Position(1, 103, 45), isLowerBound: true), Position(1, 103, 45))
    }

    @TestCase
    func largeOriginMapKeepsExactAndLowerBoundLookups(): Unit {
        let info = MacroCallDiagInfo()
        for (i in 0..20000) {
            let key = Position(0, i * 2)
            info.originPosMap.put(key, Position(1, i + 1, 1))
        }
        @Expect(info.originPosMap.size(), 20000)
        @Expect(info.originPosMap.contains(Position(0, 19998)), true)
        @Expect(info.originPosMap.get(Position(0, 19998)).getOrThrow().line, 10000)
        @Expect(info.originPosMap.lowerBound(Position(0, 19999)).getOrThrow()[0].column, 19998)
    }

    @TestCase
    func afterExactOrLowerBoundReturnsExactMinimumEntry(): Unit {
        let map = DescPositionMap()
        map.put(Position(0, 3), Position(1, 3, 1))
        map.put(Position(0, 5), Position(1, 5, 1))

        let entry = map.afterExactOrLowerBound(Position(0, 3)).getOrThrow()
        @Expect(entry[0].column, 3)
        @Expect(entry[1].line, 3)
    }

    @TestCase
    func sortRefreshesLastKeyBeforeLaterInsertion(): Unit {
        let map = DescPositionMap()
        map.put(Position(0, 5), Position(1, 5, 1))
        map.put(Position(0, 3), Position(1, 3, 1))
        @Expect(map.lowerBound(Position(0, 4)).getOrThrow()[0].column, 3)

        map.put(Position(0, 4), Position(1, 4, 1))
        @Expect(map.lowerBound(Position(0, 6)).getOrThrow()[0].column, 5)
    }
}
