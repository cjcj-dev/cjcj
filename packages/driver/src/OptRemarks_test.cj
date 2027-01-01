package cjcj::driver

import cjcj::basic.OptRemarks
import cjcj::frontend.DiagnosticEngine
import cjcj::option.TempFileManager
import std.env.getVariable
import std.fs.{Directory, File, exists, remove, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DriverOptRemarksTest {
    private func compile(root: String, flags: Array<String>): Unit {
        let sdk = getVariable("CANGJIE_HOME") ?? throw Exception("CANGJIE_HOME is required for compilation")
        let args = ["cjc", "-O2", "--emit-chir=opt", root + "/test.cj", "-o", root + "/output.chir"]
        try (diag = DiagnosticEngine()) {
            let driver = Driver(args.concat(flags), diag, executableName: sdk + "/bin/cjc")
            driver.EnvironmentSetup(StringifyEnvironment())
            @Assert(driver.ParseArgs())
            @Assert(driver.ExecuteCompilation())
            @Expect(!OptRemarks.IsEnabled())
        } finally {
            TempFileManager.Instance().DeleteTempFiles()
        }
    }

    @TestCase
    func remarksAreScopedToOneCompilation(): Unit {
        let root = Directory.createTemp(".").toString()
        let path = root + "/remarks.json"
        try {
            File.writeTo(root + "/test.cj", ("func inc(x: Int64): Int64 { x + 1 }\n" +
                "main(): Int64 { inc(4) }\n").toArray())
            compile(root, ["--opt-remarks=" + path, "--opt-remarks-format=json"])
            @Assert(exists(path))
            let json = String.fromUtf8(File.readFrom(path))
            @Expect(json.contains(#""pass":"inline","outcome":"applied""#))
            remove(path)
            compile(root, [])
            @Expect(!exists(path))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
