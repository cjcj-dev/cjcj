package cjcj::driver

import std.collection.*
import std.fs.File
import cjcj::incremental_compilation.AtomicWriteBytes
import cjcj::option.ID

// WASI 0.2 and 0.3 wrap the statically linked core module in a component.
public class Wasm_CJNATIVE <: Gnu {
    private var wasmTools: String = ""
    private var adapter: String = ""

    public init(driver: Driver, driverOptions: DriverOptions, backendCmds: ArrayList<ToolBatch>) {
        super(driver, driverOptions, backendCmds)
    }

    private func IsP3(): Bool { return driverOptions.target.os == OSType.WASIP3 }

    // wasm32-wasip1 is the current name of wasm32-wasi. Newer wasi-sdk sysroots use it for the library
    // directory, while wasi-sysroot 21 only has the legacy name.
    private func WasiSysrootLibPath(): String {
        let lib = FileUtil.JoinPath(driver.cangjieHome, "third_party/wasi-sysroot/lib")
        if (driverOptions.target.IsWasiComponent()) {
            let root = if (driverOptions.customizedSysroot) { FileUtil.JoinPath(driverOptions.sysroot, "lib") }
                else { lib }
            let p3 = FileUtil.JoinPath(root, "wasm32-wasip3")
            if (IsP3() && FileUtil.FileExist(FileUtil.JoinPath(p3, "libc.a"))) { return p3 }
            // wasi-sdk 25 has no P3 libc. Its P2 libc runs on the 0.2 interfaces that a P3 host still provides.
            return FileUtil.JoinPath(root, "wasm32-wasip2")
        }
        let threads = if (driverOptions.wasmThreads) { "-threads" } else { "" }
        let current = FileUtil.JoinPath(lib, "wasm32-wasip1" + threads)
        if (FileUtil.FileExist(FileUtil.JoinPath(current, "libc.a"))) { return current }
        return FileUtil.JoinPath(lib, "wasm32-wasi" + threads)
    }

    private func CangjieLibPath(): String {
        let target = driverOptions.GetCangjieLibTargetPathName()
        if (driverOptions.wasmThreads) {
            let threaded = FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "install-ON/lib"), target)
            if (FileUtil.FileExist(FileUtil.JoinPath(threaded, "libcangjie-std-core.a"))) { return threaded }
        }
        return FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "lib"), target)
    }

    // wasi-sdk 25 uses native sockets but still imports wasi_snapshot_preview1 for stdio, etc.
    // Only a final link needs the host encoder and the command/reactor-specific adapter.
    private func PrepareComponent(): Bool {
        let lib = WasiSysrootLibPath()
        let command = driverOptions.outputMode == OutputMode.EXECUTABLE
        let target = "wasm32-" + driverOptions.target.OSToString()
        // The driver itself lifts the P3 entry point, so a P3 command needs no adapter-provided run.
        let kind = if (command && !IsP3()) { "command" } else { "reactor" }
        adapter = if (driverOptions.wasmAdapter.isEmpty()) {
            FileUtil.JoinPath(lib, "wasi_snapshot_preview1." + kind + ".wasm")
        } else { driverOptions.wasmAdapter }
        let required = ArrayList<String>([FileUtil.JoinPath(lib, "libc.a"), adapter])
        if (command) { required.add(FileUtil.JoinPath(lib, "crt1-command.o")) }
        for (file in required) {
            if (!FileUtil.FileExist(file) || FileUtil.IsDir(file)) {
                eprintln("error: " + target + " " + kind + " needs " + file +
                    " (check --sysroot and --wasm-adapter)")
                return false
            }
        }
        let paths = ArrayList<String>(driverOptions.toolChainPaths)
        paths.add(FileUtil.JoinPath(driver.cangjieHome, "tools/wasm"))
        paths.add(all: driverOptions.environment.paths)
        wasmTools = FindToolPath(ToolName(ToolID.WASM_TOOLS), paths)
        if (wasmTools.isEmpty()) {
            eprintln("error: " + target + " needs wasm-tools for component encoding (use -B or PATH)")
            return false
        }
        return true
    }

    private func ComponentTemp(stem: String): String {
        return TempFileManager.Instance().CreateUniqueTempFileInfo(TempFileKind.O_EXE, stem: stem).filePath
    }

    private func ExportsWasiRun(path: String): Bool {
        let wit = FileUtil.ReadFileContent(path, Box<String>("")) ?? return false
        for (line in wit.split("\n")) {
            let declaration = line.trimAscii()
            if (declaration == "export wasi:cli/run;" || declaration.startsWith("export wasi:cli/run@")) {
                return true
            }
        }
        return false
    }

    // Links, encodes the WASI 0.2 layer with wasm-tools, then adds the 0.3 layer (see WasmP3Component.cj).
    private func AppendP3Component(link: Tool, core: String, output: String): Bool {
        let env = driverOptions.environment.allVariables
        let command = driverOptions.outputMode == OutputMode.EXECUTABLE
        let customAdapter = !driverOptions.wasmAdapter.isEmpty()
        var exports = ArrayList<WitExport>()
        var embedWit = !driverOptions.wasmWit.isEmpty()
        let placeholder = ComponentTemp("async")
        let socketsPlaceholder = ComponentTemp("sockets")
        try {
            if (embedWit) {
                let wit = ReadWit(driverOptions.wasmWit)
                // wasm-tools 1.217 rejects async WIT, so the driver lifts those worlds itself.
                if (WitUsesAsync(wit)) {
                    exports = WitWorldParser(wit).Exports(driverOptions.wasmWorld)
                    embedWit = false
                }
            }
            File.writeTo(placeholder, P3AsyncModule(placeholder: true))
            File.writeTo(socketsPlaceholder, P3SocketsModule(placeholder: true))
        } catch (e: Exception) {
            eprintln("error: cannot prepare WASI component " + output + ": " + e.message)
            return false
        }
        var previous = link
        var input = core
        if (embedWit) {
            let typed = ComponentTemp("typed")
            previous = AppendEmbed(link, core, typed)
            input = typed
        }
        let base = ComponentTemp("base")
        let encode = Tool(wasmTools, ToolType.BACKEND, env)
        encode.AppendArgs(["component", "new", input, "--adapt", "wasi_snapshot_preview1=" + adapter,
            "--adapt", P3_ASYNC_MODULE + "=" + placeholder,
            "--adapt", P3_SOCKETS_MODULE + "=" + socketsPlaceholder, "-o", base])
        previous.successors.add(encode)
        let validate = Tool(wasmTools, ToolType.BACKEND, env)
        validate.AppendArgs(["validate", base])
        encode.successors.add(validate)
        let asyncExports = exports
        // A world encoded by wasm-tools may export wasi:cli/run itself.
        let customRun = embedWit
        let finished = ComponentTemp("final")
        let tools = wasmTools
        validate.successors.add(Tool("PublishWasiP3Component", env, { =>
            let (ok, bytes, _) = FileUtil.ReadBinaryFileToBuffer(base)
            if (!ok) {
                eprintln("error: cannot read WASI component " + base)
                return false
            }
            PublishP3Component(bytes, output, command, asyncExports, customAdapter: customAdapter, customRun: customRun,
                validate: { component: Array<UInt8> => ValidateWithWasmTools(tools, component, finished, env) })
        }))
        return true
    }

    private func AppendEmbed(link: Tool, core: String, typed: String): Tool {
        let embed = Tool(wasmTools, ToolType.BACKEND, driverOptions.environment.allVariables)
        embed.AppendArgs(["component", "embed", driverOptions.wasmWit, core])
        if (!driverOptions.wasmWorld.isEmpty()) { embed.AppendArg("--world", driverOptions.wasmWorld) }
        embed.AppendArg("-o", typed)
        link.successors.add(embed)
        return embed
    }

    private func AppendComponent(link: Tool, core: String, output: String): Unit {
        let env = driverOptions.environment.allVariables
        var previous = link
        var input = core
        // wit-bindgen objects already carry their own component-type custom sections.
        if (!driverOptions.wasmWit.isEmpty()) {
            let typed = ComponentTemp("typed")
            previous = AppendEmbed(link, core, typed)
            input = typed
        }
        let component = ComponentTemp("component")
        let encode = Tool(wasmTools, ToolType.BACKEND, env)
        encode.AppendArgs(["component", "new", input, "--adapt", "wasi_snapshot_preview1=" + adapter, "-o", component])
        previous.successors.add(encode)
        let validate = Tool(wasmTools, ToolType.BACKEND, env)
        validate.AppendArgs(["validate", component])
        encode.successors.add(validate)
        // A reactor is a valid component too. Check the encoded world's exports for commands.
        let command = driverOptions.outputMode == OutputMode.EXECUTABLE
        let wit = if (command) { TempFileManager.Instance().CreateTempFileWithExactName("component.wit").filePath }
            else { "" }
        var last = validate
        if (command) {
            let inspect = Tool(wasmTools, ToolType.BACKEND, env)
            inspect.AppendArgs(["component", "wit", component, "--no-docs", "-o", wit])
            validate.successors.add(inspect)
            last = inspect
        }
        // Keep the prior output intact if any stage fails. A core module is never a P2 product.
        last.successors.add(Tool("PublishWasiComponent", env, { =>
            if (command && !ExportsWasiRun(wit)) {
                eprintln("error: wasm32-wasip2 executable must export wasi:cli/run (check --wasm-adapter)")
                return false
            }
            let (ok, bytes, _) = FileUtil.ReadBinaryFileToBuffer(component)
            if (!ok || bytes.isEmpty() || !AtomicWriteBytes(output, bytes)) {
                eprintln("error: cannot publish WASI component " + output)
                return false
            }
            return true
        }))
    }

    public override func PrepareDependencyPath(): Bool {
        if (driverOptions.IsLTOEnabled()) {
            eprintln("error: Wasm targets do not support --lto")
            return false
        }
        let bundledTools = ArrayList<String>()
        bundledTools.add(FileUtil.JoinPath(driver.cangjieHome, "third_party/llvm/bin"))
        llvmArPath = FindToolPath(ToolName(ToolID.LLVM_AR), bundledTools)
        arPath = llvmArPath
        objcopyPath = FindToolPath(ToolName(ToolID.LLVM_OBJCOPY), bundledTools)
        ldPath = FindToolPath(ToolName(ToolID.WASM_LD), bundledTools)
        if (ldPath.isEmpty() || llvmArPath.isEmpty()) {
            eprintln("error: Wasm targets need " + ToolName(ToolID.WASM_LD) + " and " +
                ToolName(ToolID.LLVM_AR) + " in " +
                FileUtil.JoinPath(driver.cangjieHome, "third_party/llvm/bin"))
            return false
        }
        if (driverOptions.target.IsWasiComponent() &&
            (driverOptions.outputMode == OutputMode.EXECUTABLE || driverOptions.outputMode == OutputMode.SHARED_LIB)) {
            return PrepareComponent()
        }
        if (driverOptions.target.os == OSType.WASI &&
            (driverOptions.outputMode == OutputMode.EXECUTABLE || driverOptions.outputMode == OutputMode.SHARED_LIB) &&
            !FileUtil.FileExist(FileUtil.JoinPath(WasiSysrootLibPath(), "libc.a"))) {
            eprintln("error: the wasm32-wasi target needs the pinned WASI sysroot in " + WasiSysrootLibPath())
            return false
        }
        return true
    }

    // ProcessGeneration is inherited from Gnu: staticlib, exe, and dylib pass partition objects
    // directly without `wasm-ld -r` (codegen pins package-init flags to mainModule, hides
    // cross-partition symbols, deduplicates generics via WeakODR, and links partitions with an
    // archive anchor cycle). Only `--output-type=obj` still uses `wasm-ld -r` when merging
    // multiple objects (skipping llvm-objcopy symbol localization, which does not support Wasm).

    protected override func GenerateArchiveTool(objFiles: ArrayList<TempFileInfo>): Bool {
        if (!super.GenerateArchiveTool(objFiles)) { return false }
        if (driverOptions.target.os == OSType.JS) {
            let tool = backendCmds[backendCmds.size - 1][0]
            let output = tool.GetArgs()[1]
            tool.successors.add(Tool("EmitWasmJsArchive", driverOptions.environment.allVariables, { =>
                PublishJsBundle(output, ownManifest(), [], archive: true)
            }))
        }
        return true
    }

    protected override func GenerateLinking(objFiles: ArrayList<TempFileInfo>): Bool {
        let cangjieLibPath = CangjieLibPath()
        let prefix = if (driverOptions.wasmThreads) { FileUtil.JoinPath(driver.cangjieHome, "install-ON") }
            else { driver.cangjieHome }
        let runtimeLib = FileUtil.JoinPath(FileUtil.JoinPath(FileUtil.JoinPath(prefix, "runtime/lib"),
            driverOptions.GetCangjieLibTargetPathName()), "libcangjie-runtime.a")
        let tool = Tool(ldPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(ldPath), "../lib"))
        let output = GetOutputFileInfo(objFiles).filePath
        let component = driverOptions.target.IsWasiComponent()
        if (component && !driverOptions.CheckWasmComponentOutput(output, adapter)) { return false }
        let core = if (component) { ComponentTemp("core") } else { output }
        tool.AppendArg("-o", core)
        // wasm-ld turns signature mismatches into warnings plus trapping stubs; never accept that.
        tool.AppendArg("--fatal-warnings")
        // Explicitly wire section GC for Wasm links so dead runtime/allocator sections are
        // pruned on release builds while honoring explicit --gc-sections / --no-gc-sections.
        let wasmGcSections = driverOptions.enableGcSections ||
            (!driverOptions.enableCompileDebug && !driverOptions.argList.IsSpecified(ID.NO_GC_SECTIONS))
        if (wasmGcSections) {
            tool.AppendArg("--gc-sections")
        } else if (driverOptions.argList.IsSpecified(ID.NO_GC_SECTIONS)) {
            tool.AppendArg("--no-gc-sections")
        }
        // Compressing relocations changes code offsets used by DWARF. Keep debug links uncompressed.
        tool.AppendArgIf(!driverOptions.enableCompileDebug || driverOptions.stripSymbolTable, "--strip-all")
        // LLVM 15 cannot compress the padded TLS relocations in threaded objects.
        tool.AppendArgIf(!driverOptions.enableCompileDebug && !driverOptions.wasmThreads, "--compress-relocations")
        let js = driverOptions.target.os == OSType.JS
        // JS exports its own _start. Only a WASI command needs crt1-command.o.
        if (js || driverOptions.outputMode == OutputMode.SHARED_LIB) {
            tool.AppendArg("--no-entry")
            tool.AppendArgIf(driverOptions.outputMode == OutputMode.SHARED_LIB, "--export=_initialize")
            // JS entry points carry explicit wasm-export-name attributes. Exporting
            // every visible stdlib symbol pulls unrelated native dependencies.
            tool.AppendArgIf(!js, "--export-dynamic")
        } else {
            tool.AppendArg(FileUtil.JoinPath(WasiSysrootLibPath(), "crt1-command.o"))
        }
        if (js) {
            // LLVM 15 exports defined memory by default. Threaded adapters own the imported memory.
            tool.AppendArg("--export=__wasm_call_ctors")
            if (!driverOptions.freestanding) {
                tool.AppendArg("--export=CJ_MRT_CjRuntimeInit")
                tool.AppendArg("--export=CJ_MRT_PreInitializePackage")
            }
            tool.AppendArgIf(driverOptions.outputMode == OutputMode.EXECUTABLE, "--export=_start")
        }
        if (component) {
            tool.AppendArg("--export-if-defined=cabi_realloc")
            if (IsP3() && driverOptions.outputMode == OutputMode.EXECUTABLE) {
                // A runtime with an async entry point defines these. Otherwise the encoder wraps _start.
                tool.AppendArg("--export-if-defined=cjw_wasip3_run")
                tool.AppendArg("--export-if-defined=cjw_wasip3_callback")
                tool.AppendArg("--export=_start")
            }
        }
        if (driverOptions.wasmThreads) {
            tool.AppendArg("--shared-memory")
            tool.AppendArg("--import-memory")
            tool.AppendArg("--max-memory=33554432")
            tool.AppendArg("--export=wasi_thread_start")
        }
        tool.AppendArg("-z")
        tool.AppendArg("stack-size=1048576")
        // Stack below the data segments: an exhausted linear-memory stack wraps past address 0
        // and traps instead of silently overwriting static data and static GC roots.
        tool.AppendArg("--stack-first")
        // wasm-ld 15 has no -l:<file>, --start-group or -rpath-link; archives are
        // passed by path and resolved order-independently.
        for (path in driverOptions.librarySearchPaths) {
            tool.AppendArg("-L" + path)
        }
        tool.AppendArg("-L" + cangjieLibPath)
        // wasm-ld resolves archives lazily. Prefer the JS runtime's __main_void and
        // host bindings even when the user passes an explicit -lc among the inputs.
        tool.AppendArgIf(js && !driverOptions.freestanding, runtimeLib)
        SortInputlibraryFileAndAppend(tool, objFiles)
        if (!driverOptions.freestanding) {
            let missing = ArrayList<String>()
            let stdArchives = ArrayList<String>()
            for (pkg in WasmStdLinkClosure(driverOptions.directBuiltinDependencies,
                driverOptions.indirectBuiltinDependencies)) {
                AddWasmStdArchive(pkg, cangjieLibPath, stdArchives, missing)
            }
            if (!missing.isEmpty()) {
                for (pkg in missing) {
                    eprintln("error: std package '" + pkg + "' is unavailable in " + cangjieLibPath)
                }
                return false
            }
            AppendSortedLinkOrderedSet(tool, stdArchives)
            tool.AppendArgIf(!js, runtimeLib)
        }
        if (!js) { tool.AppendArg("-L" + WasiSysrootLibPath()) }
        if (component) {
            // Lazy archive extraction keeps unused network imports out of ordinary commands.
            let networks = if (IsP3()) { ["libcjcj-wasip3-network.a", "libcjcj-network.a"] } else { ["libcjcj-network.a"] }
            for (network in networks) {
                let bindings = FileUtil.JoinPath(WasiSysrootLibPath(), network)
                if (FileUtil.FileExist(bindings)) {
                    tool.AppendArg(bindings)
                    break
                }
            }
            if (!IsP3()) { AppendComponent(tool, core, output) }
            else if (!AppendP3Component(tool, core, output)) { return false }
        }
        if (component) {
            // A user -L path may also contain a Preview 1 libc.
            tool.AppendArg(FileUtil.JoinPath(WasiSysrootLibPath(), "libc.a"))
        } else if (js && driverOptions.wasmThreads) {
            tool.AppendArg(FileUtil.JoinPath(FileUtil.GetDirPath(runtimeLib), "libc.a"))
        } else {
            tool.AppendArg("-lc")
        }
        if (js) {
            let deps = WasmJsDependencies()
            var source = ownManifest()
            try {
                deps.Collect(tool.GetArgs())
                let record = MergeWasmJsRecords(WasmJsExportRecord.Parse(source), deps.records.toArray())
                source = record.Serialize()
                if (driverOptions.wasmStackSwitching || record.features.contains("stack-switching")) {
                    // Keep the runtime entry and suspension trampolines internal to the Wasm link.
                    tool.AppendArg("--undefined=cjw_jspi_entry")
                    tool.AppendArg("--undefined=cjw_jspi_fiber_call")
                    tool.AppendArg("--undefined=cjw_jspi_call")
                }
                tool.AppendArgIf(!record.futureResults.isEmpty(), "--export=cjw_sched_drain_one")
                if (WasmJsNeedsHostAllocatorExports(driverOptions, record)) {
                    tool.AppendArg("--export=malloc")
                    tool.AppendArg("--export=free")
                }
                for (symbol in deps.exports) { tool.AppendArg("--export=" + symbol) }
            } catch (e: Exception) {
                eprintln("error: cannot collect JavaScript dependencies for " + output + ": " + e.message)
                return false
            }
            let merged = source
            tool.successors.add(Tool("EmitWasmJsBundle", driverOptions.environment.allVariables, { =>
                PublishJsBundle(output, merged, deps.packages.toArray())
            }))
        }
        backendCmds.add(MakeSingleToolBatch(tool))
        return true
    }

    private func ownManifest(): String {
        return driverOptions.wasmJsInterop.map({ m => m.manifest }) ?? wasmJsHeader
    }

    private func PublishJsBundle(output: String, source: String, dependencyPackages: Array<WasmJsAssetPackage>,
        archive!: Bool = false): Bool {
        let mode = if (driverOptions.outputMode == OutputMode.EXECUTABLE) { "exe" } else { "dylib" }
        let api = driverOptions.wasmJsInterop
        let assets = driverOptions.wasmJsAssets.toArray()
        let packages = ArrayList<WasmJsAssetPackage>(dependencyPackages)
        let identities = api.map({ m => m.packages }) ?? [driverOptions.moduleName]
        for (id in identities) {
            packages.add(WasmJsAssetPackage(if (id.isEmpty()) { "default" } else { id }, ".", assets: assets))
        }
        try {
            if (archive) {
                let record = WasmJsBundleEmitter.RuntimeFeatures(WasmJsExportRecord.Parse(source),
                    driverOptions.wasmJspi, driverOptions.wasmStackSwitching)
                WasmJsBundleEmitter.EmitArchive(output, record, packages.toArray())
            } else {
                let record = WasmJsBundleEmitter.RuntimeFeatures(WasmJsExportRecord.Parse(source),
                    driverOptions.wasmJspi, driverOptions.wasmStackSwitching)
                VerifyWasmJsExports(output, record,
                    bindings: api?.bindings ?? [],
                    mode: mode,
                    threads: driverOptions.wasmThreads,
                    freestanding: driverOptions.freestanding)
                WasmJsBundleEmitter.EmitBundle(output, source, packages.toArray(),
                    threads: driverOptions.wasmThreads, mode: mode, manifest: true,
                    jspi: driverOptions.wasmJspi, stackSwitching: driverOptions.wasmStackSwitching)
            }
            return true
        } catch (e: Exception) {
            eprintln("error: cannot publish JavaScript bundle for " + output + ": " + e.message)
            return false
        }
    }

    private func AddWasmStdArchive(pkg: String, cangjieLibPath: String, archives: ArrayList<String>,
        missing: ArrayList<String>): Unit {
        if (let Some(staticLib) <- LibCangjieFormat(pkg, ".a")) {
            let path = FileUtil.JoinPath(cangjieLibPath, staticLib)
            if (FileUtil.FileExist(path)) {
                AddLinkOrderedSetValue(archives, path)
                if (let Some(ffi) <- LTOCStdFFILib(staticLib)) {
                    let native = FileUtil.JoinPath(cangjieLibPath, ffi)
                    if (FileUtil.FileExist(native)) { AddLinkOrderedSetValue(archives, native) }
                }
            } else {
                missing.add(pkg)
            }
        }
    }
}

/**
 * Direct plus indirect builtin dependencies to link into a wasm32 target.
 */
func WasmStdLinkClosure(direct: Collection<String>, indirect: Collection<String>): HashSet<String> {
    let deps = HashSet<String>()
    deps.add(all: direct)
    deps.add(all: indirect)
    return deps
}

/**
 * Decide whether a wasm32-js link needs host-exported `malloc` / `free`.
 * - Freestanding links omit libc/runtime allocator exports.
 * - Shared libraries (dylib) expose `allocateByteView()` and JS interop APIs,
 *   so they retain `malloc`/`free` for host-side allocation and transport buffers.
 * - Executables (exe) only export `malloc`/`free` when their merged JS interop
 *   record declares operations, exported types, copied transports, or futures;
 *   allocation-free/pure CLI executables omit them so `wasm-ld --gc-sections`
 *   can strip dead allocator sections from `libc.a`.
 */
internal func WasmJsNeedsHostAllocatorExports(
    driverOptions: DriverOptions,
    record: WasmJsExportRecord
): Bool {
    if (driverOptions.freestanding) {
        return false
    }
    if (driverOptions.outputMode == OutputMode.SHARED_LIB) {
        return true
    }
    return !record.operations.isEmpty() || !record.types.isEmpty() ||
        !record.futureResults.isEmpty() || !record.copiedTransports.isEmpty()
}
