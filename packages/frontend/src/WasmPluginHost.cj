package cjcj::frontend

import cjcj::ast.{ASTKindName, CallExpr, Decl, FuncDecl, MainDecl, MemberAccess, Node, Package, RefExpr,
    VisitAction, Walker}
import cjcj::chir.{ArenaPhase5BWirePackage, ToCHIRPhase, ToCHIRPhaseIndex}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::meta_transformation.*
import cjcj::utils.FileUtil
import std.collection.*
import std.sort.sort
import std.convert.*
import cjcj::option.IsPluginName
@When[os != "JS"]
import std.env.{getVariable, getTempDirectory}
@When[os != "JS"]
import std.fs.{Directory, File, OpenMode, removeIfExists}
@When[os != "JS"]
import std.io.{ByteBuffer, InputStream}
@When[os != "JS"]
import std.process.{launch, ProcessRedirect}
@When[os != "JS"]
import std.time.MonoTime

private const MAX_JSON = 16777216
private const MAX_CHIR = 268435456

func PluginLength(n: Int64): Array<UInt8> {
    Array<UInt8>(4, { i => UInt8((n >> (i * 8)) & 255) })
}

private func LengthAt(bytes: Array<UInt8>, start: Int64, limit: Int64): Int64 {
    if (bytes.size < start + 4) { throw IllegalArgumentException("truncated plugin frame") }
    var length = 0i64
    for (i in 0..4) { length = length | (Int64(bytes[start + i]) << (i * 8)) }
    if (length > limit || length > bytes.size - start - 4) {
        throw IllegalArgumentException("invalid plugin frame length")
    }
    return length
}

func ReadPluginFrame(bytes: Array<UInt8>): (PluginJson, Array<UInt8>) {
    let end = 4 + LengthAt(bytes, 0, MAX_JSON)
    let size = LengthAt(bytes, end, MAX_CHIR)
    if (end + 4 + size != bytes.size) { throw IllegalArgumentException("trailing plugin output") }
    let response = PluginJsonReader(bytes[4..end]).parse()
    let _ = response.field("diagnostics")
    return (response, bytes[end + 4..])
}

@When[os != "JS"]
private func ReadPluginPipe(input: InputStream, limit: Int64): Array<UInt8> {
    let out = ByteBuffer()
    let buf = Array<UInt8>(32768, repeat: 0)
    var total = 0i64
    while (true) {
        let n = input.read(buf)
        if (n == 0) { break }
        total += n
        if (total > limit) { throw IllegalArgumentException("plugin output limit exceeded") }
        out.write(buf[..n])
    }
    return out.bytes()
}

@When[os != "JS"]
private func RunPluginProcess(command: String, args: Array<String>, json: Array<UInt8>, binary: Array<UInt8>):
    (Int64, Array<UInt8>, String) {
    // std.process cannot half-close an input pipe. Supply a finite, read-only
    // stdin so guests can read to EOF and early exits cannot raise SIGPIPE.
    // No directory is preopened or made visible to the WASI guest.
    let dir = Directory.createTemp(getTempDirectory()).toString()
    let path = FileUtil.JoinPath(dir, "request")
    try {
        try (file = File(path, OpenMode.Write)) {
            file.write(PluginLength(json.size))
            file.write(json)
            file.write(PluginLength(binary.size))
            if (!binary.isEmpty()) { file.write(binary) }
        }
        let input = File(path, OpenMode.Read)
        try { return RunWasiCommand(command, args, input) } finally { input.close() }
    } finally {
        let _ = removeIfExists(dir, recursive: true)
    }
}

@When[os != "JS"]
func RunWasiCommand(command: String, args: Array<String>, input: File, timeout!: Duration = Duration.second * 15):
    (Int64, Array<UInt8>, String) {
    let start = MonoTime.now()
    func remaining(): Duration {
        let left = timeout - (MonoTime.now() - start)
        // A non-positive timeout means an unbounded wait in std.process.
        if (left <= Duration.Zero) { throw TimeoutException() }
        left
    }
    // Resolve the executable in the host. Never inherit runtime options
    // (in particular NODE_OPTIONS) or credentials into the child.
    let proc = launch(command, args, environment: HashMap<String, String>(), stdIn: ProcessRedirect.FromFile(input),
        stdOut: ProcessRedirect.Pipe, stdErr: ProcessRedirect.Pipe)
    try {
        // wait() closes the pipes, so start both drains and collect them before reaping.
        let errors = spawn { ReadPluginPipe(proc.stdErrPipe, 65536) }
        let output = spawn { ReadPluginPipe(proc.stdOutPipe, MAX_CHIR + MAX_JSON + 8) }
        let bytes = output.get(remaining())
        let stderr = errors.get(remaining())
        let code = proc.wait(timeout: remaining())
        return (code, bytes, String.fromUtf8(stderr))
    } catch (e: Exception) {
        try { proc.terminate(force: true) } catch (_: Exception) {}
        try { let _ = proc.wait() } catch (_: Exception) {}
        if (e is TimeoutException) {
            throw IllegalStateException("WASI plugin timed out after ${timeout.toMilliseconds()} ms")
        }
        throw e
    }
}

// Only expose stdio, clocks, random data and process-local WASI operations.
// In particular no path_*, sock_*, inherited environment or preopened dirs.
private const NODE_RUNNER = """
const wasi = new (require('node:wasi').WASI)({
  version:'preview1', args:['plugin'], env:{}, preopens:{}, returnOnExit:true
});
const moduleBytes = require('node:fs').readFileSync(process.argv[1]);
const mod = new WebAssembly.Module(moduleBytes);
const allowed = new Set(['args_get','args_sizes_get','environ_get','environ_sizes_get',
  'clock_res_get','clock_time_get','random_get','sched_yield','proc_exit','poll_oneoff',
  'fd_prestat_get','fd_read','fd_write','fd_fdstat_get','fd_close','fd_seek','fd_tell','fd_sync']);
const imports = Object.create(null);
for (const {module,name,kind} of WebAssembly.Module.imports(mod)) {
  if (module !== 'wasi_snapshot_preview1' || kind !== 'function' ||
      !Object.hasOwn(wasi.wasiImport, name)) throw Error('invalid WASI import');
  imports[name] = allowed.has(name) ? wasi.wasiImport[name] : () => 76;
}
process.exitCode = wasi.start(new WebAssembly.Instance(mod,{wasi_snapshot_preview1:imports}));
"""

@When[os != "JS"]
private func FindWasiTool(tool: String): Option<String> {
    @When[os == "Windows"]
    let name = tool + ".exe"
    @When[os != "Windows"]
    let name = tool
    @When[os == "Windows"]
    let delimiter = ";"
    @When[os != "Windows"]
    let delimiter = ":"
    for (dir in (getVariable("PATH") ?? "").split(delimiter) where !dir.isEmpty()) {
        let path = FileUtil.FindProgramByName(name, [dir])
        if (!path.isEmpty() && !FileUtil.IsDir(path)) { return Some(path) }
    }
    return None
}

// Probe the format and choose the runtime once per registration. Never
// replay a hook on another runtime after the plugin has started execution.
@When[os != "JS"]
private class WasiRunner {
    private let path: String
    private let core: Bool
    private var wasmtime = FindWasiTool("wasmtime")
    private let node = FindWasiTool("node")

    init(path: String) {
        this.path = path
        let header = Array<UInt8>(8, repeat: 0)
        try (file = File(path, OpenMode.Read)) {
            if (file.read(header) != 8 || header[..4] != [0u8, 97u8, 115u8, 109u8]) {
                throw IllegalArgumentException("invalid WebAssembly header")
            }
        }
        core = header[4..8] == [1u8, 0u8, 0u8, 0u8]
        if (!core && header[4..8] != [13u8, 0u8, 1u8, 0u8]) {
            throw IllegalArgumentException("unsupported WebAssembly encoding")
        }
    }

    func invoke(stage: String, request: Array<UInt8>, binary: Array<UInt8>): Array<UInt8> {
        if (let Some(runtime) <- wasmtime) {
            let (code, bytes, error) = RunPluginProcess(runtime, ["run", "-S",
                "inherit-network=n,tcp=n,udp=n,allow-ip-name-lookup=n", "-W",
                "timeout=10s,max-memory-size=536870912", path], request, binary)
            if (code == 0) { return bytes }
            // Some Wasmtime versions cannot parse the EH instructions emitted by cjc.
            if (stage != "describe" || !core || !error.startsWith("Error: failed to parse WebAssembly module") ||
                !error.contains("exceptions proposal not enabled")) {
                throw IllegalStateException("wasmtime exited ${code}: ${error}")
            }
            wasmtime = None
        }
        if (!core) { throw IllegalStateException("WASI components require wasmtime") }
        let runtime = node ?? throw IllegalStateException("no compatible wasmtime or node WASI runner")
        // V8's old-space limit excludes Wasm linear memory (8192 x 64 KiB).
        let (code, bytes, error) = RunPluginProcess(runtime,
            ["--max-old-space-size=512", "--wasm-max-mem-pages=8192", "--no-warnings", "-e", NODE_RUNNER, "--", path],
            request, binary)
        if (code != 0) { throw IllegalStateException("node WASI exited ${code}: ${error}") }
        return bytes
    }
}

@When[os == "JS"]
private class WasiRunner {
    init(_: String) {}
    func invoke(_: String, _: Array<UInt8>, _: Array<UInt8>): Array<UInt8> {
        throw IllegalStateException("WASI plugins require a native compiler host")
    }
}

private func JsonList(items: ArrayList<String>): String {
    "[" + String.join(items.toArray(), delimiter: ",") + "]"
}

private func AnnotationNames(decl: Option<Decl>): String {
    let names = ArrayList<String>()
    if (let Some(d) <- decl && (let Some(annotations) <- d.GetAnnotationsOrNone())) {
        for (annotation in annotations) { names.add(PluginQuote(annotation.identifier.Val())) }
    }
    return JsonList(names)
}

private func CallName(call: CallExpr): String {
    let base = call.baseFunc ?? return ""
    if (let Some(ref) <- (base as RefExpr)) { return ref.ref.identifier.Val() }
    if (let Some(member) <- (base as MemberAccess)) { return member.field.Val() }
    return ""
}

func CallTarget(call: CallExpr): Option<Decl> {
    if (let Some(fn) <- call.resolvedFunction) { return Some(fn) }
    if (let Some(base) <- call.baseFunc) { return base.GetTarget() }
    return None
}

func PluginSummary(pkg: Package, sm: SourceManager): PluginPayload {
    let decls = ArrayList<String>()
    let calls = ArrayList<String>()
    let stack = ArrayList<Decl>()
    func location(p: Position): String {
        let path = PluginQuote(sm.GetSource(p.fileID).path)
        return "\"filePath\":${path},\"line\":${p.line},\"column\":${p.column}"
    }
    let _ = Walker(pkg, visitPre: { n: Node =>
        if (let Some(d) <- (n as Decl)) {
            if (n is FuncDecl || n is MainDecl) { stack.add(d) }
            let name = PluginQuote(d.identifier.Val())
            let signature = PluginQuote(d.GetTy().map(PluginSignature) ?? "")
            decls.add("{\"name\":${name},\"kind\":\"${ASTKindName(n.astKind)}\",\"signature\":${signature}," +
                "\"annotations\":${AnnotationNames(Some(d))},${location(n.begin)}}")
        }
        if (let Some(call) <- (n as CallExpr)) {
            let caller = if (stack.isEmpty()) { None<Decl> } else { Some(stack[stack.size - 1]) }
            let target = CallTarget(call)
            let callee = PluginQuote(target.map({ decl => decl.identifier.Val() }) ?? CallName(call))
            let name = PluginQuote(caller.map({ decl => decl.identifier.Val() }) ?? "")
            calls.add("{\"caller\":${name},\"callee\":${callee},\"callerAnnotations\":${AnnotationNames(caller)}," +
                "\"calleeAnnotations\":${AnnotationNames(target)},${location(n.begin)}}")
        }
        VisitAction.WALK_CHILDREN
    }, visitPost: { n: Node =>
        if (n is FuncDecl || n is MainDecl) { stack.remove(at: stack.size - 1) }
        VisitAction.WALK_CHILDREN
    }).Walk()
    return PluginPayload(",\"declarations\":${JsonList(decls)},\"calls\":${JsonList(calls)}")
}

// Stage-local, read-only summary. Keep just the last complete request so
// distinct option sets cannot pin a full copy of the AST per plugin.
class PluginPayload {
    private let summary: String
    private var prefix = ""
    private var bytes = Array<UInt8>()

    init(summary: String) { this.summary = summary }

    func encode(header: String): Array<UInt8> {
        if (header != prefix) {
            bytes = (header + summary + "}").toArray()
            prefix = header
        }
        bytes
    }
}

class ProtocolPlugin <: CompilerPlugin {
    private let send: (String, Array<UInt8>, Array<UInt8>) -> (PluginJson, Array<UInt8>)
    var v2 = false
    private var specs = ArrayList<PluginJson>()

    init(send: (String, Array<UInt8>, Array<UInt8>) -> (PluginJson, Array<UInt8>)) {
        this.send = send
    }

    init(path: String) {
        let runner = WasiRunner(path)
        send = { stage, json, bytes => ReadPluginFrame(runner.invoke(stage, json, bytes)) }
    }

    init(dispatch: CFunc<(CString) -> CString>) {
        send = { _, json, _ => (CallNative(dispatch, json), Array<UInt8>()) }
    }

    private static func CallNative(dispatch: CFunc<(CString) -> CString>, json: Array<UInt8>): PluginJson {
        var reply = ""
        try (req = unsafe { LibC.mallocCString(String.fromUtf8(json)) }.asResource()) {
            let response = unsafe { dispatch(req.value) }
            if (response.isNull()) { throw IllegalStateException("null native response") }
            try (result = response.asResource()) {
                reply = result.value.toString()
            }
        }
        return PluginJsonReader(reply.toArray()).parse()
    }

    func validate(id: String, options: HashMap<String, String>): Unit {
        let keys = ArrayList<String>()
        for (spec in specs) {
            let key = spec.required("name").stringValue()
            if (!IsPluginName(key) || keys.contains(key)) { throw IllegalArgumentException("invalid option " + key) }
            keys.add(key)
        }
        for (key in options.keys() where !keys.contains(key)) {
            let valid = String.join(keys.toArray(), delimiter: ", ")
            throw IllegalArgumentException("unknown option ${id}:${key} (valid options: ${valid})")
        }
        for (spec in specs) {
            let key = spec.required("name").stringValue()
            let kind = spec.required("kind").stringValue()
            if (!options.contains(key) && spec.required("required").boolValue()) {
                throw IllegalArgumentException("missing required option ${id}:${key}")
            }
            var fallback = spec.required("defaultVal").stringValue()
            if (fallback.isEmpty() && kind == "BOOL") { fallback = "false" }
            if (fallback.isEmpty() && kind == "INT") { fallback = "0" }
            let value = options.get(key) ?? fallback
            let valid = match (kind) {
                case "BOOL" => value == "true" || value == "false"
                case "INT" => Int64.tryParse(value).isSome()
                case "STRING" => true
                case _ => false
            }
            if (!valid) { throw IllegalArgumentException("expected ${kind} for ${id}:${key}, got '${value}'") }
            options[key] = value
        }
    }

    func request(stage: String, ctx: PluginContext, summary: String): PluginJson {
        request(stage, ctx, PluginPayload(summary))
    }

    func request(stage: String, ctx: PluginContext, payload: PluginPayload): PluginJson {
        let (reply, _) = invoke(stage, context: context(ctx), payload: payload)
        if (let Some(err) <- reply.field("failure")) { throw IllegalArgumentException(err.stringValue()) }
        return reply
    }

    private func invoke(stage: String, context!: String = "", binary!: Array<UInt8> = [],
        payload!: Option<PluginPayload> = None): (PluginJson, Array<UInt8>) {
        let header = "{\"abiVersion\":1,\"stage\":\"${stage}\"${context}"
        let json = if (let Some(p) <- payload) { p.encode(header) } else { (header + "}").toArray() }
        if (json.size > MAX_JSON || binary.size > MAX_CHIR) { throw IllegalArgumentException("plugin input too large") }
        let (result, bytes) = send(stage, json, binary)
        if (binary.isEmpty() && !bytes.isEmpty()) { throw IllegalArgumentException("unexpected CHIR output") }
        if (stage != "on-parse" && !result.list("sources").isEmpty()) {
            throw IllegalArgumentException("source patches require on-parse")
        }
        return (result, bytes)
    }

    public func describe(): PluginDescriptor {
        let (d, _) = invoke("describe")
        v2 = d.field("protocol")?.numberValue() == Some(2i64)
        if (v2) { specs = d.list("options") }
        let abi = d.required("abiVersion").numberValue()
        let stages = d.required("stages").numberValue()
        let priority = d.field("priority")?.numberValue() ?? 0
        if (abi != Int64(PLUGIN_ABI_VERSION) || stages <= 0 || stages > Int64(PLUGIN_ALL_STAGES) ||
            priority < Int64(Int32.Min) || priority > Int64(Int32.Max)) {
            throw IllegalArgumentException("invalid WASI descriptor (expected ABI ${PLUGIN_ABI_VERSION})")
        }
        return PluginDescriptor(d.required("id").stringValue(), d.required("version").stringValue(),
            UInt32(abi), Int32(priority), UInt32(stages), incremental: d.field("incremental")?.boolValue() ?? true)
    }

    private func context(ctx: PluginContext): String {
        let fields = ArrayList<String>()
        for ((k, v) in ctx.options) { fields.add(PluginQuote(k) + ":" + PluginQuote(v)) }
        sort(fields)
        let options = String.join(fields.toArray(), delimiter: ",")
        return ",\"packageName\":${PluginQuote(ctx.packageName)},\"targetTriple\":${PluginQuote(ctx.targetTriple)}," +
            "\"options\":{${options}}"
    }

    private func report(ctx: PluginContext, result: PluginJson): Unit {
        for (d in result.list("diagnostics")) {
            let severity = match (d.required("severity").stringValue()) {
                case "error" => PluginDiagSeverity.ERROR
                case "warning" => PluginDiagSeverity.WARNING
                case "note" => PluginDiagSeverity.NOTE
                case _ => throw IllegalArgumentException("invalid diagnostic severity")
            }
            let hint = match (d.field("hint")) {
                case Some(PluginJson.Null) | None => None<String>
                case Some(value) => Some(value.stringValue())
            }
            let line = d.field("line")?.numberValue() ?? 0
            let column = d.field("column")?.numberValue() ?? 0
            if (line < 0 || column < 0 || line > Int64(Int32.Max) || column > Int64(Int32.Max)) {
                throw IllegalArgumentException("invalid diagnostic coordinates")
            }
            ctx.emit(PluginDiagnostic(severity, d.required("message").stringValue(),
                d.field("filePath")?.stringValue() ?? "", Int32(line), Int32(column), hint))
        }
    }

    func runSummary(stage: String, ctx: PluginContext, payload: PluginPayload): ArrayList<PluginJson> {
        let (result, _) = invoke(stage, context: context(ctx), payload: payload)
        report(ctx, result)
        result.list("sources")
    }

    public func onParse(ctx: AstPluginContext): Unit {
        for (patch in runSummary("on-parse", ctx, PluginSummary(ctx.pkg, ctx.sources))) {
            ctx.addSource(patch.required("fileName").stringValue(), patch.required("source").stringValue())
        }
    }

    public func onSema(ctx: SemaPluginContext): Unit {
        let _ = runSummary("on-sema", ctx, PluginSummary(ctx.pkg, ctx.sources))
    }

    private func transform(ctx: ChirPluginContext, post: Bool): Unit {
        let wire = if (post) {
            ArenaPhase5BWirePackage(ctx.arena, phase: Some(ToCHIRPhaseIndex(ToCHIRPhase.OPT)))
        } else { ArenaPhase5BWirePackage(ctx.arena) }
        try (data = ChirArenaSerializer.Serialize(wire)) {
            let stage = if (post) { "on-chir-post-opt" } else { "on-chir-pre-opt" }
            let (result, bytes) = invoke(stage, context: context(ctx), binary: data.GetBufferArray())
            report(ctx, result)
            if (!bytes.isEmpty()) {
                let handle = unsafe { acquireArrayRawData(bytes) }
                try { ctx.arena = ChirArenaDeserializer.DeserializePackage(handle.pointer, bytes.size) }
                finally { unsafe { releaseArrayRawData(handle) } }
            }
        }
    }

    public func onChirPreOpt(ctx: ChirPluginContext): Unit { transform(ctx, false) }
    public func onChirPostOpt(ctx: ChirPluginContext): Unit { transform(ctx, true) }
}
