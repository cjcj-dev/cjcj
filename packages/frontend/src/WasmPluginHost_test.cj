package cjcj::frontend

import std.unittest.*
import std.collection.ArrayList
@When[os == "Linux" || os == "macOS"]
import std.fs.{File, OpenMode}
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
