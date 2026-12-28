// Browser-side Cangjie compiler entrypoint compiled to wasm32-js with all
// JS/Wasm flags enabled. Exposes ABI v1 over @JSExport:
//   version(), vfsWrite(path, bytes), vfsRemove(path), vfsList(prefix),
//   compile(requestJson), takeArtifact(name)
package cjcj::browser

import std.collection.*
import std.convert.*
import std.time.MonoTime
import cjcj::basic.{
    DiagCategory, DiagSeverity, VfsList, VfsNormalize, VfsReadFile, VfsRemovePath, VfsSetCwd, VfsWriteFile
}
import cjcj::chir.{ArenaNoHeapAllocChecker, ArenaNoWriteBarrierRecChecker, LocalLoweringTargetChecker}
import cjcj::codegen.{
    ClearPackageModules, GenPackageModules as CodegenGenPackageModules, SavePackageModule
}
import cjcj::frontend.{
    CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine, GenWithLocalLoweringDiagnostics
}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{GlobalOptions, MaybeUInt64}
import cjcj::sema.NativeFFI.WasmJS.{WasmJsAdapterGenerator, WasmJsExportRecord, wasmJsHeader}
import cjcj::wasmemit.{EmitChirPackageToWasm, WasmEmitOptions}

private var lastWasmArtifact: Array<UInt8> = Array<UInt8>()
private var lastMjsArtifact: String = ""
private var lastLlArtifact: Array<UInt8> = Array<UInt8>()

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
    if (value.isNull()) { return 0.0 }
    let s = value.toString()
    return Float64(Float32.tryParse(s) ?? 0.0f32)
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

private class CompileRequest {
    let files = ArrayList<(String, String)>()
    var entry: String = ""
    var outputType: String = "exe"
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

private func browserCompileImpl(requestJson: String): String {
    let started = MonoTime.now()
    lastWasmArtifact = Array<UInt8>()
    lastMjsArtifact = ""
    lastLlArtifact = Array<UInt8>()

    let req = parseCompileRequest(requestJson)
    VfsSetCwd("/work")

    let srcPaths = ArrayList<String>()
    let jsExports = HashMap<String, String>()
    for ((rawPath, content) in req.files) {
        let absPath = if (rawPath.startsWith("/")) { VfsNormalize(rawPath) } else { VfsNormalize("/work/" + rawPath) }
        VfsWriteFile(absPath, content.toArray())
        if (absPath.endsWith(".cj")) {
            srcPaths.add(absPath)
            scanJsExports(content, jsExports)
        }
    }
    if (srcPaths.isEmpty()) {
        // Fallback: use existing .cj files under /work/
        for (p in VfsList("/work")) {
            if (p.endsWith(".cj")) { srcPaths.add(p) }
        }
    }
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
    let optArg = match (req.optLevel) {
        case "O1" | "-O1" | "1" => "-O1"
        case "O2" | "-O2" | "2" => "-O2"
        case "O3" | "-O3" | "3" => "-O3"
        case "Os" | "-Os" | "s" => "-Os"
        case "Oz" | "-Oz" | "z" => "-Oz"
        case _ => "-O0"
    }
    argv.add(optArg)
    let outModeArg = if (req.outputType == "dylib") { "dylib" }
        else if (req.outputType == "staticlib") { "staticlib" }
        else { "exe" }
    argv.add("--output-type=" + outModeArg)
    argv.add("-j1")
    argv.add("--import-path=/sdk/modules/wasm32_js_cjnative")
    argv.add("-o")
    argv.add("/work/out.wasm")
    for (p in srcPaths) { argv.add(p) }

    let invocation = CompilerInvocation()
    invocation.frontendOptions.cangjieHome = "/sdk"
    invocation.frontendOptions.executablePath = "/sdk/bin/cjc"
    let _ = invocation.ParseArgs(argv)
    let options = invocation.globalOptions
    options.cangjieHome = "/sdk"
    options.executablePath = "/sdk/bin/cjc"
    options.jobs = MaybeUInt64(1u64)
    options.enableCompileDebug = false
    if (!req.packageName.isEmpty()) {
        options.moduleName = req.packageName
    }

    let diag = DiagnosticEngine()
    diag.AsBasicDiagnosticEngine().SetIsEmitter(false)
    let instance = CompilerInstance(invocation, diag)
    instance.buildTrie = false

    let chirOk = try {
        instance.Compile(stage: CompileStage.CHIR)
    } catch (e: Exception) {
        let elapsed = (MonoTime.now() - started).toMilliseconds()
        return makeErrorJson("E_FRONTEND_CRASH", "Frontend exception: " + e.message, elapsed)
    }

    let diags = ArrayList<(String, String, Int64, Int64, String, String)>()
    let basicDiag = diag.AsBasicDiagnosticEngine()
    let sm = instance.GetSourceManager()
    var hasErrors = false
    let categories = [
        DiagCategory.LEX, DiagCategory.PARSE, DiagCategory.CONDITIONAL_COMPILATION,
        DiagCategory.IMPORT_PACKAGE, DiagCategory.MODULE, DiagCategory.SEMA,
        DiagCategory.CHIR, DiagCategory.OTHER
    ]
    for (cat in categories) {
        for (d in basicDiag.GetCategoryDiagnostic(cat)) {
            let sev = match (d.diagSeverity) {
                case DiagSeverity.DS_ERROR =>
                    hasErrors = true
                    "error"
                case DiagSeverity.DS_WARNING => "warning"
                case _ => "note"
            }
            let filePath: String = if (d.start.fileID > 0u64) { sm.GetSource(d.start.fileID).path } else { "" }
            let line = Int64(d.start.line)
            let col = Int64(d.start.column)
            diags.add((sev, filePath, line, col, "CJC", d.errorMessage))
        }
    }
    if (diags.isEmpty() && (!chirOk || basicDiag.GetErrorCount() > 0u64)) {
        hasErrors = true
        diags.add(("error", "", 0, 0, "CJC", "Compilation failed"))
    }

    if (!chirOk || hasErrors) {
        let elapsed = (MonoTime.now() - started).toMilliseconds()
        return buildResultJson(false, diags, 0, Array<String>(), elapsed, None)
    }

    let arenas = instance.GetAllArenaPackages()
    if (arenas.isEmpty()) {
        let elapsed = (MonoTime.now() - started).toMilliseconds()
        diags.add(("error", "", 0, 0, "E_NO_CHIR", "Frontend produced no CHIR package"))
        return buildResultJson(false, diags, 0, Array<String>(), elapsed, None)
    }

    if (req.backend == "llvm") {
        let arena = arenas[0]
        options.UpdateCachedDirName(arena.name)
        let heap = ArenaNoHeapAllocChecker(basicDiag)
        let barrier = ArenaNoWriteBarrierRecChecker(basicDiag)
        heap.RunOnPackage(arena)
        barrier.RunOnPackage(arena)
        let localLoweringChecker = LocalLoweringTargetChecker(options.SupportsLocalModeLowering())
        let generated = try {
            GenWithLocalLoweringDiagnostics(diag, localLoweringChecker, { =>
                CodegenGenPackageModules(options, false, arena, heap, barrier,
                    cachedMangleMap: CachedMangleMap(), localLoweringChecker: localLoweringChecker)
            })
        } catch (e: Exception) {
            let elapsed = (MonoTime.now() - started).toMilliseconds()
            diags.add(("error", "", 0, 0, "E_CODEGEN_CRASH", "CodeGen exception: " + e.message))
            return buildResultJson(false, diags, 0, Array<String>(), elapsed, None)
        }
        let modules = match (generated) {
            case Some(m) => m
            case None =>
                let elapsed = (MonoTime.now() - started).toMilliseconds()
                diags.add(("error", "", 0, 0, "E_CODEGEN", "CodeGen produced no LLVM modules"))
                return buildResultJson(false, diags, 0, Array<String>(), elapsed, None)
        }
        let irBytesList = ArrayList<Array<UInt8>>()
        var totalLlBytes: Int64 = 0
        try {
            for (idx in 0..modules.size) {
                let llPath = "/work/module_${idx}.ll"
                let saved = SavePackageModule(modules[idx], llPath)
                if (!saved) {
                    diags.add(("error", "", 0, 0, "E_LL_WRITE", "Failed to write textual IR: " + llPath))
                    let elapsed = (MonoTime.now() - started).toMilliseconds()
                    return buildResultJson(false, diags, 0, Array<String>(), elapsed, None)
                }
                let rawBytes = VfsReadFile(llPath) ?? Array<UInt8>()
                totalLlBytes += rawBytes.size
                irBytesList.add(rawBytes)
            }
        } finally {
            ClearPackageModules(modules)
        }
        if (!irBytesList.isEmpty()) {
            lastLlArtifact = irBytesList[0]
        }
        let record = buildWasmJsExportRecord(options, outModeArg)
        let exportedNames = collectWasmJsExportNames(record)
        let ldArgs = buildWasmJsLdArgs(options, record, outModeArg)
        lastMjsArtifact = WasmJsAdapterGenerator.Generate(record, "out")
        let elapsed = (MonoTime.now() - started).toMilliseconds()
        return buildLlResultJson(true, diags, irBytesList.size, totalLlBytes, exportedNames, ldArgs, elapsed,
            Some(lastMjsArtifact))
    }

    let emitOpts = WasmEmitOptions(
        exportMap: jsExports,
        enableTailCall: req.flagTailCall,
        enableWideArithmetic: req.flagWideArithmetic,
        enableFp16: req.flagFp16,
        enableRelaxedSimd: req.flagRelaxedSimd
    )
    let emitRes = EmitChirPackageToWasm(arenas[0], options: emitOpts)
    for (msg in emitRes.diagnostics) {
        diags.add(("error", "", 0, 0, "E_WASMEMIT", msg))
    }

    let elapsed = (MonoTime.now() - started).toMilliseconds()
    if (!emitRes.ok) {
        return buildResultJson(false, diags, 0, emitRes.exportedNames, elapsed, None)
    }

    lastWasmArtifact = emitRes.wasmBytes
    lastMjsArtifact = generateStandaloneGlue(emitRes.exportedNames)
    return buildResultJson(true, diags, emitRes.wasmBytes.size, emitRes.exportedNames, elapsed, Some(lastMjsArtifact))
}

private func JsIdentByte(b: UInt8): Bool {
    return (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') ||
        (b >= b'0' && b <= b'9') || b == b'_'
}

private func SkipJsString(bytes: Array<UInt8>, start: Int64): Int64 {
    let quoteByte = bytes[start]
    var pos = start + 1
    while (pos < bytes.size) {
        if (bytes[pos] == b'\\') {
            pos += if (pos + 1 < bytes.size) { 2 } else { 1 }
        } else if (bytes[pos] == quoteByte) {
            return pos + 1
        } else {
            pos++
        }
    }
    return pos
}

private func SkipJsExportArguments(bytes: Array<UInt8>, start: Int64): Int64 {
    var depth = 0
    var pos = start
    while (pos < bytes.size) {
        if (bytes[pos] == b'/' && pos + 1 < bytes.size && bytes[pos + 1] == b'/') {
            pos += 2
            while (pos < bytes.size && bytes[pos] != b'\n') { pos++ }
            continue
        }
        if (bytes[pos] == b'/' && pos + 1 < bytes.size && bytes[pos + 1] == b'*') {
            pos += 2
            while (pos + 1 < bytes.size && !(bytes[pos] == b'*' && bytes[pos + 1] == b'/')) { pos++ }
            pos = if (pos + 1 < bytes.size) { pos + 2 } else { pos }
            continue
        }
        if (bytes[pos] == b'"' || bytes[pos] == b'\'') {
            pos = SkipJsString(bytes, pos)
        } else if (bytes[pos] == b'[') {
            depth++
            pos++
        } else if (bytes[pos] == b']') {
            depth--
            pos++
            if (depth == 0) { return pos }
        } else {
            pos++
        }
    }
    return pos
}

// Scan tokens outside comments and string literals. The compiler export table
// is not available at this stage, so this keeps the source-level fallback
// scanner small while still accepting annotations and declarations split over
// multiple lines.
func scanJsExports(source: String, out: HashMap<String, String>): Unit {
    let bytes = source.toArray()
    var pos: Int64 = 0
    var sawAttr = false
    while (pos < bytes.size) {
        let b = bytes[pos]
        if (b == b'/' && pos + 1 < bytes.size && bytes[pos + 1] == b'/') {
            pos += 2
            while (pos < bytes.size && bytes[pos] != b'\n') { pos++ }
            continue
        }
        if (b == b'/' && pos + 1 < bytes.size && bytes[pos + 1] == b'*') {
            pos += 2
            while (pos + 1 < bytes.size && !(bytes[pos] == b'*' && bytes[pos + 1] == b'/')) { pos++ }
            pos = if (pos + 1 < bytes.size) { pos + 2 } else { pos }
            continue
        }
        if (b == b'"' || b == b'\'') {
            pos = SkipJsString(bytes, pos)
            continue
        }
        if (b == b'@') {
            let nameStart = pos + 1
            pos = nameStart
            while (pos < bytes.size && JsIdentByte(bytes[pos])) { pos++ }
            if (String.fromUtf8(bytes[nameStart..pos]) == "JSExport") {
                sawAttr = true
                while (pos < bytes.size && (bytes[pos] == b' ' || bytes[pos] == b'\t' ||
                    bytes[pos] == b'\r' || bytes[pos] == b'\n')) { pos++ }
                if (pos < bytes.size && bytes[pos] == b'[') { pos = SkipJsExportArguments(bytes, pos) }
            }
            continue
        }
        if (JsIdentByte(b) && !(b >= b'0' && b <= b'9')) {
            let tokenStart = pos
            pos++
            while (pos < bytes.size && JsIdentByte(bytes[pos])) { pos++ }
            let token = String.fromUtf8(bytes[tokenStart..pos])
            if (sawAttr && token == "func") {
                while (pos < bytes.size && (bytes[pos] == b' ' || bytes[pos] == b'\t' ||
                    bytes[pos] == b'\r' || bytes[pos] == b'\n')) { pos++ }
                let funcStart = pos
                while (pos < bytes.size && JsIdentByte(bytes[pos])) { pos++ }
                if (pos > funcStart) {
                    let name = String.fromUtf8(bytes[funcStart..pos])
                    out[name] = name
                }
                sawAttr = false
            } else if (sawAttr && (token == "class" || token == "struct" || token == "interface" ||
                token == "enum" || token == "let" || token == "var" || token == "prop" ||
                token == "init" || token == "macro" || token == "type" || token == "extend")) {
                sawAttr = false
            }
            continue
        }
        pos++
    }
}

private func generateStandaloneGlue(exports: Array<String>): String {
    let _ = exports
    return """
export async function load(input, options = {}) {
  const decoder = new TextDecoder();
  let memory = null;
  const onStdout = options.stdout ?? (s => globalThis.console?.log?.(s));
  const onStderr = options.stderr ?? (s => globalThis.console?.error?.(s));
  const imports = {
    cj: {
      print(ptr, len, fd) {
        const text = decoder.decode(new Uint8Array(memory.buffer, ptr >>> 0, len >>> 0));
        if (fd === 2) onStderr(text); else onStdout(text);
      },
      panic(ptr, len) {
        const msg = decoder.decode(new Uint8Array(memory.buffer, ptr >>> 0, len >>> 0));
        throw new Error('Cangjie panic: ' + msg);
      },
    },
    ...(options.imports ?? {}),
  };
  let mod;
  if (input instanceof WebAssembly.Module) mod = input;
  else if (typeof Response !== 'undefined' && input instanceof Response) mod = await WebAssembly.compileStreaming(input);
  else mod = await WebAssembly.compile(input);
  const inst = await WebAssembly.instantiate(mod, imports);
  memory = inst.exports.memory;
  return { ...inst.exports, memory, instance: inst, dispose() {} };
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
    } else {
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
        else if (UInt32(r) < 0x20u32) { sb.append(" ") }
        else { sb.append(r) }
    }
    return sb.toString()
}

private func makeErrorJson(code: String, message: String, elapsedMs: Int64): String {
    let diags = ArrayList<(String, String, Int64, Int64, String, String)>()
    diags.add(("error", "", 0, 0, code, message))
    return buildResultJson(false, diags, 0, Array<String>(), elapsedMs, None)
}

private func buildResultJson(
    ok: Bool,
    diags: ArrayList<(String, String, Int64, Int64, String, String)>,
    wasmSize: Int64,
    exports: Array<String>,
    elapsedMs: Int64,
    jsGlue: Option<String>
): String {
    let sb = StringBuilder("{\"ok\":")
    sb.append(if (ok) { "true" } else { "false" })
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
    ok: Bool,
    diags: ArrayList<(String, String, Int64, Int64, String, String)>,
    irFileCount: Int64,
    llBytes: Int64,
    exports: Array<String>,
    ldArgs: Array<String>,
    elapsedMs: Int64,
    jsGlue: Option<String>
): String {
    let sb = StringBuilder("{\"ok\":")
    sb.append(if (ok) { "true" } else { "false" })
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
    sb.append("],\"stats\":{\"llBytes\":${llBytes},\"irFileCount\":${irFileCount},\"compileMs\":${elapsedMs},\"exports\":[")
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
    init(s: String) { bytes = s.toArray() }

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
    func readString(): String {
        skipWs()
        if (pos >= bytes.size || bytes[pos] != b'"') { return "" }
        pos++
        let out = ArrayList<UInt8>()
        while (pos < bytes.size) {
            let b = bytes[pos]
            pos++
            if (b == b'"') { break }
            if (b == b'\\' && pos < bytes.size) {
                let esc = bytes[pos]
                pos++
                if (esc == b'n') { out.add(b'\n') }
                else if (esc == b'r') { out.add(b'\r') }
                else if (esc == b't') { out.add(b'\t') }
                else if (esc == b'"') { out.add(b'"') }
                else if (esc == b'\\') { out.add(b'\\') }
                else if (esc == b'/') { out.add(b'/') }
                else if (esc == b'u' && pos + 4 <= bytes.size) {
                    var cp: UInt32 = 0u32
                    for (k in 0..4) {
                        let h = bytes[pos + k]
                        let d: UInt32 = if (h >= b'0' && h <= b'9') { UInt32(h - b'0') }
                            else if (h >= b'a' && h <= b'f') { UInt32(h - b'a' + 10u8) }
                            else if (h >= b'A' && h <= b'F') { UInt32(h - b'A' + 10u8) }
                            else { 0u32 }
                        cp = (cp << 4) | d
                    }
                    pos += 4
                    if (cp < 0x80u32) {
                        out.add(UInt8(cp))
                    } else if (cp < 0x800u32) {
                        out.add(UInt8(0xC0u32 | (cp >> 6)))
                        out.add(UInt8(0x80u32 | (cp & 0x3Fu32)))
                    } else {
                        out.add(UInt8(0xE0u32 | (cp >> 12)))
                        out.add(UInt8(0x80u32 | ((cp >> 6) & 0x3Fu32)))
                        out.add(UInt8(0x80u32 | (cp & 0x3Fu32)))
                    }
                } else {
                    out.add(esc)
                }
            } else {
                out.add(b)
            }
        }
        return String.fromUtf8(out.toArray())
    }
    func readBool(): Bool {
        skipWs()
        if (pos + 4 <= bytes.size && bytes[pos] == b't') { pos += 4; return true }
        if (pos + 5 <= bytes.size && bytes[pos] == b'f') { pos += 5; return false }
        skipValue()
        return false
    }
    func skipValue(): Unit {
        let ch = peek()
        if (ch == b'"') { let _ = readString(); return }
        if (ch == b'{') {
            pos++
            while (pos < bytes.size && peek() != b'}') {
                let _ = readString()
                let _ = eat(b':')
                skipValue()
                let _ = eat(b',')
            }
            let _ = eat(b'}')
            return
        }
        if (ch == b'[') {
            pos++
            while (pos < bytes.size && peek() != b']') {
                skipValue()
                let _ = eat(b',')
            }
            let _ = eat(b']')
            return
        }
        while (pos < bytes.size) {
            let b = bytes[pos]
            if (b == b',' || b == b'}' || b == b']' || b == b' ' || b == b'\n' || b == b'\r' || b == b'\t') { break }
            pos++
        }
    }
}

private func parseCompileRequest(json: String): CompileRequest {
    let req = CompileRequest()
    let c = JsonCursor(json)
    if (!c.eat(b'{')) { return req }
    while (c.pos < c.bytes.size && c.peek() != b'}') {
        let key = c.readString()
        let _ = c.eat(b':')
        if (key == "files") {
            if (c.eat(b'[')) {
                while (c.pos < c.bytes.size && c.peek() != b']') {
                    if (c.eat(b'{')) {
                        var fpath = "main.cj"
                        var fcontent = ""
                        while (c.pos < c.bytes.size && c.peek() != b'}') {
                            let fk = c.readString()
                            let _ = c.eat(b':')
                            if (fk == "path") { fpath = c.readString() }
                            else if (fk == "content") { fcontent = c.readString() }
                            else { c.skipValue() }
                            let _ = c.eat(b',')
                        }
                        let _ = c.eat(b'}')
                        req.files.add((fpath, fcontent))
                    } else {
                        c.skipValue()
                    }
                    let _ = c.eat(b',')
                }
                let _ = c.eat(b']')
            } else {
                c.skipValue()
            }
        } else if (key == "source") {
            req.files.add(("main.cj", c.readString()))
        } else if (key == "entry") {
            if (c.peek() == b'"') { req.entry = c.readString() } else { c.skipValue() }
        } else if (key == "outputType") {
            if (c.peek() == b'"') { req.outputType = c.readString() } else { c.skipValue() }
        } else if (key == "optLevel") {
            if (c.peek() == b'"') { req.optLevel = c.readString() } else { c.skipValue() }
        } else if (key == "packageName") {
            if (c.peek() == b'"') { req.packageName = c.readString() } else { c.skipValue() }
        } else if (key == "backend" || key == "backendMode") {
            if (c.peek() == b'"') { req.backend = c.readString() } else { c.skipValue() }
        } else if (key == "flags") {
            if (c.eat(b'{')) {
                while (c.pos < c.bytes.size && c.peek() != b'}') {
                    let fk = c.readString()
                    let _ = c.eat(b':')
                    if (fk == "jspi") { req.flagJspi = c.readBool() }
                    else if (fk == "stackSwitching") { req.flagStackSwitching = c.readBool() }
                    else if (fk == "wideArithmetic") { req.flagWideArithmetic = c.readBool() }
                    else if (fk == "fp16") { req.flagFp16 = c.readBool() }
                    else if (fk == "tailCall") { req.flagTailCall = c.readBool() }
                    else if (fk == "relaxedSimd") { req.flagRelaxedSimd = c.readBool() }
                    else { c.skipValue() }
                    let _ = c.eat(b',')
                }
                let _ = c.eat(b'}')
            } else {
                c.skipValue()
            }
        } else {
            c.skipValue()
        }
        let _ = c.eat(b',')
    }
    return req
}
