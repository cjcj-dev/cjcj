package compose_wasi

import std.env.getStdOut
import std.collection.*

foreign {
    func read(fd: Int32, data: CPointer<UInt8>, n: UIntNative): IntNative
}

private func readExactly(bytes: Array<UInt8>): Int64 {
    var pos = 0i64
    while (pos < bytes.size) {
        let handle = unsafe { acquireArrayRawData(bytes[pos..]) }
        let n = try { unsafe { read(0, handle.pointer, UIntNative(bytes.size - pos)) } }
            finally { unsafe { releaseArrayRawData(handle) } }
        if (n <= 0) { break }
        pos += Int64(n)
    }
    return pos
}

private func readField(): Array<UInt8> {
    let header = Array<UInt8>(4, repeat: 0)
    if (readExactly(header) != 4) { throw IllegalArgumentException("missing length") }
    var n = 0i64
    for (i in 0..4) { n += Int64(header[i]) << (i * 8) }
    let field = Array<UInt8>(n, repeat: 0)
    if (n > 0 && readExactly(field) != n) { throw IllegalArgumentException("truncated input") }
    return field
}

private func writeField(bytes: Array<UInt8>): Unit {
    getStdOut().write(Array<UInt8>(4, { i => UInt8((bytes.size >> (i * 8)) & 255) }))
    if (bytes.size > 0) { getStdOut().write(bytes) }
}

private func composable(call: PluginJson, key: String): Bool {
    for (name in call.list(key)) {
        if (name.stringValue() == "Composable") { return true }
    }
    return false
}

private func checkCalls(req: PluginJson): String {
    let diagnostics = ArrayList<String>()
    for (call in req.list("calls")) {
        if (composable(call, "calleeAnnotations") && !composable(call, "callerAnnotations")) {
            let callee = call.required("callee").stringValue()
            let file = PluginQuote(call.required("filePath").stringValue())
            let line = call.required("line").numberValue()
            let col = call.required("column").numberValue()
            let message = PluginQuote("non-@Composable function calls @Composable " + callee)
            diagnostics.add("{\"severity\":\"error\",\"message\":${message},\"filePath\":${file}," +
                "\"line\":${line},\"column\":${col},\"hint\":\"Annotate the caller with @Composable\"}")
        }
    }
    return "{\"diagnostics\":[" + String.join(diagnostics.toArray(), delimiter: ",") + "]}"
}

main() {
    let req = PluginJsonReader(readField()).parse()
    let chir = readField()
    let stage = req.required("stage").stringValue()
    var reply = "{}"
    if (stage == "describe") {
        reply = #"{ "id":"compose","version":"1.0","abiVersion":1,"priority":0,"stages":15 }"#
    } else {
        let options = req.required("options")
        if (options.field("mode").isSome()) { throw IllegalArgumentException("leaked metrics option") }
        if (stage == "on-parse" && options.field("generate")?.stringValue() == Some("true")) {
            reply = #"{"sources":[{"fileName":"helper.cj","source":"public func composeHelper(render: () -> Int64): Int64 { render() }"}]}"#
        } else if (stage == "on-sema") {
            reply = checkCalls(req)
        } else if (stage.startsWith("on-chir-")) {
            if (chir.size < 8 || String.fromUtf8(chir[4..8]) != "CR01") {
                throw IllegalArgumentException("missing CR01 payload")
            }
            let phase = if (stage == "on-chir-pre-opt") { "pre" } else { "post" }
            reply = "{\"diagnostics\":[{\"severity\":\"note\",\"message\":\"${phase}\"}]}"
        }
    }
    writeField(reply.toArray())
    // Exercise replacement and preservation on separate hooks.
    writeField(if (stage == "on-chir-pre-opt") { chir } else { Array<UInt8>() })
    getStdOut().flush()
}
