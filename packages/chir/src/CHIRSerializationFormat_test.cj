package cjcj::chir

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CHIRSerializationFormatTest {
    @TestCase
    func listRoundTripPreservesEmptyElements(): Unit {
        for (values in [Array<String>(), [""], ["", ""], ["\\e"], ["", "a,b", ""]]) {
            let encoded = CHIRWireJoinList(ArrayList<String>(values))
            @Expect(CHIRWireSplitList(encoded).toArray(), values)
        }
    }
}
