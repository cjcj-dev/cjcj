package cjcj::frontend

import std.unittest.*
import std.collection.ArrayList
import std.unittest.testmacro.*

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
