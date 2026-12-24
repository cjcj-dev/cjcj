package cjcj::driver

public import cjcj::sema.NativeFFI.WasmJS.WasmJsExportRecord
internal import cjcj::sema.NativeFFI.WasmJS.{JsOperation, jsAccessor, jsInner, jsOuter, jsRelative,
    jsRequire, jsReserved, wasmJsHeader}

func jsQuote(value: String): String {
    return "\"" + value.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t") + "\""
}

// A Worker join can suspend a threaded export even without an async provider.
// Keep the public promise contract the same on window, worker and Node hosts.
func jsAdapterResult(api: WasmJsExportRecord, f: JsOperation): String {
    let result = api.resolveType(f.result)
    if (api.features.contains("threads") && (api.features.contains("jspi") || api.features.contains("stack-switching")) &&
        (f.op == "func" || (["method", "static-method"].contains(f.op) &&
            api.types.get(f.owner).map({ r => r[0] }) == Some("export-class"))) &&
        !["Async", "Future", "JSPromise"].contains(jsOuter(result))) {
        return "Async<" + result + ">"
    }
    return result
}
