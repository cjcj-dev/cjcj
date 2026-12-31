package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.MaybeString as OptionString
import cjcj::option.TempFileInfo as WasmTempFileInfo
import std.fs.Directory as FSDirectory
import std.fs.removeIfExists
import std.fs.File
import std.collection.*
@When[os == "Linux"]
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

// Builtin dependencies arrive in the forms the frontend actually produces: resolved .cjo
// paths from ImportManager (CompilerInstance.ModularizeCompilation) and bare "<package>.cjo"
// names from object-only inputs (FrontendTool.ProcessObjectOnlyFrontendInputs).
let WASM_TEST_MODULES: String = "/sdk/modules/wasm32_wasi_cjnative/"

private func WasmStdDependencyPackage(dep: String): String {
    let fileName = FileUtil.GetFileName(dep)
    let suffix = ".cjo"
    if (fileName.endsWith(suffix)) {
        return fileName[0..fileName.size - suffix.size]
    }
    return fileName
}

func WasmClosurePackages(direct: Array<String>, indirect: Array<String>): HashSet<String> {
    let pkgs = HashSet<String>()
    for (dep in WasmStdLinkClosure(direct, indirect)) {
        pkgs.add(WasmStdDependencyPackage(dep))
    }
    return pkgs
}

@Test
class WasmStdLinkClosureTest {
    @TestCase
    func PreservesDirectAndIndirectDependenciesWithoutLegacyProcessShim(): Unit {
        let direct = [WASM_TEST_MODULES + "std.env.cjo", WASM_TEST_MODULES + "std.core.cjo"]
        let indirect = [WASM_TEST_MODULES + "std.collection.cjo"]
        let deps = WasmStdLinkClosure(direct, indirect)
        let pkgs = WasmClosurePackages(direct, indirect)
        @Expect(pkgs.contains("std.process"), false)
        for (dep in direct) {
            @Expect(deps.contains(dep), true)
        }
        @Expect(deps.contains(indirect[0]), true)
        @Expect(deps.size, 3)
    }

    @TestCase
    func ExplicitProcessPreservedAndNotDuplicated(): Unit {
        let direct = [WASM_TEST_MODULES + "std.env.cjo", WASM_TEST_MODULES + "std.process.cjo"]
        let deps = WasmStdLinkClosure(direct, Array<String>())
        @Expect(deps.size, 2)
        @Expect(WasmClosurePackages(direct, Array<String>()).contains("std.process"), true)
    }

    @TestCase
    func NoEnvAddsNothing(): Unit {
        let direct = [WASM_TEST_MODULES + "std.core.cjo", WASM_TEST_MODULES + "std.math.cjo"]
        let deps = WasmStdLinkClosure(direct, Array<String>())
        @Expect(deps.size, 2)
        @Expect(WasmClosurePackages(direct, Array<String>()).contains("std.process"), false)
    }

    @TestCase
    func PackageNameFromDependencyEntry(): Unit {
        @Expect(WasmStdDependencyPackage(WASM_TEST_MODULES + "std.collection.concurrent.cjo"), "std.collection.concurrent")
        @Expect(WasmStdDependencyPackage("std.env.cjo"), "std.env")
        @Expect(WasmStdDependencyPackage("std.process"), "std.process")
    }
}

@Test
class WasmFinalLinkTest {
    private func checkFlags(debug: Bool, strip: Bool, expected: Array<String>): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let options = DriverOptions()
        options.output = root
        options.outputMode = OutputMode.EXECUTABLE
        options.moduleName = "wasm_link"
        options.target.arch = ArchType.WASM32
        options.target.os = OSType.WASI
        options.enableCompileDebug = debug
        options.stripSymbolTable = strip
        let manager = TempFileManager.Instance()
        try {
            @Assert(manager.Init(options, false), true)
            let commands = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Wasm_CJNATIVE(driver, options, commands)
                chain.ldPath = "wasm-ld"
                @Assert(chain.ProcessGeneration(ArrayList<WasmTempFileInfo>()), true)
                @Assert(commands.size, 1)
                @Assert(commands[0].size, 1)
                @Assert(commands[0][0].name, "wasm-ld")
                let flags = ArrayList<String>()
                for (arg in commands[0][0].GetArgs()) {
                    if (arg.startsWith("--strip-") || arg == "--compress-relocations") {
                        flags.add(arg)
                    }
                }
                @Expect(flags.toArray(), expected)
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func ReleaseStripsAndCompresses(): Unit {
        checkFlags(false, false, ["--strip-all", "--compress-relocations"])
    }

    @TestCase
    func DebugKeepsNamesAndOffsets(): Unit {
        checkFlags(true, false, [])
    }

    @TestCase
    func DebugHonorsExplicitStrip(): Unit {
        checkFlags(true, true, ["--strip-all"])
    }
}


// Exercise target dispatch, dependency preparation and both LLVM stages through Backend.Generate.
@When[os == "Linux"]
@Test
class WasmProductDriverTest {
    // `sysroots` are the WASI library directories that exist; `selected` is the one the link must use.
    private func checkProduct(target: String, product: String, features: Bool,
        jspi!: Bool = false, stack!: Bool = false, sysroots!: Array<String> = ["wasm32-wasi"], selected!: String = "wasm32-wasi"): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let manager = TempFileManager.Instance()
        try (diag = DiagnosticEngine()) {
            let bin = root + "/third_party/llvm/bin/"
            @Assert(FileUtil.CreateDirs(bin), 0)
            for (name in ["opt", "llc", "llvm-ar", "llvm-objcopy", "wasm-ld"]) {
                @Assert(execute("ln", ["-s", "/bin/true", bin + name]), 0)
            }
            @Assert(FileUtil.WriteToFile(root + "/third_party/llvm/lib/libcjcj-llvm-passes-plugin.so", ""))
            let js = target == "wasm32-js"
            let p2 = target.endsWith("wasip2")
            let suffix = if (features) { "-threads" } else { "" }
            let sysLib = root + "/third_party/wasi-sysroot/lib/" + selected + suffix
            if (!js) {
                for (name in sysroots) {
                    let dir = root + "/third_party/wasi-sysroot/lib/" + name + suffix
                    @Assert(FileUtil.CreateDirs(dir + "/"), 0)
                    @Assert(FileUtil.WriteToFile(dir + "/libc.a", ""))
                }
            }
            let source = root + "/input.cj"
            @Assert(FileUtil.WriteToFile(source, ""))
            let args = ArrayList<String>(["cjc", "--target", target, "--output-type", product, "-o", root + "/app.wasm"])
            if (features) {
                args.add(all: ["--wasm-threads", "--wasm-tail-call", "--wasm-relaxed-simd",
                    "--wasm-wide-arithmetic", "--wasm-fp16"])
            }
            if (js && product == "exe" && !features) { args.add("-lc") }
            if (jspi) { args.add("--wasm-jspi") }
            if (stack) { args.add(all: ["--experimental", "--wasm-stack-switching"]) }
            args.add(source)
            let kind = if (product == "exe") { "command" } else { "reactor" }
            let adapter = sysLib + "/wasi_snapshot_preview1." + kind + ".wasm"
            if (p2) {
                @Assert(execute("ln", ["-s", "/bin/true", bin + "wasm-tools"]), 0)
                args.add(all: ["-B", bin])
                for (file in [adapter, sysLib + "/libcjcj-network.a", sysLib + "/crt1-command.o"]) {
                    @Assert(FileUtil.WriteToFile(file, ""))
                }
                if (product == "dylib") { args.add(all: ["--wasm-wit", "a b.wit", "--wasm-world", "demo"]) }
            }
            let driver = Driver(args.toArray(), diag)
            @Assert(driver.ParseArgs())
            driver.cangjieHome = root
            let options = driver.driverOptions
            options.environment.cangjieHome = OptionString(root)
            options.frontendOutputFiles.add(WasmTempFileInfo(fileName: "input", filePath: root + "/input.bc",
                isFrontendOutput: true))
            @Assert(manager.Init(options, false))
            let layout = if (js) { "wasm32_js_cjnative" } else if (p2) { "wasm32_wasip2_cjnative" }
                else { "wasm32_wasi_cjnative" }
            let envArchive = root + "/lib/" + layout + "/libcangjie-std-env.a"
            @Assert(FileUtil.WriteToFile(envArchive, ""))
            options.directBuiltinDependencies.add("std.env.cjo")
            let backend = CJNATIVEBackend(Job(), options, driver)
            @Assert(backend.Generate())
            let commands = backend.GetBackendCmds()
            let opt = commands[0][0]
            let llc = opt.successors[0]
            let link = commands[commands.size - 1][0]
            @Expect(FileUtil.GetFileName(opt.name), "opt")
            @Expect(FileUtil.GetFileName(llc.name), "llc")
            @Expect(FileUtil.GetFileName(link.name), "wasm-ld")
            @Expect(link.GetArgs().contains("--export-if-defined=cabi_realloc"), p2)
            @Expect(!link.GetArgs().contains("--export-if-defined=cjw_wasip3_run"))
            @Expect(!link.GetArgs().contains("--export-if-defined=cjw_wasip3_callback"))
            let baseline = "-mattr=+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128," +
                "-multivalue,+reference-types,+extended-const,+exception-handling"
            let os = if (js) { "unknown" } else if (p2) { "wasip2" } else { "wasi" }
            @Expect(llc.GetArgs().contains("--wasm-use-legacy-eh=false"), p2)
            @Expect(BuildInProcessBackendConfig(options).clArgs.contains("--wasm-use-legacy-eh=false"), p2)
            for (tool in [opt, llc]) {
                let extra = if (features) { ",+atomics,+tail-call,+relaxed-simd,+wide-arithmetic,+fp16" } else { "" }
                @Expect(tool.GetArgs().contains(baseline + extra))
                @Expect(tool.GetArgs().any { a => a.contains("stack-switching") || a.contains("jspi") }, false)
                @Expect(tool.GetArgs().contains("--mtriple=wasm32-unknown-" + os))
            }
            @Assert(link.successors.size, if (js || p2) { 1 } else { 0 })
            if (p2) {
                @Expect(link.GetArgs().contains(sysLib + "/libc.a"))
                @Expect(link.GetArgs().contains(sysLib + "/libcjcj-network.a"))
                @Expect(link.GetArgs().contains("-lc"), false)
                var input = link.GetArgs()[1]
                @Expect(input.endsWith("/core.wasm"))
                var encoder = link.successors[0]
                if (product == "dylib") {
                    let args = encoder.GetArgs()
                    @Assert(args.size, 8)
                    @Expect(args, ["component", "embed", "a b.wit", input, "--world", "demo", "-o", args[7]])
                    input = args[7]
                    encoder = encoder.successors[0]
                }
                @Expect(FileUtil.GetFileName(encoder.name), "wasm-tools")
                let encode = encoder.GetArgs()
                @Assert(encode.size, 7)
                @Expect(encode, ["component", "new", input, "--adapt", "wasi_snapshot_preview1=" + adapter,
                    "-o", encode[6]])
                let validate = encoder.successors[0]
                @Expect(validate.GetArgs(), ["validate", encode[6]])
                var publish = validate.successors[0]
                if (product == "exe") {
                    let inspect = publish.GetArgs()
                    @Assert(inspect.size, 6)
                    @Expect(inspect, ["component", "wit", encode[6], "--no-docs", "-o", inspect[5]])
                    @Expect(inspect[5].endsWith("/component.wit"))
                    publish = publish.successors[0]
                }
                @Expect(publish.name, "PublishWasiComponent")
            }
            if (js) {
                let exports = ArrayList<(String, UInt8, UInt32)>([
                    ("__wasm_call_ctors", WASM_EXPORT_KIND_FUNC, 0u32)
                ])
                if (product == "exe") {
                    exports.add(("_start", WASM_EXPORT_KIND_FUNC, 1u32))
                } else {
                    exports.add(("CJ_MRT_CjRuntimeInit", WASM_EXPORT_KIND_FUNC, 1u32))
                    exports.add(("CJ_MRT_PreInitializePackage", WASM_EXPORT_KIND_FUNC, 2u32))
                }
                if (features) {
                    exports.add(("wasi_thread_start", WASM_EXPORT_KIND_FUNC, 3u32))
                }
                File.writeTo(root + "/app.wasm", BuildTestWasmBinary(exports.toArray()))
                @Assert(Job().ExecuteBatch(MakeSingleToolBatch(link), false))
                @Expect(FileUtil.FileExist(root + "/app.mjs"))
                @Expect(FileUtil.FileExist(root + "/app.d.mts"))
                let manifest = String.fromUtf8(File.readFrom(root + "/app.wasm.wasm-js-exports"))
                let flags = WasmJsExportRecord.Parse(manifest).features
                @Expect(flags.contains("jspi"), jspi || stack)
                @Expect(flags.contains("stack-switching"), stack)
                let adapter = String.fromUtf8(File.readFrom(root + "/app.mjs"))
                @Expect(!adapter.contains("wasi_snapshot_preview1"))
                @Expect(adapter.contains("ns('cj')"))
                @Expect(adapter.contains("const jspi = " + (jspi || stack).toString() + ";"))
            }
            let ld = link.GetArgs()
            @Expect(ld.contains("--undefined=cjw_jspi_entry"), js && stack)
            @Expect(ld.contains("--undefined=cjw_jspi_fiber_call"), js && stack)
            @Expect(ld.contains("--undefined=cjw_jspi_call"), js && stack)
            let reactor = js || product == "dylib"
            @Expect(ld.contains("--no-entry"), reactor)
            @Expect(ld.contains("--export=_initialize"), product == "dylib")
            @Expect(ld.contains("--export-dynamic"), reactor && !js)
            @Expect(ld.contains("--export=_start"), js && product == "exe")
            @Expect(ld.contains(sysLib + "/crt1-command.o"), !reactor)
            @Expect(ld.contains("-L" + sysLib), !js)
            for (name in ["wasm32-wasi", "wasm32-wasip1"] where name != selected) {
                @Expect(ld.contains("-L" + root + "/third_party/wasi-sysroot/lib/" + name + suffix), false)
            }
            @Expect(ld.contains("--shared-memory"), features)
            @Expect(ld.contains("--import-memory"), features)
            @Expect(ld.contains("--max-memory=33554432"), features)
            @Expect(ld.contains(envArchive))
            let prefix = if (features) { root + "/install-ON" } else { root }
            let runtime = prefix + "/runtime/lib/" + layout
            @Expect(ld.contains(runtime + "/libcangjie-runtime.a"))
            @Expect(ld.contains(runtime + "/libc.a"), js && features)
            if (js) {
                let libc = if (features) { runtime + "/libc.a" } else { "-lc" }
                @Assert(ld.contains(libc))
                var seenRuntime = false
                for (arg in ld) {
                    if (arg == runtime + "/libcangjie-runtime.a") { seenRuntime = true }
                    if (arg == libc) { @Expect(seenRuntime) }
                    @Expect(!arg.endsWith("crt1-command.o"))
                }
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func WasiP2Command(): Unit {
        checkProduct("wasm32-wasip2", "exe", false, sysroots: ["wasm32-wasip1", "wasm32-wasip2"],
            selected: "wasm32-wasip2")
    }

    @TestCase
    func WasiP2ReactorWithWit(): Unit {
        checkProduct("wasm32-unknown-wasip2", "dylib", false, sysroots: ["wasm32-wasi", "wasm32-wasip2"],
            selected: "wasm32-wasip2")
    }

    @TestCase
    func WasiP2RejectsInvalidExplicitSysroot(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        try (diag = DiagnosticEngine()) {
            let source = root + "/input.cj"
            @Assert(FileUtil.WriteToFile(source, ""))
            for (path in [root + "/missing", source, ""]) {
                let args = ["cjc", "--sysroot=" + path, "--target=wasm32-wasip2", source]
                @Expect(Driver(args, diag).ParseArgs(), false)
            }
            @Expect(Driver(["cjc", "--target=wasm32-wasip2", "--sysroot", root, source], diag).ParseArgs())
            @Expect(Driver(["cjc", "--target=wasm32-wasi", "--sysroot", root + "/missing", source], diag).ParseArgs())
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func WasiP2RequiresComponentToolsOnlyAtFinalLink(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        try (diag = DiagnosticEngine()) {
            let bin = root + "/third_party/llvm/bin/"
            @Assert(FileUtil.CreateDirs(bin), 0)
            for (name in ["llvm-ar", "wasm-ld"]) {
                @Assert(execute("ln", ["-s", "/bin/true", bin + name]), 0)
            }
            let opts = DriverOptions()
            @Assert(ParseTargetTriple(opts, "wasm32-wasip2"))
            opts.customizedSysroot = true
            opts.sysroot = root + "/custom"
            opts.environment.paths.clear()
            opts.toolChainPaths.add(bin)
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain = Wasm_CJNATIVE(driver, opts, ArrayList<ToolBatch>())
            for (mode in [OutputMode.OBJ, OutputMode.STATIC_LIB]) {
                opts.outputMode = mode
                @Expect(chain.PrepareDependencyPath())
            }
            opts.outputMode = OutputMode.EXECUTABLE
            @Assert(FileUtil.WriteToFile(opts.sysroot + "/lib/wasm32-wasip1/libc.a", ""))
            @Expect(chain.PrepareDependencyPath(), false)
            let lib = opts.sysroot + "/lib/wasm32-wasip2/"
            @Assert(FileUtil.WriteToFile(lib + "libc.a", ""))
            @Assert(FileUtil.WriteToFile(lib + "crt1-command.o", ""))
            opts.wasmAdapter = root + "/adapter.wasm"
            @Assert(FileUtil.WriteToFile(opts.wasmAdapter, ""))
            @Expect(chain.PrepareDependencyPath(), false)
            @Assert(execute("ln", ["-s", "/bin/true", bin + "wasm-tools"]), 0)
            @Expect(chain.PrepareDependencyPath())
            opts.wasmAdapter = ""
            @Expect(chain.PrepareDependencyPath(), false)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func WasiCommand(): Unit { checkProduct("wasm32-wasi", "exe", false) }

    @TestCase
    func WasiReactor(): Unit { checkProduct("wasm32-wasi", "dylib", false) }

    @TestCase
    func JsHostImportsRejectPreview1AndMismatchedSignatures(): Unit {
        func withImport(ns: String, name: String, params: String, result: String): Array<UInt8> {
            let types = WasmWriter().Unsigned(1).Bytes(CoreFuncType(params, result).ToArray())
            let imports = WasmWriter().Unsigned(1).Name(ns).Name(name).Byte(0).Unsigned(0)
            return WasmWriter().Bytes(CORE_HEADER).Section(1, types).Section(2, imports).ToArray()
        }
        VerifyWasmJsHostImports(withImport("cj", "clock_mono_ns", "", "l"))
        VerifyWasmJsHostImports(withImport("cj", "write", "iii", "i"))
        VerifyWasmJsHostImports(withImport("env", "cjw_thread_spawn", "i", "i"))
        VerifyWasmJsHostImports(withImport("./wasi-shim.mjs", "f", "i", "i"))
        for ((ns, name, params, result) in [("wasi_snapshot_preview1", "args_sizes_get", "ii", "i"),
            ("wasi_unstable", "fd_write", "iiii", "i"), ("wasi", "thread-spawn", "i", "i"),
            ("wasi:io/streams@0.2.0", "[resource-drop]output-stream", "i", ""),
            ("cj", "clock_wall_ns", "", "i"), ("cj", "sleep_ms", "i", "i"), ("cj", "fd_write", "iiii", "i")]) {
            var rejected = false
            try {
                VerifyWasmJsHostImports(withImport(ns, name, params, result))
            } catch (e: IllegalStateException) {
                rejected = e.message.contains(ns + "." + name)
            }
            @Expect(rejected)
        }
    }

    @TestCase
    func JsApplication(): Unit { checkProduct("wasm32-js", "exe", false) }

    @TestCase
    func JsLibrary(): Unit { checkProduct("wasm32-js", "dylib", false) }

    @TestCase
    func ExplicitJspiWithoutAsyncImports(): Unit {
        checkProduct("wasm32-js", "exe", true, jspi: true)
    }

    @TestCase
    func StackSwitchingImpliesJspi(): Unit {
        checkProduct("wasm32-js", "dylib", false, stack: true)
    }

    @TestCase
    func ThreadedProducts(): Unit {
        for (target in ["wasm32-js", "wasm32-wasi"]) { checkProduct(target, "dylib", true) }
    }

    // Both target spellings link against either sysroot layout; the wasip1 directory wins when both exist.
    @TestCase
    func WasiTargetAndSysrootAliases(): Unit {
        for (target in ["wasm32-wasi", "wasm32-wasip1"]) {
            for (threads in [false, true]) {
                checkProduct(target, "exe", threads)
                checkProduct(target, "exe", threads, sysroots: ["wasm32-wasip1"], selected: "wasm32-wasip1")
                checkProduct(target, "exe", threads, sysroots: ["wasm32-wasi", "wasm32-wasip1"],
                    selected: "wasm32-wasip1")
            }
        }
    }
}
