package cjcj::driver

import std.unittest.*
import std.unittest.testmacro.*

@Test
class GCCPathScannerTest {
    @TestCase
    func parsesOneToThreeDecimalComponents(): Unit {
        for ((text, expected) in [
            ("12", GCCVersion(major: 12)),
            ("12.03", GCCVersion(major: 12, minor: 3)),
            ("12.3.255", GCCVersion(major: 12, minor: 3, build: 255))
        ]) {
            let actual = GCCPathScanner.StrToGCCVersion(text)
            @Expect(actual.map({ version => version == expected }) ?? false)
        }
    }

    @TestCase
    func rejectsMissingComponentsAndNonDecimalSuffixes(): Unit {
        for (text in ["", ".1", "1.", "1..2", "1.2.", "1.2.3.4", "+1", "1. 2", "1.2.3rc1"]) {
            @Expect(GCCPathScanner.StrToGCCVersion(text).isNone())
        }
    }
}
