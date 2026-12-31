package cjcj::basic

import std.unittest.*
import std.unittest.testmacro.*

@Test
class VfsTest {
    @TestCase
    func fileCannotBecomeDirectory(): Unit {
        let cwd = VfsCwd()
        let root = "/vfs-ancestor-test"
        let file = root + "/a"
        VfsWriteFile(file, [1u8])
        try {
            @ExpectThrows[VfsException](VfsWriteFile(file + "/b", [2u8]))
            @ExpectThrows[VfsException](VfsWriteFile(file + "/deep/b", [2u8]))
            @ExpectThrows[VfsException](VfsMakeDir(file + "/deep/dir"))
            @ExpectThrows[VfsException](VfsSetCwd(file + "/deep/dir"))
            @ExpectThrows[VfsException](VfsSetCwd(file))
            @Expect(VfsCwd(), cwd)
            @Expect(VfsIsFile(file))
            @Expect(!VfsIsDir(file))
            @Expect(VfsFile.readFrom(file)[0], 1u8)
            @Expect(!VfsExists(file + "/b"))
            @Expect(!VfsExists(file + "/deep"))
            @Expect(!VfsExists(file + "/deep/dir"))
            @Expect(!VfsExists(file + "/deep/b"))
        } finally {
            VfsSetCwd(cwd)
            VfsRemovePath(root)
        }
    }
}
