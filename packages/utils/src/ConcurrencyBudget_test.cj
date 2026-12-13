package cjcj::utils

import std.collection.HashMap
import std.env.{getCommand, getTempDirectory, getVariable, getVariables}
import std.fs.Directory as FSDirectory
import std.fs.remove
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@When[(os == "Linux" || os == "macOS") && env != "ohos" && env != "android"]
@Test
class ConcurrencyBudgetTest {
    @TestCase
    func jobserverEnvironment(): Unit {
        // The process-wide budget reads its environment only once.
        let key = "CJCJ_TEST_JOBSERVER_MODE"
        if (let Some(mode) <- getVariable(key)) {
            checkBudget(mode)
            return
        }
        let dir = FSDirectory.createTemp(getTempDirectory())
        try {
            let fifo = dir.join("jobserver.fifo").toString()
            let (status, _, _) = executeWithOutput("mkfifo", [fifo])
            @Assert(status, 0)
            for (mode in ["standalone", "inherited", "disabled", "fallback", "negative", "broken"]) {
                let env = HashMap<String, String>(getVariables())
                for (name in ["CJPM_JOBSERVER", "CARGO_MAKEFLAGS", "MAKEFLAGS", "MFLAGS"]) {
                    env.remove(name)
                }
                env[key] = mode
                if (mode == "inherited" || mode == "disabled") {
                    env["MAKEFLAGS"] = "--jobserver-auth=fifo:${fifo}"
                }
                if (mode == "disabled") { env["CJPM_JOBSERVER"] = "0" }
                if (mode == "fallback") { env["CJPM_JOBSERVER"] = "1" }
                if (mode == "negative") {
                    env["MAKEFLAGS"] = "--jobserver-auth=fifo:${fifo}\t--jobserver-auth=-2,-2"
                }
                if (mode == "broken") { env["MAKEFLAGS"] = "--jobserver-auth=fifo:${fifo}.missing" }
                let (rc, out, err) = executeWithOutput(getCommand(),
                    ["--filter=ConcurrencyBudgetTest.jobserverEnvironment", "--no-color", "--no-progress"],
                    environment: env)
                if (rc != 0) { println(mode + ": " + String.fromUtf8(out) + String.fromUtf8(err)) }
                @Assert(rc, 0)
                @Expect(String.fromUtf8(err).contains("warning: CJPM_JOBSERVER"), mode == "fallback")
                @Expect(String.fromUtf8(err).contains("warning: unusable inherited GNU jobserver FIFO"), mode == "broken")
            }
        } finally {
            remove(dir, recursive: true)
        }
    }

    private func checkBudget(mode: String): Unit {
        let budget = ConcurrencyBudget.Get()
        budget.Configure(2)
        @Expect(budget.IsEnabled(), mode == "inherited" || mode == "fallback")
        @Expect(budget.GetParallelism(2, 8), if (mode == "inherited") { 8 } else { 2 })

        // An empty FIFO grants only the implicit slot. Local fallback grants two.
        let first = budget.TryAcquire().getOrThrow()
        let second = budget.TryAcquire()
        let third = budget.TryAcquire()
        @Expect(second.isSome(), mode != "inherited")
        @Expect(third.isSome(), mode != "inherited" && mode != "fallback")
        third?.Release()
        second?.Release()
        first.Release()
    }
}
