package cjcj::driver

import std.collection.*

// Commands, reactors and JS modules are statically linked core Wasm products.
public class Wasm_CJNATIVE <: Gnu {
    public init(driver: Driver, driverOptions: DriverOptions, backendCmds: ArrayList<ToolBatch>) {
        super(driver, driverOptions, backendCmds)
    }

    private func WasiSysrootLibPath(): String {
        let abi = if (driverOptions.wasmThreads) { "wasm32-wasi-threads" } else { "wasm32-wasi" }
        return FileUtil.JoinPath(driver.cangjieHome, "third_party/wasi-sysroot/lib/" + abi)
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

    // ProcessGeneration is inherited from Gnu: parallel codegen partitions of one package are merged
    // with `wasm-ld -r` and the package-private copies of imported symbols are localized with the
    // bundled llvm-objcopy (wasm --localize-symbols), as for ELF. Without it a user package and a
    // statically linked std package both define the same global-init functions.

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
        // Older WASI std.env archives use std.process's native PID helper. The profile-specific
        // std.env is self-contained and its SDK can omit std.process entirely.
        let legacyEnv = !js && FileUtil.FileExist(FileUtil.JoinPath(cangjieLibPath, "libcangjie-std-process.a"))
        for (pkg in WasmStdLinkClosure(driverOptions.directBuiltinDependencies,
            driverOptions.indirectBuiltinDependencies, legacyEnv: legacyEnv)) {
            AddWasmStdArchive(pkg, cangjieLibPath, stdArchives, missing)
        }
        if (!missing.isEmpty()) {
            for (pkg in missing) {
                eprintln("error: std package '" + pkg + "' is unavailable in " + cangjieLibPath)
            }
            return false
        }
        let bounds = FileUtil.JoinPath(cangjieLibPath, "libboundscheck.a")
        if (FileUtil.FileExist(bounds)) { AddLinkOrderedSetValue(stdArchives, bounds) }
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
                WasmJsBundleEmitter.EmitArchive(output, WasmJsExportRecord.Parse(source), packages.toArray())
            } else {
                WasmJsBundleEmitter.EmitBundle(output, source, packages.toArray(),
                    threads: driverOptions.wasmThreads, mode: mode, manifest: true)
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
 * Native (foreign C) symbols one std archive takes from another std archive that the .cjo
 * import graph does not record. std.env calls CJ_OS_GetCurrentPid, which is defined by the
 * std.process native objects, so linking std.env alone left that symbol undefined on wasm32.
 */
let WASM_NATIVE_STD_DEPS: Array<(String, String)> = [("std.env", "std.process")]

/**
 * Full package name of one builtin dependency entry. The frontend hands the driver .cjo
 * files, not package names: ImportManager keys its std dependencies by the resolved .cjo
 * path (CompilerInstance.ModularizeCompilation copies those keys), and object-only inputs
 * become a bare "<package>.cjo". The file stem is the package name, as LinksStdReflect and
 * FileUtil.ConvertFilenameToLibCangjieBaseFormat already assume.
 */
func WasmStdDependencyPackage(dep: String): String {
    let fileName = FileUtil.GetFileName(dep)
    let suffix = ".cjo"
    if (fileName.endsWith(suffix)) {
        return fileName[0..fileName.size - suffix.size]
    }
    return fileName
}

/**
 * Direct plus indirect builtin dependencies, closed over WASM_NATIVE_STD_DEPS. Entries the
 * frontend recorded are kept as given; each package the table adds is appended by its full
 * package name, which LibCangjieFormat maps to the same archive as its .cjo path would.
 */
func WasmStdLinkClosure(direct: Collection<String>, indirect: Collection<String>, legacyEnv!: Bool = true): HashSet<String> {
    let deps = HashSet<String>()
    deps.add(all: direct)
    deps.add(all: indirect)
    if (!legacyEnv) { return deps }
    let pkgs = HashSet<String>()
    for (dep in deps) {
        pkgs.add(WasmStdDependencyPackage(dep))
    }
    var changed = true
    while (changed) {
        changed = false
        for ((from, to) in WASM_NATIVE_STD_DEPS) {
            if (pkgs.contains(from) && !pkgs.contains(to)) {
                pkgs.add(to)
                deps.add(to)
                changed = true
            }
        }
    }
    return deps
}
