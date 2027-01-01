package cjcj::utils

import std.collection.*
import std.env.{atExit, getVariable}
import std.fs.{File, FSException, removeIfExists}
import std.fs.Directory as FSDirectory
import std.process.execute
import std.sync.Mutex
import std.unittest.*
import std.unittest.testmacro.*

// Upstream: unittests/Utils/UtilsTests.cpp:98-112.
// cjpm tests start at the checkout root; standalone runners supply it explicitly.
private func GetProjectPath(): String {
    return getVariable("PROJECT_SOURCE_DIR") ?? "."
}

// Only createTemp's successful return grants ownership. Register the absolute
// path for exit cleanup; use its basename to retain relative-path coverage.
private class FileUtilFixture {
    let root: String
    let relativeRoot: String
    private let mutex = Mutex()
    private var owned = true

    init(parent!: String = ".") {
        let created = FSDirectory.createTemp(parent)
        root = created.toString()
        relativeRoot = created.fileName
        try {
            atExit({ => cleanup() })
        } catch (e: Exception) {
            cleanupFixturePath(root)
            throw e
        }
    }

    func path(name: String): String {
        return FileUtil.JoinPath(relativeRoot, name)
    }

    func cleanup(): Unit {
        synchronized(mutex) {
            if (owned && cleanupFixturePath(root)) {
                owned = false
            }
        }
    }
}

// Cleanup failures remain visible without replacing an in-flight exception.
private func cleanupFixturePath(path: String): Bool {
    try {
        let _ = removeIfExists(path, recursive: true)
        return true
    } catch (e: Exception) {
        println("FileUtil fixture cleanup failed: ${path}: ${e}")
        @Expect(false, true)
        return false
    }
}

private let fileUtilFixture = FileUtilFixture()

private func resetPath(path: String): Unit {
    if (FileUtil.IsDir(path)) {
        let _ = FileUtil.RemoveDirectoryRecursively(path)
    } else {
        let _ = FileUtil.Remove(path)
    }
}

private func ensureDir(path: String): Unit {
    let fixedPath = if (path.endsWith(DIR_SEPARATOR)) { path } else { path + DIR_SEPARATOR }
    @Expect(FileUtil.CreateDirs(fixedPath), 0)
}

private func writeText(path: String, content: String): Unit {
    File.writeTo(path, content.toArray())
}

private func expectStringArray(actual: Array<String>, expected: Array<String>): Unit {
    @Expect(actual.size, expected.size)
    var idx: Int64 = 0
    while (idx < actual.size && idx < expected.size) {
        @Expect(actual[idx], expected[idx])
        idx++
    }
}

private func expectNone<T>(value: Option<T>): Unit {
    if (let Some(_) <- value) {
        @Expect(true, false)
    } else {
        @Expect(true, true)
    }
}

private func expectSomeString(value: Option<String>, expected: String): Unit {
    if (let Some(actual) <- value) {
        @Expect(actual, expected)
    } else {
        @Expect("", expected)
    }
}

private func fixtureSignal(sync: String, event: String): Unit {
    @Assert(execute("timeout", ["110", "sh", "-c",
        "printf '%s\\n' \"$2\" > \"$1/events\"", "sh", sync, event]), 0)
}

private func fixtureAwait(sync: String, role: String): Unit {
    @Assert(execute("timeout", ["110", "sh", "-c",
        "read token < \"$1/$2\"", "sh", sync, role]), 0)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:121 TEST(UtilsTest, FileExist)
@When[os == "Windows"]
private func FileExist(): Unit {
    @Expect(FileUtil.FileExist("C:/Windows/System32/cmd.exe"), true)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:121 TEST(UtilsTest, FileExist)
@When[os != "Windows"]
private func FileExist(): Unit {
    @Expect(FileUtil.FileExist("/bin/bash"), true)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:133 TEST(UtilsTest, FileExist_CaseSencetive)
@When[os == "Windows"]
private func FileExist_CaseSencetive(): Unit {
    @Expect(FileUtil.FileExist("C:/Windows/System32/Cmd.exe", caseSensitive: true), false)
    @Expect(FileUtil.FileExist("C:/Windows/System32/Cmd.exe", caseSensitive: false), true)
    @Expect(FileUtil.FileExist("utilstest", caseSensitive: true), false)
    @Expect(FileUtil.FileExist("utilstest", caseSensitive: false), true)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:133 TEST(UtilsTest, FileExist_CaseSencetive)
@When[os == "macOS"]
private func FileExist_CaseSencetive(): Unit {
    @Expect(FileUtil.FileExist("/bin/Bash", caseSensitive: true), false)
    @Expect(FileUtil.FileExist("/bin/Bash", caseSensitive: false), true)
    @Expect(FileUtil.FileExist("utilstest", caseSensitive: true), false)
    @Expect(FileUtil.FileExist("utilstest", caseSensitive: false), true)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:133 TEST(UtilsTest, FileExist_CaseSencetive)
@When[os != "Windows" && os != "macOS"]
private func FileExist_CaseSencetive(): Unit {
    @Expect(FileUtil.FileExist("/bin/Bash", caseSensitive: true), false)
    @Expect(FileUtil.FileExist("/bin/Bash", caseSensitive: false), false)
    @Expect(FileUtil.FileExist("utilstest", caseSensitive: true), false)
    @Expect(FileUtil.FileExist("utilstest", caseSensitive: false), false)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:265 TEST(UtilsTest, GetFilePath)
@When[os == "Windows"]
private func GetFilePath(): Unit {
    @Expect(FileUtil.GetDirPath("lalala.cj"), ".")
    @Expect(FileUtil.GetDirPath("/usr/local/bin/lalala.cj"), "\\usr\\local\\bin")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:265 TEST(UtilsTest, GetFilePath)
@When[os != "Windows"]
private func GetFilePath(): Unit {
    @Expect(FileUtil.GetDirPath("lalala.cj"), ".")
    @Expect(FileUtil.GetDirPath("/usr/local/bin/lalala.cj"), "/usr/local/bin")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:406 TEST(UtilsTest, TransferEscapeBacktickTest)
@When[os == "Windows"]
private func TransferEscapeBacktickTest(): Unit {
    @Expect(FileUtil.TransferEscapeBacktick("`test`"), "`test`")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:406 TEST(UtilsTest, TransferEscapeBacktickTest)
@When[os != "Windows"]
private func TransferEscapeBacktickTest(): Unit {
    @Expect(FileUtil.TransferEscapeBacktick("`test`"), "\\`test\\`")
    @Expect(FileUtil.TransferEscapeBacktick("t`test`a"), "t\\`test\\`a")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:432 TEST(UtilsTest, IsDirTest)
@When[os == "Windows"]
private func IsDirTest(): Unit {
    @Expect(FileUtil.IsDir(GetProjectPath() + "/tests/fixtures/Utils/"), true)
    @Expect(FileUtil.IsDir("no/exist/dir"), false)
    let dir = fileUtilFixture.path("definitelyDirectory")
    resetPath(dir)
    try {
        ensureDir(dir)
        @Expect(FileUtil.IsDir(dir), true)
    } finally {
        cleanupFixturePath(dir)
    }
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:432 TEST(UtilsTest, IsDirTest)
@When[os != "Windows"]
private func IsDirTest(): Unit {
    @Expect(FileUtil.IsDir(GetProjectPath() + "/tests/fixtures/Utils/"), true)
    @Expect(FileUtil.IsDir("no/exist/dir"), false)
    let dir = fileUtilFixture.path("definitelyDirectory")
    resetPath(dir)
    try {
        ensureDir(dir)
        @Expect(execute("chmod", ["-r", dir]), 0)
        @Expect(FileUtil.IsDir(dir), true)
    } finally {
        @Expect(execute("chmod", ["+r", dir]), 0)
        cleanupFixturePath(dir)
    }
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:449 TEST(UtilsTest, JoinPathTest)
@When[os == "Windows"]
private func JoinPathTest(): Unit {
    @Expect(FileUtil.JoinPath("g:\\test\\package\\", "src"), "g:\\test\\package\\src")
    @Expect(FileUtil.JoinPath("g:\\test\\package", "src"), "g:\\test\\package\\src")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:449 TEST(UtilsTest, JoinPathTest)
@When[os != "Windows"]
private func JoinPathTest(): Unit {
    @Expect(FileUtil.JoinPath("a/b/", "c"), "a/b/c")
    @Expect(FileUtil.JoinPath("a/b", "c"), "a/b/c")
    @Expect(FileUtil.JoinPath("a/b/\\t", "c"), "a/b/\\t/c")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:469 TEST(UtilsTest, GetRelativePath)
@When[os == "Windows"]
private func GetRelativePath(): Unit {
    expectSomeString(FileUtil.GetRelativePath("/base/dir1", "/base/dir2"), ".\\dir2")
    expectSomeString(FileUtil.GetRelativePath("/base/dir1/lib", "/base/dir2"), "..\\dir2")
    expectSomeString(FileUtil.GetRelativePath("/base/dir1/lib", "/base/dir2/lib"), "..\\dir2\\lib")
    expectSomeString(FileUtil.GetRelativePath("/base", "/base"), ".\\")
    expectSomeString(FileUtil.GetRelativePath("/base/a", "/base/a"), ".\\")
    expectSomeString(FileUtil.GetRelativePath("/base/a", "/base/a/b/c/d"), ".\\a\\b\\c\\d")
    expectSomeString(FileUtil.GetRelativePath("/base/a", "/base/a/b/c/d/"), ".\\a\\b\\c\\d\\")
    expectSomeString(FileUtil.GetRelativePath("/base/a/", "/base/a/b/c/d"), ".\\b\\c\\d")
    expectSomeString(FileUtil.GetRelativePath("/base/a/", "/base/a/b/c/d/"), ".\\b\\c\\d\\")
    expectSomeString(FileUtil.GetRelativePath("/base/a/b/c/d", "/base/a"), "..\\..\\")
    expectSomeString(FileUtil.GetRelativePath("/base/a/b/c/d/", "/base/a"), "..\\..\\..\\")
    expectSomeString(FileUtil.GetRelativePath("/base/a/b/c/d", "/base/a/"), "..\\..\\")
    expectSomeString(FileUtil.GetRelativePath("/base/a/b/c/d/", "/base/a/"), "..\\..\\..\\")
    expectSomeString(FileUtil.GetRelativePath("\\base", "\\base"), ".\\")
    expectSomeString(FileUtil.GetRelativePath("\\base\\a", "\\base\\a"), ".\\")
    expectSomeString(FileUtil.GetRelativePath("\\base\\a", "\\base\\a\\b\\c\\d"), ".\\a\\b\\c\\d")
    expectSomeString(FileUtil.GetRelativePath("\\base\\a", "\\base\\a\\b\\c\\d\\"), ".\\a\\b\\c\\d\\")
    expectSomeString(FileUtil.GetRelativePath("\\base\\a\\", "\\base\\a\\b\\c\\d"), ".\\b\\c\\d")
    expectSomeString(FileUtil.GetRelativePath("\\base\\a\\", "\\base\\a\\b\\c\\d\\"), ".\\b\\c\\d\\")
    expectSomeString(FileUtil.GetRelativePath("\\base\\a\\b\\c\\d", "\\base\\a"), "..\\..\\")
    expectSomeString(FileUtil.GetRelativePath("\\base\\a\\b\\c\\d\\", "\\base\\a"), "..\\..\\..\\")
    expectSomeString(FileUtil.GetRelativePath("\\base\\a\\b\\c\\d", "\\base\\a\\"), "..\\..\\")
    expectSomeString(FileUtil.GetRelativePath("\\base\\a\\b\\c\\d\\", "\\base\\a\\"), "..\\..\\..\\")
    expectNone<String>(FileUtil.GetRelativePath("", ""))
    expectNone<String>(FileUtil.GetRelativePath("", "/base/a/b/c/d/"))
    expectNone<String>(FileUtil.GetRelativePath("/base/a/b/c/d/", ""))
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:469 TEST(UtilsTest, GetRelativePath)
@When[os != "Windows"]
private func GetRelativePath(): Unit {
    expectSomeString(FileUtil.GetRelativePath("/base/dir1", "/base/dir2"), "./dir2")
    expectSomeString(FileUtil.GetRelativePath("/base/dir1/lib", "/base/dir2"), "../dir2")
    expectSomeString(FileUtil.GetRelativePath("/base/dir1/lib", "/base/dir2/lib"), "../dir2/lib")
    expectSomeString(FileUtil.GetRelativePath("/base", "/base"), "./")
    expectSomeString(FileUtil.GetRelativePath("/base/a", "/base/a"), "./")
    expectSomeString(FileUtil.GetRelativePath("/base/a", "/base/a/b/c/d"), "./a/b/c/d")
    expectSomeString(FileUtil.GetRelativePath("/base/a", "/base/a/b/c/d/"), "./a/b/c/d/")
    expectSomeString(FileUtil.GetRelativePath("/base/a/", "/base/a/b/c/d"), "./b/c/d")
    expectSomeString(FileUtil.GetRelativePath("/base/a/", "/base/a/b/c/d/"), "./b/c/d/")
    expectSomeString(FileUtil.GetRelativePath("/base/a/b/c/d", "/base/a"), "../../")
    expectSomeString(FileUtil.GetRelativePath("/base/a/b/c/d/", "/base/a"), "../../../")
    expectSomeString(FileUtil.GetRelativePath("/base/a/b/c/d", "/base/a/"), "../../")
    expectSomeString(FileUtil.GetRelativePath("/base/a/b/c/d/", "/base/a/"), "../../../")
    expectNone<String>(FileUtil.GetRelativePath("", ""))
    expectNone<String>(FileUtil.GetRelativePath("", "/base/a/b/c/d/"))
    expectNone<String>(FileUtil.GetRelativePath("/base/a/b/c/d/", ""))
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:608 TEST(UtilsTest, CheckCommandLineInjection)
@When[os == "Windows"]
private func CheckCommandLineInjection(): Unit {
    @Expect(FileUtil.CheckCommandLineInjection("11|"), true)
    @Expect(FileUtil.CheckCommandLineInjection(";22"), true)
    @Expect(FileUtil.CheckCommandLineInjection("3&3"), true)
    @Expect(FileUtil.CheckCommandLineInjection("1234567"), false)
    @Expect(FileUtil.CheckCommandLineInjection("abcdefg"), false)
    @Expect(FileUtil.CheckCommandLineInjection("abc\t"), false)
    @Expect(FileUtil.CheckCommandLineInjection("`"), true)
    @Expect(FileUtil.CheckCommandLineInjection("`a"), true)
    @Expect(FileUtil.CheckCommandLineInjection("`a`"), false)
    @Expect(FileUtil.CheckCommandLineInjection("`a`b`"), true)
    @Expect(FileUtil.CheckCommandLineInjection("a`b`c"), false)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:608 TEST(UtilsTest, CheckCommandLineInjection)
@When[os != "Windows"]
private func CheckCommandLineInjection(): Unit {
    @Expect(FileUtil.CheckCommandLineInjection("11|"), true)
    @Expect(FileUtil.CheckCommandLineInjection(";22"), true)
    @Expect(FileUtil.CheckCommandLineInjection("3&3"), true)
    @Expect(FileUtil.CheckCommandLineInjection("44$"), true)
    @Expect(FileUtil.CheckCommandLineInjection(">55"), true)
    @Expect(FileUtil.CheckCommandLineInjection("6<6"), true)
    @Expect(FileUtil.CheckCommandLineInjection("77\\"), true)
    @Expect(FileUtil.CheckCommandLineInjection("!88"), true)
    @Expect(FileUtil.CheckCommandLineInjection("9\n9"), true)
    @Expect(FileUtil.CheckCommandLineInjection("1234567"), false)
    @Expect(FileUtil.CheckCommandLineInjection("abcdefg"), false)
    @Expect(FileUtil.CheckCommandLineInjection("abc\t"), false)
    @Expect(FileUtil.CheckCommandLineInjection("`"), true)
    @Expect(FileUtil.CheckCommandLineInjection("`a"), true)
    @Expect(FileUtil.CheckCommandLineInjection("`a`"), false)
    @Expect(FileUtil.CheckCommandLineInjection("`a`b`"), true)
    @Expect(FileUtil.CheckCommandLineInjection("a`b`c"), false)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:635 TEST(UtilsTest, IsAbsolutePath)
@When[os == "Windows"]
private func IsAbsolutePath(): Unit {
    @Expect(FileUtil.IsAbsolutePath(""), false)
    @Expect(FileUtil.IsAbsolutePath("abc"), false)
    @Expect(FileUtil.IsAbsolutePath("/"), false)
    @Expect(FileUtil.IsAbsolutePath("/abc"), false)
    @Expect(FileUtil.IsAbsolutePath("C:\\"), true)
    @Expect(FileUtil.IsAbsolutePath("D:\\abc"), true)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:635 TEST(UtilsTest, IsAbsolutePath)
@When[os != "Windows"]
private func IsAbsolutePath(): Unit {
    @Expect(FileUtil.IsAbsolutePath(""), false)
    @Expect(FileUtil.IsAbsolutePath("abc"), false)
    @Expect(FileUtil.IsAbsolutePath("/"), true)
    @Expect(FileUtil.IsAbsolutePath("/abc"), true)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:651 TEST(UtilsTest, ReadBinaryFileToBuffer)
@When[os == "Windows"]
private func ReadBinaryFileToBuffer(): Unit {
    let failedReason = Box<String>("")
    let buffer = ArrayList<UInt8>()
    @Expect(FileUtil.ReadBinaryFileToBuffer("./no_such_file.txt", buffer, failedReason), false)
    @Expect(failedReason.value, "open file failed")
    @Expect(FileUtil.ReadBinaryFileToBuffer("C:/Windows/System32/cmd.exe", buffer, failedReason), true)
    @Expect(failedReason.value != "empty binary file", true)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:651 TEST(UtilsTest, ReadBinaryFileToBuffer)
@When[os != "Windows"]
private func ReadBinaryFileToBuffer(): Unit {
    let failedReason = Box<String>("")
    let buffer = ArrayList<UInt8>()
    @Expect(FileUtil.ReadBinaryFileToBuffer("./no_such_file.txt", buffer, failedReason), false)
    @Expect(failedReason.value, "open file failed")
    @Expect(FileUtil.ReadBinaryFileToBuffer("/bin/bash", buffer, failedReason), true)
    @Expect(failedReason.value != "empty binary file", true)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:735 TEST(UtilsTest, FindFileByName)
@When[os == "Windows"]
private func FindFileByName(): Unit {
    var paths = Array<String>()
    expectNone<String>(FileUtil.FindFileByName("", paths))
    expectNone<String>(FileUtil.FindFileByName("hello", paths))
    paths = ["/bin/", "/etc/"]
    expectNone<String>(FileUtil.FindFileByName("non-exist-file", paths))
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:735 TEST(UtilsTest, FindFileByName)
@When[os != "Windows"]
private func FindFileByName(): Unit {
    var paths = Array<String>()
    expectNone<String>(FileUtil.FindFileByName("", paths))
    expectNone<String>(FileUtil.FindFileByName("hello", paths))
    paths = ["/bin/", "/etc/"]
    expectNone<String>(FileUtil.FindFileByName("non-exist-file", paths))
    expectSomeString(FileUtil.FindFileByName("bash", paths), "/bin/bash")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:757 TEST(UtilsTest, NormalizePath)
@When[os == "Windows"]
private func NormalizePath(): Unit {
    @Expect(FileUtil.NormalizePath("main"), ".\\main")
    @Expect(FileUtil.NormalizePath("./main"), ".\\main")
    @Expect(FileUtil.NormalizePath("/path/to/file"), "\\path\\to\\file")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:757 TEST(UtilsTest, NormalizePath)
@When[os != "Windows"]
private func NormalizePath(): Unit {
    @Expect(FileUtil.NormalizePath("main"), "./main")
    @Expect(FileUtil.NormalizePath("./main"), "./main")
    @Expect(FileUtil.NormalizePath("/path/to/file"), "/path/to/file")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:799 TEST(UtilsTest, GetPkgNameFromRelativePath)
@When[os == "Windows"]
private func GetPkgNameFromRelativePath(): Unit {
    @Expect(FileUtil.GetPkgNameFromRelativePath("./a"), "a")
    @Expect(FileUtil.GetPkgNameFromRelativePath("./a/b"), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath("a/b"), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath("a/./b"), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath("a/b/."), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath(""), "default")
    @Expect(FileUtil.GetPkgNameFromRelativePath("./"), "default")
    @Expect(FileUtil.GetPkgNameFromRelativePath("../"), "default")
    @Expect(FileUtil.GetPkgNameFromRelativePath("xx/../"), "default")
    @Expect(FileUtil.GetPkgNameFromRelativePath(".\\a"), "a")
    @Expect(FileUtil.GetPkgNameFromRelativePath(".\\a\\b"), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath("a\\b"), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath("a\\.\\b"), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath("a\\b\\."), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath(".\\"), "default")
    @Expect(FileUtil.GetPkgNameFromRelativePath("..\\"), "default")
    @Expect(FileUtil.GetPkgNameFromRelativePath("xx\\..\\"), "default")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:799 TEST(UtilsTest, GetPkgNameFromRelativePath)
@When[os != "Windows"]
private func GetPkgNameFromRelativePath(): Unit {
    @Expect(FileUtil.GetPkgNameFromRelativePath("./a"), "a")
    @Expect(FileUtil.GetPkgNameFromRelativePath("./a/b"), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath("a/b"), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath("a/./b"), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath("a/b/."), "a.b")
    @Expect(FileUtil.GetPkgNameFromRelativePath(""), "default")
    @Expect(FileUtil.GetPkgNameFromRelativePath("./"), "default")
    @Expect(FileUtil.GetPkgNameFromRelativePath("../"), "default")
    @Expect(FileUtil.GetPkgNameFromRelativePath("xx/../"), "default")
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:826 TEST(UtilsTest, IsAbsolutePathAboveLengthLimit)
@When[os == "Windows"]
private func IsAbsolutePathAboveLengthLimit(): Unit {
    @Expect(FileUtil.IsAbsolutePathAboveLengthLimit("C:/Windows/System32/cmd.exe"), false)
    @Expect(FileUtil.IsAbsolutePathAboveLengthLimit("./" +
        "12345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890" +
        "12345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890" +
        "1234567890123456789012345678901234567890.cj"), true)
}

// C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:826 TEST(UtilsTest, IsAbsolutePathAboveLengthLimit)
@When[os != "Windows"]
private func IsAbsolutePathAboveLengthLimit(): Unit {
    @Expect(FileUtil.IsAbsolutePathAboveLengthLimit("/bin/bash"), false)
}

@Test
class FileUtilTest {
    @TestCase
    func normalizeSeparatorsAndTruncateAtNul(): Unit {
        for ((path, expected) in [("", ""), ("a/b/", "a/b/"), ("a\0//b", "a"),
            ("a///b//汉/", "a/b/汉/"), ("./../a//b\0ignored", "./../a/b"), ("\0", "")]) {
            @Expect(FileUtil.Normalize(path, toUnix: true), expected)
        }
        let root = if (DIR_SEPARATOR == "/") { "/host/share" } else { "//host/share" }
        @Expect(FileUtil.Normalize("////host//share", toUnix: true), root)
    }

    // The returned fixture path is consumed by real FileUtil byte reads.
    // External synchronization never lives under a directory this test cleans.
    @TestCase
    func fixtureIsolation(): Unit {
        let fixture = FileUtilFixture()
        let input = fixture.path("input.txt")
        let role = getVariable("FILEUTIL_ISOLATION_ROLE") ?? ""
        println("FIXTURE_ROOT=${fixture.root} ROLE=${role}")
        try {
            if (role.isEmpty()) {
                writeText(input, "fixture-B-input")
                let other = FileUtilFixture()
                other.cleanup()
            } else {
                let sync = getVariable("FILEUTIL_ISOLATION_SYNC") ?? throw Exception("Missing isolation sync path")
                @Assert(role == "A" || role == "B", true)
                if (role == "A") {
                    fixtureSignal(sync, "waiting")
                    fixtureAwait(sync, "A")
                    writeText(input, "fixture-A-input")
                    fixture.cleanup()
                    fixtureSignal(sync, "cleaned")
                    return
                }
                writeText(input, "fixture-B-input")
                fixtureSignal(sync, "ready")
                fixtureAwait(sync, "B")
            }
            var actual = "<missing>"
            let reason = Box<String>("")
            if (let Some(text) <- FileUtil.ReadFileContent(input, reason)) {
                actual = text
            }
            println("FIXTURE_ASSERT_REACHED actual=${actual}")
            @Expect(actual, "fixture-B-input")
        } finally {
            fixture.cleanup()
        }
    }

    @TestCase
    func fixtureLifecycle(): Unit {
        let fixture = FileUtilFixture()
        let input = fixture.path("sentinel.txt")
        writeText(input, "owned")
        var rejected = false
        try {
            FSDirectory.create(fixture.root, recursive: false)
        } catch (_: FSException) {
            rejected = true
        }
        @Expect(rejected, true)
        var creationFailed = false
        try {
            let _ = FileUtilFixture(parent: input)
        } catch (_: FSException) {
            creationFailed = true
        }
        @Expect(creationFailed, true)
        let reason = Box<String>("")
        expectSomeString(FileUtil.ReadFileContent(input, reason), "owned")
        try {
            try {
                throw Exception("fixture lifecycle control")
            } finally {
                fixture.cleanup()
            }
        } catch (_: Exception) {
            @Expect(FileUtil.FileExist(fixture.root), false)
        }
        println("FIXTURE_LIFECYCLE_ASSERT_REACHED root=${fixture.root}")
    }

    @TestCase
    func fixtureExit(): Unit {
        let fixture = FileUtilFixture()
        writeText(fixture.path("exit.txt"), "exit-owned")
        println("FIXTURE_EXIT_ROOT=${fixture.root}")
        @Expect(FileUtil.FileExist(fixture.path("exit.txt")), true)
        // Deliberately leave this owned root to the registered normal-exit cleanup.
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:113 TEST(UtilsTest, Access)
    @TestCase
    func access(): Unit {
        @Expect(FileUtil.Access("./no_such_file.txt", FileMode.FM_EXIST), false)
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:121 TEST(UtilsTest, FileExist)
    @TestCase
    func fileExist(): Unit {
        FileExist()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:133 TEST(UtilsTest, FileExist_CaseSencetive)
    @TestCase
    func fileExistCaseSensitive(): Unit {
        FileExist_CaseSencetive()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:176 TEST(UtilsTest, FindProgramByName)
    @TestCase
    func findProgramByName(): Unit {
        @Expect(FileUtil.FindProgramByName("./good", []), "./good")
        @Expect(FileUtil.FindProgramByName("bash", ["test/test"]), "")
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:187 TEST(UtilsTest, RemoveDirectoryNonExist)
    @TestCase
    func removeDirectoryNonExist(): Unit {
        let path = fileUtilFixture.path("not_exist")
        resetPath(path)
        @Expect(FileUtil.RemoveDirectoryRecursively(path), false)
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:193 TEST(UtilsTest, RemoveDirectoryRemoveFile)
    @TestCase
    func removeDirectoryRemoveFile(): Unit {
        let tempFile = fileUtilFixture.path("file.txt")
        resetPath(tempFile)
        try {
            writeText(tempFile, "test")
            @Expect(FileUtil.RemoveDirectoryRecursively(tempFile), false)
        } finally {
            cleanupFixturePath(tempFile)
        }
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:204 TEST(UtilsTest, RemoveDirectorySuccess)
    @TestCase
    func removeDirectorySuccess(): Unit {
        let base = fileUtilFixture.path("success")
        resetPath(base)
        try {
            let nested = FileUtil.JoinPath(base, "nested")
            ensureDir(nested)
            writeText(FileUtil.JoinPath(nested, "file.txt"), "nested")
            writeText(FileUtil.JoinPath(base, "root.txt"), "root")
            @Expect(FileUtil.RemoveDirectoryRecursively(base), true)
            @Expect(FileUtil.FileExist(base), false)
        } finally {
            cleanupFixturePath(base)
        }
    }

    // PORT-DEFERRED: RemoveDirectoryWithSymlinkChild and RemoveDirectoryTargetIsSymlink require
    // CreateSymlinkCrossPlatform from cangjie_compiler/unittests/Utils/UtilsTests.cpp:71;
    // no selfhost utility API currently exposes symlink creation for a faithful setup.

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:265 TEST(UtilsTest, GetFilePath)
    @TestCase
    func getFilePath(): Unit {
        GetFilePath()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:277 TEST(UtilsTest, GetFileExtensionTest)
    @TestCase
    func getFileExtensionTest(): Unit {
        let cases: Array<(String, String)> = [
            ("lalala.cj", "cj"), ("/usr/local/bin/lalala.cj", "cj"), ("", ""), ("/", ""), ("./", ""),
            ("out", ""), ("/out", ""), ("/.out", ""), ("./.out", ""), ("test/.out", ""),
            ("test/.test/.out", ""), ("test/.test/out", ""), ("test/.test/out/", ""),
            ("test/out.ext", "ext"), ("test/.test/out.ext", "ext"), ("test/.test/.out.ext", "ext")
        ]
        for ((path, expected) in cases) {
            @Expect(FileUtil.GetFileExtension(path), expected)
        }
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:313 TEST(UtilsTest, GetFileNameWithoutExtension)
    @TestCase
    func getFileNameWithoutExtension(): Unit {
        @Expect(FileUtil.GetFileNameWithoutExtension("main.cj"), "main")
        @Expect(FileUtil.GetFileNameWithoutExtension("testfile"), "testfile")
        @Expect(FileUtil.GetFileNameWithoutExtension("/.tmp_work/build/result"), "result")
        @Expect(FileUtil.GetFileNameWithoutExtension("/hahaha/yeyeye/test1.cj"), "test1")
        @Expect(FileUtil.GetFileNameWithoutExtension(".test2"), ".test2")
        @Expect(FileUtil.GetFileNameWithoutExtension("/some/path/.test3.cj"), ".test3")
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:333 TEST(UtilsTest, GetFileBase)
    @TestCase
    func getFileBase(): Unit {
        let cases: Array<(String, String)> = [
            ("../output/main.cj", "../output/main"), ("main", "main"), ("./main", "./main"),
            ("./path/main", "./path/main"), ("../.cjo", "../.cjo"), (".cjo", ".cjo"),
            ("../.test.cjo", "../.test"), ("main.cj", "main"), ("/path/file.extension", "/path/file"),
            ("/path/.out", "/path/.out")
        ]
        for ((path, expected) in cases) {
            @Expect(FileUtil.GetFileBase(path), expected)
        }
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:366 TEST(UtilsTest, IsIdentifierTest)
    @TestCase
    func isIdentifierTest(): Unit {
        @Expect(FileUtil.IsIdentifier("`te_s1t`"), true)
        @Expect(FileUtil.IsIdentifier("te_s1t"), true)
        @Expect(FileUtil.IsIdentifier("``"), false)
        @Expect(FileUtil.IsIdentifier("_test"), true)
        @Expect(FileUtil.IsIdentifier("1_test"), false)
        @Expect(FileUtil.IsIdentifier(""), false)
        @Expect(FileUtil.IsIdentifier("public"), true)
        @Expect(FileUtil.IsIdentifier("public", useContextualKeyWords: false), false)
        @Expect(FileUtil.IsIdentifier("`true`", useContextualKeyWords: false), true)
        @Expect(FileUtil.IsIdentifier("标识符", useContextualKeyWords: false), true)
        @Expect(FileUtil.IsIdentifier("_标识符"), true)
        @Expect(FileUtil.IsIdentifier("__"), true)
        @Expect(FileUtil.IsIdentifier("_1"), true)
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:406 TEST(UtilsTest, TransferEscapeBacktickTest)
    @TestCase
    func transferEscapeBacktickTest(): Unit {
        TransferEscapeBacktickTest()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:418 TEST(UtilsTest, GetFileNameTest)
    @TestCase
    func getFileNameTest(): Unit {
        @Expect(FileUtil.GetFileName("main.cj"), "main.cj")
        @Expect(FileUtil.GetFileName("testfile"), "testfile")
        @Expect(FileUtil.GetFileNameWithoutExtension("/hahaha/yeyeye/test1.cj"), "test1")
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:432 TEST(UtilsTest, IsDirTest)
    @TestCase
    func isDirTest(): Unit {
        IsDirTest()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:449 TEST(UtilsTest, JoinPathTest)
    @TestCase
    func joinPathTest(): Unit {
        JoinPathTest()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:469 TEST(UtilsTest, GetRelativePath)
    @TestCase
    func getRelativePath(): Unit {
        GetRelativePath()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:531 TEST(UtilsTest, SplitStrTest)
    @TestCase
    func splitStrTest(): Unit {
        expectStringArray(FileUtil.SplitStr("a\nab\nabc\n", b'\n'), ["a", "ab", "abc"])
        expectStringArray(FileUtil.SplitStr("a;ab;abc", b';'), ["a", "ab", "abc"])
        expectStringArray(FileUtil.SplitStr(" a   ab   abc  ", b' '), ["a", "ab", "abc"])
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:558 TEST(UtilsTest, ReadUtf8WithSignature)
    @TestCase
    func readUtf8WithSignature(): Unit {
        let reason = Box<String>("")
        let content = FileUtil.ReadFileContent(
            FileUtil.JoinPath(GetProjectPath(), "packages/utils/testdata/read_utf8/testpkg01.cj"),
            reason
        )
        if (let Some(text) <- content) {
            @Expect(reason.value, "")
            @Expect(text[0], b'/')
        } else {
            @Expect(true, false)
        }
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:567 TEST(UtilsTest, ReadUtf8)
    @TestCase
    func readUtf8(): Unit {
        let reason = Box<String>("")
        let content = FileUtil.ReadFileContent(
            FileUtil.JoinPath(GetProjectPath(), "packages/utils/testdata/read_utf8/pkg01.cj"),
            reason
        )
        if (let Some(text) <- content) {
            @Expect(reason.value, "")
            @Expect(text[0], b'/')
        } else {
            @Expect(true, false)
        }
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:576 TEST(UtilsTest, ReadEmptyFile)
    @TestCase
    func readEmptyFile(): Unit {
        let reason = Box<String>("")
        let content = FileUtil.ReadFileContent(
            FileUtil.JoinPath(GetProjectPath(), "packages/utils/testdata/read_utf8/emptyfile.cj"),
            reason
        )
        if (let Some(_) <- content) {
            @Expect(true, true)
        } else {
            @Expect(true, false)
        }
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:608 TEST(UtilsTest, CheckCommandLineInjection)
    @TestCase
    func checkCommandLineInjection(): Unit {
        CheckCommandLineInjection()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:635 TEST(UtilsTest, IsAbsolutePath)
    @TestCase
    func isAbsolutePath(): Unit {
        IsAbsolutePath()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:651 TEST(UtilsTest, ReadBinaryFileToBuffer)
    @TestCase
    func readBinaryFileToBuffer(): Unit {
        ReadBinaryFileToBuffer()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:682 TEST(UtilsTest, ReadFileContent)
    @TestCase
    func readFileContent(): Unit {
        let reason = Box<String>("")
        let content = FileUtil.ReadFileContent("./no_such_file.txt", reason)
        expectNone<String>(content)
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:690 TEST(UtilsTest, AppendExtension)
    @TestCase
    func appendExtension(): Unit {
        @Expect(FileUtil.AppendExtension("", "backup", ".so"), "backup.so")
        @Expect(FileUtil.AppendExtension("main.exe", "backup", ".so"), "main.so")
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:699 TEST(UtilsTest, GetAbsPath)
    @TestCase
    func getAbsPath(): Unit {
        var filePath = "a"
        for (_ in 0..FILE_PATH_MAX_LENGTH) {
            filePath += "b"
        }
        expectNone<String>(FileUtil.GetAbsPath(filePath))
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:735 TEST(UtilsTest, FindFileByName)
    @TestCase
    func findFileByName(): Unit {
        FindFileByName()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:757 TEST(UtilsTest, NormalizePath)
    @TestCase
    func normalizePath(): Unit {
        NormalizePath()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:799 TEST(UtilsTest, GetPkgNameFromRelativePath)
    @TestCase
    func getPkgNameFromRelativePath(): Unit {
        GetPkgNameFromRelativePath()
    }

    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:826 TEST(UtilsTest, IsAbsolutePathAboveLengthLimit)
    @TestCase
    func isAbsolutePathAboveLengthLimit(): Unit {
        IsAbsolutePathAboveLengthLimit()
    }
}

@When[os != "Windows"]
@Test
class GetAllDirsUnderCurrentPath {
    // C++ anchor: cangjie_compiler/unittests/Utils/UtilsTests.cpp:770 #ifndef _WIN32 TEST(UtilsTest, GetAllDirsUnderCurrentPath)
    @TestCase
    func getAllDirsUnderCurrentPath(): Unit {
        let base = fileUtilFixture.path("fileUtilsMkdir")
        resetPath(base)
        try {
            ensureDir(FileUtil.JoinPath(base, "tmp1"))
            var dirs = FileUtil.GetAllDirsUnderCurrentPath(base)
            @Expect(dirs.size, 1)
            @Expect(dirs[0], FileUtil.JoinPath(base, "tmp1"))
            ensureDir(FileUtil.JoinPath(base, "tmp2"))
            dirs = FileUtil.GetAllDirsUnderCurrentPath(base)
            @Expect(dirs.size, 2)
            @Expect(dirs.contains(FileUtil.JoinPath(base, "tmp2")), true)
            if (let Some(absPath) <- FileUtil.GetAbsPath(base)) {
                dirs = FileUtil.GetAllDirsUnderCurrentPath(absPath)
                @Expect(dirs.size, 2)
            } else {
                @Expect(true, false)
            }
        } finally {
            cleanupFixturePath(base)
        }
    }
}

@When[os == "Linux" && arch == "x86_64"]
@Test
class LinuxX64StatLayoutTest {
    @TestCase
    func linuxX64StatSizeMatchesGlibcAbi(): Unit {
        @Expect(sizeOf<Stat>(), 144)
    }
}

@When[os == "Linux" && arch == "aarch64"]
@Test
class LinuxAarch64StatLayoutTest {
    @TestCase
    func linuxAarch64StatSizeMatchesGlibcAbi(): Unit {
        @Expect(sizeOf<Stat>(), 128)
    }
}
