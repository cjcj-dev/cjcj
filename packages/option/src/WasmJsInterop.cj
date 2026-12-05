package cjcj::option

// The frontend resolves names after mangling. CodeGen reads this immutable snapshot
// concurrently in the split modules, and the driver publishes its matching descriptor.
public struct WasmJsBinding {
    public WasmJsBinding(public let kind: String, public let targetName: String, public let symbol: String,
        public let result: String, public let parameters: Array<String>) {}
}

public class WasmJsInterop {
    public WasmJsInterop(public let manifest: String, public let packages: Array<String>,
        public let bindings: Array<WasmJsBinding>, public let classTypes!: Array<String> = []) {}
}
