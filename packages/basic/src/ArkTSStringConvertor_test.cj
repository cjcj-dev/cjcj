package cjcj::basic

import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArkTSStringConvertorTest {
    @TestCase
    func escapesInterpolationAndPreservesUtf8(): Unit {
        let input = #"雪${value}"# + "\n\u{0}\t'\"\\"
        let expected = #"雪\${value}"# + #"\n\0\t\'\"\\"#
        @Expect(StringConvertor.RecoverForArkTSSource(input), expected)
        @Expect(StringConvertor.RecoverForArkTSSource(""), "")
    }
}
