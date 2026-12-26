package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import std.fs.{Directory, File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DiffOptDriverTest {
    @TestCase
    func DiffOptFlagStopsAtProgramArgumentSeparator(): Unit {
        @Expect(HasDiffOptFlag(["cjc", "--diff-opt", "main.cj", "--", "--diff-opt"]), true)
        @Expect(HasDiffOptFlag(["cjc", "main.cj", "--", "--diff-opt"]), false)
    }

    @TestCase
    func DiffOptFlagIsAcceptedByTheNormalOptionTable(): Unit {
        let root = Directory.createTemp(".").toString()
        let source = FileUtil.JoinPath(root, "main.cj")
        File.writeTo(source, "main() {}\n".toArray())
        try {
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc", "--diff-opt", source], diag)
                @Assert(driver.ParseArgs(), true)
                @Expect(driver.driverOptions.enableDiffOpt, true)
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func DiffOptPreservesEverySupportedOptimizationLevel(): Unit {
        for (level in ["-O1", "-O2", "-O3", "-Os", "-Oz"]) {
            @Expect(DiffOptLevel(["cjc", "--diff-opt", level]), level)
        }
        @Expect(DiffOptLevel(["cjc", "--diff-opt", "-O3", "--", "-Oz"]), "-O3")
    }
}
