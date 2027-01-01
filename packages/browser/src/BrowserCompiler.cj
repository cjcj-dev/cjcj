// Browser-side Cangjie compiler entrypoint compiled to wasm32-js with all
// JS/Wasm flags enabled. Exposes ABI v1 over @JSExport:
//   version(), vfsWrite(path, bytes), vfsRemove(path), vfsList(prefix),
//   compile(requestJson), takeArtifact(name)
package cjcj::browser

import std.collection.*
import std.convert.*
import std.time.MonoTime
import cjcj::basic.{
    OptRemarks, TimeTrace, VfsList, VfsNormalize, VfsReadFile, VfsRemovePath, VfsSetCwd, VfsWriteFile
}
import cjcj::chir.{ArenaNoHeapAllocChecker, ArenaNoWriteBarrierRecChecker, LocalLoweringTargetChecker}
import cjcj::codegen.{
    ClearPackageModules, GenPackageModules as CodegenGenPackageModules, SavePackageModule
}
import cjcj::frontend.{
    CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine, GenWithLocalLoweringDiagnostics, RunCompileStages
}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{GlobalOptions, MaybeUInt64}
import cjcj::sema.OverrideFunctionResolver
import cjcj::sema.NativeFFI.WasmJS.{WasmJsAdapterGenerator, WasmJsExportRecord, wasmJsHeader}
import cjcj::wasmemit.{EmitChirPackageToWasm, WasmEmitOptions}

private var lastWasmArtifact: Array<UInt8> = Array<UInt8>()
private var lastMjsArtifact: String = ""
private var lastLlArtifact: Array<UInt8> = Array<UInt8>()
private var floatLiteralError: Option<String> = None

// Pure-Cangjie replacements for the 3 tiny C shim helpers used by basic/utils/chir
@When[os == "JS"]
@C
public func CjcjCangjieVersion(): CString {
    return unsafe { LibC.mallocCString("0.0.8 (cjcj-browser)") }
}

@When[os == "JS"]
@C
public func CJCJ_ReleaseFreeHeap(_: UIntNative): UIntNative {
    return 0
}

@When[os == "JS"]
@C
public func CJSelfhostStrtoldToFloat32(value: CString): Float64 {
    parseBrowserFloat32(if (value.isNull()) { "" } else { value.toString() })
}

func parseBrowserFloat32(literal: String): Float64 {
    let number = if (literal.endsWith("f32")) { literal[..literal.size - 3] } else { literal }
    if (let Some(value) <- Float32.tryParse(number)) {
        if (!value.isNaN() && !value.isInf()) { return Float64(value) }
    }
    // The C callback cannot propagate an exception. Fail this compilation at the stage boundary.
    if (floatLiteralError.isNone()) { floatLiteralError = "Invalid Float32 literal '${literal}'" }
    return Float64.NaN
}

func takeFloatLiteralError(): Option<String> {
    let error = floatLiteralError
    floatLiteralError = None
    return error
}

// ---- Public ABI v1 (@JSExport on wasm32-js) --------------------------------

@When[os == "JS"]
@JSExport
public func version(): String { browserVersionImpl() }

@When[os != "JS"]
public func version(): String { browserVersionImpl() }

@When[os == "JS"]
@JSExport
public func vfsWrite(path: String, bytes: Array<UInt8>): Unit { VfsWriteFile(path, bytes) }

@When[os != "JS"]
public func vfsWrite(path: String, bytes: Array<UInt8>): Unit { VfsWriteFile(path, bytes) }

@When[os == "JS"]
@JSExport
public func vfsRemove(path: String): Bool { VfsRemovePath(path) }

@When[os != "JS"]
public func vfsRemove(path: String): Bool { VfsRemovePath(path) }

@When[os == "JS"]
@JSExport
public func vfsList(prefix: String): String { browserVfsListImpl(prefix) }

@When[os != "JS"]
public func vfsList(prefix: String): String { browserVfsListImpl(prefix) }

@When[os == "JS"]
@JSExport
public func compile(requestJson: String): String { browserCompileImpl(requestJson) }

@When[os != "JS"]
public func compile(requestJson: String): String { browserCompileImpl(requestJson) }

@When[os == "JS"]
@JSExport
public func takeArtifact(name: String): Array<UInt8> { browserTakeArtifactImpl(name) }

@When[os != "JS"]
public func takeArtifact(name: String): Array<UInt8> { browserTakeArtifactImpl(name) }

// ---- Core implementation ---------------------------------------------------

private func browserVersionImpl(): String {
    return "{\"abi\":1,\"name\":\"cjc-browser\",\"cjc\":\"0.0.8\",\"target\":\"wasm32-js\"," +
        "\"backends\":[\"fast\",\"llvm\"],\"backend\":\"wasmemit-chir+lltext\",\"flags\":{" +
        "\"jspi\":true,\"stackSwitching\":true,\"wideArithmetic\":true," +
        "\"fp16\":true,\"tailCall\":true,\"relaxedSimd\":true,\"threads\":false}}"
}

private func browserVfsListImpl(prefix: String): String {
    let items = VfsList(if (prefix.isEmpty()) { "/" } else { prefix })
    let sb = StringBuilder("[")
    var first = true
    for (p in items) {
        if (!first) { sb.append(",") }
        first = false
        sb.append("\"")
        sb.append(jsonEscape(p))
        sb.append("\"")
    }
    sb.append("]")
    return sb.toString()
}

private func browserTakeArtifactImpl(name: String): Array<UInt8> {
    if (name == "wasm") { return lastWasmArtifact }
    if (name == "mjs") { return lastMjsArtifact.toArray() }
    if (name == "ll") { return lastLlArtifact }
    return Array<UInt8>()
}

internal class CompileRequest {
    var parseError: Option<String> = None
    let files = ArrayList<(String, String)>()
    var entry: String = ""
    var outputType: String = ""
    var optLevel: String = "O0"
    var packageName: String = ""
    var backend: String = "fast"
    var flagJspi: Bool = true
    var flagStackSwitching: Bool = true
    var flagWideArithmetic: Bool = true
    var flagFp16: Bool = true
    var flagTailCall: Bool = true
    var flagRelaxedSimd: Bool = true
}

// The built-in backend replaces std.core by its own runtime helpers and layouts. From -O2 on, the
// frontend instantiates and inlines std.core bodies that need the real runtime, so it stays at -O0.
internal func frontendOptLevelArg(req: CompileRequest): String {
    if (req.backend != "llvm") { return "-O0" }
    return optLevelArg(req.optLevel) ?? "-O0"
}

private func optLevelArg(level: String): Option<String> {
    match (level) {
        case "O0" | "-O0" | "0" => "-O0"
        case "O1" | "-O1" | "1" => "-O1"
        case "O2" | "-O2" | "2" => "-O2"
        case "O3" | "-O3" | "3" => "-O3"
        case "Os" | "-Os" | "s" => "-Os"
        case "Oz" | "-Oz" | "z" => "-Oz"
        case _ => None
    }
}

func collectBrowserSources(files: ArrayList<(String, String)>): ArrayList<String> {
    if (!files.isEmpty()) {
        for (p in VfsList("/work")) {
            if (p.endsWith(".cj") || p.endsWith(".ll")) {
                let _ = VfsRemovePath(p)
            }
        }
    }
    let srcPaths = ArrayList<String>()
    for ((rawPath, content) in files) {
        let absPath = if (rawPath.startsWith("/")) { VfsNormalize(rawPath) } else { VfsNormalize("/work/" + rawPath) }
        VfsWriteFile(absPath, content.toArray())
        if (absPath.endsWith(".cj")) {
            srcPaths.add(absPath)
        }
    }
    if (srcPaths.isEmpty()) {
        // Fallback: use existing .cj files under /work/
        for (p in VfsList("/work")) {
            if (p.endsWith(".cj")) { srcPaths.add(p) }
        }
    }
    return srcPaths
}

private func browserCompileImpl(requestJson: String): String {
    let started = MonoTime.now()
    lastWasmArtifact = Array<UInt8>()
    lastMjsArtifact = ""
    lastLlArtifact = Array<UInt8>()
    floatLiteralError = None

    let req = parseCompileRequest(requestJson)
    if (let Some(error) <- req.parseError) {
        return makeErrorJson("E_BAD_REQUEST", "Invalid compile request: ${error}", 0)
    }
    VfsSetCwd("/work")

    let srcPaths = collectBrowserSources(req.files)
    if (srcPaths.isEmpty()) {
        return makeErrorJson("E_NO_INPUT", "No .cj source files provided", 0)
    }

    VfsWriteFile("/sdk/bin/cjc", Array<UInt8>())
    let argv = ArrayList<String>()
    argv.add("/sdk/bin/cjc")
    argv.add("--target=wasm32-js")
    argv.add("--experimental")
    if (req.flagJspi) { argv.add("--wasm-jspi") }
    if (req.flagStackSwitching) { argv.add("--wasm-stack-switching") }
    if (req.flagWideArithmetic) { argv.add("--wasm-wide-arithmetic") }
    if (req.flagFp16) { argv.add("--wasm-fp16") }
    if (req.flagTailCall) { argv.add("--wasm-tail-call") }
    if (req.flagRelaxedSimd) { argv.add("--wasm-relaxed-simd") }
    argv.add(frontendOptLevelArg(req))
    if (!req.outputType.isEmpty()) { argv.add("--output-type=" + req.outputType) }
    argv.add("-j1")
    argv.add("--import-path=/sdk/modules/wasm32_js_cjnative")
    argv.add("-o")
    argv.add("/work/out.wasm")
    for (p in srcPaths) { argv.add(p) }

    let invocation = parseBrowserArgs(argv) ?? return makeErrorJson("E_ARGS", "Invalid compiler arguments",
        (MonoTime.now() - started).toMilliseconds())
    let options = invocation.globalOptions
    options.cangjieHome = "/sdk"
    options.executablePath = "/sdk/bin/cjc"
    options.jobs = MaybeUInt64(1u64)
    options.enableCompileDebug = false
    // The built-in backend compiles a type parameter as one i32, without the type ID of a struct.
    options.instantiateSourceFunctions = req.backend != "llvm"
    if (!req.packageName.isEmpty()) {
        options.moduleName = req.packageName
    }

    let diag = DiagnosticEngine()
    let sink = BrowserDiagnostics(diag)
    let instance = CompilerInstance(invocation, diag)
    instance.buildTrie = false

    try {
        let stages = BrowserStages(instance, sink, req)
        let ok = RunCompileStages(instance, stages, CompileStage.CHIR)
        if (!sink.check(ok)) { return sink.failure(started) }
        return emitBrowserArtifacts(instance, req, sink, started)
    } catch (e: Exception) {
        sink.fail("E_FRONTEND_CRASH", "Frontend exception: " + e.message)
        return sink.failure(started)
    } finally {
        instance.DestroyASTResources()
        OverrideFunctionResolver.ClearCache()
        OptRemarks.Reset()
        TimeTrace.Reset()
        diag.close()
    }
}

func parseBrowserArgs(argv: ArrayList<String>): Option<CompilerInvocation> {
    let invocation = CompilerInvocation()
    invocation.frontendOptions.cangjieHome = "/sdk"
    invocation.frontendOptions.executablePath = "/sdk/bin/cjc"
    if (!invocation.ParseArgs(argv)) { return None }
    return invocation
}

func emitBrowserArtifacts(instance: CompilerInstance, req: CompileRequest, sink: BrowserDiagnostics,
    started: MonoTime): String {
    let options = instance.invocation.globalOptions
    let diag = instance.diag
    let basicDiag = diag.AsBasicDiagnosticEngine()
    let arenas = instance.GetAllArenaPackages()
    if (!sink.singleModule("CHIR", arenas.size)) { return sink.failure(started) }
    let arena = arenas[0]
    let record = buildWasmJsExportRecord(options, req.outputType)
    if (req.backend == "llvm") {
        options.UpdateCachedDirName(arena.name)
        let heap = ArenaNoHeapAllocChecker(basicDiag)
        let barrier = ArenaNoWriteBarrierRecChecker(basicDiag)
        heap.RunOnPackage(arena)
        if (!sink.check()) { return sink.failure(started) }
        barrier.RunOnPackage(arena)
        if (!sink.check()) { return sink.failure(started) }
        let localLoweringChecker = LocalLoweringTargetChecker(options.SupportsLocalModeLowering())
        let generated = try {
            GenWithLocalLoweringDiagnostics(diag, localLoweringChecker, { =>
                CodegenGenPackageModules(options, false, arena, heap, barrier,
                    cachedMangleMap: CachedMangleMap(), localLoweringChecker: localLoweringChecker)
            })
        } catch (e: Exception) {
            sink.fail("E_CODEGEN_CRASH", "CodeGen exception: " + e.message)
            return sink.failure(started)
        }
        let modules = match (generated) {
            case Some(m) => m
            case None =>
                if (sink.check()) { sink.fail("E_CODEGEN", "CodeGen produced no LLVM modules") }
                return sink.failure(started)
        }
        let llPath = "/work/module_0.ll"
        let ir = try {
            if (!sink.check() || !sink.singleModule("LLVM IR", modules.size)) { return sink.failure(started) }
            if (!SavePackageModule(modules[0], llPath)) {
                sink.fail("E_LL_WRITE", "Failed to write textual IR: " + llPath)
                return sink.failure(started)
            }
            VfsReadFile(llPath) ?? Array<UInt8>()
        } finally {
            let _ = VfsRemovePath(llPath)
            ClearPackageModules(modules)
        }
        if (ir.isEmpty()) { sink.fail("E_LL_READ", "Missing or empty textual IR: " + llPath) }
        if (!sink.check()) { return sink.failure(started) }
        let exportedNames = collectWasmJsExportNames(record)
        let ldArgs = buildWasmJsLdArgs(options, record, req.outputType)
        let glue = WasmJsAdapterGenerator.Generate(record, "out")
        if (!sink.check()) { return sink.failure(started) }
        lastLlArtifact = ir
        lastMjsArtifact = glue
        let elapsed = (MonoTime.now() - started).toMilliseconds()
        return buildLlResultJson(req.outputType, sink.messages, ir.size, exportedNames, ldArgs, elapsed, Some(glue))
    }

    let jsExports = resolvedJsExports(options, record, sink)
    if (!sink.check()) { return sink.failure(started) }
    let emitOpts = WasmEmitOptions(
        exportMap: jsExports,
        exactExports: true,
        executable: req.outputType == "exe",
        enableTailCall: req.flagTailCall,
        enableWideArithmetic: req.flagWideArithmetic,
        enableFp16: req.flagFp16,
        enableRelaxedSimd: req.flagRelaxedSimd
    )
    let emitRes = EmitChirPackageToWasm(arena, options: emitOpts)
    for (msg in emitRes.diagnostics) {
        sink.fail("E_WASMEMIT", msg)
    }
    if (!sink.check(emitRes.ok)) { return sink.failure(started) }
    let elapsed = (MonoTime.now() - started).toMilliseconds()
    lastWasmArtifact = emitRes.wasmBytes
    lastMjsArtifact = generateStandaloneGlue(emitRes.exportedNames)
    return buildResultJson(true, sink.messages, emitRes.wasmBytes.size, emitRes.exportedNames, elapsed,
        Some(lastMjsArtifact), outputType: req.outputType)
}

func resolvedJsExports(options: GlobalOptions, record: WasmJsExportRecord,
    sink: BrowserDiagnostics): HashMap<String, String> {
    let targets = HashMap<String, String>()
    if (let Some(interop) <- options.wasmJsInterop) {
        for (binding in interop.bindings where binding.kind == "func") {
            targets[binding.symbol] = binding.targetName.removePrefix("@")
        }
    }
    let exports = HashMap<String, String>()
    let names = HashSet<String>()
    for (op in record.operations where op.op == "func") {
        let target = targets.get(op.symbol) ?? ""
        if (target.isEmpty()) {
            sink.fail("E_JS_EXPORT", "Missing compiler binding for JS export '${op.name}'")
        } else if (!names.add(op.name) || exports.contains(target)) {
            sink.fail("E_JS_EXPORT", "Ambiguous JS export '${op.name}'; use the LLVM Wasm backend for overloads")
        } else {
            exports[target] = op.name
        }
    }
    return exports
}

func generateStandaloneGlue(exports: Array<String>): String {
    let _ = exports
    return """
export async function load(input, options = {}) {
  const decoder = new TextDecoder();
  let memory = null;
  const onStdout = options.stdout ?? (s => globalThis.console?.log?.(s));
  const onStderr = options.stderr ?? (s => globalThis.console?.error?.(s));
  const imports = {
    ...(options.imports ?? {}),
    cj: {
      print(ptr, len, fd) {
        const text = decoder.decode(new Uint8Array(memory.buffer, ptr >>> 0, len >>> 0));
        if (fd === 2) onStderr(text); else onStdout(text);
      },
      panic(ptr, len) {
        const msg = decoder.decode(new Uint8Array(memory.buffer, ptr >>> 0, len >>> 0));
        throw new Error('Cangjie panic: ' + msg);
      },
      ...options.imports?.cj,
    },
  };
  let mod;
  if (input instanceof WebAssembly.Module) mod = input;
  else if (typeof Response !== 'undefined' && input instanceof Response) mod = await WebAssembly.compileStreaming(input);
  else mod = await WebAssembly.compile(input);
  const inst = await (options.instantiate ?? WebAssembly.instantiate)(mod, imports);
  memory = inst.exports.memory;
  return { instance: inst, dispose() {}, ...inst.exports };
}
export default load;
"""
}

private func buildWasmJsExportRecord(options: GlobalOptions, outModeArg: String): WasmJsExportRecord {
    let rawManifest = options.wasmJsInterop.map({ m => m.manifest }) ?? wasmJsHeader
    let parsed = WasmJsExportRecord.Parse(rawManifest)
    let lines = ArrayList<String>([wasmJsHeader])
    var hasMode = false
    for (r in parsed.rows where r[0] != "features") {
        if (r[0] == "module") { hasMode = true }
        lines.add(String.join(r, delimiter: "\t"))
    }
    let mode = if (outModeArg == "dylib") { "dylib" } else { "exe" }
    if (!hasMode) {
        lines.add("module\t" + mode)
    }
    let featSet = HashSet<String>()
    let flags = ArrayList<String>(["features"])
    for (f in parsed.features) {
        if (featSet.add(f)) { flags.add(f) }
    }
    if ((options.wasmJspi || options.wasmStackSwitching) && featSet.add("jspi")) {
        flags.add("jspi")
    }
    if (options.wasmStackSwitching && featSet.add("stack-switching")) {
        flags.add("stack-switching")
    }
    if (flags.size > 1) {
        lines.add(String.join(flags.toArray(), delimiter: "\t"))
    }
    return WasmJsExportRecord.Parse(String.join(lines.toArray(), delimiter: "\n"))
}

private func collectWasmJsExportNames(record: WasmJsExportRecord): Array<String> {
    let names = ArrayList<String>()
    for (r in record.rows where ["export-class", "export-interface", "export-struct"].contains(r[0])) {
        if (!names.contains(r[3])) { names.add(r[3]) }
    }
    for (f in record.operations where f.op == "func" && !names.contains(f.name)) {
        names.add(f.name)
    }
    return names.toArray()
}

private func buildWasmJsLdArgs(options: GlobalOptions, record: WasmJsExportRecord, outModeArg: String): Array<String> {
    let args = ArrayList<String>([
        "--fatal-warnings",
        "--strip-all",
        "--compress-relocations",
        "--no-entry",
        "--export=__wasm_call_ctors"
    ])
    if (!options.freestanding) {
        args.add("--export=CJ_MRT_CjRuntimeInit")
        args.add("--export=CJ_MRT_PreInitializePackage")
        args.add("--export=malloc")
        args.add("--export=free")
    }
    if (outModeArg == "dylib") {
        args.add("--export=_initialize")
    } else if (outModeArg == "exe") {
        args.add("--export=_start")
    }
    args.add("-z")
    args.add("stack-size=1048576")
    args.add("--stack-first")
    if (options.wasmStackSwitching || record.features.contains("stack-switching")) {
        args.add("--undefined=cjw_jspi_entry")
        args.add("--undefined=cjw_jspi_fiber_call")
        args.add("--undefined=cjw_jspi_call")
    }
    if (!record.futureResults.isEmpty()) {
        args.add("--export=cjw_sched_drain_one")
    }
    return args.toArray()
}

// ---- Minimal zero-dependency JSON helpers ----------------------------------

private func jsonEscape(s: String): String {
    let sb = StringBuilder()
    for (r in s.runes()) {
        if (r == r'"') { sb.append("\\\"") }
        else if (r == r'\\') { sb.append("\\\\") }
        else if (r == r'\n') { sb.append("\\n") }
        else if (r == r'\r') { sb.append("\\r") }
        else if (r == r'\t') { sb.append("\\t") }
        else if (UInt32(r) < 0x20u32) {
            sb.append(if (UInt32(r) < 0x10u32) { "\\u000" } else { "\\u001" })
            sb.append("0123456789abcdef"[Int64(UInt32(r) & 0xFu32)..=Int64(UInt32(r) & 0xFu32)])
        }
        else { sb.append(r) }
    }
    return sb.toString()
}

private func makeErrorJson(code: String, message: String, elapsedMs: Int64): String {
    let diags = ArrayList<(String, String, Int64, Int64, String, String)>()
    diags.add(("error", "", 0, 0, code, message))
    return buildResultJson(false, diags, 0, Array<String>(), elapsedMs, None)
}

func buildResultJson(
    ok: Bool,
    diags: ArrayList<BrowserDiagnostic>,
    wasmSize: Int64,
    exports: Array<String>,
    elapsedMs: Int64,
    jsGlue: Option<String>,
    outputType!: String = ""
): String {
    let sb = StringBuilder("{\"ok\":")
    sb.append(if (ok) { "true" } else { "false" })
    if (ok) { sb.append(",\"outputType\":\"${outputType}\"") }
    sb.append(",\"diagnostics\":[")
    var first = true
    for ((sev, file, line, col, code, msg) in diags) {
        if (!first) { sb.append(",") }
        first = false
        sb.append("{\"severity\":\"${jsonEscape(sev)}\",\"file\":\"${jsonEscape(file)}\",")
        sb.append("\"line\":${line},\"column\":${col},\"code\":\"${jsonEscape(code)}\",")
        sb.append("\"message\":\"${jsonEscape(msg)}\"}")
    }
    sb.append("],\"stats\":{\"wasmBytes\":${wasmSize},\"compileMs\":${elapsedMs},\"exports\":[")
    first = true
    for (e in exports) {
        if (!first) { sb.append(",") }
        first = false
        sb.append("\"${jsonEscape(e)}\"")
    }
    sb.append("]},\"jsGlue\":")
    match (jsGlue) {
        case Some(g) =>
            sb.append("\"")
            sb.append(jsonEscape(g))
            sb.append("\"")
        case None => sb.append("null")
    }
    sb.append("}")
    return sb.toString()
}

private func buildLlResultJson(
    outputType: String,
    diags: ArrayList<BrowserDiagnostic>,
    llBytes: Int64,
    exports: Array<String>,
    ldArgs: Array<String>,
    elapsedMs: Int64,
    jsGlue: Option<String>
): String {
    let sb = StringBuilder("{\"ok\":true,\"outputType\":\"${outputType}\"")
    sb.append(",\"artifactKind\":\"ll\",\"diagnostics\":[")
    var first = true
    for ((sev, file, line, col, code, msg) in diags) {
        if (!first) { sb.append(",") }
        first = false
        sb.append("{\"severity\":\"${jsonEscape(sev)}\",\"file\":\"${jsonEscape(file)}\",")
        sb.append("\"line\":${line},\"column\":${col},\"code\":\"${jsonEscape(code)}\",")
        sb.append("\"message\":\"${jsonEscape(msg)}\"}")
    }
    sb.append("],\"ldArgs\":[")
    first = true
    for (a in ldArgs) {
        if (!first) { sb.append(",") }
        first = false
        sb.append("\"${jsonEscape(a)}\"")
    }
    sb.append("],\"stats\":{\"llBytes\":${llBytes},\"irFileCount\":1,\"compileMs\":${elapsedMs},\"exports\":[")
    first = true
    for (e in exports) {
        if (!first) { sb.append(",") }
        first = false
        sb.append("\"${jsonEscape(e)}\"")
    }
    sb.append("]},\"jsGlue\":")
    match (jsGlue) {
        case Some(g) =>
            sb.append("\"")
            sb.append(jsonEscape(g))
            sb.append("\"")
        case None => sb.append("null")
    }
    sb.append("}")
    return sb.toString()
}

private class JsonCursor {
    let bytes: Array<UInt8>
    var pos: Int64 = 0
    var error: Option<String> = None
    init(s: String) { bytes = s.toArray() }

    // Keeps the first error and moves to the end of input, so every parse loop stops.
    func fail(message: String): Unit {
        if (error.isNone()) { error = Some("${message} at byte ${pos}") }
        pos = bytes.size
    }
    func skipWs(): Unit {
        while (pos < bytes.size) {
            let b = bytes[pos]
            if (b == b' ' || b == b'\t' || b == b'\n' || b == b'\r') { pos++ } else { break }
        }
    }
    func peek(): UInt8 {
        skipWs()
        if (pos < bytes.size) { bytes[pos] } else { 0u8 }
    }
    func eat(ch: UInt8): Bool {
        skipWs()
        if (pos < bytes.size && bytes[pos] == ch) { pos++; return true }
        return false
    }
    // Reads an object key and its colon.
    func readKey(): String {
        let key = readString()
        if (!eat(b':')) { fail("expected ':'") }
        return key
    }
    // Starts a container; returns false when it is empty.
    func enter(close: UInt8): Bool {
        pos++
        return !eat(close)
    }
    // Consumes the separator after an element; returns false when the container ends.
    func next(close: UInt8): Bool {
        if (eat(b',')) { return true }
        if (!eat(close)) { fail("expected ',' or '${Rune(UInt32(close))}'") }
        return false
    }
    private func readHex4(): Option<UInt32> {
        if (pos + 4 > bytes.size) { return None }
        var value = 0u32
        for (k in 0..4) {
            let h = bytes[pos + k]
            let d: UInt32 = if (h >= b'0' && h <= b'9') { UInt32(h - b'0') }
                else if (h >= b'a' && h <= b'f') { UInt32(h - b'a' + 10u8) }
                else if (h >= b'A' && h <= b'F') { UInt32(h - b'A' + 10u8) }
                else { return None }
            value = (value << 4) | d
        }
        pos += 4
        return Some(value)
    }
    // Decodes the digits after `\u`, joining a UTF-16 surrogate pair.
    private func readUnicodeEscape(): Option<UInt32> {
        let unit = readHex4() ?? return None
        if (unit < 0xD800u32 || unit > 0xDFFFu32) { return Some(unit) }
        if (unit > 0xDBFFu32 || pos + 2 > bytes.size || bytes[pos] != b'\\' || bytes[pos + 1] != b'u') {
            return None
        }
        pos += 2
        let low = readHex4() ?? return None
        if (low < 0xDC00u32 || low > 0xDFFFu32) { return None }
        return Some(0x10000u32 + ((unit - 0xD800u32) << 10) + (low - 0xDC00u32))
    }
    private static func appendUtf8(out: ArrayList<UInt8>, cp: UInt32): Unit {
        if (cp < 0x80u32) {
            out.add(UInt8(cp))
            return
        }
        if (cp < 0x800u32) {
            out.add(UInt8(0xC0u32 | (cp >> 6)))
        } else {
            if (cp < 0x10000u32) {
                out.add(UInt8(0xE0u32 | (cp >> 12)))
            } else {
                out.add(UInt8(0xF0u32 | (cp >> 18)))
                out.add(UInt8(0x80u32 | ((cp >> 12) & 0x3Fu32)))
            }
            out.add(UInt8(0x80u32 | ((cp >> 6) & 0x3Fu32)))
        }
        out.add(UInt8(0x80u32 | (cp & 0x3Fu32)))
    }
    func readString(): String {
        if (!eat(b'"')) {
            fail("expected a string")
            return ""
        }
        let out = ArrayList<UInt8>()
        while (pos < bytes.size) {
            let b = bytes[pos]
            pos++
            if (b == b'"') { return String.fromUtf8(out.toArray()) }
            if (b != b'\\') {
                out.add(b)
                continue
            }
            if (pos >= bytes.size) { break }
            let esc = bytes[pos]
            pos++
            if (esc == b'n') { out.add(b'\n') }
            else if (esc == b'r') { out.add(b'\r') }
            else if (esc == b't') { out.add(b'\t') }
            else if (esc == b'b') { out.add(8u8) }
            else if (esc == b'f') { out.add(12u8) }
            else if (esc == b'"' || esc == b'\\' || esc == b'/') { out.add(esc) }
            else if (esc == b'u') {
                if (let Some(cp) <- readUnicodeEscape()) {
                    appendUtf8(out, cp)
                } else {
                    fail("invalid \\u escape")
                    return ""
                }
            } else {
                fail("invalid escape")
                return ""
            }
        }
        fail("unterminated string")
        return ""
    }
    // Reads a number or literal up to the next delimiter.
    func readWord(): String {
        skipWs()
        let start = pos
        while (pos < bytes.size) {
            let b = bytes[pos]
            if (b == b',' || b == b'}' || b == b']' || b == b' ' || b == b'\n' || b == b'\r' || b == b'\t') { break }
            pos++
        }
        return String.fromUtf8(bytes[start..pos])
    }
    func readBool(): Bool {
        match (readWord()) {
            case "true" => true
            case "false" => false
            case _ =>
                fail("expected true or false")
                false
        }
    }
    // Reads an optional string; null keeps the current value.
    func readOption(current: String): String {
        if (peek() == b'"') { return readString() }
        if (readWord() != "null") { fail("expected a string") }
        return current
    }
    func skipValue(): Unit {
        let ch = peek()
        if (ch == b'"') { let _ = readString(); return }
        if (ch == b'{') {
            var more = enter(b'}')
            while (more) {
                let _ = readKey()
                skipValue()
                more = next(b'}')
            }
            return
        }
        if (ch == b'[') {
            var more = enter(b']')
            while (more) {
                skipValue()
                more = next(b']')
            }
            return
        }
        if (readWord().isEmpty()) { fail("expected a value") }
    }
}

private func parseRequestFile(c: JsonCursor): (String, String) {
    var path = "main.cj"
    var content = ""
    var more = c.enter(b'}')
    while (more) {
        let key = c.readKey()
        if (key == "path") { path = c.readString() }
        else if (key == "content") { content = c.readString() }
        else { c.skipValue() }
        more = c.next(b'}')
    }
    return (path, content)
}

private func parseRequestFlags(c: JsonCursor, req: CompileRequest): Unit {
    var more = c.enter(b'}')
    while (more) {
        let key = c.readKey()
        if (key == "jspi") { req.flagJspi = c.readBool() }
        else if (key == "stackSwitching") { req.flagStackSwitching = c.readBool() }
        else if (key == "wideArithmetic") { req.flagWideArithmetic = c.readBool() }
        else if (key == "fp16") { req.flagFp16 = c.readBool() }
        else if (key == "tailCall") { req.flagTailCall = c.readBool() }
        else if (key == "relaxedSimd") { req.flagRelaxedSimd = c.readBool() }
        else if (key == "threads") {
            if (c.readBool()) { c.fail("this compiler does not support the threads flag") }
        } else { c.fail("unknown flag '${key}'") }
        more = c.next(b'}')
    }
}

// The SDK repeats its options as cjc arguments. Accept only those, since no other argument has any effect here.
private func checkRequestArgs(c: JsonCursor, req: CompileRequest, args: ArrayList<String>): Unit {
    let implied = HashSet<String>(["--target=wasm32-js", "--experimental"])
    if (!req.outputType.isEmpty()) { implied.add("--output-type=" + req.outputType) }
    if (req.flagJspi) { implied.add("--wasm-jspi") }
    if (req.flagStackSwitching) { implied.add("--wasm-stack-switching") }
    if (req.flagWideArithmetic) { implied.add("--wasm-wide-arithmetic") }
    if (req.flagFp16) { implied.add("--wasm-fp16") }
    if (req.flagTailCall) { implied.add("--wasm-tail-call") }
    if (req.flagRelaxedSimd) { implied.add("--wasm-relaxed-simd") }
    for (arg in args where !implied.contains(arg)) {
        if (arg.startsWith("-O") && optLevelArg(arg) == optLevelArg(req.optLevel)) { continue }
        c.fail("argument '${arg}' is unsupported or contradicts the request options")
        return
    }
}

internal func parseCompileRequest(json: String): CompileRequest {
    let req = CompileRequest()
    let c = JsonCursor(json)
    if (c.peek() != b'{') {
        c.fail("expected a JSON object")
        req.parseError = c.error
        return req
    }
    let args = ArrayList<String>()
    var backend = ""
    var backendMode = ""
    var more = c.enter(b'}')
    while (more) {
        let key = c.readKey()
        let ch = c.peek()
        if (key == "abi") {
            let abi = c.readWord()
            if (abi != "1" && abi != "null") { c.fail("unsupported abi, expected 1") }
        } else if (key == "files" && ch == b'[') {
            var moreFiles = c.enter(b']')
            while (moreFiles) {
                if (c.peek() == b'{') { req.files.add(parseRequestFile(c)) } else { c.skipValue() }
                moreFiles = c.next(b']')
            }
        } else if (key == "source") {
            req.files.add(("main.cj", c.readString()))
        } else if (key == "flags" && ch == b'{') {
            parseRequestFlags(c, req)
        } else if (key == "args" && ch == b'[') {
            var moreArgs = c.enter(b']')
            while (moreArgs) {
                args.add(c.readString())
                moreArgs = c.next(b']')
            }
        } else if (key == "jsAssets" && ch == b'[') {
            if (c.enter(b']')) { c.fail("this compiler does not support jsAssets") }
        } else if (["files", "flags", "args", "jsAssets"].contains(key)) {
            if (c.readWord() != "null") { c.fail("invalid value for '${key}'") }
        } else if (key == "entry") {
            req.entry = c.readOption(req.entry)
        } else if (key == "outputType") {
            req.outputType = c.readOption("")
            if (req.outputType == "staticlib") {
                c.fail("this compiler cannot create a staticlib archive")
            } else if (ch == b'"' && req.outputType != "exe" && req.outputType != "dylib") {
                c.fail("unknown outputType '${req.outputType}'")
            }
        } else if (key == "optLevel") {
            req.optLevel = c.readOption(req.optLevel)
            if (optLevelArg(req.optLevel).isNone()) { c.fail("unknown optLevel '${req.optLevel}'") }
        } else if (key == "packageName") {
            req.packageName = c.readOption(req.packageName)
        } else if (key == "backend" || key == "backendMode") {
            let value = c.readOption("")
            if (!["", "auto", "fast", "llvm"].contains(value)) { c.fail("unknown ${key} '${value}'") }
            if (key == "backend") { backend = value } else { backendMode = value }
        } else {
            c.skipValue()
        }
        more = c.next(b'}')
    }
    // `backend` is the SDK's resolved choice, so it wins over `backendMode`.
    let choice = if (backend.isEmpty()) { backendMode } else { backend }
    req.backend = if (choice == "llvm") { "llvm" } else { "fast" }
    if (c.error.isNone()) {
        if (c.peek() != 0u8 || c.pos < c.bytes.size) { c.fail("unexpected input after the request object") }
        else { checkRequestArgs(c, req, args) }
    }
    req.parseError = c.error
    return req
}
