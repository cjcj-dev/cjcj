package cjcj::driver

public import cjcj::sema.NativeFFI.WasmJS.WasmJsExportRecord
internal import cjcj::sema.NativeFFI.WasmJS.{JsOperation, jsAccessor, jsInner, jsOuter, jsRelative,
    jsRequire, jsReserved, wasmJsHeader}

func jsQuote(value: String): String {
    return "\"" + value.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t") + "\""
}

// A Worker join may suspend the core call before it returns a Future or JSPromise handle.
func jsCoreSuspends(api: WasmJsExportRecord, f: JsOperation): Bool {
    if (jsOuter(f.result) == "Async") { return true }
    return api.features.contains("threads") && (api.features.contains("jspi") || api.features.contains("stack-switching")) &&
        (f.op == "func" || (["method", "static-method"].contains(f.op) &&
            api.types.get(f.owner).map({ r => r[0] }) == Some("export-class")))
}

func jsTransportResult(api: WasmJsExportRecord, f: JsOperation): String {
    let result = api.resolveType(f.result)
    return if (jsOuter(result) == "Async") { jsInner(result) } else { result }
}

// The public signature has one Promise even when both the call and its result are asynchronous.
func jsAdapterResult(api: WasmJsExportRecord, f: JsOperation): String {
    let result = jsTransportResult(api, f)
    if (jsCoreSuspends(api, f) && !["Future", "JSPromise"].contains(jsOuter(result))) {
        return "Async<" + result + ">"
    }
    return result
}
