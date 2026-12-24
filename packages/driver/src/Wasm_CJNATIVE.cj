package cjcj::driver

import std.collection.*

// Commands, reactors and JS modules are statically linked core Wasm products.
public class Wasm_CJNATIVE <: Gnu {
    public init(driver: Driver, driverOptions: DriverOptions, backendCmds: ArrayList<ToolBatch>) {
        super(driver, driverOptions, backendCmds)
    }

    // wasm32-wasip1 is the current name of wasm32-wasi. Newer wasi-sdk sysroots use it for the library
    // directory, while wasi-sysroot 21 only has the legacy name.
    private func WasiSysrootLibPath(): String {
        let lib = FileUtil.JoinPath(driver.cangjieHome, "third_party/wasi-sysroot/lib")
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
        let output = GetOutputFileInfo(objFiles).filePath
        tool.AppendArg("-o")
        tool.AppendArg(output)
        // wasm-ld turns signature mismatches into warnings plus trapping stubs; never accept that.
        tool.AppendArg("--fatal-warnings")
        // Compressing relocations changes code offsets used by DWARF. Keep debug links uncompressed.
        tool.AppendArgIf(!driverOptions.enableCompileDebug || driverOptions.stripSymbolTable, "--strip-all")
        // LLVM 15 cannot compress the padded TLS relocations in threaded objects.
        tool.AppendArgIf(!driverOptions.enableCompileDebug && !driverOptions.wasmThreads, "--compress-relocations")
        let js = driverOptions.target.os == OSType.JS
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
            tool.AppendArg("--export=CJ_MRT_CjRuntimeInit")
            tool.AppendArg("--export=CJ_MRT_PreInitializePackage")
            tool.AppendArg("--export=malloc")
            tool.AppendArg("--export=free")
            tool.AppendArgIf(driverOptions.outputMode == OutputMode.EXECUTABLE, "--export=_start")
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
        SortInputlibraryFileAndAppend(tool, objFiles)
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
        // W4 installs the CJW_THREADS build under the same archive name in its threaded SDK.
        tool.AppendArg(runtimeLib)
        if (!js) { tool.AppendArg("-L" + WasiSysrootLibPath()) }
        if (js && driverOptions.wasmThreads) {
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
                    // Keep W2's entry and suspension trampolines internal to the Wasm link.
                    tool.AppendArg("--undefined=cjw_jspi_entry")
                    tool.AppendArg("--undefined=cjw_jspi_fiber_call")
                    tool.AppendArg("--undefined=cjw_jspi_call")
                }
                tool.AppendArgIf(!record.futureResults.isEmpty(), "--export=cjw_sched_drain_one")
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
