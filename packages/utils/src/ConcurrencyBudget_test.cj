package cjcj::utils

@When[os == "Linux" || os == "macOS" || os == "Windows"]
import std.collection.HashMap
@When[os == "Linux" || os == "macOS" || os == "Windows"]
import std.env.{getCommand, getVariable, getVariables}
@When[os == "Linux" || os == "macOS"]
import std.env.getTempDirectory
@When[os == "Linux" || os == "macOS"]
import std.fs.Directory as FSDirectory
@When[os == "Linux" || os == "macOS"]
import std.fs.remove
@When[os == "Linux" || os == "macOS" || os == "Windows"]
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
func windowsJobserverAuth(): Unit {
    for (name in ["gmake_semaphore_123", "Local\\cargo-42", "Global\\make,worker", "123"]) {
        @Expect(ParseWindowsSemaphoreAuth(name), Some(name))
    }
    for (auth in ["", "-2,-2", "-name", "3,-1", "3,4", "0,0", "fifo:", "fifo:/tmp/jobs", "a b", "a\0b"]) {
        @Expect(ParseWindowsSemaphoreAuth(auth).isNone())
    }
    @Expect(IsJobserverAuthDisabled("-2,-2"))
    @Expect(IsJobserverAuthDisabled("3,-1"))
    @Expect(!IsJobserverAuthDisabled("fifo:/tmp/,-1"))
    @Expect(FindJobserverAuth("-j8").isNone())
    @Expect(FindJobserverAuth("--jobserver-fds=3,4\t--jobserver-auth=make"), Some("make"))
    @Expect(FindJobserverAuth("--jobserver-auth=make --jobserver-fds=-2,-2"), Some("-2,-2"))
    @Expect(FindJobserverAuth("--jobserver-auth=make --jobserver-auth="), Some(""))
}

@When[os != "Windows"]
@Test
func jobserverPosixBindings(): Unit {
    @Expect(S_ISFIFO(0x1180u32))
    @Expect(!S_ISFIFO(0x8180u32))
    let result = unsafe { close(-1) }
    let error = currentErrno()
    @Expect(result, -1)
    @Expect(error, 9) // EBADF
}

@When[os == "Linux" || os == "macOS"]
foreign func mkfifo(path: CString, mode: UInt32): Int32

@When[os == "Windows"]
foreign {
    func CreateSemaphoreA(attributes: CPointer<Unit>, initial: Int32, maximum: Int32, name: CString): CPointer<Unit>
    func GetCurrentProcessId(): UInt32
}

@When[os == "Windows"]
private func runEnvironmentChecks(key: String, checkEnvironment: (String, String, String) -> Unit): Unit {
    let pid = unsafe { GetCurrentProcessId() }
    let name = "cjcj_test_jobserver_${pid}"
    try (cName = unsafe { LibC.mallocCString(name) }.asResource()) {
        let handle = unsafe { CreateSemaphoreA(CPointer<Unit>(), 1, 1, cName.value) }
        @Assert(!handle.isNull())
        try {
            checkEnvironment(key, name, "semaphore")
            @Expect(unsafe { WaitForSingleObject(handle, 0u32) }, 0u32)
        } finally {
            let _ = unsafe { CloseHandle(handle) }
        }
    }
}

@When[os == "Linux" || os == "macOS"]
private func runEnvironmentChecks(key: String, checkEnvironment: (String, String, String) -> Unit): Unit {
    let dir = FSDirectory.createTemp(getTempDirectory())
    try {
        let fifo = dir.join("jobserver.fifo").toString()
        try (path = unsafe { LibC.mallocCString(fifo) }.asResource()) {
            let status = unsafe { mkfifo(path.value, 0x180u32) }
            @Assert(status, 0)
        }
        checkEnvironment(key, "fifo:${fifo}", "FIFO")
    } finally {
        remove(dir, recursive: true)
    }
}

@When[os == "Windows"]
private let inheritedExtraToken = true
@When[os == "Linux" || os == "macOS"]
private let inheritedExtraToken = false

@When[os == "Linux" || os == "macOS" || os == "Windows"]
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
        runEnvironmentChecks(key, checkEnvironment)
    }

    private func checkEnvironment(key: String, auth: String, kind: String): Unit {
        for (mode in ["standalone", "inherited", "disabled", "fallback", "negative", "broken"]) {
            let env = HashMap<String, String>(getVariables())
            for (name in ["CJPM_JOBSERVER", "CARGO_MAKEFLAGS", "MAKEFLAGS", "MFLAGS"]) {
                env.remove(name)
            }
            env[key] = mode
            if (mode == "inherited" || mode == "disabled") {
                env["MAKEFLAGS"] = "--jobserver-auth=${auth}"
            }
            if (mode == "disabled") { env["CJPM_JOBSERVER"] = "0" }
            if (mode == "fallback") { env["CJPM_JOBSERVER"] = "1" }
            if (mode == "negative") {
                env["MAKEFLAGS"] = "--jobserver-auth=${auth}\t--jobserver-auth=-2,-2"
            }
            if (mode == "broken") { env["MAKEFLAGS"] = "--jobserver-auth=${auth}.missing" }
            let (rc, out, err) = executeWithOutput(getCommand(),
                ["--filter=ConcurrencyBudgetTest.jobserverEnvironment", "--no-color", "--no-progress"],
                environment: env)
            if (rc != 0) { println(mode + ": " + String.fromUtf8(out) + String.fromUtf8(err)) }
            @Assert(rc, 0)
            @Expect(String.fromUtf8(err).contains("warning: CJPM_JOBSERVER"), mode == "fallback")
            @Expect(String.fromUtf8(err).contains("warning: unusable inherited GNU jobserver ${kind}"), mode == "broken")
        }
    }

    private func checkBudget(mode: String): Unit {
        let budget = ConcurrencyBudget.Get()
        budget.Configure(2)
        @Expect(budget.IsEnabled(), mode == "inherited" || mode == "fallback")
        @Expect(budget.GetParallelism(2, 8), if (mode == "inherited") { 8 } else { 2 })

        // The test FIFO is empty and the test semaphore has one extra permit.
        let first = budget.TryAcquire() ?? throw Exception("Expected an initial jobserver permit")
        let second = budget.TryAcquire()
        let third = budget.TryAcquire()
        @Expect(second.isSome(), mode != "inherited" || inheritedExtraToken)
        @Expect(third.isSome(), mode != "inherited" && mode != "fallback")
        third?.Release()
        second?.Release()
        first.Release()
    }
}
