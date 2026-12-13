package cjc

import cjcj::chir.ser.ChirArenaSerializer
import cjcj::chir.{ChirArenaWirePackage, ChirTypeArena, ToCHIRPhase, ToCHIRPhaseIndex}
import cjcj::utils.FileUtil
import std.fs.{Directory, File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ChirDisTest {
    @TestCase
    func writesArenaPackageAndRejectsInvalidInput(): Unit {
        let root = Directory.createTemp(".").toString()
        let name = FileUtil.GetFileName(root)
        let input = root + "/" + name + ".chir"
        let output = "./" + name + ".chirtxt"
        try {
            let pkg = ChirArenaWirePackage("dis_fixture", ChirTypeArena(), [], phase: ToCHIRPhaseIndex(ToCHIRPhase.OPT))
            ChirArenaSerializer.Serialize(pkg, input)
            @Assert(RunChirDis(["chir-dis", input]), 0)
            let expected = "ToCHIRPhase: opt\npackage: dis_fixture\n"
            @Expect(String.fromUtf8(File.readFrom(output)), expected)

            File.writeTo(input, "invalid chir".toArray())
            @Expect(RunChirDis(["chir-dis", input]), 1)
            @Expect(String.fromUtf8(File.readFrom(output)), expected)
        } finally {
            let _ = removeIfExists(output)
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
