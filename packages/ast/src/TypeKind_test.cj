package cjcj::ast

import std.unittest.*
import std.unittest.testmacro.*

@Test
class TypeKindNameTest {
    @TestCase
    func internalTypeNamesRoundTrip(): Unit {
        for (name in ["Any", "Intersection", "Union", "Quest", "Initial"]) {
            @Expect(TypeKindName(TypeKindFromName(name)), name)
        }
    }
}
