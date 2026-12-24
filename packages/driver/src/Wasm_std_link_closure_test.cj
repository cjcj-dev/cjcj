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
            if (jspi) { args.add("--wasm-jspi") }
            if (stack) { args.add(all: ["--experimental", "--wasm-stack-switching"]) }
            args.add(source)
            let driver = Driver(args.toArray(), diag)
            @Assert(driver.ParseArgs())
            driver.cangjieHome = root
            let options = driver.driverOptions
            options.environment.cangjieHome = OptionString(root)
            options.frontendOutputFiles.add(WasmTempFileInfo(fileName: "input", filePath: root + "/input.bc",
                isFrontendOutput: true))
            @Assert(manager.Init(options, false))
            let layout = if (js) { "wasm32_js_cjnative" } else { "wasm32_wasi_cjnative" }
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
            let baseline = "-mattr=+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128," +
                "-multivalue,+reference-types,+extended-const,+exception-handling"
            for (tool in [opt, llc]) {
                let extra = if (features) { ",+atomics,+tail-call,+relaxed-simd,+wide-arithmetic,+fp16" } else { "" }
                @Expect(tool.GetArgs().contains(baseline + extra))
                @Expect(tool.GetArgs().any { a => a.contains("stack-switching") || a.contains("jspi") }, false)
                @Expect(tool.GetArgs().contains("--mtriple=wasm32-unknown-" + if (js) { "unknown" } else { "wasi" }))
            }
            @Expect(link.successors.size, if (js) { 1 } else { 0 })
            if (js) {
                @Assert(Job().ExecuteBatch(MakeSingleToolBatch(link), false))
                @Expect(FileUtil.FileExist(root + "/app.mjs"))
                @Expect(FileUtil.FileExist(root + "/app.d.mts"))
                let manifest = String.fromUtf8(File.readFrom(root + "/app.wasm.wasm-js-exports"))
                let flags = WasmJsExportRecord.Parse(manifest).features
                @Expect(flags.contains("jspi"), jspi || stack)
                @Expect(flags.contains("stack-switching"), stack)
                let adapter = String.fromUtf8(File.readFrom(root + "/app.mjs"))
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
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func WasiCommand(): Unit { checkProduct("wasm32-wasi", "exe", false) }

    @TestCase
    func WasiReactor(): Unit { checkProduct("wasm32-wasi", "dylib", false) }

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
