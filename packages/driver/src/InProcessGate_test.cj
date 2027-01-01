package cjcj::driver

import cjcj::basic.DiagKindRefactor
import cjcj::frontend.{CodeGenBackend, CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine,
    GlobalOptions as FrontendGlobalOptions, WithCodeGenBackend}
import cjcj::incremental_compilation.{CGUContentHash, CGUObjectCachePath, CGUObjectManifest,
    CGUObjectManifestPath, CGUPendingEntry, CachedMangleMap, CreateCacheStagingFile,
    ShouldUseCGUObjectCache}
import cjcj::frontend_tool.DefaultCompilerInstance
import cjcj::option.{CandidateEmitCHIRPhase, InProcessBackendConfig, MaybeUInt64, Vendor}
import std.collection.{ArrayList, HashMap}
import std.env.{getVariable, removeVariable, setVariable}
import std.fs.{Directory, File, exists, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

private class DriverTestBackend <: CodeGenBackend {
    let attempts = ArrayList<Array<String>>()
    private let moduleCount: Int64

    init(moduleCount: Int64) {
        this.moduleCount = moduleCount
    }

    public func EmitPackageBitcode(instance: CompilerInstance, _: Bool, _: CachedMangleMap, _: Bool): Bool {
        let options = instance.invocation.globalOptions
        options.PrepareFinalizedBitcode(moduleCount)
        return !options.FinalizedStreamFailed()
    }

    public func InitInProcessLLVMBackend(argv: Array<String>): (Bool, String) {
        attempts.add(argv)
        return (false, "forced initialization failure")
    }

    public func ReadBitcodeModuleInfo(bcPath: String): (Bool, String, Option<String>) {
        match (bcPath) {
            case "missing.bc" => (false, "missing file", None)
            case "corrupt.bc" => (true, "", None)
            case _ => (true, "", Some(bcPath))
        }
    }
}

@When[os == "Linux"]
@Test
class InProcessSingleSourceTest {
    @TestCase
    func smallSingleSourceUsesInProcessBackendAtLowOptimization(): Unit {
        let backend = DriverTestBackend(1)
        WithCodeGenBackend<Unit>(Some(backend), { => CheckSingleSource(backend) })
    }

    private func CheckSingleSource(backend: DriverTestBackend): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        let root = Directory.createTemp(".").toString()
        let manager = TempFileManager.Instance()
        try {
            removeVariable(key)
            let input = root + "/hello.cj"
            File.writeTo(input, "main() { println(\"hello\") }\n".toArray())
            let sdk = getVariable("CANGJIE_HOME") ?? throw Exception("CANGJIE_HOME is required for compilation")
            for (level in ["-O0", "-O1"]) {
                for (explicitApc in [false, true]) {
                    let args = ["cjc", level, input, "-o", root + "/hello"]
                    let command = if (explicitApc) { args.concat(["--apc-split-num", "4"]) } else { args }
                    try (diag = DiagnosticEngine()) {
                        let driver = Driver(command, diag, executableName: sdk + "/bin/cjc")
                        driver.EnvironmentSetup(StringifyEnvironment())
                        @Assert(driver.ParseArgs())
                        backend.attempts.clear()
                        let opts = DriverFrontendOptions(driver)
                        let invocation = CompilerInvocation()
                        invocation.globalOptions = opts
                        @Assert(manager.Init(opts, false))
                        try (instance = DefaultCompilerInstance(invocation, driver.diag)) {
                            @Assert(instance.Compile(stage: CompileStage.CHIR))
                            @Expect(!instance.CodegenOnePackage(false))
                            @Expect(backend.attempts.size, 1)
                            @Expect(opts.frontendOutputFiles.size, 0)
                        } finally {
                            manager.DeleteTempFiles()
                        }
                    }
                }
            }
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
            let _ = removeIfExists(root, recursive: true)
        }
    }
}

@Test
class InProcessGateTest {
    @TestCase
    func bitcodeInputPreservesOpenParseAndPackageErrors(): Unit {
        WithCodeGenBackend<Unit>(Some(DriverTestBackend(0)), { =>
            let (_, _, openError, message) = ReadBitcodeInputInfo("missing.bc")
            @Expect(openError == DiagKindRefactor.bc_file_open_failed)
            @Expect(message, "missing file")
            @Expect(ReadBitcodeInputInfo("corrupt.bc")[2] == DiagKindRefactor.bc_parse_failed)
            for (name in ["plain", "-empty", "1-", "4294967296-overflow"]) {
                @Expect(ReadBitcodeInputInfo(name)[2] == DiagKindRefactor.bc_invalid_package_name)
            }
            let (ok, pkg, _, _) = ReadBitcodeInputInfo("10-example.lib")
            @Expect(ok)
            @Expect(pkg, "example.lib")
        })
    }

    private func singleSourceOptions(): DriverOptions {
        let opts = DriverOptions()
        opts.host = HostTripleInfo()
        opts.target = HostTripleInfo()
        opts.srcFiles.add("main.cj")
        return opts
    }

    @TestCase
    func preparationFailureAbortsFinalizedBitcodeStream(): Unit {
        let backend = DriverTestBackend(2)
        WithCodeGenBackend<Unit>(Some(backend), { => CheckPreparationFailure(backend) })
    }

    private func CheckPreparationFailure(backend: DriverTestBackend): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        let root = Directory.createTemp(".").toString()
        let manager = TempFileManager.Instance()
        let driver = Driver(Array<String>(), DiagnosticEngine())
        try {
            setVariable(key, "1")
            let input = root + "/input.cj"
            File.writeTo(input, ("package probe\n" +
                "public func first(x: Int64): Int64 { x + 1 }\n" +
                "public func second(x: Int64): Int64 { x * 2 }\n").toArray())
            let driverOpts = driver.driverOptions
            driverOpts.host = HostTripleInfo()
            driverOpts.target = HostTripleInfo()
            driverOpts.cangjieHome = getVariable("CANGJIE_HOME") ?? throw Exception("Missing CANGJIE_HOME")
            driverOpts.executablePath = driverOpts.cangjieHome + "/bin/cjc"
            driverOpts.srcFiles.add(input)
            driverOpts.output = root + "/result.a"
            driverOpts.outputMode = OutputMode.STATIC_LIB
            driverOpts.optimizationLevel = OptimizationLevel.O2
            driverOpts.jobs = MaybeUInt64(2u64)
            driverOpts.aggressiveParallelCompile = MaybeUInt64(2u64)
            let opts = DriverFrontendOptions(driver)
            opts.SetCompilationCachedPath()
            @Assert(manager.Init(opts, false))
            let invocation = CompilerInvocation()
            invocation.globalOptions = opts
            try (instance = DefaultCompilerInstance(invocation, driver.diag)) {
                @Assert(instance.Compile(stage: CompileStage.CHIR))
                @Expect(!instance.CodegenOnePackage(false))
                @Expect(opts.FinalizedStreamFailed())
                @Expect(opts.GetInProcessBackendConfig().isNone())
                @Expect(opts.frontendOutputFiles.size, 0)
                @Expect(driver.streamObjects.isEmpty())
                @Assert(backend.attempts.size, 1)
                @Expect(!backend.attempts[0].contains("--cangjie-pipeline"))
                opts.PrepareFinalizedBitcode(2)
                @Expect(backend.attempts.size, 1)
            }
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func multiModuleSourcesAndPackagesUseInProcessByDefault(): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        try {
            let files = singleSourceOptions()
            files.srcFiles.add("other.cj")
            let pkg = DriverOptions()
            pkg.host = HostTripleInfo()
            pkg.target = HostTripleInfo()
            pkg.compilePackage = true
            let debugBuild = singleSourceOptions()
            debugBuild.enableCompileDebug = true
            debugBuild.displayLineInfo = true
            @Expect(!BuildInProcessBackendConfig(debugBuild).clArgs.contains("-disable-debug-info-print"))
            let macroBuild = singleSourceOptions()
            macroBuild.compileMacroPackage = true
            for (opts in [singleSourceOptions(), files, pkg, debugBuild, macroBuild]) {
                for (count in [1, 4]) {
                    removeVariable(key)
                    @Expect(ShouldUseInProcessBackend(opts, count))
                    setVariable(key, "true")
                    @Expect(ShouldUseInProcessBackend(opts, count))
                    setVariable(key, "0")
                    @Expect(!ShouldUseInProcessBackend(opts, count))
                }
            }
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
    }

    @TestCase
    func darwinMultiModuleApcRoutesThroughInProcessAndCrossFallback(): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        try {
            removeVariable(key)
            let darwinNative = DriverOptions()
            darwinNative.host.arch = ArchType.AARCH64
            darwinNative.host.vendor = Vendor.APPLE
            darwinNative.host.os = OSType.DARWIN
            darwinNative.host.env = EnvironmentType.NOT_AVAILABLE
            darwinNative.target.arch = ArchType.AARCH64
            darwinNative.target.vendor = Vendor.APPLE
            darwinNative.target.os = OSType.DARWIN
            darwinNative.target.env = EnvironmentType.NOT_AVAILABLE
            darwinNative.compilePackage = true
            darwinNative.aggressiveParallelCompile = MaybeUInt64(4u64)
            @Expect(ShouldUseInProcessBackend(darwinNative, 4))
            @Expect(BuildInProcessBackendConfig(darwinNative).clArgs.contains("--cj-stack-grow=false"))
            setVariable(key, "0")
            @Expect(!ShouldUseInProcessBackend(darwinNative, 4))
            removeVariable(key)
            darwinNative.enIncrementalCompilation = true
            @Expect(ShouldUseInProcessBackend(darwinNative, 4))

            let darwinToIos = DriverOptions()
            darwinToIos.host.arch = ArchType.AARCH64
            darwinToIos.host.vendor = Vendor.APPLE
            darwinToIos.host.os = OSType.DARWIN
            darwinToIos.host.env = EnvironmentType.NOT_AVAILABLE
            darwinToIos.target.arch = ArchType.AARCH64
            darwinToIos.target.vendor = Vendor.APPLE
            darwinToIos.target.os = OSType.IOS
            darwinToIos.target.env = EnvironmentType.SIMULATOR
            darwinToIos.compilePackage = true
            darwinToIos.aggressiveParallelCompile = MaybeUInt64(4u64)
            // Cross-targeting iOS from Darwin routes through the in-process backend by default.
            @Expect(ShouldUseInProcessBackend(darwinToIos, 4))
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
    }

    @TestCase
    func emptyBatchDoesNotInitializeOrPublish(): Unit {
        let driver = Driver(Array<String>(), DiagnosticEngine())
        driver.driverOptions.srcFiles.add("main.cj")
        driver.driverOptions.host = HostTripleInfo()
        driver.driverOptions.target = HostTripleInfo()
        let opts = DriverFrontendOptions(driver, initBackend: { _ => (false, "unexpected initialization") })
        opts.PrepareFinalizedBitcode(0)
        @Expect(!opts.FinalizedStreamFailed())
        @Expect(opts.GetInProcessBackendConfig().isNone())
        @Expect(driver.streamObjects.isEmpty())
    }

    @TestCase
    func sanitizerPassesAndCodegenOptions(): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        try {
            removeVariable(key)
            let opts = singleSourceOptions()
            opts.optimizationLevel = OptimizationLevel.O2
            opts.sanitizerType = SanitizerType.THREAD
            @Expect(ShouldUseInProcessBackend(opts, 8))
            let thread = BuildInProcessBackendConfig(opts)
            @Expect(thread.passes, "default<O2>,cj-tsan")
            for (flag in ["-cj-tsan=true", "--cj-tsan-support-for-mutexopt"]) {
                @Expect(thread.clArgs.contains(flag))
            }
            opts.sanitizerType = SanitizerType.ADDRESS
            @Expect(ShouldUseInProcessBackend(opts, 8))
            let address = BuildInProcessBackendConfig(opts)
            @Expect(address.passes, "default<O2>,asan")
            @Expect(address.clArgs.contains("-cj-asan=true") && !address.clArgs.contains("-tsan"))
            opts.sanitizerType = SanitizerType.HWADDRESS
            @Expect(ShouldUseInProcessBackend(opts, 8))
            let hardware = BuildInProcessBackendConfig(opts)
            @Expect(hardware.passes, "default<O2>,hwasan")
            @Expect(hardware.clArgs.contains("-cj-hwasan=true") && hardware.features.contains("+tagged-globals"))
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
    }

    @TestCase
    func activationGate(): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        try {
            let base = singleSourceOptions()
            setVariable(key, "1")
            for (arch in [ArchType.X86_64, ArchType.AARCH64, ArchType.ARM64, ArchType.ARM32]) {
                base.target.arch = arch
                @Expect(ShouldUseInProcessBackend(base, 1))
                @Expect(ShouldUseInProcessBackend(base, 2))
            }

            let hardExclusions: Array<(DriverOptions) -> Unit> = [
                { o => o.ltoMod = LTOMode.THIN_LTO },
                { o => o.ltoMod = LTOMode.FULL_LTO },
                { o => o.saveTemps = true },
                { o => o.dumpIR = true; o.dumpToScreen = false },
                { o => o.dumpIR = true; o.dumpToScreen = true },
                { o => o.codegenDebugMode = true },
                { o => o.sancovOption.traceCmp = true },
                { o => o.optArg = "-custom-opt" },
                { o => o.llcArg = "-custom-llc" },
                { o => o.optPassOptions = "instcombine" },
                { o => o.enableConstObfuscation = Some(true) },
                { o => o.outputMode = OutputMode.CJO },
                { o => o.outputMode = OutputMode.CHIR },
                { o => o.emitCHIRPhase = CandidateEmitCHIRPhase.OPT },
                { o => o.backend = BackendType.UNKNOWN },
                { o => o.target.arch = ArchType.UNKNOWN }
            ]
            for (exclude in hardExclusions) {
                let opts = singleSourceOptions()
                exclude(opts)
                for (count in [1, 4]) {
                    removeVariable(key)
                    @Expect(!ShouldUseInProcessBackend(opts, count))
                    setVariable(key, "1")
                    @Expect(!ShouldUseInProcessBackend(opts, count))
                }
            }

            // Wasm in-process gating follows real LLVM target availability rather than a hardcoded ban.
            let wasmOpts = singleSourceOptions()
            wasmOpts.target.arch = ArchType.WASM32
            wasmOpts.target.os = OSType.WASI
            removeVariable(key)
            @Expect(ShouldUseInProcessBackend(wasmOpts, 1, hasTarget: { t => t.startsWith("wasm32") }), true)
            @Expect(ShouldUseInProcessBackend(wasmOpts, 1, hasTarget: { _ => false }), false)
            setVariable(key, "1")
            @Expect(ShouldUseInProcessBackend(wasmOpts, 1, hasTarget: { t => t.startsWith("wasm32") }), true)
            @Expect(ShouldUseInProcessBackend(wasmOpts, 1, hasTarget: { _ => false }), false)

            let defaultExclusions: Array<(DriverOptions) -> Unit> = [
                { o => o.compileCjd = true },
                { o => o.commonPartChirs.add("common.chir") },
                { o => o.bcInputFiles.add("foreign.bc") }
            ]
            for (exclude in defaultExclusions) {
                let opts = singleSourceOptions()
                exclude(opts)
                removeVariable(key)
                @Expect(!ShouldUseInProcessBackend(opts, 1))
                setVariable(key, "1")
                @Expect(ShouldUseInProcessBackend(opts, 1))
            }
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
    }

    @TestCase
    func crossCompilationTargetsUseInProcessByDefault(): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        try {
            let makeCross = {
                hostArch: ArchType, hostVendor: Vendor, hostOs: OSType, hostEnv: EnvironmentType,
                targetArch: ArchType, targetVendor: Vendor, targetOs: OSType, targetEnv: EnvironmentType,
                apiLevel: String =>
                let opts = DriverOptions()
                opts.host.arch = hostArch
                opts.host.vendor = hostVendor
                opts.host.os = hostOs
                opts.host.env = hostEnv
                opts.target.arch = targetArch
                opts.target.vendor = targetVendor
                opts.target.os = targetOs
                opts.target.env = targetEnv
                opts.target.apiLevel = apiLevel
                opts.srcFiles.add("main.cj")
                opts
            }
            let linuxArm64 = makeCross(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU,
                ArchType.AARCH64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU, "")
            let mingw = makeCross(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU,
                ArchType.X86_64, Vendor.UNKNOWN, OSType.WINDOWS, EnvironmentType.GNU, "")
            let darwinX64 = makeCross(ArchType.AARCH64, Vendor.APPLE, OSType.DARWIN, EnvironmentType.NOT_AVAILABLE,
                ArchType.X86_64, Vendor.APPLE, OSType.DARWIN, EnvironmentType.NOT_AVAILABLE, "")
            let darwinArm64 = makeCross(ArchType.X86_64, Vendor.APPLE, OSType.DARWIN, EnvironmentType.NOT_AVAILABLE,
                ArchType.AARCH64, Vendor.APPLE, OSType.DARWIN, EnvironmentType.NOT_AVAILABLE, "")
            let androidArm64 = makeCross(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU,
                ArchType.AARCH64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.ANDROID, "29")
            let ohosArm64 = makeCross(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU,
                ArchType.AARCH64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.OHOS, "")
            let ohosArm32 = makeCross(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU,
                ArchType.ARM32, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.OHOS, "")
            ohosArm32.optimizationLevel = OptimizationLevel.O2
            let iosArm64 = makeCross(ArchType.AARCH64, Vendor.APPLE, OSType.DARWIN, EnvironmentType.NOT_AVAILABLE,
                ArchType.AARCH64, Vendor.APPLE, OSType.IOS, EnvironmentType.NOT_AVAILABLE, "17.5")

            for (opts in [linuxArm64, mingw, darwinX64, darwinArm64, androidArm64, ohosArm64, ohosArm32, iosArm64]) {
                @Assert(opts.IsCrossCompiling())
                for (count in [1, 4]) {
                    removeVariable(key)
                    @Expect(ShouldUseInProcessBackend(opts, count))
                    setVariable(key, "0")
                    @Expect(!ShouldUseInProcessBackend(opts, count))
                }
            }

            let linuxArm64Cfg = BuildInProcessBackendConfig(linuxArm64)
            @Expect(linuxArm64Cfg.triple, "aarch64-linux-gnu")
            @Expect(!linuxArm64Cfg.clArgs.contains("--cj-stack-grow=false"))

            let mingwCfg = BuildInProcessBackendConfig(mingw)
            @Expect(mingwCfg.triple, "x86_64-w64-mingw32")
            @Expect(mingwCfg.relocMode, 2i32)

            let darwinX64Cfg = BuildInProcessBackendConfig(darwinX64)
            @Expect(darwinX64Cfg.triple, "x86_64-apple-darwin")
            @Expect(darwinX64Cfg.clArgs.contains("--cj-stack-grow=false"))

            let androidCfg = BuildInProcessBackendConfig(androidArm64)
            @Expect(androidCfg.triple, "aarch64-linux-android29")
            @Expect(androidCfg.clArgs.contains("--cj-stack-grow=false"))

            let ohosArm64Cfg = BuildInProcessBackendConfig(ohosArm64)
            @Expect(ohosArm64Cfg.triple, "aarch64-linux-gnu")
            @Expect(ohosArm64Cfg.clArgs.contains("--cj-stack-grow=false"))
            @Expect(ohosArm64Cfg.clArgs.contains("--cj-ptrauth-backward-cfi=true"))

            let ohosArm32Cfg = BuildInProcessBackendConfig(ohosArm32)
            @Expect(ohosArm32Cfg.triple, "armv7a-linux-gnu")
            @Expect(ohosArm32Cfg.framePointer, "all")
            @Expect(ohosArm32Cfg.clArgs.contains("--cj-stack-grow=false"))

            let iosCfg = BuildInProcessBackendConfig(iosArm64)
            @Expect(iosCfg.triple, "aarch64-apple-ios17.5")
            @Expect(iosCfg.codeModel, 1i32)
            @Expect(iosCfg.clArgs.contains("--cj-stack-grow=false"))
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
    }

    @TestCase
    func coverageUsesInProcessByDefaultAndPreservesDebugInfo(): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        try {
            let opts = singleSourceOptions()
            opts.enableCoverage = true
            opts.displayLineInfo = true
            opts.optimizationLevel = OptimizationLevel.O2
            removeVariable(key)
            @Expect(ShouldUseInProcessBackend(opts, 1))
            setVariable(key, "0")
            @Expect(!ShouldUseInProcessBackend(opts, 1))
            let cfg = BuildInProcessBackendConfig(opts)
            @Expect(cfg.passes, "default<O2>,insert-gcov-profiling")
            @Expect(!cfg.clArgs.contains("-disable-debug-info-print"))
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
    }

    @TestCase
    func objectPathsAndPublicationFollowSplitOrder(): Unit {
        let opts = FrontendGlobalOptions()
        opts.compilePackage = true
        opts.inProcessBackendConfig = Some(InProcessBackendConfig())
        let published = ArrayList<String>()
        opts.objectReady = Some({ file: TempFileInfo =>
            @Expect(file.filePath, opts.frontendOutputFiles[published.size].filePath)
            @Expect(file.isFrontendOutput)
            published.add(file.filePath)
            true
        })
        let manager = TempFileManager.Instance()
        try {
            @Assert(manager.Init(opts, false))
            let single = opts.PlanFinalizedBitcode("first", 1) ?? throw Exception("Expected single-module plan")
            @Expect(single.size, 1)
            @Expect(FileUtil.GetFileName(single[0]), "first" + TempFileKindSuffix(TempFileKind.T_OBJ, opts))
            opts.PublishFinalizedBitcode(0, true)
            let split = opts.PlanFinalizedBitcode("second", 3) ?? throw Exception("Expected split-module plan")
            @Expect(opts.frontendOutputFiles.size, 4)
            @Expect(published.size, 1)
            for (i in 0..split.size) {
                @Expect(FileUtil.GetFileName(split[i]), "${i}-second" + TempFileKindSuffix(TempFileKind.T_OBJ, opts))
                opts.PublishFinalizedBitcode(i, true)
            }
            @Expect(published.size, 4)
        } finally {
            manager.DeleteTempFiles()
        }
    }

    @TestCase
    func optimizationLevels(): Unit {
        let opts = DriverOptions()
        let levels = [OptimizationLevel.O0, OptimizationLevel.O1, OptimizationLevel.O2, OptimizationLevel.O3,
            OptimizationLevel.Os, OptimizationLevel.Oz]
        let names = ["O0", "O1", "O2", "O3", "Os", "Oz"]
        let codeLevels = [0i32, 1i32, 2i32, 3i32, 2i32, 2i32]
        for (i in 0..levels.size) {
            opts.optimizationLevel = levels[i]
            let cfg = BuildInProcessBackendConfig(opts)
            @Expect(cfg.passes, "default<" + names[i] + ">")
            @Expect(cfg.cgOptLevel, codeLevels[i])
            @Expect(!cfg.clArgs.contains("--cj-safepoint-outline=false"))
        }
        opts.optimizationLevel = OptimizationLevel.O2
        opts.disableBackendOpt = true
        let disabled = BuildInProcessBackendConfig(opts)
        @Expect(disabled.passes, "default<O0>")
        @Expect(disabled.cgOptLevel, 0i32)
        @Expect(!disabled.clArgs.contains("--cj-safepoint-outline=false"))
    }

    @TestCase
    func typedTripleIsIndependentOfAdditionalTargetFlags(): Unit {
        // Wasm mirrors ToolOptions.cj SetMtripleOption features in BackendConfig while
        // remaining fail-closed at the gate until EmitPackageIR streams Wasm modules.
        let opts = singleSourceOptions()
        opts.target.arch = ArchType.WASM32
        opts.target.os = OSType.WASI
        let baseFeatures = "+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128," +
            "-multivalue,+reference-types,+extended-const,+exception-handling"
        let cfg = BuildInProcessBackendConfig(opts)
        @Expect(cfg.triple, opts.target.GetEffectiveTripleString())
        @Expect(cfg.relocMode, 1i32)
        @Expect(cfg.features, baseFeatures)
        @Expect(!ShouldUseInProcessBackend(opts, 4))

        opts.wasmThreads = true
        opts.wasmTailCall = true
        opts.wasmRelaxedSimd = true
        opts.wasmJspi = true
        opts.wasmStackSwitching = true
        opts.wasmWideArithmetic = true
        opts.wasmFp16 = true
        let extCfg = BuildInProcessBackendConfig(opts)
        @Expect(extCfg.features, baseFeatures + ",+atomics,+tail-call,+relaxed-simd,+wide-arithmetic,+fp16")
        @Expect(!ShouldUseInProcessBackend(opts, 1))
    }

    @TestCase
    func targetOptionsAndPipeline(): Unit {
        let opts = DriverOptions()
        opts.target.arch = ArchType.X86_64
        opts.targetCPU = Some("x86-64")
        opts.enableCoverage = true
        opts.sanitizerType = SanitizerType.HWADDRESS
        opts.enableFuncSections = true
        opts.enableDataSections = true
        opts.optPassOptions = "instcombine"
        opts.fastMathMode = true
        opts.optimizationLevel = OptimizationLevel.Oz
        let cfg = BuildInProcessBackendConfig(opts)
        @Expect(cfg.passes, "default<Oz>,insert-gcov-profiling,hwasan,instcombine")
        @Expect(cfg.cgOptLevel, 2i32)
        @Expect(cfg.cpu, "x86-64")
        @Expect(cfg.features, "+tagged-globals")
        @Expect(cfg.functionSections && cfg.dataSections && !cfg.useDefaultDataSections)
        @Expect(cfg.fastMathContract && cfg.verifyOut)
        @Expect(cfg.framePointer, "non-leaf")
        @Expect(cfg.relocMode, 2i32)
        @Expect(cfg.clArgs.contains("-function-sections"))
        @Expect(cfg.clArgs.contains("-data-sections"))
        @Expect(cfg.clArgs.contains("-cj-hwasan=true"))
        @Expect(cfg.clArgs.contains(opts.GetStackTraceFormat()))

        opts.enablePgoInstrGen = true
        opts.pgoProfileFile = "run.profraw"
        let pgoGen = BuildInProcessBackendConfig(opts)
        @Expect(pgoGen.pgoAction, 1u8)
        @Expect(pgoGen.pgoProfileFile, "run.profraw")
        opts.enablePgoInstrGen = false
        opts.enablePgoInstrUse = true
        opts.pgoProfileFile = "merged.profdata"
        let pgoUse = BuildInProcessBackendConfig(opts)
        @Expect(pgoUse.pgoAction, 2u8)
        @Expect(pgoUse.pgoProfileFile, "merged.profdata")

        opts.target.arch = ArchType.ARM32
        opts.target.env = EnvironmentType.OHOS
        opts.optimizationLevel = OptimizationLevel.O2
        let arm = BuildInProcessBackendConfig(opts)
        @Expect(arm.triple, opts.target.GetEffectiveTripleString())
        @Expect(arm.framePointer, "all")
        @Expect(arm.clArgs.contains("--cj-stack-grow=false"))
        @Expect(!arm.clArgs.contains("--cj-safepoint-outline=false"))
        opts.target.arch = ArchType.AARCH64
        opts.target.os = OSType.IOS
        let iosCfg = BuildInProcessBackendConfig(opts)
        @Expect(iosCfg.codeModel, 1i32)
        @Expect(iosCfg.clArgs.contains("--cj-stack-grow=false"))

        let darwinOpts = DriverOptions()
        darwinOpts.target.vendor = Vendor.APPLE
        darwinOpts.target.arch = ArchType.AARCH64
        darwinOpts.target.os = OSType.DARWIN
        @Expect(BuildInProcessBackendConfig(darwinOpts).clArgs.contains("--cj-stack-grow=false"))

        let linuxOpts = DriverOptions()
        linuxOpts.target.arch = ArchType.X86_64
        linuxOpts.target.os = OSType.LINUX
        linuxOpts.target.env = EnvironmentType.GNU
        @Expect(!BuildInProcessBackendConfig(linuxOpts).clArgs.contains("--cj-stack-grow=false"))
    }

    @TestCase
    func explicitCpuAndPortableFeaturesAreLlcOptions(): Unit {
        let opts = DriverOptions()
        opts.target.arch = ArchType.X86_64
        for (cpu in ["generic", "skylake", "native", "x86-64"]) {
            opts.targetCPU = Some(cpu)
            let opt = ArrayList<String>()
            OPTSetOptions({ option => opt.add(option) }, opts)
            let cfg = BuildInProcessBackendConfig(opts)
            @Expect(opt.toArray().isEmpty(), true)
            @Expect(cfg.cpu, cpu)
            @Expect(cfg.features, "")
            @Expect(cfg.framePointer, "non-leaf")
            for (arg in cfg.clArgs) {
                @Expect(!arg.startsWith("-mcpu=") && !arg.startsWith("-mattr=") &&
                    !arg.startsWith("--frame-pointer="))
            }
        }
    }

    @TestCase
    func incrementalCompilationUsesInProcessByDefault(): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        try {
            let opts = singleSourceOptions()
            opts.enIncrementalCompilation = true
            removeVariable(key)
            @Expect(ShouldUseInProcessBackend(opts, 1))
            @Expect(ShouldUseInProcessBackend(opts, 4))
            setVariable(key, "1")
            @Expect(ShouldUseInProcessBackend(opts, 1))
            @Expect(ShouldUseInProcessBackend(opts, 4))
            setVariable(key, "0")
            @Expect(!ShouldUseInProcessBackend(opts, 1))
            @Expect(!ShouldUseInProcessBackend(opts, 4))

            // Hard exclusions still disable in-process backend under incremental compilation.
            removeVariable(key)
            opts.saveTemps = true
            @Expect(!ShouldUseInProcessBackend(opts, 2))
            opts.saveTemps = false
            opts.llcArg = "-custom-llc"
            @Expect(!ShouldUseInProcessBackend(opts, 2))
            opts.llcArg = ""
            opts.enableConstObfuscation = Some(true)
            @Expect(!ShouldUseInProcessBackend(opts, 2))
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
    }

    @TestCase
    func failedBuildFollowedBySaveTempsNeverPoisonsCGUCacheAndFullPathAvoidsStemCollision(): Unit {
        let root = Directory.createTemp(".").toString()
        let cacheDir = root + "/cache"
        let dirA = root + "/pkgA"
        let dirB = root + "/pkgB"
        Directory.create(cacheDir)
        Directory.create(dirA)
        Directory.create(dirB)
        try {
            // 1. Simulate a failed build: pending CGU entries are recorded in-memory on Driver 1,
            //    never persisted into cacheDir, and Driver 1 aborts before running backend commit.
            let diag1 = DiagnosticEngine()
            let driver1 = Driver([], diag1)
            driver1.driverOptions.enIncrementalCompilation = true
            driver1.driverOptions.compilationCachedPath = cacheDir
            let hFailed = CGUContentHash(0xdeadbeefu64, 0x11112222u64)
            let frontendOpts1 = DriverFrontendOptions(driver1)
            let ready = frontendOpts1.pendingCGUReady ?? throw Exception("Missing pending CGU callback")
            ready(CGUPendingEntry(dirA + "/0-mod.bc", "pkgA", 0, 1, Some(hFailed)))
            @Expect(driver1.pendingCGUObjects.size, 1)
            // Cache directory must contain ZERO pending files after aborted build 1.
            @Expect(exists(cacheDir + "/__pending_cgu_batch__.cguPending"), false)
            @Expect(exists(CGUObjectManifestPath(driver1.driverOptions, "pkgA")), false)

            // 2. Subsequent build with --save-temps must gate off CGU cache commits even if pending
            //    entries existed, and never poison the cache manifest.
            let diag2 = DiagnosticEngine()
            let driver2 = Driver([], diag2)
            driver2.driverOptions.enIncrementalCompilation = true
            driver2.driverOptions.saveTemps = true
            driver2.driverOptions.compilationCachedPath = cacheDir
            @Expect(ShouldUseCGUObjectCache(driver2.driverOptions), false)
            let objA = dirA + "/0-mod.o"
            let objB = dirB + "/0-mod.o"
            File.writeTo(objA, [0x7fu8, 0x45u8, 0x4cu8, 0x46u8, 0x0au8])
            File.writeTo(objB, [0x7fu8, 0x45u8, 0x4cu8, 0x46u8, 0x0bu8])
            driver2.pendingCGUObjects.add(CGUPendingEntry(dirA + "/0-mod.bc", "pkgA", 0, 1, Some(hFailed)))
            let backend2 = CJNATIVEBackend(Job(), driver2.driverOptions, driver2)
            let map2 = HashMap<String, String>([(dirA + "/0-mod.bc", objA)])
            let batch2 = ArrayList<Tool>()
            backend2.AppendPendingCGUObjectCacheCopies(map2, batch2)
            @Expect(batch2.isEmpty(), true)
            @Expect(backend2.GetBackendCmds().isEmpty(), true)
            @Expect(exists(CGUObjectManifestPath(driver2.driverOptions, "pkgA")), false)

            // 3. Multi-package pending entries sharing identical bare stem "0-mod" in different paths
            //    must match strictly by full bcFilePath without collision.
            let diag3 = DiagnosticEngine()
            let driver3 = Driver([], diag3)
            driver3.driverOptions.enIncrementalCompilation = true
            driver3.driverOptions.compilationCachedPath = cacheDir
            let hA = CGUContentHash(0xaaaa1111u64, 0xaaaa2222u64)
            let hB = CGUContentHash(0xbbbb1111u64, 0xbbbb2222u64)
            driver3.pendingCGUObjects.add(CGUPendingEntry(dirA + "/0-mod.bc", "pkgA", 0, 1, Some(hA)))
            driver3.pendingCGUObjects.add(CGUPendingEntry(dirB + "/0-mod.bc", "pkgB", 0, 1, Some(hB)))
            let backend3 = CJNATIVEBackend(Job(), driver3.driverOptions, driver3)
            let map3 = HashMap<String, String>([
                (dirA + "/0-mod.bc", objA),
                (dirB + "/0-mod.bc", objB)
            ])
            let batch3 = ArrayList<Tool>()
            backend3.AppendPendingCGUObjectCacheCopies(map3, batch3)
            let cmds = backend3.GetBackendCmds()
            @Assert(cmds.size, 2)
            let manager = TempFileManager.Instance()
            @Assert(manager.Init(driver3.driverOptions, false))
            try {
                for (toolBatch in cmds) {
                    for (tool in toolBatch) {
                        @Assert(tool.Execute(false).GetState() == ToolFutureState.SUCCESS)
                    }
                }
            } finally {
                manager.DeleteTempFiles()
            }
            @Expect(File.readFrom(CGUObjectCachePath(driver3.driverOptions, "pkgA", 0, hA)),
                File.readFrom(objA))
            @Expect(File.readFrom(CGUObjectCachePath(driver3.driverOptions, "pkgB", 0, hB)),
                File.readFrom(objB))
            for ((pkg, hash) in [("pkgA", hA), ("pkgB", hB)]) {
                let path = CGUObjectManifestPath(driver3.driverOptions, pkg)
                let manifest = CGUObjectManifest.Read(path) ?? throw Exception("Cannot read manifest: ${path}")
                @Expect(manifest.Get(0), Some(hash))
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func driverFrontendOptionsPropagatesBackendCacheKeyFields(): Unit {
        let diag = DiagnosticEngine()
        let driver = Driver([], diag)
        driver.driverOptions.targetCPU = Some("skylake")
        driver.driverOptions.targetFeatures = Some("+avx2,-avx512f")
        driver.driverOptions.optArg = "-unroll-threshold=100"
        driver.driverOptions.llcArg = "-tailcallopt"
        driver.driverOptions.enableConstObfuscation = Some(true)
        driver.driverOptions.obfuscationLevel = 7
        driver.driverOptions.obfuscationSeed = Some(99)
        let fopts = DriverFrontendOptions(driver)
        @Expect(fopts.targetCPU, Some("skylake"))
        @Expect(fopts.targetFeatures, Some("+avx2,-avx512f"))
        @Expect(fopts.optArg, "-unroll-threshold=100")
        @Expect(fopts.llcArg, "-tailcallopt")
        @Expect(fopts.IsObfuscationEnabled(), true)
        @Expect(fopts.backendCacheExtraArgs.contains("obfLevel=7"), true)
        @Expect(fopts.backendCacheExtraArgs.contains("obfSeed=99"), true)
        @Expect(fopts.backendCacheExtraArgs.contains("obfArg:-obf-const=true"), true)
    }

    @TestCase
    func overlappingDriversCommitTheirOwnCachedAst(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let target = root + "/pkg.cachedast"
            func staged(content: String): Driver {
                let driver = Driver([], DiagnosticEngine())
                driver.pendingCachedAstStagePath = CreateCacheStagingFile(target) ??
                    throw Exception("Cannot stage cached AST: ${target}")
                driver.pendingCachedAstFinalPath = target
                File.writeTo(driver.pendingCachedAstStagePath, content.toArray())
                return driver
            }
            let a = staged("A")
            let b = staged("B")
            let bPath = b.pendingCachedAstStagePath
            // A commits after B has staged. B then fails, so its data must never be published.
            @Expect(a.CommitPendingCachedAst(), true)
            @Expect(String.fromUtf8(File.readFrom(target)), "A")
            b.DiscardPendingCachedAst()
            @Expect(exists(bPath), false)
            @Expect(String.fromUtf8(File.readFrom(target)), "A")
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
