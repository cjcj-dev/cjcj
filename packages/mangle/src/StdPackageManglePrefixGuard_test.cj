package cjcj::mangle

import std.unittest.*
import std.unittest.testmacro.*

// Parity for the "std." prefix guard in StdPackageMangle: the table below is the full key set of
// StdPkg.cj as it was before the guard (14c44ab4ea), so every short code must stay reachable and
// every non-std package must still fall through to the length-prefixed form.
@Test
class StdPackageManglePrefixGuardTest {
    @TestCase
    func everyStdKeyKeepsItsShortCode(): Unit {
        let table = [
            ("std.ad", "aa"), ("std.sync", "ab"), ("std.collection", "ac"),
            ("std.deriving", "ad"), ("std.database", "ae"), ("std.net", "af"),
            ("std.chirad", "ag"), ("std.io", "ah"), ("std.convert", "ai"),
            ("std.ffi", "aj"), ("std.argopt", "ak"), ("std.objectpool", "al"),
            ("std.reflect", "am"), ("std.fs", "an"), ("std.runtime", "ao"),
            ("std.overflow", "ap"), ("std.unittest", "aq"), ("std.binary", "ar"),
            ("std.unicode", "as"), ("std.core", "at"), ("std.console", "au"),
            ("std.random", "av"), ("std.sort", "aw"), ("std.ast", "ax"),
            ("std.env", "ay"), ("std.process", "ba"), ("std.time", "bb"),
            ("std.regex", "bc"), ("std.posix", "bd"), ("std.crypto", "be"),
            ("std.ref", "bf"), ("std.math", "bg"), ("std.collection.concurrent", "bh"),
            ("std.collection.concurrent.native", "bi"), ("std.deriving.impl", "bj"), ("std.deriving.builtins", "bk"),
            ("std.deriving.api", "bl"), ("std.deriving.resolve", "bm"), ("std.database.sql", "bn"),
            ("std.net.native", "bo"), ("std.convert.native", "bq"), ("std.objectpool.native", "bs"),
            ("std.fs.native", "bt"), ("std.runtime.native", "bu"), ("std.unittest.mock", "bv"),
            ("std.unittest.testmacro", "bw"), ("std.unittest.prop_test", "bx"), ("std.unittest.common", "by"),
            ("std.unittest.native", "ca"), ("std.unittest.diff", "cb"), ("std.unittest.mock.mockmacro", "cc"),
            ("std.unittest.mock.internal", "cd"), ("std.core.native", "ce"), ("std.random.native", "cf"),
            ("std.ast.native", "cg"), ("std.env.native", "ch"), ("std.process.native", "ci"),
            ("std.time.native", "cj"), ("std.regex.native", "ck"), ("std.posix.native", "cl"),
            ("std.crypto.digest", "cm"), ("std.crypto.cipher", "cn"), ("std.math.numeric", "co"),
            ("std.math.native", "cp"), ("std.math.numeric.native", "cq"), ("std.concurrent", "cr"),
            ("std.interop.arkts", "cs")
        ]
        @Expect(table.size, 67)
        @Expect(MANGLE_STDPKG_MAP("cs") ?? "", "std.interop.arkts")
        for ((pkgName, code) in table) {
            @Expect(StdPackageMangle(pkgName) ?? "", code)
        }
    }

    @TestCase
    func nonStdPackagesStillMiss(): Unit {
        let misses = ["", "s", "std", "std.", "std.x", "stdx.encoding", "Std.collection", " std.collection",
            "std.collection ", "default", "chir", "cjcj::chir", "xstd.collection", "std:collection"]
        for (pkgName in misses) {
            @Expect(StdPackageMangle(pkgName).isNone(), true)
        }
    }

    @TestCase
    func fullPackageNameMatchesPreChangeOutput(): Unit {
        let mangler = BaseMangler()
        @Expect(mangler.MangleFullPackageName("cjcj::chir"), "9cjcj:chir")
        @Expect(mangler.MangleFullPackageName("std.collection"), "ac")
        @Expect(mangler.MangleFullPackageName("default"), "7default")
        @Expect(mangler.MangleFullPackageName("cjcj::sema.GenericInstantiation"), "30cjcj:sema.GenericInstantiation")
    }
}
