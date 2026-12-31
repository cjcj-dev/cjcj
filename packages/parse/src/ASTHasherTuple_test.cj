package cjcj::parse

import std.unittest.*
import std.unittest.testmacro.*

@Test
class ASTHasherTupleTest {
    @TestCase
    func exportedBodyIgnoresMemberPositionsButTracksMemberNames(): Unit {
        let hash = { source: String =>
            let diag = DiagnosticEngine()
            let file = Parser("package demo\n" + source, diag, SourceManager()).ParseTopLevel()
            @Assert(diag.GetErrorCount(), 0u64)
            ASTHasher.BodyHash(file.decls[0])
        }
        let source = "public func f<T>(x: T) { x.method() }"
        @Expect(hash(source), hash("\n\n" + source))
        @Expect(hash(source) != hash(source.replace("method", "other")))
    }

    @TestCase
    func nestedTuplesWithSameLeavesHaveDistinctBodyHashes(): Unit {
        let diag1 = DiagnosticEngine()
        let sm1 = SourceManager()
        let file1 = Parser(
            "package demo\npublic func f(): Int64 { pick(((1, 2), 3 )) }\n",
            diag1, sm1
        ).ParseTopLevel()
        @Assert(diag1.GetErrorCount(), 0u64)

        let diag2 = DiagnosticEngine()
        let sm2 = SourceManager()
        let file2 = Parser(
            "package demo\npublic func f(): Int64 { pick(( 1,(2 , 3))) }\n",
            diag2, sm2
        ).ParseTopLevel()
        @Assert(diag2.GetErrorCount(), 0u64)

        let fn1 = file1.decls[0]
        let fn2 = file2.decls[0]
        @Expect(ASTHasher.BodyHash(fn1) != ASTHasher.BodyHash(fn2), true)
    }
}
