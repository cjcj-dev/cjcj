package cjcj::driver

public import cjcj::sema.NativeFFI.WasmJS.WasmJsExportRecord
internal import cjcj::sema.NativeFFI.WasmJS.{JsOperation, jsAccessor, jsIdentifier, jsInner, jsOuter, jsRelative,
    jsRequire, jsReserved, wasmJsHeader}

func jsQuote(value: String): String {
    return "\"" + value.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t") + "\""
}
