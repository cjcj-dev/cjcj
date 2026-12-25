package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.MaybeString as TargetFeaturesMaybeString
import cjcj::option.TempFileInfo as TargetFeaturesTempFileInfo
import std.collection.ArrayList
import std.fs.{Directory, File, removeIfExists}
@When[os == "Linux"]
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

private func CountMattrArgs(args: Array<String>): Array<String> {
    let mattrs = ArrayList<String>()
    for (arg in args) {
        if (arg.startsWith("-mattr=")) {
            mattrs.add(arg)
        }
    }
    return mattrs.toArray()
}

@Test
class TargetFeaturesDriverTest {
    @TestCase
    func DriverParsesAndValidatesTargetFeaturesWithoutExperimentalFlag(): Unit {
        let root = Directory.createTemp(".").toString()
        let src = FileUtil.JoinPath(root, "main.cj")
        File.writeTo(src, "main() {}\n".toArray())
        try {
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc", "--target-features=+avx2,-avx512f", src], diag)
                @Assert(driver.ParseArgs(), true)
                @Expect(driver.driverOptions.targetFeatures, Some("+avx2,-avx512f"))
                @Expect(ShouldUseInProcessBackend(driver.driverOptions, 1), true)
                let cfg = BuildInProcessBackendConfig(driver.driverOptions)
                @Expect(cfg.features, "+avx2,-avx512f")
                @Expect(cfg.clArgs.any({ a => a.startsWith("-mattr=") }), false)
            }

            try (diag = DiagnosticEngine()) {
                let driver = Driver([
                    "cjc", "--target-features", "+avx2", "--target-features=-avx512f,+bmi2", src
                ], diag)
                @Assert(driver.ParseArgs(), true)
                @Expect(driver.driverOptions.targetFeatures, Some("+avx2,-avx512f,+bmi2"))
            }

            for (bad in ["", "avx2", "+avx2,bmi2", "+avx2,,+bmi2", "+avx2,", ",+avx2", "+", "-"]) {
                try (diag = DiagnosticEngine()) {
                    let driver = Driver(["cjc", "--target-features=" + bad, src], diag)
                    @Expect(driver.ParseArgs(), false)
                }
                try (diag = DiagnosticEngine()) {
                    let driver = Driver(["cjc", "--target-features", bad, src], diag)
                    @Expect(driver.ParseArgs(), false)
                }
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func OptAndLlcForwardSingleMergedMattrForNativeHwAsanAndWasm(): Unit {
        // Default native: zero -mattr= flags on both opt and llc.
        let defaultOpts = DriverOptions()
        defaultOpts.target.arch = ArchType.X86_64
        defaultOpts.target.os = OSType.LINUX
        defaultOpts.target.env = EnvironmentType.GNU
        let defaultOptArgs = ArrayList<String>()
        let defaultLlcArgs = ArrayList<String>()
        OPTSetTargetFeaturesOptions({ a => defaultOptArgs.add(a) }, defaultOpts)
        LLCSetOptions({ a => defaultLlcArgs.add(a) }, defaultOpts)
        @Expect(CountMattrArgs(defaultOptArgs.toArray()).isEmpty(), true)
        @Expect(CountMattrArgs(defaultLlcArgs.toArray()).isEmpty(), true)

        // Native with --target-features: exact single -mattr= on both opt and llc.
        defaultOpts.targetFeatures = Some("+avx2,-avx512f")
        let nativeOptArgs = ArrayList<String>()
        let nativeLlcArgs = ArrayList<String>()
        OPTSetTargetFeaturesOptions({ a => nativeOptArgs.add(a) }, defaultOpts)
        LLCSetOptions({ a => nativeLlcArgs.add(a) }, defaultOpts)
        @Expect(CountMattrArgs(nativeOptArgs.toArray()), ["-mattr=+avx2,-avx512f"])
        @Expect(CountMattrArgs(nativeLlcArgs.toArray()), ["-mattr=+avx2,-avx512f"])

        // HwAsan + --target-features: +tagged-globals stays first, user features appended in one -mattr=.
        let hwasanOpts = DriverOptions()
        hwasanOpts.target.arch = ArchType.AARCH64
        hwasanOpts.target.os = OSType.LINUX
        hwasanOpts.target.env = EnvironmentType.GNU
        hwasanOpts.sanitizerType = SanitizerType.HWADDRESS
        hwasanOpts.targetFeatures = Some("+lse,-mte")
        let hwOptArgs = ArrayList<String>()
        let hwLlcArgs = ArrayList<String>()
        OPTSetTargetFeaturesOptions({ a => hwOptArgs.add(a) }, hwasanOpts)
        LLCSetOptions({ a => hwLlcArgs.add(a) }, hwasanOpts)
        @Expect(CountMattrArgs(hwOptArgs.toArray()), ["-mattr=+tagged-globals,+lse,-mte"])
        @Expect(CountMattrArgs(hwLlcArgs.toArray()), ["-mattr=+tagged-globals,+lse,-mte"])
        @Expect(BuildInProcessBackendConfig(hwasanOpts).features, "+tagged-globals,+lse,-mte")

        // Wasm (--wasm-wide-arithmetic, --wasm-fp16) + --target-features: direct tool option & config check.
        let wasmOpts = DriverOptions()
        @Assert(ParseTargetTriple(wasmOpts, "wasm32-wasi"), true)
        wasmOpts.wasmWideArithmetic = true
        wasmOpts.wasmFp16 = true
        wasmOpts.targetFeatures = Some("+tail-call,-simd128")
        let wasmOptArgs = ArrayList<String>()
        let wasmLlcArgs = ArrayList<String>()
        OPTSetTripleOptions({ a => wasmOptArgs.add(a) }, wasmOpts)
        OPTSetTargetFeaturesOptions({ a => wasmOptArgs.add(a) }, wasmOpts)
        LLCSetOptions({ a => wasmLlcArgs.add(a) }, wasmOpts)
        LLCSetTripleOptions({ a => wasmLlcArgs.add(a) }, wasmOpts)
        let expectedMattr = "-mattr=+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128," +
            "-multivalue,+reference-types,+extended-const,+exception-handling," +
            "+wide-arithmetic,+fp16,+tail-call,-simd128"
        @Expect(CountMattrArgs(wasmOptArgs.toArray()), [expectedMattr])
        @Expect(CountMattrArgs(wasmLlcArgs.toArray()), [expectedMattr])
        @Expect(BuildInProcessBackendConfig(wasmOpts).features, expectedMattr.removePrefix("-mattr="))
    }

    @TestCase
    func FullAndThinLtoForwardTargetFeaturesToLinuxAndDarwinLld(): Unit {
        for (apple in [false, true]) {
            for (mode in [LTOMode.THIN_LTO, LTOMode.FULL_LTO]) {
                let root = Directory.createTemp(".").toString()
                let manager = TempFileManager.Instance()
                try {
                    let options = DriverOptions()
                    options.output = root
                    options.moduleName = "lto_features"
                    options.outputMode = OutputMode.EXECUTABLE
                    options.host.os = OSType.LINUX
                    options.ltoMod = mode
                    options.targetFeatures = Some(if (apple) { "+aes,-sha2" } else { "+avx2,-avx512f" })
                    if (apple) {
                        File.writeTo(FileUtil.JoinPath(root, "SDKSettings.json"), "{\"Version\": \"15.0\"}".toArray())
                        options.target.os = OSType.DARWIN
                        options.target.arch = ArchType.AARCH64
                        options.target.env = EnvironmentType.NOT_AVAILABLE
                        options.target.vendor = Vendor.APPLE
                        options.sysroot = root
                        options.customizedSysroot = true
                    } else {
                        options.target.os = OSType.LINUX
                        options.target.arch = ArchType.X86_64
                        options.target.env = EnvironmentType.GNU
                    }
                    @Assert(manager.Init(options, false), true)
                    let bcPath = FileUtil.JoinPath(manager.GetTempFolder(), "lto_features.bc")
                    let modules = ArrayList<TargetFeaturesTempFileInfo>([
                        TargetFeaturesTempFileInfo(
                            fileName: "lto_features", filePath: bcPath, rawPath: bcPath, isFrontendOutput: true)
                    ])
                    let commands = ArrayList<ToolBatch>()
                    try (diag = DiagnosticEngine()) {
                        let driver = Driver(["cjc"], diag)
                        driver.cangjieHome = root
                        if (apple) {
                            let chain = Darwin_CJNATIVE(driver, options, commands)
                            chain.ldPath = "ld64.lld"
                            @Assert(chain.ProcessGeneration(modules), true)
                        } else {
                            let chain = Linux_CJNATIVE(driver, options, commands)
                            chain.ldPath = "ld.lld"
                            @Assert(chain.ProcessGeneration(modules), true)
                        }
                    }
                    @Assert(commands.isEmpty(), false)
                    let args = commands[0][0].GetArgs()
                    let expectedFlag = if (apple) { "-mllvm" } else { "--mllvm" }
                    let expectedMattr = if (apple) { "-mattr=+aes,-sha2" } else { "-mattr=+avx2,-avx512f" }
                    var matchedPair = 0
                    var idx: Int64 = 0
                    while (idx + 1 < args.size) {
                        if (args[idx] == expectedFlag && args[idx + 1] == expectedMattr) {
                            matchedPair++
                        }
                        idx++
                    }
                    @Expect(matchedPair, 1)
                    @Expect(CountMattrArgs(args), [expectedMattr])
                } finally {
                    manager.DeleteTempFiles()
                    let _ = removeIfExists(root, recursive: true)
                }
            }
        }
    }
}

@When[os == "Linux"]
@Test
class TargetFeaturesWasmPipelineTest {
    @TestCase
    func WasmBackendPipelineEmitsSingleMergedMattrOnOptAndLlc(): Unit {
        let root = Directory.createTemp(".").toString()
        let manager = TempFileManager.Instance()
        try {
            @Assert(FileUtil.CreateDirs(root + "/third_party/llvm/bin/"), 0)
            @Assert(FileUtil.CreateDirs(root + "/third_party/llvm/lib/"), 0)
            @Assert(FileUtil.CreateDirs(root + "/third_party/wasi-sysroot/lib/wasm32-wasi/"), 0)
            @Assert(FileUtil.CreateDirs(root + "/lib/wasm32_wasi_cjnative/"), 0)
            for (tool in ["opt", "llc", "wasm-ld", "llvm-ar", "llvm-objcopy"]) {
                @Assert(execute("ln", ["-s", "/bin/true", root + "/third_party/llvm/bin/" + tool]), 0)
            }
            @Assert(FileUtil.WriteToFile(root + "/third_party/llvm/lib/libcjcj-llvm-passes-plugin.so", ""), true)
            @Assert(FileUtil.WriteToFile(root + "/third_party/wasi-sysroot/lib/wasm32-wasi/libc.a", ""), true)
            @Assert(FileUtil.WriteToFile(root + "/lib/wasm32_wasi_cjnative/libcangjie-std-core.a", ""), true)
            let src = root + "/input.cj"
            @Assert(FileUtil.WriteToFile(src, ""), true)
            try (diag = DiagnosticEngine()) {
                let driver = Driver([
                    "cjc", "--target", "wasm32-wasi", "--wasm-wide-arithmetic", "--wasm-fp16",
                    "--target-features=+tail-call,-simd128", "-o", root + "/app.wasm", src
                ], diag)
                @Assert(driver.ParseArgs(), true)
                driver.cangjieHome = root
                let options = driver.driverOptions
                options.environment.cangjieHome = TargetFeaturesMaybeString(root)
                options.frontendOutputFiles.add(TargetFeaturesTempFileInfo(
                    fileName: "input", filePath: root + "/input.bc", isFrontendOutput: true))
                @Assert(manager.Init(options, false), true)
                let backend = CJNATIVEBackend(Job(), options, driver)
                @Assert(backend.Generate(), true)
                let opt = backend.GetBackendCmds()[0][0]
                let llc = opt.successors[0]
                let expectedMattr = "-mattr=+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128," +
                    "-multivalue,+reference-types,+extended-const,+exception-handling," +
                    "+wide-arithmetic,+fp16,+tail-call,-simd128"
                @Expect(CountMattrArgs(opt.GetArgs()), [expectedMattr])
                @Expect(CountMattrArgs(llc.GetArgs()), [expectedMattr])
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
