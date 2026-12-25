package cjcj::driver

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// A core module with memory, _start and async-add(i32, i32) -> i32 that imports the given async functions.
private func P3TestCore(imports: Array<(String, String, String)>): Array<UInt8> {
    let types = WasmWriter().Unsigned(imports.size + 2)
    let importItems = WasmWriter().Unsigned(imports.size)
    for (i in 0..imports.size) {
        types.Bytes(CoreFuncType(imports[i][1], imports[i][2]).ToArray())
        importItems.Name(P3_ASYNC_MODULE).Name(imports[i][0]).Byte(0).Unsigned(i)
    }
    types.Bytes(CoreFuncType("", "").ToArray()).Bytes(CoreFuncType("ii", "i").ToArray())
    let exports = WasmWriter().Unsigned(3).Name("memory").Byte(2).Unsigned(0).Name("_start").Byte(0)
        .Unsigned(imports.size).Name("async-add").Byte(0).Unsigned(imports.size + 1)
    let code = WasmWriter().Unsigned(2).Sized(WasmWriter().Bytes([0, 0x0b]))
        .Sized(WasmWriter().Bytes([0, 0x20, 0, 0x20, 1, 0x6a, 0x0b]))
    return WasmWriter().Bytes(CORE_HEADER).Section(1, types).Section(2, importItems)
        .Section(3, WasmWriter().Unsigned(2).Unsigned(imports.size).Unsigned(imports.size + 1))
        .Section(5, WasmWriter().Bytes([1, 0, 1])).Section(7, exports).Section(10, code).ToArray()
}

private func P3TestBase(imports: Array<(String, String, String)>): Array<UInt8> {
    return WasmWriter().Bytes(COMPONENT_HEADER).Section(1, WasmWriter().Bytes(P3TestCore(imports)))
        .Section(1, WasmWriter().Bytes(P3AsyncModule(placeholder: true)))
        .Section(2, WasmWriter().Unsigned(2).Bytes([0, 1, 0]).Bytes([0, 0, 1]).Name(P3_ASYNC_MODULE).Bytes([0x12, 0]))
        .ToArray()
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
}
