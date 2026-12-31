package cjcj::modules

import std.unittest.*
import std.unittest.testmacro.*

@Test
class IsSuperPackageTest {
    @TestCase
    func requiresPathSegmentBoundary(): Unit {
        @Expect(IsSuperPackage("a", "ab.c"), false)
        @Expect(IsSuperPackage("a.b", "a.bc.d"), false)
        @Expect(IsSuperPackage("org::a", "org::ab.c"), false)
        @Expect(IsSuperPackage("a", "a"), false)
        @Expect(IsSuperPackage("a", "ab"), false)
    }

    @TestCase
    func acceptsOnlyTheDirectParent(): Unit {
        @Expect(IsSuperPackage("a", "a.c"), true)
        @Expect(IsSuperPackage("a.b", "a.b.c"), true)
        @Expect(IsSuperPackage("org::a", "org::a.c"), true)
        @Expect(IsSuperPackage("a", "a.b.c"), false)
        @Expect(IsSuperPackage("a.b", "a"), false)
    }
}
