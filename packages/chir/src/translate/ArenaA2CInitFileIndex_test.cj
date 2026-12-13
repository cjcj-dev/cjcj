package cjcj::chir.translate

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.File as AstFile

@Test
class ArenaA2CInitFileIndexTest {
    private func MakeFile(name: String): AstFile {
        let file = AstFile()
        file.fileName = name
        return file
    }

    private func LinearFind(values: ArrayList<ArenaInitFileVars>, file: AstFile): Option<ArenaInitFileVars> {
        for (value in values) {
            if (ArenaInitSameFile(value.file, file)) {
                return value
            }
        }
        return None
    }

    @TestCase
    func indexMatchesLinearScanIncludingDuplicateKeys(): Unit {
        let values = ArrayList<ArenaInitFileVars>()
        let names = ["b.cj", "a.cj", "c.cj", "a.cj", "d.cj"]
        for (name in names) {
            values.add(ArenaInitFileVars(MakeFile(name)))
        }
        let index = ArenaInitFileVarsIndex(values)
        let probes = ["a.cj", "b.cj", "c.cj", "d.cj", "missing.cj"]
        for (name in probes) {
            let probe = MakeFile(name)
            let expected = LinearFind(values, probe)
            let actual = index.Find(probe)
            @Expect(expected.isSome(), actual.isSome())
            if (let Some(e) <- expected) {
                @Expect(refEq(e, actual.getOrThrow()), true)
            }
        }
        // duplicate key resolves to the first inserted entry, as the original linear scan did
        @Expect(refEq(index.Find(MakeFile("a.cj")).getOrThrow(), values[1]), true)
    }

    @TestCase
    func incrementalAddMatchesBulkBuild(): Unit {
        let values = ArrayList<ArenaInitFileVars>()
        let incremental = ArenaInitFileVarsIndex()
        for (name in ["x.cj", "y.cj", "x.cj"]) {
            let entry = ArenaInitFileVars(MakeFile(name))
            values.add(entry)
            incremental.Add(entry)
        }
        let bulk = ArenaInitFileVarsIndex(values)
        for (name in ["x.cj", "y.cj", "z.cj"]) {
            let probe = MakeFile(name)
            let a = incremental.Find(probe)
            let b = bulk.Find(probe)
            @Expect(a.isSome(), b.isSome())
            if (let Some(av) <- a) {
                @Expect(refEq(av, b.getOrThrow()), true)
            }
        }
        @Expect(refEq(incremental.Find(MakeFile("x.cj")).getOrThrow(), values[0]), true)
    }
}
