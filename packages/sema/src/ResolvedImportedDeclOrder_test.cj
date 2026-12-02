package cjcj::sema

import cjcj::ast.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ResolvedImportedDeclOrderTest {
    @TestCase
    func batchSeedingMatchesInsertionOrderOracle(): Unit {
        let tm = TypeManager()
        let file = File()
        file.fileHash = 17u64
        let decls = Array<Decl>(120, { i =>
            let decl = FuncDecl()
            decl.begin = Position(UInt64(i % 3 + 1), 1 + i % 5, 1 + i % 7)
            decl
        })
        let expected = ArrayList<Decl>()
        // Deliberately interleave positions and repeat identities within and across batches.
        for (batch in 0..4) {
            let input = ArrayList<Decl>()
            for (i in 0..40) {
                let decl = decls[(batch * 17 + i * 11) % decls.size]
                input.add(decl)
                input.add(decl)
                if (expected.contains(decl)) { continue }
                var index = 0
                while (index < expected.size) {
                    let other = expected[index]
                    if (decl.begin.fileID < other.begin.fileID ||
                        (decl.begin.fileID == other.begin.fileID && decl.begin < other.begin) ||
                        (decl.begin.fileID == other.begin.fileID && decl.begin == other.begin &&
                            decl.objectId < other.objectId)) {
                        break
                    }
                    index++
                }
                expected.add(decl, at: index)
            }
            tm.AddResolvedImportedDecls(file.fileHash, "alias", input)
            let actual = tm.getResolvedImportedDeclsByName(file, "alias")
            @Assert(actual.size, expected.size)
            for (i in 0..actual.size) { @Expect(refEq(actual[i], expected[i])) }
        }
        @Expect(tm.getResolvedImportedDeclsByName(file, "other").isEmpty())
    }
}
