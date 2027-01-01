package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import std.collection.{ArrayList, HashMap}
@When[os == "Linux" || os == "macOS"]
import std.env.getVariable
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
            @Expect(DiffArguments(["cjc", "--diff-opt", level]).level, level)
        }
        @Expect(DiffArguments(["cjc", "--diff-opt", "-O"]).level, "-O1")
        @Expect(DiffArguments(["cjc", "--diff-opt", "-O3", "--", "-Oz"]).level, "-O3")
    }

    @TestCase
    func optionOperandsAreNeverDiffFlagsLevelsOrSeparators(): Unit {
        @Expect(!HasDiffOptFlag(["cjc", "main.cj", "-o", "--diff-opt"]))
        @Expect(DiffArguments(["cjc", "--diff-opt", "main.cj", "-o", "-Oz"]).level, "-O2")
        @Expect(HasDiffOptFlag(["cjc", "-o", "--", "--diff-opt", "main.cj"]))
        let args = ["cjc", "--diff-opt", "-o", "--diff-opt", "main.cj", "--", "-Oz", "--diff-opt"]
        @Expect(DiffArguments(args).program.toArray(), ["-Oz", "--diff-opt"])
        @Expect(DiffArguments(args).CompileArgs("-O0", "tmp"), ["cjc", "-o", "--diff-opt", "main.cj", "-O0", "-o", "tmp"])
    }

    @TestCase
    func throwingVariantStillCleansUp(): Unit {
        let sessions = ArrayList<TempFileManager>()
        let diagnostics = ArrayList<DiagnosticEngine>()
        try {
            let _ = WithDiffVariant { diag =>
                diagnostics.add(diag)
                // Driver.ExecuteCompilation owns its session in the same way.
                try (session = TempFileManager.Open(DriverOptions(), false) ?? throw Exception("Cannot open session")) {
                    sessions.add(session)
                    throw Exception("compile failed")
                }
                return false
            }
            @Fail("expected compilation exception")
        } catch (e: Exception) {
            @Expect(e.message, "compile failed")
            @Expect(sessions[0].IsDeleted())
            @Expect(!FileUtil.FileExist(sessions[0].GetTempFolder()))
            @Expect(diagnostics[0].isClosed())
        }
    }
}

@When[os == "Linux" || os == "macOS"]
@Test
class DiffOptProcessTest {
    @TestCase
    func timeoutBoundsCoverDecimalAndMilliseconds(): Unit {
        let env = HashMap<String, String>()
        for (raw in ["9223372036854776", "9223372036854775808", "99999999999999999999999999"]) {
            env["CJCJ_DIFF_TIMEOUT"] = raw
            @Expect(ParseTimeout(env), 10)
        }
        env["CJCJ_DIFF_TIMEOUT"] = "9223372036854775"
        @Expect(ParseTimeout(env), 9223372036854775)
    }

    @TestCase
    func stdinFailureIsNotEof(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            @Expect(!CopyStdin(root + "/stdin", inputFd: -1))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func interruptedReapRetriesOnlyEintr(): Unit {
        let calls = [0]
        let wait = { => calls[0]++; if (calls[0] == 1) { -1i32 } else { 42i32 } }
        @Expect(ReapDiffChild(wait, errorNumber: { => 4i32 }))
        @Expect(calls[0], 2)
        calls[0] = 0
        @Expect(!ReapDiffChild(wait, errorNumber: { => 10i32 }))
        @Expect(calls[0], 1)
    }

    @TestCase
    func launchAndCaptureFailuresAreNotExitCodes(): Unit {
        let root = Directory.createTemp(".").toString()
        let output = root + "/out"
        let run = { exe: String, cmd: String =>
            RunDiffExecutable(exe, ["-c", cmd], "/dev/null", output, root + "/err", 5)
        }
        try {
            @Expect(run(root + "/missing", "").failed)
            @Expect(RunDiffExecutable("/bin/true", [], root + "/missing", output, root + "/err", 5).failed)
            let exited = run("/bin/sh", "exit 127")
            @Expect(!exited.failed)
            @Expect(exited.status, 127)
            let missing = RunDiffExecutable("/bin/sh", ["-c", "rm -f \"$1\"", "sh", output],
                "/dev/null", output, root + "/err", 5)
            @Expect(missing.failed)
            let binary = run("/bin/sh", "printf '\\377'")
            @Expect(!binary.failed)
            @Expect(binary.stdoutBytes, [255u8])
            @Expect(!FirstDifference("stdout", binary.stdoutBytes, [254u8], "left", "right").isEmpty())
            let timeout = RunDiffExecutable("/bin/sleep", ["2"], "/dev/null", output, root + "/err", 0)
            @Expect(timeout.timedOut && !timeout.failed)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func posixSpawnRedirectsStreamsTruncatesOutputsAndInheritsEnvironment(): Unit {
        let root = Directory.createTemp(".").toString()
        let input = root + "/stdin"
        let output = root + "/stdout"
        let errFile = root + "/stderr"
        let nonExec = root + "/not_executable"
        try {
            File.writeTo(input, "hello-from-stdin\n".toArray())
            File.writeTo(output, "stale-previous-output-that-must-be-truncated\n".toArray())
            File.writeTo(errFile, "stale-previous-stderr\n".toArray())
            File.writeTo(nonExec, "#!/bin/sh\necho nope\n".toArray())

            let expectedHome = getVariable("HOME") ?? ""
            let result = RunDiffExecutable(
                "/bin/sh",
                ["-c", "cat; printf 'err:%s\\n' \"$HOME\" >&2"],
                input,
                output,
                errFile,
                5
            )
            @Expect(!result.failed)
            @Expect(!result.timedOut)
            @Expect(result.status, 0)
            @Expect(String.fromUtf8(result.stdoutBytes), "hello-from-stdin\n")
            @Expect(String.fromUtf8(result.stderrBytes), "err:" + expectedHome + "\n")

            // Output truncation when a subsequent run emits shorter output.
            let truncated = RunDiffExecutable("/bin/sh", ["-c", "printf ok"], "/dev/null", output, errFile, 5)
            @Expect(!truncated.failed)
            @Expect(truncated.status, 0)
            @Expect(String.fromUtf8(truncated.stdoutBytes), "ok")
            @Expect(truncated.stderrBytes.size, 0)

            // File-action open failure on output/error path and EACCES on non-executable must fail launch.
            @Expect(RunDiffExecutable("/bin/true", [], "/dev/null", root + "/missing_dir/out", errFile, 5).failed)
            @Expect(RunDiffExecutable("/bin/true", [], "/dev/null", output, root + "/missing_dir/err", 5).failed)
            @Expect(RunDiffExecutable(nonExec, [], "/dev/null", output, errFile, 5).failed)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
