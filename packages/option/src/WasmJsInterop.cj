package cjcj::option

import std.collection.*

// The frontend resolves names after mangling. CodeGen reads this immutable snapshot
// concurrently in the split modules, and the driver publishes its matching descriptor.
// suspends marks a WebAssembly.Suspending import or an export the adapter wraps in promising.
public struct WasmJsBinding {
    public WasmJsBinding(public let kind: String, public let targetName: String, public let symbol: String,
        public let result: String, public let parameters: Array<String>, public let suspends!: Bool = false) {}
}

public class WasmJsInterop {
    public WasmJsInterop(public let manifest: String, public let packages: Array<String>,
        public let bindings: Array<WasmJsBinding>, public let classTypes!: Array<String> = []) {}

    // CodeGen references these functions only after package optimization, so nothing in the package uses them yet.
    public func TargetNames(): HashSet<String> {
        return HashSet<String>(bindings.map { b => b.targetName })
    }
}
