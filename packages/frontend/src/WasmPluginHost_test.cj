package cjcj::frontend

import std.unittest.*
import std.collection.ArrayList
@When[os == "Linux" || os == "macOS"]
import std.fs.{Directory, File, OpenMode, removeIfExists}
@When[os == "Linux" || os == "macOS"]
import std.env.getTempDirectory
@When[os == "Linux" || os == "macOS"]
import std.process.executeWithOutput
@When[os == "Linux" || os == "macOS"]
import std.time.MonoTime
import std.unittest.testmacro.*

@When[os == "Linux" || os == "macOS"]
@Test
class WasiCommandTest {
    @TestCase
    func pipeDrainsAndExitShareOneDeadline(): Unit {
        // Close stdout partway through the budget. Exercise both a stalled
        // stderr and a child still running after closing both descriptors.
        for (closeErr in ["", "exec 2>&-; "]) {
            let script = "/bin/sleep 0.6; exec 1>&-; " + closeErr + "exec /bin/sleep 5"
            try (input = File("/dev/null", OpenMode.Read)) {
                let start = MonoTime.now()
                let message = try {
                    let _ = RunWasiCommand("/bin/sh", ["-c", script], input, timeout: Duration.second)
                    "unexpected success"
                } catch (e: IllegalStateException) { e.message }
                let elapsed = (MonoTime.now() - start).toMilliseconds()
                @Expect(message, "WASI plugin timed out after 1000 ms")
                @Expect(elapsed >= 900 && elapsed < 1450)
            }
        }
    }

    @TestCase
    func runnerEnvironmentIsEmpty(): Unit {
        try (input = File("/dev/null", OpenMode.Read)) {
            let (code, bytes, error) = RunWasiCommand("/usr/bin/env", [], input)
            @Expect(code, 0)
            @Expect(bytes.isEmpty())
            @Expect(error, "")
        }
    }
}

@Test
class WasmPluginHostTest {
    @TestCase
    func framesKeepBinarySeparate(): Unit {
        let json = #"{ "id": "测试\uD83D\uDE00", "priority": -2, "incremental": false }"#.toArray()
        let body: Array<UInt8> = [0, 255, 13, 10]
        let parts = ArrayList<UInt8>(PluginLength(json.size))
        parts.add(all: json)
        parts.add(all: PluginLength(body.size))
        parts.add(all: body)
        let frame = parts.toArray()
        parts.add(0)
        let (d, payload) = ReadPluginFrame(frame)
        @Expect(d.required("id").stringValue(), "测试😀")
        @Expect(d.required("priority").numberValue(), -2)
        @Expect(d.required("incremental").boolValue(), false)
        @Expect(payload, body)
        for (size in 0..frame.size) {
            @ExpectThrows[IllegalArgumentException](ReadPluginFrame(frame[..size]))
        }
        @ExpectThrows[IllegalArgumentException](ReadPluginFrame(parts.toArray()))
        @ExpectThrows[IllegalArgumentException](ReadPluginFrame([255, 255, 255, 255]))
    }

    @TestCase
    func rejectsMalformedGuestMetadata(): Unit {
        for (bad in ["{", #"{ "a":0, "a":1 }"#, "[1,]", "{}{}", #""\uDC00""#]) {
            @ExpectThrows[IllegalArgumentException](PluginJsonReader(bad.toArray()).parse())
        }
        let sample = "测\n试\t\"\\"
        @Expect(PluginJsonReader(PluginQuote(sample).toArray()).parse().stringValue(), sample)
    }
}

@When[os == "Linux" || os == "macOS"]
foreign func kill(pid: Int32, signal: Int32): Int32

@When[os == "macOS"]
private const SIGSTOP = 17i32
@When[os == "Linux"]
private const SIGSTOP = 19i32

@When[os == "Linux" || os == "macOS"]
@Test
class WasiWorkerTest {
    // Echo one complete frame, poison global state, and close stdin. A second
    // call on the same instance or descriptors must fail. Other stages inject
    // a loop, a trap, a nonzero exit with stderr, or trailing guest output.
    private let descriptor = #"{"id":"probe","version":"1","abiVersion":1,"stages":3}"#
    private func moduleText(): String {
        """
        (module
          (import "wasi_snapshot_preview1" "fd_read" (func $read (param i32 i32 i32 i32) (result i32)))
          (import "wasi_snapshot_preview1" "fd_write" (func $write (param i32 i32 i32 i32) (result i32)))
          (import "wasi_snapshot_preview1" "fd_close" (func $close (param i32) (result i32)))
          (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
          (memory (export "memory") 4)
          (data (i32.const 250004) ${PluginQuote(descriptor)})
          (global $used (mut i32) (i32.const 0))
          (func (export "_start") (local $op i32)
            (if (global.get $used) (then unreachable))
            (global.set $used (i32.const 1))
            (i32.store (i32.const 0) (i32.const 64))
            (i32.store (i32.const 4) (i32.const 250000))
            (drop (call $read (i32.const 0) (i32.const 0) (i32.const 1) (i32.const 4)))
            (drop (call $close (i32.const 0)))
            ;; Reply to the compiler's {"abiVersion":1,"stage":"describe"}.
            (if (i32.eq (i32.load8_u (i32.const 93)) (i32.const 100)) (then
              (i32.store (i32.const 250000) (i32.const ${descriptor.size}))
              (i32.store (i32.const 0) (i32.const 250000))
              (i32.store (i32.const 4) (i32.const ${descriptor.size + 8}))))
            ;; First letter in {"stage":"..."}, after the four-byte length.
            (local.set $op (i32.load8_u (i32.const 78)))
            (if (i32.eq (local.get $op) (i32.const 108)) (then (loop $spin (br $spin))))
            (if (i32.eq (local.get $op) (i32.const 116)) (then unreachable))
            (if (i32.eq (local.get $op) (i32.const 115)) (then
              (i32.store (i32.const 4) (i32.const 65537))
              (drop (call $write (i32.const 2) (i32.const 0) (i32.const 1) (i32.const 8)))))
            (if (i32.eq (local.get $op) (i32.const 120)) (then
              (i32.store (i32.const 0) (i32.const 78))
              (i32.store (i32.const 4) (i32.const 1))
              (drop (call $write (i32.const 2) (i32.const 0) (i32.const 1) (i32.const 8)))
              (call $exit (i32.const 7))))
            (drop (call $write (i32.const 1) (i32.const 0) (i32.const 1) (i32.const 8)))
            (if (i32.eq (local.get $op) (i32.const 98)) (then
              (drop (call $write (i32.const 1) (i32.const 0) (i32.const 1) (i32.const 8)))))))
        """
    }

    private func withProbe(test: (String) -> Unit): Unit {
        if (FindWasiTool("node").isNone()) { return }
        let tool = FindWasiTool("wat2wasm") ?? FindWasiTool("wasm-tools") ?? return
        let dir = Directory.createTemp(getTempDirectory()).toString()
        try {
            let path = dir + "/probe.wasm"
            File.writeTo(dir + "/probe.wat", moduleText().toArray())
            let args = [dir + "/probe.wat", "-o", path]
            let (code, _, err) = executeWithOutput(tool, if (tool.endsWith("wasm-tools")) {
                ["parse"].concat(args)
            } else { args })
            if (code != 0) { throw IllegalStateException(String.fromUtf8(err)) }
            test(path)
        } finally {
            let _ = removeIfExists(dir, recursive: true)
        }
    }

    private func withWorker(test: (WasiRunner) -> Unit): Unit {
        withProbe({ path =>
            let runner = WasiRunner(path, wasmtime: None)
            try { test(runner) } finally { runner.close() }
        })
    }

    private func ping(runner: WasiRunner): Int64 {
        let (reply, _) = runner.invoke("on-sema", #"{"stage":"on-sema"}"#.toArray(), [])
        @Assert(reply.text("stage"), "on-sema")
        return runner.workerPid.getOrThrow()
    }

    @TestCase
    func reusesProcessWithFreshInstanceAndBinaryFrames(): Unit {
        withWorker({ runner =>
            let pid = ping(runner)
            let binary = Array<UInt8>(200000, { i => UInt8(i % 256) })
            let (reply, bytes) = runner.invoke("on-chir-pre-opt", #"{"stage":"on-chir-pre-opt"}"#.toArray(), binary)
            @Expect(reply.text("stage"), "on-chir-pre-opt")
            @Expect(bytes == binary)
            @Expect(ping(runner), pid)
            @Expect(unsafe { kill(Int32(pid), 0) }, 0)
            runner.close()
            runner.close()
            // kill(pid, 0) succeeds for zombies too.
            @Expect(unsafe { kill(Int32(pid), 0) }, -1)
        })
    }

    @TestCase
    func timeoutKillsAndReapsBeforeRespawning(): Unit {
        withWorker({ runner =>
            let pid = ping(runner)
            let start = MonoTime.now()
            let message = try {
                let _ = runner.invoke("loop", #"{"stage":"loop"}"#.toArray(), [], timeout: Duration.millisecond * 200)
                "unexpected success"
            } catch (e: IllegalStateException) { e.message }
            let elapsed = (MonoTime.now() - start).toMilliseconds()
            @Expect(message, "WASI plugin timed out after 200 ms")
            @Expect(elapsed >= 150 && elapsed < 900)
            @Expect(unsafe { kill(Int32(pid), 0) }, -1)
            @Expect(ping(runner) != pid)
        })
    }

    @TestCase
    func crashesAndMalformedRepliesAreNeverReplayed(): Unit {
        withWorker({ runner =>
            for (op in ["trap", "x", "stderr", "bad"]) {
                let pid = ping(runner)
                let message = try {
                    let _ = runner.invoke(op, "{\"stage\":\"${op}\"}".toArray(), [])
                    "unexpected success"
                } catch (e: Exception) { e.message }
                match (op) {
                    case "trap" => @Expect(message.startsWith("node WASI exited 1: ") && message.contains("unreachable"))
                    case "x" => @Expect(message, "node WASI exited 7: x")
                    case "stderr" => @Expect(message, "plugin output limit exceeded")
                    case _ => @Expect(message, "trailing plugin output")
                }
                @Expect(runner.workerPid.isNone())
                @Expect(unsafe { kill(Int32(pid), 0) }, -1)
                @Expect(ping(runner) != pid)
            }
        })
    }

    @TestCase
    func blockedWritesAndDeadWorkersAreReaped(): Unit {
        withWorker({ runner =>
            let binary = Array<UInt8>(2000000, repeat: 0)
            for (sig in [SIGSTOP, 9i32]) {
                let pid = ping(runner)
                // SIGSTOP makes even the request write exceed pipe capacity.
                @Assert(unsafe { kill(Int32(pid), sig) }, 0)
                let message = try {
                    let _ = runner.invoke("on-sema", #"{"stage":"on-sema"}"#.toArray(), binary,
                        timeout: Duration.millisecond * 300)
                    "unexpected success"
                } catch (e: Exception) { e.message }
                if (sig == SIGSTOP) {
                    @Expect(message, "WASI plugin timed out after 300 ms")
                } else {
                    @Expect(message.startsWith("node WASI exited "))
                }
                @Expect(unsafe { kill(Int32(pid), 0) }, -1)
                @Expect(ping(runner) != pid)
            }
        })
    }

    @TestCase
    func wasmtimeCommandsRemainSingleShot(): Unit {
        if (FindWasiTool("wasmtime").isNone()) { return }
        withProbe({ path =>
            let runner = WasiRunner(path)
            try {
                for (stage in ["on-parse", "on-sema"]) {
                    let (reply, _) = runner.invoke(stage, "{\"stage\":\"${stage}\"}".toArray(), [])
                    @Expect(reply.text("stage"), stage)
                    @Expect(runner.workerPid.isNone())
                }
            } finally { runner.close() }
        })
    }

    @TestCase
    func sessionSharesPathsAndReapsAllWorkersOnReloadAndClose(): Unit {
        withProbe({ path =>
            let opts = GlobalOptions()
            opts.pluginPaths.add(path)
            opts.pluginPaths.add(path)
            let other = path + ".wasm"
            File.writeTo(other, File.readFrom(path))
            opts.pluginPaths.add(other)
            let plugins = CompilerPlugins()
            let runners = ArrayList<WasiRunner>()
            let create = { file: String =>
                let runner = WasiRunner(file, wasmtime: None)
                runners.add(runner)
                runner
            }
            try {
                @Assert(plugins.load(opts, DiagnosticEngine(), makeRunner: create))
                @Assert(runners.size, 2)
                let first = ping(runners[0])
                let second = ping(runners[1])
                @Expect(first != second)
                @Assert(plugins.load(opts, DiagnosticEngine(), makeRunner: create))
                @Expect(unsafe { kill(Int32(first), 0) }, -1)
                @Expect(unsafe { kill(Int32(second), 0) }, -1)
                let third = ping(runners[2])
                let fourth = ping(runners[3])
                plugins.close()
                @Expect(unsafe { kill(Int32(third), 0) }, -1)
                @Expect(unsafe { kill(Int32(fourth), 0) }, -1)
            } finally { plugins.close() }
        })
    }

    @TestCase
    func runWasiCommandLargeStderrFailsFastWithoutTimeout(): Unit {
        let dir = Directory.createTemp(getTempDirectory()).toString()
        let req = dir + "/in"
        try {
            File.writeTo(req, Array<UInt8>())
            let input = File(req, OpenMode.Read)
            try {
                let start = MonoTime.now()
                let message = try {
                    let _ = RunWasiCommand("/bin/sh",
                        ["-c", "head -c 300000 /dev/zero >&2; printf ok"], input,
                        timeout: Duration.second * 5)
                    "unexpected success"
                } catch (e: Exception) { e.message }
                let elapsed = (MonoTime.now() - start).toMilliseconds()
                @Expect(message, "plugin output limit exceeded")
                @Expect(elapsed < 2000)
            } finally { input.close() }
        } finally { let _ = removeIfExists(dir, recursive: true) }
    }
}
