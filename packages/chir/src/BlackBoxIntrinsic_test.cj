package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*

@Test
public class BlackBoxIntrinsicTest {
    @TestCase
    public func RecognizesBlackBoxAsHeadlessIntrinsic(): Unit {
        let headless = LookupHeadlessIntrinsicKind("blackBox")
        @Expect(headless.isSome(), true)
        @Expect(headless.getOrThrow() == IntrinsicKind.BLACK_BOX, true)

        let fromRegex = LookupPackageIntrinsicKind("std.regex", "blackBox")
        @Expect(fromRegex.isSome(), true)
        @Expect(fromRegex.getOrThrow() == IntrinsicKind.BLACK_BOX, true)

        let fromRuntime = LookupPackageIntrinsicKind("std.runtime", "blackBox")
        @Expect(fromRuntime.isSome(), true)
        @Expect(fromRuntime.getOrThrow() == IntrinsicKind.BLACK_BOX, true)

        let unknown = LookupPackageIntrinsicKind("std.regex", "notAnIntrinsic")
        @Expect(unknown.isSome(), false)
    }
}
