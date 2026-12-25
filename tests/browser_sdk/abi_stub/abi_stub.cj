// ABI v1 conformance stub for cjc-compiler.wasm. It is NOT a compiler: it implements the exact
// @JSExport surface the SDK expects (version/vfsWrite/vfsRemove/vfsList/compile/takeArtifact) so the
// String / Array<UInt8> marshalling and the loader path can be tested with a real wasm32-js glue.
package cjc_abi_stub

import std.collection.*

var files: HashMap<String, Array<UInt8>> = HashMap<String, Array<UInt8>>()
var lastWasm: Array<UInt8> = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]

@JSExport public func version(): String {
    "{\"abi\":1,\"name\":\"abi-stub\",\"cjc\":\"stub\",\"target\":\"wasm32-js\",\"flags\":{}}"
}

@JSExport public func vfsWrite(path: String, bytes: Array<UInt8>): Unit {
    files[path] = bytes
}

@JSExport public func vfsRemove(path: String): Bool {
    match (files.remove(path)) {
        case Some(_) => true
        case None => false
    }
}

// "path:size:checksum;" for every file, sorted by path
@JSExport public func vfsList(prefix: String): String {
    let keys = ArrayList<String>()
    for ((k, _) in files) { if (k.startsWith(prefix)) { keys.add(k) } }
    keys.sortBy(stable: false, comparator: { a, b => a.compare(b) })
    let sb = StringBuilder()
    for (k in keys) {
        var sum: Int64 = 0
        for (b in files[k]) { sum = (sum * 31 + Int64(b)) % 1000000007 }
        sb.append("${k}:${files[k].size}:${sum};")
    }
    return sb.toString()
}

@JSExport public func compile(requestJson: String): String {
    if (requestJson.contains("__SYNTAX_ERROR__")) {
        return "{\"ok\":false,\"diagnostics\":[{\"severity\":\"error\",\"file\":\"main.cj\",\"line\":1,\"column\":1,\"code\":\"E0001\",\"message\":\"stub diagnostic\"}],\"stats\":{}}"
    }
    return "{\"ok\":true,\"diagnostics\":[],\"stats\":{\"echoBytes\":${requestJson.size}},\"jsGlue\":null}"
}

@JSExport public func takeArtifact(name: String): Array<UInt8> {
    if (name == "wasm") { return lastWasm }
    return Array<UInt8>()
}
