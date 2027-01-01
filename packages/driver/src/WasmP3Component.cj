package cjcj::driver

import std.collection.*
import std.fs.*
import std.process.{execute, executeWithOutput}
import cjcj::incremental_compilation.AtomicWriteBytes

/**
 * WASI 0.3 component encoding.
 *
 * wasm-tools 1.217 encodes everything a core module needs from WASI 0.2 (wasi-libc imports 0.2 sockets and the
 * Preview 1 adapter), but knows nothing about Component Model async. The driver therefore gives it a placeholder
 * adapter for cjcj:wasip3/async. EncodeP3Component swaps the placeholder for a table of trampolines and appends
 * the 0.3 imports, canonical async built-ins and async lifts. Appending keeps all existing indices valid.
 */
let P3_RUN_INTERFACE: String = "wasi:cli/run@0.3.0"
let P3_CLOCK_INTERFACE: String = "wasi:clocks/monotonic-clock@0.3.0"
let P3_SOCKETS_TYPES_INTERFACE: String = "wasi:sockets/types@0.3.0"
let P3_SOCKETS_LOOKUP_INTERFACE: String = "wasi:sockets/ip-name-lookup@0.3.0"
let P3_HTTP_TYPES_INTERFACE: String = "wasi:http/types@0.3.0"
let P3_HTTP_CLIENT_INTERFACE: String = "wasi:http/client@0.3.0"

public class WasmP3Error <: Exception {
    public init(message: String) { super(message) }
}

/**
 * Turns a WASI 0.2 component encoded with the placeholder adapter into a WASI 0.3 component.
 * customAdapter marks an explicit --wasm-adapter, which must supply wasi:cli/run itself.
 */
func EncodeP3Component(base: Array<UInt8>, command: Bool, exports: ArrayList<WitExport>,
    customAdapter!: Bool = false): Array<UInt8> {
    let encoder = P3ComponentEncoder()
    encoder.LoadBase(base)
    if (command && customAdapter && !encoder.HasRun()) {
        throw WasmP3Error("wasm32-wasip3 executable must export wasi:cli/run (check --wasm-adapter)")
    }
    encoder.WireAsyncImports()
    encoder.WireSocketsImports()
    encoder.WireHttpImports()
    if (command) { encoder.ExportRun() }
    encoder.ExportFunctions(exports)
    return encoder.Finish()
}

// Every section, including those of nested binaries, must be known and end inside its parent.
private func CheckP3Sections(data: Array<UInt8>): Unit {
    let reader = ReadWasmHeader(data, COMPONENT_HEADER, "WebAssembly component")
    while (!reader.AtEnd()) {
        let id = reader.Byte()
        let body = reader.Take(reader.Unsigned())
        if (id == 1) { CoreSurface.Parse(body) }
        if (id == 4) { CheckP3Sections(body) }
        if (id > 11) { throw WasmP3Error("unsupported component section " + id.toString()) }
    }
}

/**
 * Checks the structure of a finished component. customRun accepts any version of wasi:cli/run, since an explicit
 * adapter or WIT world may bring its own.
 */
func ValidateWasiP3Component(data: Array<UInt8>, command!: Bool = true, customRun!: Bool = false): Unit {
    CheckP3Sections(data)
    let component = P3ComponentEncoder()
    component.LoadBase(data)
    let run = component.HasRun(anyVersion: customRun)
    if (command && !run) { throw WasmP3Error("the WASI component does not export " + P3_RUN_INTERFACE) }
}

// Tries a component with an async function type and waitable-set.new instead of guessing from the version.
// Only exit code 1 with an unsupported-async parse/feature diagnostic is treated as confirmed lack of WASI 0.3
// support; launch, I/O, signal or other exit-1 operational failures propagate and fail closed.
func IsUnsupportedP3ProbeDiagnostic(stderr: String): Bool {
    let msg = stderr.trimAscii()
    return msg.startsWith("error: invalid leading byte (0x43) for component defined type") ||
        msg.startsWith("error: component model async") ||
        msg.startsWith("error: unknown canonical option") ||
        msg.startsWith("error: invalid canonical function")
}

func SupportsP3Async(wasmTools: String, probe: String, env: HashMap<String, String>): Bool {
    let component = WasmWriter().Bytes(COMPONENT_HEADER).Section(7, WasmWriter().Bytes([1, 0x43, 0, 1, 0]))
        .Section(8, WasmWriter().Bytes([1, 0x1f])).ToArray()
    File.writeTo(probe, component)
    let (rc, _, errBytes) = executeWithOutput(wasmTools, ["validate", "--features", "all", probe], environment: env)
    if (rc == 0) { return true }
    let errText = String.fromUtf8(errBytes)
    if (rc == 1 && IsUnsupportedP3ProbeDiagnostic(errText)) { return false }
    let detail = errText.trimAscii()
    let suffix = if (detail.isEmpty()) { "" } else { ": " + detail }
    throw WasmP3Error("wasm-tools capability probe failed with exit code " + rc.toString() + suffix)
}

// Runs wasm-tools on the finished component if it supports WASI 0.3. The bundled 1.217 does not.
func ValidateWithWasmTools(wasmTools: String, data: Array<UInt8>, file: String, env: HashMap<String, String>): Bool {
    if (!SupportsP3Async(wasmTools, file, env)) { return true }
    File.writeTo(file, data)
    return execute(wasmTools, ["validate", "--features", "all", file], environment: env) == 0
}

// Encodes, validates and only then replaces output. Any failure leaves an existing output untouched.
func PublishP3Component(base: Array<UInt8>, output: String, command: Bool, exports: ArrayList<WitExport>,
    customAdapter!: Bool = false, customRun!: Bool = false,
    validate!: (Array<UInt8>) -> Bool = { _: Array<UInt8> => true }): Bool {
    try {
        let component = EncodeP3Component(base, command, exports, customAdapter: customAdapter)
        ValidateWasiP3Component(component, command: command, customRun: customAdapter || customRun)
        if (!validate(component)) {
            eprintln("error: wasm-tools rejected WASI component " + output)
            return false
        }
        if (AtomicWriteBytes(output, component)) { return true }
        eprintln("error: cannot publish WASI component " + output)
    } catch (e: Exception) {
        eprintln("error: " + e.message)
    }
    return false
}
