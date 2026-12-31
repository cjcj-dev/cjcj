package cjcj::frontend

import cjcj::ast.{AddCurFile, Package}
import cjcj::chir.{ArenaPhase5BWirePackage, ARENA_INVALID_ID, ChirArenaPackage, ChirArenaVerifier}
import cjcj::chir.opt.RebindArenaPipelineMetadata
import cjcj::incremental_compilation.PluginFingerprint
import cjcj::macro_pkg.{GetMethodPointer, GetTaskRuntimeMethodPointer, RuntimeHandle}
import cjcj::meta_transformation.*
import cjcj::option.{IsPluginName, OSType}
import cjcj::parse.Parser
import cjcj::utils.FileUtil
import std.collection.*
import std.sync.Mutex

private class LegacyPlugin <: CompilerPlugin {
    private static let lock = Mutex()
    private let path: String
    private let id: String

    init(path: String, order: Int64) {
        this.path = path
        id = "legacy-${order}"
    }

    public func describe(): PluginDescriptor {
        return PluginDescriptor(id, "legacy", PLUGIN_ABI_VERSION, 0, PLUGIN_STAGE_CHIR_PRE_OPT)
    }

    public func onChirPreOpt(ctx: ChirPluginContext): Unit {
        // Only the old protocol owns a global output buffer.
        synchronized(lock) {
            try (plugin = ExecutePlugin()) {
                if (!plugin.SerializePackage(ArenaPhase5BWirePackage(ctx.arena)) || !plugin.Execute(path)) {
                    throw IllegalStateException("executeCHIRPlugins failed")
                }
                let result = plugin.DeserializePluginResult()
                if (!plugin.FreeCachedData()) { throw IllegalStateException("failed to release plugin result") }
                ctx.arena = result ?? throw IllegalArgumentException("invalid legacy CHIR result")
            }
        }
    }
}

private func LoadNativePlugin(path: String, order: Int64): CompilerPlugin {
    // The compiler already owns the Cangjie runtime. Keep the image loaded
    // while the GC may still trace plugin objects and their type metadata.
    let initPtr = GetTaskRuntimeMethodPointer("LoadCJLibraryWithInit")
    if (initPtr.isNull()) { throw IllegalStateException("missing LoadCJLibraryWithInit") }
    try (name = unsafe { LibC.mallocCString(path) }.asResource()) {
        if (unsafe { CFunc<(CString) -> Int32>(initPtr)(name.value) } != 0) {
            throw IllegalStateException("could not initialize plugin library")
        }
    }
    let handle = RuntimeHandle(path)
    handle.opened = true
    handle.runtimeManaged = true
    let dispatch = GetMethodPointer(handle, "cjcj_plugin_v2_dispatch")
    if (!dispatch.isNull()) {
        let invoke = CFunc<(CString) -> CString>(dispatch)
        let freePtr = GetMethodPointer(handle, "cjcj_plugin_v2_free")
        let release: Option<CFunc<(CString) -> Unit>> = if (freePtr.isNull()) {
            None
        } else {
            Some(CFunc<(CString) -> Unit>(freePtr))
        }
        return ProtocolPlugin(invoke, release: release)
    }
    let entry = GetMethodPointer(handle, "cjcj_plugin_register_v1")
    if (entry.isNull()) {
        if (GetMethodPointer(handle, "executeCHIRPlugins").isNull()) {
            throw IllegalArgumentException("missing cjcj_plugin_v2_dispatch, cjcj_plugin_register_v1 or executeCHIRPlugins")
        }
        return LegacyPlugin(path, order)
    }
    let register = CFunc<(Int64) -> Bool>(entry)
    return PluginHostRegistry.load({ token => unsafe { register(token) } })
}

private class LoadedPlugin {
    let plugin: CompilerPlugin
    let descriptor: PluginDescriptor
    let options: HashMap<String, String>

    init(plugin: CompilerPlugin, opts: GlobalOptions) {
        this.plugin = plugin
        descriptor = plugin.describe()
        if (!IsPluginName(descriptor.id) || descriptor.version.isEmpty() || descriptor.stages == 0 ||
            descriptor.stages > PLUGIN_ALL_STAGES || descriptor.abiVersion != PLUGIN_ABI_VERSION) {
            throw IllegalArgumentException("invalid descriptor for '${descriptor.id}' (expected ABI ${PLUGIN_ABI_VERSION})")
        }
        options = (opts.pluginOptions.get(descriptor.id) ?? HashMap<String, String>()).clone()
        if (let Some(protocol) <- (plugin as ProtocolPlugin) && protocol.v2) {
            protocol.validate(descriptor.id, options)
        }
    }
}

private class AstStageCache {
    var snapshot: Option<PluginSnapshot> = None
    var summary: Option<PluginPayload> = None

    func invalidate(): Unit {
        snapshot = None
        summary = None
    }
}

class CompilerPlugins {
    private let ordered = ArrayList<LoadedPlugin>()
    // A runner selects its runtime once, including the describe-only
    // Wasmtime fallback. Duplicate registrations share only that runner.
    private let runners = HashMap<String, WasiRunner>()
    var incremental = true
    var lowering = false

    func close(): Unit {
        ordered.clear()
        var firstError: Option<Exception> = None
        for (runner in runners.values()) {
            try {
                runner.close()
            } catch (e: Exception) {
                if (let None <- firstError) { firstError = Some(e) }
            }
        }
        runners.clear()
        if (let Some(e) <- firstError) { throw e }
    }

    func load(opts: GlobalOptions, diag: DiagnosticEngine,
        makeRunner!: (String) -> WasiRunner = { path => WasiRunner(path) }): Bool {
        close()
        incremental = true
        lowering = false
        var current = ""
        try {
            if (opts.enIncrementalCompilation) { opts.pluginFingerprint = PluginFingerprint(opts) }
            for (input in opts.pluginPaths) {
                current = input
                let path = FileUtil.GetAbsPath(input) ?? throw IllegalArgumentException("file not found")
                let plugin: CompilerPlugin = if (path.endsWith(".wasm")) {
                    let runner = runners.get(path) ?? makeRunner(path)
                    runners[path] = runner
                    ProtocolPlugin(runner)
                } else {
                    LoadNativePlugin(path, ordered.size)
                }
                add(plugin, opts)
            }
            return true
        } catch (e: Exception) {
            close()
            diag.Diagnose(DiagCategory.OTHER, DEFAULT_POSITION, "cannot load plugin ${current}: ${e.message}")
            return false
        }
    }

    func add(plugin: CompilerPlugin, opts: GlobalOptions): Unit {
        let item = LoadedPlugin(plugin, opts)
        if (let Some(p) <- (plugin as ProtocolPlugin) && p.v2 &&
            (item.descriptor.stages & (PLUGIN_STAGE_CHIR_PRE_OPT | PLUGIN_STAGE_CHIR_POST_OPT)) != 0) {
            lowering = true
        }
        incremental = incremental && item.descriptor.incremental
        // Insert after all equal priorities, preserving command-line order.
        var pos = ordered.size
        while (pos > 0 && ordered[pos - 1].descriptor.priority > item.descriptor.priority) { pos-- }
        ordered.add(item, at: pos)
    }

    private func run(ci: CompilerInstance, stage: UInt32, name: String,
        invoke: (CompilerPlugin, PluginContext, String) -> Unit): Bool {
        for (item in ordered where (item.descriptor.stages & stage) != 0) {
            let id = item.descriptor.id
            let ctx = PluginContext(item.options.clone(), name, ci.invocation.globalOptions.target.GetEffectiveTripleString(),
                { d => ci.diag.EmitPluginDiagnostic(id, d) })
            try {
                invoke(item.plugin, ctx, id)
            } catch (e: Exception) {
                ctx.emitError("plugin hook failed: ${e.message}")
                return false
            }
            if (ci.diag.GetErrorCount() != 0) { return false }
        }
        return true
    }

    private func runAst(ci: CompilerInstance, pkg: Package, parse: Bool): Bool {
        let stage = if (parse) { PLUGIN_STAGE_PARSE } else { PLUGIN_STAGE_SEMA }
        let sm = ci.GetSourceManager()
        // The protocols have different wire formats. Build each lazily and
        // never carry a snapshot across packages, stages or compilations.
        let cache = AstStageCache()
        return run(ci, stage, pkg.fullPackageName, { plugin, ctx, id =>
            if (let Some(p) <- (plugin as ProtocolPlugin)) {
                if (p.v2) {
                    let view = cache.snapshot ?? PluginSnapshot(ci, pkg, parse)
                    cache.snapshot = Some(view)
                    if (!RunAstHook(ci, pkg, p, ctx, id, parse, view)) { return }
                } else {
                    let payload = cache.summary ?? PluginSummary(pkg, sm)
                    cache.summary = Some(payload)
                    let sources = p.runSummary(if (parse) { "on-parse" } else { "on-sema" }, ctx, payload)
                    if (sources.isEmpty()) { return }
                    for (patch in sources) { AddPluginSource(ci, pkg, id, patch.text("fileName"), patch.text("source")) }
                }
            } else if (parse) {
                plugin.onParse(AstPluginContext(ctx, pkg, sm, { file, source =>
                    AddPluginSource(ci, pkg, id, file, source)
                }))
            } else {
                plugin.onSema(SemaPluginContext(ctx, pkg, sm, ci.faithfulSemaInstance.getOrThrow().typeManager))
            }
            // Native hooks can mutate the borrowed AST directly. Protocol
            // hooks reach here only after a source or body edit.
            cache.invalidate()
            if (parse) { AddCurFile(pkg) }
        })
    }

    func parse(ci: CompilerInstance): Bool {
        for (pkg in ci.GetSourcePackages()) {
            for (file in pkg.files) {
                for (decl in file.decls) { PreservePluginAnnotations(ci.GetSourceManager(), decl) }
            }
            if (!runAst(ci, pkg, true)) { return false }
        }
        return true
    }

    func sema(ci: CompilerInstance): Bool {
        if (ordered.isEmpty()) { return true }
        for (pkg in ci.GetSourcePackages()) {
            if (lowering) { PreparePluginImports(ci, pkg) }
            if (!runAst(ci, pkg, false)) { return false }
        }
        return true
    }

    func chir(ci: CompilerInstance, arena: ChirArenaPackage, stage: UInt32): Option<ChirArenaPackage> {
        if (ordered.isEmpty()) { return Some(arena) }
        let current = [arena]
        let ok = run(ci, stage, arena.name, { plugin, ctx, id =>
            let hook = ChirPluginContext(ctx, current[0])
            if (let Some(p) <- (plugin as ProtocolPlugin) && p.v2) {
                hook.arena = current[0].Clone()
                RunIrHook(ci, hook.arena, p, ctx, id, stage == PLUGIN_STAGE_CHIR_PRE_OPT)
            } else if (stage == PLUGIN_STAGE_CHIR_PRE_OPT) { plugin.onChirPreOpt(hook) } else { plugin.onChirPostOpt(hook) }
            let result = hook.arena
            if (result.name != arena.name || result.literalInit == ARENA_INVALID_ID) {
                throw IllegalArgumentException("invalid CHIR package")
            }
            for (i in 0..result.FunctionCount()) {
                if (let Some(body) <- result.GetBody(i)) { ChirArenaVerifier.Verify(body) }
            }
            if (!refEq(current[0], result)) { RebindArenaPipelineMetadata(current[0], result) }
            current[0] = result
        })
        return if (ok) { Some(current[0]) } else { None }
    }
}

func AddPluginSource(ci: CompilerInstance, pkg: Package, id: String, file: String, source: String): Unit {
    if (!IsPluginName(file) || !file.endsWith(".cj")) { throw IllegalArgumentException("invalid generated filename") }
    let path = "__plugins__/${pkg.fullPackageName}/${id}/${file}"
    let sm = ci.GetSourceManager()
    if (let Some(_) <- sm.TryGetFileID(path)) { throw IllegalArgumentException("duplicate generated file: " + path) }
    let index = sm.AddSource(path, source, packageName: Some(pkg.fullPackageName))
    let parser = Parser(index, source, ci.diag.AsBasicDiagnosticEngine(), sm)
        .EnableCustomAnno()
        .SetWasmJsInteropEnabled(ci.invocation.globalOptions.target.os == OSType.JS)
    parser.SetCompileOptions(ci.invocation.globalOptions)
    let ast = parser.ParseTopLevel()
    if (let Some(spec) <- ast.packageSpec && spec.GetPackageName() != pkg.fullPackageName) {
        throw IllegalArgumentException("generated package name mismatch")
    }
    ast.curPackage = Some(pkg)
    ast.indexOfPackage = UInt64(pkg.files.size)
    pkg.files.add(ast)
    AddCurFile(ast)
    for (decl in ast.decls) { PreservePluginAnnotations(sm, decl) }
    ci.importManager.getOrThrow().IndexGeneratedFile(pkg, ast)
}
