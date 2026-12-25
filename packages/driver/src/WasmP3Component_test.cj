package cjcj::driver

import std.collection.*
import std.env.getVariable
import std.fs.*
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

// A core module with memory, _start and async-add(params) -> i32 that imports the given async functions.
private func P3TestCore(imports: Array<(String, String, String)>, params!: String = "ii"): Array<UInt8> {
    let types = WasmWriter().Unsigned(imports.size + 2)
    let importItems = WasmWriter().Unsigned(imports.size)
    for (i in 0..imports.size) {
        types.Bytes(CoreFuncType(imports[i][1], imports[i][2]).ToArray())
        importItems.Name(P3_ASYNC_MODULE).Name(imports[i][0]).Byte(0).Unsigned(i)
    }
    types.Bytes(CoreFuncType("", "").ToArray()).Bytes(CoreFuncType(params, "i").ToArray())
    let exports = WasmWriter().Unsigned(3).Name("memory").Byte(2).Unsigned(0).Name("_start").Byte(0)
        .Unsigned(imports.size).Name("async-add").Byte(0).Unsigned(imports.size + 1)
    let code = WasmWriter().Unsigned(2).Sized(WasmWriter().Bytes([0, 0x0b]))
        .Sized(WasmWriter().Bytes([0, 0x20, 0, 0x20, 1, 0x6a, 0x0b]))
    return WasmWriter().Bytes(CORE_HEADER).Section(1, types).Section(2, importItems)
        .Section(3, WasmWriter().Unsigned(2).Unsigned(imports.size).Unsigned(imports.size + 1))
        .Section(5, WasmWriter().Bytes([1, 0, 1])).Section(7, exports).Section(10, code).ToArray()
}

// padding adds that many component types before anything the encoder defines.
private func P3TestBase(imports: Array<(String, String, String)>, params!: String = "ii",
    padding!: Int64 = 0): Array<UInt8> {
    let base = WasmWriter().Bytes(COMPONENT_HEADER).Section(1, WasmWriter().Bytes(P3TestCore(imports, params: params)))
        .Section(1, WasmWriter().Bytes(P3AsyncModule(placeholder: true)))
        .Section(2, WasmWriter().Unsigned(2).Bytes([0, 1, 0]).Bytes([0, 0, 1]).Name(P3_ASYNC_MODULE).Bytes([0x12, 0]))
    for (_ in 0..padding) { base.Section(7, WasmWriter().Bytes([1, 0x6a, 0, 0])) }
    return base.ToArray()
}

// $WASMTIME, or the default per-user installation. Hosts without Wasmtime only check the emitted bytes.
private func Wasmtime(): ?String {
    if (let Some(path) <- getVariable("WASMTIME")) { return path }
    let path = (getVariable("HOME") ?? "") + "/.local/wasmtime/wasmtime"
    return if (exists(path)) { path } else { None }
}

private func ExpectWasmtimeAccepts(component: Array<UInt8>): Unit {
    let wasmtime = Wasmtime() ?? return
    let root = Directory.createTemp(".")
    try {
        let input = root.join("input.wasm")
        File.writeTo(input, component)
        let (rc, _, stderr) = executeWithOutput(wasmtime, ["compile", "-W", "component-model-async=y",
            input.toString(), "-o", root.join("output.cwasm").toString()])
        if (rc != 0) { println(String.fromUtf8(stderr)) }
        @Expect(rc, 0)
    } finally { remove(root, recursive: true) }
}

private func P3Fails(message: String, action: () -> Unit): Bool {
    try { action() } catch (e: WasmP3Error) {
        if (e.message.contains(message)) { return true }
        println("Expected ${message}, received ${e.message}")
    }
    return false
}

private func AsyncAdd(count: Int64): ArrayList<WitExport> {
    let params = Array<(String, String)>(count, { i => ("p${i}", "u32") })
    return ArrayList<WitExport>([WitExport("async-add", true, params, "u32")])
}

private func Occurrences(data: Array<UInt8>, part: Array<UInt8>): Int64 {
    var count = 0
    for (i in 0..=data.size - part.size where data[i..i + part.size] == part) { count++ }
    return count
}

@Test
class WasmP3ComponentTest {
    @TestCase
    func AsyncBuiltinsAndCommand(): Unit {
        let base = P3TestBase([("waitable-set-new", "", "i"), ("monotonic-wait-for", "l", "i"),
            ("stream-u8-read", "iii", "i"), ("future-u32-write", "ii", "i")])
        let exports = WitWorldParser("world w { export async-add: async func(a: u32, b: u32) -> u32; }").Exports("w")
        let component = EncodeP3Component(base, true, exports)
        for (name in [P3_RUN_INTERFACE, P3_CLOCK_INTERFACE, P3_TABLE]) {
            @Expect(Occurrences(component, name.toArray()) > 0)
        }
        // Single-item canon sections: waitable-set.new, async stream.read (type 1) and async future.write (type 2).
        @Expect(Occurrences(component, [8, 2, 1, 0x1f]), 1)
        @Expect(Occurrences(component, [8, 7, 1, 0x0f, 1, 2, 6, 3, 0]), 1)
        @Expect(Occurrences(component, [8, 7, 1, 0x17, 2, 2, 6, 3, 0]), 1)
        // async func(a: u32, b: u32) -> u32
        @Expect(Occurrences(component, [0x43, 2, 1, 0x61, 0x79, 1, 0x62, 0x79, 0, 0x79]), 1)
        // The result is itself well formed and exports the command entry point.
        let reader = P3ComponentEncoder()
        reader.LoadBase(component)
        @Expect(reader.HasRun())
    }

    @TestCase
    func PlainReactorKeepsTheBase(): Unit {
        let component = EncodeP3Component(P3TestBase([]), false, ArrayList<WitExport>())
        @Expect(Occurrences(component, P3_RUN_INTERFACE.toArray()), 0)
        @Expect(Occurrences(component, P3_CLOCK_INTERFACE.toArray()), 0)
    }

    @TestCase
    func RejectsInvalidInputs(): Unit {
        let none = ArrayList<WitExport>()
        for (item in [("unknown", "", "i"), ("waitable-set-new", "i", "i")]) {
            @ExpectThrows[WasmP3Error](EncodeP3Component(P3TestBase([item]), false, none))
        }
        @ExpectThrows[WasmP3Error](EncodeP3Component(P3TestBase([]), true, none, customAdapter: true))
        @ExpectThrows[WasmP3Error](EncodeP3Component(P3TestCore([]), true, none))
        let base = P3TestBase([])
        @ExpectThrows[WasmP3Error](EncodeP3Component(base[0..base.size - 1], true, none))
        for (function in ["missing: func()", "async-add: func(a: u32) -> u32", "async-add: func(a: u64, b: u32) -> u32"]) {
            let exports = WitWorldParser("world w { export ${function}; }").Exports("")
            @ExpectThrows[WasmP3Error](EncodeP3Component(base, false, exports))
        }
    }

    @TestCase
    func WitWorlds(): Unit {
        let text = "package a:b;\n// world no { export x: async func(); }\n/* /* nested */ stream<u8> */\n" +
            "world one { export %ping: func() -> u32; }\nworld two { export run: async func(how-long: u64,); }\n"
        @Expect(WitUsesAsync(text))
        @Expect(WitUsesAsync("world w { export async-ping: func(); } // async func"), false)
        @Expect(WitUsesAsync("interface i { f: func(s: stream<u8>); }"))
        let one = WitWorldParser(text).Exports("one")
        @Assert(one.size, 1)
        @Expect(one[0].name, "ping")
        @Expect(one[0].isAsync, false)
        @Expect(one[0].result, "u32")
        let two = WitWorldParser(text).Exports("two")
        @Assert(two.size, 1)
        @Expect(two[0].isAsync)
        @Expect(two[0].params[0][0], "how-long")
        for (world in ["", "no"]) { @ExpectThrows[WasmP3Error](WitWorldParser(text).Exports(world)) }
        for (item in ["import wasi:clocks/monotonic-clock@0.3.0", "export f: func(s: string)", "export f: func("]) {
            @ExpectThrows[WasmP3Error](WitWorldParser("world w { ${item}; }").Exports("w"))
        }
    }

    @TestCase
    func ValueTypeIndicesAreSigned(): Unit {
        let encodings: Array<(Int64, Array<UInt8>)> = [(0, [0]), (63, [0x3f]), (64, [0xc0, 0]), (127, [0xff, 0]),
            (128, [0x80, 1]), (8191, [0xff, 0x3f]), (8192, [0x80, 0xc0, 0])]
        for ((index, bytes) in encodings) {
            @Expect(WriteSleb33(WasmWriter(), index).ToArray(), bytes)
        }
        let none = ArrayList<WitExport>()
        // Type 64 is the task.return result of the generated entry point.
        let taskReturn = EncodeP3Component(P3TestBase([], padding: 64), true, none)
        @Expect(Occurrences(taskReturn, [9, 0, 0xc0, 0, 0]), 1)
        ExpectWasmtimeAccepts(taskReturn)
        // One type earlier, it is the result of async func() -> result.
        let run = EncodeP3Component(P3TestBase([], padding: 63), true, none)
        @Expect(Occurrences(run, [0x43, 0, 0, 0xc0, 0]), 1)
        ExpectWasmtimeAccepts(run)
    }

    @TestCase
    func FlatParameterLimit(): Unit {
        let sixteen = EncodeP3Component(P3TestBase([], params: "i" * 16), true, AsyncAdd(16))
        ValidateWasiP3Component(sixteen)
        ExpectWasmtimeAccepts(sixteen)
        @Expect(P3Fails("at most 16 flat parameters supported for direct async lift", { =>
            EncodeP3Component(P3TestBase([], params: "i" * 17), true, AsyncAdd(17))
        }))
    }

    @TestCase
    func AllAsyncBuiltins(): Unit {
        @Expect(P3_ASYNC_FUNCS.size, 24)
        let all = EncodeP3Component(P3TestBase(P3_ASYNC_FUNCS), true, AsyncAdd(2))
        ValidateWasiP3Component(all)
        ExpectWasmtimeAccepts(all)
        for (item in P3_ASYNC_FUNCS) {
            let single = EncodeP3Component(P3TestBase([item]), true, AsyncAdd(2))
            ValidateWasiP3Component(single)
            ExpectWasmtimeAccepts(single)
        }
    }

    @TestCase
    func CancelBuiltins(): Unit {
        // The stream is type 0 and the future type 1. The last byte selects the synchronous form.
        let sections: Array<Array<UInt8>> = [[8, 4, 1, 0x11, 0, 0], [8, 4, 1, 0x12, 0, 0], [8, 4, 1, 0x18, 1, 0],
            [8, 4, 1, 0x19, 1, 0]]
        let component = EncodeP3Component(P3TestBase([("stream-u8-cancel-read", "i", "i"),
            ("stream-u8-cancel-write", "i", "i"), ("future-u32-cancel-read", "i", "i"),
            ("future-u32-cancel-write", "i", "i")]), true, AsyncAdd(2))
        for (section in sections) { @Expect(Occurrences(component, section), 1) }
        ExpectWasmtimeAccepts(component)
        let unused = EncodeP3Component(P3TestBase([("stream-u8-new", "", "l")]), true, AsyncAdd(2))
        for (section in sections) { @Expect(Occurrences(unused, section), 0) }
    }

    @TestCase
    func RejectsAmbiguousWit(): Unit {
        for ((text, message) in [
            ("world w { export f: async func(); export f: func(); }", "duplicate export 'f'"),
            ("world w { export f: async func(); export %F: func(); }", "duplicate export 'F'"),
            ("world w { export f: async func(a: u32, a: u64); }", "duplicate parameter of 'f' 'a'"),
            ("world w { export f: async func(); } world w { export g: async func(); }", "duplicate world 'w'"),
            ("world w { export f: async func(); } /* open", "unterminated block comment"),
            ("world w { export f: async func(); } /* outer /* inner */", "unterminated block comment")
        ]) {
            @Expect(P3Fails(message, { => WitWorldParser(text).Exports("w") }))
        }
        // The same names in different worlds and functions are fine, and so is a closed nested comment.
        let text = "/* /* */ */ world a { export f: async func(x: u32); export g: func(x: u32); }" +
            "world b { export f: async func(); }"
        @Expect(WitWorldParser(text).Exports("a").size, 2)
        @Expect(WitWorldParser(text).Exports("b").size, 1)
    }

    @TestCase
    func ReadWitChecksEachFile(): Unit {
        let root = Directory.createTemp(".")
        try {
            File.writeTo(root.join("a.wit"), "world w { export f: async func(); } /* open".toArray())
            File.writeTo(root.join("b.wit"), "*/ world v {}".toArray())
            @Expect(P3Fails("unterminated block comment", { => ReadWit(root.toString()) }))
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func StructuralValidation(): Unit {
        let good = EncodeP3Component(P3TestBase([("waitable-set-new", "", "i")]), true, AsyncAdd(2))
        ValidateWasiP3Component(good)
        let reactor = EncodeP3Component(P3TestBase([]), false, ArrayList<WitExport>())
        ValidateWasiP3Component(reactor, command: false)
        @Expect(P3Fails("does not export wasi:cli/run@0.3.0", { => ValidateWasiP3Component(reactor) }))
        @Expect(P3Fails("not a WebAssembly component", { => ValidateWasiP3Component(P3TestCore([])) }))
        @Expect(P3Fails("not a WebAssembly component", { => ValidateWasiP3Component([]) }))
        // Trailing garbage, a section past the end, an oversized LEB128, an unknown section, bytes after the last item
        // and an export of a missing function.
        let tails: Array<Array<UInt8>> = [[0], [0, 5, 1], [0, 0x80, 0x80, 0x80, 0x80, 0x10],
            [0, 0x80, 0x80, 0x80, 0x80, 0x80, 0], [12, 1, 0], [8, 3, 1, 0x1f, 0], [11, 7, 1, 0, 1, 0x7a, 1, 0x7f, 0]]
        for (tail in tails) {
            @Expect(P3Fails("", { => ValidateWasiP3Component(WasmWriter().Bytes(good).Bytes(tail).ToArray()) }))
        }
        // The run export is the last section, so no prefix is valid.
        let plain = EncodeP3Component(P3TestBase([]), true, ArrayList<WitExport>())
        ValidateWasiP3Component(plain)
        for (size in 0..plain.size) {
            @Expect(P3Fails("", { => ValidateWasiP3Component(plain[0..size]) }))
        }
        // An adapter may bring its own version of wasi:cli/run.
        let old = WasmWriter().Bytes(reactor).Section(5, WasmWriter().Bytes([1, 1, 0]))
            .Section(11, WasmWriter().Unsigned(1).ExternName("wasi:cli/run@0.2.3").Bytes([5, 0, 0])).ToArray()
        ValidateWasiP3Component(old, customRun: true)
        @Expect(P3Fails("does not export", { => ValidateWasiP3Component(old) }))
    }

    @TestCase
    func FailedPublishKeepsOutput(): Unit {
        let root = Directory.createTemp(".")
        try {
            let output = root.join("app.wasm").toString()
            let prior = "prior output".toArray()
            File.writeTo(output, prior)
            let base = P3TestBase([])
            // The transform rejects 17 parameters.
            @Expect(PublishP3Component(P3TestBase([], params: "i" * 17), output, true, AsyncAdd(17)), false)
            @Expect(File.readFrom(output), prior)
            // Duplicate exports pass the transform, so only the final validation can catch them.
            let twice = ArrayList<WitExport>([AsyncAdd(2)[0], AsyncAdd(2)[0]])
            @Expect(EncodeP3Component(base, true, twice).size > base.size)
            @Expect(PublishP3Component(base, output, true, twice), false)
            @Expect(File.readFrom(output), prior)
            @Expect(PublishP3Component(base, output, true, AsyncAdd(2), validate: { _ => false }), false)
            @Expect(File.readFrom(output), prior)
            @Expect(PublishP3Component(base, output, true, AsyncAdd(2)))
            @Expect(File.readFrom(output), EncodeP3Component(base, true, AsyncAdd(2)))
        } finally { remove(root, recursive: true) }
    }
}

@When[os == "Linux"]
@Test
class WasmP3ExternalValidationTest {
    @TestCase
    func ExternalValidation(): Unit {
        let root = Directory.createTemp(".")
        try {
            let file = root.join("check.wasm").toString()
            let env = HashMap<String, String>()
            let tool = { name: String, body: String =>
                let path = root.join(name).toString()
                File.writeTo(path, ("#!/bin/sh\n" + body + "\n").toArray())
                @Assert(executeWithOutput("chmod", ["+x", path])[0], 0)
                path
            }
            let component = EncodeP3Component(P3TestBase([]), true, AsyncAdd(2))
            // The probe is far smaller than any real component.
            let arguments = "[ \"$1 $2 $3\" = 'validate --features all' ] || exit 2\n"
            let rejects = tool("rejects", arguments + "[ $(/usr/bin/wc -c < \"$4\") -lt 64 ]")
            let accepts = tool("accepts", arguments + "exit 0")
            let old = tool("old", "echo 'error: invalid leading byte (0x43) for component defined type (at offset 0xb)' >&2; exit 1")
            let readErr = tool("read-err", "echo \"error: failed to read from '/tmp/component-model-async/check.wasm'\" >&2; exit 1")
            let openErr = tool("open-err", "echo \"error: failed to open /tmp/invalid canonical function/check.wasm\" >&2; exit 1")
            let crashed = tool("crashed", "exit 134")
            @Expect(SupportsP3Async(accepts, file, env))
            @Expect(SupportsP3Async(old, file, env), false)
            @Expect(ValidateWithWasmTools(accepts, component, file, env))
            @Expect(File.readFrom(file), component)
            @Expect(ValidateWithWasmTools(old, component, file, env))
            @Expect(ValidateWithWasmTools(rejects, component, file, env), false)
            let output = root.join("app.wasm").toString()
            File.writeTo(output, "prior".toArray())
            @Expect(PublishP3Component(P3TestBase([]), output, true, AsyncAdd(2),
                validate: { data => ValidateWithWasmTools(rejects, data, file, env) }), false)
            @Expect(File.readFrom(output), "prior".toArray())
            // Operational probe failures (missing tool, exit-1 I/O error, abnormal exit, bad probe path) fail closed.
            @Expect(PublishP3Component(P3TestBase([]), output, true, AsyncAdd(2),
                validate: { data => ValidateWithWasmTools(root.join("missing").toString(), data, file, env) }), false)
            @Expect(File.readFrom(output), "prior".toArray())
            @Expect(PublishP3Component(P3TestBase([]), output, true, AsyncAdd(2),
                validate: { data => ValidateWithWasmTools(readErr, data, file, env) }), false)
            @Expect(File.readFrom(output), "prior".toArray())
            @Expect(PublishP3Component(P3TestBase([]), output, true, AsyncAdd(2),
                validate: { data => ValidateWithWasmTools(openErr, data, file, env) }), false)
            @Expect(File.readFrom(output), "prior".toArray())
            @Expect(PublishP3Component(P3TestBase([]), output, true, AsyncAdd(2),
                validate: { data => ValidateWithWasmTools(crashed, data, file, env) }), false)
            @Expect(File.readFrom(output), "prior".toArray())
            @Expect(PublishP3Component(P3TestBase([]), output, true, AsyncAdd(2),
                validate: { data => ValidateWithWasmTools(accepts, data, root.join("no-dir/probe.wasm").toString(), env) }), false)
            @Expect(File.readFrom(output), "prior".toArray())
            // The probe itself has to be a valid component.
            @Expect(SupportsP3Async(accepts, file, env))
            ExpectWasmtimeAccepts(File.readFrom(file))
        } finally { remove(root, recursive: true) }
    }
}
